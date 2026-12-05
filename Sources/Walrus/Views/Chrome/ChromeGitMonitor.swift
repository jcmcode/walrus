import Foundation
import Observation
import WalrusCore

/// Lightweight git state for the window chrome (activity rail, top bar, status bar):
/// polls `git status` for the selected thread's directory and the branch's PR via `gh`,
/// and runs the rail's quick push / pull / fetch actions. The DiffPanel keeps its own
/// richer model; this one only needs counts and sync state.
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

  /// Poll loop; run from `.task(id: cwd)` so it cancels when the selection changes.
  func watch(_ cwd: String?) async {
    guard !Task.isCancelled, Snapshots.requested == nil else { return }  // snapshots inject sample state
    if cwd != self.cwd {
      self.cwd = cwd
      summary = nil
      lastRaw = nil
      forcePRRefresh = false
      message = nil
      updatePR()
    }
    guard let cwd else { return }
    // Crossed panes don't need a git subprocess apiece during keyboard navigation.
    do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
    while !Task.isCancelled {
      await refresh(cwd)
      try? await Task.sleep(for: .seconds(4))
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
      if next != summary { summary = next }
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
