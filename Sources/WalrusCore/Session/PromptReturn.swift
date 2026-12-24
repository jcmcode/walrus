import Foundation

/// A prompt handed back to the composer because the agent never received it: the turn was
/// stopped or the agent died while it waited in the queue, or the user chose to edit it.
public struct ReturnedPrompt: Codable, Equatable, Sendable {
  /// Names this return (the id of the bubble that left the transcript). The session host
  /// sends a return again until the window says it saved it, so whatever takes one applies
  /// each id at most once. Nil only from a host that predates receipts.
  public var id: String?
  public var text: String
  public var attachments: [Attachment]

  public init(id: String? = nil, text: String, attachments: [Attachment] = []) {
    self.id = id
    self.text = text
    self.attachments = attachments
  }

  /// The composer draft after `returned` come back. They were written before whatever is
  /// being typed now, so they go first, in the order they were sent; the text already in
  /// the composer is kept after them.
  public static func mergedDraft(_ draft: String?, returning returned: [ReturnedPrompt]) -> String {
    let parts = returned.map(\.text) + [draft ?? ""]
    return parts.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      .joined(separator: "\n\n")
  }

  /// `items` without the bubbles of prompts already returned to a draft (`receipts`, the
  /// returned-prompt ids `DraftStore` keeps), or nil when there are none. An in-process
  /// session writes the draft before the transcript that dropped those bubbles, so a crash
  /// in between leaves the prompt in both; the cached transcript loses it on the next load.
  public static func withoutReturned(_ items: [ChatItem], receipts: Set<String>) -> [ChatItem]? {
    guard !receipts.isEmpty else { return nil }
    let kept = items.filter { !($0.kind == .user && receipts.contains($0.id)) }
    return kept.count == items.count ? nil : kept
  }

  /// The draft after an edit that turned `old` into `edited`, made while the draft had
  /// already been rewritten to `draft` from outside (prompts returned ahead of it, or text
  /// inserted after it) and the editor still showed `old`. Such a rewrite keeps `old`
  /// whole at the draft's end or start, so the edit replaces it there. Nil when `old` is
  /// at neither: the edit can't be placed without losing part of one of them.
  public static func rebase(edit edited: String, of old: String, onto draft: String) -> String? {
    if old == draft { return edited }
    if old.isEmpty {
      // Nothing was typed before: the rewrite is all there is, and the edit follows it.
      return draft.isEmpty || edited.isEmpty ? draft + edited : draft + "\n\n" + edited
    }
    if draft.hasSuffix(old) {
      let kept = String(draft.dropLast(old.count))
      // Everything typed was cleared (or sent): no separator left dangling after the rest.
      if edited.isEmpty { return String(kept.reversed().drop { $0.isWhitespace }.reversed()) }
      return kept + edited
    }
    if draft.hasPrefix(old) { return edited + String(draft.dropFirst(old.count)) }
    return nil
  }
}

/// Returned prompts for one thread, as they cross from the session host to the window.
struct PromptReturn: Codable {
  var thread: ThreadInfo
  var prompts: [ReturnedPrompt]
}

/// What one side of the session-host socket can do beyond protocol v1, by name.
///
/// The host and the window are separate processes and an update replaces only the window
/// at first, so either can be the older build. `hostBuild` only says the builds differ; it
/// can't say what the other side understands. So each side lists its features once per
/// attach: the host in the attach reply (`SessionDelivery.features`), the window in the
/// attach request (`features`). Both fields are optional and unknown names are ignored, so
/// a side that predates the list reads as supporting none of them.
///
/// It matters because an older host fails to decode a `SessionAction` case it doesn't know
/// and answers with an error: the window must not send one. Controls that need a newer
/// host are hidden instead (see `HostedThreadSession`).
package enum SessionHostFeature: String, CaseIterable, Sendable {
  /// Host: understands `SessionAction.unqueue` and reports `SessionPresentation.queuedIDs`.
  case queueEditing
  /// Host: understands `SessionAction.retry` and reports `SessionPresentation.retryItemID`.
  case retry
  /// Window: reads `SessionDelivery.returned`.
  case promptReturn
  /// Window: saves each returned prompt before answering with `host/returned`, and skips
  /// one it already saved. Host: keeps a return, and sends it again to the next window,
  /// until that receipt arrives; understands `SessionAction.retry`'s error id and
  /// `host/quit`'s `returns`. Without it from the window the host drops a stopped queue the
  /// old way (bubbles kept) rather than removing text nobody would provably put back.
  case returnReceipts
  /// Host: every `PermissionPrompt.id` it reports is unique to that one prompt, so an
  /// answer the window held for a while (a notification banner) can't match a later
  /// prompt. A host without it uses the adapter's request ids, which recur after a
  /// reconnect: the window offers no deferred answers there.
  case uniquePromptIDs
  /// Window: reads `SessionDelivery.setupNotices` (subagent worktree setup failures and
  /// fork-PR skips).
  case worktreeSetupNotices
  /// Host: names a sent prompt's bubble after `host/action`'s `submission` id (so any
  /// later return of it carries that id), queues an id it already has only once, and
  /// lists the id in the reply's `SessionDelivery.accepted` once queued. The window then
  /// keeps the prompt in its outbox until it sees that (`DraftStore.addSubmission`).
  case submissionIDs
  /// Host: understands `SessionAction.steer` and reports `SessionPresentation.steerableIDs`.
  case steering
  /// Host: understands `SessionAction.switchAgent`, keeps `ThreadInfo.pendingAgentHandoff`
  /// and sends the handoff with the next prompt (`AgentHandoff`).
  case agentSwitch
  /// Host: understands `host/prepareWorktreeRemoval`, and `host/delete` waits for a
  /// `finish_agent_worktree remove` of the thread still under way. Window: reads
  /// `SessionDelivery.worktreeRemovedNotices`.
  case worktreeControl
  /// Host: understands `host/lookUpOptions`.
  case optionsLookup
  /// Window: runs the browser commands of `BrowserCommand.isPageTool`.
  case browserPageTools
  /// Host reads mcp-servers.json locally on each Chat and Terminal UI launch.
  case sharedMCP
  /// Reconciles project skills before launching an adapter, including host-created subagents.
  case projectSkills
  /// Host: runs a remote project's agents on its device (`SessionRoute`). A host without it
  /// would start them on this Mac, in the project's empty anchor folder.
  case remoteDevices

  package static let all = allCases.map(\.rawValue)
}

/// "Worked 3m 12s" and the ticking label beside "Working…".
public enum TurnDuration {
  /// Longer than this is not a turn but a damaged saved value.
  public static let longest: TimeInterval = 366 * 24 * 3600

  /// Nil for a value that can't be a duration (negative, not finite, absurdly long): the
  /// caller shows nothing. A saved `worked` is read from disk, so it is not trusted to
  /// fit an `Int`.
  public static func label(_ seconds: TimeInterval) -> String? {
    guard seconds.isFinite, seconds >= 0, seconds <= longest,
      let total = Int(exactly: seconds.rounded(.down))
    else { return nil }
    let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
    if h > 0 { return "\(h)h \(String(format: "%02d", m))m" }
    if m > 0 { return "\(m)m \(String(format: "%02d", s))s" }
    return "\(s)s"
  }
}
