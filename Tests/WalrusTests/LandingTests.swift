import Foundation
import WalrusCore

private func sh(_ cwd: String, _ args: [String]) {
  Shell.run(["git", "-C", cwd] + args)
}

extension Result {
  fileprivate var isOK: Bool { if case .success = self { return true } else { return false } }
}

private func commit(_ dir: String, _ name: String, _ message: String) {
  try? "\(message)\n".write(toFile: dir + "/" + name, atomically: true, encoding: .utf8)
  sh(dir, ["add", "-A"])
  sh(dir, ["commit", "-q", "-m", message])
}

/// Wording and refusal order of the merge confirmation, with no repository involved.
func landingMergePlanTests(_ t: T) throws {
  var f = MergePlan.Facts(worktree: "/tmp/wt")
  t.eq(MergePlan(f).refusal, "This thread's folder isn't a Git worktree.")
  t.eq(MergePlan(f).title, "Can't merge this thread's branch")

  f.mainRepo = "/tmp/repo"
  f.isMainCheckout = true
  t.expect(MergePlan(f).refusal?.contains("main checkout") == true)
  f.isMainCheckout = false
  t.expect(MergePlan(f).refusal?.contains("detached HEAD") == true)
  f.branch = "feat/x"
  t.expect(MergePlan(f).refusal?.contains("base branch") == true)
  f.base = "main"
  f.mainBranch = "other"
  f.ahead = 2
  var plan = MergePlan(f)
  t.expect(plan.refusal?.contains("is on 'other', not 'main'") == true)
  t.eq(plan.title, "Can't merge 'feat/x' into 'main'")
  t.eq(plan.message, plan.refusal ?? "")
  f.mainBranch = nil
  t.eq(MergePlan(f).refusal, "The main checkout is on a detached HEAD.")
  f.mainBranch = "main"
  f.mainDirty = true
  t.expect(MergePlan(f).refusal?.contains("uncommitted changes") == true)
  f.mainDirty = false
  f.ahead = 0
  t.eq(MergePlan(f).refusal, "'feat/x' has no commits that aren't already on 'main'.")
  f.branch = "main"
  t.eq(MergePlan(f).refusal, "The worktree is already on 'main'.")

  f.branch = "feat/x"
  f.ahead = 1
  plan = MergePlan(f)
  t.expect(plan.canMerge)
  t.eq(plan.title, "Merge 'feat/x' into 'main'?")
  t.expect(plan.message.hasPrefix("1 commit from 'feat/x' will be merged into 'main' in /tmp/repo"))
  t.expect(plan.message.contains("Nothing is pushed"))
  t.expect(!plan.message.contains("uncommitted"))
  t.eq(plan.successSummary, "Merged 'feat/x' into 'main' (1 commit). Not pushed.")
  f.ahead = 3
  f.worktreeDirty = true
  plan = MergePlan(f)
  t.expect(plan.canMerge, "a dirty worktree warns, it doesn't refuse")
  t.expect(plan.message.hasPrefix("3 commits from"))
  t.expect(plan.message.contains("will NOT be merged"))
}

/// The plan read from real (temporary, local-only) repositories, and the merge it describes.
func landingMergeRepoTests(_ t: T) throws {
  let dir = makeRepo()
  let wtRoot = dir + "-wts"
  defer {
    try? FileManager.default.removeItem(atPath: dir)
    try? FileManager.default.removeItem(atPath: wtRoot)
  }
  commit(dir, "a.txt", "first")
  t.expect(Git.mergePlan(worktree: dir).refusal?.contains("main checkout") == true)
  t.expect(Git.mergePlan(worktree: "/nonexistent-walrus-dir").refusal?.contains("isn't a Git worktree") == true)

  guard case .success(let wt) = Git.addWorktree(repo: dir, branch: "feat/land", root: wtRoot) else {
    t.fail("addWorktree"); return
  }
  var plan = Git.mergePlan(worktree: wt)
  t.eq(plan.branch, "feat/land")
  t.eq(plan.base, "main")
  t.eq(plan.ahead, 0)
  t.expect(!plan.canMerge, "nothing to merge yet")

  commit(wt, "one.txt", "feat: one")
  commit(wt, "two.txt", "feat: two")
  try? "wip\n".write(toFile: wt + "/wip.txt", atomically: true, encoding: .utf8)
  plan = Git.mergePlan(worktree: wt)
  t.expect(plan.canMerge)
  t.eq(plan.ahead, 2)
  t.expect(plan.worktreeDirty)
  t.eq(URL(fileURLWithPath: plan.mainRepo).resolvingSymlinksInPath().path, dir)
  // A subfolder of the worktree gives the same plan.
  try? FileManager.default.createDirectory(atPath: wt + "/sub", withIntermediateDirectories: true)
  t.eq(Git.mergePlan(worktree: wt + "/sub").ahead, 2)

  // The main checkout's state turns into the same refusals mergeIntoBase gives.
  sh(dir, ["checkout", "-q", "-b", "other"])
  plan = Git.mergePlan(worktree: wt)
  t.expect(plan.refusal?.contains("is on 'other'") == true)
  if case .failure(let e) = Git.mergeIntoBase(mainRepo: dir, branch: plan.branch, base: plan.base) {
    t.eq(e.message, plan.refusal ?? "")
  } else {
    t.fail("merge ran on the wrong branch")
  }
  t.eq(Git.currentBranch(dir), "other")
  sh(dir, ["checkout", "-q", "main"])
  try? "dirty\n".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
  t.expect(Git.mergePlan(worktree: wt).refusal?.contains("uncommitted changes") == true)
  sh(dir, ["checkout", "--", "a.txt"])

  // A conflict aborts and leaves the main checkout as it was.
  commit(dir, "one.txt", "main: conflicting one")
  let before = try git(dir, ["rev-parse", "HEAD"])
  plan = Git.mergePlan(worktree: wt)
  t.expect(plan.canMerge, "a conflict is only found by merging")
  t.expect(!Git.mergeIntoBase(mainRepo: dir, branch: "feat/land", base: "main").isOK)
  t.eq(try git(dir, ["rev-parse", "HEAD"]), before)
  t.eq(try git(dir, ["status", "--porcelain", "--untracked-files=no"]), "")
  t.expect(!FileManager.default.fileExists(atPath: dir + "/two.txt"))

  // Resolve on the branch, then the merge lands; uncommitted worktree files stay behind.
  sh(wt, ["rm", "-q", "one.txt"])
  sh(wt, ["commit", "-q", "-m", "drop one"])
  sh(dir, ["rm", "-q", "one.txt"])
  sh(dir, ["commit", "-q", "-m", "main: drop one"])
  plan = Git.mergePlan(worktree: wt)
  t.expect(plan.canMerge)
  t.expect(Git.mergeIntoBase(mainRepo: plan.mainRepo, branch: plan.branch, base: plan.base).isOK)
  t.expect(FileManager.default.fileExists(atPath: dir + "/two.txt"))
  t.expect(!FileManager.default.fileExists(atPath: dir + "/wip.txt"))
  t.expect(try git(dir, ["log", "-1", "--format=%s"]).contains("Merge branch 'feat/land'"))
  t.eq(Git.mergePlan(worktree: wt).refusal, "'feat/land' has no commits that aren't already on 'main'.")
}

/// Create Pull Request: prefills from a temp repo with a local bare remote, the argv, and
/// the error wording. No `gh` runs.
func landingPullRequestTests(_ t: T) throws {
  t.eq(PullRequestDefaults.title(lastSubject: "feat: x", ahead: 2, threadTitle: "Thread", branch: "b"), "feat: x")
  t.eq(PullRequestDefaults.title(lastSubject: "base commit", ahead: 0, threadTitle: " Thread ", branch: "b"), "Thread")
  t.eq(PullRequestDefaults.title(lastSubject: "base commit", ahead: 0, threadTitle: "", branch: "b"), "base commit")
  t.eq(PullRequestDefaults.title(lastSubject: nil, ahead: 0, threadTitle: "", branch: "b"), "b")

  let dir = makeRepo()
  let remote = dir + "-remote.git"
  defer {
    try? FileManager.default.removeItem(atPath: dir)
    try? FileManager.default.removeItem(atPath: remote)
  }
  t.eq(Git.lastCommitSubject(dir), nil)
  commit(dir, "a.txt", "first")
  var d = Git.pullRequestDefaults(dir, threadTitle: "Thread title")
  t.expect(!d.hasRemote)
  t.expect(d.needsPush)
  t.eq(d.title, "Thread title")
  t.eq(d.base, "main")

  sh(FileManager.default.temporaryDirectory.path, ["init", "-q", "--bare", remote])
  sh(dir, ["remote", "add", "origin", remote])
  t.expect(Git.push(dir).isOK)
  t.expect(!Git.needsPush(dir))
  sh(dir, ["checkout", "-q", "-b", "feat/pr"])
  d = Git.pullRequestDefaults(dir, threadTitle: "Thread title")
  t.eq(d.branch, "feat/pr")
  t.expect(d.hasRemote)
  t.expect(d.needsPush, "no upstream yet")
  t.eq(d.title, "Thread title")
  commit(dir, "b.txt", "feat: add b")
  d = Git.pullRequestDefaults(dir, threadTitle: "Thread title")
  t.eq(d.title, "feat: add b")
  t.expect(Git.push(dir).isOK)
  t.expect(!Git.pullRequestDefaults(dir, threadTitle: "").needsPush)
  commit(dir, "c.txt", "feat: add c")
  t.expect(Git.needsPush(dir), "a local commit the upstream lacks")

  t.eq(
    GitHub.createPRArgs(title: "T", body: "B", base: "main", draft: false),
    ["gh", "pr", "create", "--title", "T", "--body", "B", "--base", "main"])
  t.eq(
    GitHub.createPRArgs(title: "-x", body: "", base: " ", draft: true),
    ["gh", "pr", "create", "--title", "-x", "--body", "", "--draft"])
  t.eq(
    GitHub.createPRArgs(title: "T", body: "B", base: nil, draft: true, head: "me:feat"),
    ["gh", "pr", "create", "--title", "T", "--body", "B", "--head", "me:feat", "--draft"])
  // The body is passed through untouched: nothing is appended.
  t.eq(GitHub.createPRArgs(title: "T", body: "line 1\n\nline 2", base: nil, draft: false)[6], "line 1\n\nline 2")

  t.eq(GitHub.pullRequestURL(in: "Creating pull request\nhttps://github.com/o/r/pull/12\n"), "https://github.com/o/r/pull/12")
  t.eq(
    GitHub.pullRequestURL(in: "a pull request for branch \"x\" into branch \"main\" already exists:\nhttps://github.com/o/r/pull/3"),
    "https://github.com/o/r/pull/3")
  t.eq(GitHub.pullRequestURL(in: "see https://github.com/o/r/issues/3"), nil)

  func err(_ stderr: String, _ status: Int32 = 1) -> GitHubError {
    GitHub.createPRError(Shell.Result(status: status, stdout: "", stderr: stderr))
  }
  t.expect(err("pull request create failed: GraphQL: No commits between main and feat (createPullRequest)").message.contains("no commits"))
  t.expect(err("aborted: you must first push the current branch to a remote, or use the --head flag").message.contains("Push it"))
  t.expect(err("GraphQL: Resource not accessible by integration (createPullRequest)").message.contains("fork it"))
  t.expect(err("GraphQL: Base ref must be a branch (createPullRequest)").message.contains("Base field"))
  t.eq(err("To get started with GitHub CLI, please run:  gh auth login").kind, .notAuthed)
  t.eq(err("none of the git remotes configured for this repository point to a known GitHub host.").kind, .notGitHubRepo)
  t.eq(err("", 124).kind, .timedOut)

  t.expect(GitHub.pushErrorForPR("no git remote configured").contains("no remote"))
  t.expect(
    GitHub.pushErrorForPR("remote: Permission to o/r.git denied to someone.\nfatal: unable to access: The requested URL returned error: 403")
      .contains("fork it"))
  t.expect(GitHub.pushErrorForPR("fatal: Authentication failed for 'https://github.com/o/r.git/'").contains("gh auth login"))
  t.eq(GitHub.pushErrorForPR("\n ! [rejected] feat -> feat (fetch first)\nmore"), "Push failed: ! [rejected] feat -> feat (fetch first)")
}

/// CI checks: parsing `gh pr checks`, run ids, log trimming and the prompt.
func landingChecksTests(_ t: T) throws {
  t.eq(GitHub.checksArgs(number: 12), ["gh", "pr", "checks", "12", "--json", "name,state,link,workflow"])
  t.eq(GitHub.failedLogArgs(runID: "99"), ["gh", "run", "view", "99", "--log-failed"])

  let json = """
    [{"name":"lint","state":"SUCCESS","link":"https://github.com/o/r/actions/runs/100/job/1","workflow":"CI"},
     {"name":"test","state":"FAILURE","link":"https://github.com/o/r/actions/runs/100/job/2","workflow":"CI"},
     {"name":"deploy","state":"IN_PROGRESS","link":"https://github.com/o/r/actions/runs/101/job/3","workflow":"Release"},
     {"name":"docs","state":"SKIPPED","link":"","workflow":"CI"},
     {"name":"external","state":"ERROR","link":"https://ci.example.com/build/7"},
     {"state":"FAILURE"}, 7]
    """
  let checks = GitHub.parseChecks(json) ?? []
  t.eq(checks.map(\.name), ["test", "external", "deploy", "lint", "docs"])
  t.eq(checks.map(\.outcome), [.failing, .failing, .pending, .passing, .skipped])
  t.eq(checks[0].displayName, "CI / test")
  t.eq(checks[1].displayName, "external")
  t.eq(checks[0].runID, "100")
  t.eq(checks[1].runID, nil)
  t.eq(GitHub.parseChecks("not json"), nil)
  t.eq(GitHub.parseChecks("[]"), [])
  t.eq(PRCheck(name: "x", state: "timed_out").outcome, .failing)
  t.eq(PRCheck(name: "x", state: "QUEUED").outcome, .pending)
  t.eq(PRCheck(name: "x", state: "").outcome, .pending)

  // gh exits 1 on failures and 8 while pending, with the list still on stdout.
  func result(_ status: Int32, _ out: String, _ err: String = "") -> Result<[PRCheck], GitHubError> {
    GitHub.checksResult(Shell.Result(status: status, stdout: out, stderr: err))
  }
  t.eq(try result(1, json).get().count, 5)
  t.eq(try result(8, json).get().count, 5)
  t.eq(try result(1, "", "no checks reported on the 'feat' branch").get(), [])
  if case .failure(let e) = result(1, "", "unknown flag: --json") {
    t.expect(e.message.contains("brew upgrade gh"))
  } else {
    t.fail("old gh")
  }
  if case .failure(let e) = result(1, "", "gh auth login") { t.eq(e.kind, .notAuthed) } else { t.fail("auth") }
  if case .failure(let e) = result(124, "") { t.eq(e.kind, .timedOut) } else { t.fail("timeout") }

  t.eq(CIFailures.runID(fromLink: "https://github.com/o/r/actions/runs/123456/job/789"), "123456")
  t.eq(CIFailures.runID(fromLink: "https://github.com/o/r/actions/runs/42"), "42")
  t.eq(CIFailures.runID(fromLink: "https://github.com/o/r/actions/runs/42?check_suite_focus=true"), "42")
  t.eq(CIFailures.runID(fromLink: "https://github.com/o/r/actions/runs/abc"), nil)
  t.eq(CIFailures.runID(fromLink: "https://github.com/o/r/actions/runs/12abc"), nil)
  t.eq(CIFailures.runID(fromLink: "https://github.com/o/r/runs/42"), nil)
  t.eq(CIFailures.runID(fromLink: "https://github.com/o/r/actions/runs/"), nil)
  t.eq(CIFailures.runID(fromLink: ""), nil)
  t.eq(CIFailures.runIDs(checks), ["100"])
  let many = (1...5).map { PRCheck(name: "j\($0)", state: "FAILURE", link: "https://github.com/o/r/actions/runs/\($0)/job/1") }
  t.eq(CIFailures.runIDs(many + many), ["1", "2", "3"])

  let raw = "test\tRun tests\t\u{FEFF}2026-01-02T03:04:05.1234567Z first line\n"
    + "test\tRun tests\t2026-01-02T03:04:06.1234567Z   indented\n"
    + "test\tRun tests\t2026-01-02T03:04:06.1234567Z\n"
    + "test\tUpload\t2026-01-02T03:04:07.0000000Z col\twith tab\n"
    + "plain line without columns"
  t.eq(
    CIFailures.compactLog(raw),
    "== test / Run tests ==\nfirst line\n  indented\n\n== test / Upload ==\ncol\twith tab\nplain line without columns")
  t.eq(CIFailures.compactLog("job\tstep\tTuesday Z output"), "== job / step ==\nTuesday Z output")

  t.eq(CIFailures.utf8Suffix("a€b", bytes: 1), "b")
  t.eq(CIFailures.utf8Suffix("a€b", bytes: 3), "b")  // € is 3 bytes: not split
  t.eq(CIFailures.utf8Suffix("a€b", bytes: 4), "€b")
  t.eq(CIFailures.utf8Suffix("ab", bytes: 9), "ab")
  t.eq(CIFailures.utf8Suffix("ab", bytes: 0), "")

  t.eq(CIFailures.tail("  short\n", bytes: 100), "short")
  let long = (1...400).map { "line \($0) é" }.joined(separator: "\n")
  let cut = CIFailures.tail(long, bytes: 300)
  t.expect(cut.utf8.count <= 300, "\(cut.utf8.count)")
  t.expect(cut.hasPrefix("[… earlier output omitted]\nline "))
  t.expect(cut.hasSuffix("line 400 é"), "keeps the end")
  t.expect(!cut.contains("line 1 é\n"))
  t.expect(CIFailures.tail(String(repeating: "x", count: 500), bytes: 100).utf8.count <= 100)

  let prompt = CIFailures.prompt(
    number: 12, title: "Add landing", checks: checks,
    logs: [CIFailures.RunLog(runID: "100", log: "test\tRun tests\t2026-01-02T03:04:05.0Z error: ``` boom")])
  t.expect(prompt.hasPrefix("CI is failing on pull request #12 (Add landing).\n\nFailed checks:\n"))
  t.expect(prompt.contains("- CI / test: https://github.com/o/r/actions/runs/100/job/2\n"))
  t.expect(prompt.contains("- external [error]: https://ci.example.com/build/7\n"))
  t.expect(!prompt.contains("lint") && !prompt.contains("deploy"), "only failures are listed")
  t.expect(prompt.contains("`gh run view 100 --log-failed`"))
  t.expect(prompt.contains("\n````\n== test / Run tests ==\nerror: ``` boom\n````\n"), "the fence outlasts the log's backticks")
  t.expect(prompt.hasSuffix("Find the cause and fix it."))

  // The log budget is shared and each run keeps its tail.
  let big = (1...5000).map { "job\tstep\t2026-01-02T03:04:05.0Z output \($0)" }.joined(separator: "\n")
  let capped = CIFailures.prompt(
    number: 1, title: "", checks: many,
    logs: [
      CIFailures.RunLog(runID: "1", log: big), CIFailures.RunLog(runID: "2", log: big),
      CIFailures.RunLog(runID: "3", error: "run is still in progress"),
    ], budget: 2000)
  t.expect(capped.hasPrefix("CI is failing on pull request #1.\n\nFailed checks:\n"))
  t.expect(capped.utf8.count < 2000 + 1500, "\(capped.utf8.count)")
  t.eq(capped.components(separatedBy: "output 5000\n").count, 3)
  t.expect(!capped.contains("output 1\n"))
  t.expect(capped.contains("Couldn't read the log of run 3: run is still in progress"))

  let none = CIFailures.prompt(number: 2, title: "T", checks: [checks[1]], logs: [])
  t.expect(none.contains("Failed check:\n- external"))
  t.expect(none.contains("don't run on GitHub Actions"))
  let listed = CIFailures.prompt(
    number: 3, title: "", checks: (1...25).map { PRCheck(name: "c\($0)", state: "FAILURE") }, logs: [])
  t.expect(listed.contains("- c20\n- … and 5 more\n") && !listed.contains("c21"))
}
