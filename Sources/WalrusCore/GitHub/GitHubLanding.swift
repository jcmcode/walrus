import Foundation

// Creating a pull request, and turning a failing CI run into a prompt for the agent.
// Everything that shapes a `gh` command line or reads its output is a pure function, so the
// tests never need a remote.

// MARK: - Create a pull request

extension GitHub {
  /// `gh pr create` with every field given, so gh never opens an editor or prompts. Nothing
  /// is added to the body. Without `head`, gh takes the current branch and finds where it
  /// was pushed from its upstream, which is also right for a fork.
  package static func createPRArgs(
    title: String, body: String, base: String?, draft: Bool, head: String? = nil
  ) -> [String] {
    var args = ["gh", "pr", "create", "--title", title, "--body", body]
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
    if s.contains("authentication failed") || s.contains("could not read username")
      || s.contains("permission denied (publickey)")
    {
      return "Git couldn't sign in to the remote. Run `gh auth login` (or fix your SSH key), then try again."
    }
    let first = message.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
    return "Push failed: \(first ?? "unknown error")"
  }

  /// Opens a PR for the current branch of `repo` (already pushed) and returns its URL.
  /// Synchronous: call off the main thread.
  public static func createPR(repo: String, title: String, body: String, base: String?, draft: Bool)
    -> Result<String, GitHubError>
  {
    guard Shell.which("gh") != nil else { return .failure(GitHubErrors.ghMissing) }
    let r = Shell.run(
      createPRArgs(title: title, body: body, base: base, draft: draft), cwd: repo, timeout: 60)
    if let url = pullRequestURL(in: r.stdout + "\n" + r.stderr) { return .success(url) }
    if r.ok { return .success("") }
    return .failure(createPRError(r))
  }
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

  /// Log of the failed steps of one Actions run. Synchronous and can be large; the caller
  /// keeps only its tail.
  public static func failedLog(repo: String, runID: String) -> Result<String, GitHubError> {
    guard Shell.which("gh") != nil else { return .failure(GitHubErrors.ghMissing) }
    let r = Shell.run(failedLogArgs(runID: runID), cwd: repo, timeout: 90)
    if r.ok { return .success(r.stdout) }
    return .failure(GitHubErrors.classify(r))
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
