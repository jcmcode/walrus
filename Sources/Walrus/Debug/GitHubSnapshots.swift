import SwiftUI
import WalrusCore

/// GitHub feed view + sidebar pieces with fake items (no gh calls).
@MainActor enum GitHubSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let project = Project(name: "walrus", path: "/tmp/walrus")
    // ImageRenderer can't draw AppKit-backed controls (HSplitView, pickers, text fields,
    // bordered buttons), so the panes are rendered on their own in a plain HStack.
    let items = fakeItems
    r.shot("github-panes", CGSize(width: 1100, height: 720)) {
      HStack(spacing: 0) {
        VStack(spacing: 0) {
          ForEach(items) { item in
            GitHubItemRow(project: project, item: item, selected: item.number == 42)
            Divider().opacity(0.4)
          }
          Spacer(minLength: 0)
        }
        .frame(width: 380)
        Divider()
        GitHubItemDetailContent(project: project, item: items[0]).frame(maxHeight: .infinity, alignment: .top)
      }
    }
    r.shot("github-pr-detail", CGSize(width: 720, height: 360)) {
      GitHubItemDetailContent(project: project, item: items[3]).frame(maxHeight: .infinity, alignment: .top)
    }
    r.shot("github-sidebar-bits", CGSize(width: 300, height: 120)) {
      VStack(alignment: .leading, spacing: 12) {
        GitHubErrorBanner(message: "gh is not authenticated. Run `gh auth login`.") {}
        HStack { GitHubRefChip(ref: items[0].ref); GitHubRefChip(ref: items[3].ref) }
      }.padding()
    }
  }

  /// Colors from real GitHub default/custom labels, including near-black and pale ones.
  static let labelColors: [String: String] = [
    "bug": "d73a4a", "ui": "1d76db", "good first issue": "7057ff", "enhancement": "a2eeef",
    "palette": "000000", "ux": "fbca04", "p2": "ededed", "feature": "0e8a16",
  ]

  static var fakeItems: [GitHubItem] {
    let now = Date()
    func ago(_ m: Double) -> Date { now.addingTimeInterval(-m * 60) }
    let items: [GitHubItem] = [
      GitHubItem(
        kind: .issue, number: 42, title: "Sidebar flickers when an agent finishes a long turn",
        body: """
          When Claude finishes a turn of more than ~2 minutes, the sidebar row **flickers** \
          between idle and working for a second.

          ## Steps
          1. Start a long task
          2. Watch the sidebar

          ```swift
          model.refreshActivity()
          ```

          > Possibly related to the 1s activity timer.
          """,
        url: "https://github.com/example/walrus/issues/42", author: "octocat",
        labels: ["bug", "ui", "good first issue"], assignees: ["octocat"], commentCount: 3,
        createdAt: ago(60 * 26), updatedAt: ago(12)),
      GitHubItem(
        kind: .issue, number: 39, title: "Support Gemini CLI as an ACP agent",
        author: "octocat", labels: ["enhancement"], createdAt: ago(60 * 72), updatedAt: ago(60 * 5)),
      GitHubItem(
        kind: .issue, number: 31,
        title: "Command palette should search issue titles too, and maybe also PR branch names",
        author: "hubot", labels: ["enhancement", "palette", "ux", "p2", "needs-design"],
        commentCount: 11, createdAt: ago(60 * 24 * 9), updatedAt: ago(60 * 24 * 2)),
      GitHubItem(
        kind: .pullRequest, number: 44, title: "Poll GitHub issues & PRs per project",
        body: "Adds a poller and a feed view.\n\n- [x] fetcher\n- [ ] UI", author: "octocat",
        labels: ["feature"], commentCount: 2, createdAt: ago(90), updatedAt: ago(4),
        headBranch: "github-issues", baseBranch: "main", ci: .pending,
        reviewDecision: "REVIEW_REQUIRED"),
      GitHubItem(
        kind: .pullRequest, number: 40, title: "Fix worktree cleanup on archive",
        author: "octocat", createdAt: ago(60 * 30), updatedAt: ago(60 * 3),
        headBranch: "fix-cleanup", baseBranch: "main", ci: .passing, reviewDecision: "APPROVED"),
      GitHubItem(
        kind: .pullRequest, number: 37, title: "WIP: terminal tabs", author: "hubot",
        createdAt: ago(60 * 80), updatedAt: ago(60 * 20), isDraft: true,
        headBranch: "terminal-tabs", baseBranch: "main", ci: .failing,
        reviewDecision: "CHANGES_REQUESTED"),
    ]
    // "needs-design" stays uncolored to show the grey fallback.
    return items.map { var it = $0; it.labelColors = labelColors.filter { it.labels.contains($0.key) }; return it }
  }
}
