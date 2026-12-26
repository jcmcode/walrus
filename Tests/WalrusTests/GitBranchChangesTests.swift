import Foundation
import WalrusCore

private func sha(_ dir: String, _ rev: String) throws -> String {
  try git(dir, ["rev-parse", rev]).trimmingCharacters(in: .whitespacesAndNewlines)
}

func gitBranchChangesTests(_ t: T) throws {
  let dir = makeRepo()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  write(dir, "a.txt", "one\ntwo\nthree\n")
  write(dir, "b.txt", "rename me\nline\nline2\nline3\n")
  try gitCommit(dir, "init")
  let main = try sha(dir, "HEAD")

  t.eq(Git.branchBase(dir), nil)  // on the base branch there is nothing to review
  try git(dir, ["checkout", "-q", "-b", "feat"])
  t.eq(Git.branchBase(dir), nil)  // no commits since the base
  write(dir, "a.txt", "one\ntwo\nthree\n")
  write(dir, "wip.txt", "x\n")
  t.eq(Git.branchBase(dir), nil)  // uncommitted work alone belongs to the working tree view
  try FileManager.default.removeItem(atPath: dir + "/wip.txt")

  write(dir, "a.txt", "one\nTWO\nthree\n")
  try git(dir, ["commit", "-q", "-am", "edit a"])
  let first = try sha(dir, "HEAD")
  try git(dir, ["mv", "b.txt", "c.txt"])
  try git(dir, ["commit", "-q", "-m", "rename b"])
  // Committed, staged, unstaged and untracked work all belong to the review.
  write(dir, "a.txt", "one\nTWO\nthree\nfour\n")
  write(dir, "staged.txt", "s\n")
  try git(dir, ["add", "staged.txt"])
  write(dir, "new file.txt", "x\ny\n")

  let base = Git.branchBase(dir)
  t.eq(base, BranchBase(sha: main, label: "main"))
  guard let changes = Git.branchChanges(cwd: dir, base: main) else { t.fail("branchChanges"); return }
  t.eq(
    changes.files.map { "\($0.status) \($0.path)" },
    ["M a.txt", "R c.txt", "A staged.txt", "? new file.txt"])
  let renamed = changes.files.first { $0.path == "c.txt" }
  t.eq(renamed?.origPath, "b.txt")
  t.eq(changes.files.last?.area, .untracked)
  t.eq(changes.stats["unstaged:a.txt"], [2, 1])
  t.eq(changes.stats["unstaged:c.txt"], [0, 0])
  t.eq(Set(changes.files.map(\.id)).count, changes.files.count)  // ids are unique for the list

  // A subdirectory cwd still lists root-relative paths.
  try FileManager.default.createDirectory(atPath: dir + "/sub", withIntermediateDirectories: true)
  t.eq(Git.branchChanges(cwd: dir + "/sub", base: main)?.files.count, 4)

  var d = Git.fileDiff(dir, change: changes.files[0], base: main)
  t.expect(d.contains("-two") && d.contains("+TWO") && d.contains("+four"), "commit and working tree together")
  d = Git.fileDiff(dir, change: renamed!, base: main)
  t.expect(d.contains("rename from b.txt") && d.contains("rename to c.txt"), "rename diff")
  d = Git.fileDiff(dir, change: changes.files[3], base: main)
  t.expect(d.contains("+x") && d.contains("+y"), "untracked file shown as added")
  t.eq(Git.fileDiff(dir, change: changes.files[0], base: "--output=/tmp/x"), "")
  t.eq(Git.branchChanges(cwd: dir, base: "0000000000000000000000000000000000000000"), nil)

  // A branch about to be cut starts at HEAD; one that exists already has no single start.
  t.eq(Git.newBranchStart(repo: dir, branch: "child"), try sha(dir, "HEAD"))
  t.eq(Git.newBranchStart(repo: dir, branch: "feat"), nil)
  t.eq(Git.newBranchStart(repo: dir, branch: "main"), nil)
  t.eq(Git.newBranchStart(repo: dir + "/definitely-missing", branch: "child"), nil)
  // The worktree for a new thread is cut AT the commit that is recorded, so the two can't
  // differ; an existing branch is checked out as it is and has no recorded start.
  let wtRoot = dir + "-wts"
  defer { try? FileManager.default.removeItem(atPath: wtRoot) }
  let here = try sha(dir, "HEAD")
  if case .success(let made) = Git.addWorktreeRecordingStart(repo: dir, branch: "child", root: wtRoot) {
    t.eq(made.start, here)
    t.eq(try sha(made.path, "HEAD"), here)
    t.eq(Git.currentBranch(made.path), "child")
    t.eq(Git.branchBase(made.path, pinned: made.start), nil)  // nothing of its own yet
  } else {
    t.fail("addWorktreeRecordingStart: new branch")
  }
  try git(dir, ["branch", "-q", "older", first])
  if case .success(let made) = Git.addWorktreeRecordingStart(repo: dir, branch: "older", root: wtRoot) {
    t.eq(made.start, nil)
    t.eq(try sha(made.path, "HEAD"), first)
  } else {
    t.fail("addWorktreeRecordingStart: existing branch")
  }
  if case .success = Git.addWorktreeRecordingStart(repo: dir, branch: "child", root: wtRoot) {
    t.fail("a branch checked out elsewhere was handed out again")
  }

  // A recorded worktree base wins while it is an ancestor of HEAD.
  t.eq(Git.branchBase(dir, pinned: first), BranchBase(sha: first, label: String(first.prefix(7))))
  t.eq(
    Git.branchChanges(cwd: dir, base: first)?.files.map(\.path),
    ["a.txt", "c.txt", "staged.txt", "new file.txt"])
  t.eq(Git.fileDiff(dir, change: changes.files[0], base: first).contains("+TWO"), false)
  let head = try sha(dir, "HEAD")
  t.eq(Git.branchBase(dir, pinned: head), nil)  // pinned at HEAD: nothing committed
  t.eq(Git.branchBase(dir, pinned: "--help")?.sha, main)  // a garbled base falls back
  t.eq(Git.branchBase(dir, pinned: "feat")?.sha, main)  // only SHAs are accepted as a pinned base
  // After a rebase the recorded base is no longer an ancestor.
  let side = try git(dir, ["commit-tree", "-p", main, "-m", "unrelated", "\(main)^{tree}"])
    .trimmingCharacters(in: .whitespacesAndNewlines)
  t.eq(Git.branchBase(dir, pinned: side)?.sha, main)

  // A stale local base branch: the origin copy already has the first commit.
  try git(dir, ["update-ref", "refs/remotes/origin/main", first])
  t.eq(Git.branchBase(dir), BranchBase(sha: first, label: "main"))
  try git(dir, ["update-ref", "-d", "refs/remotes/origin/main"])

  // Detached HEAD still has a base; a repo without main/master has none.
  try git(dir, ["stash", "-q", "-u"])
  try git(dir, ["checkout", "-q", "--detach"])
  t.eq(Git.branchBase(dir)?.sha, main)
  try git(dir, ["checkout", "-q", "feat"])
  try git(dir, ["branch", "-q", "-m", "main", "trunk"])
  t.eq(Git.branchBase(dir), nil)
  t.eq(Git.branchBase(dir + "/definitely-missing"), nil)

  // Viewed marks key by row identity (status + path + origPath), isolate D vs ? and renames, and
  // ignore keys omitted from unchangedKeys so an in-flight poll never clears a newer mark.
  let f1 = GitFileChange(path: "one.txt", area: .unstaged, status: "M")
  let f2 = GitFileChange(path: "two.txt", area: .unstaged, status: "M")
  let f3 = GitFileChange(path: "three.txt", area: .untracked, status: "?")
  let delRow = GitFileChange(path: "same.txt", area: .unstaged, status: "D")
  let untrackedRow = GitFileChange(path: "same.txt", area: .untracked, status: "?")
  let renA = GitFileChange(path: "c.txt", origPath: "a.txt", area: .unstaged, status: "R")
  let renB = GitFileChange(path: "c.txt", origPath: "b.txt", area: .unstaged, status: "R")
  t.expect(BranchReviewMarks.key(for: delRow) != BranchReviewMarks.key(for: untrackedRow))
  t.expect(BranchReviewMarks.key(for: renA) != BranchReviewMarks.key(for: renB))
  var marks = BranchReviewMarks()
  let k1 = BranchReviewMarks.key(for: f1), k2 = BranchReviewMarks.key(for: f2), k3 = BranchReviewMarks.key(for: f3)
  t.eq(marks.viewedCount(in: [f1, f2, f3]), 0)
  marks.setViewed(f1, digest: "b:1:10:1:2:3")
  t.expect(marks.isViewed(f1))
  t.eq(marks.viewedCount(in: [f1, f2, f3]), 1)
  t.eq(marks.nextUnviewed(after: f1.id, in: [f1, f2, f3])?.id, f2.id)
  // Marking f2 while a poll checking only f1 is in flight preserves f2.
  marks.setViewed(f2, digest: "b:1:11:1:2:4")
  marks.reconcile(checked: [k1: "b:1:10:1:9:3"], validKeys: [k1, k2, k3], unchangedKeys: [k1])
  t.expect(!marks.isViewed(f1), "changed stamp clears f1")
  t.expect(marks.isViewed(f2), "in-flight poll must not clear newer mark on f2")
  marks.setViewed(f3, digest: "b:1:12:1:2:5")
  t.eq(marks.nextUnviewed(after: f3.id, in: [f1, f2, f3])?.id, f1.id)
  marks.setViewed(f1, digest: "b:1:10:1:9:3")
  t.eq(marks.nextUnviewed(after: f1.id, in: [f1, f2, f3]), nil)
  // Reconciling a deleted + untracked pair keeps each independent.
  marks.setViewed(delRow, digest: "b:0")
  marks.setViewed(untrackedRow, digest: "b:1:5:1:2:9")
  t.expect(marks.isViewed(delRow) && marks.isViewed(untrackedRow))
  let kU = BranchReviewMarks.key(for: untrackedRow)
  marks.reconcile(checked: [kU: "b:1:6:1:2:9"], validKeys: [BranchReviewMarks.key(for: delRow), kU], unchangedKeys: [kU])
  t.expect(marks.isViewed(delRow), "editing untracked row keeps deleted row mark")
  t.expect(!marks.isViewed(untrackedRow), "editing untracked row clears untracked mark")
  _ = k3

  // Real repo: lstat digest, rollbackNewWorktree, and explicit startRef.
  let r2 = makeRepo()
  let wt2 = r2 + "-wts"
  defer {
    try? FileManager.default.removeItem(atPath: r2)
    try? FileManager.default.removeItem(atPath: wt2)
  }
  write(r2, "x.txt", "alpha\n")
  try gitCommit(r2, "base")
  let baseCommit = try sha(r2, "HEAD")
  try git(r2, ["checkout", "-q", "-b", "alt"])
  write(r2, "x.txt", "bravo\n")
  try git(r2, ["commit", "-q", "-am", "alt edit"])
  let altCommit = try sha(r2, "HEAD")
  try git(r2, ["update-ref", "refs/remotes/origin/main", baseCommit])
  let choices = Git.baseBranchChoices(r2)
  t.expect(choices.contains("main") && choices.contains("alt"))
  // Explicit startRef pins to the chosen commit rather than HEAD.
  if case .success(let made) = Git.addWorktreeRecordingStart(
    repo: r2, branch: "from-main", root: wt2, startRef: "main")
  {
    t.eq(made.start, baseCommit)
    t.eq(try sha(made.path, "HEAD"), baseCommit)
  } else {
    t.fail("addWorktreeRecordingStart with explicit startRef failed")
  }
  // Rollback removes a newly created branch cut from a non-HEAD commit (altCommit is unmerged into main).
  try git(r2, ["checkout", "-q", "main"])
  if case .success(let made) = Git.addWorktreeRecordingStart(
    repo: r2, branch: "rollback-new", root: wt2, startRef: "alt")
  {
    t.eq(made.start, altCommit)
    let rb = Git.rollbackNewWorktree(
      repo: r2, path: made.path, branch: "rollback-new", start: made.start, freshToken: made.freshToken)
    t.expect(rb.isOK, "rollback of unmerged new branch succeeds")
    t.eq(Git.branches(r2).contains("rollback-new"), false)
    t.eq(FileManager.default.fileExists(atPath: made.path), false)
  } else {
    t.fail("addWorktreeRecordingStart for rollback-new failed")
  }
  // Rollback keeps a newly created branch if it moved past its start commit.
  if case .success(let made) = Git.addWorktreeRecordingStart(
    repo: r2, branch: "rollback-moved", root: wt2, startRef: "alt")
  {
    write(made.path, "extra.txt", "keep\n")
    try git(made.path, ["add", "."])
    try git(made.path, ["commit", "-qm", "move branch"])
    let rb = Git.rollbackNewWorktree(
      repo: r2, path: made.path, branch: "rollback-moved", start: made.start, freshToken: made.freshToken)
    t.expect(!rb.isOK, "rollback refuses moved branch")
    t.expect(Git.branches(r2).contains("rollback-moved"), "moved branch kept")
  } else {
    t.fail("addWorktreeRecordingStart for rollback-moved failed")
  }
  // Rollback leaves a pre-existing branch alone when start is nil.
  try git(r2, ["branch", "-q", "existing-keep", altCommit])
  if case .success(let made) = Git.addWorktreeRecordingStart(repo: r2, branch: "existing-keep", root: wt2) {
    t.eq(made.start, nil)
    let rb = Git.rollbackNewWorktree(
      repo: r2, path: made.path, branch: "existing-keep", start: made.start, freshToken: made.freshToken)
    t.expect(rb.isOK, "rollback removes clean checkout of existing branch")
    t.expect(Git.branches(r2).contains("existing-keep"), "pre-existing branch kept")
    t.eq(FileManager.default.fileExists(atPath: made.path), false)
  } else {
    t.fail("addWorktreeRecordingStart for existing-keep failed")
  }
  // Refusals for bad/missing/option-like startRef and existing branch.
  if case .success = Git.addWorktreeRecordingStart(repo: r2, branch: "bad1", root: wt2, startRef: "-b") {
    t.fail("option-like startRef should fail")
  }
  if case .success = Git.addWorktreeRecordingStart(repo: r2, branch: "bad2", root: wt2, startRef: "does-not-exist") {
    t.fail("missing startRef should fail")
  }
  if case .success = Git.addWorktreeRecordingStart(repo: r2, branch: "alt", root: wt2, startRef: "main") {
    t.fail("existing branch with explicit startRef should fail")
  }
  // lstat stamp catches same-second content change and stays unchanged across staging/committing.
  try git(r2, ["checkout", "-q", "alt"])
  write(r2, "x.txt", "delta\n")
  let sBefore = Git.branchReviewDigest(root: r2, path: "x.txt", base: baseCommit)
  try git(r2, ["add", "x.txt"])
  t.eq(Git.branchReviewDigest(root: r2, path: "x.txt", base: baseCommit), sBefore)
  try git(r2, ["commit", "-q", "-m", "commit delta"])
  t.eq(Git.branchReviewDigest(root: r2, path: "x.txt", base: baseCommit), sBefore)
  write(r2, "x.txt", "delta2\n")
  let sAfter = Git.branchReviewDigest(root: r2, path: "x.txt", base: baseCommit)
  t.expect(sBefore != sAfter, "edit changes lstat stamp")
  t.expect(Git.branchReviewDigest(root: r2, path: "missing-file.txt", base: baseCommit) == "\(baseCommit):0")
  t.expect(altCommit != baseCommit)
}

/// `git diff --raw --numstat -z -M` is one pass for what `--name-status` and `--numstat` gave.
func gitRawNumstatTests(_ t: T) throws {
  let raw =
    ":100644 000000 d68dd40 0000000 D\0a.txt\0"
    + ":100644 100644 45b983b 65ef226 M\0m.txt\0"
    + ":100644 100644 a470291 ea8bf77 R080\0old.txt\0new name.txt\0"
    + ":100644 100644 a470291 ea8bf77 C075\0src.txt\0copy.txt\0"
    + ":000000 100644 0000000 ea8bf77 A\0:colon.txt\0"
    + "0\t4\ta.txt\0" + "1\t0\tm.txt\0" + "1\t0\t\0old.txt\0new name.txt\0"
    + "-\t-\t:colon.txt\0"
  let p = Git.parseRawNumstatZ(raw)
  t.eq(p.files, [
    WorktreeChangedFile(status: "D", path: "a.txt"),
    WorktreeChangedFile(status: "M", path: "m.txt"),
    WorktreeChangedFile(status: "R", path: "new name.txt", origPath: "old.txt"),
    WorktreeChangedFile(status: "C", path: "copy.txt", origPath: "src.txt"),
    WorktreeChangedFile(status: "A", path: ":colon.txt"),
  ])
  t.eq(p.stats["a.txt"] ?? [], [0, 4])
  t.eq(p.stats["m.txt"] ?? [], [1, 0])
  t.eq(p.stats["new name.txt"] ?? [], [1, 0])
  t.eq(p.stats[":colon.txt"] ?? [], [0, 0])
  t.eq(p.stats["old.txt"], nil)
  t.eq(Git.parseRawNumstatZ("").files, [])
  t.eq(Git.parseRawNumstatZ(":100644 100644 a b R100\0only-one").files, [])
  // Bounded capture stops the program instead of buffering all of its output.
  let big = Shell.runBounded(["/usr/bin/yes"], timeout: 10, maxStdoutBytes: 1000)
  t.expect(big.truncated, "yes was cut")
  t.eq(big.stdout.utf8.count, 1000)
  let small = Shell.runBounded(["/bin/echo", "hi"], timeout: 10, maxStdoutBytes: 1000)
  t.expect(!small.truncated && small.ok, "small output kept whole")
  t.eq(small.stdout, "hi\n")
}
