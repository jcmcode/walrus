import Foundation

/// What a "Merge into <base>" click would do, worked out before anything changes, or why it can't.
public struct MergePlan: Equatable, Sendable {
  /// Kept separate from the Git calls so the wording and the order of refusals can be tested
  /// without a repository.
  public struct Facts: Equatable, Sendable {
    public var worktree: String
    /// Nil when `worktree` isn't in a Git repository.
    public var mainRepo: String?
    /// `worktree` is the main checkout itself, not a linked one.
    public var isMainCheckout = false
    /// Nil on a detached HEAD.
    public var branch: String?
    public var base: String?
    /// Nil on a detached HEAD.
    public var mainBranch: String?
    /// Tracked files in the main checkout.
    public var mainDirty = false
    /// An unfinished merge, rebase, cherry-pick, revert or bisect in the main checkout.
    public var mainBusy = false
    /// Nil when it can't be read.
    public var tip: String?
    /// Nil when it can't be read.
    public var baseTip: String?
    public var ahead = 0
    /// Uncommitted or untracked files, which are not part of the branch.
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
  /// `branch`'s commit when the plan was read: this, not wherever it points later, is what the
  /// confirmed merge brings in.
  public var tip: String
  /// `base`'s commit when the plan was read. A base that has moved since is a different merge, and
  /// is asked about again.
  public var baseTip: String
  /// Commits on `branch` that `base` doesn't have.
  public var ahead: Int
  public var worktreeDirty: Bool
  public var conflicts: [String]
  /// Nil means the merge can run.
  public var refusal: String?

  public var canMerge: Bool { refusal == nil }

  /// `other` is the merge the user was shown: same branch, target, commits and verdict. Uncommitted
  /// work in the worktree comes and goes while an agent runs and is never merged, so it doesn't
  /// count.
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

  /// Most fundamental first.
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

  /// For the notification feed.
  public var successSummary: String { "Merged '\(branch)' into '\(base)' (\(commits)). Not pushed." }

  private var commits: String { ahead == 1 ? "1 commit" : "\(ahead) commits" }
}

/// As `gh repo view` names it for this checkout. With a fork this is the upstream repository, not
/// the remote the branch is pushed to.
public struct PullRequestRepository: Equatable, Sendable {
  /// "acme/widget".
  public var nameWithOwner: String
  /// Nil when GitHub didn't say (an empty repository).
  public var defaultBranch: String?
  /// Or a GitHub Enterprise host. Nil when gh gave no address.
  public var host: String?

  public init(nameWithOwner: String, defaultBranch: String? = nil, host: String? = nil) {
    self.nameWithOwner = nameWithOwner
    self.defaultBranch = defaultBranch
    self.host = host
  }
}

/// Prefilled fields for the Create Pull Request sheet, and exactly what its Create button does:
/// which commit goes to which branch of which remote, and which repository and branch the pull
/// request is opened against.
public struct PullRequestDefaults: Equatable, Sendable {
  public var branch: String?
  /// A local guess (origin's HEAD, main, master) to prefill the field. For an empty field Create
  /// uses the repository's own default (`target`).
  public var base: String
  public var title: String
  /// Prefilled description (from a single commit's body when ahead == 1).
  public var body: String
  /// `remote` doesn't have `tip` on the branch yet.
  public var needsPush: Bool
  public var hasRemote: Bool
  /// The remote of the branch's upstream, else `origin`. Nil when there is neither: any other
  /// remote would be a guess.
  public var remote: String?
  /// When this was read.
  public var tip: String?
  /// Every address `git push <remote>` writes to. More than one is refused: the push would publish
  /// to all, and only one can be shown.
  public var pushURLs: [String]
  /// Nil until `gh` has been asked (`GitHub.resolveRepository`).
  public var repository: PullRequestRepository?
  public var repositoryError: String?
  /// What GitHub calls the pushed-to repository now, when that differs from the push address
  /// (transferred or renamed). Nil when `gh` couldn't say, or wasn't asked because the address
  /// already names the pull request's repository.
  public var pushRepositoryName: String?
  public var pushRepositoryError: String?
  /// GitHub's `isInOrganization` for the push address's repository, when asked. `gh pr create
  /// --head owner:branch` can't name a branch in an organization's fork, so Create uses the REST
  /// API there (`GitHub.createPRAPIArgs`).
  public var pushOwnerIsOrganization: Bool?
  /// After an SSH alias is resolved (`ssh -G`), lower case. Nil for a local path or an unreadable
  /// host.
  public var pushHost: String?

  public init(
    branch: String?, base: String, title: String, needsPush: Bool, hasRemote: Bool, remote: String? = nil,
    tip: String? = nil, pushURLs: [String] = [], repository: PullRequestRepository? = nil, body: String = ""
  ) {
    self.branch = branch
    self.base = base
    self.title = title
    self.body = body
    self.needsPush = needsPush
    self.hasRemote = hasRemote
    self.remote = remote
    self.tip = tip
    self.pushURLs = pushURLs
    self.repository = repository
  }

  /// Parses the pull request number from a GitHub URL such as `https://github.com/org/repo/pull/42`.
  public static func number(from url: String) -> Int? {
    guard let parsed = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
    let parts = parsed.pathComponents
    guard let i = parts.firstIndex(of: "pull"), parts.indices.contains(i + 1) else { return nil }
    return Int(parts[i + 1])
  }

  /// The upstream's remote when it is one of the repository's (an upstream can also be a local
  /// branch, "."), else `origin`, else nil.
  public static func pushRemote(upstreamRemote: String?, remotes: [String]) -> String? {
    if let upstreamRemote, remotes.contains(upstreamRemote) { return upstreamRemote }
    return remotes.contains("origin") ? "origin" : nil
  }

  /// "origin/feat": the one ref Create pushes to.
  public var destination: String? {
    guard let branch, let remote else { return nil }
    return "\(remote)/\(branch)"
  }

  /// From `https://github.com/acme/widget.git`, `git@github.com:acme/widget.git` or
  /// `ssh://git@host:22/acme/widget`. The host is left out on purpose: an SSH alias
  /// (`git@work:acme/widget`) names the same repository.
  public static func repositoryPath(remoteURL: String) -> (owner: String, name: String)? {
    var s = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
    if let scheme = s.range(of: "://") {
      s = String(s[scheme.upperBound...])
      // Drop "user@host:port".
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

  /// Nil for a local path: `https://user@Host:443/o/r`, `ssh://git@host:22/o/r` and `git@host:o/r`
  /// all give "host". With `ssh` the host may be an alias in `~/.ssh/config`.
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

  /// GitHub's SSH-over-HTTPS name is github.com.
  public static func canonicalHost(_ host: String) -> String {
    let h = host.lowercased()
    return h == "ssh.github.com" ? "github.com" : h
  }

  /// The same owner and name on another host are a different repository.
  public var pushesToOtherHost: Bool {
    guard let pushHost, let base = repository?.host else { return false }
    return Self.canonicalHost(pushHost) != Self.canonicalHost(base)
  }

  /// Nil unless the remote has exactly one push address and it names a repository.
  public var pushRepository: (owner: String, name: String)? {
    guard pushURLs.count == 1, let path = Self.repositoryPath(remoteURL: pushURLs[0]) else { return nil }
    let resolved = pushRepositoryName?.split(separator: "/").map(String.init)
    if let resolved, resolved.count == 2 { return (resolved[0], resolved[1]) }
    return path
  }

  /// The push address's owner and name differ from the base repository's, which a fork and a
  /// transferred repository look the same as: only `gh` can say.
  public var needsPushRepositoryCheck: Bool {
    guard let repository, pushURLs.count == 1, let path = Self.repositoryPath(remoteURL: pushURLs[0]) else {
      return false
    }
    return "\(path.owner)/\(path.name)".lowercased() != repository.nameWithOwner.lowercased()
  }

  /// False when the branch is pushed to another repository (a fork). Nil while either is unknown.
  public var pushesToBaseRepository: Bool? {
    guard let repository, let pushed = pushRepository else { return nil }
    if pushesToOtherHost { return false }
    return "\(pushed.owner)/\(pushed.name)".lowercased() == repository.nameWithOwner.lowercased()
  }

  /// For `gh pr create --head`: the branch name in the base repository, `owner:name` in a fork.
  /// Explicit so `gh` can't pick a differently named upstream branch.
  public var head: String? {
    guard let branch, let pushed = pushRepository, let same = pushesToBaseRepository else { return nil }
    return same ? branch : "\(pushed.owner):\(branch)"
  }

  /// The pull request comes from a fork. `--head owner:branch` names only an owner, which GitHub
  /// resolves to that owner's fork in the network, not necessarily the repository pushed to, and
  /// never to an organization's fork. So the REST API is used with the head repository named
  /// (`GitHub.createPRAPIArgs`).
  public var headNeedsAPI: Bool { pushesToBaseRepository == false }

  /// For tests, whose remotes are local bare repositories.
  package nonisolated(unsafe) static var acceptsLocalPushes = false

  /// What is typed, else the repository's default branch, else (before `gh` answers) the local
  /// guess. Empty when there is none.
  public func target(base typed: String) -> String {
    let typed = typed.trimmingCharacters(in: .whitespaces)
    if !typed.isEmpty { return typed }
    if let repository { return repository.defaultBranch ?? "" }
    return base
  }

  /// Why there is nothing Create could safely push, whatever the base: known from the checkout
  /// alone.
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

  /// Checked before anything is pushed. A pull request from the base branch into itself is refused
  /// here, because pushing would publish the base branch and only then fail. The same name in
  /// another repository is fine (a fork's `main`).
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
      // A local path or unreadable host can't be the GitHub repository the head names, however its
      // path ends.
      if !Self.acceptsLocalPushes, pushHost == nil || repository?.host == nil {
        return "The remote '\(remote)' pushes to \(pushURLs.first ?? "an address with no host"), which isn't an address on \(repository?.host ?? "GitHub"), so the pull request's branch can't be checked there. Nothing was pushed."
      }
      if pushesToOtherHost, let pushHost, let host = repository?.host {
        return "The remote '\(remote)' pushes to \(pushHost), but the pull request would be opened on \(host). A repository on another host is a different repository, so nothing was pushed."
      }
      // A fork, or the same repository under an old name: only GitHub can say.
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

  /// What Create will do beyond opening the pull request (ref and address pushed to, repository and
  /// branches), or why it can't.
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

  /// The same push and pull request destination the user was shown.
  public func sameConfirmation(as other: PullRequestDefaults) -> Bool {
    samePush(as: other) && repository == other.repository && pushRepositoryName == other.pushRepositoryName
  }

  /// The local half of `sameConfirmation`.
  public func samePush(as other: PullRequestDefaults) -> Bool {
    branch == other.branch && tip == other.tip && remote == other.remote && needsPush == other.needsPush
      && pushURLs == other.pushURLs
  }

  /// The last commit's subject only describes the work when the branch has commits of its own;
  /// otherwise the thread title is the better guess.
  public static func title(lastSubject: String?, ahead: Int, threadTitle: String, branch: String?) -> String {
    let subject = lastSubject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if ahead > 0, !subject.isEmpty { return subject }
    let thread = threadTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    if !thread.isEmpty { return thread }
    return subject.isEmpty ? (branch ?? "") : subject
  }
}

extension Git {
  /// `linkedFolder` names the checkout when it isn't the main one.
  package static func baseCheckoutRefusal(
    base: String, current: String?, dirty: Bool, busy: Bool, linkedFolder: String? = nil
  ) -> GitError? {
    let folder = linkedFolder ?? "The main checkout"
    // A rebase also detaches HEAD, and the rebase is the reason to give.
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

  /// Tracked files only: untracked ones don't block a merge. Reads without taking `index.lock`
  /// (`isDirty`).
  ///
  /// Moving a branch leaves its submodules on their commit, so whoever checks a finished move
  /// passes `submodules: false`.
  static func hasTrackedChanges(_ cwd: String, submodules: Bool = true) -> Bool {
    let r = g(
      cwd, ["--no-optional-locks", "status", "--porcelain", "--untracked-files=no"] + (submodules ? [] : ["--ignore-submodules=all"]))
    return !r.ok || !r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// An unfinished merge, rebase, cherry-pick, revert or bisect. Its index can match HEAD, so `git
  /// status` alone doesn't show it.
  static func operationInProgress(_ cwd: String) -> Bool {
    guard let dir = absoluteGitDir(cwd) else { return false }
    return inProgressOperations.contains { FileManager.default.fileExists(atPath: dir + "/" + $0) }
  }

  static func absoluteGitDir(_ cwd: String) -> String? {
    let r = g(cwd, ["rev-parse", "--absolute-git-dir"])
    let s = r.stdout.trimmingCharacters(in: .newlines)
    return r.ok && !s.isEmpty ? s : nil
  }

  /// Full id, nil when `rev` doesn't name a commit.
  static func commitID(_ cwd: String, _ rev: String) -> String? {
    output(g(cwd, ["--no-optional-locks", "rev-parse", "--verify", "--quiet", rev + "^{commit}"]))
  }

  /// Changes nothing. Synchronous: call off the main thread.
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
      // Counted from the commit, so the number belongs to what will be merged.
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

  /// Nil in an empty repository. `log.showSignature` would put GPG's verification lines into the
  /// pull request's title.
  public static func lastCommitSubject(_ cwd: String) -> String? {
    output(g(cwd, ["log", "-1", "--no-show-signature", "--format=%s"]))
  }

  /// Commit body for prefilling a single-commit PR description.
  public static func lastCommitBody(_ cwd: String) -> String? {
    output(g(cwd, ["log", "-1", "--no-show-signature", "--format=%b"]))
  }

  /// Reads only. Synchronous.
  public static func pullRequestDefaults(_ cwd: String, threadTitle: String) -> PullRequestDefaults {
    let branch = currentBranch(cwd)
    let base = baseBranch(cwd) ?? ""
    var ahead = 0
    if let branch, !base.isEmpty, branch != base {
      // A stale local base overstates what is new.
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
      needsPush: needsPush, hasRemote: !remotes.isEmpty, remote: remote, tip: tip, pushURLs: pushURLs,
      body: ahead == 1 ? (lastCommitBody(cwd) ?? "") : "")
    if pushURLs.count == 1, let found = PullRequestDefaults.remoteHost(pushURLs[0]) {
      d.pushHost = found.ssh ? sshHostName(found.host) : found.host
    }
    return d
  }

  /// From `ssh -G`, which connects to nothing. `host` itself when ssh can't say.
  static func sshHostName(_ host: String) -> String {
    guard !host.hasPrefix("-") else { return host }
    let r = Shell.run(["ssh", "-G", "--", host], timeout: 5)
    let line = r.stdout.split(whereSeparator: \.isNewline).first { $0.hasPrefix("hostname ") }
    let name = line.map { $0.dropFirst("hostname ".count).trimmingCharacters(in: .whitespaces).lowercased() }
    return r.ok && name?.isEmpty == false ? name! : host
  }

  /// False only when the last seen copy of `branch` on `remote` is exactly `tip`: a pull request
  /// from one that is ahead would carry commits the user never saw. Compares the branch of the same
  /// name, where Create pushes, not the upstream: a branch cut from `origin/main` tracks
  /// `origin/main`. Only a prefill: Create asks the remote itself (`remoteBranchTip`).
  static func needsPush(_ cwd: String, tip: String, remote: String, branch: String) -> Bool {
    commitID(cwd, "refs/remotes/\(remote)/\(branch)") != tip
  }

  /// Asked of the remote now, not read from the last fetch. Nil when it has no such branch. Never
  /// prompts: missing credentials fail instead.
  package static func remoteBranchTip(_ cwd: String, url: String, branch: String, timeout: TimeInterval = 60)
    -> Result<String?, GitError>
  {
    let ref = "refs/heads/\(branch)"
    let r = remote(cwd, ["ls-remote", "--refs", "--", url, ref], timeout: timeout)
    guard r.ok else { return .failure(fail(r)) }
    // The pattern matches any ref that ends with it.
    for line in r.stdout.split(whereSeparator: \.isNewline) {
      let cols = line.split(separator: "\t", maxSplits: 1)
      if cols.count == 2, cols[1] == ref { return .success(String(cols[0])) }
    }
    return .success(nil)
  }

  /// False too when this repository lacks `ancestor`.
  static func contains(_ cwd: String, _ tip: String, ancestor: String) -> Bool {
    commitID(cwd, ancestor) != nil && g(cwd, ["merge-base", "--is-ancestor", ancestor, tip]).ok
  }
}

// MARK: - Pull request drafts

public struct PullRequestDraft: Codable, Equatable, Sendable {
  public var title: String
  public var body: String
  public var base: String
  public var draft: Bool

  public init(title: String = "", body: String = "", base: String = "", draft: Bool = false) {
    self.title = title
    self.body = body
    self.base = base
    self.draft = draft
  }

  public var isEmpty: Bool {
    title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !draft
  }
}

/// Unsent pull request text keyed by checkout and branch, kept on disk so closing the sheet
/// doesn't discard what the user wrote.
public final class PullRequestDraftStore: @unchecked Sendable {
  private let url: URL?
  private let lock = NSLock()
  private let queue = DispatchQueue(label: "walrus.pr-drafts")
  private var drafts: [String: PullRequestDraft]

  /// Nil keeps drafts in memory only.
  public init(url: URL?) {
    self.url = url
    let raw = url.flatMap { try? Data(contentsOf: $0) }
      .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
    var loaded: [String: PullRequestDraft] = [:]
    var pruned = false
    let fm = FileManager.default
    for (key, value) in raw {
      guard JSONSerialization.isValidJSONObject(value),
        let data = try? JSONSerialization.data(withJSONObject: value),
        let decoded = try? JSONDecoder().decode(PullRequestDraft.self, from: data)
      else { continue }
      // Prune entries whose checkout folder is gone so a later worktree won't inherit stale text.
      if url != nil, let sep = key.firstIndex(of: "\0") {
        let folder = String(key[..<sep])
        if !fm.fileExists(atPath: folder) {
          pruned = true
          continue
        }
      }
      loaded[key] = decoded
    }
    drafts = loaded
    if pruned { save() }
  }

  private static func key(cwd: String, branch: String) -> String {
    "\(Git.canonicalPath(cwd))\0\(branch)"
  }

  public func draft(cwd: String, branch: String) -> PullRequestDraft? {
    guard !branch.isEmpty else { return nil }
    return lock.withLock { drafts[Self.key(cwd: cwd, branch: branch)] }
  }

  public func set(_ draft: PullRequestDraft?, cwd: String, branch: String) {
    guard !branch.isEmpty else { return }
    let key = Self.key(cwd: cwd, branch: branch)
    let kept = draft.flatMap { $0.isEmpty ? nil : $0 }
    let changed = lock.withLock {
      guard drafts[key] != kept else { return false }
      drafts[key] = kept
      return true
    }
    if changed { save() }
  }

  private func save() {
    guard let url else { return }
    queue.async { [self] in
      guard let data = try? JSONEncoder().encode(lock.withLock { drafts }) else { return }
      try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? data.write(to: url, options: .atomic)
    }
  }

  public func flush() { queue.sync {} }
}
