import Foundation

/// What a system banner carries in `userInfo`, and what a click on it means. Apart from
/// UserNotifications so the safety rules are tested: which prompts get Allow / Deny, and that a
/// button only answers the exact prompt it was shown for (`BannerTickets`).
package enum BannerPayload {
  /// Category whose banners show the two buttons.
  package static let permissionCategory = "walrus.permission"
  package static let allowAction = "walrus.permission.allow"
  package static let denyAction = "walrus.permission.deny"

  private static let threadKey = "thread"
  private static let sessionKey = "session"
  private static let ticketKey = "ticket"
  private static let allowKey = "allow"
  private static let denyKey = "deny"
  private static let urlKey = "url"

  /// The one-time options a banner may offer, or nil for no buttons. Each must be the prompt's only
  /// one of its kind (`IslandActivity.quickActions`) with a non-empty id that occurs once, so Deny
  /// can't be conflated with Allow, or Allow Once with Allow Always.
  package static func quickAnswers(for prompt: PermissionPrompt?) -> (allow: PermissionOption, deny: PermissionOption)? {
    guard let prompt else { return nil }
    let quick = IslandActivity.quickActions(for: prompt)
    guard let allow = quick.allow, let deny = quick.deny,
      !allow.id.isEmpty, !deny.id.isEmpty,
      prompt.options.filter({ $0.id == allow.id }).count == 1,
      prompt.options.filter({ $0.id == deny.id }).count == 1
    else { return nil }
    return (allow, deny)
  }

  /// `thread` is what a click opens; `session` is whose prompt the buttons answer (a subagent's
  /// banner is filed under its owning thread). Actionable only with a `ticket` for a prompt that
  /// has quick answers; the prompt's own id never travels, because it is not unique over time.
  package static func thread(
    _ thread: UUID, session: UUID? = nil, prompt: PermissionPrompt? = nil, ticket: String? = nil
  ) -> (userInfo: [String: String], actionable: Bool) {
    var info = [threadKey: thread.uuidString]
    if let session, session != thread { info[sessionKey] = session.uuidString }
    guard let ticket, !ticket.isEmpty, let quick = quickAnswers(for: prompt) else { return (info, false) }
    info[sessionKey] = (session ?? thread).uuidString
    info[ticketKey] = ticket
    info[allowKey] = quick.allow.id
    info[denyKey] = quick.deny.id
    return (info, true)
  }

  package static func link(_ url: String) -> [String: String] { [urlKey: url] }

  package enum Response: Equatable {
    /// A click on the banner itself.
    case open(UUID, session: UUID? = nil)
    case openURL(String)
    /// In the background. `thread` is the banner's owning thread.
    case answer(session: UUID, thread: UUID, ticket: String, optionID: String)
    case showApp
    /// A press the payload can't back never becomes an answer or a reason to come forward.
    case ignore
  }

  /// Nil `action` is a click on the body. Any other must be Allow or Deny with every id present and
  /// well formed.
  package static func response(action: String?, userInfo: [AnyHashable: Any]) -> Response {
    func string(_ key: String) -> String? { userInfo[key] as? String }
    let thread = string(threadKey).flatMap(UUID.init(uuidString:))
    if let action {
      guard action == allowAction || action == denyAction, let thread,
        let session = string(sessionKey).flatMap(UUID.init(uuidString:)),
        let ticket = string(ticketKey), !ticket.isEmpty,
        let option = string(action == allowAction ? allowKey : denyKey), !option.isEmpty
      else { return .ignore }
      return .answer(session: session, thread: thread, ticket: ticket, optionID: option)
    }
    if let thread { return .open(thread, session: string(sessionKey).flatMap(UUID.init(uuidString:))) }
    if let url = string(urlKey), let parsed = URL(string: url),
      parsed.scheme == "https" || parsed.scheme == "http"
    {
      return .openURL(url)
    }
    return .showApp
  }
}

/// Which permission banner may still answer, per session.
///
/// A banner outlives its prompt, whose id can be the adapter's JSON-RPC request id, reused by a
/// different command after a reconnect. So each banner with buttons gets an unguessable ticket, and
/// only one is live per session, in memory, with the exact prompt it was shown for. A button counts
/// only when its ticket is live, the session still asks that very prompt, and the option is one of
/// its one-time answers.
package struct BannerTickets {
  private var live: [UUID: (ticket: String, prompt: PermissionPrompt)] = [:]

  package init() {}

  /// The session's live ticket when it is already for this very prompt, so the banner on screen
  /// keeps working; otherwise a new one, replacing whatever was live.
  package mutating func issue(session: UUID, prompt: PermissionPrompt) -> String {
    if let entry = live[session], entry.prompt == prompt { return entry.ticket }
    let ticket = UUID().uuidString
    live[session] = (ticket, prompt)
    return ticket
  }

  package func isLive(session: UUID, prompt: PermissionPrompt) -> Bool { live[session]?.prompt == prompt }

  /// The session now asks `current` (nil: nothing). A ticket for any other prompt is dead.
  package mutating func sync(session: UUID, current: PermissionPrompt?) {
    if let entry = live[session], entry.prompt != current { live[session] = nil }
  }

  /// Drop every ticket whose prompt its session no longer asks: a ticket holds the whole prompt
  /// (tool input included), so it must not outlive it.
  package mutating func prune(current: (UUID) -> PermissionPrompt?) {
    guard !live.isEmpty else { return }
    live = live.filter { session, entry in current(session) == entry.prompt }
  }

  package var isEmpty: Bool { live.isEmpty }

  /// The option to answer `current` with, if `ticket` is live for exactly that prompt. A matching
  /// ticket is used up either way; a stale one leaves the live one alone.
  package mutating func redeem(
    session: UUID, ticket: String, optionID: String, current: PermissionPrompt?
  ) -> PermissionOption? {
    guard let entry = live[session], entry.ticket == ticket else { return nil }
    live[session] = nil
    guard let current, current == entry.prompt, let quick = BannerPayload.quickAnswers(for: current) else {
      return nil
    }
    return [quick.allow, quick.deny].first { $0.id == optionID }
  }
}

/// Lets a banner that is still being posted be called back. Posting waits on Notification Center
/// off the main thread, so clearing meanwhile finds nothing delivered yet. A replacement
/// advances just its own identifier. A group clear invalidates every session in the group.
package final class BannerGenerations: @unchecked Sendable {
  private let lock = NSLock()
  private var generations: [String: Int] = [:]

  package init() {}

  package func current(_ group: String) -> Int { lock.withLock { generations[group] ?? 0 } }

  @discardableResult
  package func invalidate(_ key: String) -> Int {
    lock.withLock {
      let next = (generations[key] ?? 0) + 1
      generations[key] = next
      return next
    }
  }

  package func isCurrent(_ generation: Int, for group: String) -> Bool { current(group) == generation }
}

/// Request ids are `identifier#n`, numbered per run, so a later run can repeat an earlier one's;
/// older builds used the identifier itself.
package enum BannerRequestID {
  package static func make(_ identifier: String, sequence: Int) -> String { "\(identifier)#\(sequence)" }

  /// From this run or an earlier one. `thread.A` doesn't claim `thread.A.B` (a subagent's banner
  /// under the same thread).
  package static func belongs(_ requestID: String, to identifier: String) -> Bool {
    requestID == identifier || requestID.hasPrefix(identifier + "#")
  }
}
