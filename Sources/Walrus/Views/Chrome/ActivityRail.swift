import AppKit
import SwiftUI
import WalrusCore

/// The rail on the window's right edge: the one place for the open chat's code and git. Every
/// button has its name under its icon. Panels first (Changes with a changed-file count, or in
/// Code view Files, then GitHub, the branch graph), then the branch's pull request and checks, then sync. Push
/// (Publish on a branch with no upstream) and Pull appear only when they apply.
struct ActivityRail: View {
  @Environment(AppModel.self) private var model
  let git: ChromeGitMonitor
  let thread: ThreadInfo
  @State private var branchMenu = false
  @State private var checksShown = false
  @State private var pullRequestSheet: CreatePullRequestRequest?

  var body: some View {
    // What a chat on a device works on isn't the checkout here.
    let elsewhere = model.isRemote(thread)
    let place = elsewhere ? nil : model.workPlace
    let s = git.summary(in: place?.cwd)
    // Nothing writes to a checkout that is missing or on its way out.
    let locked = place.map { model.checkoutLocked($0.cwd, thread: $0.thread) } ?? true
    VStack(spacing: 2) {
      if model.codeHidesPanes {
        ChatRailButton()
        divider
      }
      // In Code view the changes are the editor's first tab, and Files comes over from the left.
      if model.showingCode {
        FilesRailButton()
      } else if !elsewhere {
        RailButton(
          "Changes", symbol: "plusminus", help: changesHelp(s), active: model.changesShown,
          badge: GitSyncSummary.badge(s?.changed ?? 0), badgeColor: Theme.amber
        ) { model.toggleChanges() }
      }
      RailButton(
        "GitHub", symbol: "tray.full", help: githubHelp, active: model.githubProject != nil,
        badge: GitSyncSummary.badge(githubCount)
      ) {
        if model.githubProject != nil {
          model.closeGitHub()
        } else if let p = model.project(for: thread) {
          model.openGitHub(p)
        }
      }
      RailButton(
        "Graph", symbol: "point.topleft.down.to.point.bottomright.curvepath",
        help: "Branch graph: branches, commits and merges (⇧⌘Y)", active: model.branchGraphShown
      ) {
        if model.branchGraphShown {
          model.closeGitGraph()
        } else if let p = model.project(for: thread) {
          model.openGitGraph(p, cwd: model.workPlace?.cwd ?? p.path)
        }
      }
      RailButton(
        "Map", symbol: "map", help: "Code map: how files, functions and types connect (⌥⌘Y)", active: model.codeMapShown
      ) { model.toggleCodeMap(model.project(for: thread), cwd: model.workPlace?.cwd) }

      if !elsewhere {
        divider
        prStatus(s, place: place, locked: locked)
      }

      Spacer(minLength: 8)

      if let s, !elsewhere {
        if s.canPush || git.busy == "push" {
          RailButton(
            s.hasUpstream ? "Push" : "Publish", symbol: "arrow.up", help: pushHelp(s),
            badge: GitSyncSummary.badge(s.ahead), busy: git.busy == "push"
          ) { git.push() }
          .disabled(locked || git.busy != nil)
        }
        if s.canPull || git.busy == "pull" {
          RailButton(
            "Pull", symbol: "arrow.down", help: pullHelp(s), badge: GitSyncSummary.badge(s.behind),
            badgeColor: Theme.blue, busy: git.busy == "pull"
          ) { model.pull(git) }
          .disabled(locked || git.busy != nil)
        }
      }
      // Always there: the summary is briefly nil while another checkout is read.
      if !elsewhere {
        RailButton(
          "Fetch", symbol: "arrow.triangle.2.circlepath", help: "Fetch from the remote", busy: git.busy == "fetch"
        ) { git.fetch() }
        .disabled(locked || s == nil || git.busy != nil)
      }
    }
    .padding(.vertical, 7)
    .frame(width: Theme.railWidth)
    .frame(maxHeight: .infinity)
    .modifier(RailSurface())
    // On the rail, not the branch button: that button goes away once the PR exists.
    .sheet(item: $pullRequestSheet) { CreatePullRequestSheet(git: git, request: $0) }
  }

  private var divider: some View {
    Rectangle().fill(Theme.border).frame(width: 28, height: 1).padding(.vertical, 6)
  }

  @ViewBuilder
  private func prStatus(_ s: GitSyncSummary?, place: (cwd: String, thread: UUID?)?, locked: Bool) -> some View {
    if let pr = git.pr, git.cwd == place?.cwd {
      RailButton("#\(pr.number)", symbol: "arrow.triangle.pull", help: prHelp(pr), tint: prColor(pr)) {
        if let u = URL(string: pr.url) { NSWorkspace.shared.open(u) }
      }
      if pr.ci != .none, let cwd = git.cwd {
        // The roll-up says that something failed; this lists what, fetched on click.
        RailButton(
          "Checks", symbol: "checklist", help: "\(GitHubCIDot.label(pr.ci)) · show checks", active: checksShown,
          tint: checksShown ? nil : GitHubCIDot.color(pr.ci)
        ) { checksShown.toggle() }
        .popover(isPresented: $checksShown, arrowEdge: .leading) {
          PRChecksPopover(repo: cwd, number: pr.number, title: pr.title, thread: place?.thread)
        }
      }
    } else {
      RailButton(
        s?.detached == true ? "Detached" : "Branch",
        symbol: s?.detached == true ? "circle.dashed" : "arrow.triangle.branch",
        help: s.map { "On \($0.branch)\($0.syncLabel.isEmpty ? " · in sync" : " · \($0.syncLabel)") · no pull request" }
          ?? "Not a git repository",
        active: branchMenu
      ) {
        // A detached HEAD has no branch to open a pull request from.
        if s?.detached == false { branchMenu.toggle() } else { model.toggleChanges() }
      }
      // Everything in the branch menu works from the checkout.
      .disabled(s == nil || locked)
      .popover(isPresented: $branchMenu, arrowEdge: .leading) {
        BranchLandingMenu(
          branch: s?.branch ?? "", actions: git.branchActions(in: place?.cwd).filter { $0.id != "git-rebase" },
          review: { operation in
            branchMenu = false
            if let place, let project = model.newThreadTarget {
              model.reviewGitOperation(operation, project: project.id, cwd: place.cwd)
            }
          }
        ) {
          branchMenu = false
          if let cwd = git.cwd, cwd == place?.cwd {
            let title = place?.thread.flatMap(model.threadInfo(for:))?.title ?? s?.branch ?? ""
            pullRequestSheet = CreatePullRequestRequest(cwd: cwd, threadTitle: title)
          }
        } showChanges: {
          branchMenu = false
          model.toggleChanges()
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

  private func pushHelp(_ s: GitSyncSummary) -> String {
    if s.detached { return "Push · detached HEAD" }
    if !s.hasUpstream { return "Publish \(s.branch)" }
    return s.ahead > 0 ? "Push \(s.ahead) commit\(s.ahead == 1 ? "" : "s")" : "Push · up to date"
  }

  private func pullHelp(_ s: GitSyncSummary) -> String {
    guard s.hasUpstream else { return "Pull · no upstream" }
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

/// Shows and hides Files on the right in Code view.
struct FilesRailButton: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    RailButton("Files", symbol: "folder", help: "Files in this checkout (⇧⌘E)", active: model.filesShown) {
      withAnimation(Theme.snappy) { model.toggleFiles() }
    }
  }
}

/// Flat: a full-height chrome strip. Glass: a floating inset glass card, like the sidebar.
struct RailSurface: ViewModifier {
  func body(content: Content) -> some View {
    content
      .themedSurface(
        Theme.isGlass ? .floating : .bar,
        in: RoundedRectangle(cornerRadius: Theme.isGlass ? Theme.floatingRadius : 0, style: .continuous)
      )
      .padding(Theme.isGlass ? Theme.floatingInset : 0)
  }
}

/// A rail button: an icon with its name under it, so nothing in the rail has to be guessed.
struct RailButton: View {
  let title: String
  let symbol: String
  let help: String
  var active: Bool
  var badge: String
  var badgeColor: Color
  var tint: Color?
  var busy: Bool
  /// A chat's own mark and status, in place of the symbol.
  var chat: (thread: ThreadInfo, status: ThreadStatus)?
  let action: () -> Void
  @State private var hover = false
  @Environment(\.isEnabled) private var enabled

  @MainActor init(
    _ title: String, symbol: String, help: String, active: Bool = false, badge: String = "",
    badgeColor: Color? = nil, tint: Color? = nil, busy: Bool = false,
    chat: (thread: ThreadInfo, status: ThreadStatus)? = nil, action: @escaping () -> Void
  ) {
    self.title = title
    self.symbol = symbol
    self.help = help
    self.active = active
    self.badge = badge
    self.badgeColor = badgeColor ?? Theme.accent
    self.tint = tint
    self.busy = busy
    self.chat = chat
    self.action = action
  }

  var body: some View {
    let ink = !enabled ? Theme.textFaint : active ? Theme.accent : hover ? Theme.text : Theme.textDim
    Button(action: action) {
      VStack(spacing: 3) {
        ZStack {
          if busy {
            ProgressView().controlSize(.mini)
          } else if let chat {
            ChatLogo(thread: chat.thread, size: 15)
              .overlay(alignment: .bottomTrailing) {
                if chat.status != .idle { StatusDot(status: chat.status, scale: 0.9).offset(x: 6, y: 4) }
              }
          } else {
            Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(enabled ? tint ?? ink : ink)
          }
        }
        .frame(width: 24, height: 18)
        .overlay(alignment: .topTrailing) {
          if !badge.isEmpty { ChromeBadge(text: badge, color: badgeColor).offset(x: 7, y: -4) }
        }
        Text(title).font(Theme.ui(10, .medium)).foregroundStyle(ink).lineLimit(1)
      }
      .frame(width: 52, height: 44)
      .background(
        active ? Theme.selected : (hover && enabled ? Theme.raised : .clear),
        in: RoundedRectangle(cornerRadius: Theme.radius))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .opacity(enabled ? 1 : 0.6)
    .onHover { hover = $0 }
    .help(help)
    .accessibilityLabel(badge.isEmpty ? title : "\(title), \(badge)")
    .accessibilityAddTraits(active ? .isSelected : [])
  }
}
