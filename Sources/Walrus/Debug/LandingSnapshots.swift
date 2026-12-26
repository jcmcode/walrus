import SwiftUI
import WalrusCore

/// The "land the agent's work" surfaces with sample data: the rail's branch menu, the Create
/// Pull Request sheet and the CI checks list. Nothing here runs git or `gh`.
@MainActor enum LandingSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let git = ChromeGitMonitor()
    let cwd = "/Users/dev/Projects/walrus.worktrees/fix-acp"
    func sheet(_ d: PullRequestDefaults) -> some View {
      CreatePullRequestSheet(
        git: git,
        request: CreatePullRequestRequest(cwd: cwd, threadTitle: "Fix ACP reconnect race on wake", preview: d))
    }
    r.shot("landing-pr-sheet", CGSize(width: 520, height: 470), settle: 0.4) {
      var fork = PullRequestDefaults(
        branch: "fix/acp-wake", base: "main", title: "Fix ACP reconnect race on wake", needsPush: true,
        hasRemote: true, remote: "origin", tip: "0", pushURLs: ["git@github.com:dev/walrus.git"],
        repository: PullRequestRepository(nameWithOwner: "example/walrus", defaultBranch: "main", host: "github.com"))
      fork.pushRepositoryName = "dev/walrus"  // gh's answer for the push address: a fork
      return sheet(fork)
    }
    r.shot("landing-pr-sheet-no-remote", CGSize(width: 520, height: 470), settle: 0.4) {
      sheet(
        PullRequestDefaults(
          branch: "fix/acp-wake", base: "main", title: "Fix ACP reconnect race on wake", needsPush: true,
          hasRemote: false))
    }
    r.shot("landing-pr-created", CGSize(width: 480, height: 180), settle: 0.3) {
      CreatePullRequestSheet(
        git: git,
        request: CreatePullRequestRequest(
          cwd: cwd, threadTitle: "Fix ACP reconnect race on wake",
          previewCreatedURL: "https://github.com/example/walrus/pull/142"))
    }
    r.shot("landing-branch-menu", CGSize(width: 250, height: 100)) {
      BranchLandingMenu(branch: "fix/acp-wake", createPullRequest: {}, showChanges: {})
        .frame(maxHeight: .infinity, alignment: .top)
    }

    r.shot("landing-branch-menu-merge", CGSize(width: 250, height: 150)) {
      BranchLandingMenu(
        branch: "fix/acp-wake",
        actions: GitBranchAction.actions(branch: "fix/acp-wake", main: "main").filter { $0.id != "git-rebase" },
        createPullRequest: {}, showChanges: {})
        .frame(maxHeight: .infinity, alignment: .top)
    }

    let run = "https://github.com/example/walrus/actions/runs/1001/job/"
    let checks = [
      PRCheck(name: "test (macos-15)", state: "FAILURE", link: run + "1", workflow: "CI"),
      PRCheck(name: "lint", state: "CANCELLED", link: run + "2", workflow: "CI"),
      PRCheck(name: "bundle", state: "IN_PROGRESS", link: run + "3", workflow: "Release"),
      PRCheck(name: "build", state: "SUCCESS", link: run + "4", workflow: "CI"),
      PRCheck(name: "docs", state: "SKIPPED", workflow: "CI"),
    ]
    func popover(_ checks: [PRCheck], thread: UUID?) -> some View {
      PRChecksPopover(
        repo: cwd, number: 142, title: "Fix ACP reconnect race on wake", thread: thread, preview: checks
      )
      .frame(maxHeight: .infinity, alignment: .top)
    }
    r.shot("landing-checks", CGSize(width: 360, height: 230), settle: 0.3) { popover(checks, thread: UUID()) }
    r.shot("landing-checks-unassigned", CGSize(width: 360, height: 230), settle: 0.3) {
      popover(checks, thread: nil)
    }
    r.shot("landing-checks-passing", CGSize(width: 360, height: 130), settle: 0.3) {
      popover([checks[3]], thread: UUID())
    }
  }
}
