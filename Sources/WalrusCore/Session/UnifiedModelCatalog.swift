import Foundation

/// What the unified chat's model picker lists: every available agent with its known models, so one
/// menu picks both.
///
/// A live session's own list is the freshest; other agents show what an earlier session advertised
/// (`AgentOffer`), or a single default entry when they never ran.
public enum UnifiedModelCatalog {
  public struct Entry: Hashable, Sendable, Identifiable {
    public var agent: String
    public var agentName: String
    /// Nil starts the agent on its own default.
    public var model: String?
    public var name: String
    public var detail: String?

    public var id: String { agent + "\u{1F}" + (model ?? "") }

    public init(agent: String, agentName: String, model: String?, name: String, detail: String? = nil) {
      self.agent = agent
      self.agentName = agentName
      self.model = model
      self.name = name
      self.detail = detail
    }
  }

  public struct Group: Hashable, Sendable, Identifiable {
    public var agent: String
    public var name: String
    public var entries: [Entry]
    public var id: String { agent }

    public init(agent: String, name: String, entries: [Entry]) {
      self.agent = agent
      self.name = name
      self.entries = entries
    }
  }

  /// A running thread's live model state. An empty `models` falls back to cached `AgentOffer`s only
  /// until the session is connected.
  public struct LiveSession: Hashable, Sendable {
    public var agent: String
    /// Shown when `agent` is not in `agents` (defaults to `agent`).
    public var agentName: String?
    public var models: [SessionChoice]
    public var isConnected: Bool
    /// Included as an entry even when the session's list omits it, so the menu has a checked row.
    public var currentModel: String?

    public init(
      agent: String,
      agentName: String? = nil,
      models: [SessionChoice],
      isConnected: Bool = true,
      currentModel: String? = nil
    ) {
      self.agent = agent
      self.agentName = agentName
      self.models = models
      self.isConnected = isConnected
      self.currentModel = currentModel
    }
  }

  /// Shown when an agent's models are unknown or it advertises no default entry.
  public static let defaultModelName = "Default model"

  /// The id some agents (such as Claude Code) advertise for their default model.
  public static let defaultModelID = "default"

  /// One group per distinct agent in `agents` order (first wins on duplicate ids).
  ///
  /// - `liveSession` replaces its agent's cached offer, and gets a group even when absent from
  ///   `agents` (one that was later turned off).
  /// - `includeDefault` prepends a `model: nil` entry to every agent (new-chat picker). A model
  ///   advertised as `"default"` becomes that entry, so two defaults are never shown.
  public static func groups(
    agents: [(id: String, name: String)],
    offers: [AgentOffer],
    liveSession live: LiveSession? = nil,
    includeDefault: Bool = false
  ) -> [Group] {
    var seenAgents = Set<String>()
    var orderedAgents: [(id: String, name: String)] = []
    for agent in agents where !agent.id.isEmpty && seenAgents.insert(agent.id).inserted {
      orderedAgents.append(agent)
    }
    if let live, !live.agent.isEmpty, seenAgents.insert(live.agent).inserted {
      let name = nonEmpty(live.agentName) ?? live.agent
      orderedAgents.append((id: live.agent, name: name))
    }

    return orderedAgents.map { agent in
      let offer = offers.first { $0.id == agent.id }
      let isLive = live?.agent == agent.id
      let cached = (offer?.models ?? []).filter { !$0.id.isEmpty }
      let rawModels: [SessionChoice]
      if let live, isLive {
        let current = live.models.filter { !$0.id.isEmpty }
        rawModels = current.isEmpty && !live.isConnected ? cached : current
      } else {
        rawModels = cached
      }

      var seenModels = Set<String>()
      let uniqueModels = rawModels.filter { seenModels.insert($0.id).inserted }

      func entry(_ choice: SessionChoice) -> Entry {
        Entry(agent: agent.id, agentName: agent.name, model: choice.id, name: choice.name, detail: choice.detail)
      }
      var entries: [Entry]
      if includeDefault {
        let advertisedDefault = uniqueModels.first { $0.id == defaultModelID }
        let leading = Entry(
          agent: agent.id,
          agentName: agent.name,
          model: nil,
          name: nonEmpty(advertisedDefault?.name) ?? defaultModelName,
          detail: advertisedDefault?.detail)
        entries = [leading] + uniqueModels.filter { $0.id != defaultModelID }.map(entry)
      } else {
        entries = uniqueModels.map(entry)
      }

      if isLive, let current = live?.currentModel, !current.isEmpty,
        !entries.contains(where: { isSelected($0, agent: agent.id, model: current) })
      {
        let name = nonEmpty(offer?.models.first { $0.id == current }?.name)
          ?? (current == defaultModelID ? defaultModelName : current)
        let currentEntry = Entry(agent: agent.id, agentName: agent.name, model: current, name: name)
        entries.insert(currentEntry, at: includeDefault ? 1 : 0)
      }

      if entries.isEmpty {
        entries = [Entry(agent: agent.id, agentName: agent.name, model: nil, name: defaultModelName)]
      }

      return Group(agent: agent.id, name: agent.name, entries: entries)
    }
  }

  /// Treats `nil` and `"default"` as the same choice: a group never contains both.
  public static func isSelected(_ entry: Entry, agent: String, model: String?) -> Bool {
    guard entry.agent == agent else { return false }
    return (entry.model ?? defaultModelID) == (nonEmpty(model) ?? defaultModelID)
  }

  private static func nonEmpty(_ s: String?) -> String? { s?.isEmpty == false ? s : nil }

  /// Resolves `nil` and `"default"` against the agent's own default entry, so the button label
  /// always agrees with the checked row.
  public static func modelName(_ model: String?, agent: String, in groups: [Group]) -> String {
    let entries = groups.first { $0.agent == agent }?.entries ?? []
    guard let model, !model.isEmpty else {
      return entries.first { $0.model == nil }?.name
        ?? entries.first { $0.model == defaultModelID }?.name
        ?? defaultModelName
    }
    if let match = entries.first(where: { $0.model == model }) { return match.name }
    if model == defaultModelID, let fallback = entries.first(where: { $0.model == nil }) {
      return fallback.name
    }
    return model
  }

  /// What choosing `entry` does in a thread that already runs `threadAgent`. Another agent's model
  /// continues the thread there (`ThreadSession.switchAgent`), then picks the model; nil keeps that
  /// agent's default.
  public enum Action: Equatable, Sendable {
    case none
    case setModel(String)
    case switchAgent(agent: String, model: String?)
  }

  public static func action(for entry: Entry, threadAgent: String, currentModel: String?) -> Action {
    let model = nonEmpty(entry.model)
    guard entry.agent == threadAgent else { return .switchAgent(agent: entry.agent, model: model) }
    guard let model, model != currentModel else { return .none }
    return .setModel(model)
  }

  /// The launch picks after switching the composer to `entry`; a mode or effort the target doesn't
  /// offer falls back to the default.
  ///
  /// Pass `fromAgent` (the agent `current` belongs to) whenever it might differ: its mode and
  /// effort are dropped first, so they can't leak onto an agent that shares an id (`"auto"`,
  /// `"high"`).
  public static func launch(
    choosing entry: Entry,
    from current: ThreadLaunchOptions,
    fromAgent: String? = nil,
    offer: AgentOffer?
  ) -> ThreadLaunchOptions {
    var next = (fromAgent == nil || fromAgent == entry.agent) ? current : ThreadLaunchOptions()
    next.model = nonEmpty(entry.model)
    let targetOffer = offer?.id == entry.agent ? offer : nil
    return next.normalized(for: targetOffer)
  }
}
