import Foundation

extension ThreadInfo {
  /// A receiving thread still owns the shared checkout if its working subdirectory moves.
  package var protectedCheckoutDirectories: [String] {
    if isWorktree, let worktreePath, worktreePath != cwd { return [cwd, worktreePath] }
    return [cwd]
  }

  /// The branch that is certain to outlive the worktree. A subagent's may be cleaned up with
  /// it (`Git.cleanUpSubagentBranch`); recreating the worktree makes it again.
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

  /// Why an agent can't start here, when the thread's folder is gone. The worktree wording
  /// only when the whole checkout is missing: a subagent can start in a subdirectory of one
  /// that is still there, and recreating would not bring that back.
  package var missingFolderMessage: String? {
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

/// Removing a worktree while its threads stay ("Remove Worktree", and archiving). One checkout
/// can serve several threads: handoffs share it, and a subagent that inherits its parent's
/// folder runs inside it.
public struct WorktreeRelease: Equatable, Sendable {
  /// The checkout's root.
  public let root: String
  /// Every thread whose folder is this checkout or inside it. Their agents and terminals
  /// stop before it goes, and each shows as having no worktree afterwards.
  public let users: [ThreadInfo]
  /// The thread whose branch the checkout holds: the one that recreates it.
  public var owner: ThreadInfo { users[0] }

  /// Nil when `thread` has no worktree of its own to remove, or when a project is opened on
  /// a folder inside it (the project would point at a missing folder).
  ///
  /// `resolve` follows symlinks, which reads the disk for every thread. Only wording may pass
  /// one that remembers its answers; whatever removes a checkout resolves afresh.
  public init?(
    thread: ThreadInfo, in all: [ThreadInfo], projects: [Project],
    resolve: (String) -> String = Git.canonicalPath
  ) {
    guard thread.isWorktree, !thread.isHidden else { return nil }
    let root = thread.effectiveWorktreePath
    let resolvedRoot = resolve(root)
    func inside(_ path: String) -> Bool { Self.path(resolve(path), isInside: resolvedRoot) }
    guard !projects.contains(where: { inside($0.path) }) else { return nil }
    self.root = root
    users = [thread] + all.filter { other in other.id != thread.id && Self.uses(other, inside: inside) }
  }

  /// Whether `other` works in the checkout at `root`: its folder is in it, or its own
  /// worktree is it or sits inside it. The second covers a thread whose `cwd` has moved
  /// elsewhere (a handoff, a nested worktree): removing `root` would still take its checkout.
  package static func uses(
    _ other: ThreadInfo, root: String, resolve: (String) -> String = Git.canonicalPath
  ) -> Bool {
    let root = resolve(root)
    return uses(other) { path(resolve($0), isInside: root) }
  }

  /// Any chat, archived ones too, that would lose its folder with `root`.
  package static func firstUser(
    of root: String, in all: [ThreadInfo], resolve: (String) -> String = Git.canonicalPath
  ) -> ThreadInfo? {
    all.first { uses($0, root: root, resolve: resolve) }
  }

  private static func uses(_ other: ThreadInfo, inside: (String) -> Bool) -> Bool {
    inside(other.cwd) || (other.isWorktree && inside(other.effectiveWorktreePath))
  }

  /// Both already resolved.
  private static func path(_ path: String, isInside root: String) -> Bool {
    path == root || path.hasPrefix(root + "/")
  }

  /// The checkouts archiving `root`'s subtree frees: each worktree in it that no thread
  /// still in the list uses. An archived thread elsewhere doesn't hold a checkout.
  public static func onArchive(
    of root: UUID, in all: [ThreadInfo], projects: [Project], resolve: (String) -> String = Git.canonicalPath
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

/// What the session host answers before the window removes a worktree whose threads stay
/// (`SessionHostClient.prepareWorktreeRemoval`).
public enum WorktreeRemovalPrep: Equatable, Sendable {
  /// Every listed thread's agent and setup has stopped, and no `finish_agent_worktree
  /// remove` of theirs is still running.
  case ready
  /// This thread is mid-turn (or has a prompt or spawn on its way); nothing was stopped.
  case busy(UUID)
  /// The host predates `SessionHostFeature.worktreeControl`, or couldn't be asked: the
  /// window stops the agents its own way and relies on `CheckoutProcesses` alone.
  case unsupported
}

/// A worktree the session host removed on an agent's request (`finish_agent_worktree
/// remove`), for the window to show the thread without its checkout at once rather than
/// on its next scan. Only sent to a window that lists `SessionHostFeature.worktreeControl`.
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
