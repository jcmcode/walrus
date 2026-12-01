import Foundation

extension ThreadInfo {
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
    retainedDirectories = all.filter { !deleted.contains($0.id) }.map(\.cwd) + projects.map(\.path)
    worktreeCandidates = threads.filter(\.isWorktree)
  }

  /// Check both the original survivors and directories opened while terminals were stopping.
  /// The subtree starts with its root, so a user thread sharing with a child keeps its branch.
  public func worktrees(protecting currentDirectories: [String] = []) -> [ThreadInfo] {
    guard !worktreeCandidates.isEmpty else { return [] }
    func canonical(_ path: String) -> String {
      URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
    }
    let protected = Set(retainedDirectories + currentDirectories).map(canonical)
    var seen: Set<String> = []
    return worktreeCandidates.filter { thread in
      let path = canonical(thread.effectiveWorktreePath)
      return seen.insert(path).inserted && !protected.contains { $0 == path || $0.hasPrefix(path + "/") }
    }
  }
}
