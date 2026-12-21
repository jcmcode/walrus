import AppKit
import SwiftUI
import WalrusCore

/// Thin always-visible rail on the window's right edge with the git tools: panels
/// (Changes with a changed-file count, Files, GitHub), branch / PR + CI status, and quick
/// commit / push / pull / fetch. Panel buttons toggle the InspectorPanel to that tab.
struct ActivityRail: View {
  @Environment(AppModel.self) private var model
  let git: ChromeGitMonitor
  let thread: ThreadInfo
  @State private var branchMenu = false
  @State private var checksShown = false
  @State private var pullRequestSheet: CreatePullRequestRequest?

  var body: some View {
    let s = git.summary
    let inspector = model.showDiff && model.githubProject == nil && model.kanbanProject == nil
      && model.gitGraphProject == nil && !model.showingNewChat
    // Nothing writes to a checkout that is missing or on its way out.
    let locked = model.worktreeUnavailable(thread.id)
    VStack(spacing: 4) {
      ChromeIconButton(
        symbol: "plusminus", help: changesHelp(s),
        active: inspector && model.inspectorTab == .diff,
        badge: GitSyncSummary.badge(s?.changed ?? 0), badgeColor: Theme.amber
      ) { model.toggleInspector(.diff) }
      ChromeIconButton(
        symbol: "folder", help: "Files (⇧⌘E)", active: inspector && model.inspectorTab == .files
      ) { model.toggleInspector(.files) }
      ChromeIconButton(
        symbol: "smallcircle.filled.circle", help: githubHelp,
        active: model.githubProject != nil, badge: GitSyncSummary.badge(githubCount)
      ) {
        if model.githubProject != nil {
          model.closeGitHub()
        } else if let p = model.project(for: thread) {
          model.openGitHub(p)
        }
      }

      divider

      prStatus(s)

      ChromeIconButton(
        symbol: "checkmark.circle", help: commitHelp(s), badge: GitSyncSummary.badge(s?.staged ?? 0),
        badgeColor: Theme.green
      ) { model.openInspector(.diff); model.githubProject = nil }
      .disabled(locked || !(s?.canCommit ?? false))
      ChromeIconButton(
        symbol: "arrow.up", help: pushHelp(s), badge: GitSyncSummary.badge(s?.ahead ?? 0),
        busy: git.busy == "push"
      ) { git.push() }
      .disabled(locked || !(s?.canPush ?? false) || git.busy != nil)
      ChromeIconButton(
        symbol: "arrow.down", help: pullHelp(s), badge: GitSyncSummary.badge(s?.behind ?? 0),
        badgeColor: Theme.blue, busy: git.busy == "pull"
      ) { git.pull() }
      .disabled(locked || !(s?.canPull ?? false) || git.busy != nil)

      divider

      ChromeIconButton(
        symbol: "arrow.triangle.merge",
        help: "Git Branch Graph: visualize branches, HEAD & git commands (⇧⌘Y)",
        active: model.gitGraphProject != nil
      ) {
        if model.gitGraphProject != nil {
          model.closeGitGraph()
        } else if let p = model.project(for: thread) {
          model.openGitGraph(p, cwd: thread.cwd)
        }
      }

      Spacer(minLength: 8)

      ChromeIconButton(
        symbol: "arrow.triangle.2.circlepath", help: "Fetch from remote", busy: git.busy == "fetch"
      ) { git.fetch() }
      .disabled(locked || s == nil || git.busy != nil)
    }
    .padding(.vertical, 7)
    .frame(width: Theme.railWidth)
    .frame(maxHeight: .infinity)
    // Flat: a full-height chrome strip. Glass: a floating inset glass card, like the sidebar.
    .themedSurface(
      Theme.isGlass ? .floating : .bar,
      in: RoundedRectangle(cornerRadius: Theme.isGlass ? Theme.floatingRadius : 0, style: .continuous)
    )
    .padding(Theme.isGlass ? Theme.floatingInset : 0)
    // On the rail, not the branch button: that button goes away once the PR exists.
    .sheet(item: $pullRequestSheet) { CreatePullRequestSheet(git: git, request: $0) }
  }

  private var divider: some View {
    Rectangle().fill(Theme.border).frame(width: 18, height: 1).padding(.vertical, 3)
  }

  @ViewBuilder
  private func prStatus(_ s: GitSyncSummary?) -> some View {
    if let pr = git.pr {
      ChromeIconButton(
        symbol: "arrow.triangle.pull", help: prHelp(pr), tint: prColor(pr)
      ) {
        if let u = URL(string: pr.url) { NSWorkspace.shared.open(u) }
      }
      if pr.ci != .none, let cwd = git.cwd {
        // The roll-up says that something failed; this lists what, fetched on click.
        ChromeIconButton(
          symbol: "checklist", help: "\(GitHubCIDot.label(pr.ci)) · show checks", active: checksShown,
          tint: checksShown ? nil : GitHubCIDot.color(pr.ci)
        ) { checksShown.toggle() }
        .popover(isPresented: $checksShown, arrowEdge: .leading) {
          PRChecksPopover(repo: cwd, number: pr.number, title: pr.title, thread: thread.id)
        }
      }
    } else {
      ChromeIconButton(
        symbol: s?.detached == true ? "circle.dashed" : "arrow.triangle.branch",
        help: s.map { "On \($0.branch)\($0.syncLabel.isEmpty ? " · in sync" : " · \($0.syncLabel)") · no pull request" }
          ?? "Not a git repository",
        active: branchMenu, tint: branchMenu ? nil : Theme.textMuted
      ) {
        // A detached HEAD has no branch to open a pull request from.
        if s?.detached == false { branchMenu.toggle() } else { model.toggleInspector(.diff) }
      }
      // The branch menu's only action is Create Pull Request, which pushes from the checkout.
      .disabled(s == nil || model.worktreeUnavailable(thread.id))
      .popover(isPresented: $branchMenu, arrowEdge: .leading) {
        BranchLandingMenu(branch: s?.branch ?? "") {
          branchMenu = false
          if let cwd = git.cwd { pullRequestSheet = CreatePullRequestRequest(cwd: cwd, threadTitle: thread.title) }
        } showChanges: {
          branchMenu = false
          model.toggleInspector(.diff)
        }
      }
    }
  }

  private var githubCount: Int {
    guard let p = model.project(for: thread), let feed = model.githubFeeds[p.id] else { return 0 }
    return feed.items.count
  }

  private var githubHelp: String {
    guard let p = model.project(for: thread), let feed = model.githubFeeds[p.id], feed.fetchedAt != nil
    else { return "GitHub issues & PRs (⇧⌘G)" }
    return "GitHub: \(feed.issues.count) issues, \(feed.pullRequests.count) PRs (⇧⌘G)"
  }

  private func changesHelp(_ s: GitSyncSummary?) -> String {
    guard let s else { return "Changes (⇧⌘D)" }
    if s.changed == 0 { return "Changes · working tree clean (⇧⌘D)" }
    return "Changes · \(s.changed) files (\(s.staged) staged, \(s.unstaged) modified, \(s.untracked) new) (⇧⌘D)"
  }

  private func commitHelp(_ s: GitSyncSummary?) -> String {
    guard let s, s.canCommit else { return "Commit · nothing to commit" }
    return s.staged > 0 ? "Commit \(s.staged) staged" : "Commit… (opens Changes)"
  }

  private func pushHelp(_ s: GitSyncSummary?) -> String {
    guard let s else { return "Push" }
    if s.detached { return "Push · detached HEAD" }
    if !s.hasUpstream { return "Publish \(s.branch)" }
    return s.ahead > 0 ? "Push \(s.ahead) commit\(s.ahead == 1 ? "" : "s")" : "Push · up to date"
  }

  private func pullHelp(_ s: GitSyncSummary?) -> String {
    guard let s, s.hasUpstream else { return "Pull · no upstream" }
    return s.behind > 0 ? "Pull \(s.behind) commit\(s.behind == 1 ? "" : "s") (fast-forward)" : "Pull · up to date"
  }

  private func prHelp(_ pr: PullRequest) -> String {
    "#\(pr.number) \(pr.title) · \(pr.state.lowercased()) · \(GitHubCIDot.label(pr.ci).lowercased())"
  }

  private func prColor(_ pr: PullRequest) -> Color {
    if pr.state == "MERGED" { return Theme.purple }
    if pr.state == "CLOSED" { return Theme.textMuted }
    switch pr.ci {
    case .passing: return Theme.green
    case .failing: return Theme.red
    case .pending: return Theme.amber
    case .none: return Theme.textDim
    }
  }
}
