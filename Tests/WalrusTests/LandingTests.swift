import Foundation
import WalrusCore

private func sh(_ cwd: String, _ args: [String]) {
  Shell.run(["git", "-C", cwd] + args)
}

extension Result {
  fileprivate var isOK: Bool { if case .success = self { return true } else { return false } }
}

/// Git's output without the trailing newline.
private func rev(_ cwd: String, _ args: [String]) -> String {
  Shell.run(["git", "-C", cwd] + args).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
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
  f.tip = "1111"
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
  // An unfinished operation is named first: a rebase also detaches HEAD.
  f.mainBusy = true
  t.expect(MergePlan(f).refusal?.contains("in progress") == true)
  f.mainBranch = nil
  t.expect(MergePlan(f).refusal?.contains("in progress") == true)
  f.mainBranch = "main"
  f.mainBusy = false
  f.tip = nil
  t.expect(MergePlan(f).refusal?.contains("Couldn't read the commit") == true)
  f.tip = "1111"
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

  // What the confirmation is checked against when the user presses Merge.
  t.eq(plan.tip, "1111")
  f.worktreeDirty = false
  t.expect(MergePlan(f).sameConfirmation(as: plan), "uncommitted work isn't merged, so it doesn't re-ask")
  f.tip = "2222"
  t.expect(!MergePlan(f).sameConfirmation(as: plan), "a new commit on the branch")
  f.tip = "1111"
  f.ahead = 4
  t.expect(!MergePlan(f).sameConfirmation(as: plan), "the count shown would be wrong")
  f.ahead = 3
  f.branch = "feat/y"
  t.expect(!MergePlan(f).sameConfirmation(as: plan), "another branch")
  f.branch = "feat/x"
  f.mainDirty = true
  t.expect(!MergePlan(f).sameConfirmation(as: plan), "can no longer run")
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
  if case .failure(let e) = Git.mergeIntoBase(mainRepo: dir, branch: "feat/land", base: "main") {
    t.expect(e.nothingChanged && !e.sourceMoved, "the abort was verified")
  } else {
    t.fail("conflict merged")
  }
  t.expect(!FileManager.default.fileExists(atPath: dir + "/.git/MERGE_HEAD"))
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

/// The merge's guards: what it refuses to touch, what it merges, and what it leaves behind.
func landingMergeSafetyTests(_ t: T) throws {
  let fm = FileManager.default
  let dir = makeRepo()
  defer { try? fm.removeItem(atPath: dir) }
  func head() -> String { rev(dir, ["rev-parse", "HEAD"]) }
  func merging() -> Bool { fm.fileExists(atPath: dir + "/.git/MERGE_HEAD") }
  func read(_ name: String) -> String? { try? String(contentsOfFile: dir + "/" + name, encoding: .utf8) }
  /// A branch off the current main with one commit adding `file`, leaving main checked out.
  func branch(_ name: String, adding file: String, force: Bool = false) {
    sh(dir, ["checkout", "-q", "-b", name])
    try? fm.createDirectory(
      atPath: (dir + "/" + file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try? "from \(name)\n".write(toFile: dir + "/" + file, atomically: true, encoding: .utf8)
    sh(dir, ["add"] + (force ? ["-f"] : []) + ["--", file])
    sh(dir, ["commit", "-q", "-m", "\(name): add \(file)"])
    sh(dir, ["checkout", "-q", "main"])
  }
  try ".env\nbuild\n".write(toFile: dir + "/.gitignore", atomically: true, encoding: .utf8)
  commit(dir, "a.txt", "first")

  // An ignored local file is not overwritten by a branch that tracks the same path. Git
  // would replace it silently in a real merge, with or without --no-overwrite-ignore.
  branch("feat/env", adding: ".env", force: true)
  commit(dir, "b.txt", "main moves on")
  try "secret\n".write(toFile: dir + "/.env", atomically: true, encoding: .utf8)
  t.eq(rev(dir, ["status", "--porcelain"]), "")  // the ignored file doesn't make main dirty
  var before = head()
  if case .failure(let e) = Git.mergeIntoBase(mainRepo: dir, branch: "feat/env", base: "main") {
    t.expect(e.message.contains(".env") && e.message.contains("doesn't track"), e.message)
    t.expect(e.nothingChanged)
  } else {
    t.fail("merged over an ignored file")
  }
  t.eq(read(".env"), "secret\n")
  t.eq(head(), before)
  t.expect(!merging())
  // An ignored file where the branch needs a folder is in the way as well.
  branch("feat/build", adding: "build/out.txt", force: true)
  try "local artifact\n".write(toFile: dir + "/build", atomically: true, encoding: .utf8)
  if case .failure(let e) = Git.mergeIntoBase(mainRepo: dir, branch: "feat/build", base: "main") {
    t.expect(e.message.contains("build") && e.nothingChanged, e.message)
  } else {
    t.fail("merged over an ignored file that blocks a folder")
  }
  t.eq(read("build"), "local artifact\n")
  t.eq(head(), before)
  // Out of the way, the same merges land.
  try fm.removeItem(atPath: dir + "/.env")
  try fm.removeItem(atPath: dir + "/build")
  t.expect(Git.mergeIntoBase(mainRepo: dir, branch: "feat/env", base: "main").isOK)
  t.eq(read(".env"), "from feat/env\n")
  t.expect(Git.mergeIntoBase(mainRepo: dir, branch: "feat/build", base: "main").isOK)

  // The confirmed commit is what is merged: a branch that moved on is refused, untouched.
  branch("feat/moved", adding: "m1.txt")
  let confirmed = rev(dir, ["rev-parse", "feat/moved"])
  sh(dir, ["checkout", "-q", "feat/moved"])
  commit(dir, "m2.txt", "added after the confirmation")
  sh(dir, ["checkout", "-q", "main"])
  before = head()
  if case .failure(let e) = Git.mergeIntoBase(mainRepo: dir, branch: "feat/moved", base: "main", tip: confirmed) {
    t.expect(e.sourceMoved && e.nothingChanged)
  } else {
    t.fail("merged commits the user never saw")
  }
  t.eq(head(), before)
  let tip = rev(dir, ["rev-parse", "feat/moved"])
  t.expect(Git.mergeIntoBase(mainRepo: dir, branch: "feat/moved", base: "main", tip: tip).isOK)
  t.expect(fm.fileExists(atPath: dir + "/m2.txt"))
  t.eq(rev(dir, ["log", "-1", "--format=%s"]), "Merge branch 'feat/moved'")
  t.eq(rev(dir, ["rev-parse", "HEAD^2"]), tip)
  if case .failure(let e) = Git.mergeIntoBase(mainRepo: dir, branch: "gone", base: "main") {
    t.expect(e.message.contains("no longer exists") && e.nothingChanged)
  } else {
    t.fail("merged a missing branch")
  }

  // `mergeOptions = --no-commit` (or --squash) can't leave the merge uncommitted.
  branch("feat/opts", adding: "o.txt")
  commit(dir, "c.txt", "main moves again")
  sh(dir, ["config", "branch.main.mergeOptions", "--no-commit --squash"])
  before = head()
  t.expect(Git.mergeIntoBase(mainRepo: dir, branch: "feat/opts", base: "main").isOK)
  t.expect(!merging(), "committed, not left pending")
  t.expect(head() != before)
  t.eq(rev(dir, ["rev-parse", "HEAD^2"]), rev(dir, ["rev-parse", "feat/opts"]))
  t.eq(rev(dir, ["status", "--porcelain", "--untracked-files=no"]), "")
  sh(dir, ["config", "--unset", "branch.main.mergeOptions"])

  // Someone else's unfinished merge is refused and left alone, even when its index
  // matches HEAD and `git status --porcelain` shows nothing.
  branch("feat/theirs", adding: "t.txt")
  branch("feat/ours", adding: "u.txt")
  commit(dir, "d.txt", "main moves a third time")
  sh(dir, ["merge", "-q", "--no-ff", "--no-commit", "-s", "ours", "feat/theirs"])
  t.expect(merging())
  t.eq(rev(dir, ["status", "--porcelain", "--untracked-files=no"]), "")
  before = head()
  if case .failure(let e) = Git.mergeIntoBase(mainRepo: dir, branch: "feat/ours", base: "main") {
    t.expect(e.message.contains("in progress") && e.nothingChanged, e.message)
  } else {
    t.fail("merged on top of an unfinished merge")
  }
  t.expect(merging(), "their merge was not aborted")
  t.eq(rev(dir, ["rev-parse", "MERGE_HEAD"]), rev(dir, ["rev-parse", "feat/theirs"]))
  t.eq(head(), before)
  let wtRoot = dir + "-wts"
  defer { try? fm.removeItem(atPath: wtRoot) }
  if case .success(let wt) = Git.addWorktree(repo: dir, branch: "feat/plan", root: wtRoot) {
    commit(wt, "p.txt", "feat: p")
    t.expect(Git.mergePlan(worktree: wt).refusal?.contains("in progress") == true, "the plan says so up front")
  } else {
    t.fail("addWorktree")
  }
  sh(dir, ["merge", "--abort"])

  // Two merges into one main checkout wait for each other instead of colliding.
  let results = Locked<[Bool]>([])
  let group = DispatchGroup()
  for name in ["feat/ours", "feat/theirs", "feat/plan"] {
    DispatchQueue.global().async(group: group) {
      let ok = Git.mergeIntoBase(mainRepo: dir, branch: name, base: "main").isOK
      results.withLock { $0.append(ok) }
    }
  }
  group.wait()
  t.eq(results.withLock { $0 }, [true, true, true])
  for file in ["u.txt", "t.txt", "p.txt"] { t.expect(fm.fileExists(atPath: dir + "/" + file), file) }
  t.expect(!merging())
}

/// A value shared between test threads.
private final class Locked<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value
  init(_ value: Value) { self.value = value }
  func withLock<R>(_ body: (inout Value) -> R) -> R {
    lock.lock()
    defer { lock.unlock() }
    return body(&value)
  }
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
  d = Git.pullRequestDefaults(dir, threadTitle: "")
  t.expect(d.needsPush)
  t.eq(d.remote, "origin")
  t.eq(d.destination, "origin/feat/pr")
  t.eq(d.tip, rev(dir, ["rev-parse", "HEAD"]))
  t.eq(d.refusal(base: "main"), nil)
  t.eq(
    d.note(base: "main"),
    "Create pushes 'feat/pr' to origin/feat/pr first, then opens the pull request. No other branch is pushed.")

  // Where Create pushes: the upstream's remote, else origin, never a guess.
  t.eq(PullRequestDefaults.pushRemote(upstreamRemote: "fork", remotes: ["origin", "fork"]), "fork")
  t.eq(PullRequestDefaults.pushRemote(upstreamRemote: nil, remotes: ["backup", "origin"]), "origin")
  t.eq(PullRequestDefaults.pushRemote(upstreamRemote: ".", remotes: ["origin"]), "origin")  // a local upstream
  t.eq(PullRequestDefaults.pushRemote(upstreamRemote: nil, remotes: ["backup", "mirror"]), nil)
  t.eq(PullRequestDefaults.pushRemote(upstreamRemote: nil, remotes: []), nil)

  var p = PullRequestDefaults(
    branch: "main", base: "main", title: "T", needsPush: true, hasRemote: true, remote: "origin", tip: "1")
  t.expect(p.refusal(base: "main")?.contains("base branch itself") == true)
  t.expect(p.refusal(base: "")?.contains("base branch itself") == true, "an empty Base field means the default")
  t.eq(p.refusal(base: " release "), nil)
  t.eq(p.note(base: "main"), p.refusal(base: "main") ?? "")
  p.branch = "feat"
  t.eq(p.refusal(base: "feat")?.contains("base branch itself"), true)
  t.eq(p.note(base: "main"), "Create pushes 'feat' to origin/feat first, then opens the pull request. No other branch is pushed.")
  p.needsPush = false
  t.eq(p.note(base: "main"), "'feat' is already on origin/feat. Nothing is pushed or merged.")
  p.remote = nil
  t.expect(p.refusal(base: "main")?.contains("no remote named 'origin'") == true)
  p.hasRemote = false
  t.expect(p.refusal(base: "main")?.contains("no remote yet") == true)
  p.branch = nil
  t.expect(p.refusal(base: "main")?.contains("detached HEAD") == true)
  var q = PullRequestDefaults(
    branch: "feat", base: "main", title: "T", needsPush: true, hasRemote: true, remote: "origin", tip: "1")
  let shown = q
  q.title = "another title"
  t.expect(q.sameConfirmation(as: shown), "the title is the user's")
  q.tip = "2"
  t.expect(!q.sameConfirmation(as: shown))
  q = shown
  q.branch = "other"
  t.expect(!q.sameConfirmation(as: shown))
  q = shown
  q.remote = "fork"
  t.expect(!q.sameConfirmation(as: shown))
  q = shown
  q.needsPush = false
  t.expect(!q.sameConfirmation(as: shown))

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

/// The Create button end to end against local bare remotes, with a stand-in for `gh`:
/// nothing reaches a remote until every check has passed, and then exactly one ref does.
func landingPullRequestCreateTests(_ t: T) throws {
  let fm = FileManager.default
  let dir = makeRepo()
  let origin = dir + "-origin.git"
  let backup = dir + "-backup.git"
  defer { for path in [dir, origin, backup] { try? fm.removeItem(atPath: path) } }
  sh(fm.temporaryDirectory.path, ["init", "-q", "--bare", origin])
  sh(fm.temporaryDirectory.path, ["init", "-q", "--bare", backup])
  func remoteRef(_ remote: String, _ branch: String) -> String? {
    let r = Shell.run(["git", "-C", remote, "rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"])
    return r.ok ? r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
  }
  func head() -> String { rev(dir, ["rev-parse", "HEAD"]) }

  /// Records every `gh` argv and answers like a signed-in gh unless told otherwise.
  final class FakeGH: @unchecked Sendable {
    let lock = NSLock()
    var calls: [[String]] = []
    var installed = true
    var repoCheck = Shell.Result(status: 0, stdout: "{\"nameWithOwner\":\"o/r\"}", stderr: "")
    var onCreate: (() -> Void)?
    var tools: GitHub.PRTools {
      GitHub.PRTools(
        installed: { self.installed },
        run: { args, _ in
          self.lock.lock()
          self.calls.append(args)
          self.lock.unlock()
          if args == GitHub.repoCheckArgs { return self.repoCheck }
          self.onCreate?()
          return Shell.Result(status: 0, stdout: "https://github.com/o/r/pull/7\n", stderr: "")
        })
    }
  }
  func create(_ gh: FakeGH, _ confirmed: PullRequestDefaults, base: String = "main") -> PullRequestOutcome {
    GitHub.createPullRequest(
      cwd: dir, confirmed: confirmed, title: "T", body: "B", base: base, draft: false, tools: gh.tools)
  }
  func message(_ o: PullRequestOutcome) -> String {
    if case .failed(let e) = o { return e.message }
    return ""
  }

  commit(dir, "a.txt", "first")
  sh(dir, ["remote", "add", "backup", backup])

  // No upstream and no `origin`: refused instead of pushing to whichever remote is first.
  sh(dir, ["checkout", "-q", "-b", "feat/one"])
  commit(dir, "one.txt", "feat: one")
  var gh = FakeGH()
  var plan = Git.pullRequestDefaults(dir, threadTitle: "")
  t.expect(plan.hasRemote)
  t.eq(plan.remote, nil)
  t.expect(message(create(gh, plan)).contains("no remote named 'origin'"))
  t.eq(remoteRef(backup, "feat/one"), nil)
  t.eq(gh.calls.count, 0)  // gh isn't even asked

  sh(dir, ["remote", "add", "origin", origin])
  sh(dir, ["checkout", "-q", "main"])
  sh(dir, ["push", "-q", "-u", "origin", "main"])

  // main into main: refused before any push, though local main is ahead of origin.
  commit(dir, "b.txt", "main: unpublished")
  let published = remoteRef(origin, "main")
  plan = Git.pullRequestDefaults(dir, threadTitle: "")
  t.eq(plan.branch, "main")
  t.expect(plan.needsPush)
  gh = FakeGH()
  t.expect(message(create(gh, plan)).contains("base branch itself"))
  t.expect(message(create(gh, plan, base: "")).contains("base branch itself"))
  t.eq(remoteRef(origin, "main"), published)  // the base branch was not published
  t.eq(gh.calls.count, 0)

  // gh missing, signed out, or without a GitHub repository: found before the push.
  sh(dir, ["checkout", "-q", "feat/one"])
  plan = Git.pullRequestDefaults(dir, threadTitle: "")
  t.eq(plan.destination, "origin/feat/one")
  gh = FakeGH()
  gh.installed = false
  if case .failed(let e) = create(gh, plan) { t.eq(e.kind, .ghMissing) } else { t.fail("gh missing") }
  gh = FakeGH()
  gh.repoCheck = Shell.Result(status: 4, stdout: "", stderr: "To get started with GitHub CLI, please run:  gh auth login")
  if case .failed(let e) = create(gh, plan) { t.eq(e.kind, .notAuthed) } else { t.fail("signed out") }
  gh.repoCheck = Shell.Result(
    status: 1, stdout: "", stderr: "none of the git remotes configured for this repository point to a known GitHub host.")
  if case .failed(let e) = create(gh, plan) { t.eq(e.kind, .notGitHubRepo) } else { t.fail("not GitHub") }
  t.eq(gh.calls, [GitHub.repoCheckArgs, GitHub.repoCheckArgs])  // no `gh pr create` either
  t.eq(remoteRef(origin, "feat/one"), nil)  // nothing was pushed

  // The branch gained a commit after the sheet was shown: nothing runs, the new state comes back.
  commit(dir, "two.txt", "feat: two")
  gh = FakeGH()
  if case .changed(let now) = create(gh, plan) {
    t.eq(now.tip, head())
    t.eq(now.title, plan.title)
    plan = now
  } else {
    t.fail("pushed a commit the sheet never showed")
  }
  t.eq(remoteRef(origin, "feat/one"), nil)
  t.eq(gh.calls.count, 0)

  // Confirmed and valid: exactly that branch goes to origin, whatever push.default says.
  sh(dir, ["config", "push.default", "matching"])
  sh(dir, ["config", "push.followTags", "true"])
  sh(dir, ["tag", "-a", "v1", "-m", "v1"])
  gh = FakeGH()
  if case .created(let url) = create(gh, plan) { t.eq(url, "https://github.com/o/r/pull/7") } else { t.fail("create") }
  t.eq(remoteRef(origin, "feat/one"), head())
  t.eq(remoteRef(origin, "main"), published)  // local main is ahead and matches a remote branch, and stayed home
  t.eq(remoteRef(backup, "feat/one"), nil)
  t.eq(rev(origin, ["tag", "-l"]), "")  // no tags followed
  t.eq(gh.calls, [GitHub.repoCheckArgs, GitHub.createPRArgs(title: "T", body: "B", base: "main", draft: false)])
  t.eq(Git.currentUpstream(dir), "origin/feat/one")  // a branch without an upstream gets one
  plan = Git.pullRequestDefaults(dir, threadTitle: "")
  t.expect(!plan.needsPush)

  // Already pushed: Create only opens the pull request.
  gh = FakeGH()
  if case .created = create(gh, plan) {} else { t.fail("create without push") }
  t.eq(gh.calls.count, 2)

  // A branch cut from origin/main tracks origin/main. It is pushed under its own name,
  // never to its upstream, and keeps that upstream.
  sh(dir, ["checkout", "-q", "--track", "-b", "feat/tracked", "origin/main"])
  commit(dir, "three.txt", "feat: three")
  plan = Git.pullRequestDefaults(dir, threadTitle: "")
  t.eq(plan.destination, "origin/feat/tracked")
  t.expect(plan.needsPush)
  gh = FakeGH()
  if case .created = create(gh, plan) {} else { t.fail("create tracked") }
  t.eq(remoteRef(origin, "feat/tracked"), head())
  t.eq(remoteRef(origin, "main"), published)
  t.eq(Git.currentUpstream(dir), "origin/main")

  // The upstream's remote wins over origin.
  sh(dir, ["checkout", "-q", "-b", "feat/fork"])
  commit(dir, "four.txt", "feat: four")
  sh(dir, ["config", "branch.feat/fork.remote", "backup"])
  sh(dir, ["config", "branch.feat/fork.merge", "refs/heads/feat/fork"])
  plan = Git.pullRequestDefaults(dir, threadTitle: "")
  t.eq(plan.destination, "backup/feat/fork")
  gh = FakeGH()
  if case .created = create(gh, plan) {} else { t.fail("create fork") }
  t.eq(remoteRef(backup, "feat/fork"), head())
  t.eq(remoteRef(origin, "feat/fork"), nil)

  // A checkout that switches branch during the push gets no pull request under the old title.
  sh(dir, ["checkout", "-q", "-b", "feat/switch"])
  commit(dir, "five.txt", "feat: five")
  plan = Git.pullRequestDefaults(dir, threadTitle: "")
  sh(dir, ["checkout", "-q", "main"])
  gh = FakeGH()
  if case .changed(let now) = create(gh, plan) { t.eq(now.branch, "main") } else { t.fail("branch switch") }
  t.eq(remoteRef(origin, "feat/switch"), nil)
  t.eq(gh.calls.count, 0)
}

/// CI logs are read into a bounded tail and the read can be stopped.
func landingLogFetchTests(_ t: T) throws {
  // ~2 MB of output, 4 KB kept: the end, starting on a whole line.
  let r = CIFailures.runKeepingTail(
    ["/bin/sh", "-c", "seq 1 300000; echo oops >&2"], cwd: nil, timeout: 30, keep: 4_000, fetch: nil)
  t.eq(r.status, 0)
  t.expect(r.stdout.utf8.count <= 4_000, "\(r.stdout.utf8.count)")
  t.expect(r.stdout.utf8.count > 3_000, "\(r.stdout.utf8.count)")
  t.expect(r.stdout.hasSuffix("299999\n300000\n"))
  let firstLine = r.stdout.split(separator: "\n").first.map(String.init) ?? ""
  t.eq(firstLine.count, 6)  // starts on a whole line: 
  t.eq(r.stderr, "oops\n")
  let small = CIFailures.runKeepingTail(["/bin/sh", "-c", "printf 'a\\nb\\n'; exit 3"], cwd: nil, timeout: 30, keep: 4_000, fetch: nil)
  t.eq(small.stdout, "a\nb\n")
  t.eq(small.status, 3)
  // Error output is bounded too.
  let noisy = CIFailures.runKeepingTail(
    ["/bin/sh", "-c", "seq 1 300000 >&2"], cwd: nil, timeout: 30, keep: 4_000, fetch: nil)
  t.expect(noisy.stderr.utf8.count <= 8_000 && noisy.stderr.hasSuffix("300000\n"), "\(noisy.stderr.utf8.count)")
  t.eq(CIFailures.runKeepingTail(["/nonexistent-walrus-bin"], cwd: nil, timeout: 5, keep: 10, fetch: nil).status, 127)

  // Cancelling terminates the process being read, long before its own end or the timeout.
  let fetch = CILogFetch()
  let started = Date()
  DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { fetch.cancel() }
  let stopped = CIFailures.runKeepingTail(
    ["/bin/sh", "-c", "echo started; exec sleep 30"], cwd: nil, timeout: 60, keep: 4_000, fetch: fetch)
  t.eq(stopped.status, 130)
  t.expect(Date().timeIntervalSince(started) < 5, "\(Date().timeIntervalSince(started))")
  t.expect(fetch.isCancelled)
  // Already cancelled: nothing is left running.
  t.eq(CIFailures.runKeepingTail(["/bin/sleep", "30"], cwd: nil, timeout: 60, keep: 10, fetch: fetch).status, 130)
  t.expect(Date().timeIntervalSince(started) < 8)
  let slow = Date()
  t.eq(CIFailures.runKeepingTail(["/bin/sleep", "30"], cwd: nil, timeout: 0.3, keep: 10, fetch: nil).status, 124)
  t.expect(Date().timeIntervalSince(slow) < 5)

  // The remaining runs are skipped once the fetch is cancelled.
  var asked: [String] = []
  let live = CILogFetch()
  let all = GitHub.failedLogs(runIDs: ["1", "2", "3"], fetch: live) { id in
    asked.append(id)
    return id == "2" ? .failure(GitHubError("nope")) : .success("log \(id)")
  }
  t.eq(all, [
    CIFailures.RunLog(runID: "1", log: "log 1"), CIFailures.RunLog(runID: "2", error: "nope"),
    CIFailures.RunLog(runID: "3", log: "log 3"),
  ])
  asked = []
  let cut = GitHub.failedLogs(runIDs: ["1", "2", "3"], fetch: live) { id in
    asked.append(id)
    live.cancel()
    return .success("log \(id)")
  }
  t.eq(cut, nil)  // a cancelled fetch yields no prompt
  t.eq(asked, ["1"])
  t.eq(GitHub.failedLogs(runIDs: ["1"], fetch: live) { _ in .success("x") }, nil)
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
