import Foundation

/// Pure planning logic for thread deletion and worktree cleanup, shared by `AppModel` and tests.
public enum ThreadWorktreeCleanup {
  /// A worktree directory eligible for branch-keeping removal when its owning thread is deleted.
  public struct Target: Equatable, Sendable {
    public var thread: ThreadInfo
    public var worktreePath: String

    public init(thread: ThreadInfo, worktreePath: String) {
      self.thread = thread
      self.worktreePath = worktreePath
    }
  }

  /// Collect `root` and every descendant thread (active or archived) in post-order
  /// (deepest descendants first, `root` last), guarding against cycles.
  public static func deletionSubtree(root: ThreadInfo, allThreads: [ThreadInfo]) -> [ThreadInfo] {
    var byParent: [UUID: [ThreadInfo]] = [:]
    for thread in allThreads {
      if let pid = thread.parentThreadID {
        byParent[pid, default: []].append(thread)
      }
    }
    var visited: Set<UUID> = []
    var ordered: [ThreadInfo] = []

    func visit(_ thread: ThreadInfo) {
      guard visited.insert(thread.id).inserted else { return }
      let children = (byParent[thread.id] ?? []).sorted { $0.created < $1.created }
      for child in children {
        visit(child)
      }
      ordered.append(thread)
    }

    visit(root)
    return ordered
  }

  /// Determine which worktree checkouts can be safely removed (keeping their branches) when
  /// deleting `deleting` from `allThreads`.
  ///
  /// Both user threads and subagent threads use the same rules:
  /// - Returns `[]` when `removeWorktree` is `false` (e.g. `removeProject`).
  /// - Skips any checkout still used by a surviving thread (active or archived), including when
  ///   a surviving thread's `cwd` is a subdirectory inside the worktree.
  /// - Deduplicates by canonical path so each checkout is removed at most once.
  public static func worktreesToRemove(
    deleting: [ThreadInfo], allThreads: [ThreadInfo], removeWorktree: Bool
  ) -> [Target] {
    guard removeWorktree else { return [] }
    let deletingIDs = Set(deleting.map(\.id))
    let surviving = allThreads.filter { !deletingIDs.contains($0.id) }
    var seenCanonical: Set<String> = []
    var targets: [Target] = []

    for thread in deleting where thread.isWorktree {
      let wtPath = thread.effectiveWorktreePath
      let canonicalWT = Git.canonicalPath(wtPath)
      guard seenCanonical.insert(canonicalWT).inserted else { continue }
      let shared = surviving.contains { other in
        Git.path(other.cwd, isInside: wtPath)
          || (other.isWorktree && Git.canonicalPath(other.effectiveWorktreePath) == canonicalWT)
      }
      if !shared {
        targets.append(Target(thread: thread, worktreePath: wtPath))
      }
    }
    return targets
  }
}
