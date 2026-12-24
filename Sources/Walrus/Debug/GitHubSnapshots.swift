import SwiftUI
import WalrusCore

/// The GitHub screen, its assign sheet and sidebar pieces, with fake items (no gh calls).
@MainActor enum GitHubSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let project = Project(name: "walrus", path: "/tmp/walrus")
    let items = fakeItems
    let feed = GitHubFeed(items: items, fetchedAt: Date().addingTimeInterval(-130))
    func screen(
      _ feed: GitHubFeed?, _ kind: GitHubItem.Kind = .issue, selecting id: String? = nil, query: String = ""
    ) -> GitHubView {
      GitHubView(project: project, feedOverride: feed, kind: kind, selectedID: id, query: query)
    }

    // One issue and one pull request already have a chat.
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-github-snap-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let staffed = Snapshots.scratchModel(in: tmp)
    staffed.projects = [project]
    staffed.threads = [(items[1], "codex"), (items[4], "claude")].map { item, agent in
      var t = ThreadInfo(projectID: project.id, agent: agent, title: item.title, cwd: project.path)
      t.linkedItem = item.ref
      return t
    }
    let s = Snapshots.Renderer(dir: r.dir, model: staffed)

    s.shot("github-issues", CGSize(width: 1100, height: 720)) { screen(feed) }
    s.shot("github-issue-assigned", CGSize(width: 1100, height: 560)) { screen(feed, selecting: items[1].id) }
    s.shot("github-issues-narrow", CGSize(width: 550, height: 480)) { screen(feed) }
    s.shot("github-prs", CGSize(width: 1100, height: 720)) { screen(feed, .pullRequest) }
    s.shot("github-prs-medium", CGSize(width: 760, height: 560)) { screen(feed, .pullRequest, selecting: items[5].id) }
    s.shot("github-prs-narrow", CGSize(width: 550, height: 560)) { screen(feed, .pullRequest, selecting: items[4].id) }
    s.shot("github-long-names", CGSize(width: 760, height: 560)) { screen(crowdedFeed, .pullRequest) }
    s.shot("github-no-match", CGSize(width: 900, height: 420)) { screen(feed, query: "websocket") }

    // States without a list, and a list whose refresh failed.
    let small = CGSize(width: 760, height: 360)
    func failed(_ message: String, _ kind: GitHubError.Kind, items: [GitHubItem] = []) -> GitHubFeed {
      GitHubFeed(items: items, error: message, errorKind: kind)
    }
    r.shot("github-stale", small) {
      screen(failed("Couldn't reach GitHub. Check your network connection.", .offline, items: items))
    }
    r.shot("github-signed-out", small) {
      screen(failed("GitHub CLI isn't signed in. Run `gh auth login` in a terminal.", .notAuthed))
    }
    r.shot("github-no-gh", small) {
      screen(failed(
        "GitHub CLI (gh) isn't installed. Install it with `brew install gh`, then run `gh auth login`.", .ghMissing))
    }
    r.shot("github-no-remote", small) {
      screen(failed("This project doesn't have a GitHub remote.", .notGitHubRepo))
    }
    r.shot("github-none-open", small) { screen(GitHubFeed(fetchedAt: Date())) }
    r.shot("github-polling-off", small) { screen(nil) }
    staffed.githubLoading = [project.id]
    s.shot("github-loading", small) { screen(nil) }

    GitScreenKeyChecks.run(staffed, project: project, feed: feed)

    r.shot("github-assign-issue", CGSize(width: 540, height: 640)) {
      AssignGitHubItemSheet(request: GitHubAssignRequest(project: project, item: items[0]))
    }
    r.shot("github-assign-pr", CGSize(width: 540, height: 640)) {
      AssignGitHubItemSheet(request: GitHubAssignRequest(project: project, item: items[3]))
    }
    // The issue editor: new, editing, a clash with GitHub, and an account that can't label.
    let repo = GitHubRepository(host: "github.com", owner: "example", name: "walrus")
    let labels = labelColors.sorted { $0.key < $1.key }.map { GitHubIssueForm.Label(name: $0.key, color: $0.value) }
    let form = GitHubIssueForm(repository: repo, labels: labels, people: ["hubot", "octocat"])
    let sheet = CGSize(width: 560, height: 560)
    r.shot("github-issue-new", sheet) {
      GitHubIssueSheet(request: GitHubIssueRequest(project: project, preview: form))
    }
    var editing = form
    editing.latest = items[0]
    r.shot("github-issue-edit", sheet) {
      GitHubIssueSheet(request: GitHubIssueRequest(project: project, item: items[0], preview: editing))
    }
    var mine = GitHubIssueEdit(original: GitHubIssueDraft(items[0]))
    mine.draft.body = "My own description"
    editing.latest?.body = "Someone else's description"
    r.model.githubIssueDrafts.set(mine, project.id, issue: 42)
    r.shot("github-issue-clash", CGSize(width: 560, height: 620)) {
      GitHubIssueSheet(request: GitHubIssueRequest(project: project, item: items[0], preview: editing))
    }
    r.model.githubIssueDrafts.set(nil, project.id, issue: 42)
    r.shot("github-issue-reader", sheet) {
      GitHubIssueSheet(
        request: GitHubIssueRequest(project: project, preview: GitHubIssueForm(repository: repo, canTriage: false)))
    }
    r.shot("github-issue-picker", CGSize(width: 260, height: 300)) {
      GitHubChoiceList(
        noun: "labels", choices: labels.map { ($0.name, $0.color) }, selection: .constant(["bug", "ui"]))
    }
    GitHubIssueChecks.run(s.model, project: project, feed: feed, form: form)

    r.shot("github-sidebar-bits", CGSize(width: 300, height: 60)) {
      HStack { GitHubRefChip(ref: items[0].ref); GitHubRefChip(ref: items[3].ref) }.padding()
    }
  }

  private static var crowdedFeed: GitHubFeed {
    let labels = ["needs product decision before merging", "ui", "good first issue", "bug", "enhancement", "p2"]
    let long = "Restore every open session, its split layout and its unsent drafts after an unexpected shutdown, including worktrees"
    let people = ["octocat", "hubot", "a-contributor-with-a-long-login"]
    let items: [GitHubItem] = (0..<9).map { (i: Int) -> GitHubItem in
      let first = i == 0
      let updated = Date().addingTimeInterval(-Double(i) * 90_000)
      return GitHubItem(
        kind: .pullRequest, number: 12_840 - i, title: first ? long : "Follow-up \(i): split the restore step",
        author: people[2], labels: first ? labels : [], assignees: first ? people : [], commentCount: 128,
        createdAt: Date().addingTimeInterval(-900_000), updatedAt: updated,
        headBranch: "feature/rework-session-restore-after-unexpected-shutdown", baseBranch: "release/2.0-stabilization",
        ci: .failing, reviewDecision: "CHANGES_REQUESTED",
        labelColors: labelColors)
    }
    return GitHubFeed(items: items, fetchedAt: Date())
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
    return items.map {
      var it = $0
      it.labelColors = labelColors.filter { it.labels.contains($0.key) }
      if it.url.isEmpty { it.url = "https://github.com/example/walrus/issues/\(it.number)" }
      return it
    }
  }
}
