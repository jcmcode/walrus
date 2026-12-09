import Foundation

/// What a system banner carries in `userInfo`, and what a click on it means. Kept apart from
/// UserNotifications so the rules that matter are tested: which prompts get Allow / Deny
/// buttons, and that a button can only ever answer the exact prompt it was shown for.
package enum BannerPayload {
  /// Category whose banners show the two buttons.
  package static let permissionCategory = "walrus.permission"
  package static let allowAction = "walrus.permission.allow"
  package static let denyAction = "walrus.permission.deny"

  private static let threadKey = "thread"
  private static let sessionKey = "session"
  private static let promptKey = "prompt"
  private static let allowKey = "allow"
  private static let denyKey = "deny"
  private static let urlKey = "url"

  /// A thread banner. `thread` is what a click opens; `session` is whose prompt the buttons
  /// answer (a subagent's banner is filed under its owning thread).
  /// Buttons are offered only when the prompt has exactly one allow-once and exactly one
  /// reject-once option (`IslandActivity.quickActions`): "always allow" is never one click
  /// away, and a prompt with several variants is answered in the thread.
  package static func thread(_ thread: UUID, session: UUID? = nil, prompt: PermissionPrompt? = nil)
    -> (userInfo: [String: String], actionable: Bool)
  {
    var info = [threadKey: thread.uuidString]
    guard let prompt else { return (info, false) }
    let quick = IslandActivity.quickActions(for: prompt)
    guard let allow = quick.allow, let deny = quick.deny else { return (info, false) }
    info[sessionKey] = (session ?? thread).uuidString
    info[promptKey] = prompt.id
    info[allowKey] = allow.id
    info[denyKey] = deny.id
    return (info, true)
  }

  package static func link(_ url: String) -> [String: String] { [urlKey: url] }

  package enum Response: Equatable {
    /// Bring the thread forward (a click on the banner itself).
    case open(UUID)
    case openURL(String)
    /// Answer one prompt, in the background. `thread` is the banner's owning thread.
    case answer(session: UUID, thread: UUID, promptID: String, optionID: String)
    case showApp
  }

  /// `action` is nil for a click on the banner body. An action the payload cannot back
  /// (missing ids, unknown action) falls back to opening the thread: never to an answer.
  package static func response(action: String?, userInfo: [AnyHashable: Any]) -> Response {
    func string(_ key: String) -> String? { userInfo[key] as? String }
    let thread = string(threadKey).flatMap(UUID.init(uuidString:))
    if let action, let thread, action == allowAction || action == denyAction,
      let prompt = string(promptKey), !prompt.isEmpty,
      let option = string(action == allowAction ? allowKey : denyKey), !option.isEmpty
    {
      let session = string(sessionKey).flatMap(UUID.init(uuidString:)) ?? thread
      return .answer(session: session, thread: thread, promptID: prompt, optionID: option)
    }
    if let thread { return .open(thread) }
    if let url = string(urlKey), let parsed = URL(string: url),
      parsed.scheme == "https" || parsed.scheme == "http"
    {
      return .openURL(url)
    }
    return .showApp
  }
}
