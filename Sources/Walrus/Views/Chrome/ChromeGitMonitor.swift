import Foundation
import Observation
import WalrusCore

/// Shares an open `DiffPanel`'s `git status` poll with the chrome to avoid duplicate subprocesses.
@MainActor
enum GitStatusShare {
  private static var polled: [String: Date] = [:]
  private static var panels: [String: Int] = [:]
  /// Cached summary per directory so a newly attached monitor has data immediately.
  private static var latest: [String: GitSyncSummary] = [:]
  /// Weak-owned listeners; SwiftUI recreates monitors on `RootView.init` and stale ones are pruned.
  private static var listeners: [(owner: () -> AnyObject?, body: (String, GitSyncSummary) -> Void)] = []

  static func panelAppeared(_ cwd: String) { panels[cwd, default: 0] += 1 }
  static func panelDisappeared(_ cwd: String) {
    let n = (panels[cwd] ?? 1) - 1
    panels[cwd] = n > 0 ? n : nil
    if n <= 0 {
      polled[cwd] = nil
      latest[cwd] = nil
    }
  }

  /// A panel finished polling `cwd`; `summary` is non-nil when the status changed.
  static func panelPolled(_ cwd: String, summary: GitSyncSummary?) {
    guard panels[cwd] != nil else { return }
    polled[cwd] = Date()
    if let summary {
      latest[cwd] = summary
      for listener in listeners { listener.body(cwd, summary) }
    }
  }

  static func summary(for cwd: String) -> GitSyncSummary? {
    panels[cwd] != nil ? latest[cwd] : nil
  }

  static func isCovered(_ cwd: String, within seconds: TimeInterval) -> Bool {
    guard panels[cwd] != nil, let at = polled[cwd] else { return false }
    return Date().timeIntervalSince(at) < seconds
  }

  static func listen(_ owner: AnyObject, _ body: @escaping (String, GitSyncSummary) -> Void) {
    listeners.removeAll { $0.owner() == nil }
    listeners.append(({ [weak owner] in owner }, body))
  }
}

/// Chrome git status/PR poller and quick push/pull/fetch runner. Pauses in background and backs off when idle.
@MainActor
@Observable
final class ChromeGitMonitor {
  struct Message: Equatable {
    var text: String
    var isError: Bool
    /// The whole message when `text` is a shortened form, for the status bar's tooltip.
    var detail: String?
    var at = Date()
  }

  /// The active window's monitor (SwiftUI builds and drops others), used by palette/commands.
  private(set) static weak var shown: ChromeGitMonitor?

  private(set) var cwd: String?
  /// SwiftUI can display one frame of the old poll before the new watch task begins.
  func summary(in directory: String?) -> GitSyncSummary? { directory == cwd ? summary : nil }

  func branchActions(in directory: String?) -> [GitBranchAction] {
    guard let summary = summary(in: directory), !summary.detached else { return [] }
    return GitBranchAction.actions(branch: summary.branch, main: mainBranch)
  }

  var summary: GitSyncSummary?
  /// Read once per checkout to determine available merge targets.
  private(set) var mainBranch: String?
  var pr: PullRequest?
  /// "push" | "pull" | "fetch" while running.
  var busy: String?
  var message: Message?

  @ObservationIgnored private var lastRaw: String?
  @ObservationIgnored private var refreshGeneration = 0
  @ObservationIgnored private var forcePRRefresh = false
  private let prPoller = BranchPullRequestPoller(interval: 90)
  /// Consecutive unchanged polls; drives poll-interval backoff.
  @ObservationIgnored private var unchangedPolls = 0

  init() {
    GitStatusShare.listen(self) { [weak self] cwd, summary in
      guard let self, self.cwd == cwd else { return }
      if summary != self.summary { self.summary = summary }
      // Our own next poll must re-derive the summary rather than keep the panel's.
      self.lastRaw = nil
      self.unchangedPolls = 0
      // The branch may have changed under an open DiffPanel; follow it to its PR.
      self.updatePR()
    }
  }

  /// 4s while changing, easing to 10s after 10 unchanged polls (foregrounding/actions refresh immediately).
  nonisolated static func pollInterval(unchanged: Int) -> Duration {
    .seconds(min(4 + max(0, unchanged - 10), 10))
  }

  /// Excludes remote anchors so git doesn't walk up to an unrelated ancestor repo (e.g. home dotfiles).
  nonisolated static func watchable(_ cwd: String?) -> String? {
    cwd.flatMap { RemoteAnchor.isAnchor($0) ? nil : $0 }
  }

  nonisolated static func pullHelp(_ s: GitSyncSummary?) -> String {
    guard let s, s.hasUpstream else { return "Pull · no upstream" }
    return s.behind > 0 ? "Pull \(s.behind) commit\(s.behind == 1 ? "" : "s") (fast-forward)" : "Pull · up to date"
  }

  nonisolated static func pushHelp(_ s: GitSyncSummary?) -> String {
    guard let s else { return "Push" }
    if s.detached { return "Push · detached HEAD" }
    if !s.hasUpstream { return "Publish \(s.branch)" }
    return s.ahead > 0 ? "Push \(s.ahead) commit\(s.ahead == 1 ? "" : "s")" : "Push · up to date"
  }

  /// Poll loop; run from `.task(id: cwd)` so it cancels when the selection changes.
  func watch(_ folder: String?) async {
    let cwd = Self.watchable(folder)
    guard !Task.isCancelled, Snapshots.requested == nil else { return }  // snapshots inject sample state
    Self.shown = self
    if cwd != self.cwd {
      self.cwd = cwd
      summary = nil
      mainBranch = nil
      lastRaw = nil
      unchangedPolls = 0
      forcePRRefresh = false
      message = nil
      updatePR()
    }
    guard let cwd else { return }
    // Crossed panes don't need a git subprocess apiece during keyboard navigation.
    do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
    if mainBranch == nil {
      let main = await Task.detached(priority: .utility) { Git.baseBranch(cwd) }.value
      guard self.cwd == cwd, !Task.isCancelled else { return }
      mainBranch = main
    }
    while !Task.isCancelled {
      // Reuse an open DiffPanel's poll once it has shared a summary.
      if GitStatusShare.isCovered(cwd, within: 10), adoptShared(cwd) {
        // The PR can change while the tree doesn't; the poller throttles the `gh` calls.
        updatePR()
      } else {
        await refresh(cwd)
      }
      await AppActivity.shared.pause(Self.pollInterval(unchanged: unchangedPolls))
    }
  }

  private func adoptShared(_ cwd: String) -> Bool {
    if summary != nil { return true }
    guard let shared = GitStatusShare.summary(for: cwd) else { return false }
    summary = shared
    lastRaw = nil
    return true
  }

  func preview(
    cwd: String, summary: GitSyncSummary?, pr: PullRequest?, message: Message? = nil, mainBranch: String? = nil
  ) {
    Self.shown = self
    self.cwd = cwd
    self.mainBranch = mainBranch
    self.summary = summary
    self.pr = pr
    self.message = message
  }

  func refresh(_ cwd: String, force: Bool = false) async {
    guard self.cwd == cwd, !Task.isCancelled else { return }
    if force { forcePRRefresh = true }
    refreshGeneration += 1
    let generation = refreshGeneration
    let previous = lastRaw
    let snapshot = await Task.detached(priority: .utility) { () -> (String?, GitSyncSummary?)? in
      let raw = Git.statusRaw(cwd)
      guard raw != previous else { return nil }
      return (raw, raw.map { GitSyncSummary(Git.parseStatus($0)) })
    }.value
    guard self.cwd == cwd, refreshGeneration == generation, !Task.isCancelled else { return }
    if let (raw, next) = snapshot {
      lastRaw = raw
      unchangedPolls = 0
      if next != summary { summary = next }
    } else {
      unchangedPolls += 1
    }
    // A periodic status tick can overtake an action's refresh while git runs.
    // The newest status result still owes the branch a post-action PR lookup.
    updatePR(force: forcePRRefresh)
    forcePRRefresh = false
  }

  private func updatePR(force: Bool = false) {
    let branch = summary.flatMap { $0.detached ? nil : $0.branch }
    prPoller.update(repo: cwd, branch: branch, force: force) { self.pr = $0 }
  }

  func push() { run("push") { cwd in Git.push(cwd).map { _ in "Pushed" } } }
  /// Moves HEAD: go through `AppModel.pull`, which holds messages to agents meanwhile.
  func pull(done: @escaping (String) -> Void) { run("pull", { cwd in Git.pull(cwd).map { _ in "Pulled" } }, done: done) }
  func fetch() { run("fetch") { cwd in Git.fetch(cwd).map { "Fetched" } } }

  private func run(
    _ name: String, _ op: @escaping @Sendable (String) -> Result<String, GitError>, done: ((String) -> Void)? = nil
  ) {
    guard busy == nil, let cwd else { return }
    busy = name
    Task {
      let r = await Task.detached(priority: .userInitiated) { op(cwd) }.value
      busy = nil
      done?(cwd)
      guard self.cwd == cwd else { return }
      switch r {
      case .success(let text): message = Message(text: text, isError: false)
      case .failure(let e):
        // Status bar is one truncated line; shorten auth prompts and put full text in tooltip.
        message = GitRemoteFailure.refusedPrompt(e.message)
          ? Message(text: "Sign-in needed: run git fetch in a terminal", isError: true, detail: e.message)
          : Message(text: e.message, isError: true)
      }
      await refresh(cwd, force: true)
      await expireMessage()
    }
  }

  /// Displays an external status message in the status bar.
  func show(_ text: String, isError: Bool, detail: String? = nil) {
    message = Message(text: text, isError: isError, detail: detail)
    Task { await expireMessage() }
  }

  private func expireMessage() async {
    let shown = message
    // An error is something to act on, so it stays longer than a confirmation.
    try? await Task.sleep(for: .seconds(shown?.isError == true ? 15 : 6))
    if message == shown { message = nil }
  }
}
