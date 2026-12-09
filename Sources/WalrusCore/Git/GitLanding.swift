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
  /// Commits on `branch` that `base` doesn't have.
  public var ahead: Int
  public var worktreeDirty: Bool
  /// Why the merge can't run. Nil means it can.
  public var refusal: String?

  public var canMerge: Bool { refusal == nil }

  public init(_ f: Facts) {
    branch = f.branch ?? ""
    base = f.base ?? ""
    mainRepo = f.mainRepo ?? ""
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
    if let e = Git.baseCheckoutRefusal(base: base, current: f.mainBranch, dirty: f.mainDirty) {
      return e.message
    }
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

/// Prefilled fields for the Create Pull Request sheet.
public struct PullRequestDefaults: Equatable, Sendable {
  public var branch: String?
  public var base: String
  public var title: String
  /// True when the branch has no upstream or has commits its upstream lacks.
  public var needsPush: Bool
  public var hasRemote: Bool

  public init(branch: String?, base: String, title: String, needsPush: Bool, hasRemote: Bool) {
    self.branch = branch
    self.base = base
    self.title = title
    self.needsPush = needsPush
    self.hasRemote = hasRemote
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
  static func baseCheckoutRefusal(base: String, current: String?, dirty: Bool) -> GitError? {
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
    if let branch = f.branch, let base = f.base {
      f.ahead = commitsAhead(main, base: "refs/heads/\(base)", branch: "refs/heads/\(branch)")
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
    let remotes = g(cwd, ["remote"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return PullRequestDefaults(
      branch: branch, base: base,
      title: PullRequestDefaults.title(
        lastSubject: lastCommitSubject(cwd), ahead: ahead, threadTitle: threadTitle, branch: branch),
      needsPush: needsPush(cwd), hasRemote: !remotes.isEmpty)
  }
}
