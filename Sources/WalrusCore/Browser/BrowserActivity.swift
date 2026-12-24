import Foundation

/// One thing the agent did in the browser, for the pane's status line and its recent list.
public struct BrowserActivity: Identifiable, Equatable, Sendable {
  public enum State: Equatable, Sendable {
    case running, done
    /// With what the agent was told.
    case failed(String)
  }

  public let id: Int
  public let text: String
  public let date: Date
  public internal(set) var state = State.running

  public var failed: Bool {
    if case .failed = state { return true }
    return false
  }
}

/// The agent's latest actions in one browser. In memory only, and it ends with the page: it is
/// for following along, not a record.
public struct BrowserActivityLog: Equatable, Sendable {
  public static let limit = 50
  /// Oldest first.
  public private(set) var entries: [BrowserActivity] = []
  private var nextID = 0

  public init() {}

  /// Returns the id to finish it with. Cut, because an address or a selector can be any length.
  public mutating func start(_ text: String, date: Date = Date()) -> Int {
    nextID += 1
    entries.append(BrowserActivity(id: nextID, text: BrowserEvents.clip(text, 300), date: date))
    if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    return nextID
  }

  /// `reply` is what the agent got back; an error's first line says why it failed.
  public mutating func finish(_ id: Int, _ reply: BrowserReply) {
    guard let i = entries.lastIndex(where: { $0.id == id }) else { return }
    guard reply.isError else { return entries[i].state = .done }
    let line = reply.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    let reason = line.hasPrefix("Error: ") ? String(line.dropFirst(7)) : line
    entries[i].state = .failed(BrowserEvents.clip(reason, 300))
  }
}
