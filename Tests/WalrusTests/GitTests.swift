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
