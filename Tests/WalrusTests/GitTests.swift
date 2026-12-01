import Foundation
@testable import WalrusCore

private func sh(_ cwd: String, _ args: [String]) {
  Shell.run(["git", "-C", cwd] + args)
}

private func makeRepo() -> String {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-git-\(UUID().uuidString)")
  try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
  // Resolve symlinks (/var -> /private/var) so paths compare equal to git's output.
  let dir = base.resolvingSymlinksInPath().path
  sh(dir, ["init", "-q", "-b", "main"])
  sh(dir, ["config", "user.email", "t@example.com"])
  sh(dir, ["config", "user.name", "T"])
  sh(dir, ["config", "commit.gpgsign", "false"])
  return dir
}

private func write(_ dir: String, _ name: String, _ text: String) {
  try? text.write(toFile: dir + "/" + name, atomically: true, encoding: .utf8)
}

func gitParserTests(_ t: T) throws {
  let raw = [
    "# branch.oid abcdef1234567890", "# branch.head feat/x", "# branch.upstream origin/feat/x",
    "# branch.ab +2 -1", "1 .M N... 100644 100644 100644 aaa bbb src/a b.swift",
    "1 MM N... 100644 100644 100644 aaa bbb m.txt",
    "2 R. N... 100644 100644 100644 aaa bbb R100 new.txt", "old.txt", "? untracked file.txt", "",
  ].joined(separator: "\0")
  let st = Git.parseStatus(raw)
  t.eq(st.branch, "feat/x")
  t.eq(st.upstream, "origin/feat/x")
  t.eq(st.ahead, 2)
  t.eq(st.behind, 1)
  t.eq(st.files.count, 5)
  t.eq(st.dirtyCount, 4)
  t.expect(st.files.contains(GitFileChange(path: "src/a b.swift", area: .unstaged, status: "M")))
  t.expect(st.files.contains(GitFileChange(path: "m.txt", area: .staged, status: "M")))
  t.expect(st.files.contains(GitFileChange(path: "m.txt", area: .unstaged, status: "M")))
  t.expect(
    st.files.contains(GitFileChange(path: "new.txt", origPath: "old.txt", area: .staged, status: "R")))
  t.expect(st.files.contains(GitFileChange(path: "untracked file.txt", area: .untracked, status: "?")))

  let detached = Git.parseStatus("# branch.oid 1234567890\0# branch.head (detached)\0")
  t.eq(detached.branch, nil)
  t.eq(detached.displayBranch, "(1234567)")

  let diff = """
    diff --git a/f.txt b/f.txt
    index 1..2 100644
    --- a/f.txt
    +++ b/f.txt
    @@ -1,3 +1,4 @@ func x
     one
    -two
    +TWO
    +extra
     three
    \\ No newline at end of file
    @@ -10 +11 @@
    -a
    +b

    """
  let d = Git.parseDiff(diff)
  t.eq(d.hunks.count, 2)
  t.eq(d.added, 3)
  t.eq(d.removed, 2)
  let rows = d.rows
  t.eq(rows.count, 10)
  t.eq(rows[0].kind, .hunk)
  t.eq(rows[1], DiffLine(kind: .context, text: "one", oldNo: 1, newNo: 1))
  t.eq(rows[2], DiffLine(kind: .del, text: "two", oldNo: 2, newNo: nil))
  t.eq(rows[3], DiffLine(kind: .add, text: "TWO", oldNo: nil, newNo: 2))
  t.eq(rows[5], DiffLine(kind: .context, text: "three", oldNo: 3, newNo: 4))
  t.eq(rows[6].kind, .note)
  t.eq(d.hunks[1].lines[0].oldNo, 10)
  t.eq(d.hunks[1].lines[1].newNo, 11)
  t.expect(Git.parseDiff("Binary files a/x and b/x differ\n").isBinary)
  t.expect(Git.parseDiff("").isEmpty)

  let wt = Git.parseWorktrees(
    """
    worktree /r/repo
    HEAD aaa
    branch refs/heads/main

    worktree /r/repo.worktrees/feat
    HEAD bbb
    branch refs/heads/feat/x
    locked

    worktree /r/det
    HEAD ccc
    detached

    """)
  t.eq(wt.count, 3)
  t.eq(wt[0].branch, "main")
  t.eq(wt[1].branch, "feat/x")
  t.expect(wt[1].isLocked)
  t.expect(wt[2].isDetached)

  let ns = Git.parseNumstat("3\t1\ta.txt\0-\t-\tbin.png\0" + "2\t0\t\0old.txt\0new.txt\0")
  t.eq(ns["a.txt"] ?? [], [3, 1])
  t.eq(ns["bin.png"] ?? [], [0, 0])
  t.eq(ns["new.txt"] ?? [], [2, 0])

  let pr = GitHub.parsePRs(
    """
    [{"number":5,"title":"Old","state":"MERGED","url":"u5","statusCheckRollup":[]},
     {"number":7,"title":"New","state":"OPEN","url":"u7","statusCheckRollup":[
       {"status":"COMPLETED","conclusion":"SUCCESS"},{"state":"PENDING"}]}]
    """)
  t.eq(pr?.number, 7)
  t.eq(pr?.ci, .pending)
  t.eq(GitHub.parsePRs("[]"), nil)
  t.eq(GitHub.parsePRs("garbage"), nil)
}

func gitRepoTests(_ t: T) throws {
  let dir = makeRepo()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  t.expect(Git.isRepo(dir))
  t.expect(!Git.isRepo(FileManager.default.temporaryDirectory.path + "/definitely-not-a-repo-\(UUID().uuidString)"))
  write(dir, "a.txt", "one\ntwo\nthree\n")
  write(dir, "old.txt", "rename me\nline\nline2\nline3\n")
  write(dir, "report[1].txt", "original\n")
  write(dir, "report1.txt", "original\n")
  sh(dir, ["add", "."])
  sh(dir, ["commit", "-q", "-m", "init"])
  t.eq(Git.currentBranch(dir), "main")
  t.eq(Git.changedFiles(dir).count, 0)

  write(dir, "a.txt", "one\nTWO\nthree\nfour\n")
  write(dir, "new file.txt", "x\ny\n")
  sh(dir, ["mv", "old.txt", "renamed.txt"])
  var files = Git.changedFiles(dir)
  t.expect(files.contains(GitFileChange(path: "a.txt", area: .unstaged, status: "M")))
  t.expect(files.contains(GitFileChange(path: "new file.txt", area: .untracked, status: "?")))
  t.expect(files.contains(GitFileChange(path: "renamed.txt", origPath: "old.txt", area: .staged, status: "R")))

  // diffs
  let d = Git.parseDiff(Git.fileDiff(dir, path: "a.txt", staged: false))
  t.eq(d.added, 2)
  t.eq(d.removed, 1)
  let ut = Git.parseDiff(Git.fileDiff(dir, change: GitFileChange(path: "new file.txt", area: .untracked, status: "?")))
  t.eq(ut.added, 2)
  t.eq(ut.removed, 0)
  t.eq(Git.numstat(dir, staged: false)["a.txt"] ?? [], [2, 1])

  // stage / unstage
  t.expect(Git.stage(dir, path: "a.txt").isOK)
  files = Git.changedFiles(dir)
  t.expect(files.contains(GitFileChange(path: "a.txt", area: .staged, status: "M")))
  t.expect(!files.contains(GitFileChange(path: "a.txt", area: .unstaged, status: "M")))
  t.eq(Git.parseDiff(Git.fileDiff(dir, path: "a.txt", staged: true)).added, 2)
  t.expect(Git.unstage(dir, path: "a.txt").isOK)
  t.expect(Git.changedFiles(dir).contains(GitFileChange(path: "a.txt", area: .unstaged, status: "M")))

  // stageAll / unstageAll / commit / branches
  t.expect(Git.stageAll(dir).isOK)
  t.expect(Git.changedFiles(dir).allSatisfy { $0.area == .staged })
  t.expect(Git.unstageAll(dir).isOK)
  t.expect(Git.changedFiles(dir).allSatisfy { $0.area != .staged })
  t.expect(!Git.commit(dir, message: "   ").isOK)
  t.expect(Git.stage(dir, path: "a.txt").isOK)
  t.expect(Git.commit(dir, message: "update a").isOK)
  t.expect(Git.branches(dir).contains("main"))
  // restore a.txt back so subsequent discard test still works
  write(dir, "a.txt", "one\nTWO\nthree\nfour\n")
  // re-create expected baseline for discard test
  sh(dir, ["reset", "--soft", "HEAD~1"])
  sh(dir, ["restore", "--staged", "a.txt"])
  write(dir, "a.txt", "one\nTWO\nthree\nfour\n")

  // discard tracked, then untracked
  t.expect(Git.discard(dir, path: "a.txt", untracked: false).isOK)
  t.eq(try String(contentsOfFile: dir + "/a.txt", encoding: .utf8), "one\ntwo\nthree\n")
  t.expect(Git.discard(dir, path: "new file.txt", untracked: true).isOK)
  t.expect(!FileManager.default.fileExists(atPath: dir + "/new file.txt"))
  t.expect(!Git.discard(dir, path: "../escape", untracked: true).isOK)

  // Diff and discard apply only to the selected filename, even with glob characters.
  write(dir, "report[1].txt", "selected edit\n")
  write(dir, "report1.txt", "sibling edit\n")
  let selectedDiff = Git.fileDiff(dir, path: "report[1].txt", staged: false)
  t.expect(selectedDiff.contains("+selected edit"))
  t.expect(!selectedDiff.contains("+sibling edit"))
  t.expect(Git.discard(dir, path: "report[1].txt", untracked: false).isOK)
  t.eq(try String(contentsOfFile: dir + "/report[1].txt", encoding: .utf8), "original\n")
  t.eq(try String(contentsOfFile: dir + "/report1.txt", encoding: .utf8), "sibling edit\n")

  // worktree round trip
  let root = dir + "-wts"
  defer { try? FileManager.default.removeItem(atPath: root) }
  let added = Git.addWorktree(repo: dir, branch: "feat/wt", root: root)
  guard case .success(let wtPath) = added else { t.fail("addWorktree: \(added)"); return }
  let list = Git.worktrees(dir)
  t.eq(list.count, 2)
  t.expect(list.contains { $0.branch == "feat/wt" })
  t.eq(Git.currentBranch(wtPath), "feat/wt")
  write(wtPath, "dirty.txt", "d")
  sh(wtPath, ["add", "dirty.txt"])
  t.expect(!Git.removeWorktree(repo: dir, path: wtPath).isOK, "dirty worktree needs force")
  t.expect(Git.removeWorktree(repo: dir, path: wtPath, force: true).isOK)
  t.eq(Git.worktrees(dir).count, 1)
}

extension Result {
  fileprivate var isOK: Bool { if case .success = self { return true } else { return false } }
}

func gitActionsTests(_ t: T) throws {
  let dir = makeRepo()
  let remote = dir + "-remote.git"
  let wtRoot = dir + "-wts"
  defer { for p in [dir, remote, wtRoot] { try? FileManager.default.removeItem(atPath: p) } }

  // commit
  write(dir, "a.txt", "one\n")
  t.expect(!Git.commit(dir, message: "  ").isOK)
  t.expect(!Git.commit(dir, message: "nothing staged").isOK)
  t.expect(Git.stageAll(dir).isOK)
  guard case .success(let h) = Git.commit(dir, message: "feat: init\n\nbody") else { t.fail("commit"); return }
  t.expect(!h.isEmpty)
  t.eq(Git.changedFiles(dir).count, 0)
  t.eq(Git.baseBranch(dir), "main")

  // diff for commit message: staged vs all
  write(dir, "a.txt", "one\ntwo\n")
  write(dir, "b.txt", "bee\n")
  var d = Git.diffForCommitMessage(dir)
  t.expect(d.contains("+two") && d.contains("+bee"), "all changes incl untracked")
  sh(dir, ["add", "a.txt"])
  d = Git.diffForCommitMessage(dir)
  t.expect(d.contains("+two") && !d.contains("+bee"), "staged only")
  t.eq(Git.diffForCommitMessage(dir, maxBytes: 20).hasSuffix("[diff truncated]\n"), true)
  _ = Git.stageAll(dir)
  _ = Git.commit(dir, message: "second")

  // push to local bare remote (sets upstream)
  sh(FileManager.default.temporaryDirectory.path, ["init", "-q", "--bare", remote])
  t.expect(!Git.push(dir).isOK, "no remote")
  sh(dir, ["remote", "add", "origin", remote])
  t.eq(Git.currentUpstream(dir), nil)
  t.expect(Git.push(dir).isOK)
  t.eq(Git.currentUpstream(dir), "origin/main")
  write(dir, "c.txt", "c\n")
  _ = Git.stageAll(dir)
  _ = Git.commit(dir, message: "third")
  t.eq(Git.status(dir)?.ahead, 1)
  t.expect(Git.push(dir).isOK)
  t.eq(Git.status(dir)?.ahead, 0)

  // base branch via origin/HEAD
  sh(dir, ["remote", "set-head", "origin", "main"])
  t.eq(Git.baseBranch(dir), "main")

  // worktree merge round trip
  guard case .success(let wt) = Git.addWorktree(repo: dir, branch: "feat/m", root: wtRoot) else {
    t.fail("addWorktree"); return
  }
  t.eq(Git.mainWorktreePath(wt).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }, dir)
  write(wt, "feature.txt", "f\n")
  _ = Git.stageAll(wt)
  t.expect(Git.commit(wt, message: "feat: feature").isOK)
  t.eq(Git.commitsAhead(dir, base: "main", branch: "feat/m"), 1)
  // main checkout dirty -> refuse
  write(dir, "a.txt", "dirty\n")
  t.expect(!Git.mergeIntoBase(mainRepo: dir, branch: "feat/m", base: "main").isOK)
  sh(dir, ["checkout", "--", "a.txt"])
  // main checkout on another branch -> refuse, branch unchanged
  sh(dir, ["checkout", "-q", "-b", "other"])
  let refused = Git.mergeIntoBase(mainRepo: dir, branch: "feat/m", base: "main")
  t.expect(!refused.isOK)
  t.eq(Git.currentBranch(dir), "other")
  sh(dir, ["checkout", "-q", "main"])
  t.expect(Git.mergeIntoBase(mainRepo: dir, branch: "feat/m", base: "main").isOK)
  t.expect(FileManager.default.fileExists(atPath: dir + "/feature.txt"))

  // dirty worktree refuses removal unless forced
  write(wt, "wip.txt", "w")
  t.expect(!Git.removeWorktreeAndBranch(repo: dir, path: wt, branch: "feat/m", force: false).isOK)
  t.expect(FileManager.default.fileExists(atPath: wt))
  try? FileManager.default.removeItem(atPath: wt + "/wip.txt")
  t.expect(Git.removeWorktreeAndBranch(repo: dir, path: wt, branch: "feat/m", force: false).isOK)
  t.expect(!FileManager.default.fileExists(atPath: wt))
  t.expect(!Shell.run(["git", "-C", dir, "rev-parse", "--verify", "--quiet", "refs/heads/feat/m"]).ok)

  // deleting a thread: worktree goes, branch (and its commits) stay
  func branchExists(_ b: String) -> Bool {
    Shell.run(["git", "-C", dir, "rev-parse", "--verify", "--quiet", "refs/heads/\(b)"]).ok
  }
  func show(_ spec: String) -> String { Shell.run(["git", "-C", dir, "show", spec]).stdout }
  // clean worktree: removed, and no walrus-wt-delete branch is made
  guard case .success(let clean) = Git.addWorktree(repo: dir, branch: "feat/clean", root: wtRoot) else {
    t.fail("addWorktree feat/clean"); return
  }
  t.eq(try Git.removeWorktreeKeepingBranch(path: clean).get(), nil as String?)
  t.expect(!FileManager.default.fileExists(atPath: clean))
  t.expect(branchExists("feat/clean"))
  t.expect(!branchExists("walrus-wt-delete-1"))
  // dirty worktree: edits, staged and untracked files go to walrus-wt-delete-1
  guard case .success(let kept) = Git.addWorktree(repo: dir, branch: "feat/keep", root: wtRoot) else {
    t.fail("addWorktree feat/keep"); return
  }
  write(kept, "committed.txt", "c\n")
  _ = Git.stageAll(kept)
  t.expect(Git.commit(kept, message: "keep me").isOK)
  write(kept, "committed.txt", "c2\n")
  write(kept, "staged.txt", "s\n")
  _ = Git.stage(kept, path: "staged.txt")
  write(kept, "untracked.txt", "u\n")
  t.eq(try Git.removeWorktreeKeepingBranch(path: kept).get(), "walrus-wt-delete-1")
  t.expect(!FileManager.default.fileExists(atPath: kept))
  t.eq(Git.commitsAhead(dir, base: "main", branch: "feat/keep"), 1)  // thread branch untouched
  t.eq(show("feat/keep:committed.txt"), "c\n")
  t.eq(Git.commitsAhead(dir, base: "feat/keep", branch: "walrus-wt-delete-1"), 1)
  t.eq(show("walrus-wt-delete-1:committed.txt"), "c2\n")
  t.eq(show("walrus-wt-delete-1:staged.txt"), "s\n")
  t.eq(show("walrus-wt-delete-1:untracked.txt"), "u\n")
  // numbers keep counting up; a detached HEAD works too, since the save makes its own branch
  sh(dir, ["worktree", "add", "-q", "--detach", wtRoot + "/detached", "main"])
  let detached = wtRoot + "/detached"
  write(detached, "loose.txt", "l\n")
  t.eq(try Git.removeWorktreeKeepingBranch(path: detached).get(), "walrus-wt-delete-2")
  t.expect(!FileManager.default.fileExists(atPath: detached))
  t.eq(show("walrus-wt-delete-2:loose.txt"), "l\n")
  // never the main checkout
  t.expect(!Git.removeWorktreeKeepingBranch(path: dir).isOK)
  t.expect(Git.isRepo(dir))

  // agent commands
  t.eq(CommitMessageAI.commands(agent: "claude").first?.prefix(4).joined(separator: " "), "claude -p --model haiku")
  t.eq(CommitMessageAI.commands(agent: "claude").count, 2)
  t.eq(CommitMessageAI.commands(agent: "codex").first?.prefix(2).joined(separator: " "), "codex exec")
  t.eq(CommitMessageAI.commands(agent: "agy").first?.prefix(2).joined(separator: " "), "agy -p")
  t.eq(CommitMessageAI.clean("```\nfeat: x\n\nbody\n```\n"), "feat: x\n\nbody")
  // stdin plumbing through a stand-in "agent"
  let r = Shell.runWithInput("/bin/cat", [], input: "hello diff", cwd: nil, timeout: 5)
  t.eq(r.stdout, "hello diff")
}

func subagentWorktreeGitTests(_ t: T) throws {
  let fm = FileManager.default

  // 1. Non-repo worktree requests fail and leave NO directories behind.
  do {
    let nonRepo = fm.temporaryDirectory.appendingPathComponent("walrus-nonrepo-\(UUID().uuidString)")
      .resolvingSymlinksInPath().path
    try fm.createDirectory(atPath: nonRepo, withIntermediateDirectories: true)
    let customRoot = nonRepo + "-custom-wts"
    defer {
      try? fm.removeItem(atPath: nonRepo)
      try? fm.removeItem(atPath: nonRepo + ".worktrees")
      try? fm.removeItem(atPath: customRoot)
    }

    t.expect(!Git.addWorktree(repo: nonRepo, branch: "subagent/test", root: "sibling").isOK)
    t.expect(!fm.fileExists(atPath: nonRepo + ".worktrees"), "addWorktree left .worktrees dir")

    let resSibling = Git.createSubagentWorktree(
      parentCWD: nonRepo, branch: "subagent/test", root: "sibling")
    t.expect(!resSibling.isOK)
    t.expect(!fm.fileExists(atPath: nonRepo + ".worktrees"), "createSubagentWorktree left .worktrees")

    let resCustom = Git.createSubagentWorktree(
      parentCWD: nonRepo, branch: "subagent/test", root: customRoot)
    t.expect(!resCustom.isOK)
    t.expect(!fm.fileExists(atPath: customRoot), "createSubagentWorktree left custom root")
  }

  // 2. Real repo: divergent linked worktree start point, subdir cwd mapping, base/changes, inspect/merge.
  let mainDir = makeRepo()
  let wtRoot = mainDir + "-wts"
  defer {
    for p in [mainDir, mainDir + ".worktrees", wtRoot] {
      try? fm.removeItem(atPath: p)
    }
  }

  write(mainDir, ".gitignore", "ignored.log\n")
  write(mainDir, "root.txt", "main-v1\n")
  try fm.createDirectory(atPath: mainDir + "/packages/app", withIntermediateDirectories: true)
  write(mainDir, "packages/app/app.txt", "app-v1\n")
  sh(mainDir, ["add", "."])
  sh(mainDir, ["commit", "-q", "-m", "initial commit"])
  let mainHead1 = Git.resolveCommit(mainDir, ref: "HEAD")!

  // Create a linked parent worktree on a divergent branch with its own commit and new subdir.
  guard case .success(let parentWT) = Git.addWorktree(repo: mainDir, branch: "feat/parent", root: wtRoot)
  else {
    t.fail("addWorktree feat/parent"); return
  }
  write(parentWT, "parent-only.txt", "from parent commit\n")
  try fm.createDirectory(atPath: parentWT + "/packages/newsub", withIntermediateDirectories: true)
  write(parentWT, "packages/newsub/file.txt", "nested\n")
  sh(parentWT, ["add", "."])
  sh(parentWT, ["commit", "-q", "-m", "parent divergent commit"])
  let parentHead = Git.resolveCommit(parentWT, ref: "HEAD")!
  t.expect(parentHead != mainHead1)

  // Advance main so main HEAD != parent HEAD.
  write(mainDir, "main-only.txt", "only on main\n")
  sh(mainDir, ["add", "."])
  sh(mainDir, ["commit", "-q", "-m", "main divergent commit"])

  // 2a. Nested spawn from linked worktree subdir gets parent's commit (not main's!) and matching subdir cwd.
  let nestedSubdir = parentWT + "/packages/newsub"
  guard
    case .success(let childA) = Git.createSubagentWorktree(
      parentCWD: nestedSubdir, branch: "subagent/child-a", root: wtRoot)
  else {
    t.fail("createSubagentWorktree child-a"); return
  }
  t.eq(childA.baseSHA, parentHead)
  t.eq(childA.baselineSHA, parentHead)
  t.eq(childA.changesCarried, false)
  t.eq(Git.canonicalPath(childA.cwd), Git.canonicalPath(childA.worktreePath + "/packages/newsub"))
  t.expect(fm.fileExists(atPath: childA.worktreePath + "/parent-only.txt"))
  t.expect(!fm.fileExists(atPath: childA.worktreePath + "/main-only.txt"))

  // 2b. Explicit `base` predating the subdir falls back to worktree root instead of non-existent path.
  guard
    case .success(let childOldBase) = Git.createSubagentWorktree(
      parentCWD: nestedSubdir, branch: "subagent/old-base", root: wtRoot, base: mainHead1)
  else {
    t.fail("createSubagentWorktree old-base"); return
  }
  t.eq(childOldBase.baseSHA, mainHead1)
  t.eq(Git.canonicalPath(childOldBase.cwd), Git.canonicalPath(childOldBase.worktreePath))
  t.expect(!fm.fileExists(atPath: childOldBase.worktreePath + "/parent-only.txt"))

  // 2c. changes: "tracked" vs "all" carry edits without modifying parent index or working files.
  write(parentWT, "parent-only.txt", "from parent commit + dirty edit\n")
  write(parentWT, "staged-new.txt", "staged content\n")
  sh(parentWT, ["add", "staged-new.txt"])
  write(parentWT, "untracked.txt", "untracked content\n")
  write(parentWT, "ignored.log", "should never be carried\n")
  let parentStatusBefore = Git.statusRaw(parentWT)

  guard
    case .success(let childTracked) = Git.createSubagentWorktree(
      parentCWD: parentWT + "/packages/app", branch: "subagent/tracked", root: wtRoot,
      changes: .tracked)
  else {
    t.fail("createSubagentWorktree tracked"); return
  }
  t.eq(Git.statusRaw(parentWT), parentStatusBefore)
  t.eq(childTracked.baseSHA, parentHead)
  t.expect(childTracked.baselineSHA != parentHead)
  t.eq(childTracked.changesCarried, true)
  t.eq(Git.changedFiles(childTracked.worktreePath).count, 0)
  t.eq(
    try String(contentsOfFile: childTracked.worktreePath + "/parent-only.txt", encoding: .utf8),
    "from parent commit + dirty edit\n")
  t.eq(
    try String(contentsOfFile: childTracked.worktreePath + "/staged-new.txt", encoding: .utf8),
    "staged content\n")
  t.expect(!fm.fileExists(atPath: childTracked.worktreePath + "/untracked.txt"))
  t.expect(!fm.fileExists(atPath: childTracked.worktreePath + "/ignored.log"))

  guard
    case .success(let childAll) = Git.createSubagentWorktree(
      parentCWD: parentWT, branch: "subagent/all", root: wtRoot, changes: .all)
  else {
    t.fail("createSubagentWorktree all"); return
  }
  t.eq(Git.statusRaw(parentWT), parentStatusBefore)
  t.eq(childAll.changesCarried, true)
  t.eq(Git.changedFiles(childAll.worktreePath).count, 0)
  t.eq(
    try String(contentsOfFile: childAll.worktreePath + "/untracked.txt", encoding: .utf8),
    "untracked content\n")
  t.expect(!fm.fileExists(atPath: childAll.worktreePath + "/ignored.log"), "ignored excluded")

  // Explicit `base` where parent's dirty file doesn't exist fails cleanly and rolls back branch/worktree.
  let unapplicable = Git.createSubagentWorktree(
    parentCWD: parentWT, branch: "subagent/base-conflict-rollback", root: wtRoot,
    base: mainHead1, changes: .tracked)
  t.expect(!unapplicable.isOK)
  t.expect(
    !Shell.run([
      "git", "-C", mainDir, "rev-parse", "--verify", "--quiet",
      "refs/heads/subagent/base-conflict-rollback",
    ]).ok, "rolled back branch on apply failure")

  // Explicit `base` different from parent HEAD + applicable `changes: .tracked` applies patch onto base cleanly.
  sh(parentWT, ["checkout", "--", "parent-only.txt"])
  write(parentWT, "root.txt", "main-v1\nparent-dirty-on-root\n")
  guard
    case .success(let childBasePlusChanges) = Git.createSubagentWorktree(
      parentCWD: parentWT, branch: "subagent/base-plus-changes", root: wtRoot,
      base: mainHead1, changes: .tracked)
  else {
    t.fail("createSubagentWorktree base-plus-changes"); return
  }
  t.eq(childBasePlusChanges.baseSHA, mainHead1)
  t.expect(childBasePlusChanges.baselineSHA != mainHead1)
  t.eq(childBasePlusChanges.changesCarried, true)
  t.eq(Git.changedFiles(childBasePlusChanges.worktreePath).count, 0)
  t.eq(
    try String(contentsOfFile: childBasePlusChanges.worktreePath + "/root.txt", encoding: .utf8),
    "main-v1\nparent-dirty-on-root\n")
  t.expect(!fm.fileExists(atPath: childBasePlusChanges.worktreePath + "/untracked.txt"))

  // Child makes its own commit + an uncommitted edit; inspect shows ONLY child's contribution.
  write(childAll.worktreePath, "child-work.txt", "child committed\n")
  sh(childAll.worktreePath, ["add", "child-work.txt"])
  sh(childAll.worktreePath, ["commit", "-q", "-m", "child feature"])
  write(childAll.worktreePath, "wip-note.txt", "uncommitted\n")

  guard
    case .success(let insp) = Git.inspectWorktree(
      worktreePath: childAll.worktreePath, branch: childAll.branch,
      baseSHA: childAll.baseSHA, baselineSHA: childAll.baselineSHA, parentCWD: parentWT)
  else {
    t.fail("inspectWorktree"); return
  }
  t.eq(insp.commits.count, 1)
  t.eq(insp.commits[0].subject, "child feature")
  t.eq(insp.changedFiles.map(\.path), ["child-work.txt"])
  t.eq(insp.isDirty, true)
  t.expect(insp.uncommitted.contains { $0.path == "wip-note.txt" && $0.area == .untracked })

  // Clean up parentWT dirty edits so we can test merge into parent's linked worktree.
  sh(parentWT, ["reset", "--hard", "-q", parentHead])
  try? fm.removeItem(atPath: parentWT + "/staged-new.txt")
  try? fm.removeItem(atPath: parentWT + "/untracked.txt")
  try? fm.removeItem(atPath: parentWT + "/ignored.log")

  // changes: .all on a clean parent creates no extra baseline commit.
  guard
    case .success(let childCleanAll) = Git.createSubagentWorktree(
      parentCWD: parentWT, branch: "subagent/clean-all", root: wtRoot, changes: .all)
  else {
    t.fail("createSubagentWorktree clean-all"); return
  }
  t.eq(childCleanAll.baselineSHA, parentHead)
  t.eq(childCleanAll.changesCarried, false)

  // 2d. Merge into parent's linked worktree (not main!).
  write(childA.worktreePath, "child-a.txt", "merged from child-a\n")
  // Dirty child refuses merge and tells caller to use send_to_agent.
  let dirtyChildMerge = Git.mergeWorktreeBranch(
    intoParentCWD: parentWT, branch: childA.branch,
    childWorktreePath: childA.worktreePath, subagentID: "sub-123")
  if case .failure(let e) = dirtyChildMerge {
    t.expect(e.message.contains("send_to_agent"), e.message)
  } else {
    t.fail("expected dirty child refusal")
  }
  sh(childA.worktreePath, ["add", "child-a.txt"])
  sh(childA.worktreePath, ["commit", "-q", "-m", "add child-a"])

  // Dirty parent refuses merge.
  write(parentWT, "parent-dirty.txt", "wip\n")
  t.expect(
    !Git.mergeWorktreeBranch(
      intoParentCWD: parentWT, branch: childA.branch,
      childWorktreePath: childA.worktreePath, subagentID: "sub-123"
    ).isOK)
  try? fm.removeItem(atPath: parentWT + "/parent-dirty.txt")

  // Clean merge lands in parentWT (feat/parent), leaving main untouched!
  let mainBefore = Git.resolveCommit(mainDir, ref: "HEAD")
  guard
    case .success(.merged(let mergedParentPath, let parentBranch, let childBranch, _, let commits, _)) =
      Git.mergeWorktreeBranch(
        intoParentCWD: nestedSubdir, branch: childA.branch,
        childWorktreePath: childA.worktreePath, subagentID: "sub-123")
  else {
    t.fail("expected merge success"); return
  }
  t.eq(Git.canonicalPath(mergedParentPath), Git.canonicalPath(parentWT))
  t.eq(parentBranch, "feat/parent")
  t.eq(childBranch, "subagent/child-a")
  t.eq(commits, 1)
  t.expect(fm.fileExists(atPath: parentWT + "/child-a.txt"))
  t.expect(!fm.fileExists(atPath: mainDir + "/child-a.txt"), "main checkout must stay untouched")
  t.eq(Git.resolveCommit(mainDir, ref: "HEAD"), mainBefore)

  // Re-merging reports already up to date.
  if case .success(.alreadyUpToDate) = Git.mergeWorktreeBranch(
    intoParentCWD: parentWT, branch: childA.branch,
    childWorktreePath: childA.worktreePath, subagentID: "sub-123")
  {
    // ok
  } else {
    t.fail("expected alreadyUpToDate")
  }

  // Conflict: edit same line in parentWT and childCleanAll -> reports conflict & aborts cleanly.
  write(parentWT, "root.txt", "parent-conflict-edit\n")
  sh(parentWT, ["add", "root.txt"])
  sh(parentWT, ["commit", "-q", "-m", "parent edit root"])
  write(childCleanAll.worktreePath, "root.txt", "child-conflict-edit\n")
  sh(childCleanAll.worktreePath, ["add", "root.txt"])
  sh(childCleanAll.worktreePath, ["commit", "-q", "-m", "child edit root"])

  if case .success(.conflict(_, _, _, let conflictedFiles, _, let aborted)) =
    Git.mergeWorktreeBranch(
      intoParentCWD: parentWT, branch: childCleanAll.branch,
      childWorktreePath: childCleanAll.worktreePath, subagentID: "sub-conflict")
  {
    t.eq(conflictedFiles, ["root.txt"])
    t.eq(aborted, true)
    t.eq(Git.changedFiles(parentWT).count, 0)
  } else {
    t.fail("expected conflict outcome")
  }

  // 3. ThreadWorktreeCleanup: archived descendants, removeWorktree:false, ownership sharing, branch-keeping.
  do {
    let projectID = UUID()
    let parentThread = ThreadInfo(
      projectID: projectID, agent: "claude", title: "Parent", cwd: parentWT,
      branch: "feat/parent", isWorktree: true, worktreePath: parentWT)
    let childThread = ThreadInfo(
      projectID: projectID, agent: "agy", title: "Child", cwd: childA.cwd,
      branch: childA.branch, isWorktree: true, worktreePath: childA.worktreePath,
      parentThreadID: parentThread.id, subagentDepth: 1)
    var archivedGrandchild = ThreadInfo(
      projectID: projectID, agent: "codex", title: "Archived Grandchild",
      cwd: childAll.worktreePath, branch: childAll.branch, isWorktree: true,
      worktreePath: childAll.worktreePath, parentThreadID: childThread.id, subagentDepth: 2)
    archivedGrandchild.archived = true
    let sharedSubdirThread = ThreadInfo(
      projectID: projectID, agent: "claude", title: "Survivor in Child Subdir",
      cwd: childA.worktreePath + "/packages/app", branch: childA.branch, isWorktree: false)

    let all = [parentThread, childThread, archivedGrandchild, sharedSubdirThread]
    let subtree = ThreadWorktreeCleanup.deletionSubtree(root: parentThread, allThreads: all)
    t.eq(subtree.map(\.id), [archivedGrandchild.id, childThread.id, parentThread.id])

    // removeWorktree: false (e.g. removeProject) leaves ALL worktrees untouched.
    t.eq(
      ThreadWorktreeCleanup.worktreesToRemove(
        deleting: subtree, allThreads: all, removeWorktree: false
      ).count, 0)

    // With sharedSubdirThread surviving, childA's worktree is protected, while parent & archivedGrandchild are eligible.
    let targets = ThreadWorktreeCleanup.worktreesToRemove(
      deleting: subtree, allThreads: all, removeWorktree: true)
    t.eq(targets.map(\.thread.id), [archivedGrandchild.id, parentThread.id])
    t.eq(targets.map(\.worktreePath), [childAll.worktreePath, parentWT])

    // Removing the dirty archivedGrandchild worktree saves uncommitted edits and keeps its branch!
    let savedBranch = try Git.removeWorktreeKeepingBranch(path: childAll.worktreePath).get()
    t.expect(savedBranch?.hasPrefix("walrus-wt-delete-") == true)
    t.expect(!fm.fileExists(atPath: childAll.worktreePath))
    t.expect(
      Shell.run(["git", "-C", mainDir, "rev-parse", "--verify", "--quiet", "refs/heads/\(childAll.branch)"])
        .ok, "subagent branch kept after deletion")

    // Removing clean merged childA worktree keeps its branch too (no branch -d).
    let cleanSaved = try Git.removeWorktreeKeepingBranch(path: childA.worktreePath).get()
    t.eq(cleanSaved, nil as String?)
    t.expect(!fm.fileExists(atPath: childA.worktreePath))
    t.expect(
      Shell.run(["git", "-C", mainDir, "rev-parse", "--verify", "--quiet", "refs/heads/\(childA.branch)"])
        .ok, "merged subagent branch still kept")
  }

  // 4. Legacy ThreadInfo JSON without new worktree fields still decodes cleanly.
  do {
    let legacy =
      #"{"id":"6B1C1F43-7A55-4A8E-9C55-2B1E8E0F5A11","projectID":"6B1C1F43-7A55-4A8E-9C55-2B1E8E0F5A12","agent":"claude","title":"legacy","cwd":"/tmp/wt","branch":"feat/x","isWorktree":true,"created":0,"updated":0,"archived":false}"#
    let decoded = try JSONDecoder().decode(ThreadInfo.self, from: Data(legacy.utf8))
    t.eq(decoded.isWorktree, true)
    t.eq(decoded.worktreePath, nil)
    t.eq(decoded.worktreeBaseSHA, nil)
    t.eq(decoded.worktreeBaselineSHA, nil)
    t.eq(decoded.effectiveWorktreePath, "/tmp/wt")
  }
}
