import Foundation

// Creating a pull request, and turning a failing CI run into a prompt for the agent.
// Everything that shapes a `gh` command line or reads its output is a pure function, so the
// tests never need a remote.

// MARK: - Create a pull request

extension GitHub {
  /// `gh pr create` with every field given, so gh never opens an editor or prompts. Nothing
  /// is added to the body. Without `head`, gh takes the current branch and looks for where
  /// it was pushed, which can be an upstream branch of another name; Create always gives it.
  /// `repo` ("[host/]owner/name") is the repository `gh repo view` named when Create checked,
  /// so gh can't settle on another one now. With it gh infers nothing from the checkout,
  /// which is why `head` must come with it (`owner:branch` for a fork).
  package static func createPRArgs(
    title: String, body: String, base: String?, draft: Bool, head: String? = nil, repo: String? = nil
  ) -> [String] {
    var args = ["gh", "pr", "create"]
    if let repo, !repo.isEmpty { args += ["--repo", repo] }
    args += ["--title", title, "--body", body]
    if let base = base?.trimmingCharacters(in: .whitespaces), !base.isEmpty { args += ["--base", base] }
    if let head, !head.isEmpty { args += ["--head", head] }
    if draft { args.append("--draft") }
    return args
  }

  /// The PR link gh prints on success, and after "a pull request … already exists".
  package static func pullRequestURL(in output: String) -> String? {
    output.split(whereSeparator: { $0.isWhitespace }).map(String.init)
      .last { $0.hasPrefix("https://") && $0.contains("/pull/") }
  }

  /// Friendly reasons for the failures specific to opening a PR; the rest go through
  /// `GitHubErrors.classify`.
  package static func createPRError(_ r: Shell.Result) -> GitHubError {
    let s = r.stderr.lowercased()
    if s.contains("a pull request already exists") {
      return GitHubError("A pull request for this branch is already open. Find it on GitHub.")
    }
    if s.contains("no commits between") {
      return GitHubError("This branch has no commits that the base branch doesn't already have.")
    }
    if s.contains("must first push the current branch") || s.contains("head sha can't be blank")
      || s.contains("head ref must be a branch")
    {
      return GitHubError("The branch isn't on GitHub yet. Push it, then try again.")
    }
    if s.contains("base ref must be a branch") || (s.contains("base") && s.contains("invalid")) {
      return GitHubError("GitHub doesn't have that base branch. Check the Base field.")
    }
    if s.contains("resource not accessible") || s.contains("does not have the correct permissions")
      || s.contains("must be a collaborator")
    {
      return GitHubError(
        "Your GitHub account can't open a pull request on this repository. If it isn't yours, fork it (`gh repo fork --remote`) and push the branch to the fork."
      )
    }
    return GitHubErrors.classify(r)
  }

  /// What to tell the user when the push before a PR fails. A missing remote and a remote
  /// you can't write to (someone else's repository) both have a next step worth naming.
  package static func pushErrorForPR(_ message: String) -> String {
    let s = message.lowercased()
    if s.contains("no git remote configured") {
      return "This repository has no remote, so there is nowhere to open a pull request. Add a GitHub remote first."
    }
    if (s.contains("permission to") && s.contains("denied")) || s.contains("error: 403")
      || s.contains("write access to repository not granted")
    {
      return "You can't push to this remote. If the repository isn't yours, fork it (`gh repo fork --remote`), then try again."
    }
    // Asked without a terminal or askpass (`Git.remote`), so these mean "needs something
    // only the user can give" rather than "wrong password".
    if s.contains("host key verification failed") || s.contains("no matching host key")
      || s.contains("remote host identification has changed")
    {
      return "SSH doesn't trust the remote's host key yet, and Walrus never accepts one for you, so nothing was pushed. Connect once from a terminal (for example `ssh -T git@github.com`), check the key it shows, then try again."
    }
    if s.contains("authentication failed") || s.contains("could not read username")
      || s.contains("could not read password") || s.contains("terminal prompts disabled")
      || s.contains("askpass") || s.contains("permission denied (publickey")
    {
      return "Git needs to sign in to the remote and Walrus can't ask you for a password or passphrase, so nothing was pushed. Run `gh auth login` and `gh auth setup-git` for HTTPS, or `ssh-add` to load your SSH key, then try again."
    }
    if s.contains("walrus: timed out") {
      return "The remote didn't answer in time, so nothing was pushed. Check your connection, or run `git ls-remote` on the remote in a terminal to see what it is waiting for."
    }
    if s.contains("[rejected]") || s.contains("non-fast-forward") || s.contains("fetch first") {
      return "The remote's copy of the branch has commits this one doesn't, so nothing was pushed. Fetch and look at them, then try again."
    }
    let first = message.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
    return "Push failed: \(first ?? "unknown error")"
  }

  /// The `gh` calls behind Create Pull Request, replaceable so the tests never run `gh`.
  package struct PRTools: Sendable {
    package var installed: @Sendable () -> Bool
    package var run: @Sendable (_ args: [String], _ cwd: String) -> Shell.Result

    package init(
      installed: @escaping @Sendable () -> Bool,
      run: @escaping @Sendable (_ args: [String], _ cwd: String) -> Shell.Result
    ) {
      self.installed = installed
      self.run = run
    }

    package static let live = PRTools(
      installed: { Shell.which("gh") != nil }, run: { Shell.run($0, cwd: $1, timeout: 60) })
  }

  /// Asked before anything is pushed: it only succeeds when `gh` is signed in and can find
  /// this checkout's repository on GitHub, which is what `gh pr create` needs afterwards.
  /// The answer is the repository the pull request is opened in and its default branch.
  package static let repoCheckArgs = ["gh", "repo", "view", "--json", "nameWithOwner,defaultBranchRef,url"]

  /// Reads `repoCheckArgs`' output. Nil when it doesn't name a repository.
  package static func parseRepository(_ json: String) -> PullRequestRepository? {
    guard let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
      let name = o["nameWithOwner"] as? String, name.split(separator: "/").count == 2
    else { return nil }
    let branch = (o["defaultBranchRef"] as? [String: Any])?["name"] as? String
    let host = (o["url"] as? String).flatMap { URL(string: $0)?.host }
    return PullRequestRepository(
      nameWithOwner: name, defaultBranch: branch?.isEmpty == false ? branch : nil, host: host)
  }

  /// `--repo` for `repository`: with its host when gh gave one, so a GitHub Enterprise
  /// repository isn't looked up on github.com.
  package static func repoArg(_ repository: PullRequestRepository) -> String {
    (repository.host.map { "\($0)/" } ?? "") + repository.nameWithOwner
  }

  /// Asks GitHub what the repository a push address names is called now. It follows a
  /// transfer or a rename, so a stale address isn't taken for a fork.
  /// Also asks whether an organization owns it (`PullRequestDefaults.pushOwnerIsOrganization`).
  package static func pushRepoCheckArgs(owner: String, name: String, host: String?) -> [String] {
    ["gh", "repo", "view", (host.map { "\($0)/" } ?? "") + "\(owner)/\(name)", "--json", "nameWithOwner,isInOrganization"]
  }

  /// `isInOrganization` out of `pushRepoCheckArgs`' answer, nil when it isn't there.
  package static func parseIsInOrganization(_ json: String) -> Bool? {
    let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
    return o?["isInOrganization"] as? Bool
  }

  /// Asks GitHub for the root of a repository's fork network (`source`, or the repository
  /// itself when it isn't a fork). A pull request can only come from the same network.
  package static func networkArgs(host: String?, owner: String, name: String) -> [String] {
    ["gh", "api"] + (host.map { ["--hostname", $0] } ?? [])
      + ["repos/\(owner)/\(name)", "--jq", ".source.full_name // .full_name"]
  }

  /// Opens a pull request from `head` (`owner:branch`) through the REST API, which accepts
  /// an organization as the owner where `gh pr create --head` doesn't
  /// (https://github.com/cli/cli/issues/10093). `-f` passes every text as a plain string, so
  /// a title starting with `@` isn't read as a file. `head_repo` is only sent when both
  /// repositories have the same owner, the one case GitHub needs it for. Prints the new pull
  /// request's address.
  package static func createPRAPIArgs(
    repository: PullRequestRepository, title: String, body: String, base: String, head: String, headRepo: String?,
    draft: Bool
  ) -> [String] {
    var args = ["gh", "api", "--method", "POST"] + (repository.host.map { ["--hostname", $0] } ?? [])
    args += ["repos/\(repository.nameWithOwner)/pulls", "-f", "title=\(title)", "-f", "body=\(body)"]
    args += ["-f", "base=\(base)", "-f", "head=\(head)"]
    // Always named, so the owner in `head` can't resolve to another of that owner's
    // repositories. GitHub takes the name alone; the owner is `head`'s.
    let parts = headRepo?.split(separator: "/").map(String.init) ?? []
    if parts.count == 2 { args += ["-f", "head_repo=\(parts[1])"] }
    args += ["-F", "draft=\(draft)", "--jq", ".html_url"]
    return args
  }

  /// Asks GitHub for one branch of the base repository. It answers 404 for a branch that
  /// isn't there, which is how a mistyped Base is caught before the push.
  package static func branchCheckArgs(_ repository: PullRequestRepository, branch: String) -> [String] {
    let path = branch.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? branch
    return ["gh", "api", "--silent"] + (repository.host.map { ["--hostname", $0] } ?? [])
      + ["repos/\(repository.nameWithOwner)/branches/\(path)"]
  }

  /// Fills in where the pull request goes (`PullRequestDefaults.repository`), or why `gh`
  /// couldn't say. One read-only `gh` call. Synchronous: call off the main thread.
  public static func resolveRepository(_ defaults: PullRequestDefaults, cwd: String) -> PullRequestDefaults {
    resolveRepository(defaults, cwd: cwd, tools: .live)
  }

  package static func resolveRepository(_ defaults: PullRequestDefaults, cwd: String, tools: PRTools)
    -> PullRequestDefaults
  {
    var d = defaults
    switch repository(cwd: cwd, tools: tools) {
    case .success(let r):
      d.repository = r
      d.repositoryError = nil
    case .failure(let e):
      d.repository = nil
      d.repositoryError = e.message
    }
    resolvePushRepository(&d, cwd: cwd, tools: tools)
    return d
  }

  /// Fills `pushRepositoryName` when the push address and the base repository have different
  /// names. A failed answer leaves it nil with `pushRepositoryError` set, and Create refuses
  /// (`PullRequestDefaults.refusal`): telling a fork from a moved repository is GitHub's call.
  private static func resolvePushRepository(_ d: inout PullRequestDefaults, cwd: String, tools: PRTools) {
    d.pushRepositoryName = nil
    d.pushRepositoryError = nil
    d.pushOwnerIsOrganization = nil
    guard d.needsPushRepositoryCheck, !d.pushesToOtherHost, let repository = d.repository, let path = d.pushRepository
    else { return }
    let r = tools.run(pushRepoCheckArgs(owner: path.owner, name: path.name, host: repository.host), cwd)
    guard r.ok, let found = parseRepository(r.stdout) else {
      d.pushRepositoryError = r.ok ? "GitHub didn't name it." : GitHubErrors.classify(r).message
      return
    }
    d.pushRepositoryName = found.nameWithOwner
    d.pushOwnerIsOrganization = parseIsInOrganization(r.stdout)
  }

  private static func repository(cwd: String, tools: PRTools) -> Result<PullRequestRepository, GitHubError> {
    guard tools.installed() else { return .failure(GitHubErrors.ghMissing) }
    let check = tools.run(repoCheckArgs, cwd)
    guard check.ok else { return .failure(GitHubErrors.classify(check)) }
    guard let repository = parseRepository(check.stdout) else {
      return .failure(GitHubError("The GitHub CLI didn't say which repository this checkout belongs to."))
    }
    return .success(repository)
  }

  /// Opens a PR for `head` (already pushed) from `repo` and returns its URL.
  package static func createPR(
    repo: String, title: String, body: String, base: String?, draft: Bool, head: String? = nil,
    repository: String? = nil, tools: PRTools = .live
  ) -> Result<String, GitHubError> {
    guard tools.installed() else { return .failure(GitHubErrors.ghMissing) }
    let r = tools.run(
      createPRArgs(title: title, body: body, base: base, draft: draft, head: head, repo: repository), repo)
    if let url = pullRequestURL(in: r.stdout + "\n" + r.stderr) { return .success(url) }
    if r.ok { return .success("") }
    return .failure(createPRError(r))
  }

  /// The sheet's Create button. `confirmed` is what the sheet showed. Order matters:
  /// 1. Read the checkout again and ask `gh` again which repository the pull request goes
  ///    to. A different branch, commit, push address or repository goes back as `.changed`
  ///    for the user to look at, and nothing runs.
  /// 2. Check everything that can make the pull request fail without writing: there is one
  ///    address to push to, the base is a branch that exists in that repository (an empty
  ///    field means its default branch), and the branch isn't that base.
  /// 3. Only then push that one commit to that one branch, and open the pull request with
  ///    the base and the head both named, so `gh` chooses neither.
  /// Synchronous: call off the main thread.
  public static func createPullRequest(
    cwd: String, confirmed: PullRequestDefaults, title: String, body: String, base: String, draft: Bool
  ) -> PullRequestOutcome {
    createPullRequest(
      cwd: cwd, confirmed: confirmed, title: title, body: body, base: base, draft: draft, tools: .live)
  }

  package static func createPullRequest(
    cwd: String, confirmed: PullRequestDefaults, title: String, body: String, base: String, draft: Bool,
    tools: PRTools
  ) -> PullRequestOutcome {
    var now = Git.pullRequestDefaults(cwd, threadTitle: "")
    now.title = confirmed.title
    // Whether a push is needed is compared last, with the remote's live answer: the
    // checkout's guess comes from the last fetch.
    func same(_ compare: (PullRequestDefaults) -> Bool) -> Bool {
      var probe = now
      probe.needsPush = confirmed.needsPush
      return compare(probe)
    }
    // The local half first: it costs no network, and `gh` isn't asked about a checkout
    // that has to be looked at again anyway.
    guard same({ $0.samePush(as: confirmed) }) else {
      // Same remote, same repository: the sheet keeps showing where the pull request goes.
      if now.remote == confirmed.remote, now.pushURLs == confirmed.pushURLs {
        now.repository = confirmed.repository
        now.pushRepositoryName = confirmed.pushRepositoryName
      }
      return .changed(now)
    }
    // Not yet the base-branch rule: whether 'main' into 'main' is a mistake depends on the
    // repository, which only `gh` knows.
    if let refusal = now.pushRefusal { return .failed(GitHubError(refusal)) }

    switch repository(cwd: cwd, tools: tools) {
    case .failure(let e): return .failed(e)
    case .success(let r): now.repository = r
    }
    resolvePushRepository(&now, cwd: cwd, tools: tools)
    // The destination the sheet showed, or it is shown now and Create is pressed again.
    guard same({ $0.sameConfirmation(as: confirmed) }) else { return .changed(now) }
    if let refusal = now.refusal(base: base) { return .failed(GitHubError(refusal)) }
    guard let branch = now.branch, let remote = now.remote, let tip = now.tip, let repository = now.repository,
      let head = now.head
    else { return .failed(GitHubError("Couldn't read this checkout's branch.")) }
    let target = now.target(base: base)
    if target != repository.defaultBranch {
      let found = tools.run(branchCheckArgs(repository, branch: target), cwd)
      if !found.ok {
        if found.stderr.contains("HTTP 404") {
          return .failed(
            GitHubError(
              "\(repository.nameWithOwner) has no branch named '\(target)', so nothing was pushed. Check the Base field."))
        }
        return .failed(GitHubErrors.classify(found))
      }
    }

    // Whether to push is the remote's answer now, not the last fetch's: the pull request
    // is for the confirmed commit, so the branch there must end up exactly at it. Asked of,
    // and pushed to, the one address that was shown and checked (`pushRefusal` allows one).
    guard let url = now.pushURLs.first else { return .failed(GitHubError("Couldn't read where '\(remote)' pushes to.")) }
    // A fork must be in the base repository's network, or GitHub opens the pull request from
    // another repository of the same owner, or refuses after the push.
    if now.pushesToBaseRepository == false, let pushed = now.pushRepository {
      func root(_ owner: String, _ name: String) -> Result<String, GitHubError> {
        let r = tools.run(networkArgs(host: repository.host, owner: owner, name: name), cwd)
        let s = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return r.ok && !s.isEmpty ? .success(s.lowercased()) : .failure(GitHubErrors.classify(r))
      }
      let parts = repository.nameWithOwner.split(separator: "/").map(String.init)
      switch (root(pushed.owner, pushed.name), root(parts.first ?? "", parts.last ?? "")) {
      case (.success(let fork), .success(let base)) where fork == base: break
      case (.success, .success):
        return .failed(
          GitHubError(
            "\(pushed.owner)/\(pushed.name), where '\(remote)' pushes, isn't a fork of \(repository.nameWithOwner), so a pull request can't come from it. Nothing was pushed. Push the branch to your fork of \(repository.nameWithOwner), then try again."
          ))
      case (.failure(let e), _), (_, .failure(let e)):
        return .failed(
          GitHubError("Couldn't ask GitHub whether \(pushed.owner)/\(pushed.name) is a fork of \(repository.nameWithOwner), so nothing was pushed. \(e.message)"))
      }
    }
    // The check and the push go to `url` and nowhere else.
    let routed = Git.rewrittenURLs(cwd, url)
    if routed.fetch != url || routed.push != url {
      let elsewhere = routed.push != url ? routed.push : routed.fetch
      return .failed(
        GitHubError(
          "A `url.<…>.insteadOf` or `pushInsteadOf` rule in your Git config sends \(url) to \(elsewhere), so Create can't push where the sheet says. Nothing was pushed. Push the branch yourself, or narrow the rule, then try again."
        ))
    }
    switch Git.remoteBranchTip(cwd, url: url, branch: branch) {
    case .failure(let e):
      return .failed(GitHubError(pushErrorForPR(e.message)))
    case .success(let there) where there == tip:
      now.needsPush = false
    case .success(let there):
      if let there, !Git.contains(cwd, tip, ancestor: there) {
        return .failed(
          GitHubError(
            "\(remote)/\(branch) has commits that '\(branch)' doesn't (it is at \(there.prefix(8))), so a pull request from it would include work you haven't seen here. Nothing was pushed. Fetch and look at them, then try again."
          ))
      }
      now.needsPush = true
    }
    // The sheet said it would push, or that nothing would be pushed. If the remote says
    // otherwise, it is shown again before anything is written.
    guard now.needsPush == confirmed.needsPush else { return .changed(now) }
    if now.needsPush {
      // Not forced: if the branch moves on the remote before this lands, the push is refused.
      if case .failure(let e) = Git.pushForPullRequest(cwd, branch: branch, tip: tip, remote: remote, url: url) {
        return .failed(GitHubError(pushErrorForPR(e.message)))
      }
    }
    // The pull request is opened from GitHub's copy of the branch: it must be the confirmed
    // commit, whatever the push address was.
    if let pushed = now.pushRepository {
      if let refusal = verifyHead(repository: repository, owner: pushed.owner, name: pushed.name, branch: branch, tip: tip, cwd: cwd, tools: tools, pushed: now.needsPush) {
        return .failed(refusal)
      }
    }
    if now.headNeedsAPI {
      let pushed = now.pushRepository.map { "\($0.owner)/\($0.name)" }
      let r = tools.run(
        createPRAPIArgs(
          repository: repository, title: title, body: body, base: target, head: head, headRepo: pushed, draft: draft),
        cwd)
      if r.ok, let url = pullRequestURL(in: r.stdout) { return .created(url) }
      if r.ok { return .created("") }
      return .failed(createPRError(Shell.Result(status: r.status, stdout: "", stderr: r.stderr + "\n" + r.stdout)))
    }
    switch createPR(
      repo: cwd, title: title, body: body, base: target, draft: draft, head: head, repository: repoArg(repository),
      tools: tools)
    {
    case .success(let url): return .created(url)
    case .failure(let e): return .failed(e)
    }
  }
}

extension GitHub {
  /// Asks GitHub which commit a branch of `owner/name` is at.
  package static func headCheckArgs(host: String?, owner: String, name: String, branch: String) -> [String] {
    let path = branch.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? branch
    return ["gh", "api"] + (host.map { ["--hostname", $0] } ?? [])
      + ["repos/\(owner)/\(name)/git/ref/heads/\(path)", "--jq", ".object.sha"]
  }

  /// Nil when GitHub's `owner/name` has `branch` at `tip`; otherwise why no pull request is
  /// opened. Asked a few times over a couple of seconds after a push, which GitHub can take
  /// a moment to show.
  fileprivate static func verifyHead(
    repository: PullRequestRepository, owner: String, name: String, branch: String, tip: String, cwd: String,
    tools: PRTools, pushed: Bool
  ) -> GitHubError? {
    var seen = ""
    var last = Shell.Result(status: 0, stdout: "", stderr: "")
    for attempt in 0..<3 {
      if attempt > 0 { Thread.sleep(forTimeInterval: 1) }
      last = tools.run(headCheckArgs(host: repository.host, owner: owner, name: name, branch: branch), cwd)
      seen = last.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      if last.ok, seen == tip { return nil }
    }
    let done = pushed ? "The branch was pushed, but no" : "No"
    if last.ok, !seen.isEmpty {
      return GitHubError(
        "On GitHub, \(owner)/\(name)'s '\(branch)' is at \(seen.prefix(8)), not the commit that was checked (\(tip.prefix(8))). \(done) pull request was opened: check where the remote pushes to.")
    }
    if last.stderr.contains("HTTP 404") || last.ok {
      return GitHubError(
        "GitHub has no branch '\(branch)' in \(owner)/\(name). \(done) pull request was opened: the push may have gone to another repository. Check where the remote pushes to.")
    }
    return GitHubError("Couldn't ask GitHub which commit '\(branch)' is at, so no pull request was opened. \(GitHubErrors.classify(last).message)")
  }
}

/// How the sheet's Create button ended.
public enum PullRequestOutcome: Sendable {
  /// The pull request's URL, empty when `gh` didn't print one.
  case created(String)
  /// The checkout no longer matches what the sheet showed. Nothing was pushed or created;
  /// this is what it looks like now.
  case changed(PullRequestDefaults)
  case failed(GitHubError)
}

// MARK: - CI checks

/// One row of `gh pr checks`.
public struct PRCheck: Equatable, Sendable, Identifiable {
  public enum Outcome: String, Sendable { case failing, pending, passing, skipped }

  public var name: String
  /// gh's word: SUCCESS, FAILURE, IN_PROGRESS, …
  public var state: String
  public var link: String
  public var workflow: String

  public init(name: String, state: String, link: String = "", workflow: String = "") {
    self.name = name
    self.state = state
    self.link = link
    self.workflow = workflow
  }

  public var id: String { "\(workflow)\u{1}\(name)\u{1}\(link)" }

  /// Same grouping as the PR badge's roll-up (`GitHub.summarize`), plus skipped.
  public var outcome: Outcome {
    switch state.uppercased() {
    case "FAILURE", "ERROR", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE", "FAIL":
      .failing
    case "SUCCESS", "NEUTRAL", "STALE", "PASS": .passing
    case "SKIPPED", "SKIPPING": .skipped
    default: .pending
    }
  }

  /// "CI / build" when the workflow adds something to the job name.
  public var displayName: String {
    workflow.isEmpty || workflow == name ? name : "\(workflow) / \(name)"
  }

  /// The Actions run behind this check, nil for checks reported by other services.
  public var runID: String? { CIFailures.runID(fromLink: link) }
}

extension GitHub {
  /// Fetched only when the user opens the checks list, never by the poll.
  package static func checksArgs(number: Int) -> [String] {
    ["gh", "pr", "checks", String(number), "--json", "name,state,link,workflow"]
  }

  package static func failedLogArgs(runID: String) -> [String] {
    ["gh", "run", "view", runID, "--log-failed"]
  }

  /// Parse `gh pr checks --json name,state,link,workflow`, failures first, in gh's order
  /// within each group. Nil when the text isn't that JSON.
  package static func parseChecks(_ json: String) -> [PRCheck]? {
    guard let arr = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [Any] else { return nil }
    let checks = arr.compactMap { v -> PRCheck? in
      guard let o = v as? [String: Any], let name = o["name"] as? String, !name.isEmpty else { return nil }
      return PRCheck(
        name: name, state: o["state"] as? String ?? "", link: o["link"] as? String ?? "",
        workflow: o["workflow"] as? String ?? "")
    }
    let order: [PRCheck.Outcome] = [.failing, .pending, .passing, .skipped]
    return order.flatMap { o in checks.filter { $0.outcome == o } }
  }

  /// `gh pr checks` exits non-zero when checks fail (1) or are still running (8) and still
  /// prints the list, so the output decides, not the status.
  package static func checksResult(_ r: Shell.Result) -> Result<[PRCheck], GitHubError> {
    if let checks = parseChecks(r.stdout) { return .success(checks) }
    let s = r.stderr.lowercased()
    if s.contains("no checks reported") { return .success([]) }
    if s.contains("unknown flag: --json") {
      return .failure(GitHubError("This GitHub CLI is too old to list checks. Update it with `brew upgrade gh`."))
    }
    if r.ok { return .success([]) }
    return .failure(GitHubErrors.classify(r))
  }

  /// Synchronous: call off the main thread.
  public static func checks(repo: String, number: Int) -> Result<[PRCheck], GitHubError> {
    guard Shell.which("gh") != nil else { return .failure(GitHubErrors.ghMissing) }
    return checksResult(Shell.run(checksArgs(number: number), cwd: repo, timeout: 30))
  }

  /// End of the log of the failed steps of one Actions run. A failed run can print hundreds
  /// of megabytes, so only the last `CIFailures.rawLogCap` bytes are ever held, and `fetch`
  /// can stop the download. Synchronous: call off the main thread.
  public static func failedLog(repo: String, runID: String, fetch: CILogFetch = CILogFetch())
    -> Result<String, GitHubError>
  {
    guard Shell.which("gh") != nil else { return .failure(GitHubErrors.ghMissing) }
    let r = CIFailures.runKeepingTail(
      failedLogArgs(runID: runID), cwd: repo, timeout: 90, keep: CIFailures.rawLogCap, fetch: fetch)
    if r.ok { return .success(r.stdout) }
    return .failure(GitHubErrors.classify(r))
  }

  /// The failed runs' logs, one `gh run view --log-failed` at a time. Nil when `fetch` was
  /// cancelled: the run being read is terminated and the rest are never started.
  public static func failedLogs(repo: String, checks: [PRCheck], fetch: CILogFetch) -> [CIFailures.RunLog]? {
    failedLogs(runIDs: CIFailures.runIDs(checks), fetch: fetch) {
      failedLog(repo: repo, runID: $0, fetch: fetch)
    }
  }

  package static func failedLogs(
    runIDs: [String], fetch: CILogFetch, read: (String) -> Result<String, GitHubError>
  ) -> [CIFailures.RunLog]? {
    var logs: [CIFailures.RunLog] = []
    for id in runIDs {
      if fetch.isCancelled { return nil }
      switch read(id) {
      case .success(let log): logs.append(CIFailures.RunLog(runID: id, log: log))
      case .failure(let e): logs.append(CIFailures.RunLog(runID: id, error: e.message))
      }
    }
    return fetch.isCancelled ? nil : logs
  }
}

/// Lets the checks popover stop a log download it no longer wants: `cancel()` terminates
/// the `gh` process being read and keeps the remaining runs from starting.
public final class CILogFetch: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false
  private var process: Process?

  public init() {}

  public var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return cancelled
  }

  public func cancel() {
    lock.lock()
    cancelled = true
    let p = process
    lock.unlock()
    if let p, p.isRunning { p.terminate() }
  }

  /// Registers the running process, or forgets it with nil. False when already cancelled.
  func adopt(_ p: Process?) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    process = p
    return !cancelled
  }
}

extension CIFailures {
  /// Bytes of one run's raw log kept while it downloads. Raw lines repeat the job, step
  /// and a timestamp, so this is several times what `logBudget` can use after compacting.
  public static let rawLogCap = 256_000
  /// Bytes of `gh`'s error output kept. Its messages are a line or two.
  static let diagnosticsCap = 8_000

  /// The last `limit` bytes of a stream, never holding more than about twice that.
  private final class TailBuffer {
    private var data = Data()
    private let limit: Int
    private(set) var dropped = false
    init(limit: Int) { self.limit = max(0, limit) }

    func append(_ chunk: Data) {
      data.append(chunk)
      if data.count > limit * 2 { trim() }
    }

    private func trim() {
      guard data.count > limit else { return }
      data = Data(data.suffix(limit))
      dropped = true
    }

    /// What was kept. After a cut it starts on a whole line when one follows the cut, and
    /// never inside a character.
    func text() -> String {
      trim()
      guard dropped else { return String(decoding: data, as: UTF8.self) }
      if let nl = data.firstIndex(of: 10), data.index(after: nl) < data.endIndex {
        return String(decoding: data[data.index(after: nl)...], as: UTF8.self)
      }
      // One enormous line, with or without its newline: there is no whole line to start
      // on, and its end is still better than an empty log. Skip the rest of a character
      // the cut went through.
      let start = data.prefix(3).firstIndex { $0 & 0xC0 != 0x80 } ?? data.startIndex
      return String(decoding: data[start...], as: UTF8.self)
    }
  }

  /// `Shell.run` for output too large to hold: keeps the last `keep` bytes of stdout (and a
  /// short tail of stderr) as they stream, and stops when `fetch` is cancelled. Status 124
  /// is a timeout, 130 a cancellation.
  package static func runKeepingTail(
    _ args: [String], cwd: String?, timeout: TimeInterval, keep: Int, fetch: CILogFetch?
  ) -> Shell.Result {
    guard let first = args.first, let exe = Shell.which(Paths.expand(first)) else {
      return Shell.Result(status: 127, stdout: "", stderr: "not found: \(args.first ?? "")")
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = Array(args.dropFirst())
    p.environment = Shell.environment
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    let out = Pipe()
    let err = Pipe()
    p.standardOutput = out
    p.standardError = err
    p.standardInput = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in exited.signal() }
    do { try p.run() } catch {
      p.terminationHandler = nil
      return Shell.Result(status: 126, stdout: "", stderr: error.localizedDescription)
    }
    let lock = NSLock()
    let outTail = TailBuffer(limit: keep)
    let errTail = TailBuffer(limit: diagnosticsCap)
    let drained = DispatchSemaphore(value: 0)
    for (pipe, tail) in [(out, outTail), (err, errTail)] {
      pipe.fileHandleForReading.readabilityHandler = { h in
        let chunk = h.availableData
        if chunk.isEmpty {
          h.readabilityHandler = nil
          drained.signal()
          return
        }
        lock.lock()
        tail.append(chunk)
        lock.unlock()
      }
    }
    var stopped: Int32?
    if fetch?.adopt(p) == false { stopped = 130 }
    let deadline = Date().addingTimeInterval(timeout)
    while stopped == nil, exited.wait(timeout: .now() + 0.1) == .timedOut {
      if fetch?.isCancelled == true { stopped = 130 } else if Date() >= deadline { stopped = 124 }
    }
    if stopped == nil, fetch?.isCancelled == true { stopped = 130 }
    if stopped != nil, p.isRunning {
      p.terminate()
      if exited.wait(timeout: .now() + 1) == .timedOut {
        kill(p.processIdentifier, SIGKILL)
        _ = exited.wait(timeout: .now() + 1)
      }
    }
    _ = fetch?.adopt(nil)
    // A descendant may hold the pipes open; don't wait on it forever.
    let drainDeadline = DispatchTime.now() + (stopped == nil ? 2 : 0.2)
    for _ in 0..<2 { _ = drained.wait(timeout: drainDeadline) }
    out.fileHandleForReading.readabilityHandler = nil
    err.fileHandleForReading.readabilityHandler = nil
    lock.lock()
    defer { lock.unlock() }
    return Shell.Result(
      status: stopped ?? p.terminationStatus, stdout: outTail.text(), stderr: errTail.text())
  }
}

/// Builds the "CI is failing" prompt that goes into a thread's composer.
public enum CIFailures {
  /// Bytes of log kept across all runs. Enough for the failing assertion and its context,
  /// small next to an agent's context window.
  public static let logBudget = 16_000
  /// Failing jobs usually share one or two runs; more than this is noise.
  public static let maxRuns = 3
  static let maxListed = 20

  /// One run's log, or why it couldn't be read.
  public struct RunLog: Equatable, Sendable {
    public var runID: String
    public var log: String
    public var error: String?
    public init(runID: String, log: String = "", error: String? = nil) {
      self.runID = runID
      self.log = log
      self.error = error
    }
  }

  /// `https://github.com/o/r/actions/runs/123/job/456` → "123".
  public static func runID(fromLink link: String) -> String? {
    let parts = link.split(separator: "/", omittingEmptySubsequences: true)
    guard let i = parts.firstIndex(of: "runs"), i > 0, parts[i - 1] == "actions", i + 1 < parts.count
    else { return nil }
    let id = parts[i + 1].prefix { $0.isNumber }
    // The id ends at a path or query boundary, not in the middle of a word.
    let rest = parts[i + 1].dropFirst(id.count)
    guard !id.isEmpty, rest.isEmpty || rest.first == "?" || rest.first == "#" else { return nil }
    return String(id)
  }

  public static func failed(_ checks: [PRCheck]) -> [PRCheck] { checks.filter { $0.outcome == .failing } }

  /// Distinct runs behind the failed checks, in order, capped at `maxRuns`.
  public static func runIDs(_ checks: [PRCheck]) -> [String] {
    var seen: Set<String> = []
    var ids: [String] = []
    for c in failed(checks) {
      if let id = c.runID, seen.insert(id).inserted { ids.append(id) }
    }
    return Array(ids.prefix(maxRuns))
  }

  /// `--log-failed` repeats "job<TAB>step<TAB>timestamp " on every line. Group the lines
  /// under one heading per job and step and drop the timestamps, so the byte budget goes
  /// to output.
  public static func compactLog(_ raw: String) -> String {
    var out: [Substring] = []
    var heading: Substring?
    for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
      let cols = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
      guard cols.count == 3 else {
        out.append(stripTimestamp(line))
        continue
      }
      let h = "== \(cols[0]) / \(cols[1]) =="[...]
      if h != heading {
        heading = h
        out.append(h)
      }
      out.append(stripTimestamp(cols[2]))
    }
    return out.joined(separator: "\n")
  }

  /// Drops a leading `2026-01-02T03:04:05.1234567Z ` (and a BOM gh sometimes leaves).
  static func stripTimestamp(_ line: Substring) -> Substring {
    var s = line
    if s.first == "\u{FEFF}" { s = s.dropFirst() }
    let space = s.firstIndex(of: " ") ?? s.endIndex
    let stamp = s[..<space]
    guard stamp.count >= 20, stamp.last == "Z", stamp.dropFirst(10).first == "T",
      stamp.prefix(4).allSatisfy(\.isNumber),
      stamp.allSatisfy({ $0.isNumber || "-:.TZ".contains($0) })
    else { return s }
    return space == s.endIndex ? "" : s[s.index(after: space)...]
  }

  /// The longest suffix of whole characters that fits in `bytes` of UTF-8: the end of a log
  /// is where the failure is.
  public static func utf8Suffix(_ s: String, bytes: Int) -> String {
    guard bytes > 0 else { return "" }
    guard s.utf8.count > bytes else { return s }
    var start = s.utf8.index(s.utf8.endIndex, offsetBy: -bytes)
    // Step forward to a character boundary (String.Index(_:within:) is nil inside one).
    while start < s.utf8.endIndex, String.Index(start, within: s) == nil { start = s.utf8.index(after: start) }
    return String(s[start...])
  }

  static let omitted = "[… earlier output omitted]"

  /// The last `bytes` of `log`, starting on a whole line and marked when anything was cut.
  public static func tail(_ log: String, bytes: Int) -> String {
    let trimmed = log.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.utf8.count > bytes else { return trimmed }
    var cut = utf8Suffix(trimmed, bytes: max(0, bytes - omitted.utf8.count - 1))[...]
    // The cut almost always lands mid-line; a partial first line only misleads.
    if let nl = cut.firstIndex(of: "\n") { cut = cut[cut.index(after: nl)...] }
    return cut.isEmpty ? omitted : omitted + "\n" + cut
  }

  /// A fence longer than any run of backticks in `text`, so a log can't close it early.
  static func fence(for text: String) -> String {
    var longest = 0
    var run = 0
    for ch in text {
      run = ch == "`" ? run + 1 : 0
      longest = max(longest, run)
    }
    return String(repeating: "`", count: max(3, longest + 1))
  }

  /// The message for the agent: which checks failed, and the tail of each run's failed-step
  /// log. `logs` share `budget` bytes equally. The user reads and sends it themselves.
  public static func prompt(
    number: Int, title: String, checks: [PRCheck], logs: [RunLog], budget: Int = logBudget
  ) -> String {
    let failed = failed(checks)
    var s = "CI is failing on pull request #\(number)"
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    s += t.isEmpty ? ".\n\n" : " (\(t)).\n\n"
    s += failed.count == 1 ? "Failed check:\n" : "Failed checks:\n"
    for c in failed.prefix(maxListed) {
      s += "- \(c.displayName)"
      if c.state.uppercased() != "FAILURE", !c.state.isEmpty { s += " [\(c.state.lowercased())]" }
      if !c.link.isEmpty { s += ": \(c.link)" }
      s += "\n"
    }
    if failed.count > maxListed { s += "- … and \(failed.count - maxListed) more\n" }

    let readable = logs.filter { $0.error == nil && !$0.log.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    let share = readable.isEmpty ? 0 : max(0, budget) / readable.count
    for l in logs {
      let body = l.error == nil ? tail(compactLog(l.log), bytes: share) : ""
      if body.isEmpty {
        s += "\nCouldn't read the log of run \(l.runID)"
        s += (l.error.map { ": \($0)" } ?? ": it was empty.") + "\n"
        continue
      }
      let f = fence(for: body)
      s += "\nEnd of the failed steps' log from `gh run view \(l.runID) --log-failed`:\n\n\(f)\n\(body)\n\(f)\n"
    }
    if logs.isEmpty {
      s += "\nThese checks don't run on GitHub Actions, so there is no log to attach. Open the links above for details.\n"
    }
    s += "\nFind the cause and fix it."
    return s
  }
}
