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
  /// Primary checkout the worktree is registered with.
  package var repo = ""

  /// Handle for `Git.discardUnusedWorktree` if the spawn is abandoned: the checkout
  /// is pristine at the baseline, which is where its branch now points.
  package var newWorktree: Git.NewWorktree {
    Git.NewWorktree(repo: repo, path: worktreePath, branch: branch, head: baselineSHA)
  }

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
    // 2. Compute parent's subdirectory relative to its worktree root.
    let realParentCWD = canonicalPath(parentCWD)
    let realParentTop = canonicalPath(parentTopLevel)
    let relSubdir: String?
    if realParentCWD.hasPrefix(realParentTop + "/") {
      relSubdir = String(realParentCWD.dropFirst(realParentTop.count + 1))
    } else {
      relSubdir = nil
    }

    // Resolve the starting tree before creating the checkout. A custom worktree root
    // may be inside the source tree. Post-checkout hooks must see the final files once.
    var baselineSHA = baseSHA
    if changes != .none {
      guard let parentHeadSHA = effectiveBase == "HEAD" ? baseSHA : resolveCommit(parentTopLevel) else {
        return .failure(GitError("Cannot carry uncommitted changes: source repository has no commits yet"))
      }
      switch carryParentChanges(
        parentTopLevel: parentTopLevel, parentHeadSHA: parentHeadSHA, baseSHA: baseSHA, mode: changes)
      {
      case .success(let snapshot): baselineSHA = snapshot ?? baseSHA
      case .failure(let error): return .failure(error)
      }
      guard resolveCommit(parentTopLevel) == parentHeadSHA else {
        return .failure(GitError("The source HEAD changed while copying uncommitted work. Retry the checkout."))
      }
    }
    let created: Git.NewWorktree
    switch addWorktree(from: parentTopLevel, newBranch: branch, root: root, at: baselineSHA) {
    case .success(let wt): created = wt
    case .failure(let err): return .failure(err)
    }
    let wtPath = created.path

    // Map the source subdirectory to the corresponding directory in the new checkout.
    var childCWD = wtPath
    if let relSubdir, !relSubdir.isEmpty {
      let candidate = (wtPath as NSString).appendingPathComponent(relSubdir)
      var isDir: ObjCBool = false
      // A local directory may be a symlink in the commit we just checked out.
      if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue,
        path(candidate, isInside: wtPath) {
        childCWD = candidate
      }
    }

    var result = SubagentWorktreeResult(
      worktreePath: wtPath, cwd: childCWD, branch: branch,
      baseSHA: baseSHA, baselineSHA: baselineSHA, changesCarried: baselineSHA != baseSHA)
    result.repo = created.repo
    return .success(result)
  }

  /// Snapshot parent's working tree in a throwaway index (never mutating parent's real index or
  /// files) and commit any delta as a baseline commit on the child worktree's branch.
  private static func carryParentChanges(
    parentTopLevel: String, parentHeadSHA: String, baseSHA: String,
    mode: WorktreeChangesMode
  ) -> Result<String?, GitError> {
    let tmpIndex = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-carry-index-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: tmpIndex) }

    // Same neutralised config as `workingTreeForRemoval`: with `core.ignoreStat` (or a
    // stale fsmonitor) `add` could silently skip edits, and hooks must not run.
    let indexGit = ["GIT_INDEX_FILE=\(tmpIndex)", "git", "-c", "core.quotepath=true",
                    "-c", "core.fsmonitor=false", "-c", "core.ignoreStat=false", "-c", "core.splitIndex=false",
                    "-c", "core.hooksPath=/dev/null", "-C", parentTopLevel]
    func gi(_ args: [String]) -> Shell.Result {
      Shell.run(["env"] + indexGit + args, timeout: 60)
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
        return .failure(GitError("Couldn't copy the source index: \(error.localizedDescription)"))
      }
      // core.ignoreStat=false applies to new entries. The copied index can still
      // have old assume-unchanged flags that hide real edits from git add.
      let flagged = gi(["ls-files", "-v"])
      guard flagged.ok else { return .failure(sgFail(flagged)) }
      let assumed = flagged.stdout.split(separator: "\n").filter { $0.first?.isLowercase == true }
        .map { $0.dropFirst(2) }
      if !assumed.isEmpty {
        let clear = Shell.runWithInput("/usr/bin/env", indexGit + ["update-index", "--no-assume-unchanged", "--stdin"],
          input: assumed.joined(separator: "\n") + "\n", cwd: parentTopLevel, timeout: 60)
        guard clear.ok else { return .failure(sgFail(clear)) }
      }
    } else {
      let rt = gi(["read-tree", parentHeadSHA])
      guard rt.ok else { return .failure(sgFail(rt)) }
    }

    let addFlag = (mode == .all) ? "-A" : "-u"
    var addArgs = ["add", addFlag, "--", "."]
    if mode == .all {
      // Earlier handoffs may already live below a custom root in this checkout.
      // Git would stage each nested checkout as a gitlink with no corresponding submodule.
      let parent = canonicalPath(parentTopLevel)
      let prefix = parent + "/"
      for tree in worktrees(parentTopLevel) {
        let path = canonicalPath(tree.path)
        if path.hasPrefix(prefix) {
          addArgs.append(":(top,exclude,literal)" + path.dropFirst(prefix.count))
        }
      }
    }
    let addR = gi(addArgs)
    guard addR.ok else { return .failure(sgFail(addR)) }

    let treeR = gi(["write-tree"])
    let snapshotTree = treeR.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard treeR.ok, !snapshotTree.isEmpty else { return .failure(sgFail(treeR)) }

    let headTreeR = sg(parentTopLevel, ["rev-parse", "--verify", "--quiet", "\(parentHeadSHA)^{tree}"])
    let parentHeadTree = headTreeR.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    if headTreeR.ok && snapshotTree == parentHeadTree {
      return .success(nil)
    }

    let message = "Walrus worktree baseline (carried \(mode.rawValue) changes from source)"
    if baseSHA == parentHeadSHA {
      return commitTreeWithFallbackIdentity(
        repo: parentTopLevel, tree: snapshotTree, parent: baseSHA, message: message).map(Optional.some)
    }

    // Different base commit: three-way merge the parent's edits (parent HEAD → snapshot)
    // onto `base` entirely in the object database. Unlike a text patch this is byte-exact
    // (no UTF-8 round trip) and ignores diff config (noprefix, external diff, textconv).
    let snapshotCommit: String
    switch commitTreeWithFallbackIdentity(
      repo: parentTopLevel, tree: snapshotTree, parent: parentHeadSHA, message: message)
    {
    case .failure(let e): return .failure(e)
    case .success(let c): snapshotCommit = c
    }
    let mergeR = sg(
      parentTopLevel,
      ["merge-tree", "--write-tree", "--no-messages", "--merge-base=\(parentHeadSHA)", baseSHA, snapshotCommit],
      timeout: 60)
    let mergedTree = mergeR.stdout.split(separator: "\n").first.map(String.init) ?? ""
    guard mergeR.ok, !mergedTree.isEmpty else {
      let why = mergeR.status == 1 ? "they conflict with that commit" : sgFail(mergeR).message
      return .failure(
        GitError("Failed to carry parent's \(mode.rawValue) changes onto base '\(baseSHA.prefix(8))': \(why)"))
    }
    return commitTreeWithFallbackIdentity(
      repo: parentTopLevel, tree: mergedTree, parent: baseSHA, message: message).map(Optional.some)
  }

  /// Run `commit-tree` (bypassing user hooks/signing) with a fallback identity only when
  /// `user.name` or `user.email` is not configured in git.
  private static func commitTreeWithFallbackIdentity(
    repo: String, tree: String, parent: String, message: String
  ) -> Result<String, GitError> {
    var args: [String] = ["-c", "commit.gpgsign=false"]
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

// MARK: - Subagent worktree inspection & merge

public struct WorktreeCommit: Equatable, Sendable {
  public var sha: String
  public var fullSHA: String
  public var subject: String

  public init(sha: String, fullSHA: String, subject: String) {
    self.sha = sha
    self.fullSHA = fullSHA
    self.subject = subject
  }
}

public struct WorktreeChangedFile: Equatable, Sendable {
  public var status: String
  public var path: String
  public var origPath: String?

  public init(status: String, path: String, origPath: String? = nil) {
    self.status = status
    self.path = path
    self.origPath = origPath
  }
}

public struct WorktreeInspection: Equatable, Sendable {
  public var worktreePath: String
  public var worktreeExists: Bool
  public var branch: String?
  public var baseSHA: String?
  public var baselineSHA: String?
  public var headSHA: String?
  public var commits: [WorktreeCommit]
  public var changedFiles: [WorktreeChangedFile]
  public var diffStat: String
  public var uncommitted: [GitFileChange]

  public var isDirty: Bool { !uncommitted.isEmpty }
  public var hasChanges: Bool { !commits.isEmpty || isDirty }
}

public enum WorktreeMergeOutcome: Equatable, Sendable {
  case merged(
    parentPath: String, parentBranch: String, childBranch: String,
    mergeSHA: String, commitsMerged: Int, summary: String)
  case alreadyUpToDate(parentPath: String, parentBranch: String, childBranch: String)
  case conflict(
    parentPath: String, parentBranch: String, childBranch: String,
    conflictedFiles: [String], summary: String, aborted: Bool)
}

extension Git {
  /// Inspect a subagent worktree: commits and changed files since `baselineSHA`, plus any
  /// uncommitted edits currently in the checkout. Still inspects the branch via `parentCWD`
  /// if the worktree directory was already removed.
  public static func inspectWorktree(
    worktreePath: String, branch: String?, baseSHA: String?, baselineSHA: String?,
    parentCWD: String
  ) -> Result<WorktreeInspection, GitError> {
    let wtExists =
      FileManager.default.fileExists(atPath: worktreePath) && topLevel(worktreePath) != nil
    let repo: String
    if wtExists {
      repo = worktreePath
    } else if let parentTop = topLevel(parentCWD) {
      repo = parentTop
    } else {
      return .failure(GitError("Cannot locate git repository to inspect worktree '\(worktreePath)'."))
    }

    let effectiveBranch = wtExists ? (currentBranch(worktreePath) ?? branch) : branch
    let headRef: String? = wtExists ? "HEAD" : effectiveBranch.map { "refs/heads/\($0)" }
    let headSHA = headRef.flatMap { resolveCommit(repo, ref: $0) }

    // Resolve baseline: stored baseline → stored base → merge-base with parent HEAD (legacy).
    var effectiveBaseline: String? = nil
    if let b = baselineSHA, let resolved = resolveCommit(repo, ref: b) {
      effectiveBaseline = resolved
    } else if let b = baseSHA, let resolved = resolveCommit(repo, ref: b) {
      effectiveBaseline = resolved
    } else if let headSHA, let parentTop = topLevel(parentCWD),
      let parentHead = resolveCommit(parentTop, ref: "HEAD")
    {
      let mb = sg(repo, ["merge-base", parentHead, headSHA])
      let mbSHA = mb.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      if mb.ok && !mbSHA.isEmpty { effectiveBaseline = mbSHA }
    }

    var commits: [WorktreeCommit] = []
    var committedFiles: [WorktreeChangedFile] = []
    var diffStat = ""
    if let effectiveBaseline, let headSHA {
      let range = "\(effectiveBaseline)..\(headSHA)"
      let logR = sg(repo, ["log", "--format=%h%x1f%H%x1f%s", range])
      if logR.ok {
        for line in logR.stdout.split(separator: "\n", omittingEmptySubsequences: true) {
          let parts = line.split(separator: "\u{1F}", maxSplits: 2, omittingEmptySubsequences: false)
          if parts.count == 3 {
            commits.append(
              WorktreeCommit(
                sha: String(parts[0]), fullSHA: String(parts[1]), subject: String(parts[2])))
          }
        }
      }
      if !commits.isEmpty {
        let diffR = sg(repo, ["diff", "--name-status", "-z", "-M", range])
        if diffR.ok {
          committedFiles = parseNameStatusZ(diffR.stdout)
        }
        let statR = sg(repo, ["diff", "--stat", range])
        if statR.ok {
          diffStat = statR.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
      }
    }

    let uncommitted = wtExists ? changedFiles(worktreePath) : []
    return .success(
      WorktreeInspection(
        worktreePath: worktreePath, worktreeExists: wtExists, branch: effectiveBranch,
        baseSHA: baseSHA, baselineSHA: effectiveBaseline, headSHA: headSHA,
        commits: commits, changedFiles: committedFiles, diffStat: diffStat,
        uncommitted: uncommitted))
  }

  /// Parse `git diff --name-status -z -M` output.
  static func parseNameStatusZ(_ raw: String) -> [WorktreeChangedFile] {
    let tokens = raw.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
    var out: [WorktreeChangedFile] = []
    var i = 0
    while i < tokens.count {
      let status = tokens[i]
      i += 1
      guard !status.isEmpty else { continue }
      let code = status.first
      if code == "R" || code == "C" {
        guard i + 1 < tokens.count else { break }
        let orig = tokens[i]
        let path = tokens[i + 1]
        i += 2
        out.append(WorktreeChangedFile(status: String(code!), path: path, origPath: orig))
      } else {
        guard i < tokens.count else { break }
        let path = tokens[i]
        i += 1
        out.append(WorktreeChangedFile(status: status, path: path))
      }
    }
    return out
  }

  /// Merge a child subagent's branch into the parent's own checkout (which may itself be a
  /// linked worktree). Refuses when the child has uncommitted edits, when the parent checkout
  /// is dirty or on a detached HEAD, or when a merge is already in progress. On merge conflict,
  /// collects the conflicted file list and aborts the merge so the parent checkout stays clean
  /// and recoverable.
  public static func mergeWorktreeBranch(
    intoParentCWD parentCWD: String, branch: String, childWorktreePath: String, subagentID: String
  ) -> Result<WorktreeMergeOutcome, GitError> {
    guard let parentRoot = topLevel(parentCWD) else {
      return .failure(GitError("Parent working directory '\(parentCWD)' is not inside a git repository."))
    }
    guard let parentBranch = currentBranch(parentRoot) else {
      return .failure(
        GitError("Parent checkout is on a detached HEAD; check out a branch before merging."))
    }

    if FileManager.default.fileExists(atPath: childWorktreePath),
      topLevel(childWorktreePath) != nil
    {
      if let pMain = mainWorktreePath(parentRoot), let cMain = mainWorktreePath(childWorktreePath),
        canonicalPath(pMain) != canonicalPath(cMain)
      {
        return .failure(GitError("Subagent worktree belongs to a different git repository than the parent."))
      }
      let childDirty = changedFiles(childWorktreePath)
      if !childDirty.isEmpty {
        let uniquePaths = Array(Set(childDirty.map(\.path))).sorted()
        let sample = uniquePaths.prefix(5).joined(separator: ", ")
        let more = uniquePaths.count > 5 ? " (+\(uniquePaths.count - 5) more)" : ""
        return .failure(
          GitError(
            "Subagent worktree has \(uniquePaths.count) uncommitted change(s): \(sample)\(more). "
              + "Ask the subagent to commit its changes via send_to_agent(subagent_id: \"\(subagentID)\", ...) before merging."
          ))
      }
    }

    guard resolveCommit(parentRoot, ref: "refs/heads/\(branch)") != nil else {
      return .failure(GitError("Subagent branch '\(branch)' does not exist in this repository."))
    }
    // Same list `workingTreeForRemoval` refuses on: a clean tree mid cherry-pick, revert
    // or rebase would otherwise get a merge commit in the middle of that operation.
    let operations = [
      "MERGE_HEAD", "rebase-merge", "rebase-apply", "sequencer", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_START",
    ]
    for op in operations {
      let pathR = sg(parentRoot, ["rev-parse", "--path-format=absolute", "--git-path", op])
      let path = pathR.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      if pathR.ok, !path.isEmpty, FileManager.default.fileExists(atPath: path) {
        return .failure(
          GitError("Parent checkout has an unfinished git operation (\(op)); finish or abort it first."))
      }
    }
    let parentDirty = changedFiles(parentRoot)
    if !parentDirty.isEmpty {
      let uniquePaths = Array(Set(parentDirty.map(\.path))).sorted()
      let sample = uniquePaths.prefix(5).joined(separator: ", ")
      let more = uniquePaths.count > 5 ? " (+\(uniquePaths.count - 5) more)" : ""
      return .failure(
        GitError(
          "Parent checkout ('\(parentBranch)') has \(uniquePaths.count) uncommitted change(s): \(sample)\(more). "
            + "Commit or stash them before merging."))
    }

    let ahead = commitsAhead(parentRoot, base: "HEAD", branch: "refs/heads/\(branch)")
    if ahead == 0 {
      return .success(
        .alreadyUpToDate(parentPath: parentRoot, parentBranch: parentBranch, childBranch: branch))
    }

    // Dry run in the object database first: a conflicting merge is refused without the
    // parent checkout ever holding conflict markers that other agents working there
    // could see, or that `merge --abort` would reset over their concurrent edits.
    let dryRun = sg(
      parentRoot, ["merge-tree", "--write-tree", "--name-only", "--no-messages", "HEAD", "refs/heads/\(branch)"],
      timeout: 120)
    if dryRun.status == 1 {
      let conflicted = dryRun.stdout.split(separator: "\n", omittingEmptySubsequences: true)
        .dropFirst().map(String.init)
      return .success(
        .conflict(
          parentPath: parentRoot, parentBranch: parentBranch, childBranch: branch,
          conflictedFiles: conflicted, summary: "Merge would conflict; the parent checkout was not changed.",
          aborted: true))
    }
    // `refs/heads/` so a same-named tag can't be merged instead.
    let r = sg(parentRoot, ["merge", "--no-ff", "--no-edit", "refs/heads/\(branch)"], timeout: 120)
    let outSummary = (r.stderr + r.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
    if r.ok {
      let mergeSHA = resolveCommit(parentRoot, ref: "HEAD") ?? ""
      return .success(
        .merged(
          parentPath: parentRoot, parentBranch: parentBranch, childBranch: branch,
          mergeSHA: mergeSHA, commitsMerged: ahead, summary: outSummary))
    }

    let unmergedR = sg(parentRoot, ["diff", "--name-only", "--diff-filter=U"])
    let conflicted = unmergedR.stdout
      .split(separator: "\n", omittingEmptySubsequences: true)
      .map(String.init)
    let hasMergeHead = sg(parentRoot, ["rev-parse", "--verify", "--quiet", "MERGE_HEAD"]).ok
    if !conflicted.isEmpty || hasMergeHead {
      let abortR = sg(parentRoot, ["merge", "--abort"])
      return .success(
        .conflict(
          parentPath: parentRoot, parentBranch: parentBranch, childBranch: branch,
          conflictedFiles: conflicted, summary: outSummary, aborted: abortR.ok))
    }
    return .failure(sgFail(r))
  }
}
