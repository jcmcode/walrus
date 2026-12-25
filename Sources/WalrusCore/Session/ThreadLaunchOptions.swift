import Foundation

/// Picks from the New Thread sheet; nil means "Default". Written onto the new `ThreadInfo` as saved
/// preferences, which `ThreadSession` validates and applies before the first prompt.
public struct ThreadLaunchOptions: Codable, Hashable, Sendable {
  public var model: String?
  public var mode: String?
  public var effort: String?
  /// The agent's other settings by option id (Claude's `ultracode`, `fast`, …), only those picked.
  /// Optional so launches remembered by older builds still decode.
  public var settings: [String: String]?

  public init(
    model: String? = nil, mode: String? = nil, effort: String? = nil, settings: [String: String]? = nil
  ) {
    self.model = model
    self.mode = mode
    self.effort = effort
    self.settings = settings
  }

  public var isDefault: Bool {
    model == nil && mode == nil && effort == nil && (settings ?? [:]).isEmpty
  }

  /// Nil goes back to the agent's default.
  public mutating func setSetting(_ id: String, _ value: String?) {
    var all = settings ?? [:]
    all[id] = value
    settings = all.isEmpty ? nil : all
  }

  /// Drop picks the agent doesn't offer. With nothing known about the agent, everything resets.
  public func normalized(for offer: AgentOffer?) -> ThreadLaunchOptions {
    guard let offer else { return ThreadLaunchOptions() }
    var o = self
    if let m = o.model, !offer.models.contains(where: { $0.id == m }) {
      // A pick remembered from when Cursor's settings were part of the model id.
      let bare = ThreadSession.modelWithoutParameters(m)
      o.model = offer.models.first { $0.id == bare }?.id
      if o.model != nil {
        for (key, value) in ThreadSession.modelParameters(m) {
          if ThreadSession.isEffortKey(key), key != "thinking" { o.effort = o.effort ?? value }
          else if o.settings?[key] == nil { o.setSetting(key, value) }
        }
      }
    }
    if let md = o.mode, !offer.modes.contains(where: { $0.id == md }) { o.mode = nil }
    if let e = o.effort, !offer.efforts(for: o.model).contains(e) { o.effort = nil }
    let offered = offer.settings(for: o.model)
    let kept = (o.settings ?? [:]).filter { id, value in
      offered.contains { $0.id == id && $0.choices.contains { $0.id == value } }
    }
    o.settings = kept.isEmpty ? nil : kept
    return o
  }

  /// Untouched fields stay as they are.
  public func apply(to thread: inout ThreadInfo) {
    if let model { thread.model = model }
    if let mode { thread.mode = mode }
    var s = thread.settings ?? [:]
    for (id, value) in settings ?? [:] { s[id] = value }
    if let effort { s["effort"] = effort }  // matched to the agent's own effort option on connect
    if !s.isEmpty { thread.settings = s }
  }
}
