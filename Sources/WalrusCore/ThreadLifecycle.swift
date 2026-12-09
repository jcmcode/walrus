import Foundation

extension ThreadInfo {
  /// A receiving thread still owns the shared checkout if its working subdirectory moves.
  package var protectedCheckoutDirectories: [String] {
    if isWorktree, let worktreePath, worktreePath != cwd { return [cwd, worktreePath] }
    return [cwd]
  }

  /// Lifecycle operations follow persisted parent links, including children hidden in the sidebar.
  public static func subtree(rootedAt id: UUID, in threads: [ThreadInfo]) -> [ThreadInfo] {
    guard let root = threads.first(where: { $0.id == id }) else { return [] }
    let children = Dictionary(grouping: threads.filter { $0.projectID == root.projectID }, by: \.parentThreadID)
    var pending = [root]
    var visited: Set<UUID> = []
    var result: [ThreadInfo] = []
    while let thread = pending.popLast() {
      guard visited.insert(thread.id).inserted else { continue }
      result.append(thread)
      pending.append(contentsOf: children[thread.id] ?? [])
    }
    return result
  }
}

public struct ThreadDeletion: Sendable {
  public let threads: [ThreadInfo]
  private let worktreeCandidates: [ThreadInfo]
  private let retainedDirectories: [String]

  /// Forget every record belonging to the project, including orphans, while preserving its checkouts.
  public init(removingProject id: UUID, from all: [ThreadInfo]) {
    threads = all.filter { $0.projectID == id }
    worktreeCandidates = []
    retainedDirectories = []
  }

  public init(deletingThread id: UUID, from all: [ThreadInfo], projects: [Project]) {
    threads = ThreadInfo.subtree(rootedAt: id, in: all)
    let deleted = Set(threads.map(\.id))
    retainedDirectories = all.filter { !deleted.contains($0.id) }.flatMap(\.protectedCheckoutDirectories) + projects.map(\.path)
    worktreeCandidates = threads.filter(\.isWorktree)
  }

  /// Several roots at once (Delete All Archived). A checkout two of them share has no survivor
  /// to protect it, so it is cleaned up once rather than kept by whichever went first.
  public init(deletingThreads ids: [UUID], from all: [ThreadInfo], projects: [Project]) {
    var seen: Set<UUID> = []
    threads = ids.flatMap { ThreadInfo.subtree(rootedAt: $0, in: all) }.filter { seen.insert($0.id).inserted }
    retainedDirectories = all.filter { !seen.contains($0.id) }.flatMap(\.protectedCheckoutDirectories) + projects.map(\.path)
    worktreeCandidates = threads.filter(\.isWorktree)
  }

  /// Check both the original survivors and directories opened while terminals were stopping.
  /// The subtree starts with its root, so a user thread sharing with a child keeps its branch.
  public func worktrees(protecting currentDirectories: [String] = []) -> [ThreadInfo] {
    guard !worktreeCandidates.isEmpty else { return [] }
    let protected = Set(retainedDirectories + currentDirectories).map(Git.canonicalPath)
    var seen: Set<String> = []
    return worktreeCandidates.filter { thread in
      let path = Git.canonicalPath(thread.effectiveWorktreePath)
      return seen.insert(path).inserted && !protected.contains { $0 == path || $0.hasPrefix(path + "/") }
    }
  }
}
