import Foundation

/// What the unified chat's model picker lists: every available agent with the models it
/// is known to offer, so one menu picks the harness and the model together and each model
/// reads with the agent that runs it.
///
/// Models come from two places. A live session's own list is the freshest for its agent;
/// every other agent shows what it advertised on an earlier session (`AgentOffer`). An
/// agent that has never run a session has no known models, so it gets a single entry that
/// starts it on its own default model.
public enum UnifiedModelCatalog {
  public struct Entry: Hashable, Sendable, Identifiable {
    public var agent: String
    public var agentName: String
    /// Nil starts the agent on whatever model it defaults to.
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

  /// A running thread's live model state, so its section reflects the active session rather
  /// than stale cached offers.
  ///
  /// When `isConnected` is `false` (before the session's first ACP setup arrives), an empty
  /// `models` list falls back to cached `AgentOffer`s so the user can still pick models.
  /// Once connected, an empty `models` list is authoritative: the agent exposes no model
  /// choices right now and must not show stale offers from an earlier run.
  public struct LiveSession: Hashable, Sendable {
    public var agent: String
    /// Display name used when `agent` is not in `agents` (defaults to `agent`).
    public var agentName: String?
    public var models: [SessionChoice]
    /// False only while the session has not connected yet and may fall back to cached offers.
    public var isConnected: Bool
    /// The thread's active model id; included as an entry when the session's list omits it
    /// so the menu still shows a checked row for what the thread is running.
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

  /// The name an agent's own default model shows under when its models aren't known yet or
  /// it does not advertise its own default entry.
  public static let defaultModelName = "Default model"

  /// The model id some agents (such as Claude Code) advertise for their own default model.
  public static let defaultModelID = "default"

  /// One group per distinct agent in `agents` order (first entry wins on duplicate ids).
  ///
  /// - `live` replaces the cached offer for its agent whenever it carries any valid model
  ///   ids. If `live.models` is empty, it falls back to `offers` only when `liveConnected` is
  ///   `false` (the session has not connected yet); a connected session with an empty model
  ///   list is authoritative so stale offers don't reappear.
  /// - If `live` belongs to an agent absent from `agents` (for instance, a thread on an
  ///   agent that was later turned off), a group is still appended for it using
  ///   `liveAgentName` (defaulting to `live.agent`).
  /// - `includeDefault` prepends a leading `model: nil` default entry to every agent's
  ///   section (for the new-chat picker). When an agent already advertises a model with id
  ///   `"default"`, that choice becomes the single leading `model: nil` entry so two defaults
  ///   are never shown.
  /// - `liveCurrentModel`, when non-empty and absent from the live agent's entries, is added
  ///   so the menu can still show a checked row for the thread's active model.
  public static func groups(
    agents: [(id: String, name: String)],
    offers: [AgentOffer],
    live: (agent: String, models: [SessionChoice])? = nil,
    liveAgentName: String? = nil,
    liveConnected: Bool = true,
    liveCurrentModel: String? = nil,
    includeDefault: Bool = false
  ) -> [Group] {
    var seenAgents = Set<String>()
    var orderedAgents: [(id: String, name: String)] = []
    for agent in agents where !agent.id.isEmpty && seenAgents.insert(agent.id).inserted {
      orderedAgents.append(agent)
    }
    if let live, !live.agent.isEmpty, seenAgents.insert(live.agent).inserted {
      let name = liveAgentName.flatMap { $0.isEmpty ? nil : $0 } ?? live.agent
      orderedAgents.append((id: live.agent, name: name))
    }

    return orderedAgents.map { agent in
      let offer = offers.first { $0.id == agent.id }
      let isLive = live?.agent == agent.id
      let rawModels: [SessionChoice]
      if let live, isLive {
        let validLive = live.models.filter { !$0.id.isEmpty }
        if !validLive.isEmpty {
          rawModels = validLive
        } else if liveConnected {
          rawModels = []
        } else {
          rawModels = (offer?.models ?? []).filter { !$0.id.isEmpty }
        }
      } else {
        rawModels = (offer?.models ?? []).filter { !$0.id.isEmpty }
      }

      var seenModels = Set<String>()
      let uniqueModels = rawModels.filter { seenModels.insert($0.id).inserted }

      var entries: [Entry]
      if includeDefault {
        let advertisedDefault = uniqueModels.first { $0.id == defaultModelID }
        let leading = Entry(
          agent: agent.id,
          agentName: agent.name,
          model: nil,
          name: advertisedDefault.flatMap { $0.name.isEmpty ? nil : $0.name } ?? defaultModelName,
          detail: advertisedDefault?.detail)
        let rest = uniqueModels.filter { $0.id != defaultModelID }.map {
          Entry(agent: agent.id, agentName: agent.name, model: $0.id, name: $0.name, detail: $0.detail)
        }
        entries = [leading] + rest
      } else {
        entries = uniqueModels.map {
          Entry(agent: agent.id, agentName: agent.name, model: $0.id, name: $0.name, detail: $0.detail)
        }
      }

      if isLive, let current = liveCurrentModel, !current.isEmpty,
        !entries.contains(where: { isSelected($0, agent: agent.id, model: current) })
      {
        let offerName = offer?.models.first { $0.id == current }?.name
        let name = offerName.flatMap { $0.isEmpty ? nil : $0 }
          ?? (current == defaultModelID ? defaultModelName : current)
        let currentEntry = Entry(agent: agent.id, agentName: agent.name, model: current, name: name)
        if includeDefault, entries.first?.model == nil {
          entries.insert(currentEntry, at: 1)
        } else {
          entries.insert(currentEntry, at: 0)
        }
      }

      if entries.isEmpty {
        entries = [Entry(agent: agent.id, agentName: agent.name, model: nil, name: defaultModelName)]
      }

      return Group(agent: agent.id, name: agent.name, entries: entries)
    }
  }

  /// Convenience wrapper accepting a `LiveSession` value for callers with a running or
  /// connecting thread.
  public static func groups(
    agents: [(id: String, name: String)],
    offers: [AgentOffer],
    liveSession: LiveSession?,
    includeDefault: Bool = false
  ) -> [Group] {
    groups(
      agents: agents,
      offers: offers,
      live: liveSession.map { (agent: $0.agent, models: $0.models) },
      liveAgentName: liveSession?.agentName,
      liveConnected: liveSession?.isConnected ?? true,
      liveCurrentModel: liveSession?.currentModel,
      includeDefault: includeDefault)
  }

  /// Whether `entry` represents the currently active `(agent, model)` choice. Treats `nil`
  /// and `"default"` as the same default choice because a group never contains both.
  public static func isSelected(_ entry: Entry, agent: String, model: String?) -> Bool {
    guard entry.agent == agent else { return false }
    let target = model.flatMap { $0.isEmpty ? nil : $0 }
    if entry.model == target { return true }
    if (entry.model == nil && target == defaultModelID) || (entry.model == defaultModelID && target == nil) {
      return true
    }
    return false
  }

  /// The model's display name, or the default label when it is unknown or unset. Resolves
  /// `nil` and `"default"` against whichever default entry the agent's group contains so the
  /// button label always agrees with the checked menu row.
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

  /// What choosing `entry` does in a thread that already runs `threadAgent`. A model of
  /// another agent continues the same thread on that agent (`ThreadSession.switchAgent`:
  /// a fresh session that gets a text record of the chat), then picks that model; nil keeps
  /// the new agent's default.
  public enum Action: Equatable, Sendable {
    case none
    case setModel(String)
    case switchAgent(agent: String, model: String?)
  }

  public static func action(for entry: Entry, threadAgent: String, currentModel: String?) -> Action {
    let model = entry.model.flatMap { $0.isEmpty ? nil : $0 }
    guard entry.agent == threadAgent else { return .switchAgent(agent: entry.agent, model: model) }
    guard let model, model != currentModel else { return .none }
    return .setModel(model)
  }

  /// The launch picks after switching the new-chat composer to `entry`: the model is the
  /// entry's, and any mode or effort the target agent/model doesn't offer falls back to the
  /// default.
  ///
  /// Pass `fromAgent` (the agent `current` belongs to) whenever `current` might come from a
  /// different agent: if `fromAgent != entry.agent`, `current`'s mode and effort are dropped
  /// first so one agent's choices can never leak onto another that happens to share an id
  /// (such as `"auto"` or `"high"`). Without `fromAgent`, callers must pass only options that
  /// already belong to `entry.agent` (or `.init()`).
  public static func launch(
    choosing entry: Entry,
    from current: ThreadLaunchOptions,
    fromAgent: String? = nil,
    offer: AgentOffer?
  ) -> ThreadLaunchOptions {
    var next = (fromAgent == nil || fromAgent == entry.agent) ? current : ThreadLaunchOptions()
    next.model = entry.model.flatMap { $0.isEmpty ? nil : $0 }
    let targetOffer = offer?.id == entry.agent ? offer : nil
    return next.normalized(for: targetOffer)
  }
}
