import Foundation

// MARK: - Branch changes

/// Where a branch left its base, for reviewing everything an agent did since then.
package struct BranchBase: Equatable, Sendable {
  /// Full SHA the diff starts from.
  package var sha: String
  /// The base branch's name, or a short SHA for a recorded base.
  package var label: String

  package init(sha: String, label: String) {
    self.sha = sha
    self.label = label
  }
}

package struct BranchChanges: Equatable, Sendable {
  /// Tracked changes use `.unstaged` (this view has no staging); untracked files follow.
  package var files: [GitFileChange] = []
  /// `GitFileChange.id` -> [added, removed], as in the working tree list.
  package var stats: [String: [Int]] = [:]
}

/// Tracks which branch-review rows the user marked viewed, keyed by row identity
/// (`status + path + origPath`) and guarded by merge base + `lstat` stamp so edits clear marks
/// automatically while staging or committing unchanged files keeps them.
package struct BranchReviewMarks: Equatable, Sendable {
  package struct Entry: Equatable, Sendable {
    package let path: String
    package let digest: String

    package init(path: String, digest: String) {
      self.path = path
      self.digest = digest
    }
  }

  package private(set) var entries: [String: Entry] = [:]

  package init() {}

  package var isEmpty: Bool { entries.isEmpty }

  /// Row identity separates a deleted (`D`) row from an untracked (`?`) row at the same path,
  /// and distinguishes renames from different source paths.
  package static func key(for change: GitFileChange) -> String {
    "\(change.status)\0\(change.path)\0\(change.origPath ?? "")"
  }

  package func isViewed(_ change: GitFileChange) -> Bool {
    entries[Self.key(for: change)] != nil
  }

  package mutating func setViewed(_ change: GitFileChange, digest: String) {
    entries[Self.key(for: change)] = Entry(path: change.path, digest: digest)
  }

  package mutating func remove(key: String) {
    entries[key] = nil
  }

  /// Drops marks only for keys in `unchangedKeys` (so marks toggled while a poll was in flight are
  /// never cleared by that poll) when the row disappeared or its stamp changed.
  package mutating func reconcile(
    checked: [String: String], validKeys: Set<String>?, unchangedKeys: Set<String>
  ) {
    for key in unchangedKeys {
      guard let entry = entries[key] else { continue }
      if let validKeys, !validKeys.contains(key) {
        entries[key] = nil
      } else if checked[key] != entry.digest {
        entries[key] = nil
      }
    }
  }

  package func viewedCount(in files: [GitFileChange]) -> Int {
    files.count { isViewed($0) }
  }

  /// Next unviewed file after `currentID`, wrapping around the list. Nil when all files are viewed.
  package func nextUnviewed(after currentID: String?, in files: [GitFileChange]) -> GitFileChange? {
    guard !files.isEmpty else { return nil }
    let start = currentID.flatMap { id in files.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0
    for offset in 0..<files.count {
      let candidate = files[(start + offset) % files.count]
      if !isViewed(candidate) { return candidate }
    }
    return nil
  }
}

extension Git {
  private static func isAncestor(_ cwd: String, _ a: String, of b: String) -> Bool {
    git(cwd, ["merge-base", "--is-ancestor", a, b]).ok
  }

  /// Where a branch about to be cut from `repo`'s HEAD will start (`ThreadInfo.worktreeBaseSHA`).
  /// Without it a thread cut from another feature branch shows the parent's commits as its own. Nil
  /// when `branch` already exists: all of that older work is the review.
  package static func newBranchStart(repo: String, branch: String) -> String? {
    guard !git(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]).ok else { return nil }
    return resolveCommit(repo)
  }

  /// `addWorktree(repo:branch:root:)` with the commit to record as `worktreeBaseSHA`. A new branch
  /// is created AT the recorded commit: letting `git worktree add -b` read HEAD again could show a
  /// commit that landed in between as the thread's own. `start` is nil for a branch that already
  /// existed. A name taken meanwhile fails (`-b`) instead of checking out someone else's branch.
  ///
  /// When `startRef` is given (non-empty), the new branch starts at that ref instead of HEAD, and
  /// refuses if the ref doesn't resolve or if `branch` already exists.
  package static func addWorktreeRecordingStart(
    repo: String, branch: String, root: String, startRef: String? = nil
  ) -> Result<(path: String, start: String?, freshToken: FreshWorktrees.Token?), GitError> {
    let trimmedRef = startRef?.trimmingCharacters(in: .whitespacesAndNewlines)
    let explicitRef = trimmedRef.flatMap { $0.isEmpty ? nil : $0 }
    let start: String?
    if let ref = explicitRef {
      guard !ref.hasPrefix("-") else { return .failure(GitError("Invalid base branch name.")) }
      guard !git(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]).ok else {
        return .failure(GitError("Branch '\(branch)' already exists, so a base branch cannot be used."))
      }
      guard let resolved = resolveCommit(repo, ref: ref) else {
        return .failure(GitError("Couldn't find base branch or commit '\(ref)'."))
      }
      start = resolved
    } else {
      start = newBranchStart(repo: repo, branch: branch)
    }
    guard let start else {
      return addWorktreeWithReceipt(repo: repo, branch: branch, root: root).map { ($0.path, nil, $0.freshToken) }
    }
    let path = worktreePath(repo: repo, branch: branch, root: root)
    let r: Shell.Result
    do {
      r = try freshCheckout(repo, path: path) { g(repo, ["worktree", "add", "-b", branch, "--", path, start]) }
    } catch { return .failure(error) }
    guard r.ok else { return .failure(fail(r)) }
    return .success((path, start, FreshWorktrees.note(path)))
  }

  /// Rolls back a checkout from `addWorktreeRecordingStart`. Deletes `branch` only when it was
  /// just created (`start != nil`) and still points at `start`; leaves pre-existing branches alone.
  package static func rollbackNewWorktree(
    repo: String, path: String, branch: String, start: String?, freshToken: FreshWorktrees.Token?
  ) -> Result<Void, GitError> {
    guard let start else {
      FreshWorktrees.forget(path, token: freshToken)
      let target = realPath(path)
      guard let checkout = worktrees(repo).dropFirst().first(where: { $0.path == target }),
        checkout.branch == branch, !checkout.isLocked
      else { return .failure(GitError("Worktree kept. Check its branch, HEAD and lock status before removing it.")) }
      return removeWorktreeSaving(path: path, cleanCheckout: checkout, requireNoIgnored: true, dropping: nil).map { _ in () }
    }
    var wt = NewWorktree(repo: repo, path: path, branch: branch, head: start)
    wt.freshToken = freshToken
    return discardUnusedWorktree(wt)
  }

  /// Local branches plus `origin/<base>` when present, for choosing where a new worktree starts.
  public static func baseBranchChoices(_ cwd: String) -> [String] {
    var out = branches(cwd)
    if let base = baseBranch(cwd) {
      let remote = "origin/\(base)"
      if !out.contains(remote), git(cwd, ["rev-parse", "--verify", "--quiet", "refs/remotes/\(remote)"]).ok {
        out.append(remote)
      }
    }
    return out
  }

  /// The commit a branch review starts from, or nil when there is nothing to review: no base
  /// branch, on the base branch, or nothing committed since.
  ///
  /// `pinned` (`ThreadInfo.worktreeBaseSHA`) wins while it is an ancestor of HEAD, because a
  /// worktree cut from a feature branch should not show that branch's history. After a rebase the
  /// merge-base with the base branch takes over: the later of the local and `origin/` copies', so a
  /// stale local `main` does not drag in other people's commits.
  package static func branchBase(_ cwd: String, pinned: String? = nil) -> BranchBase? {
    guard let head = resolveCommit(cwd) else { return nil }
    if let pinned, pinned.allSatisfy(\.isHexDigit), let sha = resolveCommit(cwd, ref: pinned),
      isAncestor(cwd, sha, of: head)
    {
      return sha == head ? nil : BranchBase(sha: sha, label: String(sha.prefix(7)))
    }
    guard let name = baseBranch(cwd), currentBranch(cwd) != name else { return nil }
    var best: String?
    for ref in ["refs/heads/\(name)", "refs/remotes/origin/\(name)"] {
      guard let mb = output(git(cwd, ["merge-base", ref, head])) else { continue }
      if let best, !isAncestor(cwd, best, of: mb) { continue }
      best = mb
    }
    guard let best, best != head else { return nil }
    return BranchBase(sha: best, label: name)
  }

  /// Everything from `base` to the working tree: commits, staged and unstaged edits, and untracked
  /// files, which `git diff` leaves out. Nil when Git can't diff against `base`.
  package static func branchChanges(cwd: String, base: String) -> BranchChanges? {
    guard !base.hasPrefix("-"), let root = topLevel(cwd) else { return nil }
    // With `-z`, `--raw` entries come first, then `--numstat` rows.
    let diff = git(root, ["diff", "--raw", "--numstat", "-z", "-M", base, "--"])
    guard diff.ok else { return nil }
    var out = BranchChanges()
    let parsed = parseRawNumstatZ(diff.stdout)
    out.files = parsed.files.map {
      GitFileChange(path: $0.path, origPath: $0.origPath, area: .unstaged, status: $0.status.first ?? "M")
    }
    for (path, c) in parsed.stats {
      out.stats[GitFileChange.Area.unstaged.rawValue + ":" + path] = c
    }
    let others = git(root, ["ls-files", "--others", "--exclude-standard", "-z"])
    if others.ok {
      for path in others.stdout.split(separator: "\0") {
        out.files.append(GitFileChange(path: String(path), area: .untracked, status: "?"))
      }
    }
    return out
  }

  /// Merge base plus the file's own `lstat` stamp (exists, size, mtime sec+nsec, inode).
  /// Never follows symlinks and never reads file contents.
  package static func branchReviewDigest(root: String, path: String, base: String) -> String {
    let full = root + "/" + path
    var st = stat()
    if lstat(full, &st) != 0 { return "\(base):0" }
    return "\(base):1:\(st.st_size):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec):\(st.st_ino)"
  }

  /// Stamps specific `(key, path)` entries off the main thread in one repository root lookup.
  package static func branchReviewDigests(cwd: String, base: String, entries: [String: BranchReviewMarks.Entry])
    -> [String: String]
  {
    guard !entries.isEmpty, let root = topLevel(cwd) else { return [:] }
    var out: [String: String] = [:]
    out.reserveCapacity(entries.count)
    for (key, entry) in entries {
      out[key] = branchReviewDigest(root: root, path: entry.path, base: base)
    }
    return out
  }

  package static func fileDiff(_ cwd: String, change: GitFileChange, base: String) -> String {
    guard !base.hasPrefix("-"), let root = topLevel(cwd) else { return "" }
    if change.area == .untracked { return untrackedDiff(root, path: change.path) }
    let paths = changePaths(change.path, renamedFrom: change.renamedFrom)
    return git(root, ["diff", "--no-color", "--no-ext-diff", "-M", base, "--"] + paths).stdout
  }

  /// Parse `git diff --raw --numstat -z -M`: `:mode mode sha sha STATUS\0path\0` entries (a rename
  /// or copy has `old\0new`), then `added\t removed\t path\0` rows (a rename's path is empty and
  /// followed by `old\0new\0`). Tokens are consumed by position, so a file name starting with `:`
  /// is not mistaken for an entry. Renames and copies drop the similarity score.
  package static func parseRawNumstatZ(_ raw: String, includesRaw: Bool = true)
    -> (files: [WorktreeChangedFile], stats: [String: [Int]])
  {
    var tokens = raw.split(separator: "\0", omittingEmptySubsequences: false)[...]
    var files: [WorktreeChangedFile] = []
    var stats: [String: [Int]] = [:]
    while let token = tokens.popFirst() {
      if includesRaw, token.hasPrefix(":") {
        guard let status = token.split(separator: " ").last else { continue }
        guard let file = changedFile(status: status, rest: &tokens) else { break }
        files.append(file)
      } else if let row = numstatRow(token, rest: &tokens) {
        stats[row.path] = [Int(row.added) ?? 0, Int(row.removed) ?? 0]
      }
    }
    return (files, stats)
  }
}
