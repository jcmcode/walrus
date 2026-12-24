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
  /// Every folder of the repository, read with the graph: what can be done with a branch
  /// depends on where it is open.
  var worktrees: [GitWorktree] = []
  var unfinished: GitUnfinishedOperation?
  var selectedHash: String?
  /// The branch picked by name, for a commit that several point at.
  var selectedBranchID: String?
  var detailCache: [String: GitCommitDetail] = [:]
  var loadingDetailHash: String?
  var query = ""
  var showRemotes = true
  /// What to load next. `graph.scope` is what is on screen.
  private(set) var scope = GitGraphScope.all
  var copiedCommandID: String?
  var copiedHash = false
  /// Bumped after each initial/manual load so the view scrolls HEAD into view and grabs focus.
  var initialScrollToken = 0
  /// Bumped when a quiet reload selected what an operation made, which may be out of view.
  var revealToken = 0
  /// The folder is gone (its worktree was removed), so there is nothing here to go back to.
  var folderGone = false
  let isStaticPreview: Bool

  /// Whether a chat owns the folder, which then has to stay on its branch. Read after each load.
  @ObservationIgnored var keepsBranch: () -> Bool = { false }
  /// Selected once a load that shows it is done; until then the old graph is on screen.
  @ObservationIgnored private var pendingSelection: String?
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
    query: String = "",
    worktrees: [GitWorktree] = [],
    unfinished: GitUnfinishedOperation? = nil
  ) {
    self.cwd = cwd
    self.query = query
    self.worktrees = worktrees
    self.unfinished = unfinished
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

  /// The branches whose latest commit is the selected one, local ones first.
  var selectedBranches: [GitBranchSummary] {
    guard let graph, let hash = selectedNode?.commit.hash else { return [] }
    return graph.branches.filter { $0.tipHash == hash && (showRemotes || !$0.isRemote) }
  }

  /// Reload with other branches, landing on the scoped branch's latest commit.
  func show(_ scope: GitGraphScope) {
    guard !isStaticPreview else { return }
    self.scope = scope
    query = ""
    if case .branch(let name, let isRemote) = scope,
      let tip = graph?.allBranches.first(where: { $0.name == name && $0.isRemote == isRemote }) {
      pendingSelection = tip.tipHash
    } else {
      pendingSelection = nil
    }
    refresh()
  }

  func toggleRemotes() {
    showRemotes.toggle()
    // The graph was drawn from remote branches too, so hiding only their names isn't enough.
    refresh()
  }

  /// A `quiet` reload (after an operation, or on coming back to the app) keeps the scroll
  /// position, the keyboard and the selection, unless `select` names a commit to go to.
  func refresh(quiet: Bool = false, select wanted: String? = nil) {
    guard !isStaticPreview else { return }
    // One operation can ask twice, and the second load cancels the first.
    if let wanted { pendingSelection = wanted }
    let quiet = quiet && graph != nil
    loadTask?.cancel()
    detailTask?.cancel()
    loadingDetailHash = nil
    if !quiet {
      detailCache.removeAll()
      loading = true
    }
    let dir = cwd
    let (scope, remotes) = (scope, showRemotes)
    loadTask = Task {
      let (loaded, trees, unfinished, gone) = await Task.detached(priority: .userInitiated) {
        let graph = GitGraph.load(cwd: dir, scope: scope, includeRemotes: remotes)
        guard graph.state == .loaded else {
          return (graph, [GitWorktree](), GitUnfinishedOperation?.none, !FileManager.default.fileExists(atPath: dir))
        }
        return (
          GitGraphActions.countingBranches(graph, cwd: dir), Git.worktrees(dir).filter { !$0.removalInProgress }, Git.unfinishedOperation(dir), false)
      }.value
      guard !Task.isCancelled else { return }
      // A failed load keeps the asked-for branch for Try Again.
      if loaded.state == .loaded { self.scope = loaded.scope }
      self.loading = false
      if self.worktrees != trees { self.worktrees = trees }
      if self.unfinished != unfinished { self.unfinished = unfinished }
      if gone { self.folderGone = true }
      var data = loaded
      data.keepsBranch = self.keepsBranch()
      let wanted = self.pendingSelection
      self.pendingSelection = nil
      let same = self.graph == data
      if !same { self.graph = data }
      let nodes = data.nodes
      let known = { (hash: String?) in nodes.contains { $0.commit.hash == hash } }
      if quiet {
        if let wanted, known(wanted) {
          self.selectedHash = wanted
          self.selectedBranchID = nil
          self.revealToken += 1
        } else if !known(self.selectedHash) {
          self.selectedHash = data.headHash ?? data.nodes.first?.commit.hash
        }
        guard let selected = self.selectedHash else { return }
        // What a commit changed is fixed, but the branches that hold it aren't. Its details
        // stay on show until the new ones arrive.
        if !same { self.detailCache = self.detailCache.filter { $0.key == selected } }
        self.loadDetailIfNeeded(for: selected, immediate: true, again: !same)
        return
      }
      if let wanted, known(wanted) { self.selectedHash = wanted }
      // Preserve selection if it still exists, otherwise focus HEAD (or newest commit).
      if let cur = self.selectedHash, known(cur) {
        self.loadDetailIfNeeded(for: cur, immediate: true)
      } else {
        let initial = known(data.headHash) ? data.headHash : data.nodes.first?.commit.hash
        self.selectedHash = initial
        if let initial { self.loadDetailIfNeeded(for: initial, immediate: true) }
      }
      self.initialScrollToken += 1
    }
  }

  func select(_ hash: String, branch: String? = nil) {
    selectedBranchID = branch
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

  func loadDetailIfNeeded(for hash: String, immediate: Bool = false, again: Bool = false) {
    guard !isStaticPreview, again || detailCache[hash] == nil else { return }
    detailTask?.cancel()
    if detailCache[hash] == nil { loadingDetailHash = hash }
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
/// beside it, and a panel with what the selected commit did and what can be done with it. Every
/// change goes to `GitOperationSheet` first; nothing here runs git by itself.
struct GitGraphView: View {
  @Environment(AppModel.self) private var appModel
  let project: Project
  let cwd: String
  @State private var model: GitGraphModel
  @State private var tab: GitGraphInspectorTab
  /// Kept here so the chosen group survives moving to another commit.
  @State private var commandCategory: GitCommandSuggestion.Category?
  @State private var keyShown = false
  @State private var switching = false
  /// The outcome whose commit was already selected, so later reloads leave the selection alone.
  @State private var shownOutcome: UUID?
  /// Chats that work in this folder, for an unfinished merge or rebase.
  @State private var helpers: [ThreadInfo] = []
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
    worktrees: [GitWorktree] = [],
    unfinished: GitUnfinishedOperation? = nil,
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
        query: query,
        worktrees: worktrees,
        unfinished: unfinished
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
      bars
      content
    }
    .themedSurface(.content)
    .onAppear {
      // Already seen, or done before this graph opened: it doesn't move the selection.
      shownOutcome = appModel.gitOperationOutcome?.id
      model.keepsBranch = { [cwd, weak appModel] in
        appModel.map { $0.worktreeOwnerBlocker(cwd, users: $0.checkoutUsers(cwd)) != nil } ?? false
      }
      if !model.isStaticPreview && model.graph == nil {
        model.refresh()
      } else {
        listFocused = true
      }
    }
    .onDisappear { model.cancel() }
    .onKeyPress(.escape) { escape(refocusList: true) }
    .onChange(of: appModel.gitRevision) { reload() }
    .onChange(of: appModel.switchedCheckout?.revision) { reload() }
    // Commits and branches change in terminals and other apps. Coming back is when it matters.
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
    .onChange(of: model.unfinished, initial: true) {
      let root = model.graph?.repoRoot ?? cwd
      helpers = model.unfinished == nil ? [] : appModel.threads.filter {
        !$0.archived && !$0.isHidden && !$0.isSubagent && $0.terminalHandoff != true
          && !appModel.worktreeUnavailable($0.id) && WorktreeRelease.uses($0, root: root)
      }
    }
    .onChange(of: model.folderGone) { _, gone in
      if gone, isWorktreeCheckout { appModel.openGitGraph(project, cwd: project.path) }
    }
  }

  private func reload() {
    let outcome = appModel.gitOperationOutcome.flatMap { $0.project == project.id ? $0 : nil }
    let fresh = outcome?.id != shownOutcome
    shownOutcome = outcome?.id
    model.refresh(quiet: true, select: fresh ? outcome?.result.commit : nil)
  }

  /// What a button or a menu item asks for. Only going to another folder happens at once.
  private func perform(_ action: GitGraphAction) {
    switch action.kind {
    case .review(let operation):
      appModel.reviewGitOperation(operation, project: project.id, cwd: cwd)
    case .goTo(let path):
      go(to: path)
    case .removeWorktree(let path):
      // A chat's own worktree is taken down with the chat's settings and recovery in mind, by
      // the same dialog the sidebar uses.
      let owner = appModel.threads.first {
        $0.isWorktree && Git.canonicalPath($0.effectiveWorktreePath) == Git.canonicalPath(path)
          && appModel.worktreeRelease(for: $0) != nil
      }
      if let owner {
        appModel.worktreeRemovalRequest = owner.id
      } else {
        appModel.reviewGitOperation(.removeWorktree(path: path), project: project.id, cwd: cwd)
      }
    }
  }

  private func go(to path: String) {
    // Keep the project's spelling of its folder (/tmp and /private/tmp are the same one).
    let isProject = Git.canonicalPath(project.path) == Git.canonicalPath(path)
    appModel.openGitGraph(project, cwd: isProject ? project.path : path)
  }

  // MARK: Bars

  @ViewBuilder private var bars: some View {
    if let unfinished = model.unfinished {
      GitUnfinishedBar(operation: unfinished, chats: helpers) { chat in
        appModel.closeGitGraph()
        appModel.stageInComposer(GitGraphWording.finishRequest(unfinished), thread: chat.id)
      } openTerminal: {
        appModel.closeGitGraph()
        appModel.openTerminal(in: cwd, typing: "git status")
      }
      Hairline()
    }
    if let outcome = appModel.gitOperationOutcome, outcome.project == project.id {
      GitOutcomeBar(outcome: outcome) { go(to: $0) }
        .id(outcome.id)
      Hairline()
    }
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
      if model.graph == nil || model.graph?.state == .loaded || model.graph?.state == .emptyRepo { folderButton }
      if let g = model.graph, g.state == .loaded {
        if g.isDetachedHead {
          notice("Detached HEAD", help: "Commit \(String((g.headHash ?? "HEAD").prefix(7))) is checked out, not a branch")
        }
        if g.workingTreeDirty > 0 {
          // The chat in front can be on another machine; this is the checkout here.
          let opens = appModel.offersInspector
          Button { appModel.openInspector(.diff) } label: {
            notice("\(g.workingTreeDirty) uncommitted",
              help: "Not in the graph until you commit." + (opens ? " Click to see the changes." : ""))
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .disabled(!opens)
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

  /// The folder and its branch, and the way to another of either.
  private var folderButton: some View {
    let graph = model.graph
    let branch = graph?.currentBranch
    let folder = URL(fileURLWithPath: cwd).lastPathComponent
    return Button { switching = true } label: {
      HStack(spacing: 5) {
        Image(systemName: isWorktreeCheckout ? "square.stack.3d.up" : "arrow.triangle.branch").font(.system(size: 10))
        // A worktree is usually named after its branch; saying both would only push things out.
        if isWorktreeCheckout, branch.map({ !Self.names($0, folder) }) ?? true {
          Text(folder).font(Theme.ui(12)).truncationMode(.middle)
        }
        if let branch {
          Text(branch).font(Theme.mono(11.5)).truncationMode(.middle)
        } else if let head = graph?.headHash {
          Text(head.prefix(7)).font(Theme.mono(11.5))
        }
        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textMuted)
      }
      .lineLimit(1)
      .foregroundStyle(Theme.textDim)
      .padding(.horizontal, 7).frame(height: 24)
      .outlined(Theme.raised)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("\(cwd)\nGo to another folder or branch")
    .accessibilityLabel("Folder \(folder)" + (branch.map { ", branch \($0)" } ?? "") + ". Go to another")
    .popover(isPresented: $switching, arrowEdge: .bottom) {
      CheckoutSwitcher(cwd: cwd, graph: .init(
        go: { go(to: $0) },
        review: { appModel.reviewGitOperation($0, project: project.id, cwd: cwd) }))
    }
  }

  private static func names(_ branch: String, _ folder: String) -> Bool {
    let flat = { (s: String) in String(s.map { $0.isLetter || $0.isNumber ? $0 : "-" }) }
    let a = flat(branch), b = flat(folder)
    return a == b || a.hasSuffix(b) || b.hasSuffix(a)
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
      .onChange(of: model.revealToken) {
        guard let target = model.selectedHash else { return }
        Task { @MainActor in withAnimation(Theme.quick) { scrollProxy.scrollTo(target) } }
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

  private func jumpToCommit(_ hash: String, branch: String? = nil, scrollProxy: ScrollViewProxy) {
    let hadFilter = !model.query.isEmpty
    model.query = ""
    model.select(hash, branch: branch)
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
              jumpToCommit(b.tipHash, branch: b.id, scrollProxy: scrollProxy)
            }
            .contextMenu { GitBranchMenu(branch: b, graph: graph, worktrees: model.worktrees, perform: perform) }
          }
        }
      }
      // More of them continue past the edge.
      .mask {
        HStack(spacing: 0) {
          Color.black
          LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 18)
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
            ForEach(rows) { row($0, graph, selected: activeSelectedHash, railWidth: 28, inlineDot: true) }
          }
        } else {
          // Eager VStack (capped at ~200 commits) avoids LazyVStack viewport-edge phase loops.
          ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
              ForEach(graph.nodes) { row($0, graph, selected: activeSelectedHash, railWidth: railW, inlineDot: false) }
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
  private func row(_ node: GitGraphNode, _ graph: GitGraphData, selected: String?, railWidth: CGFloat, inlineDot: Bool) -> some View {
    GitGraphRow(
      node: node, isSelected: selected == node.commit.hash, showRemotes: model.showRemotes,
      railWidth: railWidth, drawInlineDot: inlineDot, graph: graph, worktrees: model.worktrees, perform: perform
    ) {
      model.select(node.commit.hash)
      listFocused = true
    }
    .contextMenu {
      GitCommitMenu(
        commit: node.commit, graph: graph, worktrees: model.worktrees, showRemotes: model.showRemotes, perform: perform)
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
            VStack(spacing: 0) {
              let tips = model.selectedBranches
              if let branch = tips.first(where: { $0.id == model.selectedBranchID })
                ?? tips.first(where: \.isCurrent) ?? tips.first
              {
                GitBranchSection(
                  branch: branch, others: tips.filter { $0 != branch }, graph: graph, worktrees: model.worktrees,
                  choose: { model.selectedBranchID = $0.id }, perform: perform)
                Hairline()
              }
              GitCommitInspector(
                node: node,
                graph: graph,
                detail: model.selectedDetail,
                loadingDetail: model.loadingDetailHash == node.commit.hash,
                copiedHash: model.copiedHash,
                onCopyHash: { model.copyShortHash(node.commit.shortHash) },
                onJumpToCommit: { hash in jumpToCommit(hash, scrollProxy: scrollProxy) },
                actions: tips.isEmpty ? GitGraphActions.commit(node.commit, in: graph) : [],
                perform: perform
              )
              .id(node.commit.hash)
            }
          case .commands:
            GitCommandsInspector(
              node: node,
              graph: graph,
              detail: model.selectedDetail,
              copiedCommandID: model.copiedCommandID,
              category: $commandCategory,
              onCopy: { model.copyCommand($0) },
              onOpenTerminal: openTerminal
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

  /// Types the command in a new terminal here, which is behind the graph. The user runs it.
  private func openTerminal(_ suggestion: GitCommandSuggestion) {
    appModel.closeGitGraph()
    appModel.openTerminal(in: cwd, typing: suggestion.command)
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
            GitCommandRow(suggestion: s, copied: model.copiedCommandID == s.id, onOpenTerminal: { openTerminal(s) }) {
              model.copyCommand(s)
            }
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
  let graph: GitGraphData
  let worktrees: [GitWorktree]
  let perform: (GitGraphAction) -> Void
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
      ForEach(labels.prefix(count)) { label in
        GitRefLabelView(label: label, laneColor: laneColor)
          .contextMenu {
            GitRefMenu(
              ref: label.ref, commit: c, graph: graph, worktrees: worktrees, showRemotes: showRemotes, perform: perform)
          }
      }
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
