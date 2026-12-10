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
    r.shot("handoff-setup", CGSize(width: 480, height: 400)) {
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
    r.shot("handoff-review", CGSize(width: 480, height: 560)) {
      HandoffSheet(draft: review)
    }
  }
}
