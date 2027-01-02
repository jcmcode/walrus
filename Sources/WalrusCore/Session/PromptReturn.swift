import Foundation

/// A prompt handed back to the composer because the agent never received it, or to be edited.
public struct ReturnedPrompt: Codable, Equatable, Sendable {
  /// Names this return (the id of the bubble that left the transcript). The host repeats a return
  /// until the window says it saved it, so each id is applied at most once. Nil only from older
  /// hosts.
  public var id: String?
  public var text: String
  public var attachments: [Attachment]

  public init(id: String? = nil, text: String, attachments: [Attachment] = []) {
    self.id = id
    self.text = text
    self.attachments = attachments
  }

  /// The composer draft after `returned` come back: they were written first, so they go before the
  /// text already there, in the order they were sent.
  public static func mergedDraft(_ draft: String?, returning returned: [ReturnedPrompt]) -> String {
    let parts = returned.map(\.text) + [draft ?? ""]
    return parts.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      .joined(separator: "\n\n")
  }

  /// `items` without the bubbles already returned to a draft (`receipts`), or nil when there are
  /// none. In-process the draft is written before the transcript, so a crash in between leaves the
  /// prompt in both.
  public static func withoutReturned(_ items: [ChatItem], receipts: Set<String>) -> [ChatItem]? {
    guard !receipts.isEmpty else { return nil }
    let kept = items.filter { !($0.kind == .user && receipts.contains($0.id)) }
    return kept.count == items.count ? nil : kept
  }

  /// The draft after an edit from `old` to `edited`, when the draft had been rewritten to `draft`
  /// from outside while the editor still showed `old`. Such a rewrite keeps `old` whole at the
  /// draft's start or end, so the edit replaces it there. Nil when it is at neither: the edit can't
  /// be placed without losing text.
  public static func rebase(edit edited: String, of old: String, onto draft: String) -> String? {
    if old == draft { return edited }
    if old.isEmpty {
      return draft.isEmpty || edited.isEmpty ? draft + edited : draft + "\n\n" + edited
    }
    if draft.hasSuffix(old) {
      let kept = String(draft.dropLast(old.count))
      // Everything typed was cleared (or sent): leave no dangling separator.
      if edited.isEmpty { return String(kept.reversed().drop { $0.isWhitespace }.reversed()) }
      return kept + edited
    }
    if draft.hasPrefix(old) { return edited + String(draft.dropFirst(old.count)) }
    return nil
  }
}

/// Returned prompts for one thread, as they cross from host to window.
struct PromptReturn: Codable {
  var thread: ThreadInfo
  var prompts: [ReturnedPrompt]
}

/// What one side of the session-host socket can do beyond protocol v1, by name.
///
/// Either side can be the older build, so each lists its features once per attach. Unknown names
/// are ignored; a side that predates the list supports none. An older host can't decode a new
/// `SessionAction`, so controls that need one are hidden (see `HostedThreadSession`).
package enum SessionHostFeature: String, CaseIterable, Sendable {
  /// Host: understands `SessionAction.unqueue` and reports `SessionPresentation.queuedIDs`.
  case queueEditing
  /// Host: understands `SessionAction.retry` and reports `SessionPresentation.retryItemID`.
  case retry
  /// Window: reads `SessionDelivery.returned`.
  case promptReturn
  /// Window: saves each returned prompt before answering `host/returned`, and skips one it already
  /// saved. Host: keeps a return on file and resends it until that receipt; understands
  /// `SessionAction.retry`'s error id and `host/quit`'s `returns`. Without it the host keeps a
  /// dropped queue's bubbles rather than removing text nobody would provably put back.
  case returnReceipts
  /// Host: every `PermissionPrompt.id` is unique to one prompt, so an answer held a while (a
  /// notification banner) can't match a later one. Older hosts use adapter request ids, which recur
  /// after a reconnect: the window offers no deferred answers there.
  case uniquePromptIDs
  /// Window: reads `SessionDelivery.setupNotices`.
  case worktreeSetupNotices
  /// Host: names a sent prompt's bubble after `host/action`'s `submission` id, queues each id only
  /// once, and lists it in `SessionDelivery.accepted`. The window keeps the prompt in its outbox
  /// until then (`DraftStore.addSubmission`).
  case submissionIDs
  /// Host: understands `SessionAction.steer` and reports `SessionPresentation.steerableIDs`.
  case steering
  /// Host: understands `SessionAction.switchAgent`, preserves `ThreadInfo.pendingAgentHandoff` and
  /// sends the handoff with the next prompt (`AgentHandoff`).
  case agentSwitch
  /// Host: understands `host/prepareWorktreeRemoval`, and `host/delete` waits for a running
  /// `finish_agent_worktree remove`. Window: reads `SessionDelivery.worktreeRemovedNotices`.
  case worktreeControl
  /// Host: understands `host/lookUpOptions`.
  case optionsLookup
  /// Window: runs the browser commands of `BrowserCommand.isPageTool`.
  case browserPageTools
  /// Host reads mcp-servers.json locally on each Chat and Terminal UI launch.
  case sharedMCP
  /// Host: reconciles project skills before launching an adapter, including host-created subagents.
  case projectSkills
  /// Host: runs a remote project's agents on its device. One without it would start them on this
  /// Mac, in the project's empty anchor folder.
  case remoteDevices
  /// Window: reads `SessionChange.patches`, and answers one that doesn't fit with `host/drain`'s
  /// `resync`. Host: understands `resync`.
  case subagentPatches
  /// Host: understands `SessionAction.approveAll` and reports `SessionPresentation.approvesAll`.
  case approveAll

  package static let all = allCases.map(\.rawValue)
}

/// "Worked 3m 12s" and the ticking label beside "Working…".
public enum TurnDuration {
  /// Longer than this is not a turn but a damaged saved value.
  public static let longest: TimeInterval = 366 * 24 * 3600

  /// Nil for a value that can't be a duration: a saved `worked` is read from disk, so it isn't
  /// trusted to fit an `Int`.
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
