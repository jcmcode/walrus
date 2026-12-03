import Foundation

/// Names for the per-project status agent, in one place so renaming it is a one-line change.
public enum StatusFeature {
  public static let name = "Status"
  /// SF Symbol for the top-bar button, palette item and settings tab.
  public static let symbol = "checklist"
  /// Fence tag the agent ends its reply with.
  public static let fence = "walrus-status"
}

/// How a Status run goes: how often, which agent/model/effort, how much it reads and how long
/// it may take. `WalrusConfig.status.defaults` holds the default; a project may override it
/// (`ProjectStatus.settings`). On/off lives outside (`StatusConfig.enabled`,
/// `ProjectStatus.enabled`) so turning a project off doesn't need a copy of every setting.
public struct StatusSettings: Codable, Hashable, Sendable {
  /// Minutes between automatic runs; nil = manual only.
  public var intervalMinutes: Int?
  /// Skip an automatic run when no thread has had activity since the last one. Saves tokens.
  public var onlyWhenActive: Bool
  public var agent: String
  public var model: String?
  public var effort: String?
  /// Most threads one run reviews (`StatusDigest.Limits.maxThreads`). Threads waiting on a
  /// permission are picked first, then the most recent.
  public var maxThreads: Int
  /// How long a run may take before it is cancelled and reported as failed.
  public var timeoutMinutes: Int

  public static let defaultMaxThreads = 40
  public static let defaultTimeoutMinutes = 8

  /// Cheap and fast by default: the agent only reads a prepared digest and writes a short list.
  /// Sonnet, not Haiku: Claude Code runs Haiku as Sonnet in plan mode, which Status needs
  /// (`StatusAgentCheck.readOnlySubstitutes`), so "Haiku" would only be a label.
  public init(
    intervalMinutes: Int? = nil, onlyWhenActive: Bool = true,
    agent: String = "claude", model: String? = "sonnet", effort: String? = "low",
    maxThreads: Int = StatusSettings.defaultMaxThreads, timeoutMinutes: Int = StatusSettings.defaultTimeoutMinutes
  ) {
    self.intervalMinutes = intervalMinutes
    self.onlyWhenActive = onlyWhenActive
    self.agent = agent
    self.model = model
    self.effort = effort
    self.maxThreads = maxThreads
    self.timeoutMinutes = timeoutMinutes
  }

  /// Agent, model and effort back to the defaults, everything else kept ("Reset Agent to Default").
  public func resettingAgent() -> StatusSettings {
    var s = self
    let d = StatusSettings()
    (s.agent, s.model, s.effort) = (d.agent, d.model, d.effort)
    return s
  }

  private enum CodingKeys: String, CodingKey {
    case intervalMinutes, onlyWhenActive, agent, model, effort, maxThreads, timeoutMinutes
  }

  /// A mistyped field keeps its default so the rest of the config or project still loads.
  /// Numeric limits are clamped so hand edits just outside the range keep their intent.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = StatusSettings()
    // A zero or negative interval would mean "run constantly": treat it as manual.
    intervalMinutes = (try? c.decodeIfPresent(Int.self, forKey: .intervalMinutes)).flatMap { $0 > 0 ? $0 : nil }
    onlyWhenActive = (try? c.decodeIfPresent(Bool.self, forKey: .onlyWhenActive)) ?? d.onlyWhenActive
    let agent = (try? c.decodeIfPresent(String.self, forKey: .agent))?.trimmingCharacters(in: .whitespaces)
    self.agent = agent.flatMap { $0.isEmpty ? nil : $0 } ?? d.agent
    // The cheap default model is a Claude alias: another agent with no saved model uses its own.
    let fallbackModel = self.agent == d.agent ? d.model : nil
    model = StatusAgentCheck.effectiveModel(Self.optionalString(c, .model, default: fallbackModel), agent: self.agent)
    effort = Self.optionalString(c, .effort, default: d.effort)
    maxThreads = Self.bounded(c, .maxThreads, Self.maxThreadsRange) ?? d.maxThreads
    timeoutMinutes = Self.bounded(c, .timeoutMinutes, Self.timeoutRange) ?? d.timeoutMinutes
  }

  /// Valid limits include hand-edited values between the UI presets.
  public static let maxThreadsRange = 1...200
  public static let timeoutRange = 1...120

  private static func bounded(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys, _ range: ClosedRange<Int>) -> Int? {
    (try? c.decodeIfPresent(Int.self, forKey: key)).map { min(range.upperBound, max(range.lowerBound, $0)) }
  }

  /// An absent key keeps the cheap default; an explicit `null` means "the agent's own default"
  /// (what the encoder writes for nil, so a saved choice round-trips).
  private static func optionalString(
    _ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys, default d: String?
  ) -> String? {
    guard c.contains(key) else { return d }
    if (try? c.decodeNil(forKey: key)) == true { return nil }
    return (try? c.decode(String.self, forKey: key)) ?? d
  }

  /// Nil-valued optionals are written as explicit `null`, so "agent default" survives a
  /// round trip instead of turning back into the haiku/low default on the next load.
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encodeIfPresent(intervalMinutes, forKey: .intervalMinutes)
    try c.encode(onlyWhenActive, forKey: .onlyWhenActive)
    try c.encode(agent, forKey: .agent)
    try c.encode(model, forKey: .model)
    try c.encode(effort, forKey: .effort)
    try c.encode(maxThreads, forKey: .maxThreads)
    try c.encode(timeoutMinutes, forKey: .timeoutMinutes)
  }

  /// Interval choices offered in the UI (minutes; nil = manual).
  public static let intervalChoices: [Int?] = [nil, 15, 30, 60, 120, 240]
  public static let maxThreadsChoices = [10, 20, 40]
  public static let timeoutChoices = [2, 5, 8, 15]

  public static func intervalLabel(_ minutes: Int?) -> String {
    guard let m = minutes else { return "Manual only" }
    if m < 60 { return "Every \(m) minute\(m == 1 ? "" : "s")" }
    return m == 60 ? "Every hour" : m % 60 == 0 ? "Every \(m / 60) hours" : "Every \(m) minutes"
  }

  public var timeout: TimeInterval { TimeInterval(timeoutMinutes) * 60 }

  /// "Claude · sonnet · low", for the reset button, from the real defaults.
  public static var defaultAgentLabel: String {
    let d = StatusSettings()
    return (["Claude", d.model, d.effort] as [String?]).compactMap { $0 }.joined(separator: " · ")
  }
}

/// `WalrusConfig.status`: the master switch, the top-bar options, and the default run settings.
/// Stored flat (one JSON object) so a config written while the defaults were the whole value
/// (with `enabled` meaning "on for every project") still reads the same.
public struct StatusConfig: Codable, Hashable, Sendable {
  /// Master switch. Off: no top-bar button, palette item, schedule or runs; saved reports stay.
  public var enabled: Bool
  /// The top-bar checklist button (⌘K and Settings still reach Status when it is hidden).
  public var showButton: Bool
  /// The open-item count on that button.
  public var showBadge: Bool
  /// What every project uses unless it has its own settings.
  public var defaults: StatusSettings

  public init(enabled: Bool = true, showButton: Bool = true, showBadge: Bool = true, defaults: StatusSettings = StatusSettings()) {
    self.enabled = enabled
    self.showButton = showButton
    self.showBadge = showBadge
    self.defaults = defaults
  }

  private enum CodingKeys: String, CodingKey { case enabled, showButton, showBadge }

  /// Each field on its own: a wrong-typed one gets its default, the rest are kept.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = StatusConfig()
    enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled
    showButton = (try? c.decodeIfPresent(Bool.self, forKey: .showButton)) ?? d.showButton
    showBadge = (try? c.decodeIfPresent(Bool.self, forKey: .showBadge)) ?? d.showBadge
    defaults = (try? StatusSettings(from: decoder)) ?? d.defaults
  }

  public func encode(to encoder: Encoder) throws {
    try defaults.encode(to: encoder)
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(enabled, forKey: .enabled)
    try c.encode(showButton, forKey: .showButton)
    try c.encode(showBadge, forKey: .showBadge)
  }
}

/// A project's status state: on/off, an optional settings override and the last result.
public struct ProjectStatus: Codable, Hashable, Sendable {
  /// False turns Status off for this project; nil (the default) means on.
  public var enabled: Bool?
  /// Replaces the global settings for this project when set.
  public var settings: StatusSettings?
  public var report: StatusReport?
  /// When the last run started (finished or not), so a failing run isn't retried every tick.
  public var lastRun: Date?
  /// The newest thread activity the last successful run had seen.
  public var coveredActivity: Date?
  /// state.json's ISO-8601 dates lose fractions of a second. Keep the exact watermark
  /// so a later reply within the same second can trigger another scheduled run.
  public var coveredActivityPrecise: Double?
  package var activityWatermark: Date? {
    get { coveredActivityPrecise.map(Date.init(timeIntervalSince1970:)) ?? coveredActivity }
    set {
      coveredActivity = newValue
      coveredActivityPrecise = newValue?.timeIntervalSince1970
    }
  }
  /// Why the last run produced nothing (shown instead of a stale report's freshness).
  public var lastError: String?

  public init(
    enabled: Bool? = nil, settings: StatusSettings? = nil, report: StatusReport? = nil, lastRun: Date? = nil,
    coveredActivity: Date? = nil, lastError: String? = nil
  ) {
    self.enabled = enabled
    self.settings = settings
    self.report = report
    self.lastRun = lastRun
    self.coveredActivity = coveredActivity
    self.lastError = lastError
  }

  public var isOn: Bool { enabled != false }

  /// Earlier builds kept a project's on/off inside its settings override.
  private struct LegacyEnabled: Decodable { var enabled: Bool? }

  /// Never throws for a keyed object: each field that can't be read is dropped on its own, so a
  /// status written by another build can't take the project (and `Store.load()`) down with it.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    settings = try? c.decodeIfPresent(StatusSettings.self, forKey: .settings)
    enabled =
      c.contains(.enabled)
      ? try? c.decodeIfPresent(Bool.self, forKey: .enabled)
      : (try? c.decodeIfPresent(LegacyEnabled.self, forKey: .settings))?.enabled == false ? false : nil
    report = try? c.decodeIfPresent(StatusReport.self, forKey: .report)
    lastRun = try? c.decodeIfPresent(Date.self, forKey: .lastRun)
    coveredActivity = try? c.decodeIfPresent(Date.self, forKey: .coveredActivity)
    coveredActivityPrecise = try? c.decodeIfPresent(Double.self, forKey: .coveredActivityPrecise)
    lastError = try? c.decodeIfPresent(String.self, forKey: .lastError)
  }
}

/// When an automatic run is due, and how to say so.
public enum StatusSchedule {
  /// The interval has passed since the last run (or there never was one). Cheap: the scheduler
  /// checks this before it looks at any thread's activity.
  public static func intervalElapsed(_ settings: StatusSettings, lastRun: Date?, now: Date) -> Bool {
    guard let minutes = settings.intervalMinutes, minutes > 0 else { return false }
    guard let lastRun else { return true }
    return now.timeIntervalSince(lastRun) >= Double(minutes) * 60
  }

  /// Whether to start a run. Callers check the master and project switches first.
  /// - Parameters:
  ///   - lastRun: when the previous run started (nil = never).
  ///   - latestActivity: newest activity across the project's open threads (nil = no threads).
  ///   - coveredActivity: the newest activity the last successful run saw.
  public static func isDue(
    _ settings: StatusSettings, lastRun: Date?, latestActivity: Date?, coveredActivity: Date?, now: Date
  ) -> Bool {
    guard intervalElapsed(settings, lastRun: lastRun, now: now),
      let latestActivity  // no open threads: nothing to report on
    else { return false }
    if settings.onlyWhenActive, let coveredActivity, latestActivity <= coveredActivity { return false }
    return true
  }

  /// "Runs every 30 minutes while threads are changing." (no project context: Settings defaults).
  public static func summary(_ settings: StatusSettings) -> String {
    cadence(settings) + "."
  }

  /// The same with when the next run is expected, for one project.
  /// - Parameters:
  ///   - waitingForActivity: nothing changed since the last report, so an "only when active"
  ///     schedule is holding off.
  ///   - hasOpenThreads: every automatic run needs an open thread, even on a fixed schedule.
  ///   - time: formats the next run's clock time (injected so tests don't depend on the locale).
  public static func summary(
    _ settings: StatusSettings, lastRun: Date?, waitingForActivity: Bool, hasOpenThreads: Bool = true, now: Date,
    time: (Date) -> String = { $0.formatted(date: .omitted, time: .shortened) }
  ) -> String {
    guard let minutes = settings.intervalMinutes, minutes > 0 else { return cadence(settings) + "." }
    let next = lastRun.map { $0.addingTimeInterval(Double(minutes) * 60) } ?? now
    let when: String
    if !hasOpenThreads {
      when = "waiting for an open thread"
    } else if settings.onlyWhenActive && waitingForActivity {
      when = "next run after new thread activity"
    } else if next.timeIntervalSince(now) <= 60 {
      when = "next run within a minute"
    } else {
      when = "next run about \(time(next))"
    }
    return cadence(settings) + "; " + when + "."
  }

  private static func cadence(_ settings: StatusSettings) -> String {
    guard let minutes = settings.intervalMinutes, minutes > 0 else { return "Runs only when you click Run" }
    let label = StatusSettings.intervalLabel(minutes)
    return "Runs " + label.prefix(1).lowercased() + label.dropFirst()
      + (settings.onlyWhenActive ? " while threads are changing" : "")
  }
}

/// Whether an agent can run Status, for the inline warning in Settings. A run needs a plan or
/// read-only mode (`ThreadSession.preferredReadOnlyModeID`); without one the session fails
/// before sending anything (`failReadOnly`).
public enum StatusAgentCheck {
  /// Agents known to offer no read-only mode, for when they haven't advertised modes yet.
  static let knownWithoutReadOnly: Set<String> = ["agy"]

  /// Model families an agent runs as another model in its read-only mode. Claude Code upgrades
  /// Haiku to Sonnet in plan mode (seen with claude-agent-acp 0.113: the turn's usage reports
  /// claude-sonnet whichever order mode and model are set in, and the model option may still
  /// read "haiku"). Status can't run outside plan mode, so offering Haiku would mislabel cost.
  /// Matched as a family so the alias, pinned ids ("claude-haiku-4-5-…") and display names
  /// ("Haiku 4.5") all map.
  public static let readOnlySubstitutes: [String: [(family: String, model: String)]] = [
    "claude": [("haiku", "sonnet")]
  ]

  /// The model a read-only session really runs for this choice; saved Claude/Haiku settings
  /// (the old default) load as Sonnet, which is what those runs used.
  public static func effectiveModel(_ model: String?, agent: String) -> String? {
    guard let model else { return nil }
    return substitute(for: model, agent: agent) ?? model
  }

  /// Whether a model can't be used as itself in the agent's read-only mode.
  public static func isSubstituted(_ model: String, agent: String) -> Bool {
    substitute(for: model, agent: agent) != nil
  }

  private static func substitute(for model: String, agent: String) -> String? {
    let id = model.lowercased()
    return readOnlySubstitutes[agent]?.first { id.contains($0.family) }?.model
  }

  /// - Parameters:
  ///   - fallback: the agent a run would actually use (`AppModel.statusAgentSpec`).
  ///   - knownModes: modes an agent has advertised (nil when no session has reported them).
  public static func warning(
    agent: String, agents: [AgentSpec], fallback: AgentSpec?, knownModes: (String) -> [SessionChoice]?
  ) -> String? {
    let spec = agents.first { $0.id == agent }
    let name = spec?.name ?? agent
    if spec?.enabled != true {
      let state = spec == nil ? "isn't set up in Settings › Agents" : "is turned off in Settings › Agents"
      guard let fallback else { return "\(name) \(state), and no other agent is enabled." }
      return "\(name) \(state), so \(StatusFeature.name) runs on \(fallback.name) with its default model."
        + (cannotRun(fallback.id, knownModes) ? " \(fallback.name) can't run it either (no read-only mode)." : "")
    }
    if cannotRun(agent, knownModes) {
      return "\(name) has no plan or read-only mode, so it can't run \(StatusFeature.name). Pick another agent."
    }
    return nil
  }

  static func cannotRun(_ agent: String, _ knownModes: (String) -> [SessionChoice]?) -> Bool {
    if let modes = knownModes(agent), !modes.isEmpty {
      return ThreadSession.preferredReadOnlyModeID(in: modes) == nil
    }
    return knownWithoutReadOnly.contains(agent)
  }
}
