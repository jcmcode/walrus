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
    /// Commit the base branch points at, nil when it can't be read.
    public var baseTip: String?
    public var ahead = 0
    /// Uncommitted or untracked files in the worktree. They are not part of the branch.
    public var worktreeDirty = false
    public var conflicts: [String] = []
    public var checkFailure: String?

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
  /// The commit `base` pointed at when the plan was read: what the confirmed merge lands on.
  /// A base that has moved since is a different merge, and is asked about again.
  public var baseTip: String
  /// Commits on `branch` that `base` doesn't have.
  public var ahead: Int
  public var worktreeDirty: Bool
  public var conflicts: [String]
  /// Why the merge can't run. Nil means it can.
  public var refusal: String?

  public var canMerge: Bool { refusal == nil }

  /// True when `other` describes the merge the user was shown: same branch and commit, same
  /// target and the commit it is at, same verdict. Uncommitted work in the worktree comes and goes while an agent runs and
  /// is never merged, so it doesn't count.
  public func sameConfirmation(as other: MergePlan) -> Bool {
    branch == other.branch && base == other.base && mainRepo == other.mainRepo && tip == other.tip
      && baseTip == other.baseTip && ahead == other.ahead && refusal == other.refusal
  }

  public init(_ f: Facts) {
    branch = f.branch ?? ""
    base = f.base ?? ""
    mainRepo = f.mainRepo ?? ""
    tip = f.tip ?? ""
    baseTip = f.baseTip ?? ""
    ahead = f.ahead
    worktreeDirty = f.worktreeDirty
    conflicts = f.conflicts
    refusal = Self.refusal(f)
  }

  public func action(hasChat: Bool) -> String? {
    if canMerge { return "Merge" }
    return hasChat && !conflicts.isEmpty ? "Ask Agent to Resolve…" : nil
  }

  public var resolutionRequest: String? {
    guard !conflicts.isEmpty else { return nil }
    return "In this worktree, merge '\(base)' into '\(branch)'. Preserve local changes and resolve the conflicts in:\n"
      + conflicts.map { "- " + $0.debugDescription }.joined(separator: "\n")
      + "\nRun the project's checks and commit the resolution. Do not push."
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
    if !f.conflicts.isEmpty {
      return "'\(branch)' conflicts with '\(base)' in these files:\n\n" + f.conflicts.joined(separator: "\n")
    }
    if let e = Git.baseCheckoutRefusal(
      base: base, current: f.mainBranch, dirty: f.mainDirty, busy: f.mainBusy)
    {
      return e.message
    }
    if f.tip == nil { return "Couldn't read the commit '\(branch)' points at." }
    if f.baseTip == nil { return "Couldn't read the commit '\(base)' points at." }
    if f.ahead == 0 { return "'\(branch)' has no commits that aren't already on '\(base)'." }
    return f.checkFailure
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

/// The repository a pull request is opened in, as `gh repo view` names it for this checkout.
/// With a fork this is the upstream repository, not the remote the branch is pushed to.
public struct PullRequestRepository: Equatable, Sendable {
  /// "acme/widget".
  public var nameWithOwner: String
  /// Its default branch, nil when GitHub didn't say (an empty repository).
  public var defaultBranch: String?
  /// "github.com", or a GitHub Enterprise host. Nil when gh gave no address.
  public var host: String?

  public init(nameWithOwner: String, defaultBranch: String? = nil, host: String? = nil) {
    self.nameWithOwner = nameWithOwner
    self.defaultBranch = defaultBranch
    self.host = host
  }
}

/// Prefilled fields for the Create Pull Request sheet, and what its Create button will do:
/// which commit goes to which branch of which remote, and which repository and branch the
/// pull request is opened against. Create acts on exactly this.
public struct PullRequestDefaults: Equatable, Sendable {
  public var branch: String?
  /// A local guess at the base branch (origin's HEAD, main, master) to prefill the field.
  /// What Create uses for an empty field is the repository's own default (`target`).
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
  /// Every address `git push <remote>` writes to. More than one is refused: the push would
  /// publish to all of them, and only one can be shown and opened as a pull request.
  public var pushURLs: [String]
  /// Where the pull request goes. Nil until `gh` has been asked (`GitHub.resolveRepository`).
  public var repository: PullRequestRepository?
  /// Why `gh` couldn't say, for the sheet.
  public var repositoryError: String?
  /// The repository the branch is pushed to as GitHub names it now, when that differs from
  /// the push address (a repository transferred or renamed since the remote was added).
  /// Nil when `gh` wasn't asked, which is only when the address already names the
  /// repository the pull request goes to, or couldn't say.
  public var pushRepositoryName: String?
  /// Why `gh` couldn't name the push address's repository when it had to be asked.
  public var pushRepositoryError: String?
  /// GitHub's `isInOrganization` for the push address's repository, when it was asked:
  /// true for a fork an organization owns (or a private fork of an organization's
  /// repository). `gh pr create --head owner:branch` can't name a branch in such a fork,
  /// so Create opens that pull request through the REST API (`GitHub.createPRAPIArgs`).
  public var pushOwnerIsOrganization: Bool?
  /// The host the push address reaches, after an SSH alias is resolved (`ssh -G`), lower
  /// case. Nil for a local path, or an address whose host can't be read.
  public var pushHost: String?

  public init(
    branch: String?, base: String, title: String, needsPush: Bool, hasRemote: Bool, remote: String? = nil,
    tip: String? = nil, pushURLs: [String] = [], repository: PullRequestRepository? = nil
  ) {
    self.branch = branch
    self.base = base
    self.title = title
    self.needsPush = needsPush
    self.hasRemote = hasRemote
    self.remote = remote
    self.tip = tip
    self.pushURLs = pushURLs
    self.repository = repository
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

  /// "acme/widget" out of a remote address: `https://github.com/acme/widget.git`,
  /// `git@github.com:acme/widget.git`, `ssh://git@host:22/acme/widget`. The host is left
  /// out on purpose: an SSH alias (`git@work:acme/widget`) names the same repository.
  /// Nil when the address has no owner and name.
  public static func repositoryPath(remoteURL: String) -> (owner: String, name: String)? {
    var s = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
    if let scheme = s.range(of: "://") {
      s = String(s[scheme.upperBound...])
      // Drop "user@host:port"; the path starts at the first slash.
      guard let slash = s.firstIndex(of: "/") else { return nil }
      s = String(s[slash...])
    } else if let colon = s.firstIndex(of: ":"), !s[..<colon].contains("/") {
      s = String(s[s.index(after: colon)...])  // scp-like "user@host:owner/name"
    }
    if let query = s.firstIndex(where: { $0 == "?" || $0 == "#" }) { s = String(s[..<query]) }
    var parts = s.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    guard parts.count >= 2, var name = parts.popLast(), let owner = parts.popLast() else { return nil }
    if name.hasSuffix(".git") { name = String(name.dropLast(4)) }
    guard !name.isEmpty, !owner.isEmpty else { return nil }
    return (owner, name)
  }

  /// The host in a remote address, nil for a local path: `https://user@Host:443/o/r`,
  /// `ssh://git@host:22/o/r` and `git@host:o/r` all give "host". `ssh` tells whether
  /// it is reached over SSH, where the host may be an alias in `~/.ssh/config`.
  public static func remoteHost(_ remoteURL: String) -> (host: String, ssh: Bool)? {
    let s = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
    var rest: Substring
    var ssh: Bool
    if let scheme = s.range(of: "://") {
      let name = s[..<scheme.lowerBound].lowercased()
      if name == "file" { return nil }
      ssh = name.contains("ssh")
      rest = s[scheme.upperBound...]
      rest = rest.prefix { $0 != "/" }
    } else if s.hasPrefix("["), let close = s.range(of: "]:") {
      ssh = true  // scp-like with a bracketed host: "[::1]:o/r"
      rest = s[...close.lowerBound]
    } else if let colon = s.firstIndex(of: ":"), !s[..<colon].contains("/") {
      ssh = true
      rest = s[..<colon]
    } else {
      return nil
    }
    if let at = rest.lastIndex(of: "@") { rest = rest[rest.index(after: at)...] }
    if rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
      rest = rest[rest.index(after: rest.startIndex)..<close]
    } else if let colon = rest.firstIndex(of: ":") {
      rest = rest[..<colon]
    }
    let host = rest.lowercased()
    return host.isEmpty ? nil : (host, ssh)
  }

  /// `host` as the one GitHub serves it under: GitHub's SSH-over-HTTPS name is github.com.
  public static func canonicalHost(_ host: String) -> String {
    let h = host.lowercased()
    return h == "ssh.github.com" ? "github.com" : h
  }

  /// True when the push address is on another host than the repository the pull request
  /// goes to: the same owner and name there are a different repository.
  public var pushesToOtherHost: Bool {
    guard let pushHost, let base = repository?.host else { return false }
    return Self.canonicalHost(pushHost) != Self.canonicalHost(base)
  }

  /// Owner and name of the repository the branch is pushed to. Nil unless the remote has
  /// exactly one push address and it names a repository.
  public var pushRepository: (owner: String, name: String)? {
    guard pushURLs.count == 1, let path = Self.repositoryPath(remoteURL: pushURLs[0]) else { return nil }
    let resolved = pushRepositoryName?.split(separator: "/").map(String.init)
    if let resolved, resolved.count == 2 { return (resolved[0], resolved[1]) }
    return path
  }

  /// True when `gh` should be asked what the push address's repository is called now: its
  /// owner and name differ from the base repository's, which a fork and a transferred
  /// repository look the same as.
  public var needsPushRepositoryCheck: Bool {
    guard let repository, pushURLs.count == 1, let path = Self.repositoryPath(remoteURL: pushURLs[0]) else {
      return false
    }
    return "\(path.owner)/\(path.name)".lowercased() != repository.nameWithOwner.lowercased()
  }

  /// True when the branch is pushed to the repository the pull request is opened in, false
  /// when it is pushed to another one (a fork). Nil while either is unknown.
  public var pushesToBaseRepository: Bool? {
    guard let repository, let pushed = pushRepository else { return nil }
    if pushesToOtherHost { return false }
    return "\(pushed.owner)/\(pushed.name)".lowercased() == repository.nameWithOwner.lowercased()
  }

  /// The branch as `gh pr create --head` takes it: the name for a branch in the base
  /// repository, `owner:name` for one in a fork. Given explicitly so `gh` can't pick a
  /// differently named upstream branch instead of the one that was pushed.
  public var head: String? {
    guard let branch, let pushed = pushRepository, let same = pushesToBaseRepository else { return nil }
    return same ? branch : "\(pushed.owner):\(branch)"
  }

  /// True when the pull request comes from a fork. `gh pr create --head owner:branch` names
  /// only an owner, which GitHub resolves to that owner's fork in the network, not
  /// necessarily the repository that was pushed to (`alice/mirror` against the real fork
  /// `alice/widget`), and can't name an organization's fork at all. So a fork's pull request
  /// goes through the REST API with the head repository named (`GitHub.createPRAPIArgs`).
  public var headNeedsAPI: Bool { pushesToBaseRepository == false }

  /// On in tests, whose remotes are local bare repositories standing in for GitHub.
  package nonisolated(unsafe) static var acceptsLocalPushes = false

  /// The base branch Create asks for: what is typed, else the repository's default branch.
  /// Before `gh` has answered, the local guess stands in. Empty when there is none.
  public func target(base typed: String) -> String {
    let typed = typed.trimmingCharacters(in: .whitespaces)
    if !typed.isEmpty { return typed }
    if let repository { return repository.defaultBranch ?? "" }
    return base
  }

  /// Why there is nothing Create could safely push, whatever the base: known from the
  /// checkout alone, before `gh` is asked anything.
  public var pushRefusal: String? {
    guard let branch else { return "This checkout is on a detached HEAD. Check out a branch first." }
    if !hasRemote {
      return "This repository has no remote yet. Add a GitHub remote before creating a pull request."
    }
    guard let remote, tip != nil else {
      return "'\(branch)' has no upstream and there is no remote named 'origin', so there is no safe guess where to push it. Run `git push -u <remote> \(branch)` yourself, then try again."
    }
    if pushURLs.count > 1 {
      return "The remote '\(remote)' pushes to \(pushURLs.count) addresses (\(pushURLs.joined(separator: ", "))), so a push would publish '\(branch)' to all of them. Push it yourself, or give '\(remote)' a single push URL, then try again."
    }
    return nil
  }

  /// Why Create can't run with `base` in the Base field. Checked before anything is
  /// pushed. A pull request from the base branch into itself is refused here, because
  /// pushing it would publish the base branch and only then fail on GitHub. The same name
  /// in another repository is fine: a fork's `main` into the upstream's `main`.
  public func refusal(base typed: String) -> String? {
    if let pushRefusal { return pushRefusal }
    guard let branch, let remote else { return nil }
    let target = target(base: typed)
    if repository != nil {
      if target.isEmpty {
        return "GitHub didn't name a default branch for this repository. Type the base branch in the Base field."
      }
      if pushRepository == nil {
        return "Couldn't tell which GitHub repository the remote '\(remote)' pushes to (\(pushURLs.first ?? "no push URL")), so the pull request's branch can't be named."
      }
      // A local path or an address with no readable host can't be the GitHub repository the
      // head names, however its path ends.
      if !Self.acceptsLocalPushes, pushHost == nil || repository?.host == nil {
        return "The remote '\(remote)' pushes to \(pushURLs.first ?? "an address with no host"), which isn't an address on \(repository?.host ?? "GitHub"), so the pull request's branch can't be checked there. Nothing was pushed."
      }
      if pushesToOtherHost, let pushHost, let host = repository?.host {
        return "The remote '\(remote)' pushes to \(pushHost), but the pull request would be opened on \(host). A repository on another host is a different repository, so nothing was pushed."
      }
      // A fork, or the same repository under an old name: only GitHub can say which.
      if needsPushRepositoryCheck, pushRepositoryName == nil {
        let why = pushRepositoryError.map { ": \($0)" } ?? "."
        return "Couldn't ask GitHub which repository the remote '\(remote)' pushes to (\(pushURLs.first ?? "")), so it can't be told apart from a fork\(why)"
      }
    }
    // Unknown counts as the same repository: nothing may be pushed on a guess.
    if branch == target, pushesToBaseRepository != false {
      return "'\(branch)' is the base branch itself. Put this work on its own branch first: a pull request can't go from '\(branch)' into '\(branch)', and pushing it would publish straight to the base."
    }
    return nil
  }

  /// Says up front what Create will do beyond opening the pull request, or why it can't:
  /// the ref and address pushed to, and the repository and branches of the pull request.
  public func note(base typed: String) -> String {
    if let refusal = refusal(base: typed) { return refusal }
    let branch = branch ?? ""
    var destination = destination ?? ""
    if let url = pushURLs.first { destination += " (\(url))" }
    var pullRequest = "the pull request"
    if let repository, let head {
      pullRequest += " in \(repository.nameWithOwner), from \(head) into \(target(base: typed))"
    }
    var s: String
    if needsPush {
      s = "Create pushes '\(branch)' to \(destination) first, then opens \(pullRequest). No other branch is pushed."
    } else if repository != nil {
      s = "'\(branch)' is already on \(destination). Create opens \(pullRequest). Nothing is pushed or merged."
    } else {
      s = "'\(branch)' is already on \(destination). Nothing is pushed or merged."
    }
    if let repositoryError { s += "\n\nCouldn't ask GitHub where the pull request goes: \(repositoryError)" }
    return s
  }

  /// True when `other` is the same push and the same pull request destination the user was
  /// shown.
  public func sameConfirmation(as other: PullRequestDefaults) -> Bool {
    samePush(as: other) && repository == other.repository && pushRepositoryName == other.pushRepositoryName
  }

  /// The local half of `sameConfirmation`: what is pushed, and where to.
  public func samePush(as other: PullRequestDefaults) -> Bool {
    branch == other.branch && tip == other.tip && remote == other.remote && needsPush == other.needsPush
      && pushURLs == other.pushURLs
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
  /// `MergePlan` so the confirmation and the merge can't disagree. `linkedFolder` names the
  /// checkout when it isn't the main one.
  static func baseCheckoutRefusal(
    base: String, current: String?, dirty: Bool, busy: Bool = false, linkedFolder: String? = nil
  ) -> GitError? {
    let folder = linkedFolder ?? "The main checkout"
    // First: a rebase also detaches HEAD, and the reason to give is the rebase.
    if busy {
      return GitError(
        "\(folder) has a merge, rebase or cherry-pick in progress. Finish or abort it there first.")
    }
    guard let current else { return GitError("\(folder) is on a detached HEAD.") }
    guard current == base else {
      if linkedFolder != nil { return GitError("\(folder) is on '\(current)', not '\(base)'.") }
      return GitError(
        "\(folder) is on '\(current)', not '\(base)'. Switch it to '\(base)' (or merge via a pull request); walrus never changes your main checkout's branch."
      )
    }
    if dirty { return GitError("\(folder) has uncommitted changes; commit or stash them first.") }
    return nil
  }

  /// Uncommitted changes to tracked files. Untracked files don't block a merge. Reads
  /// without taking `index.lock` (`isDirty`); the answer is the same.
  ///
  /// Moving a branch leaves its submodules on the commit they had, as Git does, so whoever
  /// checks a finished move passes `submodules: false`.
  static func hasTrackedChanges(_ cwd: String, submodules: Bool = true) -> Bool {
    let r = g(
      cwd, ["--no-optional-locks", "status", "--porcelain", "--untracked-files=no"] + (submodules ? [] : ["--ignore-submodules=all"]))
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
    output(g(cwd, ["--no-optional-locks", "rev-parse", "--verify", "--quiet", rev + "^{commit}"]))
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
      f.baseTip = commitID(main, "refs/heads/\(base)")
      // Counted from the commit, so the number shown belongs to what will be merged.
      if let tip = f.tip, let onto = f.baseTip, !f.isMainCheckout {
        f.ahead = commitsAhead(main, base: onto, branch: tip)
        if f.ahead > 0 {
          switch prospectiveMerge(main, onto: onto, incoming: tip) {
          case .success(let preview): f.conflicts = preview.conflicts
          case .failure(let error): f.checkFailure = error.message
          }
        }
      }
    }
    f.worktreeDirty = isDirty(cwd)
    return MergePlan(f)
  }

  /// Subject line of HEAD's commit, nil in an empty repository. `log.showSignature` would
  /// put GPG's verification lines into the output, and so into the pull request's title.
  public static func lastCommitSubject(_ cwd: String) -> String? {
    output(g(cwd, ["log", "-1", "--no-show-signature", "--format=%s"]))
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
    var pushURLs: [String] = []
    if let remote {
      // After `pushurl` and `url.<base>.pushInsteadOf`: the addresses a push really uses.
      pushURLs = g(cwd, ["remote", "get-url", "--push", "--all", remote]).stdout
        .split(whereSeparator: \.isNewline).map(String.init)
    }
    var d = PullRequestDefaults(
      branch: branch, base: base,
      title: PullRequestDefaults.title(
        lastSubject: lastCommitSubject(cwd), ahead: ahead, threadTitle: threadTitle, branch: branch),
      needsPush: needsPush, hasRemote: !remotes.isEmpty, remote: remote, tip: tip, pushURLs: pushURLs)
    if pushURLs.count == 1, let found = PullRequestDefaults.remoteHost(pushURLs[0]) {
      d.pushHost = found.ssh ? sshHostName(found.host) : found.host
    }
    return d
  }

  /// The host an SSH alias stands for, from `ssh -G`, which reads the configuration and
  /// connects to nothing. `host` itself when ssh can't say.
  static func sshHostName(_ host: String) -> String {
    guard !host.hasPrefix("-") else { return host }
    let r = Shell.run(["ssh", "-G", "--", host], timeout: 5)
    let line = r.stdout.split(whereSeparator: \.isNewline).first { $0.hasPrefix("hostname ") }
    let name = line.map { $0.dropFirst("hostname ".count).trimmingCharacters(in: .whitespaces).lowercased() }
    return r.ok && name?.isEmpty == false ? name! : host
  }

  /// False only when `remote`'s copy of `branch`, as last seen by this repository, is
  /// exactly `tip`. A copy that is ahead of `tip` is not "already pushed": a pull request
  /// from it would carry commits the user never saw here. The comparison is with the branch
  /// of the same name, which is where Create pushes, not with the upstream: a branch cut from
  /// `origin/main` tracks `origin/main`. Only a prefill: Create asks the remote itself
  /// (`remoteBranchTip`).
  static func needsPush(_ cwd: String, tip: String, remote: String, branch: String) -> Bool {
    commitID(cwd, "refs/remotes/\(remote)/\(branch)") != tip
  }

  /// The commit `branch` points at on the remote at `url`, asked of the remote now rather
  /// than read from the last fetch. Nil when the remote has no such branch. Never prompts
  /// (`Git.remote`): a remote that needs credentials nobody stored fails instead.
  package static func remoteBranchTip(_ cwd: String, url: String, branch: String, timeout: TimeInterval = 60)
    -> Result<String?, GitError>
  {
    let ref = "refs/heads/\(branch)"
    let r = remote(cwd, ["ls-remote", "--refs", "--", url, ref], timeout: timeout)
    guard r.ok else { return .failure(fail(r)) }
    // The pattern matches any ref that ends with it, so pick the exact name.
    for line in r.stdout.split(whereSeparator: \.isNewline) {
      let cols = line.split(separator: "\t", maxSplits: 1)
      if cols.count == 2, cols[1] == ref { return .success(String(cols[0])) }
    }
    return .success(nil)
  }

  /// True when `ancestor` is a commit this repository has and `tip` contains it.
  static func contains(_ cwd: String, _ tip: String, ancestor: String) -> Bool {
    commitID(cwd, ancestor) != nil && g(cwd, ["merge-base", "--is-ancestor", ancestor, tip]).ok
  }
}
