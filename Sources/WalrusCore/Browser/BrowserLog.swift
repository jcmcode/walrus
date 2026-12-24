import Foundation

public struct BrowserConsoleEntry: Identifiable, Equatable, Sendable {
  public let id: Int
  public let date: Date
  /// `log`, `info`, `warn`, `error`, `debug`, or Walrus's own `navigation` and `dialog`.
  public let level: String
  public let text: String
  /// Something the page did that the agent didn't ask for and can't otherwise see (a dialog,
  /// a popup loaded here, an ignored download): the action's reply lists it.
  public var notable = false

  public init(id: Int, date: Date, level: String, text: String, notable: Bool = false) {
    self.id = id
    self.date = date
    self.level = level
    self.text = text
    self.notable = notable
  }

  public var isError: Bool { level == "error" }
}

/// What the pane's console list shows.
public enum BrowserLogFilter: String, CaseIterable, Sendable {
  case all, errors, network

  public var title: String { rawValue.capitalized }
}

/// One row of that list: a console message or a finished request.
public struct BrowserLogLine: Identifiable, Equatable, Sendable {
  public let id: Int
  public let date: Date
  /// A console level, or `network`.
  public let level: String
  public let text: String
  public let isError: Bool
}

/// What one page logged and requested. The page writes nearly all of it, so it is never more
/// than the page's word, and a page can write a great deal: the hooks limit how much gets here,
/// and this decides what is kept. Counts are worked out when it changes, because the status line
/// asks for them on every redraw.
public struct BrowserLogBook: Equatable, Sendable {
  public enum Item: Equatable, Sendable {
    case message(BrowserConsoleEntry)
    case request(BrowserRequestRecord)
  }

  public static let maxMessages = 500
  public static let maxRequests = 200

  /// Oldest first, like `requests`; both share one numbering.
  public private(set) var messages: [BrowserConsoleEntry] = []
  public private(set) var requests: [BrowserRequestRecord] = []
  /// Console errors and failed requests.
  public private(set) var errorCount = 0
  /// What `lines(.all)` lists.
  public private(set) var lineCount = 0
  /// The page sent more at once than was let through. Kept for each list, until that list is
  /// cleared or another page opens, so one noisy second isn't held against everything after it.
  public private(set) var missedMessages = false
  public private(set) var missedRequests = false

  public init() {}

  public var isEmpty: Bool { messages.isEmpty && requests.isEmpty }

  public mutating func missed(requests: Bool) {
    if requests { missedRequests = true } else { missedMessages = true }
  }

  /// Whether something `lines(filter)` would list is missing.
  public func isIncomplete(_ filter: BrowserLogFilter) -> Bool {
    missedRequests || (filter != .network && missedMessages)
  }

  /// Another page opened: what is missing was the last one's.
  public mutating func startPage() {
    missedMessages = false
    missedRequests = false
  }

  public mutating func append(_ items: [Item]) {
    for item in items {
      switch item {
      case .message(let m): messages.append(m)
      case .request(let r): requests.append(r)
      }
    }
    Self.trim(&messages, to: Self.maxMessages, date: \.date, matters: \.isError)
    Self.trim(&requests, to: Self.maxRequests, date: \.date, matters: \.isFailure)
    count()
  }

  /// Requests that worked are routine, and only listed under Network.
  public func lines(_ filter: BrowserLogFilter) -> [BrowserLogLine] {
    let shown = filter == .network ? [] : messages.filter { filter == .all || $0.isError }
    let calls = filter == .network ? requests : requests.filter(\.isFailure)
    var out: [BrowserLogLine] = []
    out.reserveCapacity(shown.count + calls.count)
    var next = calls.startIndex
    func add(_ r: BrowserRequestRecord) {
      out.append(BrowserLogLine(id: r.id, date: r.date, level: "network", text: r.line, isError: r.isFailure))
    }
    for m in shown {
      while next < calls.endIndex, calls[next].id < m.id {
        add(calls[next])
        next += 1
      }
      out.append(BrowserLogLine(id: m.id, date: m.date, level: m.level, text: m.text, isError: m.isError))
    }
    calls[next...].forEach(add)
    return out
  }

  /// Removes what `lines(filter)` lists and nothing else.
  public mutating func clear(_ filter: BrowserLogFilter) {
    switch filter {
    case .all:
      messages.removeAll()
      requests.removeAll(where: \.isFailure)
    case .errors:
      messages.removeAll(where: \.isError)
      requests.removeAll(where: \.isFailure)
    case .network: requests.removeAll()
    }
    count()
  }

  /// `browser_console` with `clear`: the newest `n` messages, which are the ones it showed.
  public mutating func removeNewestMessages(_ n: Int) {
    messages.removeLast(min(n, messages.count))
    count()
  }

  private mutating func count() {
    let failed = requests.reduce(0) { $0 + ($1.isFailure ? 1 : 0) }
    if messages.isEmpty { missedMessages = false }
    if requests.isEmpty { missedRequests = false }
    errorCount = failed + messages.reduce(0) { $0 + ($1.isError ? 1 : 0) }
    lineCount = failed + messages.count
  }

  /// Down to `limit`. Routine entries go first, oldest first, while they fill more than half. After
  /// that the errors are thinned out where they are thickest: a loop writes hundreds in one
  /// second, and the lone failure from a minute earlier, which may be the cause, stays. Within a
  /// second the first ones stay, for the same reason.
  static func trim<T>(_ list: inout [T], to limit: Int, date: (T) -> Date, matters: (T) -> Bool) {
    var excess = list.count - limit
    guard excess > 0 else { return }
    let routine = list.reduce(0) { $0 + (matters($1) ? 0 : 1) }
    var drop = min(excess, max(0, routine - limit / 2))
    excess -= drop
    list.removeAll { item in
      guard drop > 0, !matters(item) else { return false }
      drop -= 1
      return true
    }
    guard excess > 0 else { return }
    func second(_ item: T) -> Int { Int(date(item).timeIntervalSinceReferenceDate.rounded(.down)) }
    var perSecond: [Int: Int] = [:]
    for item in list where matters(item) { perSecond[second(item), default: 0] += 1 }
    var fewer: [Int: Int] = [:]
    for _ in 0..<excess {
      guard let (busiest, n) = perSecond.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }), n > 0 else { break }
      perSecond[busiest] = n - 1
      fewer[busiest, default: 0] += 1
    }
    var keep = perSecond
    list.removeAll { item in
      guard matters(item), fewer[second(item)] != nil else { return false }
      let left = keep[second(item), default: 0]
      keep[second(item)] = left - 1
      return left <= 0
    }
  }
}
