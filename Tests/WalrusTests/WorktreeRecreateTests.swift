import CryptoKit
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
  func refs(_ pattern: String) -> [String] {
    rev(dir, ["for-each-ref", "--format=%(refname)", pattern]).split(separator: "\n").map(String.init)
  }
  func add(_ branch: String) throws -> String { try Git.addWorktree(repo: dir, branch: branch, root: wtRoot).get() }

  // Clean: removed with nothing saved, back on the same branch at the same path.
  let clean = try add("feat/clean")
  write(clean, "work.txt", "w\n")
  _ = Git.stageAll(clean)
  t.expect(Git.commit(clean, message: "work").isOK)
  let cleanHead = rev(clean, ["rev-parse", "HEAD"])
  t.eq(try Git.removeWorktreeKeepingThreads(path: clean).get(), nil as String?)
  t.expect(!fm.fileExists(atPath: clean))
  let cleanNotes = refs("refs/walrus/removed/")
  t.eq(cleanNotes.count, 1)  // the commit it was on; nothing saved
  t.expect(cleanNotes.first?.hasSuffix("/head") == true)
  t.eq(rev(dir, ["rev-parse", "--verify", cleanNotes.first ?? "missing"]), cleanHead)
  t.eq(try Git.recreateWorktree(repo: dir, path: clean, branch: "feat/clean").get(), RecreatedWorktree())
  t.eq(fileText(clean + "/work.txt"), "w\n")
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
  let dirtyHead = rev(dirty, ["rev-parse", "HEAD"])
  let dirtyIndex = rev(dirty, ["write-tree"])
  let saved = try Git.removeWorktreeKeepingThreads(path: dirty).get()
  t.expect(saved?.hasPrefix("walrus-wt-delete-") == true)
  t.expect(!fm.fileExists(atPath: dirty))
  // All five notes, written together: the commit, the saved files, the index, the branch's name
  // and that the files are byte for byte.
  let dirtyNotes = refs("refs/walrus/removed/")
  t.eq(dirtyNotes.map { String($0.split(separator: "/").last ?? "") }.sorted(), ["extras", "head", "index", "recovery", "work"])
  func dirtyNote(_ name: String) -> String { dirtyNotes.first { $0.hasSuffix("/" + name) } ?? "missing" }
  t.eq(rev(dir, ["rev-parse", "--verify", dirtyNote("head")]), dirtyHead)
  t.eq(rev(dir, ["rev-parse", "--verify", dirtyNote("index")]), dirtyIndex)
  t.eq(rev(dir, ["rev-parse", "--verify", dirtyNote("work")]), rev(dir, ["rev-parse", "--verify", "refs/heads/\(saved ?? "missing")"]))
  t.eq(rev(dir, ["symbolic-ref", dirtyNote("recovery")]), "refs/heads/\(saved ?? "missing")")
  var expected = RecreatedWorktree()
  expected.restoredChanges = true
  t.eq(try Git.recreateWorktree(repo: dir, path: dirty, branch: "feat/dirty").get(), expected)
  t.eq(fileText(dirty + "/committed.txt"), "c2\n")
  t.eq(fileText(dirty + "/staged.txt"), "s\n")
  t.eq(fileText(dirty + "/untracked.txt"), "u\n")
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
  t.eq(fileText(moved + "/base.txt"), "base\n")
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
  t.eq(refs("refs/walrus/removed/"), [])
  sh(dir, ["branch", "-D", "feat/lost"])
  t.expect(!Git.recreateWorktree(repo: dir, path: lost, branch: "feat/lost").isOK)
  t.expect(!fm.fileExists(atPath: lost))

  // A folder deleted by hand leaves git's registration behind; recreating clears it.
  let byHand = try add("feat/by-hand")
  try fm.removeItem(atPath: byHand)
  t.expect(Git.recreateWorktree(repo: dir, path: byHand, branch: "feat/by-hand").isOK)
  t.eq(fileText(byHand + "/base.txt"), "base\n")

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

  // Stopping leftovers: only confirmed ones, also one that ignores SIGTERM, and never by number alone.
  func leftover(_ script: String) throws -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", script]
    p.currentDirectoryURL = URL(fileURLWithPath: busy + "/sub")
    try p.run()
    return p
  }
  let polite = try leftover("while :; do sleep 0.1; done")
  let stubborn = try leftover("trap '' TERM; while :; do sleep 0.1; done")
  Thread.sleep(forTimeInterval: 0.3)
  func found(_ p: Process) -> [CheckoutProcesses.Leftover] {
    CheckoutProcesses.leftovers((CheckoutProcesses.running(in: busy) ?? []).filter { $0.pid == p.processIdentifier })
  }
  final class Answer: @unchecked Sendable { var text: String? }
  func stop(_ confirmed: [CheckoutProcesses.Leftover]) -> String? {
    let answer = Answer(), done = DispatchSemaphore(value: 0)
    Task.detached {
      answer.text = await CheckoutProcesses.stop(confirmed, in: busy, grace: 1)
      done.signal()
    }
    done.wait()
    return answer.text
  }
  let first = found(polite), second = found(stubborn)
  t.expect(first.first?.arguments.contains("sleep 0.1") == true, "arguments are shown")
  var reused = first
  reused[0].started += 1
  t.expect(stop(reused) != nil)
  t.expect(polite.isRunning && stubborn.isRunning, "another process with the same number is left alone")
  t.expect(stop(first) != nil, "an unconfirmed one is named")
  t.expect(!polite.isRunning && stubborn.isRunning, "only the confirmed one is stopped")
  t.eq(stop(second), nil)
  t.expect(!stubborn.isRunning, "ignoring SIGTERM")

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
  t.eq(fileText(partial + "/base.txt"), "working version\n")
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
  t.eq(refs("refs/walrus/removed/").count, 5)  // head, work, index, extras and the recovery branch's name
  Git.forgetRemovedWorktree(repo: dir, path: deleted)
  t.eq(refs("refs/walrus/removed/"), [])
  t.eq(rev(dir, ["show", "\(deletedSaved ?? "missing"):wip.txt"]), "wip")  // forgetting never deletes the branch

  try worktreeRecreateGuardTests(t, dir: dir, wtRoot: wtRoot)
  try worktreeRecreatePathFormTests(t, dir: dir, wtRoot: wtRoot)
  try worktreeRecreateRestoreTests(t, dir: dir, wtRoot: wtRoot)
  try checkoutProcessesTests(t, wtRoot: wtRoot)
}

/// Notes under `refs/walrus/removed/`, as full ref names.
private func removedNotes(_ dir: String) -> [String] {
  rev(dir, ["for-each-ref", "--format=%(refname)", "refs/walrus/removed/"]).split(separator: "\n").map(String.init)
}

/// The error a failed recreate gave, nil when it succeeded.
private func failureMessage<V>(_ r: Result<V, GitError>) -> String? {
  if case .failure(let error) = r { return error.message }
  return nil
}

/// The registration folder git keeps for the linked worktree at `path` (read from its `.git` file).
private func adminDir(_ path: String) -> String {
  let link = (try? String(contentsOfFile: path + "/.git", encoding: .utf8)) ?? ""
  let gitdir = link.replacingOccurrences(of: "gitdir: ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
  // Relative with `worktree.useRelativePaths`.
  return URL(fileURLWithPath: gitdir, relativeTo: URL(fileURLWithPath: path, isDirectory: true)).standardizedFileURL.path
}

/// What git lists as worktrees, one path per entry.
private func registeredPaths(_ dir: String) -> [String] {
  rev(dir, ["worktree", "list", "--porcelain"]).split(separator: "\n")
    .filter { $0.hasPrefix("worktree ") }.map { String($0.dropFirst("worktree ".count)) }
}

/// Everything `recreateWorktree` must check before it clears a stale registration: a refusal
/// leaves the registration (and its index, HEAD and anything else in it) exactly as it was.
private func worktreeRecreateGuardTests(_ t: T, dir: String, wtRoot: String) throws {
  let dir = Git.canonicalPath(dir)
  let wtRoot = Git.canonicalPath(wtRoot)  // as git lists it: /private/var, not /var
  let fm = FileManager.default
  func add(_ branch: String, at name: String) -> String {
    let path = wtRoot + "/" + name
    sh(dir, ["worktree", "add", "-q", "-b", branch, path])
    return path
  }
  /// A worktree whose folder was then deleted by hand: git still lists it.
  func stale(_ branch: String, at name: String) throws -> (path: String, admin: String) {
    let path = add(branch, at: name)
    let admin = adminDir(path)
    try fm.removeItem(atPath: path)
    t.expect(registeredPaths(dir).contains(path))
    return (path, admin)
  }

  // A registration holding local-only submodule repositories is not cleared.
  let modules = try stale("feat/modules", at: "with-modules")
  try fm.createDirectory(atPath: modules.admin + "/modules/sub", withIntermediateDirectories: true)
  t.expect(failureMessage(Git.recreateWorktree(repo: dir, path: modules.path, branch: "feat/modules"))?
    .contains("git worktree prune") == true)
  t.expect(fm.fileExists(atPath: modules.admin + "/modules/sub"))
  t.expect(registeredPaths(dir).contains(modules.path))
  // Even a dangling symbolic link named `modules` counts: `lstat`, not `fileExists`.
  try fm.removeItem(atPath: modules.admin + "/modules")
  try fm.createSymbolicLink(atPath: modules.admin + "/modules", withDestinationPath: "/nonexistent-walrus-modules")
  t.expect(!Git.recreateWorktree(repo: dir, path: modules.path, branch: "feat/modules").isOK)
  t.expect(registeredPaths(dir).contains(modules.path))
  try fm.removeItem(atPath: modules.admin + "/modules")
  t.expect(Git.recreateWorktree(repo: dir, path: modules.path, branch: "feat/modules").isOK)
  t.eq(rev(modules.path, ["branch", "--show-current"]), "feat/modules")

  // Nor one in the middle of a merge or a rebase.
  for marker in ["MERGE_HEAD", "rebase-merge"] {
    let op = try stale("feat/op-\(marker.lowercased())", at: "op-\(marker.lowercased())")
    if marker == "MERGE_HEAD" {
      write(op.admin, marker, rev(dir, ["rev-parse", "main"]) + "\n")
    } else {
      try fm.createDirectory(atPath: op.admin + "/" + marker, withIntermediateDirectories: true)
    }
    t.expect(!Git.recreateWorktree(repo: dir, path: op.path, branch: "feat/op-\(marker.lowercased())").isOK)
    t.expect(fm.fileExists(atPath: op.admin + "/" + marker))
    t.expect(registeredPaths(dir).contains(op.path))
    t.expect(!fm.fileExists(atPath: op.path))
    try fm.removeItem(atPath: op.admin + "/" + marker)
    t.expect(Git.recreateWorktree(repo: dir, path: op.path, branch: "feat/op-\(marker.lowercased())").isOK)
  }

  // An index that isn't a regular file is not read as "never checked out".
  let oddIndex = try stale("feat/odd-index", at: "odd-index")
  try fm.removeItem(atPath: oddIndex.admin + "/index")
  try fm.createSymbolicLink(atPath: oddIndex.admin + "/index", withDestinationPath: "/nonexistent-walrus-index")
  t.expect(!Git.recreateWorktree(repo: dir, path: oddIndex.path, branch: "feat/odd-index").isOK)
  t.expect(registeredPaths(dir).contains(oddIndex.path))
  try fm.removeItem(atPath: oddIndex.admin + "/index")
  t.expect(Git.recreateWorktree(repo: dir, path: oddIndex.path, branch: "feat/odd-index").isOK)  // truly absent: nothing staged

  // A dangling symbolic link where the worktree was is something there: refused, link and
  // registration kept.
  let link = try stale("feat/link", at: "dangling-link")
  try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/nonexistent-walrus-target")
  t.expect(failureMessage(Git.recreateWorktree(repo: dir, path: link.path, branch: "feat/link"))?.contains("already exists") == true)
  t.eq(try fm.destinationOfSymbolicLink(atPath: link.path), "/nonexistent-walrus-target")
  t.expect(registeredPaths(dir).contains(link.path))
  try fm.removeItem(atPath: link.path)

  // A file where the parent folder was: refused, nothing cleared.
  let inFile = add("feat/in-file", at: "parent-file/wt")
  try fm.removeItem(atPath: wtRoot + "/parent-file")
  write(wtRoot, "parent-file", "not a folder\n")
  t.expect(failureMessage(Git.recreateWorktree(repo: dir, path: inFile, branch: "feat/in-file"))?.contains("isn't a folder") == true)
  t.expect(registeredPaths(dir).contains(inFile))
  t.eq(try? String(contentsOfFile: wtRoot + "/parent-file", encoding: .utf8), "not a folder\n")
  try fm.removeItem(atPath: wtRoot + "/parent-file")

  // Asked for a branch another worktree has: refused before the stale registration goes.
  let busyBranch = add("feat/busy-branch", at: "busy-branch")
  let wanting = try stale("feat/wanting", at: "wanting")
  let wantingHead = rev(dir, ["rev-parse", "feat/wanting"])
  t.expect(failureMessage(Git.recreateWorktree(repo: dir, path: wanting.path, branch: "feat/busy-branch"))?
    .contains(busyBranch) == true)
  t.expect(registeredPaths(dir).contains(wanting.path))
  t.eq((try? String(contentsOfFile: wanting.admin + "/HEAD", encoding: .utf8))?.trimmingCharacters(in: .newlines),
       "ref: refs/heads/feat/wanting")
  t.eq(rev(dir, ["rev-parse", "feat/wanting"]), wantingHead)
  // The main checkout's branch counts too.
  t.expect(!Git.recreateWorktree(repo: dir, path: wanting.path, branch: "main").isOK)
  t.expect(registeredPaths(dir).contains(wanting.path))

  // A branch that is gone with no commit noted: refused, the registration kept. The message
  // names the branch; for a detached checkout it doesn't talk about a branch at all.
  let gone = failureMessage(Git.recreateWorktree(repo: dir, path: wanting.path, branch: "feat/never-existed"))
  t.expect(gone?.contains("“feat/never-existed” no longer exists") == true)
  t.expect(registeredPaths(dir).contains(wanting.path))
  let detached = failureMessage(Git.recreateWorktree(repo: dir, path: wanting.path, branch: nil))
  t.expect(detached != nil && detached?.contains("branch") == false)
  t.expect(registeredPaths(dir).contains(wanting.path))
  // A revision expression is not a branch: `feat/wanting~0` would check out a detached commit.
  t.expect(!Git.recreateWorktree(repo: dir, path: wanting.path, branch: "feat/wanting~0").isOK)
  t.expect(registeredPaths(dir).contains(wanting.path))
  t.expect(!fm.fileExists(atPath: wanting.path))
  t.expect(Git.recreateWorktree(repo: dir, path: wanting.path, branch: "feat/wanting").isOK)
  t.eq(rev(wanting.path, ["branch", "--show-current"]), "feat/wanting")

  // A missing branch is created again only under a valid name, checked before anything is cleared.
  let renamed = add("feat/renamed", at: "renamed")
  t.eq(try Git.removeWorktreeKeepingThreads(path: renamed).get(), nil as String?)
  let renamedNotes = removedNotes(dir)
  t.eq(renamedNotes.count, 1)
  t.expect(!Git.recreateWorktree(repo: dir, path: renamed, branch: "bad..name").isOK)
  t.expect(!Git.recreateWorktree(repo: dir, path: renamed, branch: "@{-1}").isOK)
  t.eq(removedNotes(dir), renamedNotes)
  t.expect(Git.recreateWorktree(repo: dir, path: renamed, branch: "feat/renamed").isOK)
  t.eq(removedNotes(dir), [])

  // `worktree.useRelativePaths` writes the registration's `gitdir` relative to its folder.
  // Its own repository: the setting turns on a repository extension.
  let relRepo = Git.canonicalPath(makeRepo())
  defer { try? fm.removeItem(atPath: relRepo); try? fm.removeItem(atPath: relRepo + "-rel") }
  write(relRepo, "base.txt", "base\n")
  _ = Git.stageAll(relRepo)
  t.expect(Git.commit(relRepo, message: "base").isOK)
  let relPath = relRepo + "-rel"
  sh(relRepo, ["-c", "worktree.useRelativePaths=true", "worktree", "add", "-q", "-b", "feat/rel", relPath])
  let relAdmin = adminDir(relPath)
  t.expect((try? String(contentsOfFile: relAdmin + "/gitdir", encoding: .utf8))?.hasPrefix("/") == false)
  write(relPath, "staged.txt", "s\n")
  _ = Git.stage(relPath, path: "staged.txt")
  try fm.removeItem(atPath: relPath)
  // Staged work in it is still found (the relative path is read, not skipped)...
  t.expect(!Git.recreateWorktree(repo: relRepo, path: relPath, branch: "feat/rel").isOK)
  t.expect(fm.fileExists(atPath: relAdmin + "/index"))
  // ...and with nothing staged the clean registration is cleared and the checkout made again.
  sh(relRepo, ["--git-dir=\(relAdmin)", "--work-tree=\(relRepo)", "rm", "-q", "--cached", "staged.txt"])
  t.expect(Git.recreateWorktree(repo: relRepo, path: relPath, branch: "feat/rel").isOK)
  t.eq(rev(relPath, ["branch", "--show-current"]), "feat/rel")
  t.eq(rev(relPath, ["status", "--porcelain"]), "")
}

/// The notes are found however the path is spelled: a case-insensitive volume finds a folder
/// under any casing, APFS finds a name in NFC or NFD, and an earlier build keyed notes by the
/// path exactly as `realpath` gave it.
private func worktreeRecreatePathFormTests(_ t: T, dir: String, wtRoot: String) throws {
  let wtRoot = Git.canonicalPath(wtRoot)  // as git lists it: /private/var, not /var
  let fm = FileManager.default
  var restored = RecreatedWorktree()
  restored.restoredChanges = true
  let ignoresCase = (try? URL(fileURLWithPath: wtRoot).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
    .volumeSupportsCaseSensitiveNames == false

  if ignoresCase {
    // Removed as `CaseWT`, asked back as `casewt`: the same folder, the same notes.
    let upper = wtRoot + "/CaseWT"
    sh(dir, ["worktree", "add", "-q", "-b", "feat/case", upper])
    write(upper, "wip.txt", "w\n")
    let caseSaved = try Git.removeWorktreeKeepingThreads(path: upper).get()
    t.expect(caseSaved != nil)
    let lower = wtRoot + "/casewt"
    t.eq(try Git.recreateWorktree(repo: dir, path: lower, branch: "feat/case").get(), restored)
    t.eq(fileText(lower + "/wip.txt"), "w\n")
    t.eq(removedNotes(dir), [])
    t.eq(rev(dir, ["for-each-ref", "refs/heads/\(caseSaved ?? "missing")"]), "")
    // Forgetting under a third spelling drops them too, and keeps the recovery branch.
    let again = try Git.removeWorktreeKeepingThreads(path: wtRoot + "/CASEWT").get()
    t.eq(removedNotes(dir).count, 5)
    Git.forgetRemovedWorktree(repo: dir, path: wtRoot + "/CaseWt")
    t.eq(removedNotes(dir), [])
    t.eq(rev(dir, ["show", "\(again ?? "missing"):wip.txt"]), "w")
    sh(dir, ["branch", "-D", again ?? "missing"])

    // A registration left by a folder deleted by hand matches under another casing too.
    let staleUpper = wtRoot + "/StaleCase"
    sh(dir, ["worktree", "add", "-q", "-b", "feat/stale-case", staleUpper])
    try fm.removeItem(atPath: staleUpper)
    t.expect(Git.recreateWorktree(repo: dir, path: wtRoot + "/stalecase", branch: "feat/stale-case").isOK)
    t.eq(rev(wtRoot + "/stalecase", ["branch", "--show-current"]), "feat/stale-case")
    t.eq(registeredPaths(dir).filter { $0.lowercased().hasSuffix("/stalecase") }.count, 1)
  }

  // Made with a decomposed name, asked back precomposed (and the other way round to forget).
  let nfd = wtRoot + "/cafe\u{301}-wt", nfc = wtRoot + "/caf\u{E9}-wt"
  t.expect(Array(nfd.utf8) != Array(nfc.utf8))
  // Git on macOS precomposes its arguments, so it registers the NFC name; the folder keeps
  // the NFD name it was made with (by `mkdir` here, by any other tool in life), which is
  // what `realpath` returns.
  func addOverDecomposed(_ args: [String]) {
    Shell.run(["/bin/mkdir", nfd])
    sh(dir, ["worktree", "add", "-q"] + args)
  }
  func onDiskIsDecomposed() -> Bool {
    Shell.run(["/bin/ls", wtRoot]).stdout.split(separator: "\n").contains { Array($0.utf8) == Array("cafe\u{301}-wt".utf8) }
  }
  addOverDecomposed(["-b", "feat/unicode", nfd])
  t.expect(onDiskIsDecomposed())
  write(nfd, "wip.txt", "u\n")
  t.expect(try Git.removeWorktreeKeepingThreads(path: nfd).get() != nil)
  t.eq(try Git.recreateWorktree(repo: dir, path: nfc, branch: "feat/unicode").get(), restored)
  t.eq(fileText(nfc + "/wip.txt"), "u\n")
  t.eq(removedNotes(dir), [])
  let unicodeSaved = try Git.removeWorktreeKeepingThreads(path: nfc).get()
  t.eq(removedNotes(dir).count, 5)
  Git.forgetRemovedWorktree(repo: dir, path: nfd)
  t.eq(removedNotes(dir), [])
  sh(dir, ["branch", "-D", unicodeSaved ?? "missing"])
  // A registration left by a folder deleted by hand is matched whichever form is asked for.
  addOverDecomposed([nfd, "feat/unicode"])
  t.expect(onDiskIsDecomposed())
  try fm.removeItem(atPath: nfd)
  t.expect(Git.recreateWorktree(repo: dir, path: nfd, branch: "feat/unicode").isOK)
  t.eq(rev(nfc, ["branch", "--show-current"]), "feat/unicode")

  // Notes an earlier build wrote, keyed by the digest of the exact path, are still read.
  let legacy = wtRoot + "/Legacy-Notes"
  sh(dir, ["worktree", "add", "-q", "-b", "feat/legacy", legacy])
  write(legacy, "wip.txt", "l\n")
  let legacyKey = Git.canonicalPath(legacy)
  let legacySaved = try Git.removeWorktreeKeepingThreads(path: legacy).get()
  let digest = SHA256.hash(data: Data(legacyKey.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
  let oldBase = "refs/walrus/removed/\(digest)"
  let written = removedNotes(dir)
  t.eq(written.count, 5)
  let newBase = String(written[0].prefix(upTo: written[0].lastIndex(of: "/") ?? written[0].endIndex))
  if newBase != oldBase {
    for name in ["head", "work", "index"] {
      sh(dir, ["update-ref", "\(oldBase)/\(name)", rev(dir, ["rev-parse", "\(newBase)/\(name)"])])
    }
    sh(dir, ["symbolic-ref", "\(oldBase)/recovery", rev(dir, ["symbolic-ref", "\(newBase)/recovery"])])
    for name in ["head", "work", "index", "recovery"] { sh(dir, ["update-ref", "--no-deref", "-d", "\(newBase)/\(name)"]) }
    t.eq(removedNotes(dir).filter { $0.hasPrefix(oldBase + "/") }.count, 4)
  }
  t.eq(try Git.recreateWorktree(repo: dir, path: legacy, branch: "feat/legacy").get(), restored)
  t.eq(fileText(legacy + "/wip.txt"), "l\n")
  t.eq(removedNotes(dir), [])
  t.eq(rev(dir, ["for-each-ref", "refs/heads/\(legacySaved ?? "missing")"]), "")
}

/// Putting saved work back: hooks, failures and recovery notes Walrus didn't write.
private func worktreeRecreateRestoreTests(_ t: T, dir: String, wtRoot: String) throws {
  let wtRoot = Git.canonicalPath(wtRoot)  // as git lists it: /private/var, not /var
  let fm = FileManager.default
  func add(_ branch: String) throws -> String { try Git.addWorktree(repo: dir, branch: branch, root: wtRoot).get() }
  func branchExists(_ name: String) -> Bool {
    Shell.run(["git", "-C", dir, "show-ref", "--verify", "--quiet", "refs/heads/\(name)"]).ok
  }
  // Its own hooks folder, set in the repository: a global `core.hooksPath` would hide `.git/hooks`.
  let hooks = rev(dir, ["rev-parse", "--path-format=absolute", "--git-common-dir"]) + "/walrus-test-hooks"
  func hook(_ body: String?) throws {
    let file = hooks + "/post-checkout"
    try? fm.removeItem(atPath: file)
    guard let body else {
      sh(dir, ["config", "--unset", "core.hooksPath"])
      return
    }
    sh(dir, ["config", "core.hooksPath", hooks])
    try fm.createDirectory(atPath: hooks, withIntermediateDirectories: true)
    write(hooks, "post-checkout", "#!/bin/sh\n" + body)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
  }
  defer { try? hook(nil) }

  // A recovery note naming a branch that only looks like Walrus's (`walrus-wt-delete-custom`)
  // is ignored: that branch is never deleted.
  let custom = try add("feat/custom-recovery")
  write(custom, "wip.txt", "c\n")
  let customSaved = try Git.removeWorktreeKeepingThreads(path: custom).get() ?? "missing"
  let recoveryNote = removedNotes(dir).first { $0.hasSuffix("/recovery") } ?? "missing"
  sh(dir, ["branch", "walrus-wt-delete-custom", customSaved])
  sh(dir, ["symbolic-ref", recoveryNote, "refs/heads/walrus-wt-delete-custom"])
  let customBack = try Git.recreateWorktree(repo: dir, path: custom, branch: "feat/custom-recovery").get()
  t.expect(customBack.restoredChanges)
  t.eq(customBack.recoveryBranch, nil as String?)
  t.expect(branchExists("walrus-wt-delete-custom"))
  t.expect(branchExists(customSaved))
  t.eq(fileText(custom + "/wip.txt"), "c\n")
  t.eq(removedNotes(dir), [])
  sh(dir, ["branch", "-D", "walrus-wt-delete-custom", customSaved])

  // A `post-checkout` hook that edits a tracked file and makes another: the saved version
  // replaces its edit (the restore itself runs no hook), and since the checkout then holds a
  // file the saved work didn't, the recovery branch is kept.
  let hooked = try add("feat/hooked")
  write(hooked, "base.txt", "saved edit\n")
  let hookedSaved = try Git.removeWorktreeKeepingThreads(path: hooked).get()
  try hook("echo hook >> base.txt\necho made > hook-made.txt\n")
  let hookedBack = try Git.recreateWorktree(repo: dir, path: hooked, branch: "feat/hooked").get()
  try hook(nil)
  t.expect(hookedBack.restoredChanges)
  t.expect(!hookedBack.restoreFailed)
  t.eq(hookedBack.recoveryBranch, hookedSaved)
  t.eq(fileText(hooked + "/base.txt"), "saved edit\n")
  t.eq(fileText(hooked + "/hook-made.txt"), "made\n")
  t.expect(branchExists(hookedSaved ?? "missing"))
  t.eq(removedNotes(dir), [])
  sh(dir, ["branch", "-D", hookedSaved ?? "missing"])

  // Part of it fails (a hook leaves the index locked): the files are back, what isn't is named,
  // and the notes and recovery branch keep everything.
  let locked = try add("feat/locked")
  write(locked, "base.txt", "locked edit\n")
  write(locked, "untracked.txt", "u\n")
  let lockedSaved = try Git.removeWorktreeKeepingThreads(path: locked).get()
  try hook("touch \"$(git rev-parse --git-dir)/index.lock\"\n")
  let lockedBack = try Git.recreateWorktree(repo: dir, path: locked, branch: "feat/locked").get()
  try hook(nil)
  try? fm.removeItem(atPath: adminDir(locked) + "/index.lock")
  t.expect(lockedBack.restoreFailed)
  t.expect(!lockedBack.restoredChanges && lockedBack.unrestored == ["staged changes"])
  t.expect(lockedBack.leftoverLock?.hasSuffix("/index.lock") == true)
  t.expect(removedNotes(dir).contains { $0.hasSuffix("/work") })
  t.expect(!lockedBack.recreatedBranch)
  t.eq(lockedBack.recoveryBranch, lockedSaved)
  t.eq(fileText(locked + "/base.txt"), "locked edit\n")
  t.eq(fileText(locked + "/untracked.txt"), "u\n")
  t.eq(rev(dir, ["show", "\(lockedSaved ?? "missing"):base.txt"]), "locked edit")
  t.eq(rev(dir, ["show", "\(lockedSaved ?? "missing"):untracked.txt"]), "u")
  sh(dir, ["branch", "-D", lockedSaved ?? "missing"])
}

/// Which processes `CheckoutProcesses` counts as running in a folder, from lsof's own escaping.
private func checkoutProcessesTests(_ t: T, wtRoot: String) throws {
  let wtRoot = Git.canonicalPath(wtRoot)  // as git lists it: /private/var, not /var
  func pids(_ output: String, _ root: String) -> [Int32] { CheckoutProcesses.parse(output, root: root).map(\.pid) }
  let listing = "p10\ncsleep\nn/nowhere-walrus/bar\np11\ncsleep\nn/nowhere-walrus/bar2\np12\ncsleep\nn/nowhere-walrus/bar/sub\n"
  // A sibling sharing the prefix is outside; a trailing slash on the root changes nothing.
  t.eq(pids(listing, "/nowhere-walrus/bar"), [10, 12])
  t.eq(pids(listing, "/nowhere-walrus/bar/"), [10, 12])
  t.eq(pids(listing, "/nowhere-walrus/bar//"), [10, 12])
  t.eq(pids(listing, "/nowhere-walrus/ba"), [])
  t.eq(pids(listing, "/"), [10, 11, 12])

  // lsof's escapes: `\\`, `\t`, `\n`, `\r`, `\b`, `\f`, `^X` for other controls, `\xHH`.
  let odd = "/nowhere-walrus/a\\b\tc\nd\u{1}e\rf\u{8}g\u{C}h\u{1B}i\u{7F}j"
  let escaped = "n/nowhere-walrus/a\\\\b\\tc\\nd^Ae\\rf\\bg\\fh^[i\\x7fj"
  t.eq(pids("p20\ncx\n\(escaped)\n", odd), [20])
  t.eq(pids("p20\ncx\n\(escaped)/deeper\n", odd), [20])
  t.eq(pids("p20\ncx\n\(escaped)2\n", odd), [])
  // Bytes past ASCII come as `\xHH` outside a UTF-8 locale and as they are inside one.
  t.eq(pids("p21\ncx\nn/nowhere-walrus/caf\\xc3\\xa9/x\n", "/nowhere-walrus/caf\u{E9}"), [21])
  t.eq(pids("p21\ncx\nn/nowhere-walrus/caf\u{E9}/x\n", "/nowhere-walrus/caf\u{E9}"), [21])
  // An escape is never its letters: `\b` is a backspace, `\\x41` a backslash and "x41".
  t.eq(pids("p22\ncx\nn/nowhere-walrus/a\\b\n", "/nowhere-walrus/ab"), [])
  t.eq(pids("p22\ncx\nn/nowhere-walrus/a\\\\x41\n", "/nowhere-walrus/aA"), [])
  t.eq(pids("p22\ncx\nn/nowhere-walrus/a\\\\x41\n", "/nowhere-walrus/a\\x41"), [22])
  // lsof leaves `^` itself alone, so `^A` may be the two characters as well as the control.
  t.eq(pids("p23\ncx\nn/nowhere-walrus/x^A\n", "/nowhere-walrus/x^A"), [23])
  t.eq(pids("p23\ncx\nn/nowhere-walrus/x^A\n", "/nowhere-walrus/x\u{1}"), [23])
  t.eq(pids("p23\ncx\nn/nowhere-walrus/^A^B/in\n", "/nowhere-walrus/\u{1}^B"), [23])
  t.eq(pids("p23\ncx\nn/nowhere-walrus/x^\n", "/nowhere-walrus/x^"), [23])
  // The command is unescaped for the message.
  t.eq(CheckoutProcesses.parse("p24\ncmy\\tcmd\\\\x\nn/nowhere-walrus/c\n", root: "/nowhere-walrus/c").map(\.command), ["my\tcmd\\x"])

  // Only a complete listing counts: lsof's 0 or 1 (some files unreadable), with this process in it.
  let own: Int32 = 4242
  let body = "p\(own)\ncwalrus\nn/elsewhere\np30\ncsleep\nn/nowhere-walrus/bar\n"
  func run(_ status: Int32, _ out: String = body, truncated: Bool = false) -> [Int32]? {
    var r = Shell.Result(status: status, stdout: out, stderr: "")
    r.truncated = truncated
    return CheckoutProcesses.listing(r, root: "/nowhere-walrus/bar", own: own)?.map(\.pid)
  }
  t.eq(run(0), [30])
  t.eq(run(1), [30])
  for status: Int32 in [2, 9, 15, 124, 126, 127] { t.eq(run(status), nil as [Int32]?) }
  t.eq(run(0, truncated: true), nil as [Int32]?)
  t.eq(run(0, "p30\ncsleep\nn/nowhere-walrus/bar\n"), nil as [Int32]?)  // cut short before this process
  t.eq(run(0, "p\(own)1\nn/elsewhere\n"), nil as [Int32]?)  // a longer pid isn't this one
  t.eq(CheckoutProcesses.listing(Shell.Result(status: 0, stdout: "p\(own)\nn/nowhere-walrus/bar\n", stderr: ""),
                                 root: "/nowhere-walrus/bar", own: own)?.count, 0)  // never this process itself

  // For real: a process in a folder whose name lsof has to escape, and one in a sibling that
  // shares its prefix.
  let fm = FileManager.default
  let strange = wtRoot + "/odd\\name\twith ^A é"
  try fm.createDirectory(atPath: strange + "/sub", withIntermediateDirectories: true)
  try fm.createDirectory(atPath: strange + "2", withIntermediateDirectories: true)
  func sleeper(in folder: String) throws -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sleep")
    p.arguments = ["30"]
    p.currentDirectoryURL = URL(fileURLWithPath: folder)
    try p.run()
    return p
  }
  let inside = try sleeper(in: strange + "/sub"), beside = try sleeper(in: strange + "2")
  defer { for p in [inside, beside] { p.terminate(); p.waitUntilExit() } }
  t.eq(CheckoutProcesses.running(in: strange)?.map(\.pid), [inside.processIdentifier])
  t.eq(CheckoutProcesses.running(in: strange + "/")?.map(\.pid), [inside.processIdentifier])
  t.eq(CheckoutProcesses.running(in: strange + "2")?.map(\.pid), [beside.processIdentifier])
}
