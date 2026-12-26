import Foundation

public struct AppNotification: Codable, Identifiable, Hashable, Sendable {
  public enum Kind: String, Codable, Sendable {
    case finished, needsInput, error, ci, review, github, usage
  }

  public var id: UUID
  public var kind: Kind
  public var title: String
  public var body: String
  public var threadID: UUID?
  /// Agent id, for the logo.
  public var agent: String?
  /// For non-thread events (GitHub item URL).
  public var url: String?
  public var date: Date
  public var read: Bool
  /// Set for what a session itself reports (needs input, finished, error), whose body differs every
  /// time: `NotificationFeed.add` keeps one unread entry per thread and kind. Optional so older
  /// feeds still load.
  public var threadEvent: Bool?
  /// The source session when not `threadID` itself: a subagent's event is filed under its owner,
  /// and seeing that subagent settles this entry without opening the owner.
  public var sessionID: UUID?

  public init(
    id: UUID = UUID(), kind: Kind, title: String, body: String = "", threadID: UUID? = nil,
    agent: String? = nil, url: String? = nil, date: Date = Date(), read: Bool = false,
    threadEvent: Bool? = nil, sessionID: UUID? = nil
  ) {
    self.id = id
    self.kind = kind
    self.title = title
    self.body = body
    self.threadID = threadID
    self.agent = agent
    self.url = url
    self.date = date
    self.read = read
    self.threadEvent = threadEvent
    self.sessionID = sessionID
  }
}

/// Capped, newest first.
public struct NotificationFeed: Codable, Equatable, Sendable {
  public static let cap = 100
  public private(set) var items: [AppNotification] = []

  public init(items: [AppNotification] = []) { self.items = Array(items.prefix(Self.cap)) }

  public var unread: Int { items.reduce(0) { $0 + ($1.read ? 0 : 1) } }

  /// What the sidebar marks, and "next thread needing attention" visits after permissions and
  /// errors.
  public var unreadThreadIDs: Set<UUID> {
    Set(items.lazy.filter { !$0.read }.compactMap(\.threadID))
  }

  /// A repeat of an unread event refreshes its entry. A session's own events (`threadEvent`) have
  /// differing bodies, so a thread keeps one unread entry per kind and source session. Everything
  /// else matches on title and body, so different things said about one thread keep their own
  /// entries.
  public mutating func add(_ n: AppNotification) {
    let collapses = n.threadEvent == true && n.threadID != nil
    if let i = items.firstIndex(where: {
      !$0.read && $0.kind == n.kind && $0.threadID == n.threadID
        && (collapses
          ? $0.threadEvent == true && $0.sessionID == n.sessionID : $0.title == n.title && $0.body == n.body)
    }) {
      var e = items.remove(at: i)
      e.title = n.title
      e.body = n.body
      e.agent = n.agent
      e.date = n.date
      e.threadEvent = n.threadEvent
      items.insert(e, at: 0)
    } else {
      items.insert(n, at: 0)
    }
    if items.count > Self.cap { items.removeLast(items.count - Self.cap) }
  }

  public mutating func markRead(_ id: UUID) {
    if let i = items.firstIndex(where: { $0.id == id }) { items[i].read = true }
  }

  public mutating func markRead(thread: UUID) {
    for i in items.indices where items[i].threadID == thread { items[i].read = true }
  }

  public mutating func markAllRead() {
    for i in items.indices { items[i].read = true }
  }

  public mutating func clear() { items = [] }

  /// Deleted threads' entries could be neither read nor opened. False when there were none.
  @discardableResult
  public mutating func remove(threads: Set<UUID>) -> Bool {
    let before = items.count
    // A subagent's entries are filed under its owner, with itself as the session.
    items.removeAll { $0.threadID.map(threads.contains) == true || $0.sessionID.map(threads.contains) == true }
    return items.count != before
  }

  /// Each newest first.
  public func grouped(now: Date = Date(), calendar: Calendar = .current)
    -> (today: [AppNotification], earlier: [AppNotification])
  {
    let sorted = items.sorted { $0.date > $1.date }
    return (
      sorted.filter { calendar.isDate($0.date, inSameDayAs: now) },
      sorted.filter { !calendar.isDate($0.date, inSameDayAs: now) }
    )
  }

  // MARK: Persistence

  public static func load(from url: URL) -> NotificationFeed {
    guard let data = try? Data(contentsOf: url) else { return NotificationFeed() }
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    return (try? dec.decode(NotificationFeed.self, from: data)) ?? NotificationFeed()
  }

  public func save(to url: URL) {
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    guard let data = try? enc.encode(self) else { return }
    try? FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: url, options: .atomic)
  }
}

public enum GitHubChanges {
  public struct Change: Equatable, Sendable {
    public var kind: AppNotification.Kind
    public var title: String
    public var body: String
    public var url: String
  }

  /// PRs in both feeds: CI result flips and review decisions.
  public static func diff(old: [GitHubItem], new: [GitHubItem]) -> [Change] {
    let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    var out: [Change] = []
    for n in new where n.kind == .pullRequest {
      guard let o = before[n.id] else { continue }
      let title = "#\(n.number) \(n.title)"
      if o.ci != n.ci, n.ci == .failing || n.ci == .passing {
        out.append(
          Change(
            kind: .ci, title: title,
            body: n.ci == .failing ? "CI failing" : "CI passing", url: n.url))
      }
      if o.reviewDecision != n.reviewDecision, let d = n.reviewDecision,
        d == "APPROVED" || d == "CHANGES_REQUESTED"
      {
        out.append(
          Change(
            kind: .review, title: title,
            body: d == "APPROVED" ? "Approved" : "Changes requested", url: n.url))
      }
    }
    return out
  }
}
