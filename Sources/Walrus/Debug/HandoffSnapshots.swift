import SwiftUI
import WalrusCore

/// Handoff sheet: the setup step (path, agents, fresh worktree) and the review step
/// (editable brief, Start). No agent runs; the draft is filled in directly.
@MainActor enum HandoffSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let project = Project(name: "walrus", path: "/tmp/walrus")
    r.model.config.agents = AgentSpec.defaults
    r.model.previewInstalledAgents(Set(AgentSpec.defaults.map(\.id)))
    r.model.projects = [project]

    let source = ThreadInfo(
      projectID: project.id, agent: "claude", title: "Fix login redirect loop",
      cwd: project.path, branch: "fix/login-loop", isWorktree: true)

    let setup = HandoffDraft(source: source, recipient: "codex", summarizer: "claude")
    setup.sourceBranch = source.branch
    setup.canCreateWorktree = true
    setup.newWorktree = true
    r.shot("handoff-setup", CGSize(width: 480, height: 470)) {
      HandoffSheet(draft: setup)
    }

    let review = HandoffDraft(source: source, recipient: "codex", summarizer: "claude")
    review.sourceBranch = source.branch
    review.canCreateWorktree = true
    review.phase = .review
    review.brief = """
      The login redirect loops when the session cookie is missing.

      Pick up on fix/login-loop:
      - Session restore returns nil and routes back to /login
      - Add a regression test for the missing-cookie case
      """
    r.shot("handoff-review", CGSize(width: 480, height: 590)) {
      HandoffSheet(draft: review)
    }

    // Mid-thread agent switch: the confirmation sheet with a measured handoff, and the
    // transcript row before and after the next message carried it.
    r.model.threads = [source]
    let rows = [
      ChatItem(kind: .user, text: "The login page loops back to itself when the cookie is missing."),
      ChatItem(kind: .assistant, text: "Session restore returns nil and routes back to /login. I'll add a guard."),
    ]
    let request = AgentSwitchRequest(threadID: source.id, from: "claude", to: "codex")
    request.preview = AgentHandoff.context(items: rows, thread: source, from: "Claude", to: "Codex")
    request.previewLoaded = true
    r.shot("agent-switch-sheet", CGSize(width: 500, height: 640)) {
      AgentSwitchSheet(request: request)
    }
    var pending = AgentSwitchNote(from: "claude", fromName: "Claude", to: "codex", toName: "Codex")
    var sent = pending
    sent.sentRows = 41
    sent.totalRows = 58
    pending.sentRows = nil
    func row(_ note: AgentSwitchNote) -> ChatItem {
      var item = ChatItem(kind: .info, text: AgentHandoff.noticeText(note))
      item.agentSwitch = note
      return item
    }
    r.shot("agent-switch-rows", CGSize(width: 560, height: 150)) {
      VStack(spacing: 16) {
        ChatItemView(item: row(pending))
        ChatItemView(item: row(sent))
      }
      .padding(16)
      .frame(width: 560)
      .background(Theme.bg)
    }
  }
}
