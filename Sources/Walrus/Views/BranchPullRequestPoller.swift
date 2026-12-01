import Foundation
import WalrusCore

/// Both Git views poll status more often than PRs. A branch change must bypass the PR cooldown.
@MainActor
final class BranchPullRequestPoller {
  private let interval: TimeInterval
  private var repo: String?
  private var branch: String?
  private var fetched = Date.distantPast
  private var task: Task<Void, Never>?

  init(interval: TimeInterval) { self.interval = interval }

  func update(repo: String?, branch: String?, force: Bool = false, publish: @escaping (PullRequest?) -> Void) {
    if self.repo != repo || self.branch != branch {
      task?.cancel()
      self.repo = repo
      self.branch = branch
      fetched = .distantPast
      publish(nil)
    }
    guard let repo, let branch, force || Date().timeIntervalSince(fetched) >= interval else { return }
    fetched = Date()
    task?.cancel()
    task = Task {
      let pr = await Task.detached(priority: .utility) { GitHub.prForBranch(repo: repo, branch: branch) }.value
      guard !Task.isCancelled else { return }
      publish(pr)
    }
  }
}
