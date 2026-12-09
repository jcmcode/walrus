import Foundation

/// What a "Merge into <base>" click would do, worked out before anything changes so the
/// confirmation can say exactly what will land where, or why it can't.
public struct MergePlan: Equatable, Sendable {
  /// Everything the plan is derived from. Kept separate from the Git calls so the wording
  /// and the order of refusals can be tested without a repository.
  public struct Facts: Equatable, Sendable {
    public var worktree: String
    /// Main checkout, nil when `worktree` isn't in a Git repository.
    public var mainRepo: String?
    /// True when `worktree` is the main checkout itself, not a linked worktree.
    public var isMainCheckout = false
    /// The worktree's branch, nil on a detached HEAD.
    public var branch: String?
    public var base: String?
    /// The main checkout's branch, nil on a detached HEAD.
    public var mainBranch: String?
    /// Uncommitted changes to tracked files in the main checkout.
    public var mainDirty = false
    /// A merge, rebase, cherry-pick, revert or bisect is unfinished in the main checkout.
    public var mainBusy = false
    /// Commit the worktree's branch points at, nil when it can't be read.
    public var tip: String?
    public var ahead = 0
    /// Uncommitted or untracked files in the worktree. They are not part of the branch.
    public var worktreeDirty = false

    public init(worktree: String, mainRepo: String? = nil) {
      self.worktree = worktree
      self.mainRepo = mainRepo
    }
  }

  public var branch: String
  public var base: String
  public var mainRepo: String
  /// The commit `branch` pointed at when the plan was read. This, not whatever the branch
  /// points at later, is what the confirmed merge brings in.
  public var tip: String
  /// Commits on `branch` that `base` doesn't have.
  public var ahead: Int
  public var worktreeDirty: Bool
  /// Why the merge can't run. Nil means it can.
  public var refusal: String?

  public var canMerge: Bool { refusal == nil }

  /// True when `other` describes the merge the user was shown: same branch, commit, target
  /// and verdict. Uncommitted work in the worktree comes and goes while an agent runs and
  /// is never merged, so it doesn't count.
  public func sameConfirmation(as other: MergePlan) -> Bool {
    branch == other.branch && base == other.base && mainRepo == other.mainRepo && tip == other.tip
      && ahead == other.ahead && refusal == other.refusal
  }

  public init(_ f: Facts) {
    branch = f.branch ?? ""
    base = f.base ?? ""
    mainRepo = f.mainRepo ?? ""
    tip = f.tip ?? ""
    ahead = f.ahead
    worktreeDirty = f.worktreeDirty
    refusal = Self.refusal(f)
  }

  /// First reason that applies, most fundamental first.
  static func refusal(_ f: Facts) -> String? {
    guard f.mainRepo != nil else { return "This thread's folder isn't a Git worktree." }
    if f.isMainCheckout {
      return "This thread works in the main checkout, so it has no separate branch to merge."
    }
    guard let branch = f.branch else {
      return "The worktree is on a detached HEAD. Check out a branch there first."
    }
    guard let base = f.base else {
      return "Couldn't find a base branch (origin's default branch, main or master)."
    }
    if branch == base { return "The worktree is already on '\(base)'." }
    if let e = Git.baseCheckoutRefusal(
      base: base, current: f.mainBranch, dirty: f.mainDirty, busy: f.mainBusy)
    {
      return e.message
    }
    if f.tip == nil { return "Couldn't read the commit '\(branch)' points at." }
    if f.ahead == 0 { return "'\(branch)' has no commits that aren't already on '\(base)'." }
    return nil
  }

  public var title: String {
    if branch.isEmpty || base.isEmpty { return "Can't merge this thread's branch" }
    return canMerge ? "Merge '\(branch)' into '\(base)'?" : "Can't merge '\(branch)' into '\(base)'"
  }

  /// Body of the confirmation: the count, the target and the uncommitted-work warning, or
  /// the refusal.
  public var message: String {
    if let refusal { return refusal }
    let path = (mainRepo as NSString).abbreviatingWithTildeInPath
    var s = "\(commits) from '\(branch)' will be merged into '\(base)' in \(path) with a merge commit. "
      + "Nothing is pushed, and a conflict cancels the merge."
    if worktreeDirty {
      s += "\n\nThe worktree has uncommitted changes. They will NOT be merged: commit them first to include them."
    }
    return s
  }

  /// One line for the notification feed after a successful merge.
  public var successSummary: String { "Merged '\(branch)' into '\(base)' (\(commits)). Not pushed." }

  private var commits: String { ahead == 1 ? "1 commit" : "\(ahead) commits" }
}

/// Prefilled fields for the Create Pull Request sheet, and what its Create button will do:
/// which commit goes to which branch of which remote. Create acts on exactly this.
public struct PullRequestDefaults: Equatable, Sendable {
  public var branch: String?
  public var base: String
  public var title: String
  /// True when `remote` doesn't have `tip` on the branch yet.
  public var needsPush: Bool
  public var hasRemote: Bool
  /// Where Create pushes: the remote of the branch's upstream, else `origin`. Nil when the
  /// repository has neither, because any other remote would be a guess.
  public var remote: String?
  /// The commit the branch pointed at when this was read.
  public var tip: String?

  public init(
    branch: String?, base: String, title: String, needsPush: Bool, hasRemote: Bool, remote: String? = nil,
    tip: String? = nil
  ) {
    self.branch = branch
    self.base = base
    self.title = title
    self.needsPush = needsPush
    self.hasRemote = hasRemote
    self.remote = remote
    self.tip = tip
  }

  /// The remote of the branch's upstream when it names one of the repository's remotes
  /// (an upstream can also be a local branch, "."), else `origin`, else nothing.
  public static func pushRemote(upstreamRemote: String?, remotes: [String]) -> String? {
    if let upstreamRemote, remotes.contains(upstreamRemote) { return upstreamRemote }
    return remotes.contains("origin") ? "origin" : nil
  }

  /// "origin/feat": the one ref Create pushes to.
  public var destination: String? {
    guard let branch, let remote else { return nil }
    return "\(remote)/\(branch)"
  }

  /// Why Create can't run with `base` in the Base field. Checked before anything is
  /// pushed. A pull request from the base branch into itself is refused here, because
  /// pushing it would publish the base branch and only then fail on GitHub.
  public func refusal(base typed: String) -> String? {
    guard let branch else { return "This checkout is on a detached HEAD. Check out a branch first." }
    if !hasRemote {
      return "This repository has no remote yet. Add a GitHub remote before creating a pull request."
    }
    guard remote != nil, tip != nil else {
      return "'\(branch)' has no upstream and there is no remote named 'origin', so there is no safe guess where to push it. Run `git push -u <remote> \(branch)` yourself, then try again."
    }
    let typed = typed.trimmingCharacters(in: .whitespaces)
    let target = typed.isEmpty ? base : typed
    if branch == target {
      return "'\(branch)' is the base branch itself. Put this work on its own branch first: a pull request can't go from '\(branch)' into '\(branch)', and pushing it would publish straight to the base."
    }
    return nil
  }

  /// Says up front what Create will do beyond opening the pull request, or why it can't.
  public func note(base typed: String) -> String {
    if let refusal = refusal(base: typed) { return refusal }
    let branch = branch ?? ""
    let destination = destination ?? ""
    if needsPush {
      return "Create pushes '\(branch)' to \(destination) first, then opens the pull request. No other branch is pushed."
    }
    return "'\(branch)' is already on \(destination). Nothing is pushed or merged."
  }

  /// True when `other` is the same push the user was shown.
  public func sameConfirmation(as other: PullRequestDefaults) -> Bool {
    branch == other.branch && tip == other.tip && remote == other.remote && needsPush == other.needsPush
  }

  /// The last commit's subject describes the work only when the branch has commits of its
  /// own. Otherwise it is the base's latest commit, and the thread title is the better guess.
  public static func title(lastSubject: String?, ahead: Int, threadTitle: String, branch: String?) -> String {
    let subject = lastSubject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if ahead > 0, !subject.isEmpty { return subject }
    let thread = threadTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    if !thread.isEmpty { return thread }
    return subject.isEmpty ? (branch ?? "") : subject
  }
}

extension Git {
  /// The checks `mergeIntoBase` makes on the main checkout, as one rule shared with
  /// `MergePlan` so the confirmation and the merge can't disagree.
  static func baseCheckoutRefusal(base: String, current: String?, dirty: Bool, busy: Bool = false) -> GitError? {
    // First: a rebase also detaches HEAD, and the reason to give is the rebase.
    if busy {
      return GitError(
        "The main checkout has a merge, rebase or cherry-pick in progress. Finish or abort it there first.")
    }
    guard let current else { return GitError("The main checkout is on a detached HEAD.") }
    guard current == base else {
      return GitError(
        "The main checkout is on '\(current)', not '\(base)'. Switch it to '\(base)' (or merge via a pull request); walrus never changes your main checkout's branch."
      )
    }
    if dirty { return GitError("The main checkout has uncommitted changes; commit or stash them first.") }
    return nil
  }

  /// Uncommitted changes to tracked files. Untracked files don't block a merge.
  static func hasTrackedChanges(_ cwd: String) -> Bool {
    let r = g(cwd, ["status", "--porcelain", "--untracked-files=no"])
    return !r.ok || !r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// True while a merge, rebase, cherry-pick, revert or bisect is unfinished in `cwd`'s
  /// checkout. Its index can match HEAD, so `git status` alone doesn't show it.
  static func operationInProgress(_ cwd: String) -> Bool {
    guard let dir = absoluteGitDir(cwd) else { return false }
    return inProgressOperations.contains { FileManager.default.fileExists(atPath: dir + "/" + $0) }
  }

  static func absoluteGitDir(_ cwd: String) -> String? {
    let r = g(cwd, ["rev-parse", "--absolute-git-dir"])
    let s = r.stdout.trimmingCharacters(in: .newlines)
    return r.ok && !s.isEmpty ? s : nil
  }

  /// Full commit id of `rev`, nil when it doesn't name a commit.
  static func commitID(_ cwd: String, _ rev: String) -> String? {
    let r = g(cwd, ["rev-parse", "--verify", "--quiet", rev + "^{commit}"])
    let s = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return r.ok && !s.isEmpty ? s : nil
  }

  /// Reads everything `MergePlan` needs. Changes nothing. Synchronous: call off the main thread.
  public static func mergePlan(worktree cwd: String) -> MergePlan {
    var f = MergePlan.Facts(worktree: cwd)
    guard let top = topLevel(cwd), let main = mainWorktreePath(cwd) else { return MergePlan(f) }
    f.mainRepo = main
    let real = { (p: String) in URL(fileURLWithPath: p).resolvingSymlinksInPath().path }
    f.isMainCheckout = real(top) == real(main)
    f.branch = currentBranch(cwd)
    f.base = baseBranch(main)
    f.mainBranch = currentBranch(main)
    f.mainDirty = hasTrackedChanges(main)
    f.mainBusy = operationInProgress(main)
    if let branch = f.branch, let base = f.base {
      f.tip = commitID(main, "refs/heads/\(branch)")
      // Counted from the commit, so the number shown belongs to what will be merged.
      f.ahead = f.tip.map { commitsAhead(main, base: "refs/heads/\(base)", branch: $0) } ?? 0
    }
    f.worktreeDirty = isDirty(cwd)
    return MergePlan(f)
  }

  /// Subject line of HEAD's commit, nil in an empty repository.
  public static func lastCommitSubject(_ cwd: String) -> String? {
    let r = g(cwd, ["log", "-1", "--format=%s"])
    let s = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return r.ok && !s.isEmpty ? s : nil
  }

  /// True when a pull request for the current branch needs a push first: nothing published
  /// yet, or local commits the upstream doesn't have.
  public static func needsPush(_ cwd: String) -> Bool {
    guard currentUpstream(cwd) != nil else { return true }
    let r = g(cwd, ["rev-list", "--count", "@{upstream}..HEAD"])
    return (Int(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1) > 0
  }

  /// Prefills for the Create Pull Request sheet. Reads only. Synchronous.
  public static func pullRequestDefaults(_ cwd: String, threadTitle: String) -> PullRequestDefaults {
    let branch = currentBranch(cwd)
    let base = baseBranch(cwd) ?? ""
    var ahead = 0
    if let branch, !base.isEmpty, branch != base {
      // Prefer the remote's copy of the base: a stale local base overstates what is new.
      let remoteBase = "refs/remotes/origin/\(base)"
      let from = g(cwd, ["rev-parse", "--verify", "--quiet", remoteBase]).ok ? remoteBase : "refs/heads/\(base)"
      ahead = commitsAhead(cwd, base: from, branch: "HEAD")
    }
    let remotes = g(cwd, ["remote"]).stdout.split(whereSeparator: \.isNewline).map(String.init)
    var remote: String?
    var tip: String?
    var needsPush = true
    if let branch {
      let upstream = g(cwd, ["config", "--get", "branch.\(branch).remote"]).stdout
        .trimmingCharacters(in: .whitespacesAndNewlines)
      remote = PullRequestDefaults.pushRemote(upstreamRemote: upstream.isEmpty ? nil : upstream, remotes: remotes)
      tip = commitID(cwd, "refs/heads/\(branch)")
      if let remote, let tip { needsPush = Self.needsPush(cwd, tip: tip, remote: remote, branch: branch) }
    }
    return PullRequestDefaults(
      branch: branch, base: base,
      title: PullRequestDefaults.title(
        lastSubject: lastCommitSubject(cwd), ahead: ahead, threadTitle: threadTitle, branch: branch),
      needsPush: needsPush, hasRemote: !remotes.isEmpty, remote: remote, tip: tip)
  }

  /// True when `remote`'s copy of `branch`, as last seen by this repository, lacks `tip`.
  /// The comparison is with the branch of the same name, which is where Create pushes, not
  /// with the upstream: a branch cut from `origin/main` tracks `origin/main`.
  static func needsPush(_ cwd: String, tip: String, remote: String, branch: String) -> Bool {
    guard let seen = commitID(cwd, "refs/remotes/\(remote)/\(branch)") else { return true }
    if seen == tip { return false }
    let r = g(cwd, ["rev-list", "--count", "\(seen)..\(tip)"])
    return (Int(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1) > 0
  }
}
