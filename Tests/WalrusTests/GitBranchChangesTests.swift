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
  try git(dir, ["add", "."])
  try git(dir, ["commit", "-q", "-m", "init"])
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
