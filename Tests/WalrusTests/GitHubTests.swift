import Foundation
import WalrusCore

private func gh_makeRepo() -> String {
  let dir = makeRepo()
  write(dir, "README.md", "hello\n")
  sh(dir, ["add", "."])
  sh(dir, ["commit", "-q", "-m", "init"])
  return dir
}

private let issuesJSON = """
  [
    {
      "number": 12,
      "title": "Crash when opening settings",
      "body": "Steps:\\n1. open settings\\n2. boom",
      "url": "https://github.com/acme/app/issues/12",
      "state": "OPEN",
      "author": {"id": "U_1", "is_bot": false, "login": "alice", "name": "Alice"},
      "labels": [{"id": "L1", "name": "bug", "description": "", "color": "d73a4a"},
                 {"id": "L2", "name": "p1", "description": "", "color": "000000"}],
      "assignees": [{"id": "U_2", "login": "bob", "name": "Bob"}],
      "comments": [{"id": "C1", "body": "same here"}, {"id": "C2", "body": "+1"}, {"id": "C3", "body": "fix?"}],
      "createdAt": "2026-11-20T15:04:05Z",
      "updatedAt": "2026-11-21T09:00:00Z"
    },
    {
      "number": 3,
      "title": "Minimal",
      "url": "https://github.com/acme/app/issues/3",
      "author": null,
      "createdAt": "2026-01-02T03:04:05.123Z"
    },
    {"title": "no number, dropped"}
  ]
  """

private let prsJSON = """
  [
    {
      "number": 34,
      "title": "Add dark mode",
      "body": "Implements dark mode.",
      "url": "https://github.com/acme/app/pull/34",
      "state": "OPEN",
      "author": {"login": "carol"},
      "labels": [{"name": "feature"}],
      "assignees": [],
      "comments": [],
      "createdAt": "2026-11-18T10:00:00Z",
      "updatedAt": "2026-11-22T11:30:00Z",
      "isDraft": true,
      "headRefName": "feat/dark-mode",
      "baseRefName": "main",
      "statusCheckRollup": [
        {"__typename": "CheckRun", "name": "build", "status": "COMPLETED", "conclusion": "SUCCESS"},
        {"__typename": "CheckRun", "name": "test", "status": "COMPLETED", "conclusion": "FAILURE"}
      ],
      "reviewDecision": "CHANGES_REQUESTED"
    },
    {
      "number": 35,
      "title": "Docs",
      "url": "https://github.com/acme/app/pull/35",
      "author": {"login": "dave"},
      "createdAt": "2026-11-19T10:00:00Z",
      "updatedAt": "2026-11-19T10:00:00Z",
      "isDraft": false,
      "headRefName": "docs",
      "baseRefName": "main",
      "isCrossRepository": true,
      "statusCheckRollup": [
        {"__typename": "StatusContext", "context": "ci/x", "state": "PENDING"}
      ],
      "reviewDecision": ""
    },
    {
      "number": 36,
      "title": "No checks",
      "createdAt": "2026-11-19T10:00:00Z",
      "updatedAt": "2026-11-19T10:00:00Z",
      "statusCheckRollup": []
    }
  ]
  """

func githubTests(_ t: T) throws {
  // MARK: parse issues
  let issues = GitHubFeedFetcher.parseIssues(issuesJSON)
  t.eq(issues.count, 2)
  let i = issues[0]
  t.eq(i.kind, .issue)
  t.eq(i.id, "issue#12")
  t.eq(i.number, 12)
  t.eq(i.title, "Crash when opening settings")
  t.eq(i.body, "Steps:\n1. open settings\n2. boom")
  t.eq(i.url, "https://github.com/acme/app/issues/12")
  t.eq(i.state, "OPEN")
  t.eq(i.author, "alice")
  t.eq(i.labels, ["bug", "p1"])
  t.eq(i.assignees, ["bob"])
  t.eq(i.commentCount, 3)
  t.eq(GitHubFeedFetcher.parseIssues(#"[{"number": 5, "title": "t", "comments": 7}]"#).first?.commentCount, 7)
  // Counts come from their own query, aimed at the repository the listed items belong to.
  func listed(_ number: Int, _ url: String, _ kind: GitHubItem.Kind = .issue) -> GitHubItem {
    GitHubItem(
      kind: kind, number: number, title: "t", body: "", url: url, state: "OPEN", author: "a", commentCount: 1)
  }
  let countItems = [
    listed(5, "https://ghe.example.com/octo/42/issues/5"),
    listed(6, "https://ghe.example.com/octo/42/pull/6", .pullRequest),
    listed(7, "https://ghe.example.com/octo/42/issues/7"),
  ]
  let countCall = GitHubFetchImpl.commentCountCall(for: countItems, limit: 500) ?? []
  t.eq(Array(countCall.prefix(11)), [
    "gh", "api", "graphql", "--hostname", "ghe.example.com", "-f", "owner=octo", "-f", "name=42", "-F", "n=100",
  ])
  t.expect(GitHubFetchImpl.commentCountCall(for: [], limit: 100) == nil)
  t.expect(GitHubFetchImpl.commentCountCall(for: [listed(1, "")], limit: 100) == nil)
  let countJSON = #"""
    {"data": {"repository": {"issues": {"nodes": [{"number": 5, "comments": {"totalCount": 140}}]},
     "pullRequests": {"nodes": [{"number": 6, "comments": {"totalCount": 0}}]}}}}
    """#
  t.eq(GitHubFetchImpl.addingCommentCounts(countJSON, to: countItems).map(\.commentCount), [140, 0, 1])
  t.eq(GitHubFetchImpl.addingCommentCounts("", to: countItems), countItems)
  t.eq(i.createdAt, Date(timeIntervalSince1970: 1_795_187_045))  // 2026-11-20T15:04:05Z
  t.eq(i.updatedAt.timeIntervalSince(i.createdAt), 17 * 3600 + 55 * 60 + 55)
  t.eq(i.isDraft, false)
  t.eq(i.headBranch, nil)
  t.eq(i.ci, nil)
  t.eq(i.reviewDecision, nil)
  let m = issues[1]
  t.eq(m.number, 3)
  t.eq(m.body, "")
  t.eq(m.author, "")
  t.eq(m.labels, [])
  t.eq(m.commentCount, 0)
  t.eq(m.state, "OPEN")
  t.expect(abs(m.createdAt.timeIntervalSince1970 - 1_767_323_045.123) < 0.01, "fractional date")
  t.eq(m.updatedAt, m.createdAt)  // missing updatedAt falls back to createdAt
  t.eq(GitHubFeedFetcher.parseIssues("not json"), [])
  t.eq(GitHubFeedFetcher.parseIssues("{}"), [])
  t.eq(GitHubFeedFetcher.parseIssues("[]"), [])

  // MARK: parse PRs
  let prs = GitHubFeedFetcher.parsePullRequests(prsJSON)
  t.eq(prs.count, 3)
  let p = prs[0]
  t.eq(p.kind, .pullRequest)
  t.eq(p.id, "pullRequest#34")
  t.eq(p.author, "carol")
  t.eq(p.labels, ["feature"])
  t.eq(p.assignees, [])
  t.eq(p.commentCount, 0)
  t.eq(p.isDraft, true)
  t.eq(p.headBranch, "feat/dark-mode")
  t.eq(p.baseBranch, "main")
  t.eq(p.ci, .failing)
  t.eq(p.reviewDecision, "CHANGES_REQUESTED")
  t.eq(p.ref, GitHubRef(kind: .pullRequest, number: 34, title: "Add dark mode", url: p.url))
  t.eq(prs[1].ci, .pending)
  t.eq(prs[1].reviewDecision, nil)  // "" → nil
  t.eq(prs[1].isDraft, false)
  t.eq(prs[2].ci, PullRequest.CI.none)
  t.eq(prs[2].headBranch, nil)
  t.eq(prs[2].url, "")
  t.eq(p.isCrossRepository, false)
  t.eq(prs[1].isCrossRepository, true)
  t.eq(prs[2].isCrossRepository, false)

  // MARK: error classification
  t.eq(GitHubErrors.classify(stderr: "To get started with GitHub CLI, please run:  gh auth login\n"), GitHubErrors.notAuthed)
  t.eq(
    GitHubErrors.classify(stderr: "none of the git remotes configured for this repository point to a known GitHub host."),
    GitHubErrors.notGitHubRepo)
  t.eq(GitHubErrors.classify(stderr: "failed to run git: fatal: not a git repository (or any of the parent directories): .git\n"), GitHubErrors.notGitHubRepo)
  t.eq(GitHubErrors.classify(stderr: "error connecting to api.github.com\ncheck your internet connection"), GitHubErrors.offline)
  t.eq(GitHubErrors.classify(stderr: "\nsomething odd happened\nmore\n"), GitHubError("something odd happened"))
  t.eq(GitHubErrors.classify(Shell.Result(status: 124, stdout: "", stderr: "")), GitHubErrors.timedOut)
  t.eq(GitHubErrors.classify(stderr: "none of the git remotes configured for this repository point to a known GitHub host.").kind, .notGitHubRepo)
  t.eq(GitHubErrors.classify(stderr: "\nsomething odd happened\n").kind, .other)

  // MARK: branch names
  func issue(_ n: Int, _ title: String) -> GitHubItem { GitHubItem(kind: .issue, number: n, title: title) }
  t.eq(GitHubAssign.branchName(for: issue(12, "Crash when opening settings")), "issue-12-crash-when-opening-settings")
  t.eq(GitHubAssign.branchName(for: issue(5, "  Fix: `foo()` -- breaks!! (again?)  ")), "issue-5-fix-foo-breaks-again")
  t.eq(GitHubAssign.branchName(for: issue(6, "Café crash — naïve 日本語 test")), "issue-6-cafe-crash-naive-test")
  t.eq(GitHubAssign.branchName(for: issue(7, "")), "issue-7")
  t.eq(GitHubAssign.branchName(for: issue(8, "日本語 🚀 !!!")), "issue-8")
  t.eq(GitHubAssign.branchName(for: issue(9, "UPPER Case 123")), "issue-9-upper-case-123")
  let long = GitHubAssign.branchName(
    for: issue(10, "This is a very long issue title that keeps going and going well past the limit"))
  t.eq(long, "issue-10-this-is-a-very-long-issue-title-that")
  t.expect(!long.hasSuffix("-"))
  let slug = GitHubAssignImpl.slug("a" + String(repeating: "b", count: 60) + " tail")
  t.eq(slug.count, 40)
  t.expect(GitHubAssignImpl.slug("x y z", max: 3) == "x-y")
  t.eq(GitHubAssign.branchName(for: p), "feat/dark-mode")
  t.eq(GitHubAssign.branchName(for: prs[2]), "pr-36")
  t.eq(GitHubAssign.branchName(for: prs[1]), "pr-35")  // fork PR: head name "docs" not reused

  // MARK: combining the issue + PR calls
  func ok(_ out: String) -> Shell.Result { Shell.Result(status: 0, stdout: out, stderr: "") }
  func bad(_ err: String) -> Shell.Result { Shell.Result(status: 1, stdout: "", stderr: err) }
  let disabled = bad("GraphQL: the 'acme/app' repository has disabled issues (repository.issues)\n")
  t.expect(GitHubFetchImpl.issuesDisabled(disabled.stderr))
  if case .success(let xs) = GitHubFetchImpl.combine(issues: disabled, prs: ok(prsJSON)) {
    t.eq(xs.map(\.id), ["pullRequest#34", "pullRequest#36", "pullRequest#35"])
  } else { t.fail("disabled issues should still return PRs") }
  if case .success(let xs) = GitHubFetchImpl.combine(issues: ok(issuesJSON), prs: ok(prsJSON)) {
    t.eq(xs.count, 5)
    t.expect(zip(xs, xs.dropFirst()).allSatisfy { $0.updatedAt >= $1.updatedAt }, "sorted")
  } else { t.fail("combine both") }
  // One-sided odd failure → the other half.
  if case .success(let xs) = GitHubFetchImpl.combine(issues: ok(issuesJSON), prs: bad("weird\n")) {
    t.eq(xs.map(\.kind), [.issue, .issue])
  } else { t.fail("one-sided failure should keep issues") }
  if case .success(let xs) = GitHubFetchImpl.combine(issues: nil, prs: ok(prsJSON)) {
    t.eq(xs.count, 3)
  } else { t.fail("missing issues result should keep PRs") }
  // Auth / network / timeout / not-a-repo fail the whole fetch.
  t.eq(
    GitHubFetchImpl.combine(issues: bad("please run: gh auth login"), prs: ok(prsJSON)),
    .failure(GitHubErrors.notAuthed))
  t.eq(
    GitHubFetchImpl.combine(issues: ok(issuesJSON), prs: Shell.Result(status: 124, stdout: "", stderr: "")),
    .failure(GitHubErrors.timedOut))
  t.eq(
    GitHubFetchImpl.combine(issues: disabled, prs: bad("error connecting to api.github.com")),
    .failure(GitHubErrors.offline))
  // Both fail with odd errors → first error.
  t.eq(
    GitHubFetchImpl.combine(issues: bad("first\n"), prs: bad("second\n")),
    .failure(GitHubError("first")))

  // MARK: prompts
  let ip = GitHubAssign.prompt(for: i)
  t.expect(ip.hasPrefix("Work on GitHub issue #12: Crash when opening settings"), ip)
  t.expect(ip.contains("https://github.com/acme/app/issues/12"))
  t.expect(ip.contains("2. boom"))
  t.expect(ip.contains("Labels: bug, p1"))
  t.expect(ip.contains("tests"))
  t.expect(ip.contains("Don't push"))
  var big = i
  big.body = String(repeating: "x", count: 20_000) + "END"
  let bp = GitHubAssign.prompt(for: big)
  t.expect(bp.count < 9_500, "truncated prompt length \(bp.count)")
  t.expect(!bp.contains("END"))
  t.expect(bp.contains("truncated"))
  var nobody = i
  nobody.body = "  \n"
  t.expect(!GitHubAssign.prompt(for: nobody).contains("---"))
  let pp = GitHubAssign.prompt(for: p)
  t.expect(pp.hasPrefix("Review/continue GitHub PR #34: Add dark mode"), pp)
  t.expect(pp.contains("https://github.com/acme/app/pull/34"))
  t.expect(pp.contains("`feat/dark-mode` → `main`"))
  t.expect(pp.contains("Implements dark mode."))
  t.expect(pp.contains("CI failing"))
  t.expect(pp.contains("changes requested"))
  t.expect(pp.contains("draft"))
  t.expect(pp.contains("gh pr view 34 --comments"))
  t.expect(pp.contains("gh pr diff 34"))

  // MARK: remote helpers
  t.eq(GitHubAssignImpl.ownerRepo(fromPRURL: "https://github.com/acme/app/pull/34"), "acme/app")
  t.eq(GitHubAssignImpl.ownerRepo(fromRemote: "git@github.com:acme/app.git"), "acme/app")
  t.eq(GitHubAssignImpl.ownerRepo(fromRemote: "https://github.com/acme/app"), "acme/app")
  t.eq(GitHubAssignImpl.ownerRepo(fromRemote: "ssh://git@github.com/acme/app.git/"), "acme/app")

  githubLabelColorTests(t, issue: i, pr: p)
  githubFeedCacheTests(t, items: issues + prs)

  try githubWorkspaceTests(t)
}

private func githubLabelColorTests(_ t: T, issue i: GitHubItem, pr p: GitHubItem) {
  // MARK: label colors parsed from gh JSON
  t.eq(i.labelColors, ["bug": "d73a4a", "p1": "000000"])
  t.eq(p.labelColors, [:])  // label without a color
  let odd = GitHubFeedFetcher.parseIssues("""
    [{"number": 1, "title": "x", "labels": [
      {"name": "hash", "color": "#ABCDEF"}, {"name": "bad", "color": "zzz"},
      {"name": "short", "color": "fff"}, {"name": "num", "color": 123}, {"color": "ffffff"}]}]
    """)
  t.eq(odd.first?.labels, ["hash", "bad", "short", "num"])
  t.eq(odd.first?.labelColors, ["hash": "abcdef"])

  // MARK: tolerant decode (older persisted JSON has no labelColors)
  let dec = JSONDecoder()
  dec.dateDecodingStrategy = .iso8601
  let enc = JSONEncoder()
  enc.dateEncodingStrategy = .iso8601
  let legacy = """
    {"kind": "issue", "number": 7, "title": "Old", "body": "", "url": "u", "state": "OPEN",
     "author": "a", "labels": ["bug"], "assignees": [], "commentCount": 1,
     "createdAt": "2026-11-20T15:04:05Z", "updatedAt": "2026-11-21T15:04:05Z", "isDraft": false}
    """
  let old = try? dec.decode(GitHubItem.self, from: Data(legacy.utf8))
  t.eq(old?.number, 7)
  t.eq(old?.labels, ["bug"])
  t.eq(old?.labelColors, [:])
  t.eq(old?.ci, nil)
  t.eq(old?.isCrossRepository, false)
  let minimal = try? dec.decode(
    GitHubItem.self, from: Data(#"{"kind":"pullRequest","number":2,"title":"t","createdAt":"2026-11-20T15:04:05Z"}"#.utf8))
  t.eq(minimal?.updatedAt, minimal?.createdAt)
  t.eq(minimal?.state, "OPEN")
  let rt = (try? enc.encode(i)).flatMap { try? dec.decode(GitHubItem.self, from: $0) }
  t.eq(rt, i)
  let rtp = (try? enc.encode(p)).flatMap { try? dec.decode(GitHubItem.self, from: $0) }
  t.eq(rtp, p)
  var forkPR = p
  forkPR.isCrossRepository = true
  let rtf = (try? enc.encode(forkPR)).flatMap { try? dec.decode(GitHubItem.self, from: $0) }
  t.eq(rtf?.isCrossRepository, true)

  // MARK: color math
  typealias C = GitHubLabelColor
  t.eq(C.parse("ff0000"), C.RGB(r: 1, g: 0, b: 0))
  t.eq(C.parse("#00FF00"), C.RGB(r: 0, g: 1, b: 0))
  t.eq(C.parse("12345"), nil)
  t.eq(C.parse("gggggg"), nil)
  func close(_ a: C.RGB, _ b: C.RGB) -> Bool {
    abs(a.r - b.r) < 0.01 && abs(a.g - b.g) < 0.01 && abs(a.b - b.b) < 0.01
  }
  // HSL round-trip.
  for hex in ["d73a4a", "1d76db", "7057ff", "a2eeef", "fbca04", "0e8a16", "808080"] {
    let c = C.parse(hex)!
    let (h, s, l) = C.hsl(c)
    t.expect(close(C.rgb(h: h, s: s, l: l), c), "hsl round-trip \(hex)")
  }
  // Bright colors are left alone on dark; black becomes a readable light grey.
  let bright = C.parse("fbca04")!
  t.eq(C.darkForeground(bright), bright)
  let black = C.darkForeground(C.parse("000000")!)
  t.expect(close(black, C.RGB(r: 0.6, g: 0.6, b: 0.6)), "black → grey \(black)")
  // Dark red is lightened but keeps its hue.
  let red = C.parse("b60205")!
  let redFG = C.darkForeground(red)
  t.expect(C.perceivedLightness(redFG) > C.perceivedLightness(red), "lighter")
  t.expect(abs(C.hsl(redFG).h - C.hsl(red).h) < 0.01, "same hue")
  // Pale colors are darkened on light backgrounds; saturated dark ones untouched.
  let pale = C.parse("ededed")!
  t.expect(C.perceivedLightness(C.lightForeground(pale)) < 0.6, "pale darkened")
  t.eq(C.lightForeground(red), red)
}

private func githubFeedCacheTests(_ t: T, items: [GitHubItem]) {
  // MARK: feed cache
  let dir = URL(fileURLWithPath: scratchDir("gh-cache")).appendingPathComponent("github")
  defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
  let cache = GitHubFeedCache(dir: dir)
  let a = UUID()
  let b = UUID()
  t.eq(cache.load(a), nil)  // missing file (and missing dir)
  let fetched = Date(timeIntervalSince1970: 1_795_187_045)
  cache.save(a, GitHubFeed(items: items, fetchedAt: fetched, error: "ignored", errorKind: .offline))
  cache.save(b, GitHubFeed(items: items))  // never fetched → not written
  cache.flush()
  let loaded = cache.load(a)
  t.eq(loaded?.items, items)
  t.eq(loaded?.fetchedAt, fetched)
  t.eq(loaded?.error, nil)  // error state isn't persisted
  t.eq(loaded?.errorKind, nil)
  t.eq(cache.load(b), nil)
  t.eq(Set(cache.loadAll([a, b]).keys), [a])
  // Sub-second times survive (millisecond precision).
  cache.save(b, GitHubFeed(items: [], fetchedAt: Date(timeIntervalSince1970: 100.75)))
  cache.flush()
  t.expect(abs((cache.load(b)?.fetchedAt?.timeIntervalSince1970 ?? 0) - 100.75) < 0.001)
  t.eq(cache.load(b)?.items, [])
  // Corrupt / wrong-shape files → nil, no crash.
  let corrupt = UUID()
  try? Data("{not json".utf8).write(to: dir.appendingPathComponent("\(corrupt.uuidString).json"))
  t.eq(cache.load(corrupt), nil)
  try? Data(#"{"fetchedAt": 5, "items": "nope"}"#.utf8).write(to: dir.appendingPathComponent("\(corrupt.uuidString).json"))
  t.eq(cache.load(corrupt), nil)
  // Delete.
  cache.delete(a)
  cache.flush()
  t.eq(cache.load(a), nil)
  t.expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(a.uuidString).json").path))
}

private func githubWorkspaceTests(_ t: T) throws {
  // worktree: false → repo untouched.
  let repo = gh_makeRepo()
  defer { removeCheckout(repo) }
  let iss = GitHubItem(kind: .issue, number: 42, title: "Fix the thing")
  if case .success(let r) = GitHubAssign.prepareWorkspace(
    repo: repo, item: iss, branch: "issue-42-fix-the-thing", worktree: false, root: "sibling")
  {
    t.eq(r.cwd, repo)
    t.eq(r.branch, nil)
  } else { t.fail("worktree:false failed") }

  // Issue → new worktree on a new branch from the default branch (even when HEAD is elsewhere).
  sh(repo, ["checkout", "-q", "-b", "other"])
  try? "other\n".write(toFile: repo + "/other.txt", atomically: true, encoding: .utf8)
  sh(repo, ["add", "."])
  sh(repo, ["commit", "-q", "-m", "other"])
  let mainSHA = rev(repo, ["rev-parse", "main"])
  switch GitHubAssign.prepareWorkspace(
    repo: repo, item: iss, branch: "issue-42-fix-the-thing", worktree: true, root: "sibling")
  {
  case .success(let r):
    t.eq(r.cwd, repo + ".worktrees/issue-42-fix-the-thing")
    t.eq(r.branch, "issue-42-fix-the-thing")
    t.eq(rev(r.cwd, ["rev-parse", "--abbrev-ref", "HEAD"]), "issue-42-fix-the-thing")
    t.eq(rev(r.cwd, ["rev-parse", "HEAD"]), mainSHA)
    t.expect(!FileManager.default.fileExists(atPath: r.cwd + "/other.txt"))
    t.eq(rev(repo, ["rev-parse", "--abbrev-ref", "HEAD"]), "other")  // user's checkout untouched
  case .failure(let e): t.fail("issue worktree: \(e.message)")
  }
  // Again → reuses the existing worktree.
  if case .success(let r) = GitHubAssign.prepareWorkspace(
    repo: repo, item: iss, branch: "issue-42-fix-the-thing", worktree: true, root: "sibling")
  {
    t.eq(r.cwd, repo + ".worktrees/issue-42-fix-the-thing")
  } else { t.fail("issue worktree reuse failed") }
  // Empty branch → derived name; invalid name → error.
  if case .success(let r) = GitHubAssign.prepareWorkspace(
    repo: repo, item: GitHubItem(kind: .issue, number: 43, title: "Another one"), branch: "",
    worktree: true, root: "sibling")
  {
    t.eq(r.branch, "issue-43-another-one")
  } else { t.fail("derived branch failed") }
  if case .failure(let e) = GitHubAssign.prepareWorkspace(
    repo: repo, item: iss, branch: "bad..name", worktree: true, root: "sibling")
  {
    t.expect(e.message.contains("valid branch"), e.message)
  } else { t.fail("invalid branch accepted") }
  // Custom root: <root>/<repo name>/<branch>.
  let root = scratchDir("gh-root")
  defer { try? FileManager.default.removeItem(atPath: root) }
  if case .success(let r) = GitHubAssign.prepareWorkspace(
    repo: repo, item: GitHubItem(kind: .issue, number: 44, title: "x"), branch: "feat/x",
    worktree: true, root: root)
  {
    t.eq(r.cwd, root + "/" + URL(fileURLWithPath: repo).lastPathComponent + "/feat__x")
  } else { t.fail("custom root failed") }

  // PR → fetch refs/pull/N/head from a bare "origin" into a local branch + worktree.
  let origin = scratchDir("gh-origin")
  defer { try? FileManager.default.removeItem(atPath: origin) }
  sh(origin, ["init", "-q", "--bare", "-b", "main"])
  sh(repo, ["remote", "add", "origin", origin])
  sh(repo, ["push", "-q", "origin", "main"])
  sh(repo, ["checkout", "-q", "-b", "pr-src", "main"])
  try? "pr\n".write(toFile: repo + "/pr.txt", atomically: true, encoding: .utf8)
  sh(repo, ["add", "."])
  sh(repo, ["commit", "-q", "-m", "pr work"])
  let prSHA = rev(repo, ["rev-parse", "HEAD"])
  sh(repo, ["push", "-q", "origin", "HEAD:refs/pull/7/head"])
  sh(repo, ["checkout", "-q", "other"])
  sh(repo, ["branch", "-q", "-D", "pr-src"])
  sh(repo, ["fetch", "-q", "origin"])
  sh(repo, ["remote", "set-head", "origin", "main"])

  let pr = GitHubItem(
    kind: .pullRequest, number: 7, title: "PR", url: "https://github.com/acme/app/pull/7",
    headBranch: "feature-x", baseBranch: "main")
  if case .success(let r) = GitHubAssign.prepareWorkspace(
    repo: repo, item: pr, branch: "pr-noworktree", worktree: false, root: "sibling")
  {
    t.eq(r.cwd, repo)
    t.eq(r.branch, nil)
    t.expect(!GitHubAssignImpl.branchExists(repo, "pr-noworktree"))
  } else { t.fail("pr worktree:false failed") }
  switch GitHubAssign.prepareWorkspace(
    repo: repo, item: pr, branch: "feature-x", worktree: true, root: "sibling")
  {
  case .success(let r):
    t.eq(r.cwd, repo + ".worktrees/feature-x")
    t.eq(r.branch, "feature-x")
    t.eq(rev(r.cwd, ["rev-parse", "HEAD"]), prSHA)
    t.expect(FileManager.default.fileExists(atPath: r.cwd + "/pr.txt"))
  case .failure(let e): t.fail("pr worktree: \(e.message)")
  }
  // Again → same worktree.
  if case .success(let r) = GitHubAssign.prepareWorkspace(
    repo: repo, item: pr, branch: "feature-x", worktree: true, root: "sibling")
  {
    t.eq(r.cwd, repo + ".worktrees/feature-x")
  } else { t.fail("pr worktree reuse failed") }
  // Branch exists but no worktree (removed) → worktree on the existing branch.
  _ = Git.removeWorktree(repo: repo, path: repo + ".worktrees/feature-x", force: true)
  t.expect(GitHubAssignImpl.branchExists(repo, "feature-x"))
  if case .success(let r) = GitHubAssign.prepareWorkspace(
    repo: repo, item: pr, branch: "feature-x", worktree: true, root: "sibling")
  {
    t.eq(r.cwd, repo + ".worktrees/feature-x")
    t.eq(rev(r.cwd, ["rev-parse", "HEAD"]), prSHA)
  } else { t.fail("pr existing branch failed") }
  // Fork PR whose head is "main" → uses pr-<n> instead of clobbering main.
  if case .success(let r) = GitHubAssign.prepareWorkspace(
    repo: repo, item: pr, branch: "main", worktree: true, root: "sibling")
  {
    t.eq(r.branch, "pr-7")
    t.eq(rev(r.cwd, ["rev-parse", "HEAD"]), prSHA)
    t.eq(rev(repo, ["rev-parse", "main"]), rev(repo, ["rev-parse", "origin/main"]))
  } else { t.fail("pr main-head failed") }
  // Missing PR → friendly error.
  var missing = pr
  missing.number = 99
  if case .failure(let e) = GitHubAssign.prepareWorkspace(
    repo: repo, item: missing, branch: "nope", worktree: true, root: "sibling")
  {
    t.expect(e.message.contains("#99"), e.message)
  } else { t.fail("missing PR succeeded") }

  try githubPRSafetyTests(t, repo: repo, prSHA: prSHA)
}

/// PR workspaces never touch the user's branches: fork head-name collisions, force-pushes,
/// fast-forwards, fetch failures, and branches checked out in the main checkout.
/// `repo` has a bare "origin" serving refs/pull/7/head = `prSHA`; its main checkout is on "other".
private func githubPRSafetyTests(_ t: T, repo: String, prSHA: String) throws {
  func prepare(_ item: GitHubItem, _ branch: String) -> Result<(cwd: String, branch: String?), GitHubError> {
    GitHubAssign.prepareWorkspace(repo: repo, item: item, branch: branch, worktree: true, root: "sibling")
      .map { ($0.cwd, $0.branch) }
  }
  func tip(_ ref: String) -> String { rev(repo, ["rev-parse", ref]) }
  /// New commit on `parent` (same tree), published as refs/pull/<n>/head (forced).
  func publish(_ n: Int, parent: String, _ msg: String) -> String {
    let c = rev(repo, ["commit-tree", "\(parent)^{tree}", "-p", parent, "-m", msg])
    sh(repo, ["push", "-q", "-f", "origin", "\(c):refs/pull/\(n)/head"])
    return c
  }
  let mainSHA = tip("main")
  let otherSHA = tip("other")

  // Fork PR whose head name equals local branches ("develop" unchecked-out, "other" checked
  // out in the main checkout) → pr-<n>; neither local branch moves.
  sh(repo, ["branch", "-q", "develop", "main"])
  var fork = GitHubItem(
    kind: .pullRequest, number: 7, title: "Fork", url: "https://github.com/acme/app/pull/7",
    headBranch: "develop", baseBranch: "main", isCrossRepository: true)
  t.eq(GitHubAssign.branchName(for: fork), "pr-7")
  for head in ["develop", "other"] {
    fork.headBranch = head
    switch prepare(fork, head) {
    case .success(let r):
      t.eq(r.branch, "pr-7")
      t.expect(r.cwd != repo, "fork PR must not use the main checkout")
      t.eq(rev(r.cwd, ["rev-parse", "HEAD"]), prSHA)
    case .failure(let e): t.fail("fork PR (\(head)): \(e.message)")
    }
  }
  t.eq(tip("develop"), mainSHA)
  t.eq(tip("other"), otherSHA)
  t.eq(rev(repo, ["rev-parse", "--abbrev-ref", "HEAD"]), "other")

  // PR 8: first assignment creates feat-8 at the head.
  let pr8 = GitHubItem(
    kind: .pullRequest, number: 8, title: "PR 8", url: "https://github.com/acme/app/pull/8",
    headBranch: "feat-8", baseBranch: "main")
  let c1 = publish(8, parent: mainSHA, "v1")
  let wt8 = repo + ".worktrees/feat-8"
  if case .success(let r) = prepare(pr8, "feat-8") {
    t.eq(r.cwd, wt8)
    t.eq(r.branch, "feat-8")
    t.eq(rev(r.cwd, ["rev-parse", "HEAD"]), c1)
  } else { t.fail("pr 8 first") }
  _ = Git.removeWorktree(repo: repo, path: wt8, force: true)

  // Author force-pushes a non-descendant → feat-8 untouched; feat-8-2 at the new head.
  let c2 = publish(8, parent: mainSHA, "v2 (rebased)")
  t.expect(c2 != c1)
  switch prepare(pr8, "feat-8") {
  case .success(let r):
    t.eq(r.branch, "feat-8-2")
    t.eq(r.cwd, repo + ".worktrees/feat-8-2")
    t.eq(rev(r.cwd, ["rev-parse", "HEAD"]), c2)
  case .failure(let e): t.fail("force-pushed PR: \(e.message)")
  }
  t.eq(tip("feat-8"), c1)

  // New commit on top → the existing feat-8-2 worktree is fast-forwarded and reused.
  let c3 = publish(8, parent: c2, "v3")
  if case .success(let r) = prepare(pr8, "feat-8") {
    t.eq(r.branch, "feat-8-2")
    t.eq(r.cwd, repo + ".worktrees/feat-8-2")
    t.eq(rev(r.cwd, ["rev-parse", "HEAD"]), c3)
  } else { t.fail("ff in worktree") }
  t.eq(tip("feat-8"), c1)
  // Asked to wait (a fork's pull request): the existing worktree is handed back as it is,
  // with the commit to move it to, and moves only when the caller says so.
  let c3b = publish(8, parent: c3, "v3b")
  if case .success(let r) = GitHubAssign.prepareWorkspace(
    repo: repo, item: pr8, branch: "feat-8", worktree: true, root: "sibling", deferUpdate: true)
  {
    t.eq(r.cwd, repo + ".worktrees/feat-8-2")
    t.eq(r.pendingUpdate, c3b)
    t.eq(rev(r.cwd, ["rev-parse", "HEAD"]), c3)
    t.expect((try? GitHubAssign.fastForward(r.cwd, to: c3b).get()) != nil)
    t.eq(rev(r.cwd, ["rev-parse", "HEAD"]), c3b)
  } else { t.fail("deferred update") }
  // The fork's next commit tracks a file the worktree has as an ignored local one, and a
  // hook in a folder the repository points `core.hooksPath` at: the update refuses rather
  // than overwrite the file, and once it goes through, the fork's hook doesn't run.
  func publishAdding(_ n: Int, parent: String, _ files: [(path: String, mode: String, text: String)]) -> String {
    let index = repo + "/.git/walrus-test-index"
    defer { try? FileManager.default.removeItem(atPath: index) }
    var env = Shell.environment
    env["GIT_INDEX_FILE"] = index
    _ = Shell.runBytes(["git", "-C", repo, "read-tree", parent], env: env)
    for f in files {
      let blob = Shell.runWithInput(
        Shell.which("git")!, ["-C", repo, "hash-object", "-w", "--stdin"], input: f.text, cwd: nil, timeout: 30
      ).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      _ = Shell.runBytes(["git", "-C", repo, "update-index", "--add", "--cacheinfo", "\(f.mode),\(blob),\(f.path)"], env: env)
    }
    let tree = String(decoding: Shell.runBytes(["git", "-C", repo, "write-tree"], env: env).stdout, as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let c = rev(repo, ["commit-tree", tree, "-p", parent, "-m", "fork files"])
    sh(repo, ["push", "-q", "-f", "origin", "\(c):refs/pull/\(n)/head"])
    return c
  }
  let c3c = publishAdding(8, parent: c3b, [
    (".env", "100644", "from the fork\n"), (".hooks/post-merge", "100755", "#!/bin/sh\ntouch HOOK_RAN\n"),
  ])
  let wt82 = repo + ".worktrees/feat-8-2"
  try "secret\n".write(toFile: wt82 + "/.env", atomically: true, encoding: .utf8)
  try ".env\n".write(toFile: repo + "/.git/info/exclude", atomically: true, encoding: .utf8)
  sh(repo, ["config", "core.hooksPath", ".hooks"])
  if case .success(let r) = GitHubAssign.prepareWorkspace(
    repo: repo, item: pr8, branch: "feat-8", worktree: true, root: "sibling", deferUpdate: true)
  {
    t.eq(r.pendingUpdate, c3c)
    if case .failure(let e) = GitHubAssign.fastForward(r.cwd, to: c3c) {
      t.expect(e.message.contains(".env"), e.message)
    } else {
      t.fail("fast-forwarded over an ignored local file")
    }
    t.eq(try? String(contentsOfFile: wt82 + "/.env", encoding: .utf8), "secret\n")
    t.eq(rev(r.cwd, ["rev-parse", "HEAD"]), c3b)
    try FileManager.default.removeItem(atPath: wt82 + "/.env")
    t.expect((try? GitHubAssign.fastForward(r.cwd, to: c3c).get()) != nil)
    t.eq(rev(r.cwd, ["rev-parse", "HEAD"]), c3c)
    t.expect(!FileManager.default.fileExists(atPath: wt82 + "/HOOK_RAN"), "the fork's hook didn't run")
  } else { t.fail("deferred update with fork files") }
  sh(repo, ["config", "--unset", "core.hooksPath"])
  try? FileManager.default.removeItem(atPath: repo + "/.git/info/exclude")
  if case .success(let r) = GitHubAssign.prepareWorkspace(
    repo: repo, item: pr8, branch: "feat-8", worktree: true, root: "sibling", deferUpdate: true)
  {
    t.eq(r.pendingUpdate, nil)  // already there
  } else { t.fail("deferred update, up to date") }

  // Branch without a worktree, behind the head → fast-forwarded, then checked out.
  _ = Git.removeWorktree(repo: repo, path: repo + ".worktrees/feat-8-2", force: true)
  let c4 = publish(8, parent: c3c, "v4")
  if case .success(let r) = prepare(pr8, "feat-8-2") {
    t.eq(r.branch, "feat-8-2")
    t.eq(rev(r.cwd, ["rev-parse", "HEAD"]), c4)
  } else { t.fail("ff branch") }
  t.eq(tip("feat-8-2"), c4)
  _ = Git.removeWorktree(repo: repo, path: repo + ".worktrees/feat-8-2", force: true)

  // Fetch failure with an existing branch → error, not the stale branch.
  let originURL = rev(repo, ["remote", "get-url", "origin"])
  sh(repo, ["remote", "set-url", "origin", originURL + "-missing"])
  if case .failure(let e) = prepare(pr8, "feat-8-2") {
    t.expect(e.message.contains("#8"), e.message)
  } else { t.fail("fetch failure with existing branch succeeded") }
  t.expect(!FileManager.default.fileExists(atPath: repo + ".worktrees/feat-8-2"))
  // …but an existing worktree for the PR is still handed back offline.
  if case .success(let r) = prepare(pr8, "pr-x-offline") {
    t.fail("missing branch offline should fail, got \(r.cwd)")
  }
  _ = Git.addWorktree(repo: repo, branch: "feat-8-2", root: "sibling")
  if case .success(let r) = prepare(pr8, "feat-8-2") {
    t.eq(r.cwd, repo + ".worktrees/feat-8-2")
  } else { t.fail("offline reuse of existing worktree") }
  sh(repo, ["remote", "set-url", "origin", originURL])

  // Branch checked out in the main checkout → never returned; PR gets a suffixed branch,
  // an issue gets a clear error.
  t.eq(GitHubAssignImpl.existingWorktree(repo, "other"), nil)
  t.expect(GitHubAssignImpl.isCheckedOutInMain(repo, "other"))
  var same = pr8
  same.headBranch = "other"
  switch prepare(same, "other") {
  case .success(let r):
    t.expect(r.cwd != repo, "PR must not use the main checkout")
    t.eq(r.branch, "other-2")
    t.eq(rev(r.cwd, ["rev-parse", "HEAD"]), c4)
  case .failure(let e): t.fail("PR on main-checkout branch: \(e.message)")
  }
  t.eq(tip("other"), otherSHA)
  if case .failure(let e) = prepare(GitHubItem(kind: .issue, number: 50, title: "x"), "other") {
    t.expect(e.message.contains("main checkout"), e.message)
  } else { t.fail("issue on main-checkout branch succeeded") }
  t.eq(rev(repo, ["rev-parse", "--abbrev-ref", "HEAD"]), "other")
  // Scratch ref holds the PR head; no PR head ever lands in refs/heads by force.
  t.eq(tip(GitHubAssignImpl.scratchRef(8)), c4)
}

/// Read-only live fetch against this checkout's GitHub remote. Set WALRUS_LIVE=1.
func githubLiveTests(_ t: T) throws {
  guard ProcessInfo.processInfo.environment["WALRUS_LIVE"] == "1" else {
    print("  (skipped; set WALRUS_LIVE=1)")
    return
  }
  guard Shell.which("gh") != nil else {
    print("  (skipped; gh not installed)")
    return
  }
  let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().path
  let start = Date()
  let r = GitHubFeedFetcher.fetch(repo: repo)
  let secs = String(format: "%.1fs", Date().timeIntervalSince(start))
  switch r {
  case .success(let items):
    let feed = GitHubFeed(items: items, fetchedAt: Date())
    print("  live fetch \(repo) (\(secs)): \(feed.issues.count) issues, \(feed.pullRequests.count) PRs")
    for it in items.prefix(5) { print("    \(it.id) \(it.title)") }
    t.expect(zip(items, items.dropFirst()).allSatisfy { $0.updatedAt >= $1.updatedAt }, "sorted")
  case .failure(let e):
    print("  live fetch (\(secs)): FAILED \(e.message)")
    t.fail("fetch failed: \(e.message)")
  }
  // The issue editor's choices, for a new issue (reads only).
  switch GitHubIssues.form(cwd: repo, item: nil) {
  case .success(let form):
    print("  issue form: \(form.labels.count) labels, \(form.people.count) people")
    t.expect(!form.incomplete)
  case .failure(let e): t.fail("issue form: \(e.message)")
  }
  // A non-GitHub directory gives a friendly error.
  let tmp = scratchDir("gh-live")
  defer { try? FileManager.default.removeItem(atPath: tmp) }
  if case .failure(let e) = GitHubFeedFetcher.fetch(repo: tmp) {
    print("  non-repo error: \(e.message)")
    t.eq(e, GitHubErrors.notGitHubRepo)
  } else { t.fail("non-repo fetch succeeded") }
}
