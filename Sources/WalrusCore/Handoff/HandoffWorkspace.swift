import Foundation

/// Where a handed-off thread starts working.
///
/// Sharing keeps the source folder, dirty files included. A new worktree is a
/// checkout of that folder's HEAD on a fresh `handoff-` branch. `includeChanges`
/// also copies tracked and untracked files into that checkout (ignored files stay
/// behind) without touching the source index. `worktreePath` is only the linked
/// checkout that contains `cwd`. `rollback` discards a checkout this call created
/// and leaves an inherited folder alone.
public struct HandoffWorkspace: Sendable {
  public var cwd: String
  public var branch: String?
  public var isWorktree: Bool
  /// Linked checkout root when `cwd` lives in one, including when `cwd` is a
  /// subdirectory. Nil for the main checkout or a folder this handoff does not own.
  public var worktreePath: String?

  /// Set only for a worktree this prepare created.
  private var created: Git.NewWorktree?
  /// Receipt for claiming worktree setup; nil when sharing an existing checkout.
  package var freshWorktree: FreshWorktrees.Token? { created?.freshToken }
  /// The source HEAD a new worktree was cut from, for `ThreadInfo.worktreeBaseSHA`.
  public var worktreeBaseSHA: String? = nil

  /// `file` is what the new thread is about. A new worktree without it is no place to start: it
  /// may be ignored by Git, or new and left behind. Then nothing is kept and this throws.
  package static func prepare(
    source: ThreadInfo, newWorktree: Bool, root: String,
    includeChanges: Bool = false, managedCheckouts: [String] = [], file: String? = nil, skills: SkillStore? = nil
  ) throws -> HandoffWorkspace {
    try requireSourceDirectory(source.cwd)
    if !newWorktree { return share(source, managedCheckouts: managedCheckouts) }
    let branch = handoffBranch()
    switch Git.createSubagentWorktree(
      parentCWD: source.cwd, branch: branch, root: root,
      changes: includeChanges ? .all : .none, skills: skills)
    {
    case .success(let made):
      let space = HandoffWorkspace(
        cwd: made.cwd, branch: made.branch, isWorktree: true,
        worktreePath: made.worktreePath, created: made.newWorktree, worktreeBaseSHA: made.baseSHA)
      if let file, let top = Git.topLevel(source.cwd) {
        let from = Git.canonicalPath(top) + "/", file = Git.canonicalPath(file)
        if file.hasPrefix(from),
          !FileManager.default.fileExists(atPath: (made.worktreePath as NSString).appendingPathComponent(String(file.dropFirst(from.count))))
        {
          try space.rollback()
          let name = (file as NSString).lastPathComponent
          throw GitError(includeChanges
            ? "\(name) wouldn't be in a new worktree: Git ignores it. Start the task in this checkout instead."
            : "\(name) isn't committed, so it wouldn't be in a new worktree. Include uncommitted changes, or start in this checkout.")
        }
      }
      return space
    case .failure(let error):
      throw error
    }
  }

  /// Drop a worktree this prepare created, using git's pristine-checkout check.
  /// An inherited folder has nothing to undo.
  package func rollback(skills: SkillStore? = nil) throws {
    guard let created else { return }
    if case .failure(let error) = Git.discardUnusedWorktree(created, skills: skills) { throw error }
  }

  /// The files already on disk. The branch is the one checked out there.
  private static func share(_ source: ThreadInfo, managedCheckouts: [String]) -> HandoffWorkspace {
    let root = ownedCheckout(source, managedCheckouts: managedCheckouts)
    return HandoffWorkspace(
      cwd: source.cwd, branch: Git.currentBranch(source.cwd),
      isWorktree: root != nil, worktreePath: root, created: nil)
  }

  /// Linked root that contains this folder. A recorded path that does not contain
  /// `cwd`, the main checkout, and a bare subdirectory are not removable owners.
  private static func ownedCheckout(_ source: ThreadInfo, managedCheckouts: [String]) -> String? {
    guard source.isWorktree || !managedCheckouts.isEmpty, let root = linkedRoot(source.cwd) else { return nil }
    let canonical = Git.canonicalPath(root)
    if source.isWorktree, let recorded = source.worktreePath {
      return !recorded.isEmpty && Git.canonicalPath(recorded) == canonical ? root : nil
    }
    // An inherited session can sit in a checkout that another thread owns. Its handoff
    // becomes a co-owner only if this exact linked root is already Walrus-managed.
    return source.isWorktree || managedCheckouts.contains { Git.canonicalPath($0) == canonical } ? root : nil
  }

  private static func linkedRoot(_ path: String) -> String? {
    guard let top = Git.topLevel(path), let main = Git.mainWorktreePath(path),
      Git.canonicalPath(top) != Git.canonicalPath(main)
    else { return nil }
    return top
  }

  private static func requireSourceDirectory(_ path: String) throws {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
      throw GitError("The source folder is missing.")
    }
  }

  /// Unique ref so a handoff never reuses or replaces an existing branch.
  private static func handoffBranch() -> String {
    let id = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    return "handoff-" + String(id.prefix(12)).lowercased()
  }
}
