import Foundation
import WalrusCore

private func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
private func hook(_ repo: String, _ body: String?) throws {
  let file = repo + "/.git/hooks/post-checkout"
  try? FileManager.default.removeItem(atPath: file)
  guard let body else { return }
  try FileManager.default.createDirectory(atPath: repo + "/.git/hooks", withIntermediateDirectories: true)
  try ("#!/bin/sh\n" + body + "\n").write(toFile: file, atomically: true, encoding: .utf8)
  chmod(file, 0o755)
}

/// The removal tests' repository with staged and unstaged edits, removed.
private func removed(_ body: (String, String) throws -> Void) throws {
  try withRemoval { repo, path, _ in
    Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
    defer { Git.configureRemovalRecovery(beside: FileManager.default.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
    write(path, "readme", "staged")
    try git(path, ["add", "readme"])
    write(path, "readme", "edited")
    write(path, "new.txt", "untracked")
    _ = try Git.removeWorktreeKeepingThreads(path: path).get()
    try body(repo, path)
  }
}

private func isBack(_ t: T, _ repo: String, _ path: String, line: UInt = #line) {
  t.eq(text(path + "/readme"), "edited", line: line)
  t.eq(text(path + "/new.txt"), "untracked", line: line)
  t.eq(rev(path, ["show", ":readme"]), "staged", line: line)
  t.eq(rev(repo, ["for-each-ref", "refs/walrus/removed"]), "", line: line)
  t.eq(rev(repo, ["branch", "--list", "walrus-wt-delete-*"]), "", line: line)
  t.expect(!Git.removalPending(path), line: line)
}

/// Git keeps a checkout whose post-checkout hook failed, and only then reports the failure.
func recreateHookTests(_ t: T) throws {
  try removed { repo, path in
    try hook(repo, "echo broken hook >&2; exit 2")
    let result = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
    t.expect(result.restoredChanges && result.recoveryBranch == nil)
    isBack(t, repo, path)
    t.expect(result.hookError?.contains("broken hook") == true, "\(result)")
  }
  // Really no checkout: nothing is recorded as done, and the next try works.
  try removed { repo, path in
    try git(repo, ["worktree", "add", "-q", repo + ".other", "topic"])
    defer { try? FileManager.default.removeItem(atPath: repo + ".other") }
    t.expect(!Git.recreateWorktree(repo: repo, path: path, branch: "topic").isOK)
    t.expect(!FileManager.default.fileExists(atPath: path) && !Git.removalPending(path))
    try git(repo, ["worktree", "remove", repo + ".other"])
    _ = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
    isBack(t, repo, path)
  }
  // A checkout made by hand, or by an older build that lost its way, stands over old notes.
  // Archiving it must not make the saved work unmentioned.
  for edited in [false, true] {
    try removed { repo, path in
      try git(repo, ["worktree", "add", "-q", path, "topic"])
      if edited { write(path, "readme", "second") }
      for _ in 0..<2 {
        let saved = try Git.removeWorktreeKeepingThreads(path: path).get()
        t.eq(saved != nil, edited)
        if edited { break }
        try git(repo, ["worktree", "add", "-q", path, "topic"])
      }
      if !edited { try git(repo, ["worktree", "remove", path]) }
      let result = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
      t.eq(result.earlierBranches, ["walrus-wt-delete-1"])
      t.eq(text(path + "/readme"), edited ? "second" : "original\n")
      t.eq(rev(repo, ["show", "walrus-wt-delete-1:readme"]), "edited")
      // Told once. A later round has nothing to add.
      _ = try Git.removeWorktreeKeepingThreads(path: path).get()
      t.eq(try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get().earlierBranches, [])
    }
  }
  try removed { repo, path in
    try git(repo, ["worktree", "add", "-q", path, "topic"])
    t.eq(try Git.removeWorktreeKeepingBranch(path: path).get(), "walrus-wt-delete-1")
  }
}

func recreateCrashTests(_ t: T) throws {
  func run(_ repo: String, _ action: String) throws -> (status: Int32, out: String) {
    let nonce = UUID().uuidString
    write(repo + "/.git", "removal-test", nonce)
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    p.arguments = ["--removal-worker", repo, nonce, action]
    p.standardOutput = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
  }
  for step in Git.RecreateStep.allCases {
    // Finished by recovery, by asking again, or by a removal that comes first.
    for next in ["recover", "recreate", "archive"] {
      try removed { repo, path in
        t.expect(try run(repo, "recreate-" + step.rawValue).status == SIGKILL, "\(step)")
        t.expect(Git.removalPending(path), "\(step)")
        switch next {
        case "recover": t.expect(!Git.recoverWorktreeRemovals().isEmpty || step == .started, "\(step)")
        case "archive": if step != .started { _ = try Git.removeWorktreeKeepingThreads(path: path).get() }
        default: break
        }
        if next != "recover" || step == .started {
          _ = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
        }
        isBack(t, repo, path)
        t.expect(Git.recoverWorktreeRemovals().isEmpty, "\(step)")
        t.eq(try FileManager.default.contentsOfDirectory(atPath: repo + ".worktrees"), ["topic"])
      }
    }
  }
  // Someone worked in it before recovery ran: leave that alone and say where the rest is.
  try removed { repo, path in
    _ = try run(repo, "recreate-added")
    write(path, "readme", "typed since")
    let notices = Git.recoverWorktreeRemovals()
    t.expect(notices.count == 1 && notices[0].contains("walrus-wt-delete-1"), "\(notices)")
    t.eq(text(path + "/readme"), "typed since")
    t.expect(!Git.removalPending(path) && Git.recoverWorktreeRemovals().isEmpty)
    _ = try Git.removeWorktreeKeepingThreads(path: path).get()
    let result = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
    t.eq(result.earlierBranches, ["walrus-wt-delete-1"])
    t.eq(text(path + "/readme"), "typed since")
  }
}

private func interrupted(_ step: Git.RemovalStep, _ check: (String, String, String) throws -> Void) throws {
  try withRemoval { repo, path, _ in
    write(path, "readme", "edited")
    try interruptRemoval(repo, step)
    Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
    defer { Git.configureRemovalRecovery(beside: FileManager.default.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
    let parked = try FileManager.default.contentsOfDirectory(atPath: repo + ".worktrees").first { $0.hasPrefix(".walrus-removing-") }
    try check(repo, path, repo + ".worktrees/" + (parked ?? ""))
  }
}

/// `update-ref` moves a branch without asking whether a checkout has it.
func rollbackMovedBranchTests(_ t: T) throws {
  let fm = FileManager.default
  for step in [Git.RemovalStep.moved, .verified, .unregistered] {
    try interrupted(step) { repo, path, parked in
      let old = rev(repo, ["rev-parse", "topic"])
      write(repo, "later.txt", "later")
      try git(repo, ["add", "later.txt"])
      try git(repo, ["commit", "-qm", "later"])
      try git(repo, ["update-ref", "refs/heads/topic", "HEAD"])
      for _ in 0..<2 {
        t.expect(Git.recoverWorktreeRemovals().joined().contains("has changed"), "\(step)")
        t.expect(!fm.fileExists(atPath: path) && text(parked + "/readme") == "edited", "\(step)")
      }
      // Its chat can have the new commits.
      let result = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
      t.eq(result.recoveryBranch, "walrus-wt-delete-1")
      t.eq(rev(path, ["status", "--porcelain"]), "")
      t.eq(text(path + "/later.txt"), "later")
      // Back where it was, and the path free: the old checkout fits again.
      try git(repo, ["worktree", "remove", path])
      try git(repo, ["update-ref", "refs/heads/topic", old])
      _ = Git.recoverWorktreeRemovals()
      t.eq(text(path + "/readme"), "edited")
    }
  }
}

func releasedPathTests(_ t: T) throws {
  let makers: [(String) -> Bool] = [
    { Git.addWorktree(repo: $0, branch: "topic", root: "sibling").isOK },
    { repo in
      _ = try? git(repo, ["branch", "-D", "topic"])
      return Git.addOrReuseWorktree(from: repo, newBranch: "topic", root: "sibling").isOK
    },
  ]
  for make in makers {
    try interrupted(.committed) { repo, path, parked in
      t.eq(chmod(parked, 0o555), 0)
      t.expect(Git.recoverWorktreeRemovals().joined().contains(parked))
      t.expect(make(repo), "leftovers of a finished removal blocked a new worktree")
      t.eq(text(path + "/readme"), "original\n")
      write(path, "readme", "new chat")
      t.eq(chmod(parked, 0o755), 0)
      _ = Git.recoverWorktreeRemovals()
      t.expect(!FileManager.default.fileExists(atPath: parked) && text(path + "/readme") == "new chat")
      t.expect(Git.recoverWorktreeRemovals().isEmpty)
    }
  }
  // Undecided removals still hold their path.
  try interrupted(.moved) { repo, _, _ in for make in makers { t.expect(!make(repo)) } }
}

func removedBranchTests(_ t: T) throws {
  let fm = FileManager.default
  for action in ["remove-branch", "discard"] {
    for step in [Git.RemovalStep.moved, .committed, .deleting, .deleted, .finished] {
      for moved in [false, true] {
        try withRemoval { repo, _, _ in
          let nonce = UUID().uuidString
          write(repo + "/.git", "removal-test", nonce)
          let ran = Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, action + "-" + step.rawValue])
          t.expect(ran.status != 0 && ran.status != 2, "\(ran)")
          Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
          defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
          let path = repo + ".worktrees/fresh"
          let has = { rev(repo, ["branch", "--list", "fresh"]) != "" }
          let before = has()
          if moved, before {
            write(repo, "later.txt", "later")
            try git(repo, ["add", "later.txt"])
            try git(repo, ["commit", "-qm", "later"])
            try git(repo, ["update-ref", "refs/heads/fresh", "HEAD"])
          }
          _ = Git.recoverWorktreeRemovals()
          t.expect(Git.recoverWorktreeRemovals().allSatisfy { $0.contains("has changed") }, "\(action) \(step)")
          if step == .moved {
            t.expect(has() && fm.fileExists(atPath: path) != moved, "\(action) \(step) \(moved)")
          } else {
            t.expect(!fm.fileExists(atPath: path))
            t.eq(has(), moved && before, line: #line)
            if !has() { t.expect(Git.addWorktree(from: repo, newBranch: "fresh", root: "sibling").isOK, "\(action) \(step)") }
          }
        }
      }
    }
  }
  // Unmerged commits keep the branch in recovery too, as `git branch -d` does.
  try withRemoval { repo, _, _ in
    let path = try Git.addWorktree(repo: repo, branch: "fresh", root: "sibling").get()
    try git(path, ["commit", "--allow-empty", "-qm", "unmerged"])
    let nonce = UUID().uuidString
    write(repo + "/.git", "removal-test", nonce)
    _ = Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, "remove-branch-committed"])
    Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
    defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
    _ = Git.recoverWorktreeRemovals()
    t.expect(!fm.fileExists(atPath: path) && rev(repo, ["branch", "--list", "fresh"]) != "")
  }
}

/// Foundation's atomic write leaves its second file behind when it is killed.
func staleWriteTests(_ t: T) throws {
  let fm = FileManager.default
  try interrupted(.moved) { repo, path, _ in
    let folder = repo + "/.git/worktree-removals"
    let record = try fm.contentsOfDirectory(atPath: folder).first { $0.hasSuffix(".json") }!
    let stale = [record, record + ".retry", String(record.dropLast(5)) + ".\(UUID()).json", String(record.dropLast(5)) + ".recreating"]
      .map { $0 + ".sb-78413b6f-5iVWns" }
    let others = ["notes.json.sb-78413b6f-5iVWns", record + ".sb-78413b6f-5iVWns.txt", record + ".sb-backup", record + ".copy"]
    for name in stale + others { write(folder, name, "x") }
    try fm.createDirectory(atPath: folder + "/" + record + ".sb-00000000-folder", withIntermediateDirectories: false)
    func left() throws -> Set<String> { Set(try fm.contentsOfDirectory(atPath: folder)) }
    // A write that is still going has the lock.
    let lock = open(folder + "/" + record + ".lock", O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
    t.expect(lock >= 0)
    _ = Git.recoverWorktreeRemovals()
    t.expect(try left().isSuperset(of: stale))
    close(lock)
    _ = Git.recoverWorktreeRemovals()
    t.expect(try left().isDisjoint(with: stale))
    t.expect(try left().isSuperset(of: others + [record + ".sb-00000000-folder"]))
    t.expect(!Git.removalPending(path) && text(path + "/readme") == "edited")
  }
}

/// Walrus and Git both stopped, as in a power cut, part-way through `git worktree add`.
func halfMadeCheckoutTests(_ t: T) throws {
  let fm = FileManager.default
  /// Leaves what Git leaves: its own lock, no index, and some of the files.
  func half(_ body: (String, String, String) throws -> Void) throws {
    try removed { repo, path in
      let nonce = UUID().uuidString
      write(repo + "/.git", "removal-test", nonce)
      _ = Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, "recreate-started"])
      try git(repo, ["worktree", "add", "-q", path, "topic"])
      let admin = rev(path, ["rev-parse", "--absolute-git-dir"])
      write(admin, "locked", "initializing")
      try fm.moveItem(atPath: admin + "/index", toPath: admin + "/index.lock")
      try fm.removeItem(atPath: path + "/readme")
      write(path, "note.nb", "in")  // cut off while it was written
      try body(repo, path, admin)
    }
  }
  for next in ["recover", "recreate"] {
    try half { repo, path, _ in
      if next == "recover" {
        let notices = Git.recoverWorktreeRemovals()
        t.expect(notices.count == 1 && notices[0].contains("are back"), "\(notices)")
      } else { t.expect(try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get().restoredChanges) }
      t.eq(try fm.contentsOfDirectory(atPath: repo + ".worktrees"), ["topic"])
      t.expect(try !fm.contentsOfDirectory(atPath: repo + "/.git").contains { $0.hasPrefix("walrus-unfinished-") })
      isBack(t, repo, path)
      t.expect(Git.recoverWorktreeRemovals().isEmpty)
      t.expect(!Git.worktrees(repo).contains(where: \.isLocked))
    }
  }
  // A file nobody can account for is moved aside, never deleted.
  try half { repo, path, _ in
    write(path, "mine.txt", "mine")
    let message = Git.recoverWorktreeRemovals().joined()
    let kept = try fm.contentsOfDirectory(atPath: repo + ".worktrees").filter { $0 != "topic" }
    t.expect(kept.count == 1 && message.contains(kept[0]), message)
    t.eq(kept.first.flatMap { text(repo + ".worktrees/" + $0 + "/mine.txt") }, "mine")
    isBack(t, repo, path)
  }
  // Git can outlive Walrus. Wait for it.
  try half { repo, path, admin in
    let busy = Process()
    busy.executableURL = URL(fileURLWithPath: "/bin/sh")
    busy.arguments = ["-c", "exec 3<> '\(admin)/index.lock'; echo ready; sleep 60"]
    let pipe = Pipe()
    busy.standardOutput = pipe
    try busy.run()
    _ = pipe.fileHandleForReading.availableData
    let before = try fm.contentsOfDirectory(atPath: path).sorted()
    let notices = Git.recoverWorktreeRemovals()
    t.expect(notices.count == 1 && Git.removalPending(path), "\(notices)")
    t.eq(try fm.contentsOfDirectory(atPath: path).sorted(), before)
    busy.terminate()
    busy.waitUntilExit()
    _ = Shell.run(["pkill", "-P", "\(busy.processIdentifier)"])
    _ = Git.recoverWorktreeRemovals()
    t.expect(!Git.removalPending(path))
  }
  // The user's own lock is not Git's.
  try half { repo, path, admin in
    write(admin, "locked", "on my USB disk")
    _ = Git.recoverWorktreeRemovals()
    t.expect(fm.fileExists(atPath: path) && text(admin + "/locked") == "on my USB disk")
  }
}

/// A missing recovery branch isn't proof that the work is back.
func deletedRecoveryBranchTests(_ t: T) throws {
  func added(_ body: (String, String) throws -> Void) throws {
    try removed { repo, path in
      let nonce = UUID().uuidString
      write(repo + "/.git", "removal-test", nonce)
      _ = Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, "recreate-added"])
      try git(repo, ["branch", "-D", "walrus-wt-delete-1"])
      try body(repo, path)
    }
  }
  try added { repo, path in
    t.expect(Git.recoverWorktreeRemovals().joined().contains("are back"))
    isBack(t, repo, path)
  }
  try added { repo, path in
    write(path, "readme", "typed since")
    let work = rev(repo, ["for-each-ref", "--format=%(objectname)", "refs/walrus/removed/*/work"])
    let message = Git.recoverWorktreeRemovals().joined()
    t.expect(!message.contains("are back") && message.contains(work.prefix(12)), message)
    t.eq(text(path + "/readme"), "typed since")
    t.eq(rev(repo, ["for-each-ref", "--format=%(objectname)", "refs/walrus/removed/*/work"]), work)
  }
}

/// Pruned while its disk was away: the folder is back, but Git no longer knows it.
func forgottenCheckoutTests(_ t: T) throws {
  for step in [Git.RemovalStep.notes, .locked] {
    try interrupted(step) { repo, path, _ in
      let away = repo + ".away"
      defer { try? FileManager.default.removeItem(atPath: away) }
      write(path, ".env", "local")
      try FileManager.default.moveItem(atPath: path, toPath: away)
      if step == .locked { try git(repo, ["worktree", "unlock", path]) }
      try git(repo, ["worktree", "prune", "--expire", "now"])
      try FileManager.default.moveItem(atPath: away, toPath: path)
      _ = Git.recoverWorktreeRemovals()
      t.expect(!Git.removalPending(path) && Git.linkedWorktrees(repo).contains { $0.path == path && $0.branch == "topic" && !$0.isLocked }, "\(step)")
      t.eq(rev(path, ["status", "--porcelain"]), "M readme")
      t.eq(text(path + "/readme"), "edited")
      t.eq(text(path + "/.env"), "local")
    }
  }
}

/// Someone writes while a cut-off checkout is being checked or cleared. Whatever they wrote is
/// still there afterwards, and the user is told where.
func lateWriteTests(_ t: T) throws {
  let fm = FileManager.default
  func contents(_ root: String) -> Set<String> {
    Set((fm.enumerator(atPath: root)?.allObjects as? [String] ?? []).compactMap { text(root + "/" + $0) })
  }
  let writes: [(String, (String) throws -> Void)] = [
    ("new file", { write($0, "mine.txt", "MINE") }),
    ("ignored file", { write($0, ".env", "MINE") }),
    ("in a folder", { try fm.createDirectory(atPath: $0 + "/dist/new", withIntermediateDirectories: true); write($0, "dist/new/a", "MINE") }),
    ("edit", { write($0, "note.nb", "MINE") }),
    ("edit in place", { path in
      let file = open(path + "/dist/index.html", O_WRONLY | O_TRUNC)
      t.expect(file >= 0 && "MINE".withCString { Darwin.write(file, $0, 4) } == 4)
      close(file)
    }),
    // The same length and an older date than the file had.
    ("disguised edit", { path in
      try "MINE!\n".write(toFile: path + "/note.nb", atomically: false, encoding: .utf8)
      try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: path + "/note.nb")
    }),
  ]
  for state in ["unfinished", "added"] {
    for moment in [Git.AsideStep.moved, .checked] {
      for (name, change) in writes {
        for next in ["recover", "recreate"] {
          try removed { repo, path in
            let nonce = UUID().uuidString
            write(repo + "/.git", "removal-test", nonce)
            _ = Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, "recreate-" + (state == "added" ? "added" : "started")])
            if state == "unfinished" {
              try git(repo, ["worktree", "add", "-q", path, "topic"])
              let admin = rev(path, ["rev-parse", "--absolute-git-dir"])
              write(admin, "locked", "initializing")
              try fm.moveItem(atPath: admin + "/index", toPath: admin + "/index.lock")
            }
            var wrote = false
            Git.asideCheckpoint = { step, folder in
              guard step == moment, !folder.contains("/.git/") else { return }
              do { try change(folder); wrote = true } catch { t.fail("\(error)") }
            }
            defer { Git.asideCheckpoint = nil }
            let told: String
            if next == "recover" { told = Git.recoverWorktreeRemovals().joined() }
            else { told = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get().keptFolders.joined() }
            Git.asideCheckpoint = nil
            let label = "\(state), \(moment), \(name), \(next)"
            let kept = try fm.contentsOfDirectory(atPath: repo + ".worktrees").filter { $0 != "topic" }
            t.expect(wrote && kept.count == 1 && told.contains(kept[0]), "\(label): \(kept) \(told)")
            t.expect(kept.contains { contents(repo + ".worktrees/" + $0).contains { $0.hasPrefix("MINE") } }, label)
            isBack(t, repo, path)
            t.expect(Git.recoverWorktreeRemovals().isEmpty, label)
          }
        }
      }
    }
  }
  // Killed between moving it and clearing it: found again by name, and still reported.
  for keep in [false, true] {
    try removed { repo, path in
      let nonce = UUID().uuidString
      write(repo + "/.git", "removal-test", nonce)
      func run(_ action: String) -> Shell.Result { Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, action]) }
      _ = run("recreate-added")
      _ = run("aside")
      let folder = try fm.contentsOfDirectory(atPath: repo + ".worktrees").first { $0.contains("-unfinished-") }
      guard let folder else { return t.fail("not moved aside") }
      if keep { write(repo + ".worktrees/" + folder, "mine.txt", "MINE") }
      let told = Git.recoverWorktreeRemovals().joined()
      isBack(t, repo, path)
      t.eq(told.contains(folder), keep, told)
      t.eq(text(repo + ".worktrees/" + folder + "/mine.txt"), keep ? "MINE" : nil)
    }
  }
  // Something staged there is only in its registration.
  try removed { repo, path in
    let nonce = UUID().uuidString
    write(repo + "/.git", "removal-test", nonce)
    _ = Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, "recreate-added"])
    Git.asideCheckpoint = { step, folder in
      if step == .moved, folder.contains("/.git/") { write(folder, "refs-note", "MINE") }
    }
    defer { Git.asideCheckpoint = nil }
    let told = Git.recoverWorktreeRemovals().joined()
    let kept = try fm.contentsOfDirectory(atPath: repo + "/.git").first { $0.hasPrefix("walrus-unfinished-") }
    t.expect(kept.map { told.contains($0) && text(repo + "/.git/" + $0 + "/refs-note") == "MINE" } == true, told)
    isBack(t, repo, path)
  }
}

private extension T {
  func eq<V: Equatable>(_ a: V, _ b: V, _ note: String, line: UInt = #line) { expect(a == b, "\(note): \(a) != \(b)", line: line) }
}

/// Only Walrus is killed. Git goes on, and so does the hook it started.
func outlivingGitTests(_ t: T) throws {
  let fm = FileManager.default
  for edits in [false, true] {
    // `ps` prints other than ASCII letters as escapes unless a UTF-8 locale is set.
    let made = Git.canonicalPath(makeRepo()), repo = made.replacingOccurrences(of: "walrus-git-", with: "walrus-git-café-")
    try fm.moveItem(atPath: made, toPath: repo)
    defer { removeCheckout(repo) }
    Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
    defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
    write(repo, "readme", "original\n")
    try git(repo, ["add", "."])
    try git(repo, ["commit", "-qm", "base"])
    let path = try Git.addWorktree(repo: repo, branch: "topic", root: "sibling").get()
    write(path, "readme", "staged")
    try git(path, ["add", "readme"])
    write(path, "readme", "edited")
    write(path, "new.txt", "untracked")
    _ = try Git.removeWorktreeKeepingThreads(path: path).get()
    let flags = repo + "/.git/flags"
    try fm.createDirectory(atPath: flags, withIntermediateDirectories: false)
    try hook(repo, "touch '\(flags)/started'; while [ ! -e '\(flags)/go' ]; do sleep 0.05; done; \(edits ? "echo hook > readme; " : "")touch '\(flags)/done'")
    let nonce = UUID().uuidString
    write(repo + "/.git", "removal-test", nonce)
    let worker = Process()
    worker.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    worker.arguments = ["--removal-worker", repo, nonce, "recreate-never"]
    worker.standardOutput = FileHandle.nullDevice
    try worker.run()
    t.expect(spin(20) { fm.fileExists(atPath: flags + "/started") })
    kill(worker.processIdentifier, SIGKILL)
    worker.waitUntilExit()
    let notes = rev(repo, ["for-each-ref", "refs/walrus/removed"])
    for _ in 0..<2 {
      let notices = Git.recoverWorktreeRemovals()
      t.expect(notices.count == 1 && Git.removalPending(path), "\(notices)")
      t.eq(rev(repo, ["for-each-ref", "refs/walrus/removed"]), notes)
      t.eq(rev(repo, ["show", "walrus-wt-delete-1:readme"]), "edited")
      t.eq(text(path + "/readme"), "original\n")
    }
    write(flags, "go", "")
    t.expect(spin(20) { fm.fileExists(atPath: flags + "/done") })
    try hook(repo, nil)
    var message = ""
    t.expect(spin(20) { message += Git.recoverWorktreeRemovals().joined(); return !Git.removalPending(path) }, message)
    if edits {
      t.expect(message.contains("walrus-wt-delete-1"), message)
      t.eq(text(path + "/readme"), "hook\n")
      t.eq(rev(repo, ["show", "walrus-wt-delete-1:readme"]), "edited")
    } else { isBack(t, repo, path) }
  }
}

/// A leftover branch does no harm. Recovery deletes one only if it is surely unused and ours.
func branchInUseTests(_ t: T) throws {
  let fm = FileManager.default
  func killed(_ action: String, _ body: (String) throws -> Void) throws {
    try withRemoval { repo, _, _ in
      let nonce = UUID().uuidString
      write(repo + "/.git", "removal-test", nonce)
      _ = Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, action + "-committed"])
      Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
      defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
      t.expect(rev(repo, ["branch", "--list", "fresh"]) != "")
      try body(repo)
    }
  }
  func there(_ repo: String) -> Bool { rev(repo, ["branch", "--list", "fresh"]).contains("fresh") }
  for action in ["remove-branch", "discard"] {
    try killed(action) { repo in
      _ = Git.recoverWorktreeRemovals()
      t.expect(!there(repo), "\(action): not deleted at all")
    }
    for use in ["bisect", "rebase"] {
      try killed(action) { repo in
        let other = repo + ".other"
        defer { try? fm.removeItem(atPath: other) }
        try git(repo, ["worktree", "add", "-q", other, "fresh"])
        if use == "bisect" {
          try git(other, ["bisect", "start", "HEAD", "HEAD~1"])
          try git(other, ["checkout", "-q", "--detach"])
        } else {
          _ = Shell.run(["git", "-C", other, "-c", "sequence.editor=printf 'break\\n' >", "rebase", "-i", "HEAD~1"])
        }
        t.expect(Git.worktrees(repo).contains { $0.path == other && $0.isDetached }, use)
        _ = Git.recoverWorktreeRemovals()
        t.expect(there(repo), "\(action), \(use)")
        t.expect(Shell.run(["git", "-C", other] + (use == "bisect" ? ["bisect", "reset"] : ["rebase", "--abort"])).ok, use)
      }
    }
    try killed(action) { repo in
      let tip = rev(repo, ["rev-parse", "fresh"])
      try git(repo, ["branch", "-D", "fresh"])
      Thread.sleep(forTimeInterval: 1.1)
      try git(repo, ["branch", "fresh", tip])
      _ = Git.recoverWorktreeRemovals()
      t.expect(there(repo), "\(action), remade")
      // A launch that wants the name gets the next one, and finds it again.
      let recovery = FreshWorktrees.Recovery(launchID: UUID(), stateURL: URL(fileURLWithPath: repo + "/.git/ramble/state.json"))
      let first = try Git.addOrReuseWorktree(from: repo, newBranch: "fresh", root: "sibling", recovery: recovery).get()
      t.expect(first.worktree.branch == "fresh-2" && !first.reused)
      let again = try Git.addOrReuseWorktree(from: repo, newBranch: "fresh", root: "sibling", recovery: recovery).get()
      t.expect(again.worktree.path == first.worktree.path && again.reused && again.worktree.branch == "fresh-2")
      t.expect(there(repo))
    }
    // Without a reflog nothing says whose it is.
    try killed(action) { repo in
      try fm.removeItem(atPath: repo + "/.git/logs/refs/heads/fresh")
      _ = Git.recoverWorktreeRemovals()
      t.expect(there(repo), "\(action), no log")
    }
  }
}

/// The disk was erased, replaced or lost. Giving up only sets the record aside.
func lostDiskTests(_ t: T) throws {
  let fm = FileManager.default
  for step in [Git.RemovalStep.notes, .moved, .committed] {
    for copy in [false, true] {
      try interrupted(step) { repo, path, _ in
        let folder = repo + "/.git/worktree-removals", trees = repo + ".worktrees", real = repo + ".real"
        defer { try? fm.removeItem(atPath: real) }
        let record = URL(fileURLWithPath: folder + "/" + (try fm.contentsOfDirectory(atPath: folder).first { $0.hasSuffix(".json") }!))
        let data = try Data(contentsOf: record)
        // Another disk with a copy of the folders, or none at all.
        var job = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        for field in ["rootID", "parentID"] {
          var identity = job[field] as! [String: Any]
          identity["volume"] = "00000000-0000-0000-0000-000000000000"
          job[field] = identity
        }
        try JSONSerialization.data(withJSONObject: job).write(to: record)
        try fm.moveItem(atPath: trees, toPath: real)
        if copy { try fm.copyItem(atPath: real, toPath: trees) }
        let locks = { rev(repo, ["worktree", "list", "--porcelain"]).components(separatedBy: "locked Walrus removal").count }
        let before = locks()
        guard let notice = Git.recoverWorktreeRemovals(projects: [repo]).first(where: \.diskMissing) else { return t.fail("\(step): not offered") }
        t.expect(!notice.canDismiss && notice.message.contains("right disk"))
        // Dismiss is for folders that are known to be gone. This needs its own confirmation.
        t.expect(!Git.dismissRemoval(notice).isOK && Git.removalPending(path))
        t.expect(Git.dismissRemoval(notice, givingUpDisk: true).isOK)
        t.expect(!Git.removalPending(path))
        t.expect(Git.recoverWorktreeRemovals(projects: [repo]).isEmpty)
        t.eq(locks(), before)
        t.eq(text(real + "/" + (step == .notes ? "topic" : try fm.contentsOfDirectory(atPath: real)[0]) + "/readme"), "edited")
        if copy { t.eq(try fm.contentsOfDirectory(atPath: trees), try fm.contentsOfDirectory(atPath: real)) }
        // The chat can go on in a new checkout, wherever Git let go of the old one.
        if step != .notes {
          if copy { try fm.removeItem(atPath: trees) }
          try fm.createDirectory(atPath: trees, withIntermediateDirectories: false)
          t.expect(try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get().restoredChanges, "\(step)")
          t.eq(text(path + "/readme"), "edited")
        }
        // The disk is back after all, and with it the removal. A newer checkout is left alone.
        let aside = try fm.contentsOfDirectory(atPath: folder).first { $0.hasSuffix(".dismissed") }!
        try data.write(to: URL(fileURLWithPath: folder + "/" + aside))
        let now = text(path + "/readme")
        try? fm.moveItem(atPath: trees, toPath: repo + ".newer")
        try fm.moveItem(atPath: real, toPath: trees)
        if step != .notes { try? fm.moveItem(atPath: repo + ".newer/topic", toPath: path) }
        try? fm.removeItem(atPath: repo + ".newer")
        let returned = Git.recoverWorktreeRemovals(projects: [repo])
        t.expect(!returned.isEmpty, "\(step): the removal didn't return")
        t.eq(text(path + "/readme"), step == .notes ? "edited" : now, "\(step)")
      }
    }
  }
  // A disk that is there says nothing of the kind.
  try interrupted(.moved) { repo, path, parked in
    try fm.moveItem(atPath: parked, toPath: repo + ".rescue")
    defer { try? fm.removeItem(atPath: repo + ".rescue") }
    guard let notice = Git.recoverWorktreeRemovals(projects: [repo]).first else { return t.fail("not reported") }
    t.expect(!notice.diskMissing && notice.canDismiss)
  }
}

/// A checkout nobody touched leaves nothing behind, whatever kinds of files it has.
func unfinishedKindsTests(_ t: T) throws {
  let fm = FileManager.default
  for kind in ["links", "moved branch", "no notes"] {
    try withRemoval { repo, path, _ in
      Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
      defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
      try fm.createSymbolicLink(atPath: path + "/link", withDestinationPath: "readme")
      try fm.createSymbolicLink(atPath: path + "/broken", withDestinationPath: "../nowhere")
      try git(path, ["add", "."])
      try git(path, ["commit", "-qm", "links"])
      write(path, "readme", "edited")
      _ = try Git.removeWorktreeKeepingThreads(path: path).get()
      if kind == "moved branch" {
        try git(repo, ["worktree", "add", "-q", repo + ".other", "topic"])
        write(repo + ".other", "later", "later")
        try git(repo + ".other", ["add", "."])
        try git(repo + ".other", ["commit", "-qm", "later"])
        try git(repo, ["worktree", "remove", repo + ".other"])
      }
      if kind == "no notes" { Git.forgetRemovedWorktree(repo: repo, path: path) }
      let nonce = UUID().uuidString
      write(repo + "/.git", "removal-test", nonce)
      _ = Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, "recreate-started"])
      try git(repo, ["worktree", "add", "-q", path, "topic"])
      let admin = rev(path, ["rev-parse", "--absolute-git-dir"])
      write(admin, "locked", "initializing")
      try fm.moveItem(atPath: admin + "/index", toPath: admin + "/index.lock")
      let told = Git.recoverWorktreeRemovals().joined()
      t.expect(!told.contains("unfinished"), "\(kind): \(told)")
      t.eq(try fm.contentsOfDirectory(atPath: repo + ".worktrees"), ["topic"])
      t.expect(try !fm.contentsOfDirectory(atPath: repo + "/.git").contains { $0.hasPrefix("walrus-unfinished-") }, kind)
      t.eq(try fm.destinationOfSymbolicLink(atPath: path + "/broken"), "../nowhere")
      t.eq(text(path + "/readme"), kind == "links" ? "edited" : "original\n")
    }
  }
}

/// Stopped while Walrus put files back: Git's lock stays, and one file is half written.
func restoreCutOffTests(_ t: T) throws {
  let fm = FileManager.default
  for (kind, change) in [
    ("lock only", { _ in }),
    ("restored", { path in write(path, "readme", "edited"); write(path, "new.txt", "untracked") }),
    ("half", { path in write(path, "readme", "edi"); write(path, "new.txt", "untr") }),
    ("old files gone", { path in try? FileManager.default.removeItem(atPath: path + "/readme") }),
  ] as [(String, (String) -> Void)] {
    for next in ["recover", "recreate"] {
      try removed { repo, path in
        let nonce = UUID().uuidString
        write(repo + "/.git", "removal-test", nonce)
        _ = Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, "recreate-added"])
        let admin = rev(path, ["rev-parse", "--absolute-git-dir"])
        change(path)
        write(admin, "index.lock", "")
        if next == "recover" { t.expect(Git.recoverWorktreeRemovals().joined().contains("are back"), kind) }
        else { t.expect(try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get().restoredChanges, kind) }
        isBack(t, repo, path)
        t.expect(!fm.fileExists(atPath: rev(path, ["rev-parse", "--absolute-git-dir"]) + "/index.lock"), kind)
        t.expect(Git.removeWorktreeKeepingThreads(path: path).isOK, kind)
      }
    }
  }
  // Something runs in the checkout. The lock can be its own, even if it isn't open.
  try removed { repo, path in
    let nonce = UUID().uuidString
    write(repo + "/.git", "removal-test", nonce)
    _ = Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, "recreate-added"])
    let lock = rev(path, ["rev-parse", "--absolute-git-dir"]) + "/index.lock"
    write((lock as NSString).deletingLastPathComponent, "index.lock", "theirs")
    let busy = Process()
    busy.executableURL = URL(fileURLWithPath: "/bin/sleep")
    busy.arguments = ["60"]
    busy.currentDirectoryURL = URL(fileURLWithPath: path)
    try busy.run()
    let told = Git.recoverWorktreeRemovals().joined()
    t.expect(told.contains("sleep") && Git.removalPending(path) && text(lock) == "theirs", told)
    busy.terminate()
    busy.waitUntilExit()
    _ = Git.recoverWorktreeRemovals()
    isBack(t, repo, path)
  }
  // Someone's edit beside the lock: nothing is moved, and the lock is named.
  try removed { repo, path in
    let nonce = UUID().uuidString
    write(repo + "/.git", "removal-test", nonce)
    _ = Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, "recreate-added"])
    let lock = rev(path, ["rev-parse", "--absolute-git-dir"]) + "/index.lock"
    write((lock as NSString).deletingLastPathComponent, "index.lock", "")
    write(path, "readme", "typed since")
    let told = Git.recoverWorktreeRemovals().joined()
    t.expect(told.contains(lock) && told.contains("walrus-wt-delete-1"), told)
    t.eq(text(path + "/readme"), "typed since")
    t.expect(fm.fileExists(atPath: lock))
  }
}

func blockedRecoveryTests(_ t: T) throws {
  let fm = FileManager.default
  // Git was stopped while it wrote refs. Walrus can't know whose lock it is, so it says which.
  for kind in ["packed-refs", "note"] {
    try interrupted(.moved) { repo, path, _ in
      let head = rev(repo, ["for-each-ref", "--format=%(refname)", "refs/walrus/removed/*/head"])
      let lock = repo + "/.git/" + (kind == "note" ? head : "packed-refs") + ".lock"
      if kind == "packed-refs" { try git(repo, ["pack-refs", "--all"]) }
      write((lock as NSString).deletingLastPathComponent, (lock as NSString).lastPathComponent, "")
      let told = Git.recoverWorktreeRemovals().joined()
      t.expect(told.contains(lock) && fm.fileExists(atPath: lock), told)
      t.eq(text(path + "/readme"), "edited")
      try fm.removeItem(atPath: lock)
      _ = Git.recoverWorktreeRemovals()
      t.expect(!Git.removalPending(path), kind)
    }
  }
  // Pruned, and Git gave the registration's name to another worktree.
  try interrupted(.notes) { repo, path, _ in
    let away = repo + ".away"
    defer { try? fm.removeItem(atPath: away) }
    try fm.moveItem(atPath: path, toPath: away)
    try git(repo, ["worktree", "prune", "--expire", "now"])
    try git(repo, ["worktree", "add", "-q", "-b", "other", repo + ".worktrees/sub/topic"])
    try fm.moveItem(atPath: away, toPath: path)
    let told = Git.recoverWorktreeRemovals().joined()
    t.expect(told.contains(repo + ".worktrees/sub/topic") && told.contains("Move"), told)
    // Doing what it says gets the chat going again.
    try fm.moveItem(atPath: path, toPath: away)
    _ = Git.recoverWorktreeRemovals(projects: [repo])
    t.expect(!Git.removalPending(path))
    t.expect(try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get().restoredChanges)
    t.eq(text(path + "/readme"), "edited")
    t.eq(text(away + "/readme"), "edited")
  }
}

/// Someone opens the new checkout before Walrus has put the saved work back into it.
func earlyWriteTests(_ t: T) throws {
  try removed { repo, path in
    Git.recreateCheckpoint = { step in
      guard step == .added else { return }
      write(path, "dist/index.html", "MINE")
      write(path, "mine.txt", "MINE")
    }
    defer { Git.recreateCheckpoint = nil }
    let result = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
    t.eq(text(path + "/dist/index.html"), "MINE")
    t.eq(text(path + "/mine.txt"), "MINE")
    t.eq(text(path + "/readme"), "edited")
    t.eq(text(path + "/new.txt"), "untracked")
    t.eq(rev(path, ["show", ":readme"]), "staged")
    // Not exactly what was saved, so that stays too.
    t.expect(result.restoredChanges && result.recoveryBranch == "walrus-wt-delete-1", "\(result)")
  }
}

/// A hook that always takes too long must not be started again and again.
func slowHookTests(_ t: T) throws {
  try removed { repo, path in
    try hook(repo, "echo x >> '\(repo)/.git/hook-runs'; sleep 3")
    Git.recreateTimeLimit = 1
    defer { Git.recreateTimeLimit = 120 }
    guard case .failure(let error) = Git.recreateWorktree(repo: repo, path: path, branch: "topic") else { return t.fail("no timeout") }
    t.expect(error.message.contains("too long"), error.message)
    var said = ""
    t.expect(spin(20) { said += Git.recoverWorktreeRemovals().filter { !$0.contains("still making") }.joined(); return !Git.removalPending(path) }, said)
    t.expect(said.contains("post-checkout") && said.contains("walrus-wt-delete-1"), said)
    for _ in 0..<3 { t.expect(Git.recoverWorktreeRemovals().isEmpty) }
    t.eq(text(repo + "/.git/hook-runs"), "x\n")
    t.expect(!FileManager.default.fileExists(atPath: path))
    // Once the hook is quicker, everything is still there to put back.
    try hook(repo, nil)
    _ = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
    isBack(t, repo, path)
  }
}

func recoveryBranchLockTests(_ t: T) throws {
  try withRemoval { repo, path, _ in
    write(path, "readme", "edited")
    let lock = repo + "/.git/refs/heads/walrus-wt-delete-1.lock"
    write(repo + "/.git/refs/heads", "walrus-wt-delete-1.lock", "")
    let result = Git.removeWorktreeKeepingThreads(path: path)
    t.eq(try? result.get(), "walrus-wt-delete-2")
    t.expect(FileManager.default.fileExists(atPath: lock))
    t.eq(rev(repo, ["show", "walrus-wt-delete-2:readme"]), "edited")
    try FileManager.default.removeItem(atPath: lock)
  }
}

/// Nothing counts as back until its bytes were compared with what was saved.
func incompleteRestoreTests(_ t: T) throws {
  let fm = FileManager.default
  let big = String(repeating: "0123456789abcdef", count: 200_000)  // 3.2 MB
  func withBig(_ body: (String, String) throws -> Void) throws {
    try withRemoval { repo, path, _ in
      Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
      defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
      write(path, "readme", big)
      write(path, "untracked", big + "u")
      write(path, "small", "small")
      write(path, "note.nb", "edited\n")
      _ = try Git.removeWorktreeKeepingThreads(path: path).get()
      try body(repo, path)
    }
  }
  // Writes that stop half-way. A limit on the size of a file does what a full disk does.
  try withBig { repo, path in
    let nonce = UUID().uuidString
    write(repo + "/.git", "removal-test", nonce)
    let limited = Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, "recreate-limited"]).stdout
    t.expect(limited.contains("restoredChanges: false") && limited.contains(#"unrestored: ["readme", "untracked"]"#), limited)
    t.eq(text(path + "/readme"), "original\n")
    t.expect(!fm.fileExists(atPath: path + "/untracked"))
    t.eq(text(path + "/small"), "small")
    t.eq(text(path + "/note.nb"), "edited\n")
    t.eq(rev(repo, ["show", "walrus-wt-delete-1:readme"]).count, big.count)
    t.expect(rev(repo, ["for-each-ref", "refs/walrus/removed"]).contains("/work"))
    t.eq(try fm.contentsOfDirectory(atPath: repo + ".worktrees"), ["topic"])
  }
  // Nothing can be written at all, so Git can't even compare. That isn't someone's work.
  for step in ["added", "written"] {
    try removed { repo, path in
      let nonce = UUID().uuidString
      write(repo + "/.git", "removal-test", nonce)
      func run(_ action: String) -> String { Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, action]).stdout }
      _ = run("recreate-" + step)
      for _ in 0..<2 {
        let said = run("recover-nothing")
        t.expect(said.contains("Couldn’t check") && said.contains("walrus-wt-delete-1") && !said.contains("changed since"), said)
        t.expect(Git.removalPending(path) && rev(repo, ["for-each-ref", "refs/walrus/removed"]).contains("/work"), step)
        t.eq(try fm.contentsOfDirectory(atPath: repo + ".worktrees"), ["topic"])
      }
      t.expect(run("recover").contains("are back"), step)
      isBack(t, repo, path)
    }
  }
  // Git can't give the bytes at all.
  for damage in ["missing", "damaged"] {
    try removed { repo, path in
      let id = rev(repo, ["rev-parse", "walrus-wt-delete-1:readme"]), object = repo + "/.git/objects/\(id.prefix(2))/\(id.dropFirst(2))"
      chmod(object, 0o644)
      if damage == "missing" { try fm.removeItem(atPath: object) } else { write((object as NSString).deletingLastPathComponent, (object as NSString).lastPathComponent, "") }
      let done = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
      t.expect(done.unrestored == ["readme"] && done.restoreFailed && done.recoveryBranch == "walrus-wt-delete-1", "\(done)")
      t.eq(text(path + "/readme"), "original\n")
      t.eq(text(path + "/new.txt"), "untracked")
    }
  }
  // Someone saves a file while the saved ones are being prepared. Theirs stays, and is named.
  try withRemoval { repo, path, _ in
    Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
    defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
    write(path, "readme", "edited")
    write(path, "new.txt", "untracked")
    write(path, "small", "small")
    try fm.removeItem(atPath: path + "/note.nb")
    _ = try Git.removeWorktreeKeepingThreads(path: path).get()
    Git.recreateCheckpoint = { step in
      guard step == .prepared else { return }
      write(path, "readme", "MINE")
      write(path, "new.txt", "MINE")
      write(path, "note.nb", "MINE")
    }
    defer { Git.recreateCheckpoint = nil }
    let done = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
    t.expect(done.unrestored.sorted() == ["new.txt", "note.nb", "readme"], "\(done)")
    for name in ["readme", "new.txt", "note.nb"] { t.eq(text(path + "/" + name), "MINE") }
    t.eq(text(path + "/small"), "small")
    t.eq(try fm.contentsOfDirectory(atPath: repo + ".worktrees"), ["topic"])
  }
  // A file without saved changes, edited while Walrus looks for ones Git wrote differently.
  for step in [Git.RecreateStep.compared, .prepared] {
    try removed { repo, path in
      Git.recreateCheckpoint = { if $0 == step { write(path, "dist/index.html", "MINE") } }
      defer { Git.recreateCheckpoint = nil }
      let done = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
      t.eq(text(path + "/dist/index.html"), "MINE")
      t.expect(done.unrestored == [] && done.restoredChanges && done.recoveryBranch == "walrus-wt-delete-1", "\(step): \(done)")
      t.eq(text(path + "/readme"), "edited")
    }
  }
  // Once a file is back, an edit to it is just an edit.
  try removed { repo, path in
    Git.recreateCheckpoint = { if $0 == .written { write(path, "readme", "MINE") } }
    defer { Git.recreateCheckpoint = nil }
    let done = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
    t.expect(done.unrestored == [] && done.restoredChanges && done.recoveryBranch == "walrus-wt-delete-1", "\(done)")
    t.eq(text(path + "/readme"), "MINE")
    t.eq(text(path + "/new.txt"), "untracked")
  }
}

/// A real disk that runs full. WALRUS_REMOVAL_VOLUMES=1, because it mounts an image.
func fullDiskTests(_ t: T) throws {
  guard ProcessInfo.processInfo.environment["WALRUS_REMOVAL_VOLUMES"] == "1" else { return }
  let fm = FileManager.default
  let temp = URL(fileURLWithPath: Git.canonicalPath(fm.temporaryDirectory.path)).appendingPathComponent("walrus-full-\(UUID())")
  try fm.createDirectory(at: temp, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: temp) }
  let volume = temp.path + "/disk", image = temp.path + "/disk.dmg"
  func disk(_ args: [String]) throws {
    let result = Shell.run(["/usr/bin/hdiutil"] + args, timeout: 90)
    guard result.ok else { throw GitError(result.stderr) }
  }
  try fm.createDirectory(atPath: volume, withIntermediateDirectories: true)
  try disk(["create", "-quiet", "-size", "64m", "-fs", "APFS", "-volname", "WalrusFull", image])
  try disk(["attach", "-quiet", "-nobrowse", "-noautoopen", "-mountpoint", volume, image])
  defer { _ = Shell.run(["/usr/bin/hdiutil", "detach", "-quiet", "-force", volume], timeout: 60) }
  let big = String(repeating: "0123456789abcdef", count: 750_000)  // 12 MB
  for kind in ["edited", "untracked", "line endings"] {
    for next in ["recreate", "recover"] {
      let repo = Git.canonicalPath(makeRepo())
      defer { removeCheckout(repo) }
      Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
      defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
      if kind == "line endings" { write(repo, ".gitattributes", "big text eol=crlf\n") }
      let lines = String(repeating: "0123456789abcde\n", count: 750_000)
      write(repo, "big", kind == "line endings" ? lines : "small\n")
      write(repo, "other", "other\n")
      try git(repo, ["add", "."])
      try git(repo, ["commit", "-qm", "base"])
      let path = try Git.addWorktree(repo: repo, branch: "topic", root: volume + "/" + UUID().uuidString).get()
      let name = kind == "untracked" ? "new" : "big"
      let fresh = text(path + "/" + name)
      write(path, name, kind == "line endings" ? lines : big)
      write(path, "other", "edited\n")
      let want = text(path + "/" + name)
      _ = try Git.removeWorktreeKeepingThreads(path: path).get()

      let hook = repo + "/.git/hooks/post-checkout", fill = volume + "/fill"
      // Room for the checkout, then almost none.
      try fm.createDirectory(atPath: repo + "/.git/hooks", withIntermediateDirectories: true)
      try "#!/bin/sh\nfree=$(df -k '\(volume)' | awk 'NR==2 {print $4}')\n[ $free -gt 4096 ] && mkfile -n 0 '\(fill)' && dd if=/dev/zero of='\(fill)' bs=1024 count=$((free - 4096)) 2>/dev/null\nexit 0\n"
        .write(toFile: hook, atomically: true, encoding: .utf8)
      chmod(hook, 0o755)
      for _ in 0..<2 {
        let result = Git.recreateWorktree(repo: repo, path: path, branch: "topic")
        guard case .failure(let error) = result else { return t.fail("\(kind): \(result)") }
        t.expect(error.message.contains("disk is full") && error.message.contains("“\(name)”") && error.message.contains("walrus-wt-delete-1"), error.message)
        t.expect(text(path + "/" + name) == fresh, "\(kind): the old file was touched")
        t.eq(text(path + "/other"), "edited\n")
        t.expect(Git.removalPending(path) && rev(repo, ["for-each-ref", "refs/walrus/removed"]).contains("/work"))
        let waiting = Git.recoverWorktreeRemovals()
        t.expect(waiting.count == 1 && waiting[0].contains("disk is full"), "\(waiting)")
      }
      try fm.removeItem(atPath: hook)
      try fm.removeItem(atPath: fill)
      if next == "recover" { t.expect(Git.recoverWorktreeRemovals().joined().contains("are back")) }
      else { t.expect(try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get().restoredChanges) }
      t.expect(text(path + "/" + name) == want && text(path + "/other") == "edited\n", "\(kind), \(next)")
      t.expect(!Git.removalPending(path) && rev(repo, ["for-each-ref", "refs/walrus/removed"]) == "")
      t.eq(try fm.contentsOfDirectory(atPath: (path as NSString).deletingLastPathComponent), ["topic"])
      try fm.removeItem(atPath: path)
    }
  }
}

/// One disk for everything, as on most Macs, and one that can't exchange two files.
func oneDiskTests(_ t: T) throws {
  guard ProcessInfo.processInfo.environment["WALRUS_REMOVAL_VOLUMES"] == "1" else { return }
  let fm = FileManager.default
  for format in ["APFS", "HFS+"] {
    let temp = Git.canonicalPath(fm.temporaryDirectory.path) + "/walrus-one-\(UUID())", volume = temp + "/disk"
    try fm.createDirectory(atPath: volume, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: temp) }
    func disk(_ args: [String]) throws {
      let result = Shell.run(["/usr/bin/hdiutil"] + args, timeout: 90)
      guard result.ok else { throw GitError(result.stderr) }
    }
    try disk(["create", "-quiet", "-size", "96m", "-fs", format, "-volname", "WalrusOne", temp + "/disk.dmg"])
    try disk(["attach", "-quiet", "-nobrowse", "-noautoopen", "-mountpoint", volume, temp + "/disk.dmg"])
    defer { _ = Shell.run(["/usr/bin/hdiutil", "detach", "-quiet", "-force", volume], timeout: 60) }
    let repo = volume + "/repo", fill = volume + "/fill"
    try git(volume, ["init", "-qb", "main", repo])
    for (key, value) in [("user.name", "T"), ("user.email", "t@example.invalid"), ("commit.gpgsign", "false")] { try git(repo, ["config", key, value]) }
    Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
    defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
    for name in ["big", "other", "gone"] { write(repo, name, name + "\n") }
    try git(repo, ["add", "."])
    try git(repo, ["commit", "-qm", "base"])
    let path = try Git.addWorktree(repo: repo, branch: "topic", root: "sibling").get()
    // Random enough that Git can't make it small.
    var seed: UInt64 = 7
    let big = String((0..<12_000_000).map { _ -> Character in
      seed = seed &* 6364136223846793005 &+ 1442695040888963407
      return Character(UnicodeScalar(UInt8(33 + (seed >> 33) % 90)))
    })
    func edit() throws {
      write(path, "big", big)
      write(path, "other", "edited\n")
      write(path, "new", "new\n")
      try? fm.removeItem(atPath: path + "/gone")
    }
    func isEdited(line: UInt = #line) {
      t.expect(text(path + "/big") == big && text(path + "/other") == "edited\n" && text(path + "/new") == "new\n", format, line: line)
      t.expect(!fm.fileExists(atPath: path + "/gone") && !Git.removalPending(path), format, line: line)
      t.expect(rev(repo, ["for-each-ref", "refs/walrus/removed"]) == "", format, line: line)
      t.expect((try? fm.contentsOfDirectory(atPath: repo + ".worktrees")) == ["topic"], format, line: line)
    }
    // With room, everything comes back on both.
    try edit()
    _ = try Git.removeWorktreeKeepingThreads(path: path).get()
    t.expect(try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get().restoredChanges, format)
    isEdited()

    _ = try Git.removeWorktreeKeepingThreads(path: path).get()
    /// Leaves `keep` bytes free.
    func use(_ keep: Int64) {
      try? fm.removeItem(atPath: fill)
      var disk = statfs()
      statfs(volume, &disk)
      let blocks = max(1, (Int64(disk.f_bavail) * Int64(disk.f_bsize) - keep) / 65536) + (keep == 0 ? 1000 : 0)
      _ = Shell.run(["/bin/dd", "if=/dev/zero", "of=" + fill, "bs=65536", "count=\(blocks)"], timeout: 120)
    }
    use(6 << 20)
    guard case .failure(let error) = Git.recreateWorktree(repo: repo, path: path, branch: "topic") else { return t.fail("\(format): no failure") }
    t.expect(error.message.contains("disk is full"), error.message)
    t.expect(Git.removalPending(path), format)
    // Walrus comes to the front again and again, and there is even less room now.
    for keep in [Int64(0), 0, 2 << 20] {
      use(keep)
      let said = Git.recoverWorktreeRemovals()
      t.expect(said.count == 1 && said[0].contains("disk is full") && said[0].contains("walrus-wt-delete-"), "\(format), \(keep): \(said)")
      t.expect(Git.removalPending(path), "\(format), \(keep)")
      t.expect(rev(repo, ["for-each-ref", "refs/walrus/removed"]).contains("/work"), format)
    }
    try fm.removeItem(atPath: fill)
    t.expect(try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get().restoredChanges, format)
    isEdited()
  }
}
