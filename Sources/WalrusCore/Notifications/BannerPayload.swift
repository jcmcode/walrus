import Foundation

/// What a system banner carries in `userInfo`, and what a click on it means. Kept apart from
/// UserNotifications so the rules that matter are tested: which prompts get Allow / Deny
/// buttons, and that a button can only ever answer the exact prompt it was shown for
/// (`BannerTickets`).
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

  /// The one-time options a banner may offer for `prompt`, or nil when it gets no buttons.
  /// Buttons are offered only when the prompt has exactly one allow-once and exactly one
  /// reject-once option (`IslandActivity.quickActions`), both carry non-empty ids, and each
  /// id occurs once across all of the prompt's options: "always allow" is never one click
  /// away, duplicate ids can't conflate Deny with Allow (or Allow Once with Allow Always),
  /// and a prompt with several variants is answered in the thread.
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

  /// A thread banner. `thread` is what a click opens; `session` is whose prompt the buttons
  /// answer (a subagent's banner is filed under its owning thread). It is actionable only
  /// with a `ticket` (see `BannerTickets`) for a prompt that has quick answers; the prompt's
  /// own id never travels, because it is not unique over time.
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
    /// Bring the thread forward (a click on the banner itself).
    case open(UUID, session: UUID? = nil)
    case openURL(String)
    /// Answer one prompt, in the background. `thread` is the banner's owning thread.
    case answer(session: UUID, thread: UUID, ticket: String, optionID: String)
    case showApp
    /// A button press the payload cannot back. Nothing happens: a malformed action is never
    /// turned into an answer, another session's answer, or a reason to come forward.
    case ignore
  }

  /// `action` is nil for a click on the banner body, which opens what the banner is about.
  /// Any other action must be Allow or Deny with every id present and well formed.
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
/// A banner outlives the prompt it was posted for, and a prompt's id is the adapter's
/// JSON-RPC request id: unique only among the requests pending at one moment, so after a
/// reconnect a different command can arrive under the same id with the same option ids.
/// Walrus therefore mints its own unguessable ticket each time it posts a banner with
/// buttons, and keeps (in memory only) the one live ticket per session together with the
/// exact prompt it was shown for. A button is honoured only when its ticket is that live
/// one, the session is still asking that very prompt, and the option is one of its
/// one-time answers. Anything else answers nothing. Banners left over from an earlier run
/// of the app have no live ticket at all.
package struct BannerTickets {
  private var live: [UUID: (ticket: String, prompt: PermissionPrompt)] = [:]

  package init() {}

  /// The ticket for a banner about `prompt`: the session's live one when it is already for
  /// this very prompt (the same notice replayed, a banner posted again), so the banner on
  /// screen keeps working; otherwise a new one, replacing whatever was live.
  package mutating func issue(session: UUID, prompt: PermissionPrompt) -> String {
    if let entry = live[session], entry.prompt == prompt { return entry.ticket }
    let ticket = UUID().uuidString
    live[session] = (ticket, prompt)
    return ticket
  }

  /// Whether a banner that can answer `prompt` is out for the session.
  package func isLive(session: UUID, prompt: PermissionPrompt) -> Bool { live[session]?.prompt == prompt }

  /// The session's banner is gone or no longer wanted: its ticket is dead.
  package mutating func revoke(session: UUID) { live[session] = nil }

  /// The session now asks `current` (nil: nothing). A ticket for any other prompt is dead;
  /// one for this prompt stays.
  package mutating func sync(session: UUID, current: PermissionPrompt?) {
    if let entry = live[session], entry.prompt != current { live[session] = nil }
  }

  /// Drop every ticket whose prompt is no longer the one its session asks: answered some
  /// other way, cancelled, or the session is gone. A ticket holds the whole prompt (tool
  /// input included), so it must not outlive it.
  package mutating func prune(current: (UUID) -> PermissionPrompt?) {
    guard !live.isEmpty else { return }
    live = live.filter { session, entry in current(session) == entry.prompt }
  }

  package var isEmpty: Bool { live.isEmpty }

  /// The option to answer `current` with, if `ticket` is the live one for exactly that
  /// prompt. A matching ticket is used up either way; a stale one leaves the live one
  /// alone, so the banner for the prompt pending now still answers it.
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

/// Lets a banner that is still being posted be called back. Posting waits on Notification
/// Center (settings, perhaps the permission dialog) off the main thread; if the thread is
/// opened or muted meanwhile, clearing finds nothing delivered yet and the banner would
/// appear afterwards. Each clear starts a new generation for its group, and a post goes
/// ahead only if its group's generation is still the one it started under.
package final class BannerGenerations: @unchecked Sendable {
  private let lock = NSLock()
  private var generations: [String: Int] = [:]

  package init() {}

  package func current(_ group: String) -> Int { lock.withLock { generations[group] ?? 0 } }

  package func invalidate(_ group: String) { lock.withLock { generations[group, default: 0] += 1 } }

  package func isCurrent(_ generation: Int, for group: String) -> Bool { current(group) == generation }
}

/// Request ids of system banners. Each posting gets its own id under the banner's identifier
/// (`identifier#n`, numbered per run), so a later run's numbers can repeat an earlier run's;
/// builds before that used the identifier itself.
package enum BannerRequestID {
  package static func make(_ identifier: String, sequence: Int) -> String { "\(identifier)#\(sequence)" }

  /// Whether `requestID` is a posting of the banner `identifier`, from this run or an earlier
  /// one. `thread.A` doesn't claim `thread.A.B` (a subagent's banner under the same thread).
  package static func belongs(_ requestID: String, to identifier: String) -> Bool {
    requestID == identifier || requestID.hasPrefix(identifier + "#")
  }
}
