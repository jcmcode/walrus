import Foundation

/// Model / mode / effort picked in the New Thread sheet before the session exists.
///
/// Nil means "Default" (no override). They are written onto the new `ThreadInfo`
/// as its saved preferences, which `ThreadSession` already re-applies (validated
/// against what the agent really offers) as soon as it connects and before the
/// first prompt is sent — the same path a pick in the chat pickers takes while
/// disconnected. Nothing new is persisted: `ThreadInfo` keeps its existing fields.
public struct ThreadLaunchOptions: Codable, Hashable, Sendable {
  public var model: String?
  public var mode: String?
  public var effort: String?

  public init(model: String? = nil, mode: String? = nil, effort: String? = nil) {
    self.model = model
    self.mode = mode
    self.effort = effort
  }

  public var isDefault: Bool { model == nil && mode == nil && effort == nil }

  /// Drop picks the agent doesn't offer (after switching agent or model). With nothing
  /// known about the agent, everything resets to Default.
  public func normalized(for offer: AgentOffer?) -> ThreadLaunchOptions {
    guard let offer else { return ThreadLaunchOptions() }
    var o = self
    if let m = o.model, !offer.models.contains(where: { $0.id == m }) { o.model = nil }
    if let md = o.mode, !offer.modes.contains(where: { $0.id == md }) { o.mode = nil }
    if let e = o.effort, !offer.efforts(for: o.model).contains(e) { o.effort = nil }
    return o
  }

  /// Save the picks as the thread's preferences. Untouched fields stay as they are.
  public func apply(to thread: inout ThreadInfo) {
    if let model { thread.model = model }
    if let mode { thread.mode = mode }
    if let effort {
      var s = thread.settings ?? [:]
      s["effort"] = effort  // matched to the agent's own effort option on connect
      thread.settings = s
    }
  }
}
