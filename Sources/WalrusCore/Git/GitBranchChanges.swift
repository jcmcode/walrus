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
  package static func addWorktreeRecordingStart(repo: String, branch: String, root: String)
    -> Result<(path: String, start: String?, freshToken: FreshWorktrees.Token?), GitError>
  {
    guard let start = newBranchStart(repo: repo, branch: branch) else {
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
