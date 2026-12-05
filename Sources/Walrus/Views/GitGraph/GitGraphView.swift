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
    previewGraph: GitGraphData,
    previewDetails: [String: GitCommitDetail] = [:],
    initialSelection: String? = nil
  ) {
    self.cwd = cwd
    self.graph = previewGraph
    self.detailCache = previewDetails
    self.selectedHash = initialSelection ?? previewGraph.headHash ?? previewGraph.nodes.first?.commit.hash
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

  func refresh() {
    guard !isStaticPreview else { return }
    loadTask?.cancel()
    detailTask?.cancel()
    detailCache.removeAll()
    loadingDetailHash = nil
    loading = true
    let dir = cwd
    loadTask = Task {
      let data = await Task.detached(priority: .userInitiated) {
        GitGraph.load(cwd: dir, commitCap: GitGraph.defaultCommitCap)
      }.value
      guard !Task.isCancelled else { return }
      self.graph = data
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
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(suggestion.command, forType: .string)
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
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(hash, forType: .string)
    copiedHash = true
    copyHashTask?.cancel()
    copyHashTask = Task {
      try? await Task.sleep(nanoseconds: 1_200_000_000)
      if !Task.isCancelled { copiedHash = false }
    }
  }
}

// MARK: - Main Screen

/// Educational Git Branch Graph screen.
/// Shows `main` as a linear vertical spine with offshoot branches, HEAD / detached HEAD state,
/// commit inspection (files changed, containing branches, parent links), and copy-only
/// contextual git command suggestions.
struct GitGraphView: View {
  @Environment(AppModel.self) private var appModel
  let project: Project
  let cwd: String
  @State private var model: GitGraphModel
  @FocusState private var listFocused: Bool

  init(project: Project, cwd: String) {
    self.project = project
    self.cwd = cwd
    _model = State(initialValue: GitGraphModel(cwd: cwd))
  }

  /// Snapshot / preview initializer with pre-populated graph state.
  init(
    project: Project,
    cwd: String,
    previewGraph: GitGraphData,
    previewDetails: [String: GitCommitDetail] = [:],
    initialSelection: String? = nil
  ) {
    self.project = project
    self.cwd = cwd
    _model = State(
      initialValue: GitGraphModel(
        cwd: cwd,
        previewGraph: previewGraph,
        previewDetails: previewDetails,
        initialSelection: initialSelection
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
    .onKeyPress(.escape) {
      if !model.query.isEmpty {
        model.query = ""
        listFocused = true
      } else {
        appModel.closeGitGraph()
      }
      return .handled
    }
  }

  // MARK: Header

  private var header: some View {
    HStack(spacing: 10) {
      ZStack {
        RoundedRectangle(cornerRadius: Theme.radius)
          .fill(Theme.accent.opacity(0.14))
          .frame(width: 28, height: 28)
        Image(systemName: "arrow.triangle.merge")
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(Theme.accent)
      }

      VStack(alignment: .leading, spacing: 1.5) {
        HStack(spacing: 7) {
          Text(project.name)
            .font(Theme.ui(13.5, .semibold))
            .foregroundStyle(Theme.text)
            .lineLimit(1)
          Text("Git Branch Graph")
            .font(Theme.ui(12, .medium))
            .foregroundStyle(Theme.textMuted)
            .lineLimit(1)
          if isWorktreeCheckout {
            Text(URL(fileURLWithPath: cwd).lastPathComponent)
              .font(Theme.mono(10))
              .foregroundStyle(Theme.textDim)
              .padding(.horizontal, 6).padding(.vertical, 1.5)
              .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.corner(3)))
              .lineLimit(1)
              .help("Inspecting worktree checkout at \(cwd)")
          }
          if let g = model.graph, g.state == .loaded {
            if g.isDetachedHead {
              statusBadge("DETACHED HEAD", symbol: "circle.dashed", tint: Theme.amber)
            } else if let branch = g.currentBranch {
              let headTint = g.nodes.first(where: { $0.commit.isHead })
                .map { GitGraphStyle.laneColor($0.colorIndex) } ?? Theme.accent
              statusBadge("HEAD → \(branch)", symbol: "arrow.triangle.branch", tint: headTint)
            }
            if g.workingTreeDirty > 0 {
              Button {
                appModel.openInspector(.diff)
              } label: {
                statusBadge(
                  "\(g.workingTreeDirty) uncommitted",
                  symbol: "pencil.line",
                  tint: Theme.amber
                )
              }
              .buttonStyle(.plain)
              .help("Working-tree edits aren't committed to the graph yet — click to view Changes")
            }
          }
        }
        if let g = model.graph {
          InlineCodeText(
            GitGraphCommands.repoOverview(graph: g),
            baseFont: Theme.ui(11),
            monoFont: Theme.mono(10.5, .medium),
            baseColor: Theme.textMuted,
            codeColor: Theme.textDim
          )
          .lineLimit(1)
        } else {
          Text("Reading repository history…")
            .font(Theme.ui(11))
            .foregroundStyle(Theme.textMuted)
        }
      }
      .layoutPriority(1)

      Spacer(minLength: 6)

      if model.graph?.state == .loaded {
        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass")
            .font(.system(size: 11))
            .foregroundStyle(Theme.textMuted)
          TextField("Filter commits or branches", text: $model.query)
            .textFieldStyle(.plain)
            .font(Theme.ui(11.5))
            .foregroundStyle(Theme.text)
            .onKeyPress(.escape) {
              if !model.query.isEmpty {
                model.query = ""
              } else {
                appModel.closeGitGraph()
              }
              return .handled
            }
            .onKeyPress(.downArrow) {
              _ = model.moveSelection(by: 1)
              return .handled
            }
            .onKeyPress(.upArrow) {
              _ = model.moveSelection(by: -1)
              return .handled
            }
            .onSubmit { listFocused = true }
          if !model.query.isEmpty {
            Button { model.query = "" } label: {
              Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textMuted)
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 8)
        .frame(minWidth: 130, idealWidth: 195, maxWidth: 210)
        .frame(height: 24)
        .themedSurface(.field, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))

        Button {
          model.showRemotes.toggle()
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "cloud")
              .font(.system(size: 10))
            Text("Remotes")
              .font(Theme.ui(11, .medium))
          }
          .foregroundStyle(model.showRemotes ? Theme.accent : Theme.textMuted)
          .padding(.horizontal, 8).frame(height: 24)
          .background(
            model.showRemotes ? Theme.selected : Theme.raised,
            in: RoundedRectangle(cornerRadius: Theme.radiusSmall)
          )
          .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusSmall)
              .stroke(model.showRemotes ? Theme.accent.opacity(0.4) : Theme.border, lineWidth: 1)
          )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(model.showRemotes ? "Hide remote-tracking branch labels" : "Show remote-tracking branch labels")
      }

      ChromeIconButton(
        symbol: "arrow.clockwise",
        help: "Refresh git history",
        busy: model.loading
      ) {
        model.refresh()
      }
      .disabled(model.loading)

      ChromeIconButton(symbol: "xmark", help: "Close (Esc)") {
        appModel.closeGitGraph()
      }
    }
    .padding(.horizontal, 14).padding(.vertical, 9)
    .background(Theme.sidebar)
  }

  private func statusBadge(_ text: String, symbol: String, tint: Color) -> some View {
    HStack(spacing: 4) {
      Image(systemName: symbol).font(.system(size: 9.5, weight: .semibold))
      Text(text).font(Theme.mono(10.5, .medium)).lineLimit(1)
    }
    .foregroundStyle(tint)
    .padding(.horizontal, 7).padding(.vertical, 2)
    .background(tint.opacity(0.13), in: Capsule())
    .overlay(Capsule().strokeBorder(tint.opacity(0.28), lineWidth: 1))
    .fixedSize()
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
          message: "This folder isn't tracked by Git yet. Initialize a repository to start recording commits and branches.",
          suggestions: [
            GitCommandSuggestion(
              category: .navigate,
              title: "Initialize a new Git repository",
              command: "git init -b main",
              explanation: "Creates a `.git` folder here and sets `main` as your initial branch.",
              isReadOnly: false
            ),
            GitCommandSuggestion(
              category: .inspect,
              title: "Check repository status",
              command: "git status",
              explanation: "Shows whether the current directory is inside a Git repository.",
              isReadOnly: true
            ),
          ]
        )
      case .emptyRepo:
        emptyState(
          symbol: "tray",
          title: "No commits yet",
          message: "This repository is initialized on branch `\(graph.currentBranch ?? "main")`, but the graph starts once you record your first commit.",
          suggestions: [
            GitCommandSuggestion(
              category: .inspect,
              title: "See untracked files ready to commit",
              command: "git status",
              explanation: "Lists files in your folder that Git hasn't snapshotted yet.",
              isReadOnly: true
            ),
            GitCommandSuggestion(
              category: .navigate,
              title: "Stage files and create your first commit",
              command: "git add . && git commit -m \"Initial commit\"",
              explanation: "Snapshots your files into the root commit on `\(graph.currentBranch ?? "main")`.",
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
      VStack(spacing: 10) {
        ProgressView().controlSize(.small)
        Text("Loading commit graph…")
          .font(Theme.ui(12.5))
          .foregroundStyle(Theme.textMuted)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Theme.bg)
    }
  }

  private func loadedBody(_ graph: GitGraphData) -> some View {
    ScrollViewReader { scrollProxy in
      GeometryReader { geo in
        let inspectorWidth = min(410, max(300, geo.size.width * 0.36))
        VStack(spacing: 0) {
          branchBar(graph, scrollProxy: scrollProxy)
          Hairline()
          HStack(spacing: 0) {
            graphPane(graph, scrollProxy: scrollProxy)
              .frame(maxWidth: .infinity, maxHeight: .infinity)
            Hairline(vertical: true)
            inspectorPane(graph, scrollProxy: scrollProxy)
              .frame(width: inspectorWidth)
              .frame(maxHeight: .infinity)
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
    if hadFilter {
      // Wait one tick for the unfiltered graph rows to mount before scrolling.
      Task { @MainActor in
        withAnimation(Theme.quick) { scrollProxy.scrollTo(hash, anchor: .center) }
      }
    } else {
      withAnimation(Theme.quick) { scrollProxy.scrollTo(hash, anchor: .center) }
    }
  }

  // MARK: Branch Quick-Jump & Educational Legend Bar

  private func branchBar(_ graph: GitGraphData, scrollProxy: ScrollViewProxy) -> some View {
    let shownBranches = graph.branches.filter { model.showRemotes || !$0.isRemote }
    let selectedHash = model.selectedNode?.commit.hash
    return HStack(spacing: 10) {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          Text("BRANCHES")
            .font(Theme.mono(9.5, .semibold))
            .tracking(0.5)
            .foregroundStyle(Theme.textFaint)
            .padding(.trailing, 2)

          ForEach(shownBranches) { b in
            let color = GitGraphStyle.laneColor(b.colorIndex)
            let isTipSelected = selectedHash == b.tipHash
            Button {
              jumpToCommit(b.tipHash, scrollProxy: scrollProxy)
            } label: {
              HStack(spacing: 5) {
                Circle()
                  .fill(b.isRemote ? color.opacity(0.6) : color)
                  .frame(width: 6.5, height: 6.5)
                if b.isCurrent {
                  Text("HEAD →")
                    .font(Theme.mono(9.5, .semibold))
                    .foregroundStyle(color)
                }
                Text(b.name)
                  .font(Theme.mono(10.5, b.isMain || b.isCurrent ? .semibold : .medium))
                  .foregroundStyle(isTipSelected ? Theme.text : Theme.textDim)
                  .lineLimit(1)
                if let ahead = b.aheadOfMain, ahead > 0 {
                  Text("+\(ahead)")
                    .font(Theme.mono(9.5))
                    .foregroundStyle(Theme.green)
                }
                if let behind = b.behindMain, behind > 0 {
                  Text("-\(behind)")
                    .font(Theme.mono(9.5))
                    .foregroundStyle(Theme.textMuted)
                }
              }
              .padding(.horizontal, 8).padding(.vertical, 3.5)
              .background(
                isTipSelected ? color.opacity(0.16) : Theme.raised,
                in: RoundedRectangle(cornerRadius: Theme.radiusSmall)
              )
              .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusSmall)
                  .stroke(isTipSelected ? color.opacity(0.65) : Theme.border, lineWidth: 1)
              )
            }
            .buttonStyle(.plain)
            .help(branchTooltip(b, main: graph.mainBranch))
          }
        }
        .padding(.vertical, 6)
      }

      Spacer(minLength: 4)

      HStack(spacing: 10) {
        legendItem(dot: Theme.accent, label: "\(graph.mainBranch ?? "main") spine")
        legendHeadItem(tint: graph.isDetachedHead ? Theme.amber : Theme.accent)
        legendMergeItem
        Text("newest on top")
          .font(Theme.ui(10))
          .foregroundStyle(Theme.textMuted)
        HStack(spacing: 4) {
          KeyHint("↑↓")
          Text("step").font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted)
        }
      }
      .fixedSize()
    }
    .padding(.horizontal, 14)
    .background(Theme.panel.opacity(0.65))
  }

  private func branchTooltip(_ b: GitBranchSummary, main: String?) -> String {
    var parts = [b.isRemote ? "Remote branch \(b.name)" : "Branch \(b.name)"]
    if b.isCurrent { parts.append("checked out") }
    if b.isMain { parts.append("main spine") }
    if let main, !b.isMain, let a = b.aheadOfMain, let beh = b.behindMain {
      parts.append("\(a) ahead, \(beh) behind \(main)")
    }
    parts.append("click to jump to tip")
    return parts.joined(separator: " · ")
  }

  private func legendItem(dot: Color, label: String) -> some View {
    HStack(spacing: 4) {
      Circle().fill(dot).frame(width: 6.5, height: 6.5)
      Text(label).font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted)
    }
  }

  private func legendHeadItem(tint: Color) -> some View {
    HStack(spacing: 4) {
      ZStack {
        Circle().stroke(tint, lineWidth: 1.5).frame(width: 9, height: 9)
        Circle().fill(tint).frame(width: 4, height: 4)
      }
      Text("HEAD").font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted)
    }
  }

  private var legendMergeItem: some View {
    HStack(spacing: 4) {
      ZStack {
        Circle().stroke(Theme.textDim, lineWidth: 1.5).frame(width: 7.5, height: 7.5)
        Circle().fill(Theme.textDim).frame(width: 2.5, height: 2.5)
      }
      Text("merge").font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted)
    }
  }

  // MARK: Left Pane — Interactive Commit Graph

  private func graphPane(_ graph: GitGraphData, scrollProxy: ScrollViewProxy) -> some View {
    let filtering = !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let rows = model.visibleNodes
    let railW = GitGraphStyle.railWidth(for: graph.laneCount)
    let activeSelectedHash = model.selectedNode?.commit.hash

    return VStack(spacing: 0) {
      if filtering {
        HStack(spacing: 6) {
          Image(systemName: "line.3.horizontal.decrease.circle")
            .font(.system(size: 11))
            .foregroundStyle(Theme.accent)
          Text("Showing \(rows.count) of \(graph.nodes.count) commits matching “\(model.query)”")
            .font(Theme.ui(11.5))
            .foregroundStyle(Theme.textDim)
          Spacer()
          Button("Clear filter to show graph") {
            model.query = ""
            listFocused = true
          }
          .font(Theme.ui(11, .medium))
          .foregroundStyle(Theme.accent)
          .buttonStyle(.plain)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Theme.selected.opacity(0.6))
        Hairline()
      }

      ScrollView {
        if rows.isEmpty {
          VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
              .font(.system(size: 22, weight: .light))
              .foregroundStyle(Theme.textFaint)
            Text("No commits match “\(model.query)”")
              .font(Theme.ui(12.5, .medium))
              .foregroundStyle(Theme.textMuted)
          }
          .frame(maxWidth: .infinity)
          .padding(.top, 72)
        } else if filtering {
          VStack(spacing: 0) {
            ForEach(rows) { node in
              GitGraphRow(
                node: node,
                isSelected: activeSelectedHash == node.commit.hash,
                showRemotes: model.showRemotes,
                railWidth: 28,
                drawInlineDot: true
              ) {
                model.select(node.commit.hash)
                listFocused = true
              }
              .id(node.commit.hash)
            }
          }
        } else {
          // Eager VStack (capped at ~200 commits) avoids LazyVStack viewport-edge phase loops.
          ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
              ForEach(graph.nodes) { node in
                GitGraphRow(
                  node: node,
                  isSelected: activeSelectedHash == node.commit.hash,
                  showRemotes: model.showRemotes,
                  railWidth: railW,
                  drawInlineDot: false
                ) {
                  model.select(node.commit.hash)
                  listFocused = true
                }
                .id(node.commit.hash)
              }
            }

            GitGraphCanvas(
              graph: graph,
              selectedHash: activeSelectedHash
            )
          }
          .padding(.bottom, 12)
        }

        if graph.wasTruncated && !filtering {
          HStack(spacing: 6) {
            Image(systemName: "ellipsis.circle")
              .font(.system(size: 11))
              .foregroundStyle(Theme.textFaint)
            Text("Showing the latest \(graph.commitCap) commits to keep the graph fast.")
              .font(Theme.ui(11))
              .foregroundStyle(Theme.textMuted)
          }
          .padding(.vertical, 10)
          .frame(maxWidth: .infinity)
        }
      }
      .background(Theme.bg)
      .focusable()
      .focusEffectDisabled()
      .focused($listFocused)
      .onKeyPress(.downArrow) {
        if let target = model.moveSelection(by: 1) {
          scrollProxy.scrollTo(target)
        }
        return .handled
      }
      .onKeyPress(.upArrow) {
        if let target = model.moveSelection(by: -1) {
          scrollProxy.scrollTo(target)
        }
        return .handled
      }
    }
  }

  // MARK: Right Pane — Commit Inspector & Educational Command Suggestions

  private func inspectorPane(_ graph: GitGraphData, scrollProxy: ScrollViewProxy) -> some View {
    ScrollView {
      if let node = model.selectedNode {
        GitGraphInspectorContent(
          node: node,
          graph: graph,
          detail: model.selectedDetail,
          loadingDetail: model.loadingDetailHash == node.commit.hash,
          copiedCommandID: model.copiedCommandID,
          copiedHash: model.copiedHash,
          onCopyHash: { model.copyShortHash(node.commit.shortHash) },
          onCopyCommand: { model.copyCommand($0) },
          onJumpToCommit: { hash in jumpToCommit(hash, scrollProxy: scrollProxy) }
        )
      } else {
        VStack(spacing: 8) {
          Image(systemName: "cursorarrow.click")
            .font(.system(size: 24, weight: .light))
            .foregroundStyle(Theme.textFaint)
          Text("Select any commit node")
            .font(Theme.ui(13, .medium))
            .foregroundStyle(Theme.textMuted)
          Text("Click a commit or use ↑ / ↓ to inspect its changes and see contextual Git commands.")
            .font(Theme.ui(11.5))
            .foregroundStyle(Theme.textFaint)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 260)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .background(Theme.sidebar)
  }

  // MARK: Empty / Error State

  private func emptyState(
    symbol: String,
    title: String,
    message: String,
    suggestions: [GitCommandSuggestion],
    showRetry: Bool = false
  ) -> some View {
    VStack(spacing: 14) {
      ZStack {
        RoundedRectangle(cornerRadius: Theme.radiusLarge)
          .fill(Theme.panel)
          .frame(width: 48, height: 48)
          .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).stroke(Theme.border, lineWidth: 1))
        Image(systemName: symbol)
          .font(.system(size: 20, weight: .light))
          .foregroundStyle(Theme.textMuted)
      }
      VStack(spacing: 5) {
        Text(title)
          .font(Theme.ui(15, .semibold))
          .foregroundStyle(Theme.text)
        InlineCodeText(
          message,
          baseFont: Theme.ui(12),
          monoFont: Theme.mono(11.5, .medium),
          baseColor: Theme.textMuted,
          codeColor: Theme.text
        )
        .multilineTextAlignment(.center)
        .frame(maxWidth: 420)
      }
      if showRetry {
        Button { model.refresh() } label: {
          HStack(spacing: 5) {
            Image(systemName: "arrow.clockwise").font(.system(size: 11))
            Text("Retry").font(Theme.ui(12, .medium))
          }
          .foregroundStyle(Theme.text)
          .padding(.horizontal, 12).padding(.vertical, 5)
          .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
          .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
      }
      if !suggestions.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(suggestions) { s in
            GitCommandCard(
              suggestion: s,
              copied: model.copiedCommandID == s.id,
              onCopy: { model.copyCommand(s) }
            )
          }
        }
        .frame(maxWidth: 460)
        .padding(.top, 4)
      }
    }
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Theme.bg)
  }
}

// MARK: - Commit Graph Row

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
    let visibleRefs = c.refs.filter { ref in
      if ref.kind == .remote && !showRemotes { return false }
      return true
    }

    HStack(spacing: 0) {
      ZStack {
        if drawInlineDot {
          Circle().fill(laneColor).frame(width: 7, height: 7)
        }
      }
      .frame(width: railWidth, height: GitGraphStyle.rowHeight)

      VStack(alignment: .leading, spacing: 2.5) {
        HStack(spacing: 5) {
          ForEach(visibleRefs.prefix(4)) { ref in
            GitRefPill(ref: ref, laneColor: laneColor, isHeadCommit: c.isHead)
          }
          if visibleRefs.count > 4 {
            Text("+\(visibleRefs.count - 4)")
              .font(Theme.mono(9.5, .medium))
              .foregroundStyle(Theme.textMuted)
              .padding(.horizontal, 4).padding(.vertical, 1)
              .background(Theme.raised, in: Capsule())
          }

          Text(c.subject)
            .font(Theme.ui(12.5, isSelected || c.isHead ? .semibold : .regular))
            .foregroundStyle(isSelected ? Theme.text : (node.isOnMainSpine ? Theme.text : Theme.textDim))
            .lineLimit(1)
            .truncationMode(.tail)
            .layoutPriority(1)

          Spacer(minLength: 6)
        }

        HStack(spacing: 6) {
          Text(c.shortHash)
            .font(Theme.mono(10.5))
            .foregroundStyle(isSelected ? Theme.accent : Theme.textMuted)
          if !c.author.isEmpty {
            Text("·").foregroundStyle(Theme.textFaint)
            Text(c.author)
              .font(Theme.ui(10.5))
              .foregroundStyle(Theme.textMuted)
              .lineLimit(1)
          }
          Text("·").foregroundStyle(Theme.textFaint)
          Text(Self.relativeDate(c.date))
            .font(Theme.mono(10))
            .foregroundStyle(Theme.textMuted)
            .lineLimit(1)
          if c.isMerge {
            Text("merge")
              .font(Theme.mono(9, .medium))
              .foregroundStyle(Theme.purple)
              .padding(.horizontal, 4.5).padding(.vertical, 0.5)
              .background(Theme.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.corner(3)))
          }
          Spacer(minLength: 0)
        }
      }
      .padding(.trailing, 12)
    }
    .frame(height: GitGraphStyle.rowHeight)
    .background(isSelected ? Theme.selected : (hover ? Theme.raised.opacity(0.45) : .clear))
    .overlay(alignment: .leading) {
      if isSelected {
        Rectangle().fill(Theme.accent).frame(width: 2.5)
      }
    }
    .overlay(alignment: .bottom) {
      Rectangle().fill(Theme.border.opacity(0.35)).frame(height: 0.5)
    }
    .contentShape(Rectangle())
    .onTapGesture(perform: onSelect)
    .onHover { hover = $0 }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isButton)
  }

  static func relativeDate(_ date: Date) -> String {
    let s = Int(Date().timeIntervalSince(date))
    if s < 60 { return "just now" }
    if s < 3600 { return "\(s / 60)m ago" }
    if s < 86400 { return "\(s / 3600)h ago" }
    if s < 86400 * 30 { return "\(s / 86400)d ago" }
    if s < 86400 * 365 { return "\(s / (86400 * 30))mo ago" }
    return "\(s / (86400 * 365))y ago"
  }
}

/// Compact ref pill shown on branch tips in the graph rows.
private struct GitRefPill: View {
  let ref: GitRef
  let laneColor: Color
  let isHeadCommit: Bool

  var body: some View {
    let tint: Color = {
      switch ref.kind {
      case .head: return Theme.amber
      case .local: return laneColor
      case .remote: return Theme.textDim
      case .tag: return Theme.amber
      }
    }()

    HStack(spacing: 3) {
      if ref.kind == .head {
        Image(systemName: "circle.dashed").font(.system(size: 8.5, weight: .bold))
        Text("HEAD")
      } else if ref.kind == .local && ref.isCurrent {
        Image(systemName: "arrow.triangle.branch").font(.system(size: 8.5, weight: .bold))
        Text("HEAD → \(ref.name)")
      } else if ref.kind == .tag {
        Image(systemName: "tag.fill").font(.system(size: 8))
        Text(ref.name)
      } else if ref.kind == .remote {
        Image(systemName: "cloud").font(.system(size: 8))
        Text(ref.name)
      } else {
        Image(systemName: "arrow.triangle.branch").font(.system(size: 8.5))
        Text(ref.name)
      }
    }
    .font(Theme.mono(9.5, ref.isCurrent || ref.kind == .head ? .semibold : .medium))
    .foregroundStyle(ref.isCurrent || ref.kind == .head ? tint.contrastingInk : tint)
    .lineLimit(1)
    .truncationMode(.middle)
    .frame(maxWidth: 165)
    .padding(.horizontal, 5.5).padding(.vertical, 1.5)
    .background(
      (ref.isCurrent || ref.kind == .head) ? tint : tint.opacity(ref.kind == .remote ? 0.08 : 0.14),
      in: RoundedRectangle(cornerRadius: Theme.corner(4))
    )
    .overlay(
      RoundedRectangle(cornerRadius: Theme.corner(4))
        .strokeBorder(
          (ref.isCurrent || ref.kind == .head) ? .clear : tint.opacity(ref.kind == .remote ? 0.25 : 0.35),
          lineWidth: 1
        )
    )
    .fixedSize(horizontal: false, vertical: true)
  }
}

// MARK: - Right Inspector Content

private struct GitGraphInspectorContent: View {
  let node: GitGraphNode
  let graph: GitGraphData
  let detail: GitCommitDetail?
  let loadingDetail: Bool
  let copiedCommandID: String?
  let copiedHash: Bool
  let onCopyHash: () -> Void
  let onCopyCommand: (GitCommandSuggestion) -> Void
  let onJumpToCommit: (String) -> Void
  @State private var selectedCategory: GitCommandSuggestion.Category? = nil

  private var containingBranches: [String] {
    if let loaded = detail?.containingBranches, !loaded.isEmpty {
      return loaded
    }
    return node.reachableFromBranches
  }

  private var suggestions: [GitCommandSuggestion] {
    GitGraphCommands.suggestions(for: node, in: graph, containingBranches: containingBranches)
  }

  var body: some View {
    let c = node.commit
    let laneColor = GitGraphStyle.laneColor(node.colorIndex)

    VStack(alignment: .leading, spacing: 11) {
      // 1. Commit header card
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 6) {
          Button(action: onCopyHash) {
            HStack(spacing: 4) {
              Text(c.shortHash)
                .font(Theme.mono(11, .semibold))
                .foregroundStyle(Theme.accent)
              Image(systemName: copiedHash ? "checkmark" : "doc.on.doc")
                .font(.system(size: 9))
                .foregroundStyle(copiedHash ? Theme.green : Theme.textMuted)
            }
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).stroke(Theme.border, lineWidth: 1))
          }
          .buttonStyle(.plain)
          .help("Copy commit hash \(c.hash)")

          rolePill(
            text: node.isOnMainSpine ? "\(graph.mainBranch ?? "main") spine" : "offshoot branch",
            tint: laneColor
          )
          if c.isHead {
            rolePill(
              text: graph.isDetachedHead ? "Detached HEAD" : "HEAD",
              tint: graph.isDetachedHead ? Theme.amber : laneColor
            )
          }
          if c.isMerge {
            rolePill(text: "Merge", tint: Theme.purple)
          }
          Spacer()
        }

        Text(c.subject)
          .font(Theme.ui(13.5, .semibold))
          .foregroundStyle(Theme.text)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)

        if !c.body.isEmpty {
          Text(c.body)
            .font(Theme.ui(11.5))
            .foregroundStyle(Theme.textDim)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        }

        HStack(spacing: 6) {
          if !c.author.isEmpty {
            Image(systemName: "person.fill").font(.system(size: 9.5)).foregroundStyle(Theme.textFaint)
            Text(c.author).font(Theme.ui(11, .medium)).foregroundStyle(Theme.textDim)
            Text("·").foregroundStyle(Theme.textFaint)
          }
          Text(c.date.formatted(date: .abbreviated, time: .shortened))
            .font(Theme.mono(10.5))
            .foregroundStyle(Theme.textMuted)
        }

        if !c.parents.isEmpty {
          HStack(spacing: 5) {
            Text(c.parents.count == 1 ? "Parent:" : "Parents:")
              .font(Theme.ui(10.5))
              .foregroundStyle(Theme.textMuted)
            ForEach(c.parents, id: \.self) { parentHash in
              let exists = graph.nodes.contains { $0.commit.hash == parentHash }
              Button {
                if exists { onJumpToCommit(parentHash) }
              } label: {
                Text(String(parentHash.prefix(7)))
                  .font(Theme.mono(10.5, .medium))
                  .foregroundStyle(exists ? Theme.accent : Theme.textMuted)
                  .padding(.horizontal, 5).padding(.vertical, 1.5)
                  .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.corner(3)))
                  .overlay(RoundedRectangle(cornerRadius: Theme.corner(3)).stroke(Theme.border, lineWidth: 1))
              }
              .buttonStyle(.plain)
              .disabled(!exists)
              .help(exists ? "Jump to parent commit \(String(parentHash.prefix(7)))" : "Parent commit is outside the loaded window")
            }
          }
        }
      }
      .padding(11)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
      .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).stroke(Theme.border, lineWidth: 1))

      // 2. Plain-English educational callout ("Where this commit sits")
      HStack(alignment: .top, spacing: 8) {
        Image(systemName: graph.isDetachedHead && c.isHead ? "exclamationmark.triangle.fill" : "lightbulb.fill")
          .font(.system(size: 11.5))
          .foregroundStyle(graph.isDetachedHead && c.isHead ? Theme.amber : laneColor)
          .padding(.top, 1)
        InlineCodeText(
          GitGraphCommands.explain(node: node, in: graph),
          baseFont: Theme.ui(11.5),
          monoFont: Theme.mono(11, .medium),
          baseColor: Theme.textDim,
          codeColor: Theme.text
        )
        .fixedSize(horizontal: false, vertical: true)
      }
      .padding(9)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        (graph.isDetachedHead && c.isHead ? Theme.amber : laneColor).opacity(0.08),
        in: RoundedRectangle(cornerRadius: Theme.radius)
      )
      .overlay(
        RoundedRectangle(cornerRadius: Theme.radius)
          .strokeBorder(
            (graph.isDetachedHead && c.isHead ? Theme.amber : laneColor).opacity(0.22),
            lineWidth: 1
          )
      )

      // 3. Branches containing this commit
      if !containingBranches.isEmpty {
        VStack(alignment: .leading, spacing: 5) {
          sectionHeader("CONTAINED IN BRANCHES", detail: "\(containingBranches.count)")
          FlowChips(items: containingBranches) { name in
            let bSummary = graph.branches.first { $0.name == name }
            let tint = bSummary.map { GitGraphStyle.laneColor($0.colorIndex) } ?? Theme.textDim
            HStack(spacing: 4) {
              Circle().fill(tint).frame(width: 5.5, height: 5.5)
              Text(name)
                .font(Theme.mono(10.5, name == graph.mainBranch ? .semibold : .regular))
                .foregroundStyle(Theme.text)
            }
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).stroke(Theme.border, lineWidth: 1))
          }
        }
      }

      // 4. Files changed summary
      filesSection

      Hairline()

      // 5. Contextual Git Commands (Copy-Only)
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 6) {
          Text("GIT COMMANDS")
            .font(Theme.mono(10, .semibold))
            .tracking(0.5)
            .foregroundStyle(Theme.textMuted)
          Spacer()
          HStack(spacing: 3) {
            Image(systemName: "doc.on.clipboard").font(.system(size: 9))
            Text("Copy to run · never auto-run")
          }
          .font(Theme.mono(9.5))
          .foregroundStyle(Theme.textMuted)
        }

        // Quick category filter pills
        HStack(spacing: 4) {
          categoryFilterPill(nil, label: "All")
          categoryFilterPill(.inspect, label: "Diff & Log")
          categoryFilterPill(.navigate, label: "Switch & Branch")
          categoryFilterPill(.integrate, label: "Merge / Rebase")
          Spacer(minLength: 0)
        }

        let categories: [GitCommandSuggestion.Category] = selectedCategory.map { [$0] }
          ?? GitCommandSuggestion.Category.allCases
        let visibleCommands = categories.flatMap { cat in suggestions.filter { $0.category == cat } }

        if visibleCommands.isEmpty, let chosen = selectedCategory {
          Text("No \(chosen.rawValue.lowercased()) commands apply to this commit.")
            .font(Theme.ui(11.5))
            .foregroundStyle(Theme.textMuted)
            .padding(.vertical, 6)
        } else {
          ForEach(categories, id: \.self) { category in
            let items = suggestions.filter { $0.category == category }
            if !items.isEmpty {
              VStack(alignment: .leading, spacing: 6) {
                if selectedCategory == nil {
                  Text(category.rawValue)
                    .font(Theme.ui(10.5, .semibold))
                    .foregroundStyle(Theme.textMuted)
                    .padding(.top, 1)
                }
                ForEach(items) { s in
                  GitCommandCard(
                    suggestion: s,
                    copied: copiedCommandID == s.id,
                    onCopy: { onCopyCommand(s) }
                  )
                }
              }
            }
          }
        }
      }
    }
    .padding(12)
  }

  private func categoryFilterPill(_ category: GitCommandSuggestion.Category?, label: String) -> some View {
    let active = selectedCategory == category
    return Button {
      selectedCategory = category
    } label: {
      Text(label)
        .font(Theme.ui(10.5, active ? .semibold : .medium))
        .foregroundStyle(active ? Theme.accent : Theme.textMuted)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(
          active ? Theme.selected : Theme.panel,
          in: RoundedRectangle(cornerRadius: Theme.radiusSmall)
        )
        .overlay(
          RoundedRectangle(cornerRadius: Theme.radiusSmall)
            .stroke(active ? Theme.accent.opacity(0.45) : Theme.border, lineWidth: 1)
        )
    }
    .buttonStyle(.plain)
  }

  @ViewBuilder
  private var filesSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Text("FILES CHANGED")
          .font(Theme.mono(10, .semibold))
          .tracking(0.5)
          .foregroundStyle(Theme.textMuted)
        if let d = detail {
          Text("\(d.files.count)")
            .font(Theme.mono(10))
            .foregroundStyle(Theme.textFaint)
          Spacer()
          if d.totalAdded > 0 || d.totalRemoved > 0 {
            HStack(spacing: 5) {
              if d.totalAdded > 0 {
                Text("+\(d.totalAdded)").foregroundStyle(Theme.green)
              }
              if d.totalRemoved > 0 {
                Text("-\(d.totalRemoved)").foregroundStyle(Theme.red)
              }
            }
            .font(Theme.mono(10.5, .medium))
          }
        } else if loadingDetail {
          ProgressView().controlSize(.mini)
          Spacer()
        } else {
          Spacer()
        }
      }

      if let d = detail {
        if d.files.isEmpty {
          Text("No file changes recorded in this commit.")
            .font(Theme.ui(11.5))
            .foregroundStyle(Theme.textFaint)
            .padding(.vertical, 4)
        } else {
          VStack(spacing: 0) {
            ForEach(d.files.prefix(12)) { file in
              CommitFileRow(file: file)
              if file.id != d.files.prefix(12).last?.id {
                Rectangle().fill(Theme.border.opacity(0.4)).frame(height: 0.5)
              }
            }
            if d.files.count > 12 {
              InlineCodeText(
                "+\(d.files.count - 12) more file\(d.files.count - 12 == 1 ? "" : "s") — copy `git show --stat` to view all",
                baseFont: Theme.ui(10.5),
                monoFont: Theme.mono(10, .medium),
                baseColor: Theme.textMuted,
                codeColor: Theme.textDim
              )
              .padding(.horizontal, 8).padding(.vertical, 6)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(Theme.raised.opacity(0.4))
            }
          }
          .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
          .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))
          .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
        }
      }
    }
  }

  private func sectionHeader(_ title: String, detail: String? = nil) -> some View {
    HStack(spacing: 5) {
      Text(title)
        .font(Theme.mono(10, .semibold))
        .tracking(0.5)
        .foregroundStyle(Theme.textMuted)
      if let detail {
        Text(detail)
          .font(Theme.mono(10))
          .foregroundStyle(Theme.textFaint)
      }
      Spacer()
    }
  }

  private func rolePill(text: String, tint: Color) -> some View {
    Text(text)
      .font(Theme.mono(9.5, .medium))
      .foregroundStyle(tint)
      .padding(.horizontal, 6).padding(.vertical, 2)
      .background(tint.opacity(0.13), in: Capsule())
      .overlay(Capsule().strokeBorder(tint.opacity(0.25), lineWidth: 1))
  }
}

private struct CommitFileRow: View {
  let file: GitCommitFileStat

  var body: some View {
    let name = (file.path as NSString).lastPathComponent
    let dir = (file.path as NSString).deletingLastPathComponent
    HStack(spacing: 6) {
      Text(file.status)
        .font(Theme.mono(10, .bold))
        .foregroundStyle(statusColor)
        .frame(width: 14)
      Text(name)
        .font(Theme.ui(11.5, .medium))
        .foregroundStyle(Theme.text)
        .lineLimit(1)
      if !dir.isEmpty {
        Text(dir)
          .font(Theme.mono(10))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1)
          .truncationMode(.head)
      }
      Spacer(minLength: 4)
      if file.isBinary {
        Text("bin")
          .font(Theme.mono(10))
          .foregroundStyle(Theme.textFaint)
      } else {
        HStack(spacing: 4) {
          if let a = file.added, a > 0 {
            Text("+\(a)").foregroundStyle(Theme.green)
          }
          if let r = file.removed, r > 0 {
            Text("-\(r)").foregroundStyle(Theme.red)
          }
        }
        .font(Theme.mono(10))
      }
    }
    .padding(.horizontal, 8).padding(.vertical, 5)
  }

  private var statusColor: Color {
    switch file.status {
    case "A": Theme.green
    case "D": Theme.red
    case "R", "C": Theme.purple
    default: Theme.blue
    }
  }
}

// MARK: - Copyable Command Suggestion Card

private struct GitCommandCard: View {
  let suggestion: GitCommandSuggestion
  let copied: Bool
  let onCopy: () -> Void
  @State private var hover = false

  var body: some View {
    VStack(alignment: .leading, spacing: 4.5) {
      HStack(spacing: 6) {
        InlineCodeText(
          suggestion.title,
          baseFont: Theme.ui(11.5, .semibold),
          monoFont: Theme.mono(11, .semibold),
          baseColor: Theme.text,
          codeColor: Theme.accent
        )
        .lineLimit(1)
        Spacer(minLength: 4)
        if suggestion.isReadOnly {
          Text("read-only")
            .font(Theme.mono(9, .medium))
            .foregroundStyle(Theme.green)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Theme.green.opacity(0.12), in: Capsule())
        } else {
          Text("changes repo")
            .font(Theme.mono(9, .medium))
            .foregroundStyle(Theme.amber)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Theme.amber.opacity(0.12), in: Capsule())
        }
      }

      HStack(spacing: 6) {
        Text(suggestion.command)
          .font(Theme.mono(11))
          .foregroundStyle(Theme.text)
          .textSelection(.enabled)
          .lineLimit(2)
          .frame(maxWidth: .infinity, alignment: .leading)

        Button(action: onCopy) {
          HStack(spacing: 3.5) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
              .font(.system(size: 9.5, weight: .semibold))
            Text(copied ? "Copied" : "Copy")
              .font(Theme.ui(10.5, .medium))
          }
          .foregroundStyle(copied ? Theme.green : (hover ? Theme.text : Theme.textDim))
          .padding(.horizontal, 7).padding(.vertical, 2.5)
          .background(
            copied ? Theme.green.opacity(0.14) : Theme.panel,
            in: RoundedRectangle(cornerRadius: Theme.radiusSmall)
          )
          .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusSmall)
              .stroke(copied ? Theme.green.opacity(0.35) : Theme.border, lineWidth: 1)
          )
        }
        .buttonStyle(.plain)
        .help("Copy command to clipboard")
      }
      .padding(.horizontal, 8).padding(.vertical, 5)
      .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).stroke(Theme.border, lineWidth: 1))

      InlineCodeText(
        suggestion.explanation,
        baseFont: Theme.ui(11),
        monoFont: Theme.mono(10.5, .medium),
        baseColor: Theme.textMuted,
        codeColor: Theme.textDim
      )
      .fixedSize(horizontal: false, vertical: true)
    }
    .padding(8)
    .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(hover ? Theme.borderStrong : Theme.border, lineWidth: 1))
    .onHover { hover = $0 }
  }
}

/// Renders backtick-delimited inline code spans (e.g. `` `main` ``) cleanly in monospace
/// without showing raw backtick characters.
private struct InlineCodeText: View {
  let raw: String
  let baseFont: Font
  let monoFont: Font
  let baseColor: Color
  let codeColor: Color

  init(
    _ raw: String,
    baseFont: Font,
    monoFont: Font,
    baseColor: Color,
    codeColor: Color
  ) {
    self.raw = raw
    self.baseFont = baseFont
    self.monoFont = monoFont
    self.baseColor = baseColor
    self.codeColor = codeColor
  }

  var body: some View {
    Text(attributed)
  }

  private var attributed: AttributedString {
    var result = AttributedString()
    let parts = raw.split(separator: "`", omittingEmptySubsequences: false)
    for (idx, part) in parts.enumerated() where !part.isEmpty {
      var chunk = AttributedString(String(part))
      let isCode = idx % 2 == 1 && idx < parts.count - 1
      chunk.font = isCode ? monoFont : baseFont
      chunk.foregroundColor = isCode ? codeColor : baseColor
      result.append(chunk)
    }
    return result
  }
}

/// Simple wrapping horizontal flow layout for branch chips (avoids LazyVGrid hangs).
private struct FlowChips<Item: Hashable, Content: View>: View {
  let items: [Item]
  @ViewBuilder let content: (Item) -> Content

  var body: some View {
    ChipFlowLayout(spacing: 5) {
      ForEach(items, id: \.self) { item in
        content(item)
      }
    }
  }
}

private struct ChipFlowLayout: Layout {
  var spacing: CGFloat = 5

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let maxW = proposal.width ?? .infinity
    var x: CGFloat = 0
    var y: CGFloat = 0
    var rowH: CGFloat = 0
    for view in subviews {
      let s = view.sizeThatFits(.unspecified)
      if x > 0 && x + s.width > maxW {
        x = 0
        y += rowH + spacing
        rowH = 0
      }
      x += s.width + spacing
      rowH = max(rowH, s.height)
    }
    return CGSize(width: min(maxW, x), height: y + rowH)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    var x = bounds.minX
    var y = bounds.minY
    var rowH: CGFloat = 0
    for view in subviews {
      let s = view.sizeThatFits(.unspecified)
      if x > bounds.minX && x + s.width > bounds.maxX {
        x = bounds.minX
        y += rowH + spacing
        rowH = 0
      }
      view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
      x += s.width + spacing
      rowH = max(rowH, s.height)
    }
  }
}
