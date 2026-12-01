import AppKit
import SwiftUI
import WalrusCore

/// Git status, staging, inline commit box, and unified diff viewer for a thread's working tree.
struct DiffPanel: View {
  let cwd: String
  var threadID: UUID? = nil
  @Environment(AppModel.self) private var appModel
  @StateObject private var model: DiffModel

  init(cwd: String, threadID: UUID? = nil) {
    self.cwd = cwd
    self.threadID = threadID
    _model = StateObject(wrappedValue: DiffModel(cwd: cwd))
  }

  /// Snapshot / preview initializer with pre-populated state.
  init(model: DiffModel, threadID: UUID? = nil) {
    self.cwd = model.cwd
    self.threadID = threadID
    _model = StateObject(wrappedValue: model)
  }

  var body: some View {
    VStack(spacing: 0) {
      if model.notRepo {
        placeholder("Not a git repository", systemImage: "questionmark.folder", detail: cwd)
      } else if !model.loaded {
        ProgressView().controlSize(.small)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(Theme.sidebar)
      } else {
        DiffHeader(model: model)
        Hairline()
        if model.changes.isEmpty {
          placeholder("Working tree clean", systemImage: "checkmark.circle", detail: nil)
        } else {
          CommitBar(model: model)
          Hairline()
          FileListView(model: model, threadID: threadID, appModel: appModel)
          Hairline()
          DiffViewer(model: model, threadID: threadID, appModel: appModel)
        }
      }
    }
    .background(Theme.sidebar)
    .task(id: cwd) {
      guard !model.isStaticPreview else { return }
      // Poll while visible; the task is cancelled when the view goes away.
      await model.refresh(force: true)
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        if Task.isCancelled { break }
        await model.refresh()
      }
    }
    .alert(
      "Discard changes?",
      isPresented: Binding(get: { model.pendingDiscard != nil }, set: { if !$0 { model.pendingDiscard = nil } }),
      presenting: model.pendingDiscard
    ) { change in
      Button("Discard", role: .destructive) { model.discard(change) }
      Button("Cancel", role: .cancel) {}
    } message: { change in
      if let source = change.renamedFrom {
        Text("\(source) and \(change.path) will be restored from the Git index. This cannot be undone.")
      } else {
        Text(
          change.area == .untracked
            ? "Git will delete untracked files at \(change.path). Ignored files and nested checkouts are kept. This cannot be undone."
            : "Local changes to \(change.path) will be lost. This cannot be undone.")
      }
    }
    .alert("Git error", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
      Button("OK") {}
    } message: {
      Text(model.error ?? "")
    }
  }

  private func placeholder(_ title: String, systemImage: String, detail: String?) -> some View {
    VStack(spacing: 8) {
      Image(systemName: systemImage).font(.system(size: 24, weight: .light)).foregroundStyle(Theme.textFaint)
      Text(title).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.textMuted)
      if let detail {
        Text(detail).font(Theme.mono(10.5)).foregroundStyle(Theme.textFaint)
          .lineLimit(2).truncationMode(.middle)
      }
    }
    .padding()
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Theme.bg)
  }
}

// MARK: - Model

@MainActor
final class DiffModel: ObservableObject {
  let cwd: String
  var isStaticPreview = false
  @Published var status = GitStatus()
  @Published var loaded = false
  @Published var notRepo = false
  @Published var stats: [String: [Int]] = [:]  // "<area>:<path>" -> [added, removed]
  @Published var selection: String?
  @Published var diff: ParsedDiff?
  @Published var diffLoading = false
  @Published var pr: PullRequest?
  @Published var refreshing = false
  @Published var pendingDiscard: GitFileChange?
  @Published var error: String?
  @Published var commitMessage = ""
  @Published var committing = false
  @Published var commitSuccess: String?

  private var token: String?
  private var root: String?
  private let prPoller = BranchPullRequestPoller(interval: 60)
  private var diffTask: Task<Void, Never>?
  private var refreshGeneration = 0

  init(cwd: String) { self.cwd = cwd }

  /// Changes in display order: staged, unstaged, untracked.
  var changes: [GitFileChange] {
    let order: [GitFileChange.Area] = [.staged, .unstaged, .untracked]
    return order.flatMap { a in status.files.filter { $0.area == a } }
  }

  var stagedCount: Int { status.files.filter { $0.area == .staged }.count }
  var unstagedCount: Int { status.files.filter { $0.area != .staged }.count }
  var selected: GitFileChange? { changes.first { $0.id == selection } }

  private struct Snapshot {
    var token: String
    var status: GitStatus
    var stats: [String: [Int]]
    var root: String?
  }

  func refresh(force: Bool = false) async {
    refreshGeneration += 1
    let gen = refreshGeneration
    let cwd = cwd
    let last = force ? nil : token
    refreshing = true
    defer {
      if refreshGeneration == gen { refreshing = false }
    }
    let snap: Snapshot?? = await Task.detached { () -> Snapshot?? in
      guard let raw = Git.statusRaw(cwd, expandUntracked: true) else { return .some(nil) }  // not a repo
      let root = Git.topLevel(cwd)
      let st = Git.parseStatus(raw)
      // Status output doesn't change when an already-modified file is edited again,
      // so mix file mtimes into the change token.
      var tok = raw
      for f in st.files {
        let p = (root ?? cwd) + "/" + f.path
        if let d = (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date {
          tok += "|\(d.timeIntervalSince1970)"
        }
      }
      if tok == last { return .none }
      var stats: [String: [Int]] = [:]
      for (p, v) in Git.numstat(cwd, staged: true) { stats["staged:" + p] = v }
      for (p, v) in Git.numstat(cwd, staged: false) { stats["unstaged:" + p] = v }
      return .some(Snapshot(token: tok, status: st, stats: stats, root: root))
    }.value
    guard refreshGeneration == gen, !Task.isCancelled else { return }
    guard let snapshot = snap else {
      updatePR()  // A PR can change while the working tree stays the same.
      return
    }
    let previousBranch = status.branch
    notRepo = snapshot == nil
    token = snapshot?.token
    root = snapshot?.root
    status = snapshot?.status ?? GitStatus()
    stats = snapshot?.stats ?? [:]
    loaded = true
    if selected == nil {
      selection = changes.first?.id
      diff = nil
    }
    if notRepo || status.branch != previousBranch {
      pendingDiscard = nil
      diff = nil
    }
    updatePR()
    await loadDiff()?.value
  }

  func select(_ c: GitFileChange) {
    guard selection != c.id else { return }
    selection = c.id
    diff = nil  // don't show the previous file's diff while the new one loads
    loadDiff()
  }

  /// Cancel and replace the request synchronously, even when the new selection has the same ID.
  @discardableResult
  private func loadDiff() -> Task<Void, Never>? {
    diffTask?.cancel()
    guard let c = selected else {
      diffTask = nil
      diff = nil
      diffLoading = false
      return nil
    }
    let cwd = cwd
    diffLoading = diff == nil
    diffTask = Task {
      let parsed = await Task.detached { Git.parseDiff(Git.fileDiff(cwd, change: c)) }.value
      guard !Task.isCancelled else { return }
      diff = parsed
      diffLoading = false
    }
    return diffTask
  }

  private func updatePR() {
    prPoller.update(repo: cwd, branch: status.branch) { self.pr = $0 }
  }

  // MARK: Actions

  private func mutate(_ op: @escaping @Sendable () -> Result<Void, GitError>) {
    Task {
      let r = await Task.detached { op() }.value
      if case .failure(let e) = r { error = e.message }
      await refresh(force: true)
    }
  }

  func stage(_ c: GitFileChange) {
    let cwd = cwd
    mutate { Git.stage(cwd, path: c.path, renamedFrom: c.renamedFrom) }
  }

  func stageAll() {
    let cwd = cwd
    mutate { Git.stageAll(cwd) }
  }

  func unstage(_ c: GitFileChange) {
    let cwd = cwd
    mutate { Git.unstage(cwd, path: c.path, origPath: c.renamedFrom) }
  }

  func unstageAll() {
    let cwd = cwd
    mutate { Git.unstageAll(cwd) }
  }

  func discard(_ c: GitFileChange) {
    let cwd = cwd
    mutate { Git.discard(cwd, path: c.path, untracked: c.area == .untracked, renamedFrom: c.renamedFrom) }
  }

  func commit(stageAllIfNone: Bool = false) {
    let msg = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !msg.isEmpty, !committing else { return }
    let cwd = cwd
    let shouldStageAll = stageAllIfNone && stagedCount == 0
    committing = true
    Task {
      let res: Result<String, GitError> = await Task.detached {
        if shouldStageAll {
          if case .failure(let e) = Git.stageAll(cwd) { return .failure(e) }
        }
        return Git.commit(cwd, message: msg)
      }.value
      committing = false
      switch res {
      case .success:
        commitMessage = ""
        commitSuccess = "Committed"
        await refresh(force: true)
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        commitSuccess = nil
      case .failure(let e):
        error = e.message
        if shouldStageAll { await refresh(force: true) }
      }
    }
  }

  func fullURL(_ c: GitFileChange) -> URL {
    URL(fileURLWithPath: (root ?? cwd) + "/" + c.path)
  }

  func openInEditor(_ c: GitFileChange) {
    let u = fullURL(c)
    if FileManager.default.fileExists(atPath: u.path) { NSWorkspace.shared.open(u) }
  }

  func reveal(_ c: GitFileChange) {
    let u = fullURL(c)
    if FileManager.default.fileExists(atPath: u.path) {
      NSWorkspace.shared.activateFileViewerSelecting([u])
    } else {
      NSWorkspace.shared.open(u.deletingLastPathComponent())
    }
  }
}

// MARK: - Header

private struct DiffHeader: View {
  @ObservedObject var model: DiffModel

  var body: some View {
    HStack(spacing: 7) {
      Image(systemName: "arrow.triangle.branch")
        .font(.system(size: 11))
        .foregroundStyle(Theme.accent)
      Text(model.status.displayBranch)
        .font(Theme.mono(11.5, .medium))
        .foregroundStyle(Theme.text)
        .lineLimit(1).truncationMode(.middle)
      if model.status.ahead > 0 || model.status.behind > 0 {
        HStack(spacing: 4) {
          if model.status.ahead > 0 {
            Text("↑\(model.status.ahead)").foregroundStyle(Theme.green)
          }
          if model.status.behind > 0 {
            Text("↓\(model.status.behind)").foregroundStyle(Theme.amber)
          }
        }
        .font(Theme.mono(10.5))
        .padding(.horizontal, 5).padding(.vertical, 1.5)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
        .help(model.status.upstream.map { "vs \($0)" } ?? "")
      }
      if let pr = model.pr { PRBadge(pr: pr) }
      Spacer(minLength: 4)
      if let toast = model.commitSuccess {
        Label(toast, systemImage: "checkmark.circle.fill")
          .font(Theme.ui(10.5, .medium))
          .foregroundStyle(Theme.green)
      }
      if model.status.dirtyCount > 0 {
        Text("\(model.status.dirtyCount)")
          .font(Theme.mono(10.5, .medium))
          .foregroundStyle(Theme.textDim)
          .padding(.horizontal, 5).padding(.vertical, 1.5)
          .background(Theme.raised, in: Capsule())
      }
      Button {
        Task { await model.refresh(force: true) }
      } label: {
        Image(systemName: "arrow.clockwise")
          .font(.system(size: 11))
          .foregroundStyle(Theme.textMuted)
      }
      .buttonStyle(.plain)
      .help("Refresh git status")
      .disabled(model.refreshing)
    }
    .padding(.horizontal, 10).padding(.vertical, 7)
    .background(Theme.sidebar)
  }
}

private struct PRBadge: View {
  let pr: PullRequest

  var body: some View {
    Button {
      if let u = URL(string: pr.url) { NSWorkspace.shared.open(u) }
    } label: {
      HStack(spacing: 4) {
        Text("#\(pr.number)")
          .font(Theme.mono(10.5, .semibold))
          .foregroundStyle(Theme.text)
        if pr.state != "OPEN" {
          Text(pr.state.lowercased())
            .font(Theme.mono(9.5))
            .foregroundStyle(pr.state == "MERGED" ? Theme.purple : Theme.textMuted)
        } else if let (icon, color) = ci {
          Image(systemName: icon).foregroundStyle(color).font(.system(size: 10))
        }
      }
      .padding(.horizontal, 6).padding(.vertical, 2)
      .background(Theme.raised, in: Capsule())
      .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
    }
    .buttonStyle(.plain)
    .help("\(pr.title) (\(pr.state.lowercased()), CI \(pr.ci.rawValue))")
  }

  private var ci: (String, Color)? {
    switch pr.ci {
    case .passing: ("checkmark.circle.fill", Theme.green)
    case .failing: ("xmark.circle.fill", Theme.red)
    case .pending: ("circle.dotted", Theme.amber)
    case .none: nil
    }
  }
}

// MARK: - Inline Commit Bar

private struct CommitBar: View {
  @ObservedObject var model: DiffModel

  private var canCommit: Bool {
    !model.committing && !model.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private var buttonTitle: String {
    if model.committing { return "Committing…" }
    if model.stagedCount > 0 { return "Commit (\(model.stagedCount))" }
    return "Stage & Commit"
  }

  var body: some View {
    VStack(spacing: 6) {
      HStack(spacing: 6) {
        TextField("Commit message…", text: $model.commitMessage, axis: .vertical)
          .textFieldStyle(.plain)
          .font(Theme.ui(12))
          .foregroundStyle(Theme.text)
          .lineLimit(1...3)
          .onKeyPress(keys: [.return], phases: .down) { press in
            if press.modifiers.contains(.command), canCommit {
              model.commit(stageAllIfNone: true)
              return .handled
            }
            return .ignored
          }
      }
      .padding(.horizontal, 8).padding(.vertical, 6)
      .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
      .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))

      HStack(spacing: 6) {
        if let toast = model.commitSuccess {
          Label(toast, systemImage: "checkmark.circle.fill")
            .font(Theme.ui(11, .medium))
            .foregroundStyle(Theme.green)
        } else {
          Text(model.stagedCount > 0 ? "\(model.stagedCount) staged" : "Will stage all \(model.status.dirtyCount)")
            .font(Theme.mono(10.5))
            .foregroundStyle(Theme.textMuted)
        }
        Spacer()
        Button {
          model.commit(stageAllIfNone: true)
        } label: {
          HStack(spacing: 5) {
            Text(buttonTitle).font(Theme.ui(11, .semibold))
            if canCommit {
              Text("⌘⏎")
                .font(Theme.mono(9.5, .medium))
                .foregroundStyle(Theme.onAccent.opacity(0.85))
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(Color.black.opacity(0.16), in: RoundedRectangle(cornerRadius: Theme.corner(3)))
            }
          }
          .foregroundStyle(canCommit ? Theme.onAccent : Theme.textMuted)
          .padding(.horizontal, 9).padding(.vertical, 4)
          .background(canCommit ? Theme.accent : Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
        }
        .buttonStyle(.plain)
        .disabled(!canCommit)
      }
    }
    .padding(.horizontal, 10).padding(.vertical, 8)
    .background(Theme.panel.opacity(0.6))
  }
}

// MARK: - File list

private struct FileListView: View {
  @ObservedObject var model: DiffModel
  let threadID: UUID?
  let appModel: AppModel

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 1) {
        section("Staged", .staged, bulkTitle: "Unstage All", bulkAction: { model.unstageAll() })
        section("Changes", .unstaged, bulkTitle: "Stage All", bulkAction: { model.stageAll() })
        section("Untracked", .untracked, bulkTitle: "Stage All", bulkAction: { model.stageAll() })
      }
      .padding(.vertical, 4)
    }
    .frame(maxHeight: 195)
    .background(Theme.sidebar)
  }

  @ViewBuilder
  private func section(
    _ title: String, _ area: GitFileChange.Area, bulkTitle: String, bulkAction: @escaping () -> Void
  ) -> some View {
    let items = model.changes.filter { $0.area == area }
    if !items.isEmpty {
      HStack(spacing: 6) {
        Text(title.uppercased())
          .font(Theme.mono(10, .semibold))
          .foregroundStyle(Theme.textMuted)
        Text("\(items.count)")
          .font(Theme.mono(10))
          .foregroundStyle(Theme.textFaint)
        Spacer()
        Button(bulkTitle, action: bulkAction)
          .font(Theme.ui(10.5))
          .foregroundStyle(Theme.textMuted)
          .buttonStyle(.plain)
      }
      .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 2)

      ForEach(items) { c in
        FileRow(model: model, change: c, threadID: threadID, appModel: appModel)
      }
    }
  }
}

private struct FileRow: View {
  @ObservedObject var model: DiffModel
  let change: GitFileChange
  let threadID: UUID?
  let appModel: AppModel
  @State private var hover = false

  var body: some View {
    let name = (change.path as NSString).lastPathComponent
    let dir = (change.path as NSString).deletingLastPathComponent
    let stat = model.stats["\(change.area.rawValue):\(change.path)"]
    let selected = model.selection == change.id
    HStack(spacing: 6) {
      Text(String(change.status))
        .font(Theme.mono(10.5, .bold))
        .foregroundStyle(statusColor(change.status))
        .frame(width: 14)
      Text(name)
        .font(Theme.ui(12, selected ? .medium : .regular))
        .foregroundStyle(selected ? Theme.text : Theme.textDim)
        .lineLimit(1)
      if !dir.isEmpty {
        Text(dir)
          .font(Theme.mono(10.5))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1).truncationMode(.head)
      }
      Spacer(minLength: 4)
      if hover {
        rowButtons
      } else if let stat, stat[0] + stat[1] > 0 {
        HStack(spacing: 4) {
          if stat[0] > 0 { Text("+\(stat[0])").foregroundStyle(Theme.green) }
          if stat[1] > 0 { Text("-\(stat[1])").foregroundStyle(Theme.red) }
        }
        .font(Theme.mono(10.5))
      }
    }
    .padding(.horizontal, 8)
    .frame(height: 24)
    .background(
      selected ? Theme.selected : (hover ? Theme.raised.opacity(0.6) : .clear),
      in: RoundedRectangle(cornerRadius: Theme.radiusSmall)
    )
    .padding(.horizontal, 4)
    .contentShape(Rectangle())
    .onTapGesture { model.select(change) }
    .onHover { hover = $0 }
    .contextMenu {
      if change.area == .staged {
        Button("Unstage") { model.unstage(change) }
      } else {
        Button("Stage") { model.stage(change) }
      }
      if change.area != .staged {
        Button(change.area == .untracked ? "Delete File…" : "Discard Changes…", role: .destructive) {
          model.pendingDiscard = change
        }
      }
      Divider()
      if let tid = threadID {
        Button("Mention @\(name) in Chat") {
          appModel.insertIntoComposer("@\(change.path) ", thread: tid)
        }
      }
      Button("Open in Files Panel") { appModel.openFile(model.fullURL(change).path, in: model.cwd) }
      Button("Copy Relative Path") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(change.path, forType: .string)
      }
      Divider()
      Button("Open in Editor") { model.openInEditor(change) }
      Button("Reveal in Finder") { model.reveal(change) }
    }
  }

  private var rowButtons: some View {
    HStack(spacing: 6) {
      if let tid = threadID {
        Button {
          appModel.insertIntoComposer("@\(change.path) ", thread: tid)
        } label: {
          Text("@").font(Theme.mono(10.5, .bold)).foregroundStyle(Theme.accent)
        }
        .buttonStyle(.plain)
        .help("Mention @\(change.path) in chat")
      }
      if change.area == .staged {
        icon("minus.circle", "Unstage", Theme.textDim) { model.unstage(change) }
      } else {
        icon("plus.circle", "Stage", Theme.green) { model.stage(change) }
        icon(
          "arrow.uturn.backward.circle",
          change.area == .untracked ? "Delete file…" : "Discard…", Theme.red
        ) {
          model.pendingDiscard = change
        }
      }
      icon("doc.text", "Open in Files panel", Theme.textMuted) {
        appModel.openFile(model.fullURL(change).path, in: model.cwd)
      }
    }
  }

  private func icon(_ name: String, _ help: String, _ color: Color, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: name).font(.system(size: 11.5)).foregroundStyle(color)
    }
    .buttonStyle(.plain).help(help)
  }

  private func statusColor(_ c: Character) -> Color {
    switch c {
    case "A", "?": Theme.green
    case "D": Theme.red
    case "R", "C": Theme.purple
    case "U": Theme.amber
    default: Theme.blue
    }
  }
}

// MARK: - Diff viewer

private let charWidth: CGFloat = {
  let f = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
  return ("M" as NSString).size(withAttributes: [.font: f]).width
}()
private let gutterWidth: CGFloat = 38
private let rowCap = 5000
private let maxLineChars = 1500

private struct DiffViewer: View {
  @ObservedObject var model: DiffModel
  let threadID: UUID?
  let appModel: AppModel
  @State private var limit = rowCap

  var body: some View {
    VStack(spacing: 0) {
      if let c = model.selected {
        selectedFileBar(c)
        Hairline()
        if let d = model.diff, !d.isEmpty {
          content(d, c)
        } else if model.diffLoading || model.diff == nil {
          ProgressView().controlSize(.small)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.bg)
        } else {
          note("No textual changes")
        }
      } else {
        note("Select a file to view diff")
      }
    }
    .background(Theme.bg)
    .onChange(of: model.selection) { limit = rowCap }
  }

  private func selectedFileBar(_ c: GitFileChange) -> some View {
    HStack(spacing: 6) {
      Text(c.path)
        .font(Theme.mono(11))
        .foregroundStyle(Theme.text)
        .lineLimit(1).truncationMode(.head)
      if let d = model.diff, d.added + d.removed > 0 {
        HStack(spacing: 4) {
          if d.added > 0 { Text("+\(d.added)").foregroundStyle(Theme.green) }
          if d.removed > 0 { Text("-\(d.removed)").foregroundStyle(Theme.red) }
        }
        .font(Theme.mono(10.5))
      }
      Spacer(minLength: 4)
      Button {
        if c.area == .staged { model.unstage(c) } else { model.stage(c) }
      } label: {
        Text(c.area == .staged ? "Unstage" : "Stage")
          .font(Theme.ui(10.5, .medium))
          .foregroundStyle(c.area == .staged ? Theme.textDim : Theme.green)
          .padding(.horizontal, 6).padding(.vertical, 2)
          .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
          .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).stroke(Theme.border, lineWidth: 1))
      }
      .buttonStyle(.plain)
      Button {
        appModel.openFile(model.fullURL(c).path, in: model.cwd)
      } label: {
        Image(systemName: "doc.text")
          .font(.system(size: 11))
          .foregroundStyle(Theme.textMuted)
      }
      .buttonStyle(.plain)
      .help("Open in Files panel")
    }
    .padding(.horizontal, 10).padding(.vertical, 5)
    .background(Theme.panel)
  }

  private func note(_ s: String) -> some View {
    Text(s).font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Theme.bg)
  }

  @ViewBuilder
  private func content(_ d: ParsedDiff, _ c: GitFileChange) -> some View {
    if d.isBinary && d.hunks.isEmpty {
      note("Binary file")
    } else {
      let all = d.rows
      let shown = all.prefix(limit)
      let width = gutterWidth * 2 + 22 + charWidth * CGFloat(min(maxLineChars, shown.map { $0.text.count }.max() ?? 0))
      GeometryReader { geo in
        let rowWidth = max(width, geo.size.width)
        ScrollView([.horizontal, .vertical]) {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, row in
              DiffRowView(row: row, minWidth: rowWidth)
            }
            if all.count > limit {
              Button("Show \(min(rowCap, all.count - limit)) more lines (\(all.count - limit) hidden)") {
                limit += rowCap
              }
              .font(Theme.ui(11.5))
              .foregroundStyle(Theme.accent)
              .buttonStyle(.plain)
              .padding(10)
              .frame(width: geo.size.width)
            }
          }
          .frame(minWidth: rowWidth, minHeight: geo.size.height, alignment: .topLeading)
          .textSelection(.enabled)
        }
      }
    }
  }
}

private struct DiffRowView: View {
  let row: DiffLine
  let minWidth: CGFloat

  var body: some View {
    HStack(spacing: 0) {
      if row.kind == .hunk || row.kind == .note {
        Text(verbatim: display)
          .foregroundStyle(row.kind == .hunk ? Theme.blue : Theme.textMuted)
          .padding(.horizontal, 8).padding(.vertical, 2)
      } else {
        Text(verbatim: row.oldNo.map(String.init) ?? "")
          .frame(width: gutterWidth, alignment: .trailing)
          .padding(.trailing, 4)
          .foregroundStyle(Theme.textFaint)
        Text(verbatim: row.newNo.map(String.init) ?? "")
          .frame(width: gutterWidth, alignment: .trailing)
          .padding(.trailing, 4)
          .foregroundStyle(Theme.textFaint)
        Text(verbatim: sign)
          .frame(width: 16)
          .foregroundStyle(signColor)
        Text(verbatim: display)
          .foregroundStyle(row.kind == .del ? Theme.textDim : Theme.text)
          .fixedSize()
          .padding(.trailing, 12)
      }
      Spacer(minLength: 0)
    }
    .font(Theme.mono(11))
    .lineLimit(1)
    .padding(.vertical, 1.5)
    .frame(minWidth: minWidth, maxWidth: .infinity, alignment: .leading)
    .background(background)
  }

  private var display: String {
    var t = row.text.replacingOccurrences(of: "\t", with: "    ")
    if t.count > maxLineChars { t = String(t.prefix(maxLineChars)) + "…" }
    return t
  }

  private var sign: String {
    switch row.kind {
    case .add: "+"
    case .del: "−"
    default: ""
    }
  }

  private var signColor: Color { row.kind == .add ? Theme.green : Theme.red }

  private var background: Color {
    switch row.kind {
    case .add: Theme.diffAddBg
    case .del: Theme.diffDelBg
    case .hunk: Theme.diffHunkBg
    default: .clear
    }
  }
}
