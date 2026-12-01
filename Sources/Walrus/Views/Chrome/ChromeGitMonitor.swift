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
  @ObservationIgnored private var prBranch: String?
  @ObservationIgnored private var prFetched = Date.distantPast

  /// Poll loop; run from `.task(id: cwd)` so it cancels when the selection changes.
  func watch(_ cwd: String?) async {
    guard Snapshots.requested == nil else { return }  // snapshots inject sample state
    if cwd != self.cwd {
      self.cwd = cwd
      summary = nil
      pr = nil
      lastRaw = nil
      prBranch = nil
    }
    guard let cwd else { return }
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

  func refresh(_ cwd: String) async {
    let raw = await Task.detached(priority: .utility) { Git.statusRaw(cwd) }.value
    guard self.cwd == cwd else { return }
    guard let raw else {
      summary = nil
      return
    }
    if raw != lastRaw {
      lastRaw = raw
      summary = GitSyncSummary(Git.parseStatus(raw))
    }
    fetchPRIfNeeded(cwd)
  }

  private func fetchPRIfNeeded(_ cwd: String) {
    guard let s = summary, !s.detached else { return }
    let branch = s.branch
    if branch == prBranch && Date().timeIntervalSince(prFetched) < 90 { return }
    prBranch = branch
    prFetched = Date()
    Task {
      let p = await Task.detached(priority: .utility) { GitHub.prForBranch(repo: cwd, branch: branch) }.value
      if self.cwd == cwd && self.summary?.branch == branch { self.pr = p }
    }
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
      switch r {
      case .success(let text): message = Message(text: text, isError: false)
      case .failure(let e): message = Message(text: e.message, isError: true)
      }
      lastRaw = nil
      prFetched = .distantPast
      await refresh(cwd)
      let shown = message
      try? await Task.sleep(for: .seconds(6))
      if message == shown { message = nil }
    }
  }
}
