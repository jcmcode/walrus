import Foundation
import WalrusCore

private func commit(_ dir: String, _ name: String, _ message: String) {
  write(dir, name, "\(message)\n")
  try? gitCommit(dir, message)
}

/// The merge guard names unfinished work first because a rebase also detaches HEAD.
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
  f.baseTip = "9999"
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
  f.baseTip = nil
  t.eq(MergePlan(f).refusal, "Couldn't read the commit 'main' points at.")
  f.baseTip = "9999"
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
  t.eq(plan.action(hasChat: false), "Merge")
  f.conflicts = ["a.txt", "dir/b.txt"]
  let conflict = MergePlan(f)
  t.expect(!conflict.canMerge && !conflict.sameConfirmation(as: plan))
  t.eq(conflict.action(hasChat: true), "Ask Agent to Resolve…")
  t.expect(conflict.action(hasChat: false) == nil)
  t.expect(conflict.message.contains("a.txt\ndir/b.txt"))
  for part in ["this worktree", "'main' into 'feat/x'", "resolve", "a.txt", "dir/b.txt", "checks", "commit", "Do not push"] {
    t.expect(conflict.resolutionRequest?.contains(part) == true, part)
  }
  f.conflicts = []
  f.checkFailure = "Can't check merge"
  t.expect(!MergePlan(f).canMerge && MergePlan(f).resolutionRequest == nil)
  f.checkFailure = nil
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
  t.eq(plan.baseTip, "9999")
  f.baseTip = "8888"
  t.expect(!MergePlan(f).sameConfirmation(as: plan), "the base moved: a different merge")
  f.baseTip = "9999"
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
  t.failure(Git.mergeIntoBase(mainRepo: dir, branch: plan.branch, base: plan.base), "merge ran on the wrong branch") { e in
    t.eq(e.message, plan.refusal ?? "")
  }
  t.eq(Git.currentBranch(dir), "other")
  sh(dir, ["checkout", "-q", "main"])
  try? "dirty\n".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
  t.expect(Git.mergePlan(worktree: wt).refusal?.contains("uncommitted changes") == true)
  sh(dir, ["checkout", "--", "a.txt"])

  // A conflict is found before the merge starts, and the main checkout is never touched.
  commit(dir, "one.txt", "main: conflicting one")
  let before = try git(dir, ["rev-parse", "HEAD"])
  plan = Git.mergePlan(worktree: wt)
  t.expect(!plan.canMerge, "conflict stops the merge before confirmation")
  t.expect(plan.message.contains("one.txt") && plan.message.contains("conflict"), plan.message)
  t.eq(plan.baseTip, before.trimmingCharacters(in: .whitespacesAndNewlines))
  t.failure(Git.mergeIntoBase(
    mainRepo: dir, branch: "feat/land", base: "main", tip: plan.tip, baseTip: plan.baseTip), "conflict merged") { e in
    t.expect(e.nothingChanged && !e.sourceMoved && !e.baseMoved)
    t.expect(e.message.contains("conflicts with 'main' in one.txt"), e.message)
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
  // The base moved after the confirmation: asked again, nothing merged.
  commit(dir, "later.txt", "main: one more")
  t.failure(Git.mergeIntoBase(
    mainRepo: plan.mainRepo, branch: plan.branch, base: plan.base, tip: plan.tip, baseTip: plan.baseTip),
    "merged onto a base the user never saw") { e in
    t.expect(e.baseMoved && e.nothingChanged && !e.sourceMoved, e.message)
  }
  t.expect(!Git.mergePlan(worktree: wt).sameConfirmation(as: plan))
  plan = Git.mergePlan(worktree: wt)
  t.expect(
    Git.mergeIntoBase(
      mainRepo: plan.mainRepo, branch: plan.branch, base: plan.base, tip: plan.tip, baseTip: plan.baseTip
    ).isOK)
  // The merge commit joins exactly the two confirmed commits, on the base branch.
  t.eq(rev(dir, ["rev-parse", "HEAD^1"]), plan.baseTip)
  t.eq(rev(dir, ["rev-parse", "HEAD^2"]), plan.tip)
  t.eq(Git.currentBranch(dir), "main")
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
  t.failure(Git.mergeIntoBase(mainRepo: dir, branch: "feat/env", base: "main"), "merged over an ignored file") { e in
    t.expect(e.message.contains(".env") && e.message.contains("doesn't track"), e.message)
    t.expect(e.nothingChanged)
  }
  t.eq(fileText(dir + "/.env"), "secret\n")
  t.eq(head(), before)
  t.expect(!merging())
  // An ignored file where the branch needs a folder is in the way as well.
  branch("feat/build", adding: "build/out.txt", force: true)
  try "local artifact\n".write(toFile: dir + "/build", atomically: true, encoding: .utf8)
  t.failure(Git.mergeIntoBase(mainRepo: dir, branch: "feat/build", base: "main"),
    "merged over an ignored file that blocks a folder") { e in
    t.expect(e.message.contains("build") && e.nothingChanged, e.message)
  }
  t.eq(fileText(dir + "/build"), "local artifact\n")
  t.eq(head(), before)
  // Out of the way, the same merges land.
  try fm.removeItem(atPath: dir + "/.env")
  try fm.removeItem(atPath: dir + "/build")
  t.expect(Git.mergeIntoBase(mainRepo: dir, branch: "feat/env", base: "main").isOK)
  t.eq(fileText(dir + "/.env"), "from feat/env\n")
  t.expect(Git.mergeIntoBase(mainRepo: dir, branch: "feat/build", base: "main").isOK)

  // The confirmed commit is what is merged: a branch that moved on is refused, untouched.
  branch("feat/moved", adding: "m1.txt")
  let confirmed = rev(dir, ["rev-parse", "feat/moved"])
  sh(dir, ["checkout", "-q", "feat/moved"])
  commit(dir, "m2.txt", "added after the confirmation")
  sh(dir, ["checkout", "-q", "main"])
  before = head()
  t.failure(Git.mergeIntoBase(mainRepo: dir, branch: "feat/moved", base: "main", tip: confirmed),
    "merged commits the user never saw") { e in
    t.expect(e.sourceMoved && e.nothingChanged)
  }
  t.eq(head(), before)
  let tip = rev(dir, ["rev-parse", "feat/moved"])
  t.expect(Git.mergeIntoBase(mainRepo: dir, branch: "feat/moved", base: "main", tip: tip).isOK)
  t.expect(fm.fileExists(atPath: dir + "/m2.txt"))
  t.eq(rev(dir, ["log", "-1", "--format=%s"]), "Merge branch 'feat/moved'")
  t.eq(rev(dir, ["rev-parse", "HEAD^2"]), tip)
  t.failure(Git.mergeIntoBase(mainRepo: dir, branch: "gone", base: "main"), "merged a missing branch") { e in
    t.expect(e.message.contains("no longer exists") && e.nothingChanged)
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
  t.failure(Git.mergeIntoBase(mainRepo: dir, branch: "feat/ours", base: "main"), "merged on top of an unfinished merge") { e in
    t.expect(e.message.contains("in progress") && e.nothingChanged, e.message)
  }
  t.expect(merging(), "their merge was not aborted")
  t.eq(rev(dir, ["rev-parse", "MERGE_HEAD"]), rev(dir, ["rev-parse", "feat/theirs"]))
  t.eq(head(), before)
  let wtRoot = dir + "-wts"
  defer { try? fm.removeItem(atPath: wtRoot) }
  if case .success(let wt) = Git.addWorktree(repo: dir, branch: "feat/plan", root: wtRoot) {
    commit(wt, "p.txt", "feat: p")
    let plan = Git.planOperation(.merge(.init("feat/plan"), into: "main", fastForward: false), cwd: wt)
    t.expect(plan.blocker?.message.contains("isn't finished") == true, "the plan says so up front")
  } else {
    t.fail("addWorktree")
  }
  sh(dir, ["merge", "--abort"])

  // The check looks at what the merge would write, not at what the branch adds. Main
  // renamed a folder and the branch added a file under the old name: with
  // `merge.directoryRenames` the file lands under the NEW name, on top of an ignored file.
  try fm.createDirectory(atPath: dir + "/old", withIntermediateDirectories: true)
  commit(dir, "old/one.txt", "a folder")
  commit(dir, "old/two.txt", "with two files")
  branch("feat/rename", adding: "old/local.cfg")
  sh(dir, ["mv", "old", "new"])
  sh(dir, ["commit", "-q", "-m", "main: rename the folder"])
  try "*.cfg\n".write(toFile: dir + "/.git/info/exclude", atomically: true, encoding: .utf8)
  try "mine\n".write(toFile: dir + "/new/local.cfg", atomically: true, encoding: .utf8)
  sh(dir, ["config", "merge.directoryRenames", "true"])
  t.eq(rev(dir, ["status", "--porcelain"]), "")
  before = head()
  t.failure(Git.mergeIntoBase(mainRepo: dir, branch: "feat/rename", base: "main"),
    "merged over an ignored file at a renamed folder") { e in
    t.expect(e.message.contains("new/local.cfg") && e.message.contains("doesn't track"), e.message)
    t.expect(e.nothingChanged)
  }
  t.eq(fileText(dir + "/new/local.cfg"), "mine\n")
  t.eq(head(), before)
  t.expect(!merging())
  try fm.removeItem(atPath: dir + "/new/local.cfg")
  t.expect(Git.mergeIntoBase(mainRepo: dir, branch: "feat/rename", base: "main").isOK)
  t.eq(fileText(dir + "/new/local.cfg"), "from feat/rename\n")
  sh(dir, ["config", "--unset", "merge.directoryRenames"])
  // A scan that can't be done is a failure, not "nothing in the way".
  if case .success = Git.untrackedPathsInTheWay(dir, head: head(), result: String(repeating: "0", count: 40)) {
    t.fail("an unreadable merge result passed the scan")
  }
  if case .success = Git.prospectiveMerge(dir, onto: head(), incoming: String(repeating: "0", count: 40)) {
    t.fail("an unreadable commit gave a merge result")
  }

  // The main checkout switched branch after the confirmation: nothing lands on that branch.
  branch("feat/late", adding: "late.txt")
  let lateTip = rev(dir, ["rev-parse", "feat/late"])
  commit(dir, "e.txt", "main moves a fourth time")
  let lateBase = head()
  sh(dir, ["checkout", "-q", "-b", "elsewhere"])
  t.failure(Git.mergeIntoBase(
    mainRepo: dir, branch: "feat/late", base: "main", tip: lateTip, baseTip: lateBase), "merged into whatever was checked out") { e in
    t.expect(e.message.contains("is on 'elsewhere'") && e.nothingChanged, e.message)
  }
  t.eq(rev(dir, ["rev-parse", "elsewhere"]), lateBase)
  sh(dir, ["checkout", "-q", "main"])
  sh(dir, ["branch", "-q", "-D", "elsewhere"])

  // The pre-merge-commit hook still gets its say, and a no leaves everything as it was.
  let hook = dir + "/.git/hooks/pre-merge-commit"
  try writeScript(hook, "#!/bin/sh\nexit 1\n")
  before = head()
  t.failure(Git.mergeIntoBase(
    mainRepo: dir, branch: "feat/late", base: "main", tip: lateTip, baseTip: lateBase), "merged past a failing hook") { e in
    t.expect(e.nothingChanged && e.message.contains("pre-merge-commit"), e.message)
  }
  t.expect(!merging(), "our own unfinished merge was aborted")
  t.eq(head(), before)
  t.expect(!fm.fileExists(atPath: dir + "/late.txt"))
  t.eq(rev(dir, ["status", "--porcelain", "--untracked-files=no"]), "")
  try fm.removeItem(atPath: hook)

  // The lock can't be taken: refused, not merged without it.
  let lockPath = dir + "/.git/walrus-merge.lock"
  try? fm.removeItem(atPath: lockPath)
  try fm.createDirectory(atPath: lockPath, withIntermediateDirectories: true)
  t.failure(Git.mergeIntoBase(mainRepo: dir, branch: "feat/late", base: "main"), "merged without the lock") { e in
    t.expect(e.message.contains("merge lock") && e.nothingChanged, e.message)
  }
  t.eq(head(), before)
  try fm.removeItem(atPath: lockPath)
  t.expect(Git.mergeIntoBase(mainRepo: dir, branch: "feat/late", base: "main", tip: lateTip, baseTip: lateBase).isOK)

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

  // `branch.main.mergeOptions = -X no-renames` would turn a merge `git merge-tree` saw as
  // clean (main renamed a file the branch edited) into a modify/delete conflict. The
  // merge runs without it, so it writes what was checked.
  let long = (1...20).map { "shared line \($0)" }.joined(separator: "\n") + "\n"
  try long.write(toFile: dir + "/renamed.txt", atomically: true, encoding: .utf8)
  try gitCommit(dir, "a file to rename", "renamed.txt")
  sh(dir, ["checkout", "-q", "-b", "feat/edit-renamed"])
  try (long + "branch line\n").write(toFile: dir + "/renamed.txt", atomically: true, encoding: .utf8)
  sh(dir, ["commit", "-q", "-am", "edit it"])
  sh(dir, ["checkout", "-q", "main"])
  sh(dir, ["mv", "renamed.txt", "moved.txt"])
  sh(dir, ["commit", "-q", "-m", "rename it"])
  sh(dir, ["config", "branch.main.mergeOptions", "-X no-renames"])
  before = head()
  guard case .success(let predicted) = Git.prospectiveMerge(dir, onto: before, incoming: rev(dir, ["rev-parse", "feat/edit-renamed"]))
  else { t.fail("prospective merge"); return }
  t.eq(predicted.conflicts, [])
  let renamedResult = Git.mergeIntoBase(mainRepo: dir, branch: "feat/edit-renamed", base: "main")
  t.expect(renamedResult.isOK, "\(renamedResult)")
  t.eq(rev(dir, ["rev-parse", "HEAD^{tree}"]), predicted.tree)
  t.eq(fileText(dir + "/moved.txt"), long + "branch line\n")
  t.expect(!merging())
  sh(dir, ["config", "--unset", "branch.main.mergeOptions"])

  // The race the merge is built to lose safely: another process changes the main checkout
  // after the last check, while the merge commit is being published (`stage` stands in for
  // it). The merge lands on the confirmed base or nowhere, never on the branch HEAD moved to.
  func race(_ name: String, at when: Git.MergeStage, _ act: @escaping () -> Void) -> Result<String, MergeFailure> {
    Git.mergeIntoBase(
      mainRepo: dir, branch: name, base: "main", tip: rev(dir, ["rev-parse", name]), baseTip: head(),
      stage: { if $0 == when { act() } })
  }
  branch("feat/race", adding: "race.txt")
  commit(dir, "f.txt", "main moves a fifth time")
  before = head()
  let raceTip = rev(dir, ["rev-parse", "feat/race"])
  // 1. The checkout switches to another branch at the same commit: the merge still goes to
  // 'main', and the checkout, now on 'side', keeps its files.
  sh(dir, ["branch", "-q", "side", before])
  var raced = race("feat/race", at: .publishing) { sh(dir, ["symbolic-ref", "HEAD", "refs/heads/side"]) }
  t.failure(raced, "a merge whose checkout switched away was reported as a plain success") { e in
    t.expect(e.landed && !e.nothingChanged && !e.baseMoved, e.message)
    t.expect(e.message.contains("switched to 'side'"), e.message)
  }
  t.eq(rev(dir, ["rev-parse", "main^1"]), before)
  t.eq(rev(dir, ["rev-parse", "main^2"]), raceTip)
  t.eq(rev(dir, ["rev-parse", "side"]), before)
  t.expect(!fm.fileExists(atPath: dir + "/race.txt"), "the checkout on 'side' wasn't touched")
  t.eq(rev(dir, ["status", "--porcelain"]), "")
  sh(dir, ["checkout", "-q", "main"])
  t.eq(fileText(dir + "/race.txt"), "from feat/race\n")
  sh(dir, ["branch", "-q", "-D", "side"])
  // 2. A commit lands on 'main' in that gap: the merge isn't published at all, and that
  // commit stays where it is.
  branch("feat/race2", adding: "race2.txt")
  before = head()
  let foreign = rev(dir, ["commit-tree", "\(before)^{tree}", "-p", before, "-m", "someone else"])
  raced = race("feat/race2", at: .publishing) { sh(dir, ["update-ref", "refs/heads/main", foreign]) }
  t.failure(raced, "merged onto a commit that arrived during the merge") { e in
    t.expect(e.baseMoved && e.nothingChanged && !e.landed, e.message)
  }
  t.eq(rev(dir, ["rev-parse", "main"]), foreign)
  t.expect(!fm.fileExists(atPath: dir + "/race2.txt"))
  t.expect(!merging())
  // 3. An ignored file appears where the merge puts one, after the scan for them: bringing
  // the checkout along refuses instead of overwriting it, before anything is written.
  try "*.local\n".write(toFile: dir + "/.git/info/exclude", atomically: true, encoding: .utf8)
  branch("feat/race3", adding: "cfg.local", force: true)
  before = head()
  raced = race("feat/race3", at: .publishing) {
    try? "mine\n".write(toFile: dir + "/cfg.local", atomically: true, encoding: .utf8)
  }
  t.failure(raced, "merged over an ignored file that appeared after the scan") { e in
    t.expect(e.nothingChanged && !e.landed && e.message.contains("doesn't track"), e.message)
  }
  t.eq(fileText(dir + "/cfg.local"), "mine\n")
  t.eq(head(), before)
  t.eq(rev(dir, ["status", "--porcelain", "--untracked-files=no"]), "")
  try fm.removeItem(atPath: dir + "/cfg.local")
  // 4. An edit to a file the merge changes, made once 'main' has moved: refused, not
  // overwritten, and 'main' never moves.
  sh(dir, ["checkout", "-q", "-b", "feat/race4"])
  try "branch edit\n".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
  sh(dir, ["commit", "-q", "-am", "edit a"])
  sh(dir, ["checkout", "-q", "main"])
  raced = race("feat/race4", at: .updatingCheckout) {
    try? "my edit\n".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
  }
  t.failure(raced, "merged over an uncommitted edit") { e in
    t.expect(!e.landed && e.nothingChanged && e.message.contains("left as found"), e.message)
  }
  t.eq(fileText(dir + "/a.txt"), "my edit\n")
  t.eq(head(), before)
  t.eq(rev(dir, ["rev-parse", "main"]), before)
  sh(dir, ["checkout", "--", "a.txt"])
  // 5. 'main' moves while the files are being brought along: the merge isn't published, and
  // the files go back to the confirmed commit.
  before = head()
  let foreign5 = rev(dir, ["commit-tree", "\(before)^{tree}", "-p", before, "-m", "someone else again"])
  raced = race("feat/race4", at: .updatingCheckout) { sh(dir, ["update-ref", "refs/heads/main", foreign5]) }
  if case .failure(let e) = raced { t.expect(e.baseMoved && e.nothingChanged, e.message) } else { t.fail("published over a moved base") }
  t.eq(rev(dir, ["rev-parse", "main"]), foreign5)
  t.eq(fileText(dir + "/a.txt"), "first\n")
  t.eq(rev(dir, ["write-tree"]), rev(dir, ["rev-parse", "\(before)^{tree}"]))
  sh(dir, ["update-ref", "refs/heads/main", before])
  // 6. The checkout update fails partway (a required smudge filter fails on a file the merge
  // adds, after Git has already deleted and rewritten others): every file it changed is put
  // back, and nothing is merged.
  try "*.dat filter=walrusfail\n".write(toFile: dir + "/.git/info/attributes", atomically: true, encoding: .utf8)
  sh(dir, ["config", "filter.walrusfail.clean", "cat"])
  sh(dir, ["config", "filter.walrusfail.required", "true"])
  sh(dir, ["config", "filter.walrusfail.smudge", "cat"])  // fails only once the merge runs
  commit(dir, "m.dat", "original data")
  commit(dir, "d.txt", "doomed")
  sh(dir, ["checkout", "-q", "-b", "feat/smudge"])
  try "smudged edit\n".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
  try "replaced data\n".write(toFile: dir + "/m.dat", atomically: true, encoding: .utf8)
  sh(dir, ["rm", "-q", "b.txt"])
  try "data\n".write(toFile: dir + "/zz.dat", atomically: true, encoding: .utf8)
  try gitCommit(dir, "smudge")
  sh(dir, ["checkout", "-q", "main"])
  sh(dir, ["config", "filter.walrusfail.smudge", "false"])
  before = head()
  let smudged = Git.mergeIntoBase(mainRepo: dir, branch: "feat/smudge", base: "main", tip: nil, baseTip: before)
  t.failure(smudged, "a checkout update that failed partway was reported as merged") { e in
    t.expect(e.nothingChanged && !e.landed && e.message.contains("put back"), e.message)
  }
  t.eq(head(), before)
  t.eq(fileText(dir + "/a.txt"), "first\n")
  t.eq(fileText(dir + "/b.txt"), "main moves on\n")
  t.expect(!fm.fileExists(atPath: dir + "/zz.dat"))
  // A tracked file whose replacement failed (Git removed it first) is back, not missing.
  t.eq(fileText(dir + "/m.dat"), "original data\n")
  t.eq(rev(dir, ["status", "--porcelain"]), "")
  // 7. An editor saved exactly the incoming version into a file the merge changes, so Git
  // refuses the update without writing anything: that save is the user's, and stays.
  sh(dir, ["checkout", "-q", "-b", "feat/same"])
  try "incoming\n".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
  sh(dir, ["commit", "-q", "-am", "incoming a"])
  sh(dir, ["checkout", "-q", "main"])
  raced = race("feat/same", at: .updatingCheckout) {
    try? "incoming\n".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
  }
  if case .failure(let e) = raced { t.expect(!e.landed, e.message) } else { t.fail("merged over a dirty file") }
  t.eq(fileText(dir + "/a.txt"), "incoming\n")
  t.eq(head(), before)
  sh(dir, ["checkout", "--", "a.txt"])
  // 8. A tracked file the merge deletes was turned into a folder of the user's files: the
  // failed update's undo leaves that folder and what is in it alone.
  sh(dir, ["checkout", "-q", "-b", "feat/dir"])
  sh(dir, ["rm", "-q", "d.txt"])
  try "more data\n".write(toFile: dir + "/zz2.dat", atomically: true, encoding: .utf8)
  try gitCommit(dir, "drop d, add data")
  sh(dir, ["checkout", "-q", "main"])
  raced = race("feat/dir", at: .updatingCheckout) {
    try? fm.removeItem(atPath: dir + "/d.txt")
    try? fm.createDirectory(atPath: dir + "/d.txt", withIntermediateDirectories: true)
    try? "keep me\n".write(toFile: dir + "/d.txt/keep.txt", atomically: true, encoding: .utf8)
  }
  if case .failure(let e) = raced { t.expect(!e.landed, e.message) } else { t.fail("merged with a folder in the way") }
  t.eq(fileText(dir + "/d.txt/keep.txt"), "keep me\n")
  t.eq(head(), before)
  try fm.removeItem(atPath: dir + "/d.txt")
  sh(dir, ["checkout", "--", "d.txt"])
  t.eq(rev(dir, ["status", "--porcelain"]), "")
  // 9. A merge that only flips a file's executable bit (in place, same inode) and then fails
  // on a later file: the mode goes back too, not just the contents.
  sh(dir, ["checkout", "-q", "-b", "feat/mode"])
  sh(dir, ["update-index", "--chmod=+x", "a.txt"])
  try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir + "/a.txt")
  try "mode data\n".write(toFile: dir + "/zz4.dat", atomically: true, encoding: .utf8)
  try gitCommit(dir, "exec a", "zz4.dat")
  sh(dir, ["checkout", "-q", "main"])
  let modeBefore = (try fm.attributesOfItem(atPath: dir + "/a.txt")[.posixPermissions] as? NSNumber)?.intValue
  raced = race("feat/mode", at: .updatingCheckout) {}
  if case .failure(let e) = raced { t.expect(e.nothingChanged, e.message) } else { t.fail("merged past a failing filter") }
  t.eq((try fm.attributesOfItem(atPath: dir + "/a.txt")[.posixPermissions] as? NSNumber)?.intValue, modeBefore)
  t.eq(rev(dir, ["status", "--porcelain"]), "")
  // 10. The merge turns a folder into a link pointing outside the checkout and then fails:
  // nothing is put back through that link, and the place it points at stays untouched.
  let outside = dir + "-outside"
  try fm.createDirectory(atPath: outside, withIntermediateDirectories: true)
  defer { try? fm.removeItem(atPath: outside) }
  try fm.createDirectory(atPath: dir + "/sub", withIntermediateDirectories: true)
  commit(dir, "sub/f.txt", "inside")
  before = head()
  sh(dir, ["checkout", "-q", "-b", "feat/link"])
  sh(dir, ["rm", "-q", "sub/f.txt"])
  try fm.createSymbolicLink(atPath: dir + "/sub", withDestinationPath: outside)
  try "link data\n".write(toFile: dir + "/zz5.dat", atomically: true, encoding: .utf8)
  try gitCommit(dir, "folder to link")
  sh(dir, ["checkout", "-q", "main"])
  raced = race("feat/link", at: .updatingCheckout) {}
  var keptIn = ""
  t.failure(raced, "merged past a failing filter") { e in
    t.expect(!e.landed && !e.nothingChanged && e.message.contains("sub/f.txt"), e.message)
    keptIn = e.message.components(separatedBy: "copies of the originals are in ").last?
      .components(separatedBy: ")").first ?? ""
  }
  t.eq(try fm.contentsOfDirectory(atPath: outside), [])
  t.eq(head(), before)
  // The saved original is still there, in this attempt's own folder.
  t.expect(keptIn.contains("/walrus-merge-undo/") && !keptIn.hasSuffix("/walrus-merge-undo"), keptIn)
  let keptFiles = (try? fm.contentsOfDirectory(atPath: keptIn)) ?? []
  t.expect(keptFiles.contains { (try? String(contentsOfFile: keptIn + "/" + $0, encoding: .utf8)) == "inside\n" }, "\(keptFiles)")
  try? fm.removeItem(atPath: dir + "/sub")
  // 11. Something appears where the merge adds a file after the obstacle scan, as late as
  // the snapshot: the update is refused before anything is written.
  sh(dir, ["checkout", "-q", "-f", "main"])
  try "*.late\n".write(toFile: dir + "/.git/info/exclude", atomically: true, encoding: .utf8)
  sh(dir, ["checkout", "-q", "-b", "feat/late-file"])
  try "tracked\n".write(toFile: dir + "/cfg.late", atomically: true, encoding: .utf8)
  sh(dir, ["add", "-f", "cfg.late"])
  sh(dir, ["commit", "-q", "-m", "late file"])
  sh(dir, ["checkout", "-q", "main"])
  before = head()
  // Another attempt's kept copies, left by a failed undo: never removed by this one.
  let otherAttempt = dir + "/.git/walrus-merge-undo/earlier-attempt"
  try fm.createDirectory(atPath: otherAttempt, withIntermediateDirectories: true)
  try "original\n".write(toFile: otherAttempt + "/0", atomically: true, encoding: .utf8)
  raced = race("feat/late-file", at: .updatingCheckout) {
    try? "mine\n".write(toFile: dir + "/cfg.late", atomically: true, encoding: .utf8)
  }
  t.failure(raced, "overwrote a file that appeared after the scan") { e in
    t.expect(e.nothingChanged && e.message.contains("doesn't track"), e.message)
  }
  t.eq(fileText(dir + "/cfg.late"), "mine\n")
  t.eq(head(), before)
  try fm.removeItem(atPath: dir + "/cfg.late")
  t.expect(race("feat/late-file", at: .updatingCheckout) {}.isOK)
  t.eq(fileText(dir + "/.git/walrus-merge-undo/earlier-attempt/0"), "original\n")
  t.expect(try fm.contentsOfDirectory(atPath: dir + "/.git/walrus-merge-undo").contains("earlier-attempt"))
  sh(dir, ["reset", "-q", "--keep", before])
  sh(dir, ["config", "--remove-section", "filter.walrusfail"])
  try fm.removeItem(atPath: dir + "/.git/info/attributes")
  // Out of the way, it lands, and the post-merge hook runs as after `git merge`.
  try gitHook(dir, "post-merge", "echo \"$1\" > .git/post-merge-ran")
  t.expect(Git.mergeIntoBase(mainRepo: dir, branch: "feat/race3", base: "main", tip: nil, baseTip: before).isOK)
  t.eq(fileText(dir + "/cfg.local"), "from feat/race3\n")
  t.eq(rev(dir, ["rev-parse", "HEAD^1"]), before)
  t.eq(rev(dir, ["rev-parse", "ORIG_HEAD"]), before)
  t.eq(fileText(dir + "/.git/post-merge-ran"), "0\n")
  t.eq(rev(dir, ["status", "--porcelain", "--untracked-files=no"]), "")
  try fm.removeItem(atPath: dir + "/.git/hooks/post-merge")
}

/// Each interleaving is synchronous. A separate gitdir plus a refused hard link exercises
/// the cross-volume path on machines with only one writable volume.
func landingMergeCheckoutTests(_ t: T) throws {
  let fm = FileManager.default
  let dir = makeRepo()
  let gitDir = dir + "-metadata"
  defer {
    try? fm.removeItem(atPath: dir)
    try? fm.removeItem(atPath: gitDir)
  }
  try git(dir, ["init", "-q", "--separate-git-dir", gitDir])
  func write(_ path: String, _ text: String) throws {
    try text.write(toFile: dir + "/" + path, atomically: true, encoding: .utf8)
  }
  func metadata(_ name: String) throws -> stat {
    var st = stat()
    guard lstat(dir + "/" + name, &st) == 0 else { throw GitError("Missing " + name) }
    return st
  }
  try write(".gitattributes", "m.dat text eol=crlf filter=sample\n")
  try git(dir, ["config", "filter.sample.required", "true"])
  try git(dir, ["config", "filter.sample.clean", "cat"])
  try git(dir, ["config", "filter.sample.smudge", "cat"])
  try write("a.txt", "original\n")
  try write("exec.txt", "same bytes\n")
  try write("m.dat", "working bytes\r\n")
  try write("side.txt", "base side\n")
  try fm.createSymbolicLink(atPath: dir + "/link", withDestinationPath: "absent")
  try gitCommit(dir, "originals")
  let before = rev(dir, ["rev-parse", "HEAD"])
  let index = rev(dir, ["write-tree"])
  try git(dir, ["branch", "sibling"])
  try git(dir, ["switch", "-qc", "other-tree"])
  try write("side.txt", "other side\n")
  try git(dir, ["commit", "-qam", "disjoint sibling change"])
  try git(dir, ["switch", "-q", "main"])
  try git(dir, ["switch", "-qc", "incoming"])
  try git(dir, ["rm", "-q", "link"])
  try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir + "/exec.txt")
  try write("a.txt", "incoming\n")
  try write("m.dat", "different bytes\r\n")
  try git(dir, ["commit", "-qam", "replace the files"])
  let tip = rev(dir, ["rev-parse", "HEAD"])
  try git(dir, ["switch", "-q", "main"])
  let execMode = try metadata("exec.txt").st_mode
  try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: dir + "/m.dat")
  // The filter records that Git already replaced one path and removed the link before
  // failing. checkout-index would run the same filter again.
  try git(dir, ["config", "filter.sample.smudge",
    "test ! -L link && test \"$(cat a.txt)\" = incoming && echo partial >> \"$(git rev-parse --git-dir)/filter-runs\"; exit 1"])
  var unlinked: [String] = []
  var switchDuringUndo: Shell.Result?
  let failed = Git.mergeIntoBase(mainRepo: dir, branch: "incoming", base: "main", tip: tip, baseTip: before,
    linkFile: { source, _ in unlinked.append((source as NSString).lastPathComponent); return false }, stage: { stage in
      guard stage == .recoveringCheckout else { return }
      switchDuringUndo = Shell.run(["git", "-C", dir, "switch", "-q", "other-tree"])
    })
  if case .failure(let e) = failed { t.expect(e.nothingChanged && !e.landed, e.message) } else { t.fail("merged past the filter") }
  t.eq(switchDuringUndo?.status, 128)
  t.expect(switchDuringUndo?.stderr.contains("index.lock") == true)
  t.eq(rev(dir, ["show", ":side.txt"]), "base side")
  t.eq(try String(contentsOfFile: dir + "/side.txt", encoding: .utf8), "base side\n")
  t.eq(Set(unlinked), Set(["a.txt", "exec.txt", "link", "m.dat"]))
  t.eq(try String(contentsOfFile: gitDir + "/filter-runs", encoding: .utf8), "partial\n")
  t.eq(try fm.destinationOfSymbolicLink(atPath: dir + "/link"), "absent")
  t.eq(try Data(contentsOf: URL(fileURLWithPath: dir + "/m.dat")), Data("working bytes\r\n".utf8))
  t.eq(try metadata("m.dat").st_mode & 0o7777, 0o640)
  t.eq(try metadata("exec.txt").st_mode, execMode)
  t.eq(try git(dir, ["status", "--porcelain"]), "")
  t.eq(rev(dir, ["write-tree"]), index)
  t.eq(rev(dir, ["rev-parse", "HEAD"]), before)
  t.eq(try fm.contentsOfDirectory(atPath: gitDir + "/walrus-merge-undo"), [])

  func merge(_ stage: (Git.MergeStage) -> Void) -> Result<String, MergeFailure> {
    Git.mergeIntoBase(mainRepo: dir, branch: "incoming", base: "main", tip: tip, baseTip: before, stage: stage)
  }
  // The second save is born after the timestamp undo uses. Git's real preflight
  // refuses it without writing anything, even though the replacement looks incoming.
  for when in [Git.MergeStage.recordedPath("a.txt"), .startingCheckout] {
    var saved: ino_t?
    let edited = merge { stage in
      guard stage == when else { return }
      do {
        let original = try metadata("a.txt").st_ino
        let replacement = "editor-save"
        try Data("incoming\n".utf8).write(to: URL(fileURLWithPath: dir + "/" + replacement), options: .withoutOverwriting)
        saved = try metadata(replacement).st_ino
        t.eq(rename(dir + "/" + replacement, dir + "/a.txt"), 0)
        t.expect(saved != original)
      } catch { t.fail("atomic save: \(error)") }
    }
    if case .failure(let e) = edited {
      t.expect(!e.landed && e.message.contains("a.txt"), e.message)
      t.eq(e.nothingChanged, when == .recordedPath("a.txt"))
    } else { t.fail("merged over a save") }
    t.expect(saved != nil)
    t.eq(try metadata("a.txt").st_ino, saved)
    t.eq(try String(contentsOfFile: dir + "/a.txt", encoding: .utf8), "incoming\n")
    t.eq(try fm.destinationOfSymbolicLink(atPath: dir + "/link"), "absent")
    t.eq(rev(dir, ["write-tree"]), index)
    t.eq(rev(dir, ["rev-parse", "main"]), before)
    try git(dir, ["restore", "--", "a.txt"])
  }
  let recovery = gitDir + "/walrus-merge-undo"
  let attempts = try fm.contentsOfDirectory(atPath: recovery)
  t.eq(attempts.count, 1)
  if let attempt = attempts.first {
    let folder = recovery + "/" + attempt
    let backups = try fm.contentsOfDirectory(atPath: folder)
    t.expect(backups.contains { (try? String(contentsOfFile: folder + "/" + $0, encoding: .utf8)) == "original\n" })
    t.expect(!backups.contains("checkout-trace"))
  }

  let switched = merge { stage in
    if stage == .observedHead {
      t.expect(Shell.run(["git", "-C", dir, "switch", "-q", "sibling"]).ok)
    }
  }
  if case .failure(let e) = switched { t.expect(e.baseMoved && !e.landed && e.nothingChanged, e.message) }
  else { t.fail("accepted a sibling at the confirmed commit") }
  t.eq(rev(dir, ["symbolic-ref", "HEAD"]), "refs/heads/sibling")
  t.eq(rev(dir, ["rev-parse", "sibling"]), before)
  t.eq(rev(dir, ["rev-parse", "main"]), before)
  t.eq(rev(dir, ["write-tree"]), index)
  t.eq(try git(dir, ["status", "--porcelain"]), "")
  try git(dir, ["switch", "-q", "main"])
  try git(dir, ["config", "filter.sample.smudge", "cat"])

  var locked: [Git.MergeStage] = []
  let landed = merge { stage in
    if stage == .checkoutLocked || stage == .checkoutUpdated {
      locked.append(stage)
      t.expect(!Shell.run(["git", "-C", dir, "symbolic-ref", "HEAD", "refs/heads/sibling"]).ok)
      t.expect(!Shell.run(["git", "-C", dir, "update-ref", "refs/heads/main", tip, before]).ok)
    }
  }
  t.expect(landed.isOK, "\(landed)")
  t.eq(locked, [.checkoutLocked, .checkoutUpdated])
  t.eq(rev(dir, ["symbolic-ref", "HEAD"]), "refs/heads/main")
  t.eq(rev(dir, ["rev-parse", "sibling"]), before)
  t.eq(rev(dir, ["rev-parse", "main^1"]), before)
  t.eq(rev(dir, ["rev-parse", "main^2"]), tip)
  t.eq(try git(dir, ["status", "--porcelain"]), "")
}

/// A failed git switch can still change the index and working files. The refs alone
/// cannot tell us whether the checkout matches the tree Walrus intended to publish.
func landingMergeSwitchTests(_ t: T) throws {
  let fm = FileManager.default
  let dir = makeRepo()
  defer { try? fm.removeItem(atPath: dir) }
  func write(_ path: String, _ text: String) throws {
    try text.write(toFile: dir + "/" + path, atomically: true, encoding: .utf8)
  }
  try write("feature", "base\n")
  try write("side", "base\n")
  try write("notes", "base\n")
  try write("empty", "")
  try gitCommit(dir, "base")
  let before = rev(dir, ["rev-parse", "HEAD"])
  try git(dir, ["switch", "-qc", "sibling"])
  commit(dir, "side", "from sibling")
  let sibling = rev(dir, ["rev-parse", "HEAD"])
  try git(dir, ["switch", "-qc", "incoming", "main"])
  commit(dir, "feature", "from feature")
  let tip = rev(dir, ["rev-parse", "HEAD"])
  try git(dir, ["switch", "-q", "main"])
  try git(dir, ["config", "core.hooksPath", ".git/hooks"])
  try gitHook(dir, "post-merge", "echo ran > .git/post-merge-ran")

  for when in [Git.MergeStage.checkoutLocked, .checkoutUpdated] {
    var switchIndex: String?
    let result = Git.mergeIntoBase(mainRepo: dir, branch: "incoming", base: "main", tip: tip, baseTip: before, stage: { stage in
      guard stage == when else { return }
      do { try write("notes", "editor's unstaged text\n") } catch { t.fail("editor save: \(error)") }
      let switched = Shell.run(["git", "-C", dir, "switch", "-q", "sibling"])
      t.eq(switched.status, 128)
      t.eq(rev(dir, ["symbolic-ref", "HEAD"]), "refs/heads/main")
      t.eq(rev(dir, ["show", ":side"]), "from sibling")
      switchIndex = rev(dir, ["write-tree"])
    })
    if case .failure(let e) = result {
      t.expect(!e.landed && !e.nothingChanged && !e.baseMoved && e.message.contains("staged"), e.message)
      if when == .checkoutUpdated, let switchIndex {
        t.expect(e.message.contains(String(switchIndex.prefix(12))), e.message)
      }
    } else { t.fail("reported a clean merge after the failed switch at \(when)") }
    t.eq(rev(dir, ["rev-parse", "main"]), before)
    t.eq(rev(dir, ["rev-parse", "sibling"]), sibling)
    t.eq(rev(dir, ["write-tree"]), switchIndex)
    t.eq(rev(dir, ["show", ":feature"]), when == .checkoutUpdated ? "from feature" : "base")
    t.eq(try String(contentsOfFile: dir + "/side", encoding: .utf8), "from sibling\n")
    t.eq(try String(contentsOfFile: dir + "/notes", encoding: .utf8), "editor's unstaged text\n")
    t.expect(!fm.fileExists(atPath: dir + "/.git/post-merge-ran"))
    try git(dir, ["restore", "--source=HEAD", "--staged", "--worktree", "--", "."])
  }

  // An intent-to-add entry for a tracked empty file can look identical in a diff.
  // Git would commit a different tree, so the locked comparison must refuse it.
  var intentTree: String?
  let intent = Git.mergeIntoBase(mainRepo: dir, branch: "incoming", base: "main", tip: tip, baseTip: before, stage: { stage in
    guard stage == .checkoutUpdated else { return }
    do {
      try git(dir, ["rm", "-q", "--cached", "--", "empty"])
      try git(dir, ["add", "-N", "--", "empty"])
      intentTree = try git(dir, ["write-tree"])
    } catch { t.fail("stage intent to add: \(error)") }
  })
  if case .failure(let e) = intent {
    t.expect(!e.landed && !e.nothingChanged && e.message.contains("staged tree"), e.message)
  } else { t.fail("published despite a different staged tree") }
  t.eq(rev(dir, ["rev-parse", "main"]), before)
  t.eq(try git(dir, ["write-tree"]), intentTree)
  t.expect(fm.fileExists(atPath: dir + "/empty"))
  try git(dir, ["restore", "--source=HEAD", "--staged", "--worktree", "--", "."])

  // While another writer still holds index.lock, neither undo nor publication may
  // touch its working file or remove its lock. The old index may still be readable.
  for when in [Git.MergeStage.startingCheckout, .checkoutUpdated] {
    let busy = Git.mergeIntoBase(mainRepo: dir, branch: "incoming", base: "main", tip: tip, baseTip: before, stage: { stage in
      guard stage == when else { return }
      do {
        try Data("writer".utf8).write(to: URL(fileURLWithPath: dir + "/.git/index.lock"), options: .withoutOverwriting)
        try fm.removeItem(atPath: dir + "/feature")
      } catch { t.fail("stage concurrent checkout: \(error)") }
    })
    if case .failure(let e) = busy {
      t.expect(!e.landed && !e.nothingChanged, e.message)
    } else { t.fail("merged over a busy index") }
    t.expect(!fm.fileExists(atPath: dir + "/feature"))
    t.eq(try String(contentsOfFile: dir + "/.git/index.lock", encoding: .utf8), "writer")
    t.eq(rev(dir, ["rev-parse", "main"]), before)
    try fm.removeItem(atPath: dir + "/.git/index.lock")
    try git(dir, ["restore", "--source=HEAD", "--staged", "--worktree", "--", "."])
  }

  // The committed reference hook runs before update-ref acknowledges publication. A
  // real switch in that interval must fail on the index lock, before installing even
  // the disjoint sibling file. An independent working-file edit must still survive.
  try gitHook(dir, "reference-transaction", """
    if test "$1" = committed && grep -q ' refs/heads/main$'; then
      git switch -q sibling 2>.git/switch-error
      echo "$?" > .git/switch-status
      echo concurrent > notes
    fi
    """)
  let published = Git.mergeIntoBase(mainRepo: dir, branch: "incoming", base: "main", tip: tip, baseTip: before)
  if case .failure(let e) = published {
    t.expect(e.landed && !e.nothingChanged && e.message.contains("tracked files"), e.message)
  } else { t.fail("reported clean after the hook edited a tracked file during publication") }
  t.eq(try String(contentsOfFile: dir + "/.git/switch-status", encoding: .utf8), "128\n")
  t.expect(try String(contentsOfFile: dir + "/.git/switch-error", encoding: .utf8).contains("index.lock"))
  t.eq(rev(dir, ["symbolic-ref", "HEAD"]), "refs/heads/main")
  t.eq(rev(dir, ["rev-parse", "main^1"]), before)
  t.eq(rev(dir, ["rev-parse", "main^2"]), tip)
  t.eq(rev(dir, ["rev-parse", "sibling"]), sibling)
  t.eq(rev(dir, ["write-tree"]), rev(dir, ["rev-parse", "main^{tree}"]))
  t.eq(try String(contentsOfFile: dir + "/side", encoding: .utf8), "base\n")
  t.eq(try String(contentsOfFile: dir + "/notes", encoding: .utf8), "concurrent\n")
  t.expect(!fm.fileExists(atPath: dir + "/.git/post-merge-ran"))

  // Normal post-merge hooks can stage changes once the publication lock is released.
  try fm.removeItem(atPath: dir + "/.git/hooks/reference-transaction")
  try git(dir, ["restore", "--", "notes"])
  let landed = rev(dir, ["rev-parse", "main"])
  try git(dir, ["switch", "-qc", "followup"])
  commit(dir, "feature", "followup")
  let followup = rev(dir, ["rev-parse", "HEAD"])
  try git(dir, ["switch", "-q", "main"])
  try gitHook(dir, "post-merge", "echo concurrent > notes && git add -- notes && echo base > notes")
  let afterHook = Git.mergeIntoBase(mainRepo: dir, branch: "followup", base: "main", tip: followup, baseTip: landed)
  if case .failure(let e) = afterHook {
    t.expect(e.landed && !e.nothingChanged && e.message.contains("staged tree"), e.message)
  } else { t.fail("reported clean after the hook staged a different tree") }
  t.eq(rev(dir, ["rev-parse", "main^2"]), followup)
  t.eq(rev(dir, ["show", ":notes"]), "concurrent")
  t.eq(try String(contentsOfFile: dir + "/notes", encoding: .utf8), "base\n")
}

/// A switch can replace a disjoint file and fail a later smudge before writing any
/// index. The exact staged tree then still matches the merge about to be published.
func landingMergeSwitchSmudgeTests(_ t: T) throws {
  let fm = FileManager.default
  let dir = makeRepo()
  defer { try? fm.removeItem(atPath: dir) }
  commit(dir, "side", "original")
  commit(dir, "omitted", "sparse file")
  let before = rev(dir, ["rev-parse", "HEAD"])
  try git(dir, ["switch", "-qc", "sibling"])
  commit(dir, "side", "sibling change")
  commit(dir, "zz-filtered", "fails after side")
  let sibling = rev(dir, ["rev-parse", "HEAD"])
  try git(dir, ["switch", "-qc", "incoming", "main"])
  commit(dir, "feature", "incoming change")
  let tip = rev(dir, ["rev-parse", "HEAD"])
  let tree = rev(dir, ["rev-parse", "HEAD^{tree}"])
  try git(dir, ["switch", "-q", "main"])
  try "zz-filtered filter=fail-switch\n".write(toFile: dir + "/.git/info/attributes", atomically: true, encoding: .utf8)
  try git(dir, ["config", "filter.fail-switch.smudge", "false"])
  try git(dir, ["config", "filter.fail-switch.required", "true"])

  try git(dir, ["config", "sparse.expectFilesOutsideOfPatterns", "true"])
  for (flag, tag) in [("", "H"), ("--assume-unchanged", "h"), ("--skip-worktree", "S")] {
    if !flag.isEmpty { try git(dir, ["update-index", flag, "--", "side"]) }
    let result = Git.mergeIntoBase(mainRepo: dir, branch: "incoming", base: "main", tip: tip, baseTip: before, stage: { stage in
      guard stage == .checkoutUpdated else { return }
      let switched = Shell.run(["git", "-C", dir, "switch", "-q", "sibling"])
      t.eq(switched.status, 128)
      t.expect(switched.stderr.contains("zz-filtered"), switched.stderr)
      t.eq(rev(dir, ["write-tree"]), tree)
    })
    if case .failure(let e) = result {
      t.expect(!e.landed && !e.nothingChanged && e.message.contains("tracked files"), e.message)
    } else { t.fail("published with a partial sibling checkout") }
    t.eq(rev(dir, ["symbolic-ref", "HEAD"]), "refs/heads/main")
    t.eq(rev(dir, ["rev-parse", "main"]), before)
    t.eq(rev(dir, ["rev-parse", "sibling"]), sibling)
    t.eq(rev(dir, ["write-tree"]), tree)
    t.eq(rev(dir, ["show", ":side"]), "original")
    t.eq(try String(contentsOfFile: dir + "/side", encoding: .utf8), "sibling change\n")
    t.eq(try String(contentsOfFile: dir + "/feature", encoding: .utf8), "incoming change\n")
    t.eq(rev(dir, ["ls-files", "-v", "--", "side"]), tag + " side")
    try git(dir, ["update-index", "--no-assume-unchanged", "--", "side"])
    try git(dir, ["update-index", "--no-skip-worktree", "--", "side"])
    try git(dir, ["restore", "--source=HEAD", "--staged", "--worktree", "--", "."])
  }

  // A clean flagged file still allows publication. Its flags survive verification.
  try git(dir, ["update-index", "--assume-unchanged", "--", "side"])
  try git(dir, ["update-index", "--skip-worktree", "--", "side"])
  try git(dir, ["update-index", "--skip-worktree", "--", "omitted"])
  try fm.removeItem(atPath: dir + "/omitted")
  let clean = Git.mergeIntoBase(mainRepo: dir, branch: "incoming", base: "main", tip: tip, baseTip: before)
  if case .failure(let e) = clean { t.fail(e.message) }
  t.eq(rev(dir, ["rev-parse", "main^2"]), tip)
  t.eq(rev(dir, ["ls-files", "-v", "--", "side"]), "s side")
  t.eq(rev(dir, ["ls-files", "-v", "--", "omitted"]), "S omitted")
  t.expect(!fm.fileExists(atPath: dir + "/omitted"))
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
  // Local paths stand in for GitHub addresses here; the rule itself is checked below.
  PullRequestDefaults.acceptsLocalPushes = true
  defer { PullRequestDefaults.acceptsLocalPushes = false }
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
  t.expect(!Git.pullRequestDefaults(dir, threadTitle: "").needsPush)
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
  d = Git.pullRequestDefaults(dir, threadTitle: "")
  t.expect(d.needsPush)
  t.eq(d.remote, "origin")
  t.eq(d.destination, "origin/feat/pr")
  t.eq(d.tip, rev(dir, ["rev-parse", "HEAD"]))
  t.eq(d.pushURLs, [remote])
  t.eq(d.repository, nil)  // only `gh` knows, and reading the defaults doesn't ask it
  t.eq(d.refusal(base: "main"), nil)
  t.eq(
    d.note(base: "main"),
    "Create pushes 'feat/pr' to origin/feat/pr (\(remote)) first, then opens the pull request. No other branch is pushed.")
  // A second push address: the push would go to both, so Create refuses.
  sh(dir, ["remote", "set-url", "--add", "--push", "origin", remote])
  sh(dir, ["remote", "set-url", "--add", "--push", "origin", remote + "-mirror"])
  d = Git.pullRequestDefaults(dir, threadTitle: "")
  t.eq(d.pushURLs, [remote, remote + "-mirror"])
  t.expect(d.refusal(base: "main")?.contains("pushes to 2 addresses") == true)
  t.eq(d.pushRefusal, d.refusal(base: "main"))
  sh(dir, ["config", "--unset-all", "remote.origin.pushurl"])

  // Where Create pushes: the upstream's remote, else origin, never a guess.
  t.eq(PullRequestDefaults.pushRemote(upstreamRemote: "fork", remotes: ["origin", "fork"]), "fork")
  t.eq(PullRequestDefaults.pushRemote(upstreamRemote: nil, remotes: ["backup", "origin"]), "origin")
  t.eq(PullRequestDefaults.pushRemote(upstreamRemote: ".", remotes: ["origin"]), "origin")  // a local upstream
  t.eq(PullRequestDefaults.pushRemote(upstreamRemote: nil, remotes: ["backup", "mirror"]), nil)
  t.eq(PullRequestDefaults.pushRemote(upstreamRemote: nil, remotes: []), nil)

  // PR URL number parsing.
  t.eq(PullRequestDefaults.number(from: "https://github.com/example/walrus/pull/42"), 42)
  t.eq(PullRequestDefaults.number(from: "https://github.com/example/walrus/pull/42/files"), 42)
  t.eq(PullRequestDefaults.number(from: "https://github.com/example/walrus"), nil)
  t.eq(PullRequestDefaults.number(from: ""), nil)

  // Draft store persistence and clearing.
  let draftURL = FileManager.default.temporaryDirectory
    .appendingPathComponent("walrus-pr-drafts-\(UUID().uuidString).json")
  defer { try? FileManager.default.removeItem(at: draftURL) }
  let ds = PullRequestDraftStore(url: draftURL)
  let sample = PullRequestDraft(title: "My PR", body: "Details here", base: "main", draft: true)
  ds.set(sample, cwd: dir, branch: "feat/pr")
  ds.flush()
  let dsReloaded = PullRequestDraftStore(url: draftURL)
  t.eq(dsReloaded.draft(cwd: dir, branch: "feat/pr"), sample)
  t.eq(dsReloaded.draft(cwd: dir, branch: "other"), nil)
  dsReloaded.set(PullRequestDraft(), cwd: dir, branch: "feat/pr")
  t.eq(dsReloaded.draft(cwd: dir, branch: "feat/pr"), nil)
  // Stale drafts for removed folders are pruned on load.
  let staleDir = dir + "-gone"
  dsReloaded.set(sample, cwd: staleDir, branch: "old")
  dsReloaded.flush()
  let dsPruned = PullRequestDraftStore(url: draftURL)
  t.eq(dsPruned.draft(cwd: staleDir, branch: "old"), nil)

  // Single-commit PR body prefill and PR diff helper (including preferLocalBase for forks).
  let prRepo = makeRepo()
  defer { try? FileManager.default.removeItem(atPath: prRepo) }
  write(prRepo, "main.txt", "base\n")
  sh(prRepo, ["add", "."])
  sh(prRepo, ["commit", "-qm", "init"])
  let origMain = rev(prRepo, ["rev-parse", "HEAD"])
  sh(prRepo, ["checkout", "-q", "-b", "single"])
  write(prRepo, "main.txt", "updated\n")
  sh(prRepo, ["commit", "-qam", "feat: update main\n\nExplain why this changed."])
  let singleDefaults = Git.pullRequestDefaults(prRepo, threadTitle: "")
  t.eq(singleDefaults.body, "Explain why this changed.")
  let prDiff = Git.diffForPullRequest(prRepo, base: "main")
  t.expect(prDiff.contains("feat: update main") && prDiff.contains("+updated"), "PR diff includes commit log and patch")
  // Simulate stale origin/main pointing to a different branch commit; preferLocalBase uses local main.
  sh(prRepo, ["update-ref", "refs/remotes/origin/main", rev(prRepo, ["rev-parse", "HEAD"])])
  let forkDiff = Git.diffForPullRequest(prRepo, base: "main", preferLocalBase: true)
  t.expect(forkDiff.contains("feat: update main") && forkDiff.contains("+updated"), "fork PR diff compares with local base")
  t.eq(Git.diffForPullRequest(prRepo, base: "main", preferLocalBase: false), "")
  t.expect(!origMain.isEmpty)
  t.eq(Git.diffForPullRequest(prRepo, base: "--bad"), "")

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
  // Owner and name out of a remote address, whatever its form.
  func path(_ url: String) -> String? {
    PullRequestDefaults.repositoryPath(remoteURL: url).map { "\($0.owner)/\($0.name)" }
  }
  t.eq(path("https://github.com/acme/widget.git"), "acme/widget")
  t.eq(path("https://user:token@github.com/acme/widget/"), "acme/widget")
  t.eq(path("git@github.com:acme/widget.git"), "acme/widget")
  t.eq(path("work:acme/widget"), "acme/widget")  // an SSH alias
  t.eq(path("ssh://git@ghe.example.com:2222/acme/widget.git"), "acme/widget")
  t.eq(path("/srv/git/acme/widget.git"), "acme/widget")
  t.eq(path("https://github.com/widget.git"), nil)
  t.eq(path("git@github.com:widget"), nil)
  t.eq(path(""), nil)

  // With the repository known, the base rule is about repositories, not names.
  let upstream = PullRequestRepository(nameWithOwner: "acme/widget", defaultBranch: "trunk", host: "github.com")
  var r = PullRequestDefaults(
    branch: "trunk", base: "", title: "T", needsPush: true, hasRemote: true, remote: "origin", tip: "1",
    pushURLs: ["git@github.com:Acme/Widget.git"], repository: upstream)
  t.eq(r.pushesToBaseRepository, true)
  t.eq(r.head, "trunk")
  t.eq(r.target(base: ""), "trunk")
  t.expect(r.refusal(base: "")?.contains("base branch itself") == true, "an empty Base is the default branch, not nothing")
  t.expect(r.refusal(base: "trunk")?.contains("base branch itself") == true)
  t.eq(r.refusal(base: "release"), nil)
  r.pushURLs = ["git@github.com:me/widget.git"]  // a fork, once GitHub has said so
  t.expect(r.refusal(base: "")?.contains("can't be told apart from a fork") == true, "not before GitHub says")
  r.pushRepositoryError = "HTTP 502"
  t.expect(r.refusal(base: "release")?.hasSuffix("fork: HTTP 502") == true)
  r.pushRepositoryError = nil
  r.pushRepositoryName = "me/widget"
  t.eq(r.pushesToBaseRepository, false)
  t.eq(r.head, "me:trunk")
  t.eq(r.refusal(base: ""), nil)  // fork:trunk into upstream:trunk is an ordinary pull request
  t.eq(
    r.note(base: ""),
    "Create pushes 'trunk' to origin/trunk (git@github.com:me/widget.git) first, then opens the pull request in acme/widget, from me:trunk into trunk. No other branch is pushed.")
  r.needsPush = false
  t.eq(
    r.note(base: "release"),
    "'trunk' is already on origin/trunk (git@github.com:me/widget.git). Create opens the pull request in acme/widget, from me:trunk into release. Nothing is pushed or merged.")
  // A stale address after a transfer: gh's name for it decides, not the address.
  r.pushURLs = ["git@github.com:old-owner/widget.git"]
  t.expect(r.needsPushRepositoryCheck)
  t.eq(r.pushesToBaseRepository, false)
  r.pushRepositoryName = "acme/widget"
  t.eq(r.pushesToBaseRepository, true)
  t.eq(r.head, "trunk")
  r.pushRepositoryName = "new-owner/widget"  // a fork that was itself transferred
  t.eq(r.head, "new-owner:trunk")
  r.pushRepositoryName = nil
  r.pushURLs = ["git@github.com:Acme/widget.git"]
  t.expect(!r.needsPushRepositoryCheck, "the address already names the base repository")
  r.pushURLs = ["git@github.com:me/widget.git"]
  r.pushRepositoryName = "me/widget"
  r.repository?.defaultBranch = nil
  t.expect(r.refusal(base: "")?.contains("Type the base branch") == true)
  t.eq(r.refusal(base: "release"), nil)
  r.pushURLs = ["nowhere"]
  t.expect(r.refusal(base: "release")?.contains("Couldn't tell which GitHub repository") == true)
  r.pushURLs = ["a:o/r", "b:o/r"]
  t.expect(r.refusal(base: "release")?.contains("pushes to 2 addresses") == true)
  // The host is part of a repository's identity: acme/widget on an internal server is not
  // the public acme/widget.
  r.pushURLs = ["git@ghe.internal:acme/widget.git"]
  r.pushRepositoryName = nil
  r.pushHost = "ghe.internal"
  t.eq(r.pushesToBaseRepository, false)
  t.expect(r.refusal(base: "release")?.contains("pushes to ghe.internal, but the pull request would be opened on github.com") == true)
  r.pushHost = "ssh.github.com"  // GitHub's SSH over port 443
  t.eq(r.pushesToBaseRepository, true)
  r.pushHost = nil  // a local path: no host to compare
  t.eq(r.pushesToBaseRepository, true)
  func host(_ url: String) -> String? { PullRequestDefaults.remoteHost(url).map { "\($0.host) \($0.ssh)" } }
  t.eq(host("https://user:tok@GitHub.com:443/o/r.git"), "github.com false")
  t.eq(host("ssh://git@ghe.example.com:2222/o/r.git"), "ghe.example.com true")
  t.eq(host("git@work:o/r.git"), "work true")
  t.eq(host("[::1]:o/r"), "::1 true")
  t.eq(host("ssh://git@[fe80::1]:22/o/r"), "fe80::1 true")
  t.eq(host("/srv/git/o/r.git"), nil)
  t.eq(host("file:///srv/git/o/r.git"), nil)

  t.eq(
    GitHub.parseRepository(
      "{\"defaultBranchRef\":{\"name\":\"trunk\"},\"nameWithOwner\":\"acme/widget\",\"url\":\"https://github.com/acme/widget\"}"),
    upstream)
  t.eq(GitHub.parseRepository("{\"nameWithOwner\":\"acme/widget\"}"), PullRequestRepository(nameWithOwner: "acme/widget"))
  t.eq(GitHub.parseRepository("{\"nameWithOwner\":\"\"}"), nil)
  t.eq(GitHub.parseRepository("not json"), nil)
  t.eq(
    GitHub.branchCheckArgs(upstream, branch: "release/1.0 beta#2"),
    ["gh", "api", "--silent", "--hostname", "github.com", "repos/acme/widget/branches/release/1.0%20beta%232"])
  t.eq(
    GitHub.branchCheckArgs(PullRequestRepository(nameWithOwner: "o/r"), branch: "main"),
    ["gh", "api", "--silent", "repos/o/r/branches/main"])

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
  q = shown
  q.pushURLs = ["git@github.com:o/r.git"]
  t.expect(!q.sameConfirmation(as: shown), "another address")
  q = shown
  q.repository = upstream
  t.expect(!q.sameConfirmation(as: shown), "the pull request's repository wasn't shown")
  t.expect(q.samePush(as: shown))

  t.eq(
    GitHub.createPRArgs(title: "T", body: "B", base: "main", draft: false),
    ["gh", "pr", "create", "--title", "T", "--body", "B", "--base", "main"])
  t.eq(
    GitHub.createPRArgs(title: "-x", body: "", base: " ", draft: true),
    ["gh", "pr", "create", "--title", "-x", "--body", "", "--draft"])
  t.eq(
    GitHub.createPRArgs(title: "T", body: "B", base: nil, draft: true, head: "me:feat"),
    ["gh", "pr", "create", "--title", "T", "--body", "B", "--head", "me:feat", "--draft"])
  // The repository gh named is passed back, so gh can't pick another one at create time.
  t.eq(
    GitHub.createPRArgs(title: "T", body: "B", base: "main", draft: false, head: "me:feat", repo: "github.com/o/r"),
    ["gh", "pr", "create", "--repo", "github.com/o/r", "--title", "T", "--body", "B", "--base", "main", "--head", "me:feat"])
  t.eq(GitHub.repoArg(upstream), "github.com/acme/widget")
  t.eq(GitHub.repoArg(PullRequestRepository(nameWithOwner: "o/r")), "o/r")
  t.eq(
    GitHub.pushRepoCheckArgs(owner: "old", name: "widget", host: "github.com"),
    ["gh", "repo", "view", "github.com/old/widget", "--json", "nameWithOwner,isInOrganization"])
  t.eq(GitHub.parseIsInOrganization("{\"nameWithOwner\":\"acme/w\",\"isInOrganization\":true}"), true)
  t.eq(GitHub.parseIsInOrganization("{\"nameWithOwner\":\"me/w\",\"isInOrganization\":false}"), false)
  t.eq(GitHub.parseIsInOrganization("{\"nameWithOwner\":\"me/w\"}"), nil)
  // An organization's fork: `gh pr create --head org:branch` can't take it, the REST API can.
  t.eq(
    GitHub.createPRAPIArgs(
      repository: upstream, title: "@T", body: "B", base: "trunk", head: "org:feat", headRepo: "org/widget", draft: true),
    [
      "gh", "api", "--method", "POST", "--hostname", "github.com", "repos/acme/widget/pulls", "-f", "title=@T", "-f",
      "body=B", "-f", "base=trunk", "-f", "head=org:feat", "-f", "head_repo=widget", "-F", "draft=true", "--jq",
      ".html_url",
    ])
  t.eq(
    GitHub.createPRAPIArgs(
      repository: upstream, title: "T", body: "", base: "trunk", head: "acme:feat", headRepo: "acme/widget-fork",
      draft: false
    ).suffix(6),
    ["-f", "head_repo=widget-fork", "-F", "draft=false", "--jq", ".html_url"])
  var orgFork = r
  orgFork.pushURLs = ["git@github.com:org/widget.git"]
  orgFork.pushRepositoryName = "org/widget"
  // Every fork names its head repository, whoever owns it.
  t.expect(orgFork.headNeedsAPI)
  orgFork.pushOwnerIsOrganization = false
  t.expect(orgFork.headNeedsAPI)
  orgFork.pushRepositoryName = "acme/widget"  // not a fork after all
  t.expect(!orgFork.headNeedsAPI)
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
  t.expect(GitHub.pushErrorForPR("\n ! [rejected] feat -> feat (fetch first)\nmore").contains("has commits this one doesn't"))
  t.eq(GitHub.pushErrorForPR("\nfatal: unable to connect\nmore"), "Push failed: fatal: unable to connect")
  // Asked without any way to prompt, "needs credentials" and "unknown host key" say what to do.
  t.expect(
    GitHub.pushErrorForPR("fatal: could not read Username for 'https://github.com': terminal prompts disabled")
      .contains("can't ask you for a password"))
  t.expect(GitHub.pushErrorForPR("git@github.com: Permission denied (publickey).").contains("ssh-add"))
  t.expect(GitHub.pushErrorForPR("Host key verification failed.\nfatal: Could not read from remote").contains("host key"))
  t.expect(GitHub.pushErrorForPR("\nwalrus: timed out after 60 seconds waiting for the remote").contains("didn't answer in time"))
  t.expect(GitHub.createPRError(Shell.Result(status: 1, stdout: "", stderr: "A pull request already exists for org:feat."))
    .message.contains("already open"))
}

/// Create's `ls-remote` and push can't wait on a prompt: they run with every prompt off, with
/// no terminal, and are ended whole at their deadline. A local `ext::` remote stands in for a
/// remote that hangs or asks.
func landingRemoteAccessTests(_ t: T) throws {
  let fm = FileManager.default
  let dir = makeRepo()
  defer { try? fm.removeItem(atPath: dir) }
  commit(dir, "a.txt", "first")
  var env = Git.nonInteractiveEnvironment(dir, base: ["PATH": "/usr/bin:/bin"])
  t.eq(env["GIT_TERMINAL_PROMPT"], "0")
  t.eq(env["GIT_ASKPASS"], "/usr/bin/false")
  t.eq(env["SSH_ASKPASS_REQUIRE"], "never")
  t.eq(env["GIT_SSH_COMMAND"], "ssh -o BatchMode=yes")
  env = Git.nonInteractiveEnvironment(dir, base: ["GIT_SSH_COMMAND": "my-ssh -i key"])
  t.eq(env["GIT_SSH_COMMAND"], "my-ssh -i key")  // the user's own SSH command stays
  sh(dir, ["config", "core.sshCommand", "ssh -i other"])
  t.eq(Git.nonInteractiveEnvironment(dir, base: [:])["GIT_SSH_COMMAND"], nil)  // and so does core.sshCommand
  sh(dir, ["config", "--unset", "core.sshCommand"])

  sh(dir, ["config", "protocol.ext.allow", "always"])
  let scripts = dir + "-scripts"
  try fm.createDirectory(atPath: scripts, withIntermediateDirectories: true)
  defer { try? fm.removeItem(atPath: scripts) }
  func script(_ name: String, _ body: String) throws -> String {
    let path = scripts + "/" + name
    try shellScript(path, body)
    return "ext::" + path
  }
  // A remote that never answers: the deadline ends git and what it started.
  let hang = try script("hang.sh", "echo $$ > \(scripts)/pid\necho \"$GIT_TERMINAL_PROMPT\" > \(scripts)/prompt\nexec sleep 30")
  var started = Date()
  t.failure(Git.remoteBranchTip(dir, url: hang, branch: "main", timeout: 1), "a remote that never answered gave an answer") { e in
    t.expect(GitHub.pushErrorForPR(e.message).contains("didn't answer in time"), e.message)
  }
  t.expect(Date().timeIntervalSince(started) < 6, "\(Date().timeIntervalSince(started))")
  t.eq(try String(contentsOfFile: scripts + "/prompt", encoding: .utf8), "0\n")
  let helper = Int32((try String(contentsOfFile: scripts + "/pid", encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
  t.expect(helper > 0 && spin(0.3) { kill(helper, 0) != 0 }, "the transport git started was ended too")
  // One that would ask on the terminal finds none and fails at once.
  let ask = try script("ask.sh", "if ( exec < /dev/tty ) 2>/dev/null; then sleep 30; fi\nexit 1")
  started = Date()
  if case .success = Git.remoteBranchTip(dir, url: ask, branch: "main", timeout: 10) { t.fail("no answer is an answer") }
  t.expect(Date().timeIntervalSince(started) < 5, "it waited on a terminal: \(Date().timeIntervalSince(started))")
  // And an ordinary command's output and status come back as they were.
  let r = Git.runInOwnSession(["/bin/sh", "-c", "echo out; echo err >&2; exit 3"], env: [:], timeout: 10)
  t.eq(r.status, 3)
  t.eq(r.stdout, "out\n")
  t.eq(r.stderr, "err\n")
}

/// The Create button end to end against local bare remotes, with a stand-in for `gh`:
/// nothing reaches a remote until every check has passed, and then exactly one ref does.
func landingPullRequestCreateTests(_ t: T) throws {
  PullRequestDefaults.acceptsLocalPushes = true
  defer { PullRequestDefaults.acceptsLocalPushes = false }
  let fm = FileManager.default
  let dir = makeRepo()
  // The remotes' paths end in owner/name, like a GitHub address: `o/r` is the repository
  // the stand-in `gh` reports, `me/r` is a fork of it.
  let remotes = dir + "-remotes"
  let origin = remotes + "/o/r.git"
  let backup = remotes + "/me/r.git"
  defer { for path in [dir, remotes] { try? fm.removeItem(atPath: path) } }
  for path in [origin, backup] {
    try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
    sh(path, ["init", "-q", "--bare"])
  }
  func remoteRef(_ remote: String, _ branch: String) -> String? {
    let r = Shell.run(["git", "-C", remote, "rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"])
    return r.ok ? r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
  }
  func head() -> String { rev(dir, ["rev-parse", "HEAD"]) }
  let repository = PullRequestRepository(nameWithOwner: "o/r", defaultBranch: "main", host: "github.com")

  /// Records every `gh` argv and answers like a signed-in gh unless told otherwise.
  final class FakeGH: @unchecked Sendable {
    let lock = NSLock()
    var calls: [[String]] = []
    var installed = true
    var repoCheck = Shell.Result(
      status: 0,
      stdout: "{\"defaultBranchRef\":{\"name\":\"main\"},\"nameWithOwner\":\"o/r\",\"url\":\"https://github.com/o/r\"}",
      stderr: "")
    /// Branches of the base repository besides its default.
    var branches: Set<String> = []
    /// What `gh repo view <host/owner/name>` answers: GitHub's current name for a push
    /// address. Missing ones fail like a repository gh can't see.
    var names = ["github.com/me/r": "me/r", "github.com/org/r": "org/r"]
    /// `isInOrganization` per repository; left out of the answer for the rest.
    var organizations = ["me/r": false, "org/r": true]
    /// The root of each repository's fork network.
    var networks = ["o/r": "o/r", "me/r": "o/r", "org/r": "o/r"]
    var branchCheckFails: Shell.Result?
    /// Where the bare repositories standing in for GitHub's are.
    var remotesRoot = ""
    /// Answers every head check with this commit instead.
    var headOverride: String?
    var tools: GitHub.PRTools {
      GitHub.PRTools(
        installed: { self.installed },
        run: { args, _ in
          self.lock.lock()
          self.calls.append(args)
          self.lock.unlock()
          if args == GitHub.repoCheckArgs { return self.repoCheck }
          if args.count == 6, args.prefix(3) == ["gh", "repo", "view"] {
            guard let name = self.names[args[3]] else {
              return Shell.Result(status: 1, stdout: "", stderr: "GraphQL: Could not resolve to a Repository")
            }
            let org = self.organizations[name].map { ",\"isInOrganization\":\($0)" } ?? ""
            return Shell.Result(status: 0, stdout: "{\"nameWithOwner\":\"\(name)\"\(org)}", stderr: "")
          }
          // GitHub's copy of a branch: the stand-in remote of that owner/name.
          if args.prefix(2) == ["gh", "api"], let path = args.first(where: { $0.contains("/git/ref/heads/") }) {
            let parts = path.components(separatedBy: "/git/ref/heads/")
            let repoPath = self.remotesRoot + "/" + parts[0].dropFirst("repos/".count) + ".git"
            let branch = parts[1].removingPercentEncoding ?? parts[1]
            let r = Shell.run(["git", "-C", repoPath, "rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"])
            if let headOverride = self.headOverride { return Shell.Result(status: 0, stdout: headOverride + "\n", stderr: "") }
            return r.ok ? r : Shell.Result(status: 1, stdout: "", stderr: "gh: Not Found (HTTP 404)")
          }
          if args.prefix(2) == ["gh", "api"], args.last == ".source.full_name // .full_name",
            let path = args.first(where: { $0.hasPrefix("repos/") })
          {
            let name = String(path.dropFirst("repos/".count))
            guard let root = self.networks[name] else {
              return Shell.Result(status: 1, stdout: "", stderr: "gh: Not Found (HTTP 404)")
            }
            return Shell.Result(status: 0, stdout: root + "\n", stderr: "")
          }
          if args.prefix(4) == ["gh", "api", "--method", "POST"] {
            return Shell.Result(status: 0, stdout: "https://github.com/o/r/pull/8\n", stderr: "")
          }
          if args.prefix(2) == ["gh", "api"] {
            if let failure = self.branchCheckFails { return failure }
            let name = args.last?.components(separatedBy: "/branches/").last ?? ""
            return self.branches.contains(name)
              ? Shell.Result(status: 0, stdout: "", stderr: "")
              : Shell.Result(status: 1, stdout: "", stderr: "gh: Branch not found (HTTP 404)")
          }
          return Shell.Result(status: 0, stdout: "https://github.com/o/r/pull/7\n", stderr: "")
        })
    }
  }
  /// What the sheet shows once it has loaded: the checkout, and gh's answer.
  func shown(_ gh: FakeGH = FakeGH()) -> PullRequestDefaults {
    GitHub.resolveRepository(Git.pullRequestDefaults(dir, threadTitle: ""), cwd: dir, tools: gh.tools)
  }
  func create(_ gh: FakeGH, _ confirmed: PullRequestDefaults, base: String = "main") -> PullRequestOutcome {
    gh.remotesRoot = remotes
    return GitHub.createPullRequest(
      cwd: dir, confirmed: confirmed, title: "T", body: "B", base: base, draft: false, tools: gh.tools)
  }
  func message(_ o: PullRequestOutcome) -> String {
    if case .failed(let e) = o { return e.message }
    return ""
  }
  func headCheck(_ branch: String, owner: String = "o") -> [String] {
    GitHub.headCheckArgs(host: "github.com", owner: owner, name: "r", branch: branch)
  }
  func apiArgs(base: String, head: String, headRepo: String) -> [String] {
    GitHub.createPRAPIArgs(
      repository: repository, title: "T", body: "B", base: base, head: head, headRepo: headRepo, draft: false)
  }
  func prArgs(base: String, head: String) -> [String] {
    GitHub.createPRArgs(title: "T", body: "B", base: base, draft: false, head: head, repo: "github.com/o/r")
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
  plan = shown()
  t.eq(plan.branch, "main")
  t.eq(plan.repository, repository)
  t.eq(plan.pushesToBaseRepository, true)
  t.expect(plan.needsPush)
  gh = FakeGH()
  t.expect(message(create(gh, plan)).contains("base branch itself"))
  t.expect(message(create(gh, plan, base: "")).contains("base branch itself"))
  t.eq(remoteRef(origin, "main"), published)  // the base branch was not published
  t.eq(gh.calls, [GitHub.repoCheckArgs, GitHub.repoCheckArgs])  // asked where it goes, nothing else

  // The same on a repository whose default branch isn't one of the usual names, with
  // nothing local to guess it from: an empty Base still means that branch.
  sh(dir, ["branch", "-q", "-m", "main", "trunk"])
  gh = FakeGH()
  gh.repoCheck.stdout = "{\"defaultBranchRef\":{\"name\":\"trunk\"},\"nameWithOwner\":\"o/r\",\"url\":\"https://github.com/o/r\"}"
  plan = shown(gh)
  t.eq(plan.base, "")  // no origin/HEAD, main or master here
  t.eq(plan.target(base: ""), "trunk")
  t.expect(message(create(gh, plan, base: "")).contains("base branch itself"))
  t.eq(remoteRef(origin, "trunk"), nil)  // not published under its own name either
  t.expect(!gh.calls.contains { $0.prefix(3) == ["gh", "pr", "create"] })
  sh(dir, ["branch", "-q", "-m", "trunk", "main"])

  // gh missing, signed out, or without a GitHub repository: found before the push.
  sh(dir, ["checkout", "-q", "feat/one"])
  plan = shown()
  t.eq(plan.destination, "origin/feat/one")
  t.eq(plan.head, "feat/one")
  gh = FakeGH()
  gh.installed = false
  if case .failed(let e) = create(gh, plan) { t.eq(e.kind, .ghMissing) } else { t.fail("gh missing") }
  t.eq(GitHub.resolveRepository(plan, cwd: dir, tools: gh.tools).repository, nil)
  t.expect(GitHub.resolveRepository(plan, cwd: dir, tools: gh.tools).repositoryError != nil)
  gh = FakeGH()
  gh.repoCheck = Shell.Result(status: 4, stdout: "", stderr: "To get started with GitHub CLI, please run:  gh auth login")
  if case .failed(let e) = create(gh, plan) { t.eq(e.kind, .notAuthed) } else { t.fail("signed out") }
  gh.repoCheck = Shell.Result(
    status: 1, stdout: "", stderr: "none of the git remotes configured for this repository point to a known GitHub host.")
  if case .failed(let e) = create(gh, plan) { t.eq(e.kind, .notGitHubRepo) } else { t.fail("not GitHub") }
  t.eq(gh.calls, [GitHub.repoCheckArgs, GitHub.repoCheckArgs])  // no `gh pr create` either
  t.eq(remoteRef(origin, "feat/one"), nil)  // nothing was pushed

  // The sheet never showed where the pull request goes (gh hadn't answered): Create
  // shows it instead of acting on it.
  gh = FakeGH()
  if case .changed(let now) = create(gh, Git.pullRequestDefaults(dir, threadTitle: "")) {
    t.eq(now.repository, repository)
  } else {
    t.fail("created a pull request in a repository the sheet never named")
  }
  t.eq(remoteRef(origin, "feat/one"), nil)
  t.eq(gh.calls, [GitHub.repoCheckArgs])

  // A base that isn't a branch of the repository: caught before the push.
  gh = FakeGH()
  t.expect(message(create(gh, plan, base: "mian")).contains("o/r has no branch named 'mian'"))
  t.eq(gh.calls, [GitHub.repoCheckArgs, GitHub.branchCheckArgs(repository, branch: "mian")])
  gh = FakeGH()
  gh.branchCheckFails = Shell.Result(status: 1, stdout: "", stderr: "error connecting to api.github.com")
  if case .failed = create(gh, plan, base: "release") {} else { t.fail("an unanswered base check let the push run") }
  t.eq(remoteRef(origin, "feat/one"), nil)

  // The branch gained a commit after the sheet was shown: nothing runs, the new state comes back.
  commit(dir, "two.txt", "feat: two")
  gh = FakeGH()
  if case .changed(let now) = create(gh, plan) {
    t.eq(now.tip, head())
    t.eq(now.title, plan.title)
    t.eq(now.repository, repository)  // same remote: still the destination that was shown
    plan = now
  } else {
    t.fail("pushed a commit the sheet never showed")
  }
  t.eq(remoteRef(origin, "feat/one"), nil)
  t.eq(gh.calls.count, 0)

  // A second push address appeared: nothing is pushed anywhere.
  sh(dir, ["remote", "set-url", "--add", "--push", "origin", origin])
  sh(dir, ["remote", "set-url", "--add", "--push", "origin", backup])
  gh = FakeGH()
  if case .changed(let now) = create(gh, plan) {
    t.expect(now.refusal(base: "main")?.contains("pushes to 2 addresses") == true)
    t.expect(message(create(gh, now)).contains("pushes to 2 addresses"))
  } else {
    t.fail("pushed to two addresses")
  }
  t.eq(remoteRef(origin, "feat/one"), nil)
  t.eq(remoteRef(backup, "feat/one"), nil)
  t.eq(gh.calls.count, 0)
  sh(dir, ["config", "--unset-all", "remote.origin.pushurl"])

  // Confirmed and valid: exactly that branch goes to origin, whatever push.default says,
  // and gh is told the base and the head instead of working them out.
  sh(dir, ["config", "push.default", "matching"])
  sh(dir, ["config", "push.followTags", "true"])
  sh(dir, ["tag", "-a", "v1", "-m", "v1"])
  gh = FakeGH()
  if case .created(let url) = create(gh, plan) { t.eq(url, "https://github.com/o/r/pull/7") } else { t.fail("create") }
  t.eq(remoteRef(origin, "feat/one"), head())
  t.eq(remoteRef(origin, "main"), published)  // local main is ahead and matches a remote branch, and stayed home
  t.eq(remoteRef(backup, "feat/one"), nil)
  t.eq(rev(origin, ["tag", "-l"]), "")  // no tags followed
  t.eq(gh.calls, [GitHub.repoCheckArgs, headCheck("feat/one"), prArgs(base: "main", head: "feat/one")])
  t.eq(Git.currentUpstream(dir), "origin/feat/one")  // a branch without an upstream gets one
  plan = shown()
  t.expect(!plan.needsPush)

  // Already pushed: Create only opens the pull request. An empty Base is sent as the
  // repository's default branch, and another existing branch is accepted.
  gh = FakeGH()
  if case .created = create(gh, plan, base: "") {} else { t.fail("create without push") }
  t.eq(gh.calls, [GitHub.repoCheckArgs, headCheck("feat/one"), prArgs(base: "main", head: "feat/one")])
  gh = FakeGH()
  gh.branches = ["release"]
  if case .created = create(gh, plan, base: "release") {} else { t.fail("create into another base") }
  t.eq(gh.calls.last, prArgs(base: "release", head: "feat/one"))

  // A branch cut from origin/main tracks origin/main. It is pushed under its own name,
  // never to its upstream, keeps that upstream, and the pull request is opened from the
  // branch that was pushed, not from the upstream gh would look up.
  sh(dir, ["checkout", "-q", "--track", "-b", "feat/tracked", "origin/main"])
  commit(dir, "three.txt", "feat: three")
  plan = shown()
  t.eq(plan.destination, "origin/feat/tracked")
  t.expect(plan.needsPush)
  gh = FakeGH()
  if case .created = create(gh, plan) {} else { t.fail("create tracked") }
  t.eq(remoteRef(origin, "feat/tracked"), head())
  t.eq(remoteRef(origin, "main"), published)
  t.eq(Git.currentUpstream(dir), "origin/main")
  t.eq(gh.calls.last, prArgs(base: "main", head: "feat/tracked"))

  // The upstream's remote wins over origin. It is a fork of the repository the pull
  // request goes to, so the head names its owner.
  sh(dir, ["checkout", "-q", "-b", "feat/fork"])
  commit(dir, "four.txt", "feat: four")
  sh(dir, ["config", "branch.feat/fork.remote", "backup"])
  sh(dir, ["config", "branch.feat/fork.merge", "refs/heads/feat/fork"])
  plan = shown()
  t.eq(plan.destination, "backup/feat/fork")
  t.eq(plan.pushesToBaseRepository, false)
  gh = FakeGH()
  if case .created = create(gh, plan) {} else { t.fail("create fork") }
  t.eq(remoteRef(backup, "feat/fork"), head())
  t.eq(remoteRef(origin, "feat/fork"), nil)
  t.eq(gh.calls.last, apiArgs(base: "main", head: "me:feat/fork", headRepo: "me/r"))
  t.expect(gh.calls.contains(GitHub.pushRepoCheckArgs(owner: "me", name: "r", host: "github.com")))
  t.expect(gh.calls.contains(GitHub.networkArgs(host: "github.com", owner: "me", name: "r")))
  // A repository of the same owner that isn't in the base's fork network (a standalone
  // mirror): refused before the push, instead of GitHub opening the pull request from the
  // owner's real fork.
  commit(dir, "four-b.txt", "feat: four b")
  plan = shown()
  gh = FakeGH()
  gh.networks["me/r"] = "me/r"
  t.expect(message(create(gh, plan)).contains("isn't a fork of o/r"), message(create(gh, plan)))
  t.expect(remoteRef(backup, "feat/fork") != head(), "nothing was pushed")
  t.expect(!gh.calls.contains { $0.contains("POST") || $0.prefix(3) == ["gh", "pr", "create"] })

  // An organization's fork: found out before the push, and opened through the API, which
  // can name its branch, instead of `gh pr create`, which can't.
  let orgFork = remotes + "/org/r.git"
  try fm.createDirectory(atPath: orgFork, withIntermediateDirectories: true)
  sh(orgFork, ["init", "-q", "--bare"])
  sh(dir, ["remote", "add", "orgfork", orgFork])
  sh(dir, ["checkout", "-q", "-b", "feat/org"])
  commit(dir, "org.txt", "feat: org")
  sh(dir, ["config", "branch.feat/org.remote", "orgfork"])
  gh = FakeGH()
  plan = shown(gh)
  t.eq(plan.pushOwnerIsOrganization, true)
  t.expect(plan.headNeedsAPI)
  gh = FakeGH()
  if case .created(let url) = create(gh, plan) { t.eq(url, "https://github.com/o/r/pull/8") } else {
    t.fail("create from an organization's fork: \(message(create(gh, plan)))")
  }
  t.eq(remoteRef(orgFork, "feat/org"), head())
  t.eq(
    gh.calls.last,
    GitHub.createPRAPIArgs(
      repository: repository, title: "T", body: "B", base: "main", head: "org:feat/org", headRepo: "org/r", draft: false))
  t.expect(!gh.calls.contains { $0.prefix(3) == ["gh", "pr", "create"] })
  // GitHub didn't say who owns the fork: the API, which takes either, is used too.
  commit(dir, "org2.txt", "feat: org 2")
  gh = FakeGH()
  gh.organizations = [:]
  plan = shown(gh)
  t.eq(plan.pushOwnerIsOrganization, nil)
  if case .created = create(gh, plan) {} else { t.fail("create from a fork of unknown owner: \(message(create(gh, plan)))") }
  t.eq(gh.calls.last?.prefix(4), ["gh", "api", "--method", "POST"])
  sh(dir, ["checkout", "-q", "feat/fork"])

  // The fork's own `main` into the upstream's `main` is an ordinary pull request.
  sh(dir, ["checkout", "-q", "main"])
  sh(dir, ["config", "branch.main.remote", "backup"])
  plan = shown()
  t.eq(plan.destination, "backup/main")
  t.eq(plan.refusal(base: ""), nil)
  gh = FakeGH()
  if case .created = create(gh, plan, base: "") {} else { t.fail("fork main into upstream main") }
  t.eq(remoteRef(backup, "main"), head())
  t.eq(remoteRef(origin, "main"), published)  // the upstream's main was not pushed to
  t.eq(gh.calls.last, apiArgs(base: "main", head: "me:main", headRepo: "me/r"))
  sh(dir, ["config", "branch.main.remote", "origin"])

  // Whether to push is the remote's answer at Create time, not the last fetch's.
  sh(dir, ["checkout", "-q", "-b", "feat/remote"])
  commit(dir, "r1.txt", "feat: r1")
  let r1 = head()
  commit(dir, "r2.txt", "feat: r2")
  let r2 = head()
  sh(dir, ["push", "-q", "origin", "feat/remote"])
  sh(dir, ["reset", "-q", "--hard", r1])
  // The cached copy is ahead of the branch: that is not "already pushed".
  plan = shown()
  t.expect(plan.needsPush, "a remote copy ahead of the branch isn't this commit")
  gh = FakeGH()
  t.expect(message(create(gh, plan)).contains("has commits that 'feat/remote' doesn't"), message(create(gh, plan)))
  t.eq(remoteRef(origin, "feat/remote"), r2)
  t.expect(!gh.calls.contains { $0.prefix(3) == ["gh", "pr", "create"] })
  // A stale cache that says the branch is there, while the remote is ahead: still refused.
  sh(dir, ["update-ref", "refs/remotes/origin/feat/remote", r1])
  plan = shown()
  t.expect(!plan.needsPush)
  gh = FakeGH()
  t.expect(message(create(gh, plan)).contains("has commits that"))
  t.eq(remoteRef(origin, "feat/remote"), r2)
  t.expect(!gh.calls.contains { $0.prefix(3) == ["gh", "pr", "create"] })
  // A stale cache that says the branch is there, while the remote is behind: the sheet said
  // nothing would be pushed, so Create shows the push it now needs instead of making it.
  sh(dir, ["push", "-q", "--force", "origin", "\(r1):refs/heads/feat/remote"])
  sh(dir, ["reset", "-q", "--hard", r2])
  sh(dir, ["update-ref", "refs/remotes/origin/feat/remote", r2])
  plan = shown()
  t.expect(!plan.needsPush)
  gh = FakeGH()
  if case .changed(let now) = create(gh, plan) {
    t.expect(now.needsPush)
    t.expect(now.note(base: "main").hasPrefix("Create pushes"), now.note(base: "main"))
    plan = now
  } else {
    t.fail("pushed after the sheet said nothing would be")
  }
  t.eq(remoteRef(origin, "feat/remote"), r1)
  t.expect(!gh.calls.contains { $0.prefix(3) == ["gh", "pr", "create"] })
  // Pressed again with the push on show: it is made.
  gh = FakeGH()
  if case .created = create(gh, plan) {} else { t.fail("create after a stale cache: \(message(create(gh, plan)))") }
  t.eq(remoteRef(origin, "feat/remote"), r2)
  t.eq(gh.calls.last, prArgs(base: "main", head: "feat/remote"))
  // The other way: the sheet said it would push, and the branch is already there.
  sh(dir, ["update-ref", "-d", "refs/remotes/origin/feat/remote"])
  plan = shown()
  t.expect(plan.needsPush)
  gh = FakeGH()
  if case .changed(let now) = create(gh, plan) { t.expect(!now.needsPush) } else { t.fail("the plan didn't change") }

  // The push goes to the address that was checked, not to the remote's name.
  let elsewhere = remotes + "/elsewhere.git"
  try fm.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
  sh(elsewhere, ["init", "-q", "--bare"])
  sh(dir, ["config", "remote.origin.pushurl", elsewhere])
  t.expect(Git.pushForPullRequest(dir, branch: "feat/remote", tip: r2, remote: "origin", url: origin).isOK)
  t.eq(remoteRef(elsewhere, "feat/remote"), nil)
  t.eq(rev(dir, ["rev-parse", "refs/remotes/origin/feat/remote"]), r2)
  sh(dir, ["config", "--unset", "remote.origin.pushurl"])

  // A repository transferred since the remote was added: the old address is not a fork.
  // `old/r.git` is a link to the same bare repository, like GitHub's redirect.
  try fm.createSymbolicLink(atPath: remotes + "/old", withDestinationPath: remotes + "/o")
  sh(dir, ["remote", "set-url", "origin", remotes + "/old/r.git"])
  sh(dir, ["checkout", "-q", "-b", "feat/moved-repo"])
  commit(dir, "t1.txt", "feat: t1")
  gh = FakeGH()
  gh.names["github.com/old/r"] = "o/r"
  plan = shown(gh)
  t.eq(plan.pushRepositoryName, "o/r")
  t.eq(plan.pushesToBaseRepository, true)
  t.eq(plan.head, "feat/moved-repo")
  if case .created = create(gh, plan) {} else { t.fail("create in a transferred repository") }
  t.eq(gh.calls.last, prArgs(base: "main", head: "feat/moved-repo"))
  t.eq(remoteRef(origin, "feat/moved-repo"), head())
  // gh can't say: it isn't guessed from the address, and nothing is pushed.
  commit(dir, "t2.txt", "feat: t2")
  gh = FakeGH()
  plan = shown(gh)
  t.eq(plan.pushRepositoryName, nil)
  t.expect(plan.refusal(base: "main")?.contains("can't be told apart from a fork") == true)
  t.expect(message(create(gh, plan)).contains("can't be told apart from a fork"))
  t.expect(remoteRef(origin, "feat/moved-repo") != head())
  sh(dir, ["remote", "set-url", "origin", origin])

  // `push.recurseSubmodules=on-demand` doesn't make the push publish a submodule's commits.
  let subRemote = remotes + "/sub.git"
  try fm.createDirectory(atPath: subRemote, withIntermediateDirectories: true)
  sh(subRemote, ["init", "-q", "--bare"])
  let subSeed = dir + "-subseed"
  defer { try? fm.removeItem(atPath: subSeed) }
  sh(dir, ["clone", "-q", subRemote, subSeed])
  commit(subSeed, "s.txt", "sub: first")
  sh(subSeed, ["push", "-q", "origin", "HEAD:refs/heads/main"])
  sh(dir, ["checkout", "-q", "-b", "feat/sub"])
  sh(dir, ["-c", "protocol.file.allow=always", "submodule", "add", "-q", "-b", "main", subRemote, "sub"])
  sh(dir, ["commit", "-q", "-m", "add sub"])
  commit(dir + "/sub", "s2.txt", "sub: unpublished")
  let subTip = rev(dir + "/sub", ["rev-parse", "HEAD"])
  try gitCommit(dir, "bump sub", "sub")
  sh(dir, ["config", "push.recurseSubmodules", "on-demand"])
  plan = shown()
  gh = FakeGH()
  if case .created = create(gh, plan) {} else { t.fail("create with a submodule: \(message(create(gh, plan)))") }
  t.eq(remoteRef(origin, "feat/sub"), head())
  t.expect(!Shell.run(["git", "-C", subRemote, "cat-file", "-e", subTip + "^{commit}"]).ok, "the submodule's commit stayed home")
  sh(dir, ["config", "--unset", "push.recurseSubmodules"])

  // A `pushInsteadOf` rule would send a push of the resolved address to a mirror: Create
  // refuses before anything is pushed, rather than push where the sheet didn't say.
  let mirror = remotes + "/mirror"
  try fm.createDirectory(atPath: mirror + "/o/r.git", withIntermediateDirectories: true)
  sh(mirror + "/o/r.git", ["init", "-q", "--bare"])
  sh(dir, ["checkout", "-q", "-b", "feat/rewrite"])
  commit(dir, "rw.txt", "feat: rewrite")
  // An explicit pushurl isn't rewritten by `pushInsteadOf`, so the sheet shows origin; the
  // same address given to `git push` on its own would be.
  sh(dir, ["config", "remote.origin.pushurl", origin])
  sh(dir, ["config", "url.\(mirror)/.pushInsteadOf", remotes + "/"])
  plan = shown()
  t.eq(plan.pushURLs, [origin])
  t.eq(Git.rewrittenURLs(dir, origin).push, mirror + "/o/r.git")
  gh = FakeGH()
  t.expect(message(create(gh, plan)).contains("pushInsteadOf"), message(create(gh, plan)))
  t.eq(remoteRef(origin, "feat/rewrite"), nil)
  t.eq(remoteRef(mirror + "/o/r.git", "feat/rewrite"), nil)
  t.expect(!gh.calls.contains { $0.prefix(3) == ["gh", "pr", "create"] })
  sh(dir, ["config", "--remove-section", "url.\(mirror)/"])
  sh(dir, ["config", "--unset", "remote.origin.pushurl"])
  t.eq(Git.rewrittenURLs(dir, origin).push, origin)

  // GitHub's copy of the branch isn't the checked commit (the push went elsewhere): pushed,
  // but no pull request is opened from it.
  gh = FakeGH()
  gh.headOverride = String(repeating: "e", count: 40)
  t.expect(message(create(gh, plan)).contains("not the commit that was checked"), message(create(gh, plan)))
  t.expect(!gh.calls.contains { $0.prefix(3) == ["gh", "pr", "create"] })
  // And a push address with no GitHub host (a local path here) is refused outright when
  // local stand-ins aren't allowed.
  PullRequestDefaults.acceptsLocalPushes = false
  t.expect(plan.refusal(base: "main")?.contains("isn't an address on github.com") == true, plan.refusal(base: "main") ?? "")
  PullRequestDefaults.acceptsLocalPushes = true

  // A checkout that switched branch since the sheet was shown gets no pull request under
  // the old title.
  sh(dir, ["checkout", "-q", "-b", "feat/switch"])
  commit(dir, "five.txt", "feat: five")
  plan = shown()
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
  // One line longer than what is kept: its end, not an empty log. The newline at its
  // end is the only one there is, so there is no whole line to start on.
  let line = CIFailures.runKeepingTail(
    ["/bin/sh", "-c", "head -c 20000 /dev/zero | tr '\\0' x; echo"], cwd: nil, timeout: 30, keep: 4_000, fetch: nil)
  t.eq(line.stdout.utf8.count, 4_000)
  t.expect(line.stdout.hasSuffix("xxx\n") && line.stdout.hasPrefix("xxx"))
  // Cut inside a character: what is kept starts at the next one.
  let wide = CIFailures.runKeepingTail(
    ["/bin/sh", "-c", "i=0; while [ $i -lt 2000 ]; do printf '\\342\\202\\254'; i=$((i+1)); done"], cwd: nil,
    timeout: 30, keep: 1_000, fetch: nil)
  t.eq(wide.stdout, String(repeating: "\u{20AC}", count: 333))
  let fourBytes = CIFailures.runKeepingTail(
    ["/bin/sh", "-c", "printf '🦭end'"], cwd: nil, timeout: 30, keep: 6, fetch: nil)
  t.eq(fourBytes.stdout, "end")
  let unlimited = CIFailures.runKeepingTail(
    ["/bin/sh", "-c", "printf '🦭end'"], cwd: nil, timeout: 30, keep: .max, fetch: nil)
  t.eq(unlimited.stdout, "🦭end")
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
  t.failure(result(1, "", "unknown flag: --json"), "old gh") { e in
    t.expect(e.message.contains("brew upgrade gh"))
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
