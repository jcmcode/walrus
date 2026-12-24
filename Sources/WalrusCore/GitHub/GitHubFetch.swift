import Foundation

/// `gh issue list` / `gh pr list` fetching and parsing.
public enum GitHubFeedFetcher {
  static let issueFields = [
    "number", "title", "body", "url", "state", "author", "labels", "assignees",
    "createdAt", "updatedAt",
  ]
  static let prFields =
    issueFields + [
      "isDraft", "headRefName", "baseRefName", "statusCheckRollup", "reviewDecision",
      "isCrossRepository",
    ]

  /// `gh issue list` / `gh pr list` have no comment-count field, only `comments`, which downloads
  /// every comment body. This asks for the totals alone, in the order gh lists items.
  private static let commentCountQuery = """
    query($owner: String!, $name: String!, $n: Int!) {
      repository(owner: $owner, name: $name) {
        issues(first: $n, states: OPEN, orderBy: {field: CREATED_AT, direction: DESC}) {
          nodes { number comments { totalCount } }
        }
        pullRequests(first: $n, states: OPEN, orderBy: {field: CREATED_AT, direction: DESC}) {
          nodes { number comments { totalCount } }
        }
      }
    }
    """

  /// The `gh` call for the comment counts of the repository `items` came from, or nil without
  /// a usable item. The repository is read from an item's URL, so gh's own choice for the lists
  /// (`gh repo set-default`, forks, GitHub Enterprise hosts) holds here too.
  package static func commentCountCall(for items: [GitHubItem], limit: Int) -> [String]? {
    for item in items {
      guard let url = URL(string: item.url), let host = url.host else { continue }
      let parts = url.pathComponents.filter { $0 != "/" }
      guard parts.count >= 4 else { continue }  // owner/name/issues|pull/number
      // GraphQL pages hold 100 at most. `-f` keeps an all-digit name a string.
      return [
        "gh", "api", "graphql", "--hostname", host, "-f", "owner=\(parts[0])", "-f", "name=\(parts[1])",
        "-F", "n=\(min(max(1, limit), 100))", "-f", "query=\(commentCountQuery)",
      ]
    }
    return nil
  }

  /// `items` with the counts from a `commentCountCall` response. Issues and pull requests share
  /// one number sequence. An item the response lacks keeps its count.
  package static func addingCommentCounts(_ json: String, to items: [GitHubItem]) -> [GitHubItem] {
    let root = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
    guard let repository = (root?["data"] as? [String: Any])?["repository"] as? [String: Any] else { return items }
    var counts: [Int: Int] = [:]
    for list in ["issues", "pullRequests"] {
      for node in (repository[list] as? [String: Any])?["nodes"] as? [[String: Any]] ?? [] {
        guard let number = int(node["number"]) else { continue }
        counts[number] = int((node["comments"] as? [String: Any])?["totalCount"])
      }
    }
    return items.map {
      var item = $0
      if let count = counts[item.number] { item.commentCount = count }
      return item
    }
  }

  /// Open issues and PRs for the repo at `repo` (a local path). Blocking; call off the main thread.
  public static func fetch(repo: String, limit: Int = 100) -> Result<[GitHubItem], GitHubError> {
    guard Shell.which("gh") != nil else { return .failure(GitHubErrors.ghMissing) }
    let n = String(max(1, limit))
    let calls: [[String]] = [
      ["gh", "issue", "list", "--state", "open", "--limit", n, "--json", issueFields.joined(separator: ",")],
      ["gh", "pr", "list", "--state", "open", "--limit", n, "--json", prFields.joined(separator: ",")],
    ]
    // Run both concurrently; each writes its own slot.
    let lock = NSLock()
    var results = [Shell.Result?](repeating: nil, count: calls.count)
    let group = DispatchGroup()
    for (i, args) in calls.enumerated() {
      DispatchQueue.global(qos: .utility).async(group: group) {
        let r = Shell.run(args, cwd: repo, timeout: 30)
        lock.withLock { results[i] = r }
      }
    }
    group.wait()
    let combined = combine(issues: results[0], prs: results[1])
    guard case .success(let items) = combined, let call = commentCountCall(for: items, limit: limit) else {
      return combined
    }
    // Counts are a detail: without them (offline by now, rate limited) the list still shows.
    return .success(addingCommentCounts(Shell.run(call, cwd: repo, timeout: 15).stdout, to: items))
  }

  /// Merge the two `gh` results. Issues disabled on the repo → no issues (not an error).
  /// Errors that would hit both calls anyway (gh missing, auth, network, not a GitHub repo,
  /// timeout) fail the whole fetch; any other one-sided failure keeps the half that worked.
  package static func combine(issues: Shell.Result?, prs: Shell.Result?) -> Result<[GitHubItem], GitHubError> {
    func half(_ r: Shell.Result?, _ kind: GitHubItem.Kind) -> Result<[GitHubItem], GitHubError> {
      guard let r else { return .failure(GitHubError("GitHub request failed")) }
      if r.ok { return .success(parse(r.stdout, kind: kind)) }
      if kind == .issue, issuesDisabled(r.stderr) { return .success([]) }
      return .failure(GitHubErrors.classify(r))
    }
    let parts = [half(issues, .issue), half(prs, .pullRequest)]
    var items: [GitHubItem] = []
    var errors: [GitHubError] = []
    for p in parts {
      switch p {
      case .success(let xs): items += xs
      case .failure(let e): errors.append(e)
      }
    }
    if let e = errors.first(where: { $0.kind != .other }) { return .failure(e) }
    if errors.count == parts.count, let e = errors.first { return .failure(e) }
    items.sort { ($0.updatedAt, $0.number) > ($1.updatedAt, $1.number) }
    return .success(items)
  }

  /// gh: "the 'o/r' repository has disabled issues".
  package static func issuesDisabled(_ stderr: String) -> Bool {
    stderr.lowercased().contains("disabled issues")
  }

  // MARK: Parsing

  /// Parse `gh issue list --json <issueFields>` output.
  public static func parseIssues(_ json: String) -> [GitHubItem] {
    parse(json, kind: .issue)
  }

  /// Parse `gh pr list --json <prFields>` output.
  public static func parsePullRequests(_ json: String) -> [GitHubItem] {
    parse(json, kind: .pullRequest)
  }

  static func parse(_ json: String, kind: GitHubItem.Kind) -> [GitHubItem] {
    guard let arr = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]]
    else { return [] }
    return arr.compactMap { item($0, kind: kind) }
  }

  static func item(_ o: [String: Any], kind: GitHubItem.Kind) -> GitHubItem? {
    guard let number = int(o["number"]) else { return nil }
    func str(_ k: String) -> String { o[k] as? String ?? "" }
    func logins(_ k: String) -> [String] {
      ((o[k] as? [[String: Any]]) ?? []).compactMap { $0["login"] as? String }
    }
    let labelObjs = (o["labels"] as? [[String: Any]]) ?? []
    let labels = labelObjs.compactMap { $0["name"] as? String }
    var labelColors: [String: String] = [:]
    for l in labelObjs {
      guard let name = l["name"] as? String, let color = l["color"] as? String else { continue }
      let hex = color.hasPrefix("#") ? String(color.dropFirst()) : color
      if GitHubLabelColor.parse(hex) != nil { labelColors[name] = hex.lowercased() }
    }
    let commentCount = (o["comments"] as? [Any])?.count ?? int(o["comments"]) ?? 0
    let created = date(o["createdAt"]) ?? Date(timeIntervalSince1970: 0)
    let updated = date(o["updatedAt"]) ?? created
    let state = str("state").isEmpty ? "OPEN" : str("state")
    var it = GitHubItem(
      kind: kind, number: number, title: str("title"), body: str("body"), url: str("url"),
      state: state, author: (o["author"] as? [String: Any])?["login"] as? String ?? "",
      labels: labels, assignees: logins("assignees"), commentCount: commentCount,
      createdAt: created, updatedAt: updated, labelColors: labelColors)
    if kind == .pullRequest {
      it.isDraft = o["isDraft"] as? Bool ?? false
      it.headBranch = nonEmpty(o["headRefName"] as? String)
      it.baseBranch = nonEmpty(o["baseRefName"] as? String)
      it.ci = (o["statusCheckRollup"] as? [[String: Any]]).map(GitHub.summarize)
      it.reviewDecision = nonEmpty(o["reviewDecision"] as? String)
      it.isCrossRepository = o["isCrossRepository"] as? Bool ?? false
      it.crossRepositoryKnown = o["isCrossRepository"] is Bool
    }
    return it
  }

  private static func nonEmpty(_ s: String?) -> String? { s?.isEmpty == false ? s : nil }

  private static func int(_ v: Any?) -> Int? {
    if let i = v as? Int { return i }
    if let n = v as? NSNumber { return n.intValue }
    if let s = v as? String { return Int(s) }
    return nil
  }

  /// gh emits RFC 3339 / ISO 8601, e.g. "2026-11-20T15:04:05Z" (sometimes with fractions).
  static func date(_ v: Any?) -> Date? {
    guard let s = v as? String, !s.isEmpty else { return nil }
    return plainDate.date(from: s) ?? fractionalDate.date(from: s)
  }

  // ISO8601DateFormatter is thread-safe; fetches parse on background queues.
  private static let plainDate: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
  }()
  static let fractionalDate: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()
}

/// Friendly error messages for gh / git failures.
package enum GitHubErrors {
  static let ghMissing = GitHubError(
    "GitHub CLI (gh) isn't installed. Install it with `brew install gh`, then run `gh auth login`.", kind: .ghMissing)
  package static let notAuthed = GitHubError(
    "GitHub CLI isn't signed in. Run `gh auth login` in a terminal.", kind: .notAuthed)
  package static let notGitHubRepo = GitHubError("This project doesn't have a GitHub remote.", kind: .notGitHubRepo)
  package static let offline = GitHubError("Couldn't reach GitHub. Check your network connection.", kind: .offline)
  package static let timedOut = GitHubError("Timed out talking to GitHub.", kind: .timedOut)

  package static func classify(_ r: Shell.Result) -> GitHubError {
    if r.status == 124 { return timedOut }
    if r.status == 127 && r.stderr.hasPrefix("not found:") { return ghMissing }
    return classify(stderr: r.stderr)
  }

  package static func classify(stderr: String) -> GitHubError {
    let s = stderr.lowercased()
    if s.contains("gh auth login") || s.contains("not logged in") || s.contains("authentication")
      || s.contains("bad credentials") || s.contains("http 401")
    {
      return notAuthed
    }
    if s.contains("none of the git remotes") || s.contains("no git remotes")
      || s.contains("not a git repository") || s.contains("could not determine base repo")
      || s.contains("unable to determine")
    {
      return notGitHubRepo
    }
    if s.contains("could not resolve to a repository") {
      return GitHubError("GitHub repository not found, or you don't have access to it.")
    }
    if s.contains("error connecting to") || s.contains("no such host")
      || s.contains("network is unreachable") || s.contains("could not resolve host")
      || s.contains("connection refused") || s.contains("i/o timeout")
    {
      return offline
    }
    return GitHubError(GitHubAssign.firstLine(stderr) ?? "GitHub request failed.")
  }
}
