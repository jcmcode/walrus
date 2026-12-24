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

  /// Console messages and requests share one numbering, so its order is the order they happened
  /// in. Requests that worked are routine, and only listed under Network.
  public static func lines(
    console: [BrowserConsoleEntry], requests: [BrowserRequestRecord], filter: BrowserLogFilter
  ) -> [BrowserLogLine] {
    let messages = filter == .network ? [] : console.filter { filter == .all || $0.level == "error" }
    let calls = filter == .network ? requests : requests.filter(\.isFailure)
    let lines = messages.map { BrowserLogLine(id: $0.id, date: $0.date, level: $0.level, text: $0.text, isError: $0.level == "error") }
      + calls.map { BrowserLogLine(id: $0.id, date: $0.date, level: "network", text: $0.line, isError: $0.isFailure) }
    return lines.sorted { $0.id < $1.id }
  }
}
