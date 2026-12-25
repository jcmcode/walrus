import SwiftUI
import WalrusCore

/// Collapsible commit graph in Source Control; reuses full-graph menus so mutations go through the review sheet.
struct CommitGraphSection: View {
  let cwd: String

  @Environment(AppModel.self) private var model
  @Environment(ChromeGitMonitor.self) private var git: ChromeGitMonitor?
  @AppStorage("commitGraphCollapsed") private var collapsed = false
  @AppStorage("commitGraphHeight") private var storedHeight = Double(Self.defaultHeight)
  @State private var loaded: CommitGraphSnapshot?
  @State private var reloads = 0
  @State private var loading = false
  @State private var dragHeight: CGFloat?
  /// Actual rendered height, which may be clamped below `storedHeight`.
  @State private var shownHeight = Self.defaultHeight
  private let preview: CommitGraphSnapshot?

  private static let defaultHeight: CGFloat = 260
  private static let heights: ClosedRange<CGFloat> = 110...900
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

  /// Task identity that restarts the git poller on relevant UI/repo changes.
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

  /// Guard against showing a previous folder's commits whose menus would act on `cwd`.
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
    // Yields vertical space to the changed-files list above when constrained.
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

  /// Matches rail rules: disabled when locked/busy; pull routes through `model` because it moves HEAD.
  @ViewBuilder private var syncButtons: some View {
    let s = git?.summary(in: cwd)
    let thread = model.workPlace.flatMap { $0.cwd == cwd ? $0.thread : nil }
    let blocked = model.checkoutLocked(cwd, thread: thread) || git?.busy != nil || s == nil
    button("arrow.triangle.2.circlepath", "Fetch from the remote", busy: git?.busy == "fetch") { git?.fetch() }
      .disabled(blocked)
    button("arrow.down", ChromeGitMonitor.pullHelp(s), badge: GitSyncSummary.badge(s?.behind ?? 0), busy: git?.busy == "pull") {
      if let git { model.pull(git) }
    }
    .disabled(blocked || s?.canPull != true)
    button("arrow.up", ChromeGitMonitor.pushHelp(s), badge: GitSyncSummary.badge(s?.ahead ?? 0), busy: git?.busy == "push") {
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

  // MARK: Commits

  @ViewBuilder private var content: some View {
    if let current {
      switch current.graph.state {
      case .loaded:
        CommitGraphList(snapshot: current, open: openGraph, perform: perform)
          // Reset scroll position on checkout change.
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

  private func perform(_ action: GitGraphAction) {
    guard let project = model.newThreadTarget else { return }
    model.performGitGraphAction(action, project: project, cwd: cwd)
  }
}
