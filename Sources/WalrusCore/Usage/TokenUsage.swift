import Foundation

/// Tokens as they are billed. The four input kinds never overlap, whatever the agent's own
/// log counts together.
public struct TokenCounts: Equatable, Sendable {
  public var input = 0
  public var cached = 0
  public var cacheWrite = 0
  public var cacheWriteHour = 0
  /// Includes reasoning, which every vendor bills as output.
  public var output = 0

  public init(input: Int = 0, cached: Int = 0, cacheWrite: Int = 0, cacheWriteHour: Int = 0, output: Int = 0) {
    self.input = input
    self.cached = cached
    self.cacheWrite = cacheWrite
    self.cacheWriteHour = cacheWriteHour
    self.output = output
  }

  /// Input that wasn't served from the cache.
  public var newInput: Int { input + cacheWrite + cacheWriteHour }
  public var prompt: Int { newInput + cached }
  public var total: Int { prompt + output }

  public static func += (a: inout TokenCounts, b: TokenCounts) {
    a.input += b.input
    a.cached += b.cached
    a.cacheWrite += b.cacheWrite
    a.cacheWriteHour += b.cacheWriteHour
    a.output += b.output
  }
}

/// One model request read from an agent's log.
public struct TokenEvent: Equatable, Sendable {
  /// Names the request across files and re-reads, so it is only ever counted once.
  public var key: String
  public var date: Date
  public var model: String
  public var project: String
  public var fast = false
  public var tokens: TokenCounts
}

/// A day's requests that share an agent, model, project and price.
public struct TokenUsageRow: Equatable, Sendable {
  public var day: Date
  public var agent: String
  public var model: String
  public var project: String
  public var fast: Bool
  /// The largest `ModelPrice.promptTiers` size these requests' prompts were all above.
  public var promptAbove: Int
  public var tokens: TokenCounts

  public init(day: Date, agent: String, model: String, project: String, fast: Bool = false, promptAbove: Int = 0, tokens: TokenCounts) {
    self.day = day
    self.agent = agent
    self.model = model
    self.project = project
    self.fast = fast
    self.promptAbove = promptAbove
    self.tokens = tokens
  }

  /// At API list prices; nil when the model has no public price.
  public var cost: Double? { ModelPrice.of(model, on: day)?.cost(tokens, fast: fast, promptAbove: promptAbove) }
}

public enum TokenUsageRange: String, CaseIterable, Sendable {
  case week, month, quarter, all

  public var title: String {
    switch self {
    case .week: "7 days"
    case .month: "30 days"
    case .quarter: "90 days"
    case .all: "All"
    }
  }

  var days: Int? {
    switch self {
    case .week: 7
    case .month: 30
    case .quarter: 90
    case .all: nil
    }
  }
}

public enum TokenUsageGrouping: String, CaseIterable, Sendable {
  case model, agent, project
}

/// What the usage page shows for one period.
public struct TokenUsageReport: Sendable {
  public struct Group: Identifiable, Equatable, Sendable {
    public var id: String
    /// The agent behind most of it, for the row's mark.
    public var agent: String
    public var tokens = TokenCounts()
    /// nil: nothing in the group has a public price.
    public var cost: Double?
  }

  public struct Bar: Identifiable, Equatable, Sendable {
    public var start: Date
    public var agent: String
    public var tokens = 0
    public var cost = 0.0
    public var id: String { "\(agent)-\(start.timeIntervalSince1970)" }
  }

  public private(set) var tokens = TokenCounts()
  public private(set) var cost = 0.0
  /// Agents with usage in the period, in the order the chart stacks them.
  public private(set) var agents: [String] = []
  public private(set) var bars: [Bar] = []
  /// How much time one bar covers.
  public private(set) var unit: Calendar.Component = .day
  /// The dates the chart spans, empty days included.
  public private(set) var span: ClosedRange<Date>
  /// Models left out of `cost`.
  public private(set) var unpriced: [String] = []
  private let rows: [TokenUsageRow]

  public var isEmpty: Bool { rows.isEmpty }

  public init(_ all: [TokenUsageRow], range: TokenUsageRange, now: Date = Date(), calendar: Calendar = .current) {
    let today = calendar.startOfDay(for: now)
    let first: Date
    if let days = range.days {
      first = calendar.date(byAdding: .day, value: 1 - days, to: today) ?? today
    } else {
      first = min(today, all.map(\.day).min() ?? today)
    }
    rows = all.filter { $0.day >= first }
    let length = calendar.dateComponents([.day], from: first, to: today).day ?? 0
    let unit: Calendar.Component = length <= 31 ? .day : length <= 200 ? .weekOfYear : .month
    self.unit = unit
    func start(_ d: Date) -> Date { calendar.dateInterval(of: unit, for: d)?.start ?? d }
    let end = calendar.dateInterval(of: unit, for: today)?.end ?? today
    span = start(first)...max(end, start(first))

    var byBar: [String: Bar] = [:]
    var missing: [String: Int] = [:]
    for r in rows {
      tokens += r.tokens
      var bar = Bar(start: start(r.day), agent: r.agent)
      bar = byBar[bar.id] ?? bar
      bar.tokens += r.tokens.total
      if let c = r.cost {
        cost += c
        bar.cost += c
      } else {
        missing[r.model, default: 0] += r.tokens.total
      }
      byBar[bar.id] = bar
    }
    // A fixed order, so a period with different leaders doesn't restack the chart.
    let order = AgentSpec.defaults.map(\.id)
    func rank(_ a: String) -> Int { order.firstIndex(of: a) ?? order.count }
    func before(_ a: String, _ b: String) -> Bool { (rank(a), a) < (rank(b), b) }
    agents = Set(rows.map(\.agent)).sorted(by: before)
    bars = byBar.values.sorted { $0.start != $1.start ? $0.start < $1.start : before($0.agent, $1.agent) }
    unpriced = missing.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
  }

  /// Costliest first, then groups without a price by size.
  public func groups(by grouping: TokenUsageGrouping) -> [Group] {
    var found: [String: Group] = [:]
    var share: [String: [String: Int]] = [:]
    for r in rows {
      let id = switch grouping {
      case .model: r.model
      case .agent: r.agent
      case .project: r.project
      }
      var g = found[id] ?? Group(id: id, agent: r.agent)
      g.tokens += r.tokens
      if let c = r.cost { g.cost = (g.cost ?? 0) + c }
      found[id] = g
      share[id, default: [:]][r.agent, default: 0] += r.tokens.total
    }
    return found.values.map { g in
      var g = g
      g.agent = share[g.id]?.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? g.agent
      return g
    }
    .sorted { ($0.cost ?? -1, $0.tokens.total, $1.id) > ($1.cost ?? -1, $1.tokens.total, $0.id) }
  }
}

public enum TokenUsageText {
  /// "950", "12.3K", "4.5M", "51.2B".
  public static func tokens(_ n: Int) -> String {
    for (size, unit) in [(1e9, "B"), (1e6, "M"), (1e3, "K")] where Double(n) >= size * 0.9995 {
      let v = Double(n) / size
      return String(format: v < 99.95 ? "%.1f" : "%.0f", v) + unit
    }
    return "\(n)"
  }

  public static func dollars(_ d: Double) -> String {
    if d > 0, d < 0.01 { return "<$0.01" }
    return d.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")).precision(.fractionLength(d < 1000 ? 2 : 0)))
  }

  /// "claude-opus-5-5" as "Claude Opus 5.5", "gpt-6.3-astra" as "GPT-6.3 Astra".
  public static func model(_ id: String) -> String {
    var words: [String] = []
    for part in id.split(separator: "-").map(String.init) {
      let isNumber = part.allSatisfy { $0.isNumber || $0 == "." }
      if isNumber, let last = words.last, last.allSatisfy({ $0.isNumber || $0 == "." }) {
        words[words.count - 1] = last + "." + part
      } else if isNumber, words == ["GPT"] {
        words = ["GPT-" + part]
      } else {
        words.append(part == "gpt" ? "GPT" : part.prefix(1).uppercased() + part.dropFirst())
      }
    }
    return words.joined(separator: " ")
  }

  /// The project a session's folder belongs to. Worktrees count toward their repository.
  public static func project(_ path: String) -> String {
    var parts = path.split(separator: "/").map(String.init)
    let home = Paths.home.split(separator: "/").map(String.init)
    if parts == home || parts.isEmpty { return "Home folder" }
    if let i = parts.firstIndex(where: { $0.hasSuffix(".worktrees") && $0 != ".worktrees" }) {
      return String(parts[i].dropLast(".worktrees".count))
    }
    // <repo>/.claude/worktrees/<name>
    if let i = parts.firstIndex(of: "worktrees"), i >= 2, parts[i - 1] == ".claude" { parts = Array(parts[..<(i - 1)]) }
    return parts.last ?? path
  }
}
