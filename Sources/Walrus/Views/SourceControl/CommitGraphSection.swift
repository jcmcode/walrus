import AppKit
import SwiftUI
import WalrusCore

/// The compact, collapsible commit graph under Source Control: the full graph's commits and
/// lanes, one short row each. Its menus are the full graph's, so every change still goes
/// through the one review sheet.
struct CommitGraphSection: View {
  let cwd: String

  @Environment(AppModel.self) private var model
  @Environment(ChromeGitMonitor.self) private var git: ChromeGitMonitor?
  @AppStorage("commitGraphCollapsed") private var collapsed = false
  @AppStorage("commitGraphHeight") private var storedHeight = Double(Self.defaultHeight)
  @State private var loaded: CommitGraphSnapshot?
  @State private var reloads = 0
  @State private var loading = false
  /// The height while its edge is dragged; saved when the drag ends.
  @State private var dragHeight: CGFloat?
  /// What the panel had room for, which can be less than was asked for.
  @State private var shownHeight = Self.defaultHeight
  private let preview: CommitGraphSnapshot?

  private static let defaultHeight: CGFloat = 260
  private static let heights: ClosedRange<CGFloat> = 110...900
  /// A side bar is narrow, and older history belongs to the full graph.
  nonisolated private static let commitCap = 150

  init(cwd: String) {
    self.cwd = cwd
    preview = nil
  }

  /// Snapshot initializer: draws the given graph and reads nothing.
  init(cwd: String, preview: GitGraphData, worktrees: [GitWorktree] = []) {
    self.cwd = cwd
    self.preview = CommitGraphSnapshot(cwd: cwd, graph: preview, worktrees: worktrees)
  }

  /// Everything that can mean the graph is out of date. A change restarts the watch, which
  /// reads again; between changes the watch notices commits made elsewhere.
  private struct WatchKey: Equatable {
    var cwd: String
    var collapsed: Bool
    var revision: UUID
    var switched: UUID?
    var reloads: Int
    var syncing: String?
    var summary: GitSyncSummary?
  }

  private var key: WatchKey {
    WatchKey(
      cwd: cwd, collapsed: collapsed, revision: model.gitRevision, switched: model.switchedCheckout?.revision,
      reloads: reloads, syncing: git?.busy, summary: git?.summary(in: cwd))
  }

  /// Never another folder's commits, whose menus would act on this one.
  private var current: CommitGraphSnapshot? { preview ?? loaded.flatMap { $0.cwd == cwd ? $0 : nil } }

  var body: some View {
    VStack(spacing: 0) {
      if collapsed {
        Hairline()
      } else {
        PanelResizeHandle(
          label: "Commit graph height", panelWidth: shownHeight, axis: .vertical,
          drag: { dragHeight = clamp($0) },
          end: {
            if let dragHeight { storedHeight = Double(dragHeight) }
            dragHeight = nil
          },
          reset: { storedHeight = Double(Self.defaultHeight) })
      }
      header
      if !collapsed { content }
    }
    // As tall as asked while the panel has room, and it gives way before the files above do.
    .frame(
      minHeight: collapsed ? nil : Self.heights.lowerBound,
      idealHeight: collapsed ? nil : height, maxHeight: collapsed ? nil : height)
    .fixedSize(horizontal: false, vertical: collapsed)
    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shownHeight = $0 }
    .task(id: key) { await watch() }
  }

  private var height: CGFloat { dragHeight ?? clamp(CGFloat(storedHeight)) }

  private func clamp(_ h: CGFloat) -> CGFloat { min(max(h, Self.heights.lowerBound), Self.heights.upperBound) }

  // MARK: Reading

  /// Runs only while the section is on screen and open: SwiftUI cancels it otherwise.
  private func watch() async {
    guard preview == nil, !collapsed else { return }
    let dir = cwd
    var seen: String?
    while !Task.isCancelled {
      let state = await Task.detached(priority: .utility) { CommitGraphSnapshot.fingerprint(dir) }.value
      guard !Task.isCancelled else { return }
      if state != seen {
        seen = state
        loading = true
        var next = await Task.detached(priority: .userInitiated) {
          CommitGraphSnapshot.load(dir, commitCap: Self.commitCap)
        }.value
        loading = false
        guard !Task.isCancelled else { return }
        next.graph.keepsBranch = model.worktreeOwnerBlocker(dir, users: model.checkoutUsers(dir)) != nil
        if loaded != next { loaded = next }
      }
      await AppActivity.shared.pause(.seconds(4))
    }
  }

  // MARK: Header

  private var header: some View {
    HStack(spacing: 2) {
      Button {
        collapsed.toggle()
      } label: {
        HStack(spacing: 5) {
          Image(systemName: collapsed ? "chevron.right" : "chevron.down")
            .font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.textMuted).frame(width: 10)
          Text("Graph").font(Theme.ui(12, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
          Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(collapsed ? "Show commit graph" : "Hide commit graph")
      syncButtons
      button("arrow.clockwise", "Refresh the commit graph", busy: loading) { reloads += 1 }
        .disabled(collapsed || loading)
      button("arrow.up.left.and.arrow.down.right", "Open the full branch graph (⇧⌘Y)") { openGraph() }
    }
    .padding(.leading, 8).padding(.trailing, 6)
    .frame(height: 30)
  }

  /// The same rules as the window's rail: nothing writes to a locked checkout, one of these
  /// runs at a time, and Pull goes through the model because it moves HEAD.
  @ViewBuilder private var syncButtons: some View {
    let s = git?.summary(in: cwd)
    let thread = model.workPlace.flatMap { $0.cwd == cwd ? $0.thread : nil }
    let blocked = model.checkoutLocked(cwd, thread: thread) || git?.busy != nil || s == nil
    button("arrow.triangle.2.circlepath", "Fetch from the remote", busy: git?.busy == "fetch") { git?.fetch() }
      .disabled(blocked)
    button("arrow.down", pullHelp(s), badge: GitSyncSummary.badge(s?.behind ?? 0), busy: git?.busy == "pull") {
      if let git { model.pull(git) }
    }
    .disabled(blocked || s?.canPull != true)
    button("arrow.up", pushHelp(s), badge: GitSyncSummary.badge(s?.ahead ?? 0), busy: git?.busy == "push") {
      git?.push()
    }
    .disabled(blocked || s?.canPush != true)
  }

  private func button(
    _ symbol: String, _ help: String, badge: String = "", busy: Bool = false, action: @escaping () -> Void
  ) -> some View {
    ChromeIconButton(symbol: symbol, help: help, badge: badge, size: 24, iconSize: 11.5, busy: busy, action: action)
      .accessibilityLabel(badge.isEmpty ? help : "\(help), \(badge)")
  }

  private func pullHelp(_ s: GitSyncSummary?) -> String {
    guard let s, s.hasUpstream else { return "Pull · no upstream" }
    return s.behind > 0 ? "Pull \(s.behind) commit\(s.behind == 1 ? "" : "s") (fast-forward)" : "Pull · up to date"
  }

  private func pushHelp(_ s: GitSyncSummary?) -> String {
    guard let s else { return "Push" }
    if s.detached { return "Push · detached HEAD" }
    if !s.hasUpstream { return "Publish \(s.branch)" }
    return s.ahead > 0 ? "Push \(s.ahead) commit\(s.ahead == 1 ? "" : "s")" : "Push · up to date"
  }

  // MARK: Commits

  @ViewBuilder private var content: some View {
    if let current {
      switch current.graph.state {
      case .loaded:
        CommitGraphList(snapshot: current, open: openGraph, perform: perform)
          // Another folder starts at its own top.
          .id(current.cwd)
      case .notARepo: notice("Not a Git repository")
      case .emptyRepo: notice("No commits yet")
      case .error(let message): notice(message)
      }
    } else {
      ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private func notice(_ text: String) -> some View {
    Text(text)
      .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
      .multilineTextAlignment(.center).lineLimit(4).help(text)
      .padding(12)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  // MARK: Actions

  private func openGraph() {
    guard let project = model.newThreadTarget else { return }
    model.openGitGraph(project, cwd: cwd)
  }

  /// What a menu item asks for, as the full graph does it.
  private func perform(_ action: GitGraphAction) {
    guard let project = model.newThreadTarget else { return }
    switch action.kind {
    case .review(let operation):
      model.reviewGitOperation(operation, project: project.id, cwd: cwd)
    case .goTo(let path):
      // Keep the project's spelling of its folder (/tmp and /private/tmp are the same one).
      let isProject = Git.canonicalPath(project.path) == Git.canonicalPath(path)
      model.openGitGraph(project, cwd: isProject ? project.path : path)
    case .removeWorktree(let path):
      // A chat's own worktree is taken down by the same dialog the sidebar uses.
      let owner = model.threads.first {
        $0.isWorktree && Git.canonicalPath($0.effectiveWorktreePath) == Git.canonicalPath(path)
          && model.worktreeRelease(for: $0) != nil
      }
      if let owner {
        model.worktreeRemovalRequest = owner.id
      } else {
        model.reviewGitOperation(.removeWorktree(path: path), project: project.id, cwd: cwd)
      }
    }
  }
}
