import Foundation

/// How much of the parent's uncommitted work a new subagent worktree gets.
public enum WorktreeChangesMode: String, Sendable, CaseIterable {
  case none
  /// Staged and unstaged edits to tracked files.
  case tracked
  /// Also untracked files, but not ignored ones.
  case all
}

public struct SubagentWorktreeResult: Equatable, Sendable {
  public var worktreePath: String { newWorktree.path }
  /// `worktreePath` or the matching subdirectory.
  public var cwd: String
  public var branch: String { newWorktree.branch }
  /// The commit the branch started from.
  public var baseSHA: String
  /// The child's starting point (equals `baseSHA` unless changes were carried).
  public var baselineSHA: String { newWorktree.head }
  public var changesCarried: Bool { baselineSHA != baseSHA }
  /// Pristine at the baseline if the spawn is abandoned.
  package let newWorktree: Git.NewWorktree
  package var freshToken: FreshWorktrees.Token? { newWorktree.freshToken }
}

extension Git {
  /// Resolves the longest existing ancestor, so even removed directories under `/var` or `/tmp`
  /// compare consistently with git's `/private/...` paths.
  public static func canonicalPath(_ path: String) -> String {
    let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
    if let resolved = existingRealPath(standardized) { return resolved }
    var url = URL(fileURLWithPath: standardized)
    var tail: [String] = []
    while url.path != "/" {
      let parent = url.deletingLastPathComponent()
      tail.append(url.lastPathComponent)
      url = parent
      if let resolved = existingRealPath(url.path) {
        var out = URL(fileURLWithPath: resolved)
        for comp in tail.reversed() { out.appendPathComponent(comp) }
        return out.standardizedFileURL.path
      }
    }
    return standardized
  }

  /// Or equal to it. Symlink-safe.
  public static func path(_ path: String, isInside directory: String) -> Bool {
    containsCheckoutKey(checkoutKey(directory), checkoutKey(path))
  }

  /// Nil if `ref` is invalid.
  public static func resolveCommit(_ cwd: String, ref: String = "HEAD") -> String? {
    let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else { return nil }
    return commitID(cwd, trimmed)
  }

  /// Create a linked worktree for a subagent from `base` (default: the parent's HEAD), with `cwd`
  /// mapped to the matching subdirectory, optionally carrying the parent's uncommitted work into a
  /// baseline commit without touching the parent's index or files. `skills` keeps Walrus's own
  /// skill copies out of that baseline, so pass the store wherever there is one.
  package static func createSubagentWorktree(
    parentCWD: String, branch: String, root: String,
    base: String? = nil, changes: WorktreeChangesMode = .none, skills: SkillStore? = nil
  ) -> Result<SubagentWorktreeResult, GitError> {
    // Validate repo and base ref before creating anything on disk.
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
    let realParentCWD = canonicalPath(parentCWD)
    let realParentTop = canonicalPath(parentTopLevel)
    let relSubdir = realParentCWD.hasPrefix(realParentTop + "/")
      ? String(realParentCWD.dropFirst(realParentTop.count + 1)) : nil

    // Before creating the checkout: a custom worktree root may be inside the source tree, and
    // post-checkout hooks must see the final files once.
    var baselineSHA = baseSHA
    if changes != .none {
      guard let parentHeadSHA = effectiveBase == "HEAD" ? baseSHA : resolveCommit(parentTopLevel) else {
        return .failure(GitError("Cannot carry uncommitted changes: source repository has no commits yet"))
      }
      switch carryParentChanges(
        parentTopLevel: parentTopLevel, parentHeadSHA: parentHeadSHA, baseSHA: baseSHA, mode: changes, skills: skills)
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

    var childCWD = wtPath
    if let relSubdir, !relSubdir.isEmpty {
      let candidate = (wtPath as NSString).appendingPathComponent(relSubdir)
      var isDir: ObjCBool = false
      // A local directory may be a symlink in the commit just checked out.
      if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue,
        path(candidate, isInside: wtPath) {
        childCWD = candidate
      }
    }

    markSubagentCheckout(wtPath, branch: branch)
    let handle = NewWorktree(repo: created.repo, path: wtPath, branch: branch, head: baselineSHA, freshToken: created.freshToken)
    return .success(SubagentWorktreeResult(cwd: childCWD, baseSHA: baseSHA, newWorktree: handle))
  }

  /// Snapshots the parent's working tree in a throwaway index, never touching its real index or
  /// files, and commits any delta as a baseline on the child's branch.
  static func carryParentChanges(
    parentTopLevel: String, parentHeadSHA: String, baseSHA: String,
    mode: WorktreeChangesMode, skills: SkillStore?
  ) -> Result<String?, GitError> {
    let tmpIndex = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-carry-index-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: tmpIndex) }

    // Neutralised as in `workingTreeForRemoval`: with `core.ignoreStat` (or a stale fsmonitor)
    // `add` could silently skip edits, and hooks must not run.
    let indexGit = ["GIT_INDEX_FILE=\(tmpIndex)", "git", "-c", "core.quotepath=true",
                    "-c", "core.fsmonitor=false", "-c", "core.ignoreStat=false", "-c", "core.splitIndex=false",
                    "-c", "core.hooksPath=/dev/null", "-C", parentTopLevel]
    func gi(_ args: [String]) -> Shell.Result {
      Shell.run(["env"] + indexGit + args, timeout: 60)
    }

    // Seeded from the parent's real index so already-staged new files survive under `tracked`;
    // HEAD's tree otherwise.
    let indexPathR = g(parentTopLevel, ["rev-parse", "--git-path", "index"])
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
      // core.ignoreStat=false only covers new entries: the copied index can have assume-unchanged
      // flags that hide real edits from git add.
      let flagged = gi(["ls-files", "-v"])
      guard flagged.ok else { return .failure(fail(flagged)) }
      let assumed = flagged.stdout.split(separator: "\n").filter { $0.first?.isLowercase == true }
        .map { $0.dropFirst(2) }
      if !assumed.isEmpty {
        let clear = Shell.runWithInput("/usr/bin/env", indexGit + ["update-index", "--no-assume-unchanged", "--stdin"],
          input: assumed.joined(separator: "\n") + "\n", cwd: parentTopLevel, timeout: 60)
        guard clear.ok else { return .failure(fail(clear)) }
      }
    } else {
      let rt = gi(["read-tree", parentHeadSHA])
      guard rt.ok else { return .failure(fail(rt)) }
    }

    let addFlag = (mode == .all) ? "-A" : "-u"
    var addArgs = ["add", addFlag, "--", "."]
    if mode == .all {
      // Earlier handoffs may live below a custom root in this checkout, and Git would stage each
      // nested checkout as a gitlink without a submodule.
      let parent = canonicalPath(parentTopLevel)
      let prefix = parent + "/"
      for tree in worktrees(parentTopLevel) {
        let path = canonicalPath(tree.path)
        if path.hasPrefix(prefix) {
          addArgs.append(":(top,exclude,literal)" + path.dropFirst(prefix.count))
        }
      }
    }
    func skillFiles() -> Shell.Result {
      gi(["ls-files", "-z"] + SkillGit.pathspecs)
    }
    let carriesNew = mode == .all && skills != nil
    let before = carriesNew ? skillFiles() : nil
    if let before, !before.ok { return .failure(fail(before)) }
    let addR = gi(addArgs)
    guard addR.ok else { return .failure(fail(addR)) }
    if let skills, let before {
      let after = skillFiles()
      guard after.ok else { return .failure(fail(after)) }
      let tracked = before.stdout.split(separator: "\0").map(String.init)
      let added = Set(after.stdout.split(separator: "\0").map(String.init)).subtracting(tracked)
      do {
        let ours = try skills.managed(Array(added), tracked: tracked, in: parentTopLevel)
        if !ours.isEmpty {
          let drop = gi(["rm", "-r", "-q", "-f", "--cached", "--"] + ours.map { ":(top,literal)" + $0 })
          guard drop.ok else { return .failure(fail(drop)) }
        }
      } catch { return .failure(GitError(error.localizedDescription)) }
    }

    let treeR = gi(["write-tree"])
    guard let snapshotTree = output(treeR) else { return .failure(fail(treeR)) }

    if output(g(parentTopLevel, ["rev-parse", "--verify", "--quiet", "\(parentHeadSHA)^{tree}"])) == snapshotTree {
      return .success(nil)
    }

    let message = "Walrus worktree baseline (carried \(mode.rawValue) changes from source)"
    if baseSHA == parentHeadSHA {
      return commitTreeWithFallbackIdentity(
        repo: parentTopLevel, tree: snapshotTree, parent: baseSHA, message: message).map(Optional.some)
    }

    // Another base: three-way merge the parent's edits onto it in the object database. Unlike a
    // text patch this is byte-exact and ignores diff config (noprefix, external diff, textconv).
    let snapshotCommit: String
    switch commitTreeWithFallbackIdentity(
      repo: parentTopLevel, tree: snapshotTree, parent: parentHeadSHA, message: message)
    {
    case .failure(let e): return .failure(e)
    case .success(let c): snapshotCommit = c
    }
    let mergeR = g(
      parentTopLevel,
      ["merge-tree", "--write-tree", "--no-messages", "--merge-base=\(parentHeadSHA)", baseSHA, snapshotCommit],
      timeout: 60)
    let mergedTree = mergeR.stdout.split(separator: "\n").first.map(String.init) ?? ""
    guard mergeR.ok, !mergedTree.isEmpty else {
      let why = mergeR.status == 1 ? "they conflict with that commit" : fail(mergeR).message
      return .failure(
        GitError("Failed to carry parent's \(mode.rawValue) changes onto base '\(baseSHA.prefix(8))': \(why)"))
    }
    return commitTreeWithFallbackIdentity(
      repo: parentTopLevel, tree: mergedTree, parent: baseSHA, message: message).map(Optional.some)
  }

  /// `commit-tree` bypasses user hooks and signing. The fallback identity is only for when git has
  /// no `user.name` or `user.email`.
  private static func commitTreeWithFallbackIdentity(
    repo: String, tree: String, parent: String, message: String
  ) -> Result<String, GitError> {
    var args: [String] = ["-c", "commit.gpgsign=false"]
    if !g(repo, ["config", "user.name"]).ok { args += ["-c", "user.name=Walrus"] }
    if !g(repo, ["config", "user.email"]).ok { args += ["-c", "user.email=walrus@local"] }
    let r = g(repo, args + ["commit-tree", tree, "-p", parent, "-m", message])
    guard let sha = output(r) else { return .failure(fail(r)) }
    return .success(sha)
  }
}

// MARK: - Subagent worktree inspection & merge

public struct WorktreeCommit: Equatable, Sendable {
  public var sha: String
  public var fullSHA: String
  public var subject: String

  static let format = "%h%x1f%H%x1f%s"

  static func parse(_ log: String) -> [Self] {
    log.split(separator: "\n").compactMap { line in
      let fields = line.split(separator: "\u{1f}", maxSplits: 2, omittingEmptySubsequences: false)
      guard fields.count == 3 else { return nil }
      return Self(sha: String(fields[0]), fullSHA: String(fields[1]), subject: String(fields[2]))
    }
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
  /// Commits and changed files since `baselineSHA`, plus uncommitted edits. Without the worktree
  /// directory, inspects the branch via `parentCWD`.
  public static func inspectWorktree(
    worktreePath: String, branch: String?, baseSHA: String?, baselineSHA: String?,
    parentCWD: String
  ) -> Result<WorktreeInspection, GitError> {
    let wtExists =
      FileManager.default.fileExists(atPath: worktreePath) && topLevel(worktreePath) != nil
    guard let repo = wtExists ? worktreePath : topLevel(parentCWD) else {
      return .failure(GitError("Cannot locate git repository to inspect worktree '\(worktreePath)'."))
    }

    let effectiveBranch = wtExists ? (currentBranch(worktreePath) ?? branch) : branch
    let headRef: String? = wtExists ? "HEAD" : effectiveBranch.map { "refs/heads/\($0)" }
    let headSHA = headRef.flatMap { resolveCommit(repo, ref: $0) }

    // Stored baseline → stored base → merge-base with parent HEAD (legacy).
    var effectiveBaseline = baselineSHA.flatMap { resolveCommit(repo, ref: $0) }
      ?? baseSHA.flatMap { resolveCommit(repo, ref: $0) }
    if effectiveBaseline == nil, let headSHA, let parentTop = topLevel(parentCWD),
      let parentHead = resolveCommit(parentTop, ref: "HEAD")
    {
      effectiveBaseline = output(g(repo, ["merge-base", parentHead, headSHA]))
    }

    var commits: [WorktreeCommit] = []
    var committedFiles: [WorktreeChangedFile] = []
    var diffStat = ""
    if let effectiveBaseline, let headSHA {
      let range = "\(effectiveBaseline)..\(headSHA)"
      let log = g(repo, ["log", "--format=\(WorktreeCommit.format)", range])
      if log.ok { commits = WorktreeCommit.parse(log.stdout) }
      if !commits.isEmpty {
        let diffR = g(repo, ["diff", "--name-status", "-z", "-M", range])
        if diffR.ok {
          committedFiles = parseNameStatusZ(diffR.stdout)
        }
        let statR = g(repo, ["diff", "--stat", range])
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

  static func parseNameStatusZ(_ raw: String) -> [WorktreeChangedFile] {
    var tokens = raw.split(separator: "\0", omittingEmptySubsequences: false)[...]
    var out: [WorktreeChangedFile] = []
    while let status = tokens.popFirst() {
      guard !status.isEmpty else { continue }
      guard let file = changedFile(status: status, rest: &tokens) else { break }
      out.append(file)
    }
    return out
  }

  static func changedFile(status: Substring, rest: inout ArraySlice<Substring>) -> WorktreeChangedFile? {
    guard let first = rest.popFirst() else { return nil }
    if let code = status.first, code == "R" || code == "C" {
      guard let path = rest.popFirst() else { return nil }
      return WorktreeChangedFile(status: String(code), path: String(path), origPath: String(first))
    }
    return WorktreeChangedFile(status: String(status), path: String(first))
  }

  /// Merge a child's branch into the parent's own checkout (which may be a linked worktree).
  /// Refuses when the child has uncommitted edits, or the parent checkout is dirty, detached or
  /// mid-merge. On conflict it collects the files and aborts, so the parent stays clean.
  public static func mergeWorktreeBranch(
    intoParentCWD parentCWD: String, branch: String, childWorktreePath: String?, subagentID: String,
    expectedHead: String? = nil
  ) -> Result<WorktreeMergeOutcome, GitError> {
    guard let parentRoot = topLevel(parentCWD) else {
      return .failure(GitError("Parent working directory '\(parentCWD)' is not inside a git repository."))
    }
    guard let parentBranch = currentBranch(parentRoot) else {
      return .failure(
        GitError("Parent checkout is on a detached HEAD; check out a branch before merging."))
    }

    if let childWorktreePath, FileManager.default.fileExists(atPath: childWorktreePath),
      topLevel(childWorktreePath) != nil
    {
      if let pMain = mainWorktreePath(parentRoot), let cMain = mainWorktreePath(childWorktreePath),
        canonicalPath(pMain) != canonicalPath(cMain)
      {
        return .failure(GitError("Subagent worktree belongs to a different git repository than the parent."))
      }
      if let dirty = uncommittedSummary(childWorktreePath) {
        return .failure(
          GitError(
            "Subagent worktree has \(dirty). "
              + "Ask the subagent to commit its changes via send_to_agent(subagent_id: \"\(subagentID)\", ...) before merging."
          ))
      }
    }

    guard let tip = resolveCommit(parentRoot, ref: "refs/heads/\(branch)") else {
      return .failure(GitError("Subagent branch '\(branch)' does not exist in this repository."))
    }
    // A device fetch verified this exact commit. Don't merge a later local writer's work.
    if let expectedHead, tip != expectedHead { return .failure(GitError("The fetched branch moved. Inspect it again.")) }
    let source = expectedHead ?? "refs/heads/\(branch)"
    // A clean tree mid cherry-pick, revert or rebase would otherwise get a merge commit in the
    // middle of that operation.
    for op in inProgressOperations {
      let pathR = g(parentRoot, ["rev-parse", "--path-format=absolute", "--git-path", op])
      let path = pathR.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      if pathR.ok, !path.isEmpty, FileManager.default.fileExists(atPath: path) {
        return .failure(
          GitError("Parent checkout has an unfinished git operation (\(op)); finish or abort it first."))
      }
    }
    if let dirty = uncommittedSummary(parentRoot) {
      return .failure(
        GitError("Parent checkout ('\(parentBranch)') has \(dirty). Commit or stash them before merging."))
    }

    let ahead = commitsAhead(parentRoot, base: "HEAD", branch: source)
    if ahead == 0 {
      return .success(
        .alreadyUpToDate(parentPath: parentRoot, parentBranch: parentBranch, childBranch: branch))
    }

    // Dry run in the object database first: the parent checkout must never hold conflict markers
    // that other agents there could see, or that `merge --abort` would reset over their edits.
    let dryRun = g(
      parentRoot, ["merge-tree", "--write-tree", "--name-only", "--no-messages", "HEAD", source],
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
    // So a same-named tag can't be merged instead.
    let r = g(parentRoot, ["merge", "--no-ff", "--no-edit", source], timeout: 120)
    let outSummary = (r.stderr + r.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
    if r.ok {
      let mergeSHA = resolveCommit(parentRoot, ref: "HEAD") ?? ""
      return .success(
        .merged(
          parentPath: parentRoot, parentBranch: parentBranch, childBranch: branch,
          mergeSHA: mergeSHA, commitsMerged: ahead, summary: outSummary))
    }

    let unmergedR = g(parentRoot, ["diff", "--name-only", "--diff-filter=U"])
    let conflicted = unmergedR.stdout
      .split(separator: "\n", omittingEmptySubsequences: true)
      .map(String.init)
    let hasMergeHead = g(parentRoot, ["rev-parse", "--verify", "--quiet", "MERGE_HEAD"]).ok
    if !conflicted.isEmpty || hasMergeHead {
      let abortR = g(parentRoot, ["merge", "--abort"])
      return .success(
        .conflict(
          parentPath: parentRoot, parentBranch: parentBranch, childBranch: branch,
          conflictedFiles: conflicted, summary: outSummary, aborted: abortR.ok))
    }
    return .failure(fail(r))
  }

  /// "N uncommitted change(s): a, b, c (+k more)", or nil when clean.
  private static func uncommittedSummary(_ cwd: String) -> String? {
    let paths = Set(changedFiles(cwd).map(\.path)).sorted()
    guard !paths.isEmpty else { return nil }
    let more = paths.count > 5 ? " (+\(paths.count - 5) more)" : ""
    return "\(paths.count) uncommitted change(s): \(paths.prefix(5).joined(separator: ", "))\(more)"
  }
}
