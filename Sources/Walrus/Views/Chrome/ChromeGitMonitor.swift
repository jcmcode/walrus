import Foundation
import Observation
import WalrusCore

/// Lets an open DiffPanel stand in for the chrome's own `git status` poll on the same
/// directory: the panel already runs a richer status every few seconds, so a second
/// subprocess for the same checkout only costs CPU.
@MainActor
enum GitStatusShare {
  /// Directory -> when an open DiffPanel last finished a status poll there.
  private static var polled: [String: Date] = [:]
  private static var panels: [String: Int] = [:]
  private static var listeners: [ObjectIdentifier: (String, GitSyncSummary) -> Void] = [:]

  static func panelAppeared(_ cwd: String) { panels[cwd, default: 0] += 1 }
  static func panelDisappeared(_ cwd: String) {
    let n = (panels[cwd] ?? 1) - 1
    panels[cwd] = n > 0 ? n : nil
    if n <= 0 { polled[cwd] = nil }
  }

  /// A panel finished polling `cwd`; `summary` is non-nil when the status changed.
  static func panelPolled(_ cwd: String, summary: GitSyncSummary?) {
    guard panels[cwd] != nil else { return }
    polled[cwd] = Date()
    if let summary { for listener in listeners.values { listener(cwd, summary) } }
  }

  /// True while a panel has polled `cwd` recently enough that the chrome can skip its own run.
  static func isCovered(_ cwd: String, within seconds: TimeInterval) -> Bool {
    guard panels[cwd] != nil, let at = polled[cwd] else { return false }
    return Date().timeIntervalSince(at) < seconds
  }

  static func listen(_ owner: AnyObject, _ body: @escaping (String, GitSyncSummary) -> Void) {
    listeners[ObjectIdentifier(owner)] = body
  }
}

/// Lightweight git state for the window chrome (activity rail, top bar, status bar):
/// polls `git status` for the selected thread's directory and the branch's PR via `gh`,
/// and runs the rail's quick push / pull / fetch actions. The DiffPanel keeps its own
/// richer model; this one only needs counts and sync state. Polling pauses while Walrus
/// is in the background and backs off while nothing changes.
@MainActor
@Observable
final class ChromeGitMonitor {
  struct Message: Equatable {
    var text: String
    var isError: Bool
    var at = Date()
  }

  private(set) var cwd: String?
  var summary: GitSyncSummary?
  var pr: PullRequest?
  /// "push" | "pull" | "fetch" while running.
  var busy: String?
  var message: Message?

  @ObservationIgnored private var lastRaw: String?
  @ObservationIgnored private var refreshGeneration = 0
  @ObservationIgnored private var forcePRRefresh = false
  private let prPoller = BranchPullRequestPoller(interval: 90)
  /// Consecutive polls that found the same status; stretches the interval.
  @ObservationIgnored private var unchangedPolls = 0

  init() {
    GitStatusShare.listen(self) { [weak self] cwd, summary in
      guard let self, self.cwd == cwd else { return }
      if summary != self.summary { self.summary = summary }
      // Our own next poll must re-derive the summary rather than keep the panel's.
      self.lastRaw = nil
      self.unchangedPolls = 0
    }
  }

  /// 4s while the tree is changing, easing to 10s after a minute of no change. A return
  /// to the foreground or a git action refreshes at once whatever the interval.
  nonisolated static func pollInterval(unchanged: Int) -> Duration {
    .seconds(min(4 + max(0, unchanged - 10), 10))
  }

  /// Poll loop; run from `.task(id: cwd)` so it cancels when the selection changes.
  func watch(_ cwd: String?) async {
    guard !Task.isCancelled, Snapshots.requested == nil else { return }  // snapshots inject sample state
    if cwd != self.cwd {
      self.cwd = cwd
      summary = nil
      lastRaw = nil
      unchangedPolls = 0
      forcePRRefresh = false
      message = nil
      updatePR()
    }
    guard let cwd else { return }
    // Crossed panes don't need a git subprocess apiece during keyboard navigation.
    do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
    while !Task.isCancelled {
      // An open DiffPanel on this checkout already polls it; reuse its result.
      if !GitStatusShare.isCovered(cwd, within: 10) { await refresh(cwd) }
      await AppActivity.shared.pause(Self.pollInterval(unchanged: unchangedPolls))
    }
  }

  /// Sample state for design snapshots.
  func preview(cwd: String, summary: GitSyncSummary?, pr: PullRequest?, message: Message? = nil) {
    self.cwd = cwd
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
  func pull() { run("pull") { cwd in Git.pull(cwd).map { _ in "Pulled" } } }
  func fetch() { run("fetch") { cwd in Git.fetch(cwd).map { "Fetched" } } }

  private func run(_ name: String, _ op: @escaping @Sendable (String) -> Result<String, GitError>) {
    guard busy == nil, let cwd else { return }
    busy = name
    Task {
      let r = await Task.detached(priority: .userInitiated) { op(cwd) }.value
      busy = nil
      guard self.cwd == cwd else { return }
      switch r {
      case .success(let text): message = Message(text: text, isError: false)
      case .failure(let e): message = Message(text: e.message, isError: true)
      }
      await refresh(cwd, force: true)
      let shown = message
      try? await Task.sleep(for: .seconds(6))
      if message == shown { message = nil }
    }
  }
}
