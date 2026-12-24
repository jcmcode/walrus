import Foundation

// MARK: - Branch changes

/// Where a branch left its base, for reviewing everything an agent did since then.
package struct BranchBase: Equatable, Sendable {
  /// Full commit SHA the diff starts from.
  package var sha: String
  /// What to call it in the UI: the base branch's name, or a short SHA for a recorded base.
  package var label: String

  package init(sha: String, label: String) {
    self.sha = sha
    self.label = label
  }
}

/// Every file that differs between a base commit and the working tree.
package struct BranchChanges: Equatable, Sendable {
  /// Tracked changes use `.unstaged` (there is no staging in this view); untracked files follow.
  package var files: [GitFileChange] = []
  /// `GitFileChange.id` -> [added, removed], the same keys the working tree list uses.
  package var stats: [String: [Int]] = [:]
}

extension Git {
  /// Paths here come from Git's own output, so they are passed literally (a file named
  /// `*.txt` or `:(top)` must not be read as a pathspec pattern).
  private static func lg(_ cwd: String, _ args: [String]) -> Shell.Result {
    Shell.run(["git", "--literal-pathspecs", "-c", "core.quotepath=off", "-C", cwd] + args)
  }

  private static func isAncestor(_ cwd: String, _ a: String, of b: String) -> Bool {
    lg(cwd, ["merge-base", "--is-ancestor", a, b]).ok
  }

  /// The commit a branch Walrus is about to cut from `repo`'s HEAD will start at, to record as
  /// `ThreadInfo.worktreeBaseSHA`. Without it a thread cut from another feature branch is
  /// reviewed against the base branch, and the parent's commits show up as its own. Nil when
  /// `branch` already exists: that checkout carries on older work, and all of it is the review.
  package static func newBranchStart(repo: String, branch: String) -> String? {
    guard !lg(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]).ok else { return nil }
    return resolveCommit(repo)
  }

  /// `addWorktree(repo:branch:root:)` for a new thread, with the commit to record as its
  /// `worktreeBaseSHA`. A new branch is created AT the commit that is recorded: sampling
  /// HEAD and then letting `git worktree add -b` read HEAD again lets a commit that lands
  /// in between show up as the thread's own work. `start` is nil for a branch that already
  /// existed and was checked out as it is. A name taken in the meantime fails (`-b`)
  /// instead of checking out someone else's branch.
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
  /// branch, the checkout is on the base branch, or nothing was committed since the base.
  ///
  /// `pinned` is the commit a Walrus worktree was created from (`ThreadInfo.worktreeBaseSHA`).
  /// It wins while it is still an ancestor of HEAD, because a worktree cut from a feature
  /// branch should not show that branch's own history. After a rebase it no longer is, and
  /// the merge-base with the base branch takes over. The local and the `origin/` copy of the
  /// base branch are both tried and the later merge-base is used, so a stale local `main`
  /// does not drag other people's commits into the review.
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
      guard let mb = output(lg(cwd, ["merge-base", ref, head])) else { continue }
      if let b = best {
        if isAncestor(cwd, b, of: mb) { best = mb }
      } else {
        best = mb
      }
    }
    guard let best, best != head else { return nil }
    return BranchBase(sha: best, label: name)
  }

  /// Files changed from `base` through to the working tree: commits, staged and unstaged
  /// edits together, plus untracked files (which `git diff` leaves out, though a new file an
  /// agent has not added yet is part of its work). Nil when Git can't diff against `base`.
  package static func branchChanges(cwd: String, base: String) -> BranchChanges? {
    guard !base.hasPrefix("-"), let root = topLevel(cwd) else { return nil }
    // One diff gives both lists: `--raw` entries first, then `--numstat` rows (with `-z`).
    let diff = lg(root, ["diff", "--raw", "--numstat", "-z", "-M", base, "--"])
    guard diff.ok else { return nil }
    var out = BranchChanges()
    let parsed = parseRawNumstatZ(diff.stdout)
    out.files = parsed.files.map {
      GitFileChange(path: $0.path, origPath: $0.origPath, area: .unstaged, status: $0.status.first ?? "M")
    }
    for (path, c) in parsed.stats {
      out.stats[GitFileChange.Area.unstaged.rawValue + ":" + path] = c
    }
    let others = lg(root, ["ls-files", "--others", "--exclude-standard", "-z"])
    if others.ok {
      for path in others.stdout.split(separator: "\0") {
        out.files.append(GitFileChange(path: String(path), area: .untracked, status: "?"))
      }
    }
    return out
  }

  /// One file's diff from `base` to the working tree (see `branchChanges`).
  package static func fileDiff(_ cwd: String, change: GitFileChange, base: String) -> String {
    guard !base.hasPrefix("-"), let root = topLevel(cwd) else { return "" }
    if change.area == .untracked { return untrackedDiff(root, path: change.path) }
    let paths = (change.renamedFrom.map { [$0] } ?? []) + [change.path]
    return lg(root, ["diff", "--no-color", "--no-ext-diff", "-M", base, "--"] + paths).stdout
  }

  /// Parse `git diff --raw --numstat -z -M`: `:mode mode sha sha STATUS\0path\0` entries (a
  /// rename or copy has `old\0new`), then `added\t removed\t path\0` rows (a rename's path is
  /// empty and followed by `old\0new\0`). Tokens are consumed by position, so a file whose name
  /// starts with `:` is not mistaken for an entry. Statuses keep git's score ("R080"); callers
  /// that want the letter take its first character. Same results as `parseNameStatusZ` plus
  /// `parseNumstat` on the two separate diffs.
  package static func parseRawNumstatZ(_ raw: String)
    -> (files: [WorktreeChangedFile], stats: [String: [Int]])
  {
    let tokens = raw.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
    var files: [WorktreeChangedFile] = []
    var stats: [String: [Int]] = [:]
    var i = 0
    while i < tokens.count {
      let token = tokens[i]
      i += 1
      if token.hasPrefix(":") {
        guard let status = token.split(separator: " ").last.map(String.init), let code = status.first else {
          continue
        }
        if code == "R" || code == "C" {
          guard i + 1 < tokens.count else { break }
          files.append(WorktreeChangedFile(status: String(code), path: tokens[i + 1], origPath: tokens[i]))
          i += 2
        } else {
          guard i < tokens.count else { break }
          files.append(WorktreeChangedFile(status: status, path: tokens[i]))
          i += 1
        }
        continue
      }
      let f = token.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
      guard f.count == 3 else { continue }
      let counts = [Int(f[0]) ?? 0, Int(f[1]) ?? 0]
      if f[2].isEmpty {
        if i + 1 < tokens.count { stats[tokens[i + 1]] = counts }
        i += 2
      } else {
        stats[String(f[2])] = counts
      }
    }
    return (files, stats)
  }
}
