import Foundation
import WalrusCore

// Shared by every suite that builds a throwaway repository.

func sh(_ cwd: String, _ args: [String]) {
  Shell.run(["git", "-C", cwd] + args)
}

/// Git's output without the trailing newline.
func rev(_ cwd: String, _ args: [String]) -> String {
  Shell.run(["git", "-C", cwd] + args).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// A new, empty folder under the temporary directory.
func scratchDir(_ label: String) -> String {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-\(label)-\(UUID().uuidString)")
  try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  // Resolve symlinks (/var -> /private/var) so paths compare equal to git's output.
  return url.resolvingSymlinksInPath().path
}

func makeRepo() -> String {
  let dir = scratchDir("git")
  sh(dir, ["init", "-q", "-b", "main"])
  sh(dir, ["config", "user.email", "t@example.com"])
  sh(dir, ["config", "user.name", "T"])
  sh(dir, ["config", "commit.gpgsign", "false"])
  return dir
}

/// Removes a throwaway repository and its sibling folder of worktrees.
func removeCheckout(_ path: String) {
  let fm = FileManager.default
  try? fm.removeItem(atPath: path + ".worktrees")
  try? fm.removeItem(atPath: path)
}

@discardableResult
func git(_ cwd: String, _ args: [String]) throws -> String {
  let r = Shell.run(["git", "-C", cwd] + args)
  guard r.ok else { throw GitError("\(args) failed: \(r.stderr)") }
  return r.stdout
}

func write(_ dir: String, _ name: String, _ text: String) {
  try? text.write(toFile: dir + "/" + name, atomically: true, encoding: .utf8)
}

/// Stages `paths`, or everything, and commits.
func gitCommit(_ dir: String, _ message: String, _ paths: String...) throws {
  try git(dir, ["add"] + (paths.isEmpty ? ["-A"] : ["--"] + paths))
  try git(dir, ["commit", "-qm", message])
}

/// `gitCommit` for a suite that uses the fixed identity of `git(_:_:)`.
func gitCommit(_ dir: URL, _ message: String, _ paths: String...) throws {
  try git(dir, ["add"] + (paths.isEmpty ? ["-A"] : ["--"] + paths))
  try git(dir, "commit", "-qm", message)
}

/// Writes `path` under `repo`, making its folders, and commits just that file.
func commitFile(_ repo: String, _ path: String, _ contents: String, _ message: String) throws {
  let folder = ((repo + "/" + path) as NSString).deletingLastPathComponent
  try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
  write(repo, path, contents)
  try gitCommit(repo, message, path)
}

/// Installs `.git/hooks/<name>` in `repo` as a `/bin/sh` script; nil takes it out.
func gitHook(_ repo: String, _ name: String, _ body: String?) throws {
  let path = repo + "/.git/hooks/" + name
  guard let body else {
    try? FileManager.default.removeItem(atPath: path)
    return
  }
  try shellScript(path, body)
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

  let conflict = Git.parseStatus("u UU N... 100644 100644 100644 100644 aaa bbb ccc unresolved.txt\0")
  t.eq(conflict.files.first?.canDiscard, false)
  t.eq(st.files.filter(\.canDiscard).map(\.path).sorted(), ["m.txt", "src/a b.swift", "untracked file.txt"])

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
  t.eq(Git.parseDiff(""), ParsedDiff())
  t.eq(Git.parseDiff("@@ -1 +\(Int.max) @@\n+line\n").rows.last?.newNo, 1)
  let crlf = Git.parseDiff("@@ -1 +1 @@\n-before\r\n+\u{301}after\r\n")
  t.eq(crlf.hunks.first?.lines, [
    DiffLine(kind: .del, text: "before", oldNo: 1, newNo: nil),
    DiffLine(kind: .add, text: "\u{301}after", oldNo: nil, newNo: 1),
  ])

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
  try gitCommit(dir, "init")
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
  var isOK: Bool { if case .success = self { return true } else { return false } }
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
  // A reviewed commit takes what was on screen, or nothing.
  guard let partly = Git.status(dir) else { t.fail("status"); return }
  sh(dir, ["add", "b.txt"])
  t.expect(!Git.commit(dir, message: "x", reviewed: partly, stageAllIfNone: true).isOK, "staged by someone else since")
  sh(dir, ["reset", "-q"])
  t.expect(!Git.commit(dir, message: "x", reviewed: partly, stageAllIfNone: true).isOK, "unstaged since: never becomes stage all")
  guard let unstaged = Git.status(dir) else { t.fail("status"); return }
  write(dir, "c.txt", "unseen\n")
  t.expect(!Git.commit(dir, message: "x", reviewed: unstaged, stageAllIfNone: true).isOK, "a file nobody saw")
  t.expect(Git.changedFiles(dir).allSatisfy { $0.area != .staged }, "a refusal stages nothing")
  try? FileManager.default.removeItem(atPath: dir + "/c.txt")
  t.expect(!Git.commit(dir, message: "x", reviewed: unstaged, stageAllIfNone: false).isOK, "nothing staged")
  t.expect(Git.commit(dir, message: "second", reviewed: unstaged, stageAllIfNone: true).isOK, "as shown")
  t.eq(Git.changedFiles(dir).count, 0)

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
  t.eq(Git.commitsAhead(dir, base: "feat/keep", branch: "walrus-wt-delete-1"), 2)
  t.eq(show("walrus-wt-delete-1^:staged.txt"), "s\n")
  t.eq(show("walrus-wt-delete-1^:committed.txt"), "c\n")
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
  // Every command has to see the diff: on stdin beside an argv prompt, or with the prompt.
  for agent in ["claude", "codex", "agy", "grok", "cursor", "custom"] {
    for cmd in CommitMessageAI.commands(agent: agent) {
      let (args, input) = CommitMessageAI.invocation(cmd, diff: "+MARKER")
      t.expect((args + [input]).contains { $0.contains("+MARKER") }, "\(agent) drops the diff")
      t.expect((args + [input]).contains { $0.contains(CommitMessageAI.prompt) }, "\(agent) drops the prompt")
    }
  }
  t.eq(CommitMessageAI.invocation(CommitMessageAI.commands(agent: "cursor")[0], diff: "D").input,
    CommitMessageAI.prompt + "\n\nD")
  t.eq(CommitMessageAI.invocation(CommitMessageAI.commands(agent: "grok")[0], diff: "D").input, "")
  // The inline cap is in bytes: multi-byte text can't blow past ARG_MAX.
  let wide = String(repeating: "€", count: 150_000)  // 450 KB of UTF-8
  let inline = CommitMessageAI.invocation(CommitMessageAI.commands(agent: "grok")[0], diff: wide).args
  t.expect(inline.joined().utf8.count < 250_000)
  t.expect(!inline.joined().contains("\u{FFFD}"), "no split character")
  t.eq(CommitMessageAI.utf8Prefix("a€b", bytes: 3), "a")  // € is 3 bytes: not split
  t.eq(CommitMessageAI.utf8Prefix("a€b", bytes: 4), "a€")
  t.eq(CommitMessageAI.utf8Prefix("ab", bytes: 9), "ab")
  t.eq(CommitMessageAI.commands(agent: "agy").first?.prefix(2).joined(separator: " "), "agy -p")
  t.eq(CommitMessageAI.clean("```\nfeat: x\n\nbody\n```\n"), "feat: x\n\nbody")
  let parsed = CommitMessageAI.parsePullRequestDraft("```\n# Title: Add retry button\n\nShows retry on error.\n```")
  t.eq(parsed.title, "Title: Add retry button")
  t.eq(parsed.body, "Shows retry on error.")
  let parsedPrefix = CommitMessageAI.parsePullRequestDraft("Title: Add retry button\n\nLine 1\nLine 2")
  t.eq(parsedPrefix.title, "Add retry button")
  t.eq(parsedPrefix.body, "Line 1\nLine 2")
  let prInv = CommitMessageAI.invocation(CommitMessageAI.commands(agent: "claude")[0], diff: "+x", prompt: CommitMessageAI.prPrompt)
  t.expect(prInv.args.contains(CommitMessageAI.prPrompt) && prInv.input == "+x")
  // stdin plumbing through a stand-in "agent"
  let r = Shell.runWithInput("/bin/cat", [], input: "hello diff", cwd: nil, timeout: 5)
  t.eq(r.stdout, "hello diff")

  try worktreeRecoveryTests(t)
  try newWorktreeTests(t)
  try nestedRepositoryRemovalTests(t)
  try ephemeralHiddenChangesTests(t)
}

private func ephemeralHiddenChangesTests(_ t: T) throws {
  let repo = makeRepo()
  let root = repo + "-wts"
  defer { for path in [repo, root] { try? FileManager.default.removeItem(atPath: path) } }
  write(repo, "tracked", "original\n")
  try gitCommit(repo, "base", "tracked")
  try git(repo, ["config", "status.showUntrackedFiles", "no"])
  let head = try git(repo, ["rev-parse", "HEAD"])

  for file in ["untracked", "tracked"] {
    let branch = "subagent/hidden-\(file)"
    let path = try Git.addWorktree(repo: repo, branch: branch, root: root).get()
    if file == "tracked" { try git(path, ["update-index", "--assume-unchanged", file]) }
    write(path, file, "local work\n")
    t.eq(try git(path, ["status", "--porcelain"]), "")
    t.expect(!Git.removeWorktreeAndBranch(repo: repo, path: path, branch: branch, force: false).isOK)
    t.eq(try String(contentsOfFile: path + "/" + file, encoding: .utf8), "local work\n")
    t.eq(try git(repo, ["rev-parse", "--verify", "refs/heads/\(branch)"]), head)
  }

  // A child agent can detach from its original branch and leave its only commit in HEAD.
  let branch = "subagent/changed-checkout"
  let path = try Git.addWorktree(repo: repo, branch: branch, root: root).get()
  try git(path, ["checkout", "--detach", "-q"])
  try git(path, ["commit", "--allow-empty", "-qm", "detached work"])
  t.expect(!Git.removeWorktreeAndBranch(repo: repo, path: path, branch: branch, force: false).isOK)
  t.eq(try git(path, ["log", "-1", "--format=%s"]), "detached work\n")
  try git(path, ["checkout", "-qb", "alternate"])
  t.expect(!Git.removeWorktreeAndBranch(repo: repo, path: path, branch: branch, force: false).isOK)
  t.eq(Git.currentBranch(path), "alternate")
}

private func nestedRepositoryRemovalTests(_ t: T) throws {
  let repo = makeRepo(), outside = makeRepo()
  let root = repo + "-wts"
  let fm = FileManager.default
  defer { for path in [repo, outside, root] { try? fm.removeItem(atPath: path) } }
  let nested = ".vendor/already tracked"
  try fm.createDirectory(atPath: repo + "/" + nested, withIntermediateDirectories: true)
  write(repo, nested + "/readme", "outer file\n")
  write(repo, ".gitignore", "cache/\n")
  try fm.createSymbolicLink(atPath: repo + "/outside", withDestinationPath: outside)
  try gitCommit(repo, "track a file inside the future nested repository")
  try git(outside, ["commit", "--allow-empty", "-qm", "external repository"])

  let cleanups: [(String, (Git.NewWorktree) -> Result<Void, GitError>)] = [
    ("removal", { Git.removeWorktreeKeepingBranch(path: $0.path).map { _ in () } }),
    ("rollback", Git.discardUnusedWorktree),
    ("ephemeral", { Git.removeWorktreeAndBranch(repo: repo, path: $0.path, branch: $0.branch, force: false) }),
  ]
  for (cleanup, remove) in cleanups {
    for gitfile in [false, true] {
      let name = "\(cleanup)-\(gitfile ? "gitfile" : "gitdir")"
      let wt = try Git.addWorktree(from: repo, newBranch: name, root: root).get()
      let child = wt.path + "/" + nested
      let separate = gitfile ? ["--separate-git-dir", outside + "/" + name] : []
      try git(child, ["init", "-q"] + separate)
      write(child, "local-only", "nested history\n")
      try git(child, ["add", "readme", "local-only"])
      try git(child, ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
                      "commit", "-qm", "only in the nested repository"])
      try fm.removeItem(atPath: child + "/local-only")
      t.eq(try git(wt.path, ["status", "--porcelain", "--untracked-files=all", "--ignored"]), "")
      t.expect(try git(wt.path, ["ls-files", "--stage", "--", nested]).hasPrefix("100644 "))

      guard case .failure(let error) = remove(wt) else {
        t.fail("\(name) removed the nested repository"); continue
      }
      t.expect(error.message.contains(nested + "/.git"), error.message)
      t.eq(Git.currentBranch(wt.path), name)
      t.eq(try git(child, ["show", "HEAD:local-only"]), "nested history\n")
      if cleanup == "ephemeral" {
        t.eq(try git(repo, ["rev-parse", "--verify", "refs/heads/\(name)"]), wt.head + "\n")
        t.expect(!Git.removeWorktreeAndBranch(repo: repo, path: wt.path, branch: name, force: true).isOK)
        t.eq(try git(child, ["show", "HEAD:local-only"]), "nested history\n")
        try fm.removeItem(atPath: child + "/.git")
        try Git.removeWorktreeAndBranch(repo: repo, path: wt.path, branch: name, force: true).get()
        t.expect(!fm.fileExists(atPath: wt.path))
        t.eq(try git(repo, ["branch", "--list", name]), "")
      }
    }

    // The root .git and a tracked directory symlink pointing to another repository are ordinary.
    let clean = try Git.addWorktree(from: repo, newBranch: "symlink-\(cleanup)", root: root).get()
    if cleanup == "removal" { t.eq(try Git.removeWorktreeKeepingBranch(path: clean.path).get(), nil as String?) }
    else { try remove(clean).get() }
    t.expect(!fm.fileExists(atPath: clean.path))
    t.expect(fm.fileExists(atPath: outside + "/.git"))
  }

  let ignored = try Git.addWorktree(from: repo, newBranch: "ignored-embedded", root: root).get()
  try git(ignored.path, ["init", "-q", "cache/inner"])
  t.eq(try git(ignored.path, ["status", "--porcelain", "--untracked-files=all"]), "")
  t.expect(!Git.removeWorktreeKeepingBranch(path: ignored.path).isOK)
  t.expect(fm.fileExists(atPath: ignored.path + "/cache/inner/.git"))

  let unreadable = try Git.addWorktree(from: repo, newBranch: "unreadable", root: root).get()
  let closed = unreadable.path + "/cache/private"
  try fm.createDirectory(atPath: closed, withIntermediateDirectories: true)
  try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: closed)
  defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed) }
  if !fm.isReadableFile(atPath: closed) {
    guard case .failure(let error) = Git.removeWorktreeKeepingBranch(path: unreadable.path) else {
      t.fail("removed a worktree that could not be fully inspected"); return
    }
    t.expect(error.message.contains("nested repositories"), error.message)
    t.eq(Git.currentBranch(unreadable.path), "unreadable")
  }

  // A nested repo can also appear after the recovery branch is created.
  let late = try Git.addWorktree(from: repo, newBranch: "late-embedded", root: root).get()
  write(late.path, "pending", "outer work\n")
  let hooks = repo + "/.git/hooks"
  try git(repo, ["config", "core.hooksPath", hooks])
  let marker = late.path + "/" + nested + "/.git"
  write(hooks, "reference-transaction", """
    #!/bin/sh
    [ "$1" = committed ] || exit 0
    grep -q ' refs/heads/walrus-wt-delete-' || exit 0
    printf '%s\\n' \(Shell.quote("gitdir: " + outside + "/.git")) > \(Shell.quote(marker))
    """)
  try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hooks + "/reference-transaction")
  guard case .failure(let error) = Git.removeWorktreeKeepingBranch(path: late.path) else {
    t.fail("forced removal discarded a gitfile created after the snapshot"); return
  }
  t.expect(error.message.contains(nested + "/.git") && error.message.contains("walrus-wt-delete-"), error.message)
  t.expect(fm.fileExists(atPath: marker))
}

private func newWorktreeTests(_ t: T) throws {
  let dir = makeRepo()
  defer { for p in [dir, dir + ".worktrees"] { try? FileManager.default.removeItem(atPath: p) } }
  write(dir, "tracked", "original\n")
  try gitCommit(dir, "main", "tracked")
  let caller = try Git.addWorktree(repo: dir, branch: "caller", root: "sibling").get()
  try git(caller, ["switch", "--detach"])
  try git(caller, ["commit", "--allow-empty", "-qm", "detached caller commit"])
  let subdir = caller + "/subdir"
  try FileManager.default.createDirectory(atPath: subdir, withIntermediateDirectories: true)
  let created = try Git.addWorktree(from: subdir, newBranch: "subagent/task", root: "sibling").get()
  let mainPath = try git(dir, ["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .newlines)
  t.eq(created.path, mainPath + ".worktrees/subagent__task")
  t.eq(try git(created.path, ["rev-parse", "HEAD"]), try git(caller, ["rev-parse", "HEAD"]))
  try git(dir, ["config", "status.showUntrackedFiles", "no"])
  write(created.path, "wip", "keep\n")
  t.expect(!Git.discardUnusedWorktree(created).isOK)
  t.eq(try String(contentsOfFile: created.path + "/wip", encoding: .utf8), "keep\n")
  try FileManager.default.removeItem(atPath: created.path + "/wip")
  try git(created.path, ["update-index", "--assume-unchanged", "tracked"])
  write(created.path, "tracked", "hidden edit\n")
  t.eq(try git(created.path, ["status", "--porcelain"]), "")
  t.expect(!Git.discardUnusedWorktree(created).isOK)
  t.eq(try String(contentsOfFile: created.path + "/tracked", encoding: .utf8), "hidden edit\n")
  write(created.path, "tracked", "original\n")
  try git(created.path, ["update-index", "--no-assume-unchanged", "tracked"])
  try git(created.path, ["commit", "--allow-empty", "-qm", "keep this commit"])
  t.expect(!Git.discardUnusedWorktree(created).isOK)
  t.eq(try git(created.path, ["log", "-1", "--format=%s"]), "keep this commit\n")

  try git(dir, ["branch", "taken", "main"])
  t.expect(!Git.addWorktree(from: caller, newBranch: "taken", root: "sibling").isOK)
  t.eq(try git(dir, ["rev-parse", "taken"]), try git(dir, ["rev-parse", "main"]))
  t.expect(!FileManager.default.fileExists(atPath: dir + ".worktrees/taken"))
  let reused = try Git.addWorktree(repo: dir, branch: "taken", root: "sibling").get()
  t.eq(Git.currentBranch(reused), "taken")
}

private func worktreeRecoveryTests(_ t: T) throws {
  let dir = makeRepo()
  let root = dir + "-wts"
  defer { for p in [dir, root] { try? FileManager.default.removeItem(atPath: p) } }
  func add(_ branch: String) throws -> String {
    try Git.addWorktree(repo: dir, branch: branch, root: root).get()
  }
  func savedBranch(_ wt: String) throws -> String {
    guard let branch = try Git.removeWorktreeKeepingBranch(path: wt).get() else {
      throw GitError("Expected a recovery branch for \(wt)")
    }
    t.expect(!FileManager.default.fileExists(atPath: wt))
    return branch
  }
  write(dir, "tracked", "base\n")
  write(dir, ".gitignore", "*.ignored\n")
  write(dir, "removed.ignored", "tracked in HEAD\n")
  _ = try git(dir, ["add", "-f", "."])
  _ = try git(dir, ["commit", "-qm", "base"])
  let base = try git(dir, ["rev-parse", "HEAD"])

  let partial = try add("partial")
  write(partial, "tracked", "staged edit\n")
  write(partial, "gone", "only in the index\n")
  write(partial, "keep.ignored", "forced into the index\n")
  _ = try git(partial, ["add", "-f", "tracked", "gone", "keep.ignored"])
  _ = try git(partial, ["rm", "--cached", "removed.ignored"])
  write(partial, "removed.ignored", "working copy after staged deletion\n")
  write(partial, "planned.ignored", "intent to add\n")
  _ = try git(partial, ["add", "-Nf", "planned.ignored"])
  write(partial, "tracked", "working edit\n")
  try FileManager.default.removeItem(atPath: partial + "/gone")
  write(partial, "keep.ignored", "working edit to forced addition\n")
  let index = try git(partial, ["write-tree"])
  let saved = try savedBranch(partial)
  t.eq(try git(dir, ["rev-parse", "partial"]), base)
  t.eq(try git(dir, ["rev-parse", "\(saved)^1^{tree}"]), index)
  t.eq(try git(dir, ["show", "\(saved):tracked"]), "working edit\n")
  t.eq(try git(dir, ["show", "\(saved):keep.ignored"]), "working edit to forced addition\n")
  t.eq(try git(dir, ["show", "\(saved):removed.ignored"]), "working copy after staged deletion\n")
  t.eq(try git(dir, ["show", "\(saved):planned.ignored"]), "intent to add\n")
  t.eq(try git(dir, ["ls-tree", saved, "--", "gone"]), "")

  let hidden = try add("hidden")
  _ = try git(dir, ["config", "status.showUntrackedFiles", "no"])
  write(hidden, "new file", "hidden from status\n")
  t.eq(try git(hidden, ["status", "--porcelain"]), "")
  let withUntracked = try savedBranch(hidden)
  t.eq(try git(dir, ["show", "\(withUntracked):new file"]), "hidden from status\n")

  let assumed = try add("assumed-unchanged")
  _ = try git(assumed, ["update-index", "--assume-unchanged", "tracked"])
  write(assumed, "tracked", "hidden edit\n")
  t.eq(try git(assumed, ["status", "--porcelain"]), "")
  let withHiddenEdit = try savedBranch(assumed)
  t.eq(try git(dir, ["show", "\(withHiddenEdit):tracked"]), "hidden edit\n")

  let detached = root + "/detached"
  _ = try git(dir, ["worktree", "add", "--detach", detached, "main"])
  _ = try git(detached, ["commit", "--allow-empty", "-qm", "only reachable from detached HEAD"])
  let tip = try git(detached, ["rev-parse", "HEAD"])
  t.eq(try git(dir, ["branch", "--contains", tip.trimmingCharacters(in: .newlines)]), "")
  let withDetachedTip = try savedBranch(detached)
  t.eq(try git(dir, ["rev-parse", withDetachedTip]), tip)

  let merging = try add("merging")
  write(merging, "tracked", "ours\n")
  _ = try git(merging, ["commit", "-qam", "ours"])
  let other = try add("other-side")
  write(other, "tracked", "theirs\n")
  _ = try git(other, ["commit", "-qam", "theirs"])
  t.expect(!Shell.run(["git", "-C", merging, "merge", "other-side"]).ok)
  let conflicts = try git(merging, ["ls-files", "--unmerged"])
  t.expect(!conflicts.isEmpty)
  t.expect(!Git.removeWorktreeKeepingBranch(path: merging).isOK)
  t.eq(try git(merging, ["ls-files", "--unmerged"]), conflicts)
  // The merge still needs its second parent even after the index has a single resolved version.
  write(merging, "tracked", "resolved\n")
  _ = try git(merging, ["add", "tracked"])
  t.expect(!Git.removeWorktreeKeepingBranch(path: merging).isOK)
  t.eq(try git(merging, ["rev-parse", "MERGE_HEAD"]), try git(other, ["rev-parse", "HEAD"]))
  t.eq(try git(merging, ["show", ":tracked"]), "resolved\n")

  let module = try add("with-submodule")
  _ = try git(module, ["-c", "protocol.file.allow=always", "submodule", "add", dir, "child"])
  _ = try git(module, ["commit", "-qm", "add submodule"])
  _ = try git(module, ["config", "submodule.child.ignore", "all"])
  write(module + "/child", "tracked", "uncommitted submodule data\n")
  // An unrelated superproject edit used to force removal even with the dirty submodule.
  for dirtyParent in [false, true] {
    if dirtyParent { write(module, "tracked", "superproject edit\n") }
    guard case .failure(let e) = Git.removeWorktreeKeepingBranch(path: module) else {
      t.fail("removed a worktree containing a dirty submodule"); return
    }
    t.expect(e.message.localizedCaseInsensitiveContains("submodule"), e.message)
    t.eq(try String(contentsOfFile: module + "/child/tracked", encoding: .utf8), "uncommitted submodule data\n")
  }

  let nested = try add("embedded-repo")
  _ = try git(nested, ["clone", "-q", dir, "embedded"])
  write(nested + "/embedded", "tracked", "embedded edit\n")
  guard case .failure(let nestedError) = Git.removeWorktreeKeepingBranch(path: nested) else {
    t.fail("removed an embedded repository"); return
  }
  t.expect(nestedError.message.contains("embedded"), nestedError.message)
  t.eq(try String(contentsOfFile: nested + "/embedded/tracked", encoding: .utf8), "embedded edit\n")

  let sparse = try add("sparse")
  _ = try git(sparse, ["sparse-checkout", "init", "--cone"])
  guard case .failure(let sparseError) = Git.removeWorktreeKeepingBranch(path: sparse) else {
    t.fail("removed a sparse checkout"); return
  }
  t.expect(sparseError.message.contains("sparse checkout"), sparseError.message)
  t.eq(try git(sparse, ["rev-parse", "HEAD"]), base)

  // A reference-transaction hook makes the edit after publication of the snapshot deterministic.
  let hooks = dir + "/.git/hooks"
  _ = try git(dir, ["config", "core.hooksPath", hooks])
  for changeIndex in [false, true] {
    let wt = try add(changeIndex ? "late-index" : "late-file")
    write(wt, "tracked", "before snapshot\n")
    let hook = """
      #!/bin/sh
      [ "$1" = committed ] || exit 0
      grep -q ' refs/heads/walrus-wt-delete-' || exit 0
      cd \(Shell.quote(wt)) || exit 1
      printf 'after snapshot\\n' >tracked
      \(changeIndex ? "git add tracked && printf 'before snapshot\\n' >tracked" : "")
      """
    write(hooks, "reference-transaction", hook)
    let hookPath = hooks + "/reference-transaction"
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookPath)
    guard case .failure(let e) = Git.removeWorktreeKeepingBranch(path: wt) else {
      t.fail("removed a worktree that changed after the snapshot"); return
    }
    t.expect(e.message.contains("walrus-wt-delete-"), e.message)
    if changeIndex {
      t.eq(try git(wt, ["show", ":tracked"]), "after snapshot\n")
    } else {
      t.eq(try String(contentsOfFile: wt + "/tracked", encoding: .utf8), "after snapshot\n")
    }
    try FileManager.default.removeItem(atPath: hookPath)
  }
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
  try gitCommit(mainDir, "initial commit")
  let mainHead1 = Git.resolveCommit(mainDir, ref: "HEAD")!

  // Create a linked parent worktree on a divergent branch with its own commit and new subdir.
  guard case .success(let parentWT) = Git.addWorktree(repo: mainDir, branch: "feat/parent", root: wtRoot)
  else {
    t.fail("addWorktree feat/parent"); return
  }
  write(parentWT, "parent-only.txt", "from parent commit\n")
  try fm.createDirectory(atPath: parentWT + "/packages/newsub", withIntermediateDirectories: true)
  write(parentWT, "packages/newsub/file.txt", "nested\n")
  try gitCommit(parentWT, "parent divergent commit")
  let parentHead = Git.resolveCommit(parentWT, ref: "HEAD")!
  t.expect(parentHead != mainHead1)

  // Advance main so main HEAD != parent HEAD.
  write(mainDir, "main-only.txt", "only on main\n")
  try gitCommit(mainDir, "main divergent commit")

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

  // Carrying onto another base is byte-exact and ignores the user's diff config: a
  // Latin-1 file (no NUL, so git treats it as text) used to be corrupted by a UTF-8
  // round trip, and `diff.noprefix` made the old text patch unappliable.
  do {
    sh(parentWT, ["config", "diff.noprefix", "true"])
    defer {
      sh(parentWT, ["config", "--unset", "diff.noprefix"])
      try? fm.removeItem(atPath: parentWT + "/latin1.txt")
    }
    let latin1 = Data([0x63, 0x61, 0x66, 0xE9, 0x0A, 0xFF, 0x0A])  // "café\n\xFF\n" in Latin-1
    try latin1.write(to: URL(fileURLWithPath: parentWT + "/latin1.txt"))
    guard
      case .success(let carried) = Git.createSubagentWorktree(
        parentCWD: parentWT, branch: "subagent/latin1-noprefix", root: wtRoot,
        base: mainHead1, changes: .all)
    else {
      t.fail("carry with diff.noprefix and non-UTF-8 content"); return
    }
    t.eq(try Data(contentsOf: URL(fileURLWithPath: carried.worktreePath + "/latin1.txt")), latin1)
    t.eq(
      try String(contentsOfFile: carried.worktreePath + "/root.txt", encoding: .utf8),
      "main-v1\nparent-dirty-on-root\n")
    t.eq(Git.changedFiles(carried.worktreePath).count, 0)
  }

  // Child makes its own commit + an uncommitted edit; inspect shows ONLY child's contribution.
  write(childAll.worktreePath, "child-work.txt", "child committed\n")
  try gitCommit(childAll.worktreePath, "child feature", "child-work.txt")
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
  t.failure(dirtyChildMerge, "expected dirty child refusal") { e in
    t.expect(e.message.contains("send_to_agent"), e.message)
  }
  try gitCommit(childA.worktreePath, "add child-a", "child-a.txt")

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
  try gitCommit(parentWT, "parent edit root", "root.txt")
  write(childCleanAll.worktreePath, "root.txt", "child-conflict-edit\n")
  try gitCommit(childCleanAll.worktreePath, "child edit root", "root.txt")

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

  // 3. ThreadDeletion: archived descendants, removing a project, ownership sharing, branch-keeping.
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
    let deletion = ThreadDeletion(deletingThread: parentThread.id, from: all, projects: [])
    t.eq(
      Set(deletion.threads.map(\.id)), [archivedGrandchild.id, childThread.id, parentThread.id])

    // Forgetting a project leaves ALL worktrees untouched.
    t.eq(ThreadDeletion(removingProject: projectID, from: all).worktrees().count, 0)

    // With sharedSubdirThread surviving, childA's worktree is protected, while parent &
    // archivedGrandchild are eligible. The child's cwd is a subdirectory; its root is used.
    let targets = deletion.worktrees()
    t.eq(Set(targets.map(\.id)), [archivedGrandchild.id, parentThread.id])
    t.eq(Set(targets.map(\.effectiveWorktreePath)), [childAll.worktreePath, parentWT])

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

func gitCheckoutTests(_ t: T) throws {
  let repo = makeRepo()
  defer { removeCheckout(repo) }
  write(repo, "keep me", "one")
  try gitCommit(repo, "one")
  try git(repo, ["branch", "topic"])
  try git(repo, ["remote", "add", "origin", repo])
  for name in ["topic", "other/feature", "-f"] {
    try git(repo, ["update-ref", "refs/remotes/origin/" + name, "HEAD"])
  }
  try git(repo, ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/topic"])
  let first = try Git.checkouts(repo)
  t.eq(first.branches.filter(\.remote).map(\.name).sorted(), ["origin/-f", "origin/other/feature"])
  func refused(_ action: () throws -> Void, contains part: String = "") {
    do { try action(); t.fail("expected a refusal") }
    catch let error as GitError { t.expect(part.isEmpty || error.message.contains(part), error.message) }
    catch { t.fail("\(error)") }
  }
  for name in ["-f", "a b", "@{-1}", "bad\0branch", "topic", "a..b"] {
    refused { try Git.createBranch(repo, named: name, reviewed: first) }
  }
  let topic = first.branches.first { $0.name == "topic" }!
  refused { try Git.switchBranch(repo, to: first.branches.first { $0.name == "origin/-f" }!, reviewed: first) }
  for file in ["MERGE_HEAD", "rebase-apply", "CHERRY_PICK_HEAD", "BISECT_START"] {
    write(repo, ".git/" + file, "main")
    refused { try Git.switchBranch(repo, to: topic, reviewed: first) }
    refused { try Git.createBranch(repo, named: "new", reviewed: first) }
    try FileManager.default.removeItem(atPath: repo + "/.git/" + file)
  }
  t.eq(Git.currentBranch(repo), "main")
  try Git.createBranch(repo, named: "修正/one", reviewed: first)
  t.eq(Git.currentBranch(repo), "修正/one")
  refused { try Git.switchBranch(repo, to: topic, reviewed: first) }
  write(repo, "keep me", "two")
  try git(repo, ["commit", "-qam", "two"])
  let second = try Git.checkouts(repo)
  write(repo, "keep me", "three")
  refused({ try Git.switchBranch(repo, to: topic, reviewed: second) }, contains: "keep me")
  t.eq(try String(contentsOfFile: repo + "/keep me", encoding: .utf8), "three")
  t.eq(Git.currentBranch(repo), "修正/one")
  write(repo, "keep me", "two")
  write(repo, "unrelated", "stay")
  try Git.switchBranch(repo, to: topic, reviewed: second)
  t.eq(Git.currentBranch(repo), "topic")
  t.eq(try String(contentsOfFile: repo + "/unrelated", encoding: .utf8), "stay")
  try Git.switchBranch(repo, to: first.branches.first { $0.name == "origin/other/feature" }!, reviewed: Git.checkouts(repo))
  t.eq(Git.currentBranch(repo), "other/feature")
  let timeout = Shell.Result(status: 124, stdout: "", stderr: "")
  refused({ try Git.checkCheckoutWrite(timeout, at: repo) }, contains: "partly switched")
  var signal = Shell.Result(status: 15, stdout: "", stderr: "")
  signal.interrupted = true
  refused({ try Git.checkCheckoutWrite(signal, at: repo) }, contains: repo)
  t.eq(rev(repo, ["rev-parse", "--abbrev-ref", "@{u}"]), "origin/other/feature")
  let shown = try Git.checkouts(repo)
  t.expect(!shown.branches.contains { $0.name == "origin/other/feature" })
  refused { try Git.createBranch(repo + "/gone", named: "missing", reviewed: shown) }
  refused { _ = try Git.newWorktree(repo, repo: repo, root: "sibling", name: "-f", existing: nil, reviewed: shown) }
  let other = try Git.newWorktree(repo, repo: repo, root: "sibling", name: "topic", existing: topic, reviewed: shown)
  t.eq(Git.currentBranch(other.path), "topic")
  t.expect(FreshWorktrees.claim(other.token, at: other.path))
  refused({ try Git.switchBranch(repo, to: topic, reviewed: shown) }, contains: other.path)
  let new = try Git.newWorktree(repo, repo: repo, root: "sibling", name: "fresh", existing: nil, reviewed: shown)
  t.eq(new.start, shown.current.head)
  t.expect(FreshWorktrees.claim(new.token, at: new.path))
  t.eq(Git.currentBranch(repo), "other/feature")

  let main = first.branches.first { $0.name == "main" }!
  try git(repo, ["switch", "--detach", "-q"])
  try git(repo, ["commit", "--allow-empty", "-qm", "detached"])
  let detached = try Git.checkouts(repo)
  refused({ try Git.switchBranch(repo, to: main, reviewed: detached) }, contains: "New Branch…")
  t.eq(Git.resolveCommit(repo), detached.current.head)
  try Git.createBranch(repo, named: "saved", reviewed: detached)
  t.eq(Git.resolveCommit(repo, ref: "saved"), detached.current.head)
  try git(repo, ["switch", "--detach", "-q"])
  try Git.switchBranch(repo, to: main, reviewed: Git.checkouts(repo))
  t.eq(Git.currentBranch(repo), "main")

  let project = repo + "/project [a]"
  try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
  write(project, "test", "content")
  try gitCommit(repo, "add subfolder", "project [a]/test")
  try git(repo, ["branch", "also-here"])
  try git(repo, ["branch", "missing", "HEAD~"])
  let sub = try Git.checkouts(project)
  refused({
    try Git.switchBranch(project, to: sub.branches.first { $0.name == "missing" }!, reviewed: sub)
  }, contains: project)
  t.eq(Git.currentBranch(project), "main")
  try Git.switchBranch(project, to: sub.branches.first { $0.name == "also-here" }!, reviewed: sub)
  t.eq(Git.currentBranch(project), "also-here")
  let nested = repo + "/inner"
  try git(repo, ["worktree", "add", "-qb", "nested", nested])
  t.expect(Git.inCheckout(project, root: repo))
  t.expect(!Git.inCheckout(nested + "/untracked", root: repo))
  t.expect(Git.inCheckout(nested + "/untracked", root: nested))
  t.eq(try Git.checkouts(nested).current.path, Git.canonicalPath(nested))

  let parent = makeRepo()
  defer { removeCheckout(parent) }
  try git(parent, ["-c", "protocol.file.allow=always", "submodule", "add", "-q", repo, "module"])
  t.eq(try Git.checkouts(parent + "/module").current.path, Git.canonicalPath(parent + "/module"))
  try git(parent, ["init", "-q", "--separate-git-dir", parent + "/metadata", "separate"])
  let separate = parent + "/separate"
  let catalog = try Git.checkouts(separate)
  t.eq(catalog.current.path, Git.canonicalPath(separate))
  try Git.createBranch(separate, named: "separate-branch", reviewed: catalog)
  t.eq(Git.currentBranch(separate), "separate-branch")
}
