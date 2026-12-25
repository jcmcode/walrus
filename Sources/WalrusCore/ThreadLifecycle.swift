import Foundation

extension ThreadInfo {
  /// A receiving thread still owns the shared checkout if its working subdirectory moves.
  package var protectedCheckoutDirectories: [String] {
    if isWorktree, let worktreePath, worktreePath != cwd { return [cwd, worktreePath] }
    return [cwd]
  }

  /// Subagent branches may be deleted with their checkout and recreated later.
  public var keptBranch: String? { isSubagent && isWorktree ? nil : branch }

  /// The branches of the threads above this one, nearest first: where a subagent's work lands.
  public func ancestorBranches(in threads: [ThreadInfo]) -> [String] {
    let byID = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var visited: Set<UUID> = [id]
    var branches: [String] = []
    var next = parentThreadID
    while let id = next, visited.insert(id).inserted, let ancestor = byID[id] {
      if let branch = ancestor.branch { branches.append(branch) }
      next = ancestor.parentThreadID
    }
    return branches
  }

  /// Offer recreation only for missing checkouts. It can't restore a missing subagent subdirectory.
  package var missingFolderMessage: String? {
    if isWorktree && Git.removalPending(effectiveWorktreePath) { return "Worktree removal in progress or interrupted." }
    guard !FileManager.default.fileExists(atPath: cwd) else { return nil }
    guard isWorktree, !FileManager.default.fileExists(atPath: effectiveWorktreePath) else {
      return "The folder \(cwd) no longer exists."
    }
    return "This thread's worktree is not on disk. Recreate it to continue"
      + (keptBranch.map { " (branch “\($0)” is kept)." } ?? ".")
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
    self.init(deletingThreads: [id], from: all, projects: projects)
  }

  /// Evaluate bulk deletions together so shared checkouts without survivors are removed exactly
  /// once.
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
    let protected = Set(retainedDirectories + currentDirectories).map(Git.checkoutKey)
    var seen: Set<String> = []
    return worktreeCandidates.filter { thread in
      let path = Git.checkoutKey(thread.effectiveWorktreePath)
      return seen.insert(path).inserted && !protected.contains { Git.containsCheckoutKey(path, $0) }
    }
  }
}

/// Handoffs and subagents can share a checkout even when their threads survive removal.
public struct WorktreeRelease: Equatable, Sendable {
  public let root: String
  /// Stop every affected agent and terminal before removal and mark their threads without a
  /// worktree.
  public let users: [ThreadInfo]
  /// The thread whose branch the checkout holds: the one that recreates it.
  public var owner: ThreadInfo { users[0] }

  /// Require an owned worktree containing no open project. Cache symlink resolution only for
  /// display. Resolve afresh before removal.
  public init?(
    thread: ThreadInfo, in all: [ThreadInfo], projects: [Project],
    resolve: (String) -> String = Git.checkoutKey
  ) {
    guard thread.isWorktree, !thread.isHidden else { return nil }
    let root = thread.effectiveWorktreePath
    let resolvedRoot = resolve(root)
    func inside(_ path: String) -> Bool { Git.containsCheckoutKey(resolvedRoot, resolve(path)) }
    guard !projects.contains(where: { inside($0.path) }) else { return nil }
    self.root = root
    users = [thread] + all.filter { other in other.id != thread.id && Self.uses(other, inside: inside) }
  }

  /// Check both cwd and owned worktree roots, including nested ones. A handoff can move cwd while
  /// leaving a checkout at risk.
  package static func uses(
    _ other: ThreadInfo, root: String, resolve: (String) -> String = Git.checkoutKey
  ) -> Bool {
    let root = resolve(root)
    return uses(other) { Git.containsCheckoutKey(root, resolve($0)) }
  }

  /// Any chat, archived ones too, that would lose its folder with `root`.
  package static func firstUser(
    of root: String, in all: [ThreadInfo], resolve: (String) -> String = Git.checkoutKey
  ) -> ThreadInfo? {
    all.first { uses($0, root: root, resolve: resolve) }
  }

  private static func uses(_ other: ThreadInfo, inside: (String) -> Bool) -> Bool {
    inside(other.cwd) || (other.isWorktree && inside(other.effectiveWorktreePath))
  }

  /// Only threads remaining in the list retain checkouts. Archived threads elsewhere don't count.
  public static func onArchive(
    of root: UUID, in all: [ThreadInfo], projects: [Project], resolve: (String) -> String = Git.checkoutKey
  ) -> [WorktreeRelease] {
    let subtree = ThreadInfo.subtree(rootedAt: root, in: all)
    let leaving = Set(subtree.map(\.id))
    var seen: Set<String> = []
    return subtree.compactMap { thread in
      guard let release = WorktreeRelease(thread: thread, in: all, projects: projects, resolve: resolve),
        seen.insert(resolve(release.root)).inserted,
        release.users.allSatisfy({ leaving.contains($0.id) || $0.archived })
      else { return nil }
      return release
    }
  }
}

public enum WorktreeRemovalPrep: Equatable, Sendable {
  /// Every listed thread's agent and setup has stopped, and no `finish_agent_worktree
  /// remove` of theirs is still running.
  case ready
  /// This thread is mid-turn (or has a prompt or spawn on its way); nothing was stopped.
  case busy(UUID)
  /// Without host worktreeControl the window stops agents and relies on CheckoutProcesses.
  case unsupported
}

/// Only windows advertising SessionHostFeature.worktreeControl can receive removal notices.
public struct WorktreeRemovedNotice: Codable, Equatable, Sendable {
  public var thread: ThreadInfo
  /// The checkout's root as it was removed.
  public var path: String
  /// Where its uncommitted work went, when there was any.
  public var savedBranch: String?

  public init(thread: ThreadInfo, path: String, savedBranch: String?) {
    self.thread = thread
    self.path = path
    self.savedBranch = savedBranch
  }
}
