import Foundation

/// Which usage windows have already raised a "nearly used up" alert. It is persisted, so
/// relaunching at 93% does not alert again for a window the user has already been told about.
package struct UsageAlerts: Codable, Equatable, Sendable {
  package static let alertAt = 90.0
  package static let rearmBelow = 75.0

  package struct Alert: Equatable, Sendable {
    package var agent: String
    package var label: String
    package var percent: Double
    package var resetsAt: Date?
  }

  /// "agent/label" → when that window resets (0 when unknown), as seconds since 1970.
  private var alerted: [String: Double] = [:]
  /// "agent/label" → when the sample that last changed that window's state was taken
  /// (`UsageSnapshot.updated`), as seconds since 1970. Two Walrus processes share this
  /// state and each checks its own copy of the samples, so one may still hold an older
  /// sample than the one that set (or cleared) the latch; an older sample is ignored.
  /// Missing in files from older builds, which then order nothing.
  private var observed: [String: Double] = [:]

  package init() {}

  package init(from decoder: Decoder) throws {
    let c = try? decoder.container(keyedBy: CodingKeys.self)
    alerted = (try? c?.decodeIfPresent([String: Double].self, forKey: .alerted)) ?? [:]
    observed = (try? c?.decodeIfPresent([String: Double].self, forKey: .observed)) ?? [:]
  }

  package func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(alerted, forKey: .alerted)
    if !observed.isEmpty { try c.encode(observed, forKey: .observed) }
  }

  private enum CodingKeys: String, CodingKey { case alerted, observed }

  package var isEmpty: Bool { alerted.isEmpty }

  /// Windows that just crossed `alertAt`. A window alerts once, then re-arms when it drops
  /// below `rearmBelow` or when the reset it was alerted for has passed (the app may have
  /// been closed over the reset and reopened with the new window already nearly full).
  /// An agent missing from `snapshots` (a failed probe) keeps its state.
  ///
  /// A sample whose own reset time has passed describes a window that is over, not the
  /// current one, so it is skipped: it neither alerts nor re-arms. This runs every second
  /// against the last probe's result, and probes pause in the background, so such a sample
  /// can stay around for hours.
  ///
  /// A sample taken before the one that last changed a window's state (`observed`) is
  /// skipped too: it can neither re-arm a newer alert nor raise one again. A sample with no
  /// time can't be ordered, so it only counts for a window no dated sample has changed yet.
  package mutating func check(_ snapshots: [UsageSnapshot], now: Date = Date()) -> [Alert] {
    let now = now.timeIntervalSince1970
    var out: [Alert] = []
    for snap in snapshots {
      let taken = snap.updated?.timeIntervalSince1970
      for g in snap.gauges {
        let reset = g.resetsAt.map { max($0.timeIntervalSince1970, 1) }
        if let reset, reset <= now { continue }
        let key = "\(snap.agent)/\(g.label)"
        if let seen = observed[key] {
          guard let taken, taken >= seen else { continue }
        }
        let before = alerted[key]
        defer {
          if let taken, alerted[key] != before { observed[key] = taken }
        }
        if let alertedFor = alerted[key], alertedFor > 0, alertedFor <= now { alerted[key] = nil }
        // Alerted before the reset time was known: note it as soon as any sample of this
        // window carries it (not only one still above the threshold), or the window's end
        // would never re-arm the alert.
        if alerted[key] == 0, let reset { alerted[key] = reset }
        if g.percent >= Self.alertAt {
          guard alerted[key] == nil else { continue }
          alerted[key] = reset ?? 0
          out.append(Alert(agent: snap.agent, label: g.label, percent: g.percent, resetsAt: g.resetsAt))
        } else if g.percent < Self.rearmBelow {
          alerted[key] = nil
        }
      }
    }
    return out
  }
}

/// Notification state the GUI keeps for itself, beside `state.json`: muted threads and the
/// usage alerts already raised. Mutes live here and not on `ThreadInfo` because threads
/// round-trip through the session host, and a host from an older build would drop the field.
package struct NotificationState: Codable, Equatable, Sendable {
  package private(set) var muted: Set<UUID> = []
  package var usage = UsageAlerts()

  package init() {}

  /// Every field is optional and a garbled one reads as empty: losing a mute is better than
  /// losing the file.
  package init(from decoder: Decoder) throws {
    let c = try? decoder.container(keyedBy: CodingKeys.self)
    let ids = (try? c?.decodeIfPresent([String].self, forKey: .muted)) ?? []
    muted = Set(ids.compactMap(UUID.init(uuidString:)))
    usage = (try? c?.decodeIfPresent(UsageAlerts.self, forKey: .usage)) ?? UsageAlerts()
  }

  package func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(muted.map(\.uuidString).sorted(), forKey: .muted)
    try c.encode(usage, forKey: .usage)
  }

  private enum CodingKeys: String, CodingKey { case muted, usage }

  package func isMuted(_ thread: UUID) -> Bool { muted.contains(thread) }

  /// Returns whether anything changed, so callers only write the file when it did.
  @discardableResult
  package mutating func setMuted(_ on: Bool, thread: UUID) -> Bool {
    on ? muted.insert(thread).inserted : muted.remove(thread) != nil
  }

  /// Forget threads that no longer exist.
  @discardableResult
  package mutating func prune(keeping threads: Set<UUID>) -> Bool {
    let kept = muted.intersection(threads)
    guard kept != muted else { return false }
    muted = kept
    return true
  }

  package static func load(from url: URL) -> NotificationState {
    guard let data = try? Data(contentsOf: url) else { return NotificationState() }
    return (try? JSONDecoder().decode(NotificationState.self, from: data)) ?? NotificationState()
  }

  @discardableResult
  package func save(to url: URL) -> Bool {
    do {
      let data = try JSONEncoder().encode(self)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url, options: .atomic)
      return true
    } catch {
      return false
    }
  }
}

/// Cross-process store for `notification-state.json`: each change runs a locked
/// read-modify-write against the latest file on disk (sibling `.lock` file via `flock`)
/// off the main thread and replaces the file atomically, so two Walrus processes sharing
/// one store don't overwrite each other's mutes or usage alerts.
package final class NotificationStateStore: @unchecked Sendable {
  package enum ModifyOutcome<T: Sendable>: Sendable {
    /// The locked read-modify-write succeeded; `state` is what is now on disk.
    case saved(state: NotificationState, value: T)
    /// Taking the lock or writing the updated file failed; `onDisk` is what is still on disk.
    case failed(onDisk: NotificationState)
  }

  package let url: URL
  package let lockURL: URL
  private let queue: DispatchQueue

  package init(url: URL) {
    self.url = url
    self.lockURL = url.appendingPathExtension("lock")
    self.queue = DispatchQueue(label: "walrus.notification-state")
  }

  /// Read the current file. Safe without the lock because writes replace the file atomically.
  package func load() -> NotificationState {
    NotificationState.load(from: url)
  }

  /// Read the latest file off the caller's thread.
  package func loadAsync(_ completion: @escaping @Sendable (NotificationState) -> Void) {
    queue.async { [self] in
      completion(load())
    }
  }

  /// Synchronous locked read-modify-write. Call off the main thread.
  /// `change` returns `(changed, value)`: the file is rewritten atomically only when
  /// `changed` is true, and the latest state (including other processes' changes) is returned.
  /// Returns nil when the lock cannot be taken or writing the updated file fails.
  @discardableResult
  package func modify<T>(
    _ change: (inout NotificationState) -> (changed: Bool, value: T)
  ) -> (state: NotificationState, value: T)? {
    withFileLock {
      var latest = NotificationState.load(from: url)
      let result = change(&latest)
      if result.changed, !latest.save(to: url) { return nil }
      return (latest, result.value)
    }
  }

  @discardableResult
  package func modify(_ change: (inout NotificationState) -> Bool) -> NotificationState? {
    modify { state in (change(&state), ()) }?.state
  }

  /// Run `change` as a locked read-modify-write on this store's background queue, then call
  /// `completion` with either the persisted state and return value or the state still on disk
  /// when locking or writing fails.
  package func modifyAsync<T: Sendable>(
    _ change: @escaping @Sendable (inout NotificationState) -> (changed: Bool, value: T),
    completion: (@Sendable (ModifyOutcome<T>) -> Void)? = nil
  ) {
    queue.async { [self] in
      if let result = modify(change) {
        completion?(.saved(state: result.state, value: result.value))
      } else {
        completion?(.failed(onDisk: load()))
      }
    }
  }

  /// Wait for queued async operations on this store to finish.
  package func flush() {
    queue.sync {}
  }

  private func withFileLock<T>(_ body: () -> T?) -> T? {
    try? FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var locked = flock(fd, LOCK_EX)
    while locked != 0, errno == EINTR { locked = flock(fd, LOCK_EX) }
    guard locked == 0 else { return nil }
    return body()
  }
}
