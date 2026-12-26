import Foundation

/// Usage windows that already raised a "nearly used up" alert. Persisted, so a relaunch at 93% does
/// not alert again.
package struct UsageAlerts: Codable, Equatable, Sendable {
  package static let alertAt = 90.0
  package static let rearmBelow = 75.0

  package struct Alert: Equatable, Sendable {
    package var agent: String
    package var label: String
    package var percent: Double
    package var resetsAt: Date?
  }

  /// "agent/label" → when that window resets (0 when unknown), in seconds since 1970.
  private var alerted: [String: Double] = [:]
  /// "agent/label" → when the newest sample processed was taken (`UsageSnapshot.updated`), in
  /// seconds since 1970. Two Walrus processes share this state and check their own samples, so an
  /// older one is ignored. Missing in older files, which then order nothing.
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

  /// Windows that just crossed `alertAt`. Each alerts once, then re-arms below `rearmBelow` or when
  /// the reset it was alerted for has passed. An agent missing from `snapshots` (a failed probe)
  /// keeps its state.
  ///
  /// Two kinds of sample neither alert nor re-arm: one whose own reset time has passed (its window
  /// is over, but it can stay around for hours while probes pause), and one older than the newest
  /// already processed (`observed`). An undated sample only counts until a dated one reached that
  /// window.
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
        if let taken { observed[key] = taken }
        if let alertedFor = alerted[key], alertedFor > 0, alertedFor <= now { alerted[key] = nil }
        // Alerted before the reset time was known: note it from any sample that carries it, even
        // below the threshold, or the window's end would never re-arm the alert.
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

/// The GUI's own state, beside `state.json`. Mutes and manual unread flags are not on `ThreadInfo`
/// because threads round-trip through the session host, and an older host would drop the field.
package struct NotificationState: Codable, Equatable, Sendable {
  package private(set) var muted: Set<UUID> = []
  package private(set) var manualUnread: Set<UUID> = []
  package var usage = UsageAlerts()

  package init() {}

  /// A garbled field reads as empty: losing a mute or unread mark is better than losing the file.
  package init(from decoder: Decoder) throws {
    let c = try? decoder.container(keyedBy: CodingKeys.self)
    let ids = (try? c?.decodeIfPresent([String].self, forKey: .muted)) ?? []
    muted = Set(ids.compactMap(UUID.init(uuidString:)))
    let unreadIDs = (try? c?.decodeIfPresent([String].self, forKey: .manualUnread)) ?? []
    manualUnread = Set(unreadIDs.compactMap(UUID.init(uuidString:)))
    usage = (try? c?.decodeIfPresent(UsageAlerts.self, forKey: .usage)) ?? UsageAlerts()
  }

  package func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(muted.map(\.uuidString).sorted(), forKey: .muted)
    if !manualUnread.isEmpty {
      try c.encode(manualUnread.map(\.uuidString).sorted(), forKey: .manualUnread)
    }
    try c.encode(usage, forKey: .usage)
  }

  private enum CodingKeys: String, CodingKey { case muted, manualUnread, usage }

  package func isMuted(_ thread: UUID) -> Bool { muted.contains(thread) }

  /// Returns whether anything changed, so callers only write then.
  @discardableResult
  package mutating func setMuted(_ on: Bool, thread: UUID) -> Bool {
    on ? muted.insert(thread).inserted : muted.remove(thread) != nil
  }

  package func isManuallyUnread(_ thread: UUID) -> Bool { manualUnread.contains(thread) }

  /// Returns whether anything changed, so callers only write then.
  @discardableResult
  package mutating func setManuallyUnread(_ on: Bool, thread: UUID) -> Bool {
    on ? manualUnread.insert(thread).inserted : manualUnread.remove(thread) != nil
  }

  /// Clears every manually marked unread thread; returns whether anything changed.
  @discardableResult
  package mutating func clearManualUnread() -> Bool {
    guard !manualUnread.isEmpty else { return false }
    manualUnread.removeAll()
    return true
  }

  package func mergedUnread(with feedUnread: Set<UUID>) -> Set<UUID> {
    feedUnread.union(manualUnread)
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

/// Keeps a thread's manual unread mark from being cleared right away while it stays the selected
/// chat (for example when the command palette closes or the window refocuses), then releases it
/// once the user moves away so opening the thread again clears it.
package struct ManualUnreadHold: Equatable, Sendable {
  package private(set) var held: Set<UUID> = []

  package init() {}

  package mutating func hold(_ id: UUID, currentChat: UUID?) {
    if currentChat == id { held.insert(id) }
  }

  package mutating func release(_ id: UUID) {
    held.remove(id)
  }

  package mutating func clear() {
    held.removeAll()
  }

  package mutating func sync(currentChat: UUID?) {
    held = held.filter { $0 == currentChat }
  }

  package func shouldSkipClear(for id: UUID) -> Bool {
    held.contains(id)
  }
}

/// Cross-process store for `notification-state.json`: each change is a read-modify-write of the
/// latest file under a `flock`ed sibling `.lock`, replaced atomically, so two Walrus processes
/// don't overwrite each other's mutes or alerts.
package final class NotificationStateStore: @unchecked Sendable {
  package enum ModifyOutcome<T: Sendable>: Sendable {
    /// `state` is what is now on disk.
    case saved(state: NotificationState, value: T)
    /// Locking or writing failed; `onDisk` is what is still on disk.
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

  /// Safe without the lock because writes replace the file atomically.
  package func load() -> NotificationState {
    NotificationState.load(from: url)
  }

  package func loadAsync(_ completion: @escaping @Sendable (NotificationState) -> Void) {
    queue.async { [self] in
      completion(load())
    }
  }

  /// Call off the main thread. The file is rewritten only when `change` returns `changed` true.
  /// Returns nil when locking or writing fails.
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

  /// `modify` on this store's background queue.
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
