import AppKit
import Observation
import SwiftUI
import WalrusCore

// MARK: - View Model

@MainActor
@Observable
final class GitGraphModel {
  let cwd: String
  var graph: GitGraphData?
  var loading = false
  var selectedHash: String?
  var detailCache: [String: GitCommitDetail] = [:]
  var loadingDetailHash: String?
  var query = ""
  var showRemotes = true
  /// What to load next. `graph.scope` is what is on screen.
  private(set) var scope = GitGraphScope.all
  /// Selected once the load that shows it is done; until then the old graph is on screen.
  @ObservationIgnored private var selectAfterLoad: String?
  var copiedCommandID: String?
  var copiedHash = false
  /// Bumped after each initial/manual load so the view scrolls HEAD into view and grabs focus.
  var initialScrollToken = 0
  let isStaticPreview: Bool

  @ObservationIgnored private var loadTask: Task<Void, Never>?
  @ObservationIgnored private var detailTask: Task<Void, Never>?
  @ObservationIgnored private var copyResetTask: Task<Void, Never>?
  @ObservationIgnored private var copyHashTask: Task<Void, Never>?

  init(cwd: String) {
    self.cwd = cwd
    self.isStaticPreview = false
  }

  /// Snapshot / preview initializer with pre-populated graph and details (no shell calls).
  init(
    cwd: String,
    previewGraph: GitGraphData?,
    previewDetails: [String: GitCommitDetail] = [:],
    initialSelection: String? = nil,
    query: String = ""
  ) {
    self.cwd = cwd
    self.query = query
    self.graph = previewGraph
    self.detailCache = previewDetails
    self.selectedHash = initialSelection ?? previewGraph?.headHash ?? previewGraph?.nodes.first?.commit.hash
    self.isStaticPreview = true
  }

  var visibleNodes: [GitGraphNode] {
    guard let graph else { return [] }
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !q.isEmpty else { return graph.nodes }
    return graph.nodes.filter { node in
      let c = node.commit
      return c.subject.lowercased().contains(q)
        || c.shortHash.lowercased().contains(q)
        || c.hash.lowercased().hasPrefix(q)
        || c.author.lowercased().contains(q)
        || c.refs.contains { $0.name.lowercased().contains(q) }
        || node.reachableFromBranches.contains { $0.lowercased().contains(q) }
    }
  }

  var selectedNode: GitGraphNode? {
    guard let graph else { return nil }
    if let h = selectedHash, let found = graph.nodes.first(where: { $0.commit.hash == h }) {
      return found
    }
    return visibleNodes.first ?? graph.nodes.first
  }

  var selectedDetail: GitCommitDetail? {
    guard let hash = selectedNode?.commit.hash else { return nil }
    return detailCache[hash]
  }

  func cancel() {
    loadTask?.cancel()
    detailTask?.cancel()
    copyResetTask?.cancel()
    copyHashTask?.cancel()
  }

  /// Reload with other branches, landing on the scoped branch's latest commit.
  func show(_ scope: GitGraphScope) {
    guard !isStaticPreview else { return }
    self.scope = scope
    query = ""
    if case .branch(let name, let isRemote) = scope,
      let tip = graph?.allBranches.first(where: { $0.name == name && $0.isRemote == isRemote }) {
      selectAfterLoad = tip.tipHash
    } else {
      selectAfterLoad = nil
    }
    refresh()
  }

  func toggleRemotes() {
    showRemotes.toggle()
    // The graph was drawn from remote branches too, so hiding only their names isn't enough.
    refresh()
  }

  func refresh() {
    guard !isStaticPreview else { return }
    loadTask?.cancel()
    detailTask?.cancel()
    detailCache.removeAll()
    loadingDetailHash = nil
    loading = true
    let dir = cwd
    let (scope, remotes) = (scope, showRemotes)
    loadTask = Task {
      let data = await Task.detached(priority: .userInitiated) {
        GitGraph.load(cwd: dir, scope: scope, includeRemotes: remotes)
      }.value
      guard !Task.isCancelled else { return }
      self.graph = data
      // A failed load keeps the asked-for branch for Try Again.
      if data.state == .loaded { self.scope = data.scope }
      if let target = self.selectAfterLoad, data.node(target) != nil { self.selectedHash = target }
      self.selectAfterLoad = nil
      self.loading = false
      // Preserve selection if it still exists, otherwise focus HEAD (or newest commit).
      if let cur = self.selectedHash, data.nodes.contains(where: { $0.commit.hash == cur }) {
        self.loadDetailIfNeeded(for: cur, immediate: true)
      } else {
        let initial = data.headHash
          .flatMap { h in data.nodes.first(where: { $0.commit.hash == h })?.commit.hash }
          ?? data.nodes.first?.commit.hash
        self.selectedHash = initial
        if let initial { self.loadDetailIfNeeded(for: initial, immediate: true) }
      }
      self.initialScrollToken += 1
    }
  }

  func select(_ hash: String) {
    if selectedHash != hash {
      copiedCommandID = nil
      copiedHash = false
    }
    selectedHash = hash
    loadDetailIfNeeded(for: hash, immediate: false)
  }

  func moveSelection(by delta: Int) -> String? {
    let list = visibleNodes
    guard !list.isEmpty else { return nil }
    let nextIndex: Int
    if let curIndex = list.firstIndex(where: { $0.commit.hash == selectedHash }) {
      nextIndex = min(max(curIndex + delta, 0), list.count - 1)
    } else {
      // Previous selection is filtered out — land cleanly on the first (or last) match.
      nextIndex = delta >= 0 ? 0 : list.count - 1
    }
    let target = list[nextIndex].commit.hash
    select(target)
    return target
  }

  /// The next commit of the same branch line, past everything drawn between them.
  func moveAlongLine(newer: Bool) -> String? {
    guard let graph, let node = selectedNode,
      let next = graph.neighborOnLine(of: node, newer: newer)?.commit.hash else { return nil }
    select(next)
    return next
  }

  func loadDetailIfNeeded(for hash: String, immediate: Bool = false) {
    guard !isStaticPreview, detailCache[hash] == nil else { return }
    detailTask?.cancel()
    loadingDetailHash = hash
    let dir = cwd
    detailTask = Task {
      if !immediate {
        // Brief debounce prevents spawning git subprocesses on every repeat tick when holding ↑/↓.
        try? await Task.sleep(nanoseconds: 100_000_000)
        guard !Task.isCancelled else { return }
      }
      let detail = await Task.detached(priority: .userInitiated) {
        GitGraph.loadCommitDetail(cwd: dir, hash: hash)
      }.value
      guard !Task.isCancelled else { return }
      self.detailCache[hash] = detail
      if self.loadingDetailHash == hash { self.loadingDetailHash = nil }
    }
  }

  func copyCommand(_ suggestion: GitCommandSuggestion) {
    NSPasteboard.copyText(suggestion.command)
    copiedCommandID = suggestion.id
    copyResetTask?.cancel()
    copyResetTask = Task {
      try? await Task.sleep(nanoseconds: 1_500_000_000)
      if !Task.isCancelled, copiedCommandID == suggestion.id {
        copiedCommandID = nil
      }
    }
  }

  func copyShortHash(_ hash: String) {
    NSPasteboard.copyText(hash)
    copiedHash = true
    copyHashTask?.cancel()
    copyHashTask = Task {
      try? await Task.sleep(nanoseconds: 1_200_000_000)
      if !Task.isCancelled { copiedHash = false }
    }
  }
}

// MARK: - Main Screen

/// The repository's branches and commits as a graph: `main` as a straight line, other branches
/// beside it, and a panel with what the selected commit did and the git commands that apply
/// to it (copied, never run).
struct GitGraphView: View {
  @Environment(AppModel.self) private var appModel
  let project: Project
  let cwd: String
  @State private var model: GitGraphModel
  @State private var tab: GitGraphInspectorTab
  /// Kept here so the chosen group survives moving to another commit.
  @State private var commandCategory: GitCommandSuggestion.Category?
  @State private var keyShown = false
  @FocusState private var listFocused: Bool

  /// Below this the panel goes under the graph: side by side, neither would be readable.
  private static let stackedBelow: CGFloat = 640
  private static let quickBranches = 6

  init(project: Project, cwd: String) {
    self.project = project
    self.cwd = cwd
    _model = State(initialValue: GitGraphModel(cwd: cwd))
    _tab = State(initialValue: .commit)
  }

  /// Snapshot / preview initializer with pre-populated graph state. A nil graph is still loading.
  init(
    project: Project,
    cwd: String,
    previewGraph: GitGraphData?,
    previewDetails: [String: GitCommitDetail] = [:],
    initialSelection: String? = nil,
    query: String = "",
    tab: GitGraphInspectorTab = .commit,
    previewModel: GitGraphModel? = nil
  ) {
    self.project = project
    self.cwd = cwd
    _tab = State(initialValue: tab)
    _model = State(
      initialValue: previewModel ?? GitGraphModel(
        cwd: cwd,
        previewGraph: previewGraph,
        previewDetails: previewDetails,
        initialSelection: initialSelection,
        query: query
      )
    )
  }

  private var isWorktreeCheckout: Bool {
    URL(fileURLWithPath: cwd).standardizedFileURL.path
      != URL(fileURLWithPath: project.path).standardizedFileURL.path
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      Hairline()
      content
    }
    .themedSurface(.content)
    .onAppear {
      if !model.isStaticPreview && model.graph == nil {
        model.refresh()
      } else {
        listFocused = true
      }
    }
    .onDisappear { model.cancel() }
    .onKeyPress(.escape) { escape(refocusList: true) }
  }

  /// Esc clears the filter first, then closes the graph.
  private func escape(refocusList: Bool) -> KeyPress.Result {
    if model.query.isEmpty {
      appModel.closeGitGraph()
    } else {
      model.query = ""
      if refocusList { listFocused = true }
    }
    return .handled
  }

  // MARK: Header

  private var header: some View {
    HStack(spacing: 8) {
      Text(project.name)
        .font(Theme.ui(13, .semibold)).foregroundStyle(Theme.text)
        .lineLimit(1).layoutPriority(1)
      if isWorktreeCheckout {
        HStack(spacing: 4) {
          Image(systemName: "folder").font(.system(size: 10))
          Text(URL(fileURLWithPath: cwd).lastPathComponent)
            .font(Theme.ui(12)).lineLimit(1).truncationMode(.middle)
        }
        .foregroundStyle(Theme.textMuted)
        .help("Showing the worktree at \(cwd)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Worktree \(URL(fileURLWithPath: cwd).lastPathComponent)")
      }
      if let g = model.graph, g.state == .loaded {
        if g.isDetachedHead {
          notice("Detached HEAD", help: "Commit \(String((g.headHash ?? "HEAD").prefix(7))) is checked out, not a branch")
        }
        if g.workingTreeDirty > 0 {
          Button { appModel.openInspector(.diff) } label: {
            notice("\(g.workingTreeDirty) uncommitted", help: "Not in the graph until you commit. Click to see the changes.")
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      }
      Spacer(minLength: 6)
      if model.graph?.state == .loaded {
        GitFilterField(
          placeholder: "Filter commits", text: $model.query,
          onEscape: { escape(refocusList: false) },
          onMove: { _ = model.moveSelection(by: $0) },
          onSubmit: { listFocused = true })
          .help("Filter by message, hash, author or branch")
      }
      HStack(spacing: 2) {
        ChromeIconButton(symbol: "arrow.clockwise", help: "Refresh git history", busy: model.loading) {
          model.refresh()
        }
        .disabled(model.loading)
        .accessibilityLabel("Refresh git history")
        ChromeIconButton(symbol: "xmark", help: "Close (Esc)", iconSize: 11.5) { appModel.closeGitGraph() }
          .accessibilityLabel("Close branch graph")
      }
    }
    .padding(.leading, 16).padding(.trailing, 8)
    .frame(height: 42)
  }

  private func notice(_ text: String, help: String) -> some View {
    HStack(spacing: 5) {
      Circle().fill(Theme.amber).frame(width: 6, height: 6)
      Text(text).font(Theme.ui(12)).foregroundStyle(Theme.textDim)
    }
    .lineLimit(1).fixedSize()
    .padding(.leading, 4)
    .help(help)
  }

  // MARK: Content

  @ViewBuilder
  private var content: some View {
    if let graph = model.graph {
      switch graph.state {
      case .loaded:
        loadedBody(graph)
      case .notARepo:
        emptyState(
          symbol: "questionmark.folder",
          title: "Not a Git repository",
          message: "Create a repository here to start recording commits and branches.",
          suggestions: [
            GitCommandSuggestion(
              category: .navigate,
              title: "Create a repository",
              command: "git init -b main",
              explanation: "Creates a `.git` folder here and names the first branch `main`.",
              isReadOnly: false
            ),
            GitCommandSuggestion(
              category: .inspect,
              title: "Check for a repository",
              command: "git status",
              explanation: "Shows whether this folder is inside a Git repository.",
              isReadOnly: true
            ),
          ]
        )
      case .emptyRepo:
        let branch = graph.currentBranch ?? "main"
        emptyState(
          symbol: "tray",
          title: "No commits yet",
          message: "The graph starts with your first commit on `\(branch)`.",
          suggestions: [
            GitCommandSuggestion(
              category: .inspect,
              title: "See what would be committed",
              command: "git status",
              explanation: "Lists files in this folder that Git hasn't recorded yet.",
              isReadOnly: true
            ),
            GitCommandSuggestion(
              category: .navigate,
              title: "Make the first commit",
              command: "git add . && git commit -m \"Initial commit\"",
              explanation: "Records every file here as the first commit on `\(branch)`.",
              isReadOnly: false
            ),
          ]
        )
      case .error(let msg):
        emptyState(
          symbol: "exclamationmark.triangle",
          title: "Couldn't read Git history",
          message: msg,
          suggestions: [],
          showRetry: true
        )
      }
    } else {
      GitScreenMessage(symbol: nil, title: "Loading commits…")
    }
  }

  private func loadedBody(_ graph: GitGraphData) -> some View {
    ScrollViewReader { scrollProxy in
      GeometryReader { geo in
        let stacked = geo.size.width < Self.stackedBelow
        // One layout that turns, so neither pane loses its scroll position on a resize.
        let panes = stacked
          ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        VStack(spacing: 0) {
          branchBar(graph, scrollProxy: scrollProxy)
          Hairline()
          panes {
            graphPane(graph, scrollProxy: scrollProxy)
              .frame(maxWidth: .infinity, maxHeight: .infinity)
            Hairline(vertical: !stacked)
            inspectorPane(graph, scrollProxy: scrollProxy)
              .frame(width: stacked ? nil : min(410, max(300, geo.size.width * 0.36)))
              .frame(height: stacked ? geo.size.height * 0.42 : nil)
          }
        }
      }
      .onChange(of: model.initialScrollToken) { _, _ in
        listFocused = true
        if let target = model.selectedHash {
          Task { @MainActor in
            scrollProxy.scrollTo(target, anchor: .center)
          }
        }
      }
    }
  }

  private func jumpToCommit(_ hash: String, scrollProxy: ScrollViewProxy) {
    let hadFilter = !model.query.isEmpty
    model.query = ""
    model.select(hash)
    listFocused = true
    let scroll = { withAnimation(Theme.quick) { scrollProxy.scrollTo(hash, anchor: .center) } }
    // Wait one tick for the unfiltered graph rows to mount before scrolling.
    if hadFilter { Task { @MainActor in scroll() } } else { scroll() }
  }

  // MARK: Branches

  private func branchBar(_ graph: GitGraphData, scrollProxy: ScrollViewProxy) -> some View {
    // A few to click on. The rest are in the list, where they can be searched.
    let shownBranches = graph.branches.filter { model.showRemotes || !$0.isRemote }.prefix(Self.quickBranches)
    let selectedHash = model.selectedNode?.commit.hash
    return HStack(spacing: 6) {
      GitBranchPickerButton(
        graph: graph, showRemotes: model.showRemotes,
        onGo: { branch in
          if graph.node(branch.tipHash) != nil {
            jumpToCommit(branch.tipHash, scrollProxy: scrollProxy)
          } else {
            model.show(.branch(name: branch.name, isRemote: branch.isRemote))
          }
        },
        onScope: { model.show($0) })
        .layoutPriority(1)
      if graph.scope != .all {
        ChromeIconButton(symbol: "xmark", help: "Show all branches", size: 24, iconSize: 10) { model.show(.all) }
          .accessibilityLabel("Show all branches")
      }
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 2) {
          ForEach(shownBranches) { b in
            GitBranchButton(branch: b, main: graph.mainBranch, selected: selectedHash == b.tipHash) {
              jumpToCommit(b.tipHash, scrollProxy: scrollProxy)
            }
          }
        }
      }
      Button { model.toggleRemotes() } label: {
        HStack(spacing: 5) {
          Image(systemName: model.showRemotes ? "checkmark.square.fill" : "square")
            .font(.system(size: 11))
            .foregroundStyle(model.showRemotes ? Theme.accent : Theme.textMuted)
          Text("Remotes").font(Theme.ui(11, .medium)).foregroundStyle(Theme.textDim)
        }
        .fixedSize()
        .padding(.horizontal, 6).frame(height: 24)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(model.showRemotes ? "Hide remote branches" : "Show remote branches")
      .accessibilityAddTraits(model.showRemotes ? .isSelected : [])
      ChromeIconButton(symbol: "questionmark.circle", help: "What the graph's marks mean", active: keyShown, size: 24) {
        keyShown.toggle()
      }
      .accessibilityLabel("Graph key")
      .popover(isPresented: $keyShown, arrowEdge: .bottom) { GitGraphKey(graph: graph) }
    }
    .padding(.leading, 12).padding(.trailing, 9)
    .frame(height: 34)
  }

  // MARK: Commits

  private func graphPane(_ graph: GitGraphData, scrollProxy: ScrollViewProxy) -> some View {
    let filtering = !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let rows = model.visibleNodes
    let railW = GitGraphStyle.railWidth(for: graph.laneCount)
    let activeSelectedHash = model.selectedNode?.commit.hash

    return VStack(spacing: 0) {
      if filtering && !rows.isEmpty {
        HStack(spacing: 6) {
          Text("\(rows.count) of \(graph.nodes.count) commits match")
            .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
          Spacer()
          Button("Show all commits", action: clearFilter)
            .font(Theme.ui(11, .medium))
            .foregroundStyle(Theme.accent)
            .buttonStyle(.plain)
        }
        .lineLimit(1)
        .padding(.leading, 28).padding(.trailing, 14).frame(height: 28)
      }

      ScrollView {
        if rows.isEmpty {
          VStack(spacing: 12) {
            Text("No commits match “\(model.query)”")
              .font(Theme.ui(13, .medium)).foregroundStyle(Theme.textDim)
              .multilineTextAlignment(.center)
            GitScreenButton(title: "Clear Filter", action: clearFilter)
          }
          .frame(maxWidth: .infinity)
          .padding(.horizontal, 20).padding(.top, 72)
        } else if filtering {
          VStack(spacing: 0) {
            ForEach(rows) { row($0, selected: activeSelectedHash, railWidth: 28, inlineDot: true) }
          }
        } else {
          // Eager VStack (capped at ~200 commits) avoids LazyVStack viewport-edge phase loops.
          ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
              ForEach(graph.nodes) { row($0, selected: activeSelectedHash, railWidth: railW, inlineDot: false) }
            }
            GitGraphCanvas(graph: graph, selectedHash: activeSelectedHash, showRemotes: model.showRemotes)
            GitGraphRailHover(
              graph: graph, selected: model.selectedNode,
              onSelect: { node in
                model.select(node.commit.hash)
                listFocused = true
              },
              onFollow: { jumpToCommit($0.commit.hash, scrollProxy: scrollProxy) })
          }
          .padding(.top, 4).padding(.bottom, 12)
        }

        if graph.wasTruncated && !filtering {
          Text(graph.scope == .all
            ? "Showing the latest \(graph.commitCap) commits. Show only one branch to see further back."
            : "Showing the latest \(graph.commitCap) commits")
            .font(Theme.ui(11))
            .foregroundStyle(Theme.textMuted)
            .padding(.bottom, 14)
            .frame(maxWidth: .infinity)
        }
      }
      .background(Theme.bg)
      .focusable()
      .focusEffectDisabled()
      .focused($listFocused)
      .onKeyPress(keys: [.downArrow, .upArrow]) { press in
        let down = press.key == .downArrow
        guard press.modifiers.contains(.option), !filtering else { return step(down ? 1 : -1, scrollProxy) }
        if let target = model.moveAlongLine(newer: !down) { scrollProxy.scrollTo(target) }
        return .handled
      }
    }
  }

  private func clearFilter() {
    model.query = ""
    listFocused = true
  }

  private func step(_ delta: Int, _ scrollProxy: ScrollViewProxy) -> KeyPress.Result {
    if let target = model.moveSelection(by: delta) { scrollProxy.scrollTo(target) }
    return .handled
  }

  /// Filtered rows draw their own dot; the full graph leaves the rail to `GitGraphCanvas`.
  private func row(_ node: GitGraphNode, selected: String?, railWidth: CGFloat, inlineDot: Bool) -> some View {
    GitGraphRow(
      node: node, isSelected: selected == node.commit.hash, showRemotes: model.showRemotes,
      railWidth: railWidth, drawInlineDot: inlineDot
    ) {
      model.select(node.commit.hash)
      listFocused = true
    }
    .id(node.commit.hash)
  }

  // MARK: Panel

  private func inspectorPane(_ graph: GitGraphData, scrollProxy: ScrollViewProxy) -> some View {
    VStack(spacing: 0) {
      HStack(spacing: 0) {
        ForEach(GitGraphInspectorTab.allCases, id: \.self) { t in
          GitScreenTab(title: t.title, active: tab == t) { tab = t }
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 6)
      .frame(height: 32)
      Hairline()
      ScrollView {
        if let node = model.selectedNode {
          switch tab {
          case .commit:
            GitCommitInspector(
              node: node,
              graph: graph,
              detail: model.selectedDetail,
              loadingDetail: model.loadingDetailHash == node.commit.hash,
              copiedHash: model.copiedHash,
              onCopyHash: { model.copyShortHash(node.commit.shortHash) },
              onJumpToCommit: { hash in jumpToCommit(hash, scrollProxy: scrollProxy) },
              onShowCommands: {
                commandCategory = .navigate
                tab = .commands
              }
            )
            .id(node.commit.hash)
          case .commands:
            GitCommandsInspector(
              node: node,
              graph: graph,
              detail: model.selectedDetail,
              copiedCommandID: model.copiedCommandID,
              category: $commandCategory,
              onCopy: { model.copyCommand($0) }
            )
          }
        } else {
          Text("Select a commit to see what it changed.")
            .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
      }
    }
  }

  // MARK: Empty / Error State

  private func emptyState(
    symbol: String,
    title: String,
    message: String,
    suggestions: [GitCommandSuggestion],
    showRetry: Bool = false
  ) -> some View {
    GitScreenMessage(symbol: symbol, title: title, message: message) {
      if showRetry {
        GitScreenButton(title: "Try Again", symbol: "arrow.clockwise") { model.refresh() }
      }
      if !suggestions.isEmpty {
        VStack(alignment: .leading, spacing: 14) {
          ForEach(suggestions) { s in
            GitCommandRow(suggestion: s, copied: model.copiedCommandID == s.id) { model.copyCommand(s) }
          }
        }
        .frame(maxWidth: 420)
        .padding(.top, 8)
      }
    }
  }
}

// MARK: - Branch Button

/// One branch in the bar over the graph; a click goes to its latest commit.
private struct GitBranchButton: View {
  let branch: GitBranchSummary
  let main: String?
  let selected: Bool
  let action: () -> Void
  @State private var hover = false

  var body: some View {
    let color = GitGraphStyle.laneColor(branch.colorIndex)
    Button(action: action) {
      HStack(spacing: 5) {
        if branch.isCurrent {
          Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(color)
        } else if branch.isRemote {
          Image(systemName: "cloud").font(.system(size: 9)).foregroundStyle(color)
        } else {
          Circle().fill(color).frame(width: 6, height: 6)
        }
        Text(branch.name.middleTruncated(to: 32))
          .font(Theme.mono(11, branch.isCurrent ? .semibold : .regular))
          .foregroundStyle(selected || branch.isCurrent || hover ? Theme.text : Theme.textDim)
        if !branch.isMain {
          HStack(spacing: 3) {
            if let ahead = branch.aheadOfMain, ahead > 0 { Text("↑\(ahead)") }
            if let behind = branch.behindMain, behind > 0 { Text("↓\(behind)") }
          }
          .font(Theme.ui(11)).monospacedDigit()
          .foregroundStyle(Theme.textMuted)
        }
      }
      .lineLimit(1).fixedSize()
      .padding(.horizontal, 8).frame(height: 24)
      .background(
        selected ? Theme.selected : (hover ? Theme.raised : .clear),
        in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help(GitGraphWording.branchHelp(branch, main: main))
    .accessibilityLabel(GitGraphWording.branchHelp(branch, main: main))
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

// MARK: - Commit Graph Row

/// The message leads and always starts at the same edge; branch names sit under it with the
/// author, so a long one never pushes the message aside.
private struct GitGraphRow: View {
  let node: GitGraphNode
  let isSelected: Bool
  let showRemotes: Bool
  let railWidth: CGFloat
  let drawInlineDot: Bool
  let onSelect: () -> Void
  @State private var hover = false

  var body: some View {
    let c = node.commit
    let laneColor = GitGraphStyle.laneColor(node.colorIndex)
    let labels = GitRefLabel.labels(c.refs, showRemotes: showRemotes)

    HStack(spacing: 0) {
      ZStack {
        if drawInlineDot {
          Circle().fill(laneColor).frame(width: 7, height: 7)
        }
      }
      .frame(width: railWidth, height: GitGraphStyle.rowHeight)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 10) {
          Text(c.subject)
            .font(Theme.ui(13, c.isHead ? .semibold : .regular))
            .foregroundStyle(Theme.text)
            .lineLimit(1)
          Spacer(minLength: 0)
          Text(CompactAge.text(since: c.date))
            .font(Theme.ui(11)).monospacedDigit()
            .foregroundStyle(Theme.textMuted)
            .lineLimit(1).fixedSize()
            .accessibilityLabel(c.date.formatted(.relative(presentation: .named)))
        }
        HStack(spacing: 7) {
          if labels.count > 1 {
            // As many names as fit whole; the rest are counted.
            ViewThatFits(in: .horizontal) {
              if labels.count > 2 { names(labels, showing: 3, laneColor) }
              names(labels, showing: 2, laneColor)
              names(labels, showing: 1, laneColor)
            }
          } else {
            names(labels, showing: 1, laneColor)
          }
          Text(c.shortHash)
            .font(Theme.mono(10.5))
            .foregroundStyle(Theme.textMuted)
            .lineLimit(1).fixedSize()
        }
        .frame(height: 16)
      }
      .padding(.trailing, 14)
    }
    .frame(height: GitGraphStyle.rowHeight)
    .background(isSelected ? Theme.selected : (hover ? Theme.raised.opacity(0.45) : .clear))
    .contentShape(Rectangle())
    .onTapGesture(perform: onSelect)
    .onHover { hover = $0 }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
  }

  private func names(_ labels: [GitRefLabel], showing count: Int, _ laneColor: Color) -> some View {
    let c = node.commit
    let hidden = labels.dropFirst(count).map(\.ref.name)
    return HStack(spacing: 7) {
      ForEach(labels.prefix(count)) { GitRefLabelView(label: $0, laneColor: laneColor) }
      if !hidden.isEmpty {
        Text("+\(hidden.count)")
          .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
          .fixedSize()
          .help(hidden.joined(separator: "\n"))
          .accessibilityLabel("and " + hidden.joined(separator: ", "))
      }
      // Filtered rows have no rail to follow, so each says which branch it is on.
      if drawInlineDot, labels.isEmpty, let line = node.lineName {
        Text(line.middleTruncated(to: 28)).font(Theme.mono(10.5)).foregroundStyle(laneColor)
          .lineLimit(1).fixedSize()
      }
      // A small ideal width: the author gives way before a name is dropped.
      Text(c.isMerge ? (c.author.isEmpty ? "Merge" : "\(c.author) · merge") : c.author)
        .font(Theme.ui(11))
        .foregroundStyle(Theme.textMuted)
        .lineLimit(1)
        .frame(minWidth: 0, idealWidth: 48, maxWidth: .infinity, alignment: .leading)
    }
  }
}

/// A branch, tag or HEAD on a commit. A remote branch at the same commit as the local branch
/// of that name is told by a cloud on the local one instead of repeating the name.
private struct GitRefLabel: Identifiable {
  let ref: GitRef
  var remotes: [String] = []
  var id: String { ref.id }

  static func labels(_ refs: [GitRef], showRemotes: Bool) -> [GitRefLabel] {
    guard !refs.isEmpty else { return [] }
    let remotes = showRemotes ? refs.filter { $0.kind == .remote } : []
    var folded: Set<String> = []
    var out: [GitRefLabel] = []
    for ref in refs where ref.kind != .remote {
      let same = ref.kind == .local
        ? remotes.map(\.name).filter { GitGraph.stripRemotePrefix($0) == ref.name } : []
      folded.formUnion(same)
      out.append(GitRefLabel(ref: ref, remotes: same))
    }
    // Local branches first, then remote-only ones, then tags: the order people look for them.
    let tags = out.filter { $0.ref.kind == .tag }
    return out.filter { $0.ref.kind != .tag }
      + remotes.filter { !folded.contains($0.name) }.map { GitRefLabel(ref: $0) } + tags
  }

  var help: String {
    switch ref.kind {
    case .head: "Detached HEAD: this commit is checked out, not a branch"
    case .tag: "Tag \(ref.name)"
    case .remote: "Remote branch \(ref.name)"
    case .local:
      "Branch \(ref.name)" + (ref.isCurrent ? ", checked out" : "")
        + (remotes.isEmpty ? "" : ", same as \(remotes.joined(separator: ", "))")
    }
  }
}

private struct GitRefLabelView: View {
  let label: GitRefLabel
  let laneColor: Color

  var body: some View {
    let ref = label.ref
    let here = ref.isCurrent || ref.kind == .head
    let branch = here || ref.kind == .local
    let tint = ref.kind == .head ? Theme.amber : laneColor
    HStack(spacing: 4) {
      if here { icon("checkmark", 8, .bold) }
      if ref.kind == .remote { icon("cloud", 9) }
      if ref.kind == .tag { icon("tag", 9) }
      Text(ref.name.middleTruncated(to: 28)).font(Theme.mono(10.5, here ? .semibold : .medium))
      if !label.remotes.isEmpty { icon("cloud", 9).opacity(0.75) }
    }
    .foregroundStyle(here ? tint.contrastingInk : branch ? tint : Theme.textMuted)
    .lineLimit(1).truncationMode(.middle)
    .padding(.horizontal, branch ? 5 : 0).frame(height: 16)
    .background(
      here ? tint : branch ? tint.opacity(0.13) : .clear,
      in: RoundedRectangle(cornerRadius: Theme.corner(4)))
    .layoutPriority(1)
    .help(label.help)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(label.help)
  }

  private func icon(_ name: String, _ size: CGFloat, _ weight: Font.Weight = .regular) -> some View {
    Image(systemName: name).font(.system(size: size, weight: weight))
  }
}
