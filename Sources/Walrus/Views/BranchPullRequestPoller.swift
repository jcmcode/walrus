import Foundation
import WalrusCore

/// The chrome and inspector often show the same branch. Share their pending lookup
/// and its result so switching away and back doesn't keep spawning new gh processes.
@MainActor
final class BranchPullRequestPoller {
  private struct Branch: Hashable {
    var repo: String
    var name: String
  }

  private struct Snapshot {
    var pr: PullRequest?
    var fetched = Date()
  }

  private static var pending: [Branch: Task<Snapshot, Never>] = [:]
  private static var cache: [Branch: Snapshot] = [:]

  private let interval: TimeInterval
  private var current: Branch?
  private var delivered: Date?
  private var task: Task<Void, Never>?

  init(interval: TimeInterval) { self.interval = interval }

  func update(repo: String?, branch: String?, force: Bool = false, publish: @escaping (PullRequest?) -> Void) {
    let key = repo.flatMap { repo in branch.map { Branch(repo: repo, name: $0) } }
    let changed = current != key
    if changed {
      task?.cancel()
      task = nil
      current = key
      delivered = nil
    }
    guard let key else {
      if changed { publish(nil) }
      return
    }
    if !force, let cached = Self.cache[key], Date().timeIntervalSince(cached.fetched) < interval {
      if delivered != cached.fetched {
        delivered = cached.fetched
        publish(cached.pr)
      }
      return
    }
    if changed { publish(nil) }
    guard task == nil else { return }
    let lookup = Self.lookup(key)
    task = Task {
      let result = await lookup.value
      guard !Task.isCancelled else { return }
      delivered = result.fetched
      publish(result.pr)
      task = nil
    }
  }

  private static func lookup(_ key: Branch) -> Task<Snapshot, Never> {
    if let task = pending[key] { return task }
    let task = Task {
      let pr = await Task.detached(priority: .utility) {
        GitHub.prForBranch(repo: key.repo, branch: key.name)
      }.value
      let result = Snapshot(pr: pr)
      if cache[key] == nil, cache.count >= 64, let oldest = cache.min(by: { $0.value.fetched < $1.value.fetched }) {
        cache.removeValue(forKey: oldest.key)
      }
      cache[key] = result
      pending[key] = nil
      return result
    }
    pending[key] = task
    return task
  }
}
