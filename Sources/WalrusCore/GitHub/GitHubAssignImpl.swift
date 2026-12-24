import Foundation

/// Branch naming, first-message prompts and worktree setup for GitHub items.
public enum GitHubAssign {
  static let maxSlug = 40
  static let maxBody = 8000

  // MARK: Branch names

  /// Suggested branch for working on an item: a same-repo PR's head branch, "pr-<n>" for a fork
  /// PR (or one with no usable head name), or "issue-<n>-<slug>".
  public static func branchName(for item: GitHubItem) -> String {
    switch item.kind {
    case .pullRequest:
      // A fork's head name ("main", "develop", "fix") says nothing about this repo's branches.
      if !item.isCrossRepository, let h = item.headBranch?.trimmingCharacters(in: .whitespaces),
        !h.isEmpty
      {
        return h
      }
      return "pr-\(item.number)"
    case .issue:
      let s = slug(item.title)
      return s.isEmpty ? "issue-\(item.number)" : "issue-\(item.number)-\(s)"
    }
  }

  /// Lowercase ASCII alphanumeric words joined by "-", at most `max` characters.
  /// Diacritics are folded ("Café" → "cafe"); other non-ASCII characters act as separators.
  package static func slug(_ title: String, max: Int = maxSlug) -> String {
    let folded = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
      .lowercased()
    let words = folded.unicodeScalars.split { !$0.isASCII || !CharacterSet.alphanumerics.contains($0) }
    var out = ""
    for word in words {
      let w = String(word)
      let next = out.isEmpty ? w : out + "-" + w
      if next.count <= max {
        out = next
      } else {
        // First word alone is too long: hard-truncate it; otherwise stop at a word boundary.
        if out.isEmpty { out = String(w.prefix(max)) }
        break
      }
    }
    return out
  }

  // MARK: Prompts

  /// Default first message sent to the agent for this item.
  public static func prompt(for item: GitHubItem) -> String {
    let action = item.kind == .issue ? "Work on GitHub issue" : "Review/continue GitHub PR"
    var lines = ["\(action) #\(item.number): \(item.title)"]
    if !item.url.isEmpty { lines.append(item.url) }
    if item.kind == .pullRequest {
      if let head = item.headBranch {
        lines.append("Branch: `\(head)` → `\(item.baseBranch ?? "default branch")`")
      }
      var status: [String] = []
      if item.isDraft { status.append("draft") }
      if let ci = item.ci, ci != .none { status.append("CI \(ci.rawValue)") }
      if let rd = item.reviewDecision { status.append("review: \(rd.lowercased().replacingOccurrences(of: "_", with: " "))") }
      if !status.isEmpty { lines.append("Status: \(status.joined(separator: ", "))") }
    }
    if !item.labels.isEmpty { lines.append("Labels: \(item.labels.joined(separator: ", "))") }
    lines.append("")
    let body = truncatedBody(item.body)
    if !body.isEmpty { lines += ["---", body, "---", ""] }
    lines.append("Please:")
    switch item.kind {
    case .issue:
      lines.append("1. Investigate the codebase to understand the issue and its root cause.")
      lines.append("2. Implement a fix.")
      lines.append("3. Add or adjust tests that cover the change, and run them.")
      lines.append("4. Summarize what you changed and why.")
      lines.append("")
      lines.append(
        "You can read the full discussion with `gh issue view \(item.number) --comments`. "
          + "Don't push or open a pull request unless I ask.")
    case .pullRequest:
      lines.append(
        "1. Get context with `gh pr view \(item.number) --comments` and `gh pr diff \(item.number)`.")
      lines.append("2. Address any review feedback and failing checks.")
      lines.append("3. Run the relevant tests.")
      lines.append("4. Summarize what you changed and anything still outstanding.")
      lines.append("")
      lines.append("Don't push or comment on the PR unless I ask.")
    }
    return lines.joined(separator: "\n")
  }

  static func truncatedBody(_ body: String) -> String {
    let b = body.trimmingCharacters(in: .whitespacesAndNewlines)
    guard b.count > maxBody else { return b }
    return String(b.prefix(maxBody)) + "\n\n… (truncated; see the full text on GitHub)"
  }

  // MARK: Workspaces

  /// Where the agent works: the folder, the branch in use, the receipt when the checkout was
  /// just made, and a commit the caller still has to fast-forward an existing worktree to.
  public typealias Workspace = (cwd: String, branch: String?, freshWorktree: FreshWorktrees.Token?, pendingUpdate: String?)

  /// Prepare a working directory for the item. With `worktree == false` returns the repo path.
  /// Issues: new worktree on `branch` (created from the default branch).
  /// PRs: worktree checked out on the PR's current head (works for fork PRs too). An existing
  /// local branch is only ever fast-forwarded; if it has diverged (local commits, or the PR was
  /// force-pushed) a suffixed branch ("<branch>-2") is created instead.
  /// Never returns the main checkout when `worktree` is true.
  /// Returns the cwd and the branch name in use. Blocking; call off the main thread.
  /// With `deferUpdate`, an existing worktree that is behind the PR is returned as it is,
  /// with the commit to fast-forward it to in `pendingUpdate`: the caller marks the threads
  /// that already work there first (a fork's code is about to arrive), then calls
  /// `fastForward`.
  public static func prepareWorkspace(
    repo: String, item: GitHubItem, branch: String, worktree: Bool, root: String, deferUpdate: Bool = false
  ) -> Result<Workspace, GitHubError> {
    // Without a worktree we never touch the user's checkout (no branch switch, no fetch).
    guard worktree else { return .success((repo, nil, nil, nil)) }
    guard Git.isRepo(repo) else { return .failure(GitHubError("\(repo) isn't a git repository.")) }
    var branch = branch.trimmingCharacters(in: .whitespaces)
    if branch.isEmpty { branch = branchName(for: item) }
    guard validBranch(repo, branch) else {
      return .failure(GitHubError("\"\(branch)\" isn't a valid branch name."))
    }

    switch item.kind {
    case .issue:
      if let wt = existingWorktree(repo, branch, root: root) { return .success((wt, branch, nil, nil)) }
      if isCheckedOutInMain(repo, branch) { return .failure(checkedOutInMainError(branch)) }
      if !branchExists(repo, branch), let start = defaultStartPoint(repo) {
        let r = git(repo, ["branch", "--no-track", branch, start])
        if !r.ok { return .failure(gitError(r)) }
      }
      return addWorktree(repo: repo, branch: branch, root: root)

    case .pullRequest:
      // Never fetch into / reuse the default branch, and never reuse a fork's head name (it can
      // collide with an unrelated local branch of the same name).
      let head = item.headBranch?.trimmingCharacters(in: .whitespaces)
      if branch == defaultBranchName(repo) || branch == "HEAD"
        || (item.isCrossRepository && branch == head)
      {
        branch = "pr-\(item.number)"
      }
      return preparePR(repo: repo, item: item, branch: branch, root: root, deferUpdate: deferUpdate)
    }
  }

  /// The update `prepareWorkspace(deferUpdate: true)` left for the caller: a fast-forward
  /// only, refused rather than overwrite a local file, with no hooks run
  /// (`Git.fastForwardWithoutHooks`). Blocking; call off the main thread.
  public static func fastForward(_ worktree: String, to commit: String) -> Result<Void, GitHubError> {
    Git.fastForwardWithoutHooks(worktree, to: commit).mapError { GitHubError($0.message) }
  }

  /// Scratch ref the PR head is fetched into (force-updated; never a branch).
  package static func scratchRef(_ number: Int) -> String { "refs/walrus/pr/\(number)" }

  /// Fetch the PR's current head into `scratchRef`, then put a worktree on a local branch at it:
  /// - branch missing → created at the head;
  /// - branch already has a (non-main) worktree → that worktree, fast-forwarded when possible;
  /// - branch is an ancestor of the head → fast-forwarded (compare-and-swap) and checked out;
  /// - branch diverged (local commits / force-pushed PR) or is checked out in the main
  ///   checkout → left alone; the next free "<branch>-<k>" is used instead.
  /// Branches are never force-moved.
  private static func preparePR(repo: String, item: GitHubItem, branch: String, root: String, deferUpdate: Bool)
    -> Result<Workspace, GitHubError>
  {
    let n = item.number
    let remote = remoteFor(repo, url: item.url)
    let scratch = scratchRef(n)
    // Never prompts (`Git.remote`): the sheet that asked can't answer a credential prompt.
    let f = Git.remote(repo, ["fetch", "--quiet", "--no-tags", remote, "+refs/pull/\(n)/head:\(scratch)"], timeout: 120)
    guard f.ok else {
      // An existing worktree for this PR is the agent's own workspace; still usable offline.
      if let wt = existingWorktree(repo, branch, root: root) { return .success((wt, branch, nil, nil)) }
      if f.status == 124 { return .failure(GitHubErrors.timedOut) }
      if f.stderr.lowercased().contains("couldn't find remote ref") {
        return .failure(GitHubError("PR #\(n) wasn't found on remote \"\(remote)\"."))
      }
      var why = firstLine(f.stderr) ?? "git fetch failed (exit \(f.status))"
      // `firstLine` would cut the sign-in advice `Git.remote` adds on its own line.
      if GitRemoteFailure.refusedPrompt(f.stderr) { why += " " + GitRemoteFailure.hint }
      return .failure(GitHubError("Couldn't fetch PR #\(n) from \"\(remote)\": \(why)"))
    }
    guard let head = sha(repo, scratch) else {
      return .failure(GitHubError("Couldn't read the fetched head of PR #\(n)."))
    }
    // Nothing in the loop changes the worktree list before it returns, so list once rather
    // than twice per candidate (up to 50).
    let wts = Git.worktrees(repo)
    for k in 1...50 {
      let cand = k == 1 ? branch : "\(branch)-\(k)"
      guard let tip = sha(repo, "refs/heads/\(cand)") else {
        let r = git(repo, ["branch", "--no-track", cand, head])
        if !r.ok { return .failure(gitError(r)) }
        return addWorktree(repo: repo, branch: cand, root: root)
      }
      if isCheckedOutInMain(repo, cand, in: wts) { continue }
      let ffable = tip == head || git(repo, ["merge-base", "--is-ancestor", tip, head]).ok
      if let wt = existingWorktree(repo, cand, root: root, in: wts) {
        // Bring a stale worktree up to date only when that can't lose anything, and when
        // the caller asked, only once it has marked who works there.
        if ffable && tip != head {
          if deferUpdate { return .success((wt, cand, nil, head)) }
          if case .failure(let e) = Git.fastForwardWithoutHooks(wt, to: head) {
            return .failure(GitHubError("Couldn't bring the existing worktree for PR #\(n) up to date: \(e.message)"))
          }
        }
        return .success((wt, cand, nil, nil))
      }
      guard ffable else { continue }
      if tip != head {
        let u = git(repo, ["update-ref", "refs/heads/\(cand)", head, tip])
        if !u.ok { return .failure(gitError(u)) }
      }
      return addWorktree(repo: repo, branch: cand, root: root)
    }
    return .failure(
      GitHubError("Couldn't find a free branch name for PR #\(n). Try a different branch name."))
  }

  private static func checkedOutInMainError(_ branch: String) -> GitHubError {
    GitHubError(
      "\"\(branch)\" is checked out in the project's main checkout. Choose a different branch "
        + "name, or switch that checkout to another branch.")
  }

  /// `Git.addWorktreeWithReceipt` mapped to GitHubError; on failure, if the target directory
  /// is already a worktree on `branch`, reuse it without a fresh-worktree token.
  private static func addWorktree(repo: String, branch: String, root: String) -> Result<Workspace, GitHubError> {
    switch Git.addWorktreeWithReceipt(repo: repo, branch: branch, root: root) {
    case .success(let made): return .success((made.path, branch, made.freshToken, nil))
    case .failure(let e):
      if let wt = existingWorktree(repo, branch, root: root) { return .success((wt, branch, nil, nil)) }
      return .failure(GitHubError(firstLine(e.message) ?? "Couldn't create a worktree."))
    }
  }

  /// Path of a linked worktree that has `branch` checked out. Never the user's own checkout
  /// (the main worktree, or `repo` itself). Spelled like `Git.addWorktree` when it's the same
  /// directory (git reports realpaths, e.g. /private/var/... for /var/...).
  package static func existingWorktree(
    _ repo: String, _ branch: String, root: String = "sibling", in listed: [GitWorktree]? = nil
  ) -> String? {
    let wts = listed ?? Git.worktrees(repo)
    let mains = mainCheckouts(repo, wts)
    guard
      let found = wts.first(where: {
        $0.branch == branch && !$0.isPrunable && !$0.isBare && !$0.removalInProgress
          && !mains.contains(Git.realPath($0.path))
      })?.path
    else { return nil }
    let conventional = Git.worktreePath(repo: repo, branch: branch, root: root)
    return Git.realPath(conventional) == Git.realPath(found) ? conventional : found
  }

  /// Whether `branch` is checked out in the user's own checkout.
  package static func isCheckedOutInMain(_ repo: String, _ branch: String, in listed: [GitWorktree]? = nil) -> Bool {
    let wts = listed ?? Git.worktrees(repo)
    let mains = mainCheckouts(repo, wts)
    return wts.contains { $0.branch == branch && mains.contains(Git.realPath($0.path)) }
  }

  /// Canonical paths of the user's own checkout: the main worktree (listed first) and `repo`.
  private static func mainCheckouts(_ repo: String, _ wts: [GitWorktree]) -> Set<String> {
    var s: Set<String> = [Git.realPath(repo)]
    if let first = wts.first { s.insert(Git.realPath(first.path)) }
    return s
  }

  private static func sha(_ repo: String, _ ref: String) -> String? {
    Git.output(git(repo, ["rev-parse", "--verify", "--quiet", ref + "^{commit}"]))
  }

  private static func git(_ repo: String, _ args: [String]) -> Shell.Result {
    Shell.run(["git", "-C", repo] + args)
  }

  private static func gitError(_ r: Shell.Result) -> GitHubError {
    GitHubError(firstLine(r.stderr) ?? "git failed (exit \(r.status))")
  }

  static func firstLine(_ s: String) -> String? {
    s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
      .first { !$0.isEmpty }
  }

  private static func validBranch(_ repo: String, _ b: String) -> Bool {
    git(repo, ["check-ref-format", "--branch", b]).ok
  }

  package static func branchExists(_ repo: String, _ b: String) -> Bool {
    git(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/\(b)"]).ok
  }

  /// The remote's default branch name ("main"), from refs/remotes/<remote>/HEAD, else a local
  /// main/master.
  static func defaultBranchName(_ repo: String) -> String? {
    for remote in ["origin", "upstream"] {
      let r = git(repo, ["symbolic-ref", "--quiet", "--short", "refs/remotes/\(remote)/HEAD"])
      let s = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      if r.ok, let slash = s.firstIndex(of: "/") { return String(s[s.index(after: slash)...]) }
    }
    return ["main", "master"].first { branchExists(repo, $0) }
  }

  /// Start point for a new issue branch: the local default branch, else the remote one.
  /// nil → let `git worktree add -b` branch from HEAD.
  static func defaultStartPoint(_ repo: String) -> String? {
    guard let name = defaultBranchName(repo) else { return nil }
    if branchExists(repo, name) { return name }
    for remote in ["origin", "upstream"]
    where git(repo, ["rev-parse", "--verify", "--quiet", "refs/remotes/\(remote)/\(name)"]).ok {
      return "\(remote)/\(name)"
    }
    return nil
  }

  /// The remote pointing at the PR's repository (from its URL), else upstream/origin/first.
  static func remoteFor(_ repo: String, url: String) -> String {
    let r = git(repo, ["remote", "-v"])
    var names: [String] = []
    let slug = ownerRepo(fromPRURL: url)?.lowercased()
    for line in r.stdout.split(separator: "\n") {
      let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
      guard parts.count >= 2 else { continue }
      names.append(parts[0])
      if let slug, ownerRepo(fromRemote: parts[1])?.lowercased() == slug {
        return parts[0]
      }
    }
    return ["upstream", "origin"].first { names.contains($0) } ?? names.first ?? "origin"
  }

  /// "https://github.com/o/r/pull/7" → "o/r".
  package static func ownerRepo(fromPRURL url: String) -> String? {
    guard let u = URL(string: url) else { return nil }
    let comps = u.path.split(separator: "/")
    guard comps.count >= 2 else { return nil }
    return "\(comps[0])/\(comps[1])"
  }

  /// "git@github.com:o/r.git" / "https://github.com/o/r(.git)" / "ssh://git@host/o/r" → "o/r".
  package static func ownerRepo(fromRemote remote: String) -> String? {
    var s = remote
    while s.hasSuffix("/") { s.removeLast() }
    if s.hasSuffix(".git") { s.removeLast(4) }
    let parts = s.split(whereSeparator: { $0 == "/" || $0 == ":" })
    guard parts.count >= 2 else { return nil }
    return "\(parts[parts.count - 2])/\(parts[parts.count - 1])"
  }
}
