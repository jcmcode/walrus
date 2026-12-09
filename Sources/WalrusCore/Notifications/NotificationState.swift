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

  package init() {}

  package init(from decoder: Decoder) throws {
    let c = try? decoder.container(keyedBy: CodingKeys.self)
    alerted = (try? c?.decodeIfPresent([String: Double].self, forKey: .alerted)) ?? [:]
  }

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
  package mutating func check(_ snapshots: [UsageSnapshot], now: Date = Date()) -> [Alert] {
    let now = now.timeIntervalSince1970
    var out: [Alert] = []
    for snap in snapshots {
      for g in snap.gauges {
        let reset = g.resetsAt.map { max($0.timeIntervalSince1970, 1) }
        if let reset, reset <= now { continue }
        let key = "\(snap.agent)/\(g.label)"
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

  package func save(to url: URL) {
    guard let data = try? JSONEncoder().encode(self) else { return }
    try? FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: url, options: .atomic)
  }
}
