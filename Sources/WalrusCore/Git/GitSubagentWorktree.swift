import Darwin
import Foundation

/// How much of the parent checkout's uncommitted work to carry into a new subagent worktree.
public enum WorktreeChangesMode: String, Sendable, CaseIterable {
  /// Start strictly from the resolved base commit with no uncommitted changes carried over.
  case none
  /// Carry staged and unstaged edits to tracked files (excluding untracked and ignored files).
  case tracked
  /// Carry tracked edits plus untracked non-ignored files (excluding ignored files).
  case all
}

/// Metadata returned when creating a git worktree for a subagent.
public struct SubagentWorktreeResult: Equatable, Sendable {
  /// Root directory of the created git worktree.
  public var worktreePath: String
  /// Working directory for the child (either `worktreePath` or the matching subdirectory).
  public var cwd: String
  /// Branch checked out in the new worktree.
  public var branch: String
  /// Resolved commit SHA the branch started from.
  public var baseSHA: String
  /// Commit SHA marking the child's starting baseline (equals `baseSHA` unless changes were carried).
  public var baselineSHA: String
  /// True when parent's uncommitted changes were captured into the baseline commit.
  public var changesCarried: Bool

  public init(
    worktreePath: String, cwd: String, branch: String, baseSHA: String,
    baselineSHA: String, changesCarried: Bool
  ) {
    self.worktreePath = worktreePath
    self.cwd = cwd
    self.branch = branch
    self.baseSHA = baseSHA
    self.baselineSHA = baselineSHA
    self.changesCarried = changesCarried
  }
}

extension Git {
  private static func sg(_ cwd: String, _ args: [String], timeout: TimeInterval = 30) -> Shell.Result {
    Shell.run(["git", "-c", "core.quotepath=off", "-C", cwd] + args, timeout: timeout)
  }

  private static func sgFail(_ r: Shell.Result) -> GitError {
    let e = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    let o = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return GitError(e.isEmpty ? (o.isEmpty ? "git failed (exit \(r.status))" : o) : e)
  }

  /// Symlink-free canonical path, resolving the longest existing ancestor so even removed
  /// directories under `/var` or `/tmp` compare consistently with git's `/private/...` paths.
  public static func canonicalPath(_ path: String) -> String {
    let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
    if let resolved = resolveExistingRealPath(standardized) { return resolved }
    var url = URL(fileURLWithPath: standardized)
    var tail: [String] = []
    while url.path != "/" {
      let parent = url.deletingLastPathComponent()
      tail.append(url.lastPathComponent)
      url = parent
      if let resolved = resolveExistingRealPath(url.path) {
        var out = URL(fileURLWithPath: resolved)
        for comp in tail.reversed() { out.appendPathComponent(comp) }
        return out.standardizedFileURL.path
      }
    }
    return standardized
  }

  private static func resolveExistingRealPath(_ path: String) -> String? {
    guard let p = realpath(path, nil) else { return nil }
    defer { free(p) }
    return String(cString: p)
  }

  /// True when `path` equals `directory` or is nested inside it (symlink-safe).
  public static func path(_ path: String, isInside directory: String) -> Bool {
    let p = canonicalPath(path)
    let d = canonicalPath(directory)
    return p == d || p.hasPrefix(d + "/")
  }

  /// Resolve `ref` to a full 40-char commit SHA inside `cwd`, or nil if invalid.
  public static func resolveCommit(_ cwd: String, ref: String = "HEAD") -> String? {
    let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else { return nil }
    let r = sg(cwd, ["rev-parse", "--verify", "--quiet", "\(trimmed)^{commit}"])
    let sha = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return r.ok && !sha.isEmpty ? sha : nil
  }

  /// Create a linked git worktree for a subagent starting from `base` (default: parent's HEAD),
  /// mapping the child's `cwd` to the matching repo-relative subdirectory when present, and
  /// optionally carrying the parent's uncommitted work into a clean baseline commit without
  /// modifying the parent's index or working files.
  public static func createSubagentWorktree(
    parentCWD: String, branch: String, root: String,
    base: String? = nil, changes: WorktreeChangesMode = .none
  ) -> Result<SubagentWorktreeResult, GitError> {
    // 1. Validate repo & base ref BEFORE creating any directories on disk.
    guard let parentTopLevel = topLevel(parentCWD) else {
      return .failure(GitError("'\(parentCWD)' is not inside a git repository"))
    }
    let baseRef = base?.trimmingCharacters(in: .whitespacesAndNewlines)
    let effectiveBase = (baseRef?.isEmpty == false) ? baseRef! : "HEAD"
    guard !effectiveBase.hasPrefix("-") else {
      return .failure(GitError("Invalid base ref '\(effectiveBase)'"))
    }
    guard let baseSHA = resolveCommit(parentTopLevel, ref: effectiveBase) else {
      return .failure(GitError("Cannot resolve base '\(effectiveBase)' to a commit"))
    }
    let parentHeadSHA = resolveCommit(parentTopLevel, ref: "HEAD")
    if changes != .none && parentHeadSHA == nil {
      return .failure(
        GitError("Cannot carry uncommitted changes: parent repository has no commits yet"))
    }

    // 2. Compute parent's subdirectory relative to its worktree root.
    let realParentCWD = canonicalPath(parentCWD)
    let realParentTop = canonicalPath(parentTopLevel)
    let relSubdir: String?
    if realParentCWD.hasPrefix(realParentTop + "/") {
      relSubdir = String(realParentCWD.dropFirst(realParentTop.count + 1))
    } else {
      relSubdir = nil
    }

    // 3. Place the new worktree beside the primary checkout so nested worktrees don't nest `.worktrees`.
    let containerRepo = mainWorktreePath(parentTopLevel) ?? parentTopLevel
    let safe = branch.replacingOccurrences(of: "/", with: "__")
    let baseDir: String
    if root == "sibling" || root.isEmpty {
      baseDir = containerRepo + ".worktrees"
    } else {
      baseDir = Paths.expand(root) + "/" + URL(fileURLWithPath: containerRepo).lastPathComponent
    }
    let wtPath = baseDir + "/" + safe
    let baseDirExisted = FileManager.default.fileExists(atPath: baseDir)
    do {
      try FileManager.default.createDirectory(atPath: baseDir, withIntermediateDirectories: true)
    } catch {
      return .failure(GitError("Failed to create worktree directory '\(baseDir)': \(error.localizedDescription)"))
    }

    let addResult = sg(parentTopLevel, ["worktree", "add", "-b", branch, wtPath, baseSHA], timeout: 60)
    guard addResult.ok else {
      if !baseDirExisted { _ = rmdir(baseDir) }
      return .failure(sgFail(addResult))
    }

    // 4. Carry parent's uncommitted work into a clean baseline commit when requested.
    var baselineSHA = baseSHA
    var changesCarried = false
    if changes != .none, let parentHeadSHA {
      switch carryParentChanges(
        parentTopLevel: parentTopLevel, parentHeadSHA: parentHeadSHA,
        wtPath: wtPath, baseSHA: baseSHA, mode: changes)
      {
      case .success(let carried?):
        baselineSHA = carried
        changesCarried = true
      case .success(nil):
        break
      case .failure(let err):
        _ = removeWorktree(repo: parentTopLevel, path: wtPath, force: true)
        _ = sg(parentTopLevel, ["branch", "-D", branch])
        if !baseDirExisted { _ = rmdir(baseDir) }
        return .failure(err)
      }
    }

    // 5. Map child cwd to the matching subdirectory if it exists in the new worktree.
    var childCWD = wtPath
    if let relSubdir, !relSubdir.isEmpty {
      let candidate = (wtPath as NSString).appendingPathComponent(relSubdir)
      var isDir: ObjCBool = false
      if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue {
        childCWD = candidate
      }
    }

    return .success(
      SubagentWorktreeResult(
        worktreePath: wtPath, cwd: childCWD, branch: branch,
        baseSHA: baseSHA, baselineSHA: baselineSHA, changesCarried: changesCarried))
  }

  /// Snapshot parent's working tree in a throwaway index (never mutating parent's real index or
  /// files) and commit any delta as a baseline commit on the child worktree's branch.
  private static func carryParentChanges(
    parentTopLevel: String, parentHeadSHA: String, wtPath: String, baseSHA: String,
    mode: WorktreeChangesMode
  ) -> Result<String?, GitError> {
    let tmpIndex = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-carry-index-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: tmpIndex) }

    func gi(_ args: [String]) -> Shell.Result {
      Shell.run(
        ["env", "GIT_INDEX_FILE=\(tmpIndex)", "git", "-c", "core.quotepath=off", "-C", parentTopLevel]
          + args,
        timeout: 60)
    }

    // Seed the throwaway index from the parent's real index when present so already-staged
    // new files are preserved under `tracked`; fall back to HEAD's tree otherwise.
    let indexPathR = sg(parentTopLevel, ["rev-parse", "--git-path", "index"])
    let rawIndex = indexPathR.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    let realIndexPath: String? = {
      guard indexPathR.ok, !rawIndex.isEmpty else { return nil }
      if rawIndex.hasPrefix("/") { return rawIndex }
      return (parentTopLevel as NSString).appendingPathComponent(rawIndex)
    }()
    if let realIndexPath, FileManager.default.fileExists(atPath: realIndexPath) {
      do {
        try FileManager.default.copyItem(atPath: realIndexPath, toPath: tmpIndex)
      } catch {
        let rt = gi(["read-tree", parentHeadSHA])
        guard rt.ok else { return .failure(sgFail(rt)) }
      }
    } else {
      let rt = gi(["read-tree", parentHeadSHA])
      guard rt.ok else { return .failure(sgFail(rt)) }
    }

    let addFlag = (mode == .all) ? "-A" : "-u"
    let addR = gi(["add", addFlag])
    guard addR.ok else { return .failure(sgFail(addR)) }

    let treeR = gi(["write-tree"])
    let snapshotTree = treeR.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard treeR.ok, !snapshotTree.isEmpty else { return .failure(sgFail(treeR)) }

    let headTreeR = sg(parentTopLevel, ["rev-parse", "--verify", "--quiet", "\(parentHeadSHA)^{tree}"])
    let parentHeadTree = headTreeR.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    if headTreeR.ok && snapshotTree == parentHeadTree {
      return .success(nil)
    }

    let message = "Walrus subagent baseline (carried \(mode.rawValue) changes from parent)"
    if baseSHA == parentHeadSHA {
      switch commitTreeWithFallbackIdentity(
        repo: wtPath, tree: snapshotTree, parent: baseSHA, message: message)
      {
      case .failure(let e):
        return .failure(e)
      case .success(let commit):
        let resetR = sg(wtPath, ["reset", "--hard", "-q", commit], timeout: 60)
        guard resetR.ok else { return .failure(sgFail(resetR)) }
        return .success(commit)
      }
    }

    // Different base commit: compute a binary patch from parent HEAD to the snapshot tree and
    // apply it onto the child worktree checked out at `baseSHA`.
    let diffR = sg(parentTopLevel, ["diff", "--binary", parentHeadSHA, snapshotTree], timeout: 60)
    guard diffR.ok else { return .failure(sgFail(diffR)) }
    guard !diffR.stdout.isEmpty else { return .success(nil) }

    let gitExe = Shell.which("git") ?? "/usr/bin/git"
    let applyR = Shell.runWithInput(
      gitExe, ["-c", "core.quotepath=off", "-C", wtPath, "apply", "--index"],
      input: diffR.stdout, cwd: wtPath, timeout: 60)
    guard applyR.ok else {
      return .failure(
        GitError(
          "Failed to apply parent's \(mode.rawValue) changes onto base '\(baseSHA.prefix(8))': \(sgFail(applyR).message)"
        ))
    }

    let appliedTreeR = sg(wtPath, ["write-tree"])
    let appliedTree = appliedTreeR.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard appliedTreeR.ok, !appliedTree.isEmpty else { return .failure(sgFail(appliedTreeR)) }

    switch commitTreeWithFallbackIdentity(
      repo: wtPath, tree: appliedTree, parent: baseSHA, message: message)
    {
    case .failure(let e):
      return .failure(e)
    case .success(let commit):
      let resetR = sg(wtPath, ["reset", "--hard", "-q", commit], timeout: 60)
      guard resetR.ok else { return .failure(sgFail(resetR)) }
      return .success(commit)
    }
  }

  /// Run `commit-tree` (bypassing user hooks/signing) with a fallback identity only when
  /// `user.name` or `user.email` is not configured in git.
  private static func commitTreeWithFallbackIdentity(
    repo: String, tree: String, parent: String, message: String
  ) -> Result<String, GitError> {
    var args: [String] = []
    if !sg(repo, ["config", "user.name"]).ok {
      args += ["-c", "user.name=Walrus"]
    }
    if !sg(repo, ["config", "user.email"]).ok {
      args += ["-c", "user.email=walrus@local"]
    }
    args += ["commit-tree", tree, "-p", parent, "-m", message]
    let r = sg(repo, args)
    let sha = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard r.ok, !sha.isEmpty else { return .failure(sgFail(r)) }
    return .success(sha)
  }
}
