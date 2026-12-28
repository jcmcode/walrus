import AppKit
import SwiftUI
import WalrusCore

/// What a panel's poll loop belongs to: the base it pins is the thread's, not the worktree's.
private struct PanelKey: Equatable {
  let cwd: String
  let threadID: UUID?
  let polls: Bool
}

/// Git status, staging, commit box and unified diff viewer for a thread's working tree.
struct DiffPanel: View {
  /// Shared (`AppModel.changes(in:)`), so Agents and Code show the same draft commit message.
  let model: DiffModel
  var threadID: UUID? = nil
  /// A tab of the editor rather than the panel in Agents.
  var inEditor = false
  @Environment(AppModel.self) private var appModel

  private var cwd: String { model.cwd }

  var body: some View {
    VStack(spacing: 0) {
      if model.notRepo {
        // The graph offers `git init` for this folder.
        placeholder(
          "Not a git repository", systemImage: "questionmark.folder", detail: cwd,
          openGraph: appModel.newThreadTarget.flatMap { p in p.isRemote ? nil : { appModel.openGitGraph(p, cwd: cwd) } })
      } else if !model.loaded {
        ProgressView().controlSize(.small)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(Theme.sidebar)
      } else {
        header
        Hairline()
        if model.mode == .branch {
          if !model.branchLoaded {
            ProgressView().controlSize(.small)
              .frame(maxWidth: .infinity, maxHeight: .infinity)
              .background(Theme.bg)
          } else if model.branchFiles.isEmpty {
            placeholder(
              "No changes since \(model.branchBase?.label ?? "the base")", systemImage: "checkmark.circle",
              detail: nil)
          } else {
            DiffFiles(model: model, threadID: threadID, appModel: appModel)
          }
        } else if model.status.files.isEmpty {
          placeholder(
            "Working tree clean", systemImage: "checkmark.circle",
            detail: model.branchBase.map { "Switch to Branch to review the commits since \($0.label)" })
        } else {
          CommitBar(model: model, threadID: threadID, appModel: appModel)
            .disabled(model.locked)
          Hairline()
          DiffFiles(model: model, threadID: threadID, appModel: appModel)
        }
      }
    }
    .background(Theme.sidebar)
    .diffModelHost(model, threadID: threadID)
  }

  /// In an editor pane the switch shares the branch's row, to line up with a file's header.
  @ViewBuilder private var header: some View {
    let explain: (() -> Void)? = threadID.map { id in { appModel.explainChanges(model, in: id) } }
    let stacked = VStack(spacing: 0) {
      DiffHeader(model: model, explain: explain)
      if let base = model.branchBase { DiffModeBar(model: model, base: base) }
    }
    if inEditor {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 0) {
          if let base = model.branchBase { DiffModeBar(model: model, base: base, inline: true).fixedSize() }
          DiffHeader(model: model, explain: explain).frame(minWidth: 240, idealWidth: 240)
        }
        .frame(height: MarkdownTabBar.headerHeight)
        .background(Theme.sidebar)
        stacked
      }
    } else {
      stacked
    }
  }

  private func placeholder(
    _ title: String, systemImage: String, detail: String?, openGraph: (() -> Void)? = nil
  ) -> some View {
    VStack(spacing: 8) {
      Image(systemName: systemImage).font(.system(size: 24, weight: .light)).foregroundStyle(Theme.textFaint)
      Text(title).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.textMuted)
      if let detail {
        Text(detail).font(Theme.mono(10.5)).foregroundStyle(Theme.textFaint)
          .lineLimit(2).truncationMode(.middle)
      }
      if let openGraph { Button("Open Branch Graph", action: openGraph).controlSize(.small) }
    }
    .padding()
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Theme.bg)
  }
}

// MARK: - Hosting

/// Marks the model as on screen, keeps it polled and locked, and asks before discarding. Several
/// views can show one model, so only the first of them polls and puts up alerts.
private struct DiffModelHost: ViewModifier {
  let model: DiffModel
  let threadID: UUID?
  @Environment(AppModel.self) private var appModel
  @State private var host = UUID()
  /// The view's own model can change under it without a new identity.
  @State private var joined: DiffModel?

  private var cwd: String { model.cwd }
  private var leads: Bool { model.leads(host) }

  /// True only in the view that leads.
  private func asking(_ pending: Bool, clear: @escaping () -> Void) -> Binding<Bool> {
    Binding(get: { leads && pending }, set: { if !$0, leads { clear() } })
  }

  func body(content: Content) -> some View {
    content
      // Keyed by thread as well: two threads can share one worktree but not a branch base.
      .task(id: PanelKey(cwd: cwd, threadID: threadID, polls: leads)) {
        guard leads, !model.isStaticPreview else { return }
        // Pauses in the background (refreshing on return) and eases off while nothing changes.
        do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
        // Read here, not in `body`, so the panel doesn't re-render with the thread index.
        model.pinnedBase = threadID.flatMap { appModel.threadInfo(for: $0)?.worktreeBaseSHA }
        GitStatusShare.panelAppeared(cwd)
        defer { GitStatusShare.panelDisappeared(cwd) }
        await model.refresh(force: true)
        while !Task.isCancelled {
          await AppActivity.shared.pause(DiffModel.pollInterval(unchanged: model.unchangedPolls))
          if Task.isCancelled { break }
          await model.refresh()
        }
      }
      .onAppear {
        model.appeared()
        model.join(host)
        joined = model
      }
      .onChange(of: ObjectIdentifier(model)) {
        joined?.leave(host)
        model.join(host)
        joined = model
      }
      .onDisappear {
        joined?.leave(host)
        joined = nil
        model.disappeared()
      }
      .onChange(of: appModel.checkoutLocked(cwd, thread: threadID), initial: true) { _, locked in
        if model.locked != locked { model.locked = locked }
      }
      .alert(
        "Discard changes?",
        isPresented: asking(model.pendingDiscard != nil) { model.pendingDiscard = nil },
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
      .alert(
        "Discard this hunk?",
        isPresented: asking(model.pendingHunkDiscard != nil) { model.pendingHunkDiscard = nil },
        presenting: model.pendingHunkDiscard
      ) { hunk in
        Button("Discard", role: .destructive) { model.discardHunk(hunk) }
        Button("Cancel", role: .cancel) {}
      } message: { hunk in
        Text("The unstaged changes at \(hunk.reference) will be removed from the file. This cannot be undone.")
      }
      .alert("Git error", isPresented: asking(model.error != nil) { model.error = nil }) {
        Button("OK") {}
      } message: {
        Text(model.error ?? "")
      }
      .alert("Check the skill files", isPresented: asking(model.skillNote != nil) { model.skillNote = nil }) {
        Button("OK") {}
      } message: {
        Text(model.skillNote ?? "")
      }
  }
}

extension View {
  func diffModelHost(_ model: DiffModel, threadID: UUID?) -> some View {
    modifier(DiffModelHost(model: model, threadID: threadID))
  }
}

// MARK: - Model

@MainActor
@Observable
final class DiffModel {
  let cwd: String
  var isStaticPreview = false
  /// Views showing this model. Two for a moment while one replaces the other.
  @ObservationIgnored private var views = 0
  @ObservationIgnored private(set) var offScreen = false
  /// The checkout is missing or changing: nothing stages, discards or commits into it.
  var locked = false
  var status = GitStatus() {
    didSet {
      sections = Dictionary(grouping: status.files, by: \.area)
      dirtyCount = status.dirtyCount
    }
  }
  var loaded = false
  var notRepo = false
  var stats: [String: [Int]] = [:]  // "<area>:<path>" -> [added, removed]
  var selection: String?
  var diff: DiffPresentation?
  var diffLoading = false
  var pr: PullRequest?
  var refreshing = false
  var pendingDiscard: GitFileChange?
  /// Of the diff the user saw; it is read again when they confirm (`Git.applyHunk`).
  struct PendingHunk {
    let reference: String
    let path: String
    let shown: String
    let ordinal: Int
  }
  var pendingHunkDiscard: PendingHunk?
  var error: String?
  var commitMessage = ""
  var committing = false
  var commitSuccess: String?
  /// What Stage All or a commit of everything did with skills that may not be the user's.
  var skillNote: String?
  /// One CLI run of the thread's agent is generating a commit message.
  var generatingMessage = false
  /// Shown under the commit field.
  var generateError: String?
  /// Arrived after the user started typing: offered beside the field, never replacing their text.
  var generatedMessage: String?

  /// Branch is a read-only review of everything since the branch left its base, commits included.
  enum Mode { case workingTree, branch }
  private(set) var mode = Mode.workingTree
  /// Nil hides the toggle: no base branch, this IS it, or nothing committed since.
  var branchBase: BranchBase?
  var branchFiles: [GitFileChange] = []
  var branchStats: [String: [Int]] = [:]
  /// Kept across `disappeared()` so viewed marks survive closing the panel; reconciled on refresh.
  private var branchMarks = BranchReviewMarks()
  @ObservationIgnored private var markRevisions: [String: Int] = [:]
  @ObservationIgnored private var markTasks: [String: Task<Void, Never>] = [:]
  var branchLoaded = false
  /// The commit the thread's worktree was created from, when recorded.
  @ObservationIgnored var pinnedBase: String?
  /// HEAD and branch the base was last resolved for, and when (see `branchBaseMaxAge`).
  @ObservationIgnored private var branchBaseKey: String?
  @ObservationIgnored private var branchBaseResolved = Date.distantPast
  /// What the branch list was last built from; equal means nothing to redo.
  @ObservationIgnored private var branchToken: BranchToken?
  @ObservationIgnored private var otherSelection: String?

  private var token: Token?
  private var root: String?
  private let prPoller = BranchPullRequestPoller(interval: 60)
  private var diffTask: Task<Void, Never>?
  private var refreshGeneration = 0
  /// Consecutive polls that found nothing new; stretches the poll interval.
  @ObservationIgnored private(set) var unchangedPolls = 0

  init(cwd: String) { self.cwd = cwd }

  var isOnScreen: Bool { views > 0 }

  /// Oldest first (`DiffModelHost`).
  private var hosts: [UUID] = []
  func join(_ host: UUID) { if !hosts.contains(host) { hosts.append(host) } }
  func leave(_ host: UUID) { hosts.removeAll { $0 == host } }
  /// A view that hasn't joined yet leads only when there is nobody else.
  func leads(_ host: UUID) -> Bool { hosts.first.map { $0 == host } ?? true }

  func appeared() {
    views += 1
    offScreen = false
  }

  /// Off screen nothing polls, so what was read is soon wrong: a Commit enabled by it could stage
  /// more than the user saw. Drop it (diffs are also large) and keep only the user's message, mode
  /// and picked file. Coming back shows, and allows, nothing until Git has been read again.
  func disappeared() {
    views -= 1
    // Another view still shows it and may be waiting for that diff.
    if views <= 0 { cancelDiffLoad() }
    guard views <= 0, !isStaticPreview else { return }
    views = 0
    offScreen = true
    refreshGeneration += 1  // a read under way is not for the next time either
    refreshing = false
    loaded = false
    notRepo = false
    token = nil
    status = GitStatus()
    stats = [:]
    diff = nil
    diffLoading = false
    pendingDiscard = nil
    pendingHunkDiscard = nil
    branchToken = nil
    branchFiles = []
    branchStats = [:]
    for task in markTasks.values { task.cancel() }
    markTasks.removeAll()
    branchLoaded = false
  }

  /// 3s while files are changing, easing to 8s after about a minute of no change.
  nonisolated static func pollInterval(unchanged: Int) -> Duration {
    .seconds(min(3 + max(0, unchanged - 20), 8))
  }

  var listed: [GitFileChange] { mode == .branch ? branchFiles : status.files }

  var selected: GitFileChange? {
    guard let selection else { return nil }
    return listed.first { $0.id == selection }
  }

  /// +/- counts for a row in the list that is showing.
  func stat(_ c: GitFileChange) -> [Int]? { (mode == .branch ? branchStats : stats)[c.id] }

  private(set) var sections: [GitFileChange.Area: [GitFileChange]] = [:]
  private(set) var dirtyCount = 0
  var stagedCount: Int { sections[.staged]?.count ?? 0 }
  var firstChange: GitFileChange? {
    sections[.staged]?.first ?? sections[.unstaged]?.first ?? sections[.untracked]?.first
  }

  private struct Token: Equatable {
    var raw: String
    var modified: [Date?]
    /// `headKey(raw)`, worked out with the status read so the main actor never scans `raw`.
    var head: String
  }
  private struct BranchToken: Equatable {
    var base: String
    var token: Token
  }
  private struct Snapshot {
    var token: Token
    var status: GitStatus
    var stats: [String: [Int]]
    var root: String?
  }
  private enum Refresh {
    case unchanged, untrackedFileChanged
    case status(Snapshot?)
  }

  func refresh(force: Bool = false) async {
    guard !offScreen, force || !refreshing else { return }
    refreshGeneration += 1
    let gen = refreshGeneration
    let cwd = cwd
    let last = force ? nil : token
    let previousStatus = status
    let knownRoot = root
    let shown = diff?.untracked
    if force { refreshing = true }
    defer {
      if force, refreshGeneration == gen { refreshing = false }
    }
    let change = await Task.detached(priority: .utility) { () -> Refresh in
      guard let raw = Git.statusRaw(cwd, expandUntracked: true) else { return .status(nil) }
      let sameStatus = raw == last?.raw
      let st = sameStatus ? previousStatus : Git.parseStatus(raw)
      if sameStatus, st.files.isEmpty { return .unchanged }
      // For a clean tree too: branch review rows are relative to the repository root, not `cwd`. A
      // forced refresh asks Git again: the folder can become a repository of its own meanwhile.
      let root = force ? Git.topLevel(cwd) ?? knownRoot : knownRoot ?? Git.topLevel(cwd)
      // Porcelain has staged blob IDs; only unstaged files can change numstat without changing it.
      let modified = st.files.filter { $0.area == .unstaged }
        .map { file -> Date? in
          let path = (root ?? cwd) + "/" + file.path
          return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }
      let head = sameStatus ? last?.head : nil
      let tok = Token(raw: raw, modified: modified, head: head ?? Self.headKey(raw))
      if sameStatus, modified == last?.modified {
        if let shown, DiffPresentation.Stamp(shown.url) != shown { return .untrackedFileChanged }
        return .unchanged
      }
      var stats: [String: [Int]] = [:]
      if let root {
        for area in [GitFileChange.Area.staged, .unstaged] where st.files.contains(where: { $0.area == area }) {
          for (path, counts) in Git.numstat(atRoot: root, staged: area == .staged) {
            stats[area.rawValue + ":" + path] = counts
          }
        }
      }
      return .status(Snapshot(token: tok, status: st, stats: stats, root: root))
    }.value
    guard refreshGeneration == gen, !Task.isCancelled else { return }
    guard case .status(let snapshot) = change else {
      unchangedPolls += 1
      GitStatusShare.panelPolled(cwd, summary: nil)
      updatePR()  // A PR can change while the working tree stays the same.
      if case .untrackedFileChanged = change, diff?.untracked == shown {
        await loadDiff()?.value
      }
      await refreshBranch()
      return
    }
    unchangedPolls = 0
    if snapshot == nil, notRepo { return }
    if let snapshot { GitStatusShare.panelPolled(cwd, summary: GitSyncSummary(snapshot.status)) }
    let previousBranch = status.branch
    notRepo = snapshot == nil
    token = snapshot?.token
    root = snapshot?.root
    status = snapshot?.status ?? GitStatus()
    stats = snapshot?.stats ?? [:]
    loaded = true
    if mode == .workingTree, selected == nil {
      selection = firstChange?.id
      diff = nil
    }
    if notRepo || status.branch != previousBranch {
      pendingDiscard = nil
      pendingHunkDiscard = nil
      diff = nil
    }
    updatePR()
    // The branch list reloads its own diff, and only when its token moved.
    if mode == .workingTree { await loadDiff()?.value }
    await refreshBranch(force: force)
  }

  /// The commit and branch of a porcelain v2 status, from the header records at the front only.
  private nonisolated static func headKey(_ raw: String) -> String {
    var key: [Substring] = []
    var rest = Substring(raw)
    while rest.hasPrefix("# "), let end = rest.firstIndex(of: "\0") {
      let record = rest[..<end]
      if record.hasPrefix("# branch.oid ") || record.hasPrefix("# branch.head ") { key.append(record) }
      rest = rest[rest.index(after: end)...]
    }
    return key.joined(separator: "\n")
  }

  /// How long a resolved base is trusted while HEAD stays put. The base branch can move on its own
  /// (another worktree merges this branch into it), which this checkout's status doesn't show.
  nonisolated static let branchBaseMaxAge: TimeInterval = 30

  /// Runs after every status poll and costs no Git call when nothing moved: the base is resolved
  /// again when HEAD changes or every `branchBaseMaxAge`, and the file list is rebuilt only while
  /// Branch is showing and the status token (which carries HEAD) or the base changed.
  private func refreshBranch(force: Bool = false) async {
    guard !isStaticPreview, !offScreen else { return }
    guard !notRepo, let token else {
      branchBaseKey = nil
      branchToken = nil
      if branchBase != nil { branchBase = nil }
      if mode == .branch { setMode(.workingTree) }
      return
    }
    let cwd = cwd
    let key = token.head
    if force || key != branchBaseKey || Date().timeIntervalSince(branchBaseResolved) > Self.branchBaseMaxAge {
      let pinned = pinnedBase
      let base = await Task.detached(priority: .utility) { Git.branchBase(cwd, pinned: pinned) }.value
      guard self.token == token, !Task.isCancelled else { return }
      branchBaseKey = key
      branchBaseResolved = Date()
      if branchBase != base { branchBase = base }
      if base == nil, mode == .branch { setMode(.workingTree) }
    }
    guard mode == .branch, let base = branchBase else { return }
    let wanted = BranchToken(base: base.sha, token: token)
    let snapshotEntries = branchMarks.entries
    let snapshotRevs = Dictionary(uniqueKeysWithValues: snapshotEntries.keys.map { ($0, markRevisions[$0] ?? 0) })
    if !force && wanted == branchToken {
      guard !snapshotEntries.isEmpty else { return }
      // Check stamps only for marked rows off the main thread so unmarked untracked files are untouched.
      let fresh = await Task.detached(priority: .utility) {
        Git.branchReviewDigests(cwd: cwd, base: base.sha, entries: snapshotEntries)
      }.value
      guard mode == .branch, branchBase == base, self.token == token, !Task.isCancelled else { return }
      let unchanged = Set(snapshotEntries.keys.filter { (markRevisions[$0] ?? 0) == snapshotRevs[$0] })
      branchMarks.reconcile(checked: fresh, validKeys: nil, unchangedKeys: unchanged)
      return
    }
    let (changes, fresh) = await Task.detached(priority: .utility) {
      (
        Git.branchChanges(cwd: cwd, base: base.sha),
        snapshotEntries.isEmpty ? [:] : Git.branchReviewDigests(cwd: cwd, base: base.sha, entries: snapshotEntries)
      )
    }.value
    guard mode == .branch, branchBase == base, self.token == token, !Task.isCancelled else { return }
    guard let changes else { return }
    branchToken = wanted
    branchFiles = changes.files
    branchStats = changes.stats
    let validKeys = Set(changes.files.map(BranchReviewMarks.key(for:)))
    let unchanged = Set(snapshotEntries.keys.filter { (markRevisions[$0] ?? 0) == snapshotRevs[$0] })
    branchMarks.reconcile(checked: fresh, validKeys: validKeys, unchangedKeys: unchanged)
    branchLoaded = true
    if selected == nil {
      selection = branchFiles.first?.id
      diff = nil
    }
    await loadDiff()?.value
  }

  func setMode(_ new: Mode) {
    guard mode != new, new == .workingTree || branchBase != nil else { return }
    cancelDiffLoad()
    (selection, otherSelection) = (otherSelection, selection)
    mode = new
    diff = nil
    pendingDiscard = nil
    pendingHunkDiscard = nil
    if new == .branch {
      diffLoading = true
      // Rebuild the list on every switch: it is a few Git calls, and it reloads the diff.
      branchToken = nil
      Task { await refreshBranch() }
    } else {
      if selected == nil { selection = firstChange?.id }
      loadDiff()
    }
  }

  func select(_ c: GitFileChange) {
    guard selection != c.id else { return }
    selection = c.id
    diff = nil  // don't show the previous file's diff while the new one loads
    loadDiff()
  }

  /// Replaces the request synchronously, even when the new selection has the same ID.
  @discardableResult
  private func loadDiff() -> Task<Void, Never>? {
    cancelDiffLoad()
    guard let c = selected else {
      diff = nil
      diffLoading = false
      return nil
    }
    let cwd = cwd
    let untracked = c.area == .untracked ? fullURL(c) : nil
    let base = mode == .branch ? branchBase?.sha : nil
    diffLoading = diff == nil
    diffTask = Task {
      guard let parsed = await DiffPresentation.load(cwd: cwd, change: c, untracked: untracked, base: base),
        !Task.isCancelled else { return }
      diff = parsed
      diffLoading = false
    }
    return diffTask
  }

  func cancelDiffLoad() {
    diffTask?.cancel()
    diffTask = nil
  }

  private func updatePR() {
    prPoller.update(repo: cwd, branch: status.branch) { self.pr = $0 }
  }

  // MARK: Actions

  /// Off the main actor, then refreshes.
  private func mutate(_ op: @escaping @Sendable (String) -> Result<Void, GitError>) {
    guard !locked, loaded else { return }
    let cwd = cwd
    Task {
      let r = await Task.detached { op(cwd) }.value
      if case .failure(let e) = r { error = e.message }
      await refresh(force: true)
    }
  }

  func stage(_ c: GitFileChange) { mutate { Git.stage($0, path: c.path, renamedFrom: c.renamedFrom) } }
  func stageAll() {
    guard !locked, loaded else { return }
    let cwd = cwd
    Task {
      switch await Task.detached(operation: { Git.stageAll(cwd) }).value {
      case .success(let left): skillNote = left
      case .failure(let e): error = e.message
      }
      await refresh(force: true)
    }
  }
  func unstage(_ c: GitFileChange) { mutate { Git.unstage($0, path: c.path, origPath: c.renamedFrom) } }
  func unstageAll() { mutate { Git.unstageAll($0) } }

  func discard(_ c: GitFileChange) {
    guard c.canDiscard else { return }
    mutate { Git.discard($0, path: c.path, untracked: c.area == .untracked, renamedFrom: c.renamedFrom) }
  }

  /// A lone hunk is only safe to apply for a plain modification: a new, deleted, renamed, copied,
  /// conflicted or binary file keeps the whole-file buttons, and a branch review changes nothing.
  enum HunkOps { case none, unstaged, staged }

  func hunkOps(_ c: GitFileChange, _ d: DiffPresentation) -> HunkOps {
    guard !locked, mode == .workingTree, c.status == "M", !d.isBinary, d.hunkable else { return .none }
    switch c.area {
    case .unstaged: return .unstaged
    case .staged: return .staged
    case .untracked: return .none
    }
  }

  /// The diff on show only says which hunk is meant: `Git.applyHunk` reads the file's diff again
  /// and refuses unless that exact hunk is still in it.
  func applyHunk(at index: Int, _ action: HunkAction) {
    guard let c = selected, let d = diff, let h = d.hunk(at: index) else { return }
    let allowed: [HunkAction] =
      switch hunkOps(c, d) {
      case .unstaged: [.stage, .discard]
      case .staged: [.unstage]
      case .none: []
      }
    guard allowed.contains(action), Git.hunkPatch(d.raw, hunk: h.ordinal) != nil else {
      error = "This hunk can't be changed on its own. Use the file's Stage, Unstage or Discard instead."
      return
    }
    let (path, shown, ordinal) = (c.path, d.raw, h.ordinal)
    if action == .discard {
      pendingHunkDiscard = PendingHunk(
        reference: DiffComment.reference(path: path, lines: h.lines), path: path, shown: shown, ordinal: ordinal)
    } else {
      mutate { Git.applyHunk($0, path: path, shown: shown, hunk: ordinal, action: action) }
    }
  }

  func discardHunk(_ hunk: PendingHunk) {
    mutate { Git.applyHunk($0, path: hunk.path, shown: hunk.shown, hunk: hunk.ordinal, action: .discard) }
  }

  func isViewed(_ c: GitFileChange) -> Bool {
    branchMarks.isViewed(c)
  }

  var viewedBranchCount: Int {
    branchMarks.viewedCount(in: branchFiles)
  }

  func toggleViewed(_ c: GitFileChange, advance: Bool = false) {
    let key = BranchReviewMarks.key(for: c)
    if branchMarks.isViewed(c) {
      markTasks[key]?.cancel()
      markTasks[key] = nil
      markRevisions[key, default: 0] += 1
      branchMarks.remove(key: key)
      return
    }
    if let pending = markTasks[key] {
      pending.cancel()
      markTasks[key] = nil
      markRevisions[key, default: 0] += 1
      return
    }
    if isStaticPreview {
      branchMarks.setViewed(c, digest: "preview")
      if advance, let next = branchMarks.nextUnviewed(after: c.id, in: branchFiles), next.id != c.id {
        select(next)
      }
      return
    }
    // Stamp off the main thread at the moment of marking; a revision guard keeps polls and double
    // clicks from overwriting each other.
    guard let base = branchBase?.sha else { return }
    let rev = (markRevisions[key] ?? 0) + 1
    markRevisions[key] = rev
    let cwd = cwd, id = c.id
    let entry = BranchReviewMarks.Entry(path: c.path, digest: "")
    markTasks[key] = Task {
      let fetched = await Task.detached(priority: .userInitiated) {
        Git.branchReviewDigests(cwd: cwd, base: base, entries: [key: entry])[key]
      }.value
      if (markRevisions[key] ?? 0) == rev { markTasks[key] = nil }
      guard !Task.isCancelled, (markRevisions[key] ?? 0) == rev,
        mode == .branch, branchBase?.sha == base, let digest = fetched
      else { return }
      branchMarks.setViewed(c, digest: digest)
      if advance, let next = branchMarks.nextUnviewed(after: id, in: branchFiles), next.id != id {
        select(next)
      }
    }
  }

  var canCommit: Bool {
    !committing && !locked && loaded && dirtyCount > 0
      && !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  func commit() {
    let msg = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !msg.isEmpty, !committing, !locked, loaded, dirtyCount > 0 else { return }
    let cwd = cwd
    let seen = status
    committing = true
    Task {
      let res = await Task.detached { Git.commit(cwd, message: msg, reviewed: seen, stageAllIfNone: true) }.value
      committing = false
      switch res {
      case .success(let left):
        commitMessage = ""
        commitSuccess = "Committed"
        skillNote = left
        await refresh(force: true)
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        commitSuccess = nil
      case .failure(let e):
        error = e.message
        await refresh(force: true)
      }
    }
  }

  /// From the staged diff, else every change. Only from a click: it spends the agent's tokens.
  func generateCommitMessage(agent: String) {
    guard !generatingMessage, !isStaticPreview, !Snapshots.isIsolatedRun,
      CommitMessageAI.supportedAgents.contains(agent)
    else { return }
    let cwd = cwd
    let before = commitMessage
    generatingMessage = true
    generateError = nil
    generatedMessage = nil
    Task {
      let res = await Task.detached { () -> Result<String, GitError> in
        CommitMessageAI.generate(agent: agent, cwd: cwd, diff: Git.diffForCommitMessage(cwd))
      }.value
      generatingMessage = false
      switch res {
      case .success(let message):
        // The CLI takes seconds. Text typed meanwhile is the user's and stays.
        if commitMessage == before { commitMessage = message } else { generatedMessage = message }
      case .failure(let e):
        generateError = e.message
      }
    }
  }

  func fullURL(_ c: GitFileChange) -> URL {
    URL(fileURLWithPath: (root ?? cwd) + "/" + c.path)
  }

  func openInEditor(_ c: GitFileChange) {
    let u = fullURL(c)
    if FileManager.default.fileExists(atPath: u.path) { AppModel.shared.openInExternalEditor(u) }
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
  let model: DiffModel
  /// Asks the chat's agent about the whole set. Nil without a chat.
  let explain: (() -> Void)?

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
      if model.dirtyCount > 0 {
        Text("\(model.dirtyCount)")
          .font(Theme.mono(10.5, .medium))
          .foregroundStyle(Theme.textDim)
          .padding(.horizontal, 5).padding(.vertical, 1.5)
          .background(Theme.raised, in: Capsule())
      }
      if let explain, !model.listed.isEmpty {
        Button(action: explain) {
          Text("Explain")
            .font(Theme.ui(10.5, .medium))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .outlined(Theme.raised, radius: Theme.radius)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("Ask the agent to explain these changes")
        .accessibilityLabel("Explain These Changes")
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

/// In its own row under the header, and only when the branch has a base to compare with.
private struct DiffModeBar: View {
  let model: DiffModel
  let base: BranchBase
  /// In the branch's own row: the switch alone, its base in the tooltip.
  var inline = false

  var body: some View {
    HStack(spacing: 8) {
      HStack(spacing: 0) {
        segment("Working Tree", .workingTree, help: "Staged, unstaged and untracked changes")
        segment(
          "Branch", .branch,
          help: "Everything changed since this branch left \(base.label), uncommitted work included. Read-only.")
      }
      .outlined(Theme.raised, radius: Theme.radius)
      if model.mode == .branch, !inline {
        Text("since \(base.label)")
          .font(Theme.mono(10.5))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1).truncationMode(.middle)
          .help("Compared with \(String(base.sha.prefix(7)))")
      }
      if !inline { Spacer(minLength: 0) }
    }
    .padding(.leading, 10).padding(.trailing, inline ? 0 : 10).padding(.bottom, inline ? 0 : 7)
    .background(Theme.sidebar)
  }

  private func segment(_ title: String, _ mode: DiffModel.Mode, help: String) -> some View {
    let on = model.mode == mode
    return Button {
      model.setMode(mode)
    } label: {
      Text(title)
        .font(Theme.ui(10.5, on ? .semibold : .regular))
        .foregroundStyle(on ? Theme.text : Theme.textMuted)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(on ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radius))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help)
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

/// ⌘⏎ commits.
struct CommitMessageField: View {
  @Bindable var model: DiffModel
  let threadID: UUID?
  let appModel: AppModel
  var lines = 1...3

  /// The thread's own agent, only when the helper has a command line for it and it is on and
  /// installed. The diff is never handed to another provider. Resolved when the bar appears and on
  /// click, not in `body`, so the bar doesn't re-render with the thread index.
  @State private var generator: AgentSpec?

  private func resolveGenerator() -> AgentSpec? {
    let agent = threadID.flatMap { appModel.threadInfo(for: $0)?.agent } ?? appModel.config.defaultAgent
    return CommitMessageAI.generator(for: agent, available: appModel.availableAgents)
  }

  private func generateButton(_ generator: AgentSpec) -> some View {
    Button {
      self.generator = resolveGenerator()
      if let now = self.generator, now.id == generator.id { model.generateCommitMessage(agent: now.id) }
    } label: {
      ZStack {
        if model.generatingMessage {
          ProgressView().controlSize(.mini)
        } else {
          Image(systemName: "sparkles")
            .font(.system(size: 11.5))
            .foregroundStyle(Theme.accent)
        }
      }
      .frame(width: 16, height: 16)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(model.generatingMessage || model.committing || Snapshots.isIsolatedRun)
    .help(
      model.generatingMessage
        ? "Writing a commit message…"
        : "Write message with \(generator.name) from \(model.stagedCount > 0 ? "the staged changes" : "all changes") (runs its CLI once)")
  }

  @ViewBuilder private var generateNote: some View {
    if let error = model.generateError {
      HStack(alignment: .firstTextBaseline, spacing: 5) {
        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9.5))
        Text("Couldn't write a message: \(error)")
          .font(Theme.ui(10.5))
          .lineLimit(2)
          .help(error)
        Spacer(minLength: 4)
        Button { model.generateError = nil } label: { Image(systemName: "xmark").font(.system(size: 8.5, weight: .semibold)) }
          .buttonStyle(.plain)
          .help("Dismiss")
      }
      .foregroundStyle(Theme.amber)
    } else if let message = model.generatedMessage {
      HStack(spacing: 5) {
        Image(systemName: "sparkles").font(.system(size: 9.5)).foregroundStyle(Theme.accent)
        Text("A message arrived while you were typing.")
          .font(Theme.ui(10.5))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1)
          .help(message)
        Spacer(minLength: 4)
        Button("Use It") {
          model.commitMessage = message
          model.generatedMessage = nil
        }
        .font(Theme.ui(10.5, .medium))
        .foregroundStyle(Theme.accent)
        .buttonStyle(.plain)
        Button { model.generatedMessage = nil } label: {
          Image(systemName: "xmark").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Theme.textMuted)
        }
        .buttonStyle(.plain)
        .help("Dismiss")
      }
    }
  }

  var body: some View {
    VStack(spacing: 6) {
      HStack(spacing: 6) {
        TextField("Commit message…", text: $model.commitMessage, axis: .vertical)
          .textFieldStyle(.plain)
          .font(Theme.ui(12))
          .foregroundStyle(Theme.text)
          .lineLimit(lines)
          .onKeyPress(keys: [.return], phases: .down) { press in
            if press.modifiers.contains(.command), model.canCommit {
              model.commit()
              return .handled
            }
            return .ignored
          }
        if let generator { generateButton(generator) }
      }
      .padding(.horizontal, 8).padding(.vertical, 6)
      .outlined(Theme.raised, radius: Theme.radius)

      generateNote
    }
    .onAppear { generator = resolveGenerator() }
    .onChange(of: threadID) { generator = resolveGenerator() }
    .onChange(of: appModel.availableAgents.map(\.id)) { generator = resolveGenerator() }
    .onChange(of: appModel.config.defaultAgent) { generator = resolveGenerator() }
  }
}

private struct CommitBar: View {
  let model: DiffModel
  let threadID: UUID?
  let appModel: AppModel

  private var buttonTitle: String {
    if model.committing { return "Committing…" }
    if model.stagedCount > 0 { return "Commit (\(model.stagedCount))" }
    return "Stage & Commit"
  }

  var body: some View {
    VStack(spacing: 6) {
      let canCommit = model.canCommit
      CommitMessageField(model: model, threadID: threadID, appModel: appModel)

      HStack(spacing: 6) {
        if let toast = model.commitSuccess {
          Label(toast, systemImage: "checkmark.circle.fill")
            .font(Theme.ui(11, .medium))
            .foregroundStyle(Theme.green)
        } else {
          Text(model.stagedCount > 0 ? "\(model.stagedCount) staged" : "Will stage all \(model.dirtyCount)")
            .font(Theme.mono(10.5))
            .foregroundStyle(Theme.textMuted)
        }
        Spacer()
        Button {
          model.commit()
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

/// Beside it where there is room: stacked, the list takes height the diff needs.
private struct DiffFiles: View {
  let model: DiffModel
  let threadID: UUID?
  let appModel: AppModel

  var body: some View {
    GeometryReader { geo in
      let beside = geo.size.width >= 700
      // One structure for both, so a resize across the limit keeps scroll positions.
      let layout = beside ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
      layout {
        FileListView(model: model, threadID: threadID, appModel: appModel)
          .frame(width: beside ? 250 : nil)
          .frame(height: beside ? nil : min(195, FileListView.height(model)))
        Hairline(vertical: beside)
        DiffViewer(model: model, threadID: threadID, appModel: appModel)
      }
    }
  }
}

private struct FileListView: View {
  let model: DiffModel
  let threadID: UUID?
  let appModel: AppModel

  private static let headerHeight: CGFloat = 24, padding: CGFloat = 4

  /// So a short list leaves the rest to the diff. A lazy list can't measure unmade rows.
  static func height(_ model: DiffModel) -> CGFloat {
    let sections = model.mode == .branch
      ? [model.branchFiles.count]
      : [GitFileChange.Area.staged, .unstaged, .untracked].compactMap { model.sections[$0]?.count }.filter { $0 > 0 }
    let rows = sections.reduce(0, +)
    return CGFloat(sections.count) * headerHeight + CGFloat(rows) * ChangeRow.height + CGFloat(rows + sections.count - 1) + padding * 2
  }

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 1) {
        if model.mode == .branch {
          branchSection
        } else {
          section("Staged", .staged, bulkTitle: "Unstage All", bulkAction: { model.unstageAll() })
          section("Changes", .unstaged, bulkTitle: "Stage All", bulkAction: { model.stageAll() })
          section("Untracked", .untracked, bulkTitle: "Stage All", bulkAction: { model.stageAll() })
        }
      }
      .padding(.vertical, Self.padding)
    }
    .background(Theme.sidebar)
  }

  /// A branch review has no staging areas.
  @ViewBuilder
  private var branchSection: some View {
    let viewed = model.viewedBranchCount
    let total = model.branchFiles.count
    header("Changed on branch", count: total) {
      if total > 0 {
        Text("\(viewed)/\(total) viewed")
          .font(Theme.mono(10))
          .foregroundStyle(viewed == total ? Theme.green : Theme.textFaint)
      }
    }
    ForEach(model.branchFiles) { c in
      ChangeRow(model: model, change: c, threadID: threadID, appModel: appModel, readOnly: true)
    }
  }

  @ViewBuilder
  private func section(
    _ title: String, _ area: GitFileChange.Area, bulkTitle: String, bulkAction: @escaping () -> Void
  ) -> some View {
    let items = model.sections[area] ?? []
    if !items.isEmpty {
      header(title, count: items.count) {
        Button(bulkTitle, action: bulkAction)
          .font(Theme.ui(10.5))
          .foregroundStyle(Theme.textMuted)
          .buttonStyle(.plain)
          .disabled(model.locked)
      }
      ForEach(items) { c in
        ChangeRow(model: model, change: c, threadID: threadID, appModel: appModel)
      }
    }
  }

  private func header(_ title: String, count: Int, @ViewBuilder trailing: () -> some View) -> some View {
    HStack(spacing: 6) {
      SectionLabel(title)
      Text("\(count)")
        .font(Theme.mono(10))
        .foregroundStyle(Theme.textFaint)
      Spacer()
      trailing()
    }
    .padding(.horizontal, 10).padding(.top, 4)
    .frame(height: Self.headerHeight)
  }
}

/// In the Changes tab and in Source Control.
struct ChangeRow: View {
  static let height: CGFloat = 24
  let model: DiffModel
  let change: GitFileChange
  let threadID: UUID?
  let appModel: AppModel
  /// Branch review rows: nothing to stage or discard.
  var readOnly = false
  /// Keeps Stage or Unstage on show without hovering.
  var pinned = false
  /// What a click does, in place of picking the file for the diff below.
  var onSelect: (() -> Void)?
  /// Whether this is the file whose diff is on show, where `model.selection` alone can't say.
  var highlighted: Bool?
  @State private var hover = false

  var body: some View {
    let name = (change.path as NSString).lastPathComponent
    let dir = (change.path as NSString).deletingLastPathComponent
    let stat = model.stat(change)
    let selected = highlighted ?? (model.selection == change.id)
    let viewed = readOnly && model.isViewed(change)
    HStack(spacing: 6) {
      Text(String(change.status))
        .font(Theme.mono(10.5, .bold))
        .foregroundStyle(gitStatusColor(change.status).opacity(viewed ? 0.6 : 1))
        .frame(width: 14)
      Text(name)
        .font(Theme.ui(12, selected ? .medium : .regular))
        .foregroundStyle(selected ? Theme.text : (viewed ? Theme.textMuted : Theme.textDim))
        .lineLimit(1)
      if !dir.isEmpty {
        Text(dir)
          .font(Theme.mono(10.5))
          .foregroundStyle(viewed ? Theme.textFaint : Theme.textMuted)
          .lineLimit(1).truncationMode(.head)
      }
      Spacer(minLength: 4)
      if hover {
        rowButtons
      } else {
        if viewed {
          Image(systemName: "checkmark.circle.fill")
            .font(.system(size: 10.5))
            .foregroundStyle(Theme.green)
            .accessibilityLabel("Viewed")
        }
        if let stat, stat[0] + stat[1] > 0 {
          addedRemoved(stat[0], stat[1])
        }
      }
      if pinned && !readOnly && !model.locked { stageButton }
    }
    .padding(.horizontal, 8)
    .frame(height: Self.height)
    .background(
      selected ? Theme.selected : (hover ? Theme.raised.opacity(0.6) : .clear),
      in: RoundedRectangle(cornerRadius: Theme.radiusSmall)
    )
    .padding(.horizontal, 4)
    .contentShape(Rectangle())
    .onTapGesture { if let onSelect { onSelect() } else { model.select(change) } }
    .onHover { hover = $0 }
    .contextMenu {
      if readOnly {
        Button(viewed ? "Mark as Unviewed" : "Mark as Viewed") { model.toggleViewed(change) }
        Divider()
      } else if !model.locked {
        if change.area == .staged {
          Button("Unstage") { model.unstage(change) }
        } else {
          Button("Stage") { model.stage(change) }
          if change.canDiscard {
            Button(change.area == .untracked ? "Delete File…" : "Discard Changes…", role: .destructive) {
              model.pendingDiscard = change
            }
          }
        }
        Divider()
      }
      if let tid = threadID {
        Button("Mention @\(name) in Chat") {
          appModel.insertIntoComposer("@\(change.path) ", thread: tid)
        }
      }
      Button("Open File") { appModel.openFile(model.fullURL(change).path, in: model.cwd) }
      Button("Copy Relative Path") { NSPasteboard.copyText(change.path) }
      Divider()
      Button("Open in External Editor") { model.openInEditor(change) }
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
      if !readOnly && !model.locked {
        if !pinned { stageButton }
        if change.canDiscard {
          icon(
            "arrow.uturn.backward.circle",
            change.area == .untracked ? "Delete file…" : "Discard…", Theme.red
          ) {
            model.pendingDiscard = change
          }
        }
      }
      icon("square.and.pencil", "Open file", Theme.textMuted) {
        appModel.openFile(model.fullURL(change).path, in: model.cwd)
      }
    }
  }

  @ViewBuilder private var stageButton: some View {
    if change.area == .staged {
      icon("minus.circle", "Unstage", Theme.textDim) { model.unstage(change) }
    } else {
      icon("plus.circle", "Stage", Theme.green) { model.stage(change) }
    }
  }

  private func icon(_ name: String, _ help: String, _ color: Color, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: name).font(.system(size: 11.5)).foregroundStyle(color)
    }
    .buttonStyle(.plain).help(help)
  }
}

@MainActor func gitStatusColor(_ code: Character) -> Color {
  switch code {
  case "A", "?": Theme.green
  case "D": Theme.red
  case "R", "C": Theme.purple
  case "U": Theme.amber
  default: Theme.blue
  }
}

/// "+12 -3", leaving out a zero.
@MainActor private func addedRemoved(_ added: Int, _ removed: Int) -> some View {
  HStack(spacing: 4) {
    if added > 0 { Text("+\(added)").foregroundStyle(Theme.green) }
    if removed > 0 { Text("-\(removed)").foregroundStyle(Theme.red) }
  }
  .font(Theme.mono(10.5))
}

// MARK: - Diff viewer

private let charWidth: CGFloat = {
  let f = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
  return ("M" as NSString).size(withAttributes: [.font: f]).width
}()
private let gutterWidth: CGFloat = 38
private let gutterGap: CGFloat = 4
private let signWidth: CGFloat = 16
private let textTrailing: CGFloat = 12
/// Everything in a code row that isn't text. `DiffRowView.line` lays out from these same constants,
/// so the width reserved for the longest line can't drift from the drawn row.
private let rowFixedWidth = (gutterWidth + gutterGap) * 2 + signWidth + textTrailing
private let rowCap = 5000

/// An immutable layout for the SwiftUI body to read as selection, hover, and poll state change.
/// Splitting and measuring a large patch belongs on the diff-loading task.
struct DiffPresentation: Sendable {
  let rows: [DiffLine]
  let isBinary: Bool
  let added: Int
  let removed: Int
  var isEmpty: Bool { rows.isEmpty && !isBinary }
  private var pageWidths: [Int] = []
  struct Stamp: Equatable, Sendable {
    let url: URL
    let modified: Date?
    init(_ url: URL) {
      self.url = url
      modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
  }
  private(set) var untracked: Stamp?
  /// The diff as Git printed it. A single-hunk patch needs the file header `rows` leaves out.
  private(set) var raw = ""
  /// False above all for a file that is not UTF-8, whose bytes the diff text no longer holds.
  private(set) var hunkable = true

  /// `base` is the commit a branch review starts from; nil shows the change's own area.
  @concurrent static func load(
    cwd: String, change: GitFileChange, untracked: URL?, base: String? = nil
  ) async -> Self? {
    guard !Task.isCancelled else { return nil }
    // Sampled before reading so a write during git diff is picked up by the next poll.
    let before = untracked.map(Stamp.init)
    // A branch review has no hunk actions, so whether its text is exact doesn't matter.
    let read = base.map { (text: Git.fileDiff(cwd, change: change, base: $0), exact: false) }
      ?? Git.fileDiffChecked(cwd, change: change)
    let raw = read.text
    guard !Task.isCancelled else { return nil }
    var result = DiffPresentation(Git.parseDiff(raw))
    result.untracked = before
    result.raw = raw
    result.hunkable =
      !result.rows.contains { $0.kind == .hunk } || (read.exact && Git.hunkPatch(raw, hunk: 0) != nil)
    return result
  }

  init(_ diff: ParsedDiff) {
    rows = diff.rows
    isBinary = diff.isBinary
    added = diff.added
    removed = diff.removed
    var width = 0
    for (index, row) in rows.enumerated() {
      if width < DiffDisplay.maxLineChars + 1 {
        width = max(width, DiffDisplay.columns(row.text))
      }
      if (index + 1).isMultiple(of: rowCap) || index + 1 == rows.count {
        pageWidths.append(width)
      }
    }
  }

  func columns(showing count: Int) -> Int {
    guard count > 0 else { return 0 }
    return pageWidths[(count - 1) / rowCap]
  }

  /// Its place among the file's hunks, and its lines. Worked out on a click, not kept per row.
  func hunk(at index: Int) -> (ordinal: Int, header: String, lines: [DiffLine])? {
    guard rows.indices.contains(index), rows[index].kind == .hunk else { return nil }
    let ordinal = rows[..<index].count { $0.kind == .hunk }
    let end = rows[(index + 1)...].firstIndex { $0.kind == .hunk } ?? rows.endIndex
    return (ordinal, rows[index].text, Array(rows[(index + 1)..<end]))
  }
}

private struct DiffViewer: View {
  let model: DiffModel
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
      if let d = model.diff, d.added + d.removed > 0 { addedRemoved(d.added, d.removed) }
      Spacer(minLength: 4)
      if model.mode == .workingTree {
        Button {
          if c.area == .staged { model.unstage(c) } else { model.stage(c) }
        } label: {
          Text(c.area == .staged ? "Unstage" : "Stage")
            .font(Theme.ui(10.5, .medium))
            .foregroundStyle(model.locked ? Theme.textFaint : (c.area == .staged ? Theme.textDim : Theme.green))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .outlined(Theme.raised)
        }
        .buttonStyle(.plain)
        .disabled(model.locked)
      } else if model.mode == .branch {
        let viewed = model.isViewed(c)
        Button {
          model.toggleViewed(c, advance: true)
        } label: {
          HStack(spacing: 4) {
            Image(systemName: viewed ? "checkmark.circle.fill" : "circle")
              .font(.system(size: 10.5))
            Text("Viewed")
              .font(Theme.ui(10.5, .medium))
          }
          .foregroundStyle(viewed ? Theme.green : Theme.textDim)
          .padding(.horizontal, 6).padding(.vertical, 2)
          .outlined(viewed ? Theme.green.opacity(0.12) : Theme.raised,
            stroke: viewed ? Theme.green.opacity(0.4) : Theme.border)
        }
        .buttonStyle(.plain)
        .help(viewed ? "Mark this file as unviewed" : "Mark this file as viewed and jump to the next unviewed file")
        .accessibilityLabel(viewed ? "Viewed. Mark as unviewed." : "Mark as viewed")
      }
      Button {
        // At its first change, which is what the user was looking at.
        let first = model.diff?.rows.first { $0.kind == .add || $0.kind == .del }
        appModel.openFile(model.fullURL(c).path, in: model.cwd, line: first?.newNo ?? first?.oldNo)
      } label: {
        Image(systemName: "square.and.pencil")
          .font(.system(size: 11))
          .foregroundStyle(Theme.textMuted)
      }
      .buttonStyle(.plain)
      .help("Open in the editor, at the first change")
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
  private func content(_ d: DiffPresentation, _ c: GitFileChange) -> some View {
    if d.isBinary && d.rows.isEmpty {
      note("Binary file")
    } else {
      let all = d.rows
      let ops = model.hunkOps(c, d)
      let shown = min(limit, all.count)
      let width = rowFixedWidth + charWidth * CGFloat(d.columns(showing: shown))
      GeometryReader { geo in
        let rowWidth = max(width, geo.size.width)
        ScrollView([.horizontal, .vertical]) {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(0..<shown, id: \.self) { i in
              DiffRowView(
                row: all[i], minWidth: rowWidth, index: i, path: c.path, threadID: threadID, hunkOps: ops,
                model: model, appModel: appModel)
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

private struct CommentTarget: Identifiable {
  let id = UUID()
  let line: DiffLine
}

private struct DiffRowView: View {
  let row: DiffLine
  let minWidth: CGFloat
  let index: Int
  /// Repo-relative, for `path:line` references.
  let path: String
  let threadID: UUID?
  let hunkOps: DiffModel.HunkOps
  // `body` reads nothing from these, so polls and other rows' hovers never re-render a row.
  let model: DiffModel
  let appModel: AppModel
  @State private var hover = false
  /// The line the popover was opened on. Rows are matched by index, so a poll can put another line
  /// here; the comment still goes to the line the user chose.
  @State private var commentTarget: CommentTarget?

  var body: some View {
    switch row.kind {
    case .hunk:
      line.contextMenu { hunkMenu }
    case .add, .del, .context:
      if let threadID {
        // An overlay and a popover: the row keeps its fixed height in the lazy stack.
        line
          .overlay(alignment: .leading) {
            if hover || commentTarget != nil { commentButton }
          }
          .onHover { hover = $0 }
          .contextMenu { rowContextMenu(threadID: threadID) }
          .popover(
            item: $commentTarget,
            attachmentAnchor: .rect(.rect(CGRect(x: 3, y: 0, width: 14, height: 14))),
            arrowEdge: .bottom
          ) { target in
            DiffCommentPopover(
              reference: DiffComment.reference(path: path, row: target.line),
              quoted: DiffComment.text(target.line)
            ) { comment in
              commentTarget = nil
              let block = DiffComment.line(path: path, row: target.line, comment: comment)
              // After the popover lets go of the keyboard. The insert never sends.
              DispatchQueue.main.async { appModel.insertIntoComposer(block, thread: threadID) }
            }
          }
      } else {
        line
          .contextMenu { rowContextMenu(threadID: nil) }
      }
    case .note:
      line
    }
  }

  @ViewBuilder private func rowContextMenu(threadID: UUID?) -> some View {
    Button("Open File at This Line") {
      guard let change = model.selected else { return }
      appModel.openFile(model.fullURL(change).path, in: model.cwd, line: row.newNo ?? row.oldNo)
    }
    if threadID != nil {
      Button("Comment on This Line…") {
        commentTarget = CommentTarget(line: row)
      }
    }
  }

  private var commentButton: some View {
    let lineNo = row.newNo ?? row.oldNo ?? 0
    return Button {
      commentTarget = CommentTarget(line: row)
    } label: {
      Image(systemName: "plus")
        .font(.system(size: 8.5, weight: .bold))
        .foregroundStyle(Theme.onAccent)
        .frame(width: 14, height: 14)
        .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.corner(3)))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .padding(.leading, 3)
    .help("Comment on this line for the agent")
    .accessibilityLabel("Comment on line \(lineNo)")
  }

  @ViewBuilder private var hunkButtons: some View {
    switch hunkOps {
    case .unstaged:
      hunkButton("Stage", Theme.green, help: "Stage this hunk") { model.applyHunk(at: index, .stage) }
      hunkButton("Discard…", Theme.red, help: "Discard this hunk from the file") {
        model.applyHunk(at: index, .discard)
      }
    case .staged:
      hunkButton("Unstage", Theme.textDim, help: "Unstage this hunk") { model.applyHunk(at: index, .unstage) }
    case .none:
      EmptyView()
    }
  }

  /// Shorter than the header text beside it, so it doesn't change the row's height.
  private func hunkButton(_ title: String, _ color: Color, help: String, _ action: @escaping () -> Void)
    -> some View
  {
    Button(action: action) {
      Text(title)
        .font(Theme.ui(9.5, .medium))
        .foregroundStyle(color)
        .padding(.horizontal, 5)
        .frame(height: 14)
        .outlined(Theme.raised, radius: Theme.corner(3))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .padding(.trailing, 5)
    .help(help)
  }

  @ViewBuilder private var hunkMenu: some View {
    switch hunkOps {
    case .unstaged:
      Button("Stage Hunk") { model.applyHunk(at: index, .stage) }
      Button("Discard Hunk…", role: .destructive) { model.applyHunk(at: index, .discard) }
      Divider()
    case .staged:
      Button("Unstage Hunk") { model.applyHunk(at: index, .unstage) }
      Divider()
    case .none:
      EmptyView()
    }
    if let threadID {
      Button("Explain") {
        guard let h = model.diff?.hunk(at: index) else { return }
        appModel.sendToChat(EditorHandoff.explain(hunk: DiffComment.hunk(path: path, header: h.header, lines: h.lines)), threadID)
      }
      Button("Ask Agent About This Hunk") {
        guard let h = model.diff?.hunk(at: index) else { return }
        appModel.insertIntoComposer(DiffComment.hunk(path: path, header: h.header, lines: h.lines), thread: threadID)
      }
    }
    Button("Copy Hunk") {
      guard let h = model.diff?.hunk(at: index) else { return }
      NSPasteboard.copyText(DiffComment.hunkText(header: h.header, lines: h.lines))
    }
  }

  private var line: some View {
    HStack(spacing: 0) {
      if row.kind == .hunk || row.kind == .note {
        Text(verbatim: display)
          .foregroundStyle(row.kind == .hunk ? Theme.blue : Theme.textMuted)
          .padding(.horizontal, 8).padding(.vertical, 2)
        if row.kind == .hunk { hunkButtons }
      } else {
        gutter(row.oldNo)
        gutter(row.newNo)
        Text(verbatim: sign)
          .frame(width: signWidth)
          .foregroundStyle(signColor)
        Text(verbatim: display)
          .foregroundStyle(row.kind == .del ? Theme.textDim : Theme.text)
          .fixedSize()
          .padding(.trailing, textTrailing)
      }
      Spacer(minLength: 0)
    }
    .font(Theme.mono(11))
    .lineLimit(1)
    .padding(.vertical, 1.5)
    .frame(minWidth: minWidth, maxWidth: .infinity, alignment: .leading)
    .background(background)
  }

  private func gutter(_ line: Int?) -> some View {
    Text(verbatim: line.map(String.init) ?? "")
      .frame(width: gutterWidth, alignment: .trailing)
      .padding(.trailing, gutterGap)
      .foregroundStyle(Theme.textFaint)
  }

  private var display: String { DiffDisplay.text(row.text) }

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

/// Return or the button puts it in the composer.
private struct DiffCommentPopover: View {
  let reference: String
  let quoted: String
  let submit: (String) -> Void
  @State private var text = ""
  @FocusState private var focused: Bool

  private var ready: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      Text(verbatim: reference)
        .font(Theme.mono(10.5, .medium))
        .foregroundStyle(Theme.textDim)
        .lineLimit(1).truncationMode(.head)
      Text(verbatim: String(quoted.prefix(200)))
        .font(Theme.mono(10.5))
        .foregroundStyle(Theme.textMuted)
        .lineLimit(1).truncationMode(.tail)
      HStack(spacing: 6) {
        TextField("Comment for the agent…", text: $text)
          .textFieldStyle(.plain)
          .font(Theme.ui(12))
          .foregroundStyle(Theme.text)
          .focused($focused)
          .onSubmit { if ready { submit(text) } }
          .padding(.horizontal, 7).padding(.vertical, 5)
          .outlined(Theme.raised, radius: Theme.radius)
        Button {
          submit(text)
        } label: {
          Text("Add to Chat")
            .font(Theme.ui(11, .semibold))
            .foregroundStyle(ready ? Theme.onAccent : Theme.textMuted)
            .padding(.horizontal, 8).padding(.vertical, 4.5)
            .background(ready ? Theme.accent : Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
        }
        .buttonStyle(.plain)
        .disabled(!ready)
      }
      Text("Goes into the message box. Nothing is sent until you send it.")
        .font(Theme.ui(10))
        .foregroundStyle(Theme.textFaint)
    }
    .padding(10)
    .frame(width: 360)
    .background(Theme.panel)
    .onAppear { focused = true }
  }
}

/// For snapshots: a popover itself can't render offscreen.
struct DiffCommentPreview: View {
  var body: some View {
    DiffCommentPopover(
      reference: "Sources/Walrus/Theme/Theme.swift:35", quoted: "+  @MainActor static var accent: Color {"
    ) { _ in }
  }
}
