import Foundation
import WalrusCore

/// Removing a thread's worktree while the thread stays, and recreating it later.
func worktreeRecreateTests(_ t: T) throws {
  let dir = makeRepo()
  let wtRoot = dir + "-wts"
  defer { for p in [dir, wtRoot] { try? FileManager.default.removeItem(atPath: p) } }
  write(dir, "base.txt", "base\n")
  _ = Git.stageAll(dir)
  t.expect(Git.commit(dir, message: "base").isOK)
  let fm = FileManager.default
  func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
  func refs(_ pattern: String) -> [String] {
    rev(dir, ["for-each-ref", "--format=%(refname)", pattern]).split(separator: "\n").map(String.init)
  }
  func add(_ branch: String) throws -> String { try Git.addWorktree(repo: dir, branch: branch, root: wtRoot).get() }

  // Clean: removed with nothing saved, back on the same branch at the same path.
  let clean = try add("feat/clean")
  write(clean, "work.txt", "w\n")
  _ = Git.stageAll(clean)
  t.expect(Git.commit(clean, message: "work").isOK)
  t.eq(try Git.removeWorktreeKeepingThreads(path: clean).get(), nil as String?)
  t.expect(!fm.fileExists(atPath: clean))
  t.eq(refs("refs/walrus/removed/").count, 1)  // the commit it was on; nothing saved
  t.eq(try Git.recreateWorktree(repo: dir, path: clean, branch: "feat/clean").get(), RecreatedWorktree())
  t.eq(read(clean + "/work.txt"), "w\n")
  t.eq(rev(clean, ["branch", "--show-current"]), "feat/clean")
  t.eq(rev(clean, ["status", "--porcelain"]), "")
  t.eq(refs("refs/walrus/removed/"), [])
  // Already there: refused, nothing touched.
  t.expect(!Git.recreateWorktree(repo: dir, path: clean, branch: "feat/clean").isOK)

  // Dirty: edits, a staged file, a deleted file and an untracked file all come back as they
  // were, and the recovery branch goes once the checkout provably holds them.
  let dirty = try add("feat/dirty")
  write(dirty, "committed.txt", "c\n")
  write(dirty, "gone.txt", "g\n")
  _ = Git.stageAll(dirty)
  t.expect(Git.commit(dirty, message: "keep").isOK)
  write(dirty, "committed.txt", "c2\n")
  write(dirty, "staged.txt", "s\n")
  _ = Git.stage(dirty, path: "staged.txt")
  write(dirty, "untracked.txt", "u\n")
  try fm.removeItem(atPath: dirty + "/gone.txt")
  let statusBefore = rev(dirty, ["status", "--porcelain"])
  let saved = try Git.removeWorktreeKeepingThreads(path: dirty).get()
  t.expect(saved?.hasPrefix("walrus-wt-delete-") == true)
  t.expect(!fm.fileExists(atPath: dirty))
  var expected = RecreatedWorktree()
  expected.restoredChanges = true
  t.eq(try Git.recreateWorktree(repo: dir, path: dirty, branch: "feat/dirty").get(), expected)
  t.eq(read(dirty + "/committed.txt"), "c2\n")
  t.eq(read(dirty + "/staged.txt"), "s\n")
  t.eq(read(dirty + "/untracked.txt"), "u\n")
  t.expect(!fm.fileExists(atPath: dirty + "/gone.txt"))
  t.eq(rev(dirty, ["status", "--porcelain"]), statusBefore)
  t.eq(Git.commitsAhead(dir, base: "main", branch: "feat/dirty"), 1)
  t.eq(refs("refs/heads/walrus-wt-delete-*"), [])
  t.eq(refs("refs/walrus/removed/"), [])

  // Everything staged and nothing else (a staged deletion and a staged new file): it comes
  // back staged, not as an unstaged deletion and an untracked file.
  let staged = try add("feat/staged")
  write(staged, "old.txt", "o\n")
  _ = Git.stageAll(staged)
  t.expect(Git.commit(staged, message: "old").isOK)
  sh(staged, ["rm", "-q", "old.txt"])
  write(staged, "new.txt", "n\n")
  _ = Git.stage(staged, path: "new.txt")
  let stagedStatus = rev(staged, ["status", "--porcelain"])
  t.eq(stagedStatus, "A  new.txt\nD  old.txt")
  t.expect(try Git.removeWorktreeKeepingThreads(path: staged).get() != nil)
  t.eq(try Git.recreateWorktree(repo: dir, path: staged, branch: "feat/staged").get(), expected)
  t.eq(rev(staged, ["status", "--porcelain"]), stagedStatus)
  t.eq(refs("refs/heads/walrus-wt-delete-*"), [])

  // A file mode and a symlink survive the round trip.
  let modes = try add("feat/modes")
  write(modes, "run.sh", "#!/bin/sh\n")
  try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: modes + "/run.sh")
  try fm.createSymbolicLink(atPath: modes + "/link", withDestinationPath: "base.txt")
  t.expect(try Git.removeWorktreeKeepingThreads(path: modes).get() != nil)
  t.eq(try Git.recreateWorktree(repo: dir, path: modes, branch: "feat/modes").get(), expected)
  t.expect(fm.isExecutableFile(atPath: modes + "/run.sh"))
  t.eq(try fm.destinationOfSymbolicLink(atPath: modes + "/link"), "base.txt")

  // A clean detached checkout: the recovery branch only anchors its commit. It comes back
  // clean (the last commit is not staged in reverse), and with two such removals on one
  // commit each recreate drops its own anchor, not the other's.
  var anchors: [String] = []
  var detached: [String] = []
  for name in ["detached-a", "detached-b"] {
    let path = wtRoot + "/" + name
    sh(dir, ["worktree", "add", "-q", "--detach", path, "feat/clean"])
    detached.append(path)
    anchors.append(try Git.removeWorktreeKeepingThreads(path: path).get() ?? "none")
  }
  t.eq(refs("refs/heads/walrus-wt-delete-*").count, 2)
  t.eq(try Git.recreateWorktree(repo: dir, path: detached[1], branch: nil).get(), RecreatedWorktree())
  t.eq(rev(detached[1], ["status", "--porcelain"]), "")
  t.eq(rev(detached[1], ["rev-parse", "HEAD"]), rev(dir, ["rev-parse", "feat/clean"]))
  t.eq(refs("refs/heads/walrus-wt-delete-*"), ["refs/heads/" + anchors[0]])
  t.eq(try Git.recreateWorktree(repo: dir, path: detached[0], branch: nil).get(), RecreatedWorktree())
  t.eq(refs("refs/heads/walrus-wt-delete-*"), [])
  t.eq(refs("refs/walrus/removed/"), [])

  // Removed again at the same path: the earlier removal's notes don't leak into this one.
  write(clean, "again.txt", "a\n")
  t.expect(try Git.removeWorktreeKeepingThreads(path: clean).get() != nil)
  t.eq(try Git.recreateWorktree(repo: dir, path: clean, branch: "feat/clean").get(), expected)
  t.eq(rev(clean, ["status", "--porcelain"]), "?? again.txt")
  t.expect(try Git.removeWorktreeKeepingThreads(path: clean).get() != nil)
  t.eq(try Git.recreateWorktree(repo: dir, path: clean, branch: "feat/clean").get(), expected)
  try fm.removeItem(atPath: clean + "/again.txt")
  t.eq(try Git.removeWorktreeKeepingThreads(path: clean).get(), nil as String?)
  t.eq(try Git.recreateWorktree(repo: dir, path: clean, branch: "feat/clean").get(), RecreatedWorktree())
  t.eq(rev(clean, ["status", "--porcelain"]), "")

  // A worktree whose parent folder is gone (a disk that isn't mounted) is not recreated
  // somewhere new, and git keeps its registration.
  let away = wtRoot + "/volume/away"
  try fm.createDirectory(atPath: wtRoot + "/volume", withIntermediateDirectories: true)
  sh(dir, ["worktree", "add", "-q", "-b", "feat/away", away])
  try fm.moveItem(atPath: wtRoot + "/volume", toPath: wtRoot + "/unmounted")
  t.expect(!Git.recreateWorktree(repo: dir, path: away, branch: "feat/away").isOK)
  t.expect(rev(dir, ["worktree", "list", "--porcelain"]).contains("volume/away"))
  try fm.moveItem(atPath: wtRoot + "/unmounted", toPath: wtRoot + "/volume")

  // The branch moved on while the worktree was gone: saved work is not laid over the newer
  // commits. It stays on its recovery branch, which is reported.
  let moved = try add("feat/moved")
  write(moved, "base.txt", "edited\n")
  let movedSaved = try Git.removeWorktreeKeepingThreads(path: moved).get()
  let tip = rev(dir, ["commit-tree", "-p", "feat/moved", "-m", "newer", rev(dir, ["rev-parse", "feat/moved^{tree}"])])
  sh(dir, ["update-ref", "refs/heads/feat/moved", tip])
  let movedBack = try Git.recreateWorktree(repo: dir, path: moved, branch: "feat/moved").get()
  t.expect(!movedBack.restoredChanges)
  t.eq(movedBack.recoveryBranch, movedSaved)
  t.eq(read(moved + "/base.txt"), "base\n")
  t.eq(rev(dir, ["show", "\(movedSaved ?? "missing"):base.txt"]), "edited")
  t.eq(refs("refs/walrus/removed/"), [])

  // The branch was deleted meanwhile: it is created again at the commit it was on.
  let lost = try add("feat/lost")
  write(lost, "lost.txt", "l\n")
  _ = Git.stageAll(lost)
  t.expect(Git.commit(lost, message: "lost").isOK)
  let lostHead = rev(lost, ["rev-parse", "HEAD"])
  t.eq(try Git.removeWorktreeKeepingThreads(path: lost).get(), nil as String?)
  sh(dir, ["branch", "-D", "feat/lost"])
  let lostBack = try Git.recreateWorktree(repo: dir, path: lost, branch: "feat/lost").get()
  t.expect(lostBack.recreatedBranch)
  t.eq(rev(lost, ["rev-parse", "HEAD"]), lostHead)
  t.eq(rev(lost, ["branch", "--show-current"]), "feat/lost")
  // With nothing noted (removed by an older build), a missing branch is refused.
  t.expect(Git.removeWorktreeKeepingBranch(path: lost).isOK)
  sh(dir, ["branch", "-D", "feat/lost"])
  t.expect(!Git.recreateWorktree(repo: dir, path: lost, branch: "feat/lost").isOK)
  t.expect(!fm.fileExists(atPath: lost))

  // A folder deleted by hand leaves git's registration behind; recreating clears it.
  let byHand = try add("feat/by-hand")
  try fm.removeItem(atPath: byHand)
  t.expect(Git.recreateWorktree(repo: dir, path: byHand, branch: "feat/by-hand").isOK)
  t.eq(read(byHand + "/base.txt"), "base\n")

  // A branch checked out somewhere else is refused, and nothing is left at the path.
  let elsewhere = try add("feat/elsewhere")
  let other = wtRoot + "/other-path"
  t.expect(!Git.recreateWorktree(repo: dir, path: other, branch: "feat/elsewhere").isOK)
  t.expect(!fm.fileExists(atPath: other))
  t.expect(fm.fileExists(atPath: elsewhere))

  // Nothing is removed while a process still runs in the checkout.
  let busy = try add("feat/busy")
  try fm.createDirectory(atPath: busy + "/sub", withIntermediateDirectories: true)
  let sleeper = Process()
  sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
  sleeper.arguments = ["30"]
  sleeper.currentDirectoryURL = URL(fileURLWithPath: busy + "/sub")
  try sleeper.run()
  t.eq(CheckoutProcesses.running(in: busy)?.map(\.pid), [sleeper.processIdentifier])
  t.eq(CheckoutProcesses.running(in: clean)?.count, 0)
  sleeper.terminate()
  sleeper.waitUntilExit()
  t.eq(CheckoutProcesses.running(in: busy)?.count, 0)

  // Why an agent can't start: the worktree wording only when the whole checkout is gone.
  var gone = ThreadInfo(projectID: UUID(), agent: "claude", cwd: wtRoot + "/nowhere", branch: "feat/x", isWorktree: true)
  t.expect(gone.missingFolderMessage?.contains("Recreate it") == true)
  gone.worktreePath = busy
  gone.cwd = busy + "/missing-subfolder"
  t.eq(gone.missingFolderMessage, "The folder \(busy)/missing-subfolder no longer exists.")
  gone.cwd = busy
  t.eq(gone.missingFolderMessage, nil as String?)

  // Incomplete notes (the index's went missing): the files come back, but the recovery
  // branch, which may hold the only staged copy, is kept and reported.
  let partial = try add("feat/partial")
  write(partial, "base.txt", "staged version\n")
  _ = Git.stage(partial, path: "base.txt")
  write(partial, "base.txt", "working version\n")
  let partialSaved = try Git.removeWorktreeKeepingThreads(path: partial).get()
  let indexNote = refs("refs/walrus/removed/").first { $0.hasSuffix("/index") } ?? "missing"
  sh(dir, ["update-ref", "-d", indexNote])
  let partialBack = try Git.recreateWorktree(repo: dir, path: partial, branch: "feat/partial").get()
  t.expect(partialBack.restoredChanges)
  t.eq(partialBack.recoveryBranch, partialSaved)
  t.eq(read(partial + "/base.txt"), "working version\n")
  t.eq(rev(dir, ["show", "\(partialSaved ?? "missing")^:base.txt"]), "staged version")
  sh(dir, ["branch", "-D", partialSaved ?? "missing"])

  // A recovery branch that was since pointed at another branch is not deleted through.
  let chained = try add("feat/chained")
  write(chained, "wip.txt", "w\n")
  let chainedSaved = try Git.removeWorktreeKeepingThreads(path: chained).get() ?? "missing"
  sh(dir, ["branch", "other-work", chainedSaved])
  sh(dir, ["symbolic-ref", "refs/heads/\(chainedSaved)", "refs/heads/other-work"])
  let chainedBack = try Git.recreateWorktree(repo: dir, path: chained, branch: "feat/chained").get()
  t.expect(chainedBack.restoredChanges)
  t.eq(chainedBack.recoveryBranch, chainedSaved)
  t.expect(Shell.run(["git", "-C", dir, "rev-parse", "--verify", "--quiet", "refs/heads/other-work"]).ok)
  sh(dir, ["symbolic-ref", "--delete", "refs/heads/\(chainedSaved)"])
  sh(dir, ["branch", "-D", "other-work"])

  // A folder that was moved, not deleted, still owns the staged work in git's registration:
  // recreating refuses instead of clearing it.
  let movedAway = try add("feat/moved-away")
  write(movedAway, "staged-only.txt", "s\n")
  _ = Git.stage(movedAway, path: "staged-only.txt")
  try fm.moveItem(atPath: movedAway, toPath: wtRoot + "/elsewhere")
  t.expect(!Git.recreateWorktree(repo: dir, path: movedAway, branch: "feat/moved-away").isOK)
  t.expect(!fm.fileExists(atPath: movedAway))
  try fm.moveItem(atPath: wtRoot + "/elsewhere", toPath: movedAway)
  t.eq(rev(movedAway, ["status", "--porcelain"]), "A  staged-only.txt")

  // Deleting the thread drops its notes and keeps the recovery branch.
  let deleted = try add("feat/deleted")
  write(deleted, "wip.txt", "wip\n")
  let deletedSaved = try Git.removeWorktreeKeepingThreads(path: deleted).get()
  t.eq(refs("refs/walrus/removed/").count, 4)  // head, work, index and the recovery branch's name
  Git.forgetRemovedWorktree(repo: dir, path: deleted)
  t.eq(refs("refs/walrus/removed/"), [])
  t.eq(rev(dir, ["show", "\(deletedSaved ?? "missing"):wip.txt"]), "wip")  // forgetting never deletes the branch
}
