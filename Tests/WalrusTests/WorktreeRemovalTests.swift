import Darwin
import Foundation
import WalrusCore

/// Every destructive scenario owns its repository and all linked checkouts.
private func withRemoval(_ body: (String, String, ListedWorktreeRemoval) throws -> Void) throws {
  let repo = Git.canonicalPath(makeRepo())
  defer { removeCheckout(repo) }
  let fm = FileManager.default
  try fm.createDirectory(atPath: repo + "/dist", withIntermediateDirectories: true)
  write(repo, "dist/index.html", "source")
  write(repo, "readme", "original\n")
  write(repo, ".gitignore", ".build/\nbuild/\nSourcePackages/\n.env*\n*.key\n*.pem\n*.sqlite*\n*.db\nlocal\n")
  write(repo, ".gitattributes", "*.nb filter=strip\n")
  try git(repo, ["config", "filter.strip.clean", "sed '/^output/d'"])
  write(repo, "note.nb", "input\n")
  try git(repo, ["add", "."])
  try git(repo, ["commit", "-qm", "base"])
  let path = try Git.addWorktree(repo: repo, branch: "topic", root: "sibling").get()
  try git(path, ["commit", "--allow-empty", "-qm", "work"])
  try git(repo, ["merge", "--ff-only", "topic"])
  var scan = WorktreeScan()
  let rows = scan.rows(repo: repo, root: "sibling", checkouts: Git.linkedWorktrees(repo), threads: [])
  guard let row = rows.first, row.merged, path == row.id else { throw GitError("bad fixture") }
  var bulk = ListedWorktreeRemoval(row, repo: repo, managedRoot: "sibling")
  bulk.processes = { _ in [] }
  try body(repo, path, bulk)
}

private func refusal(_ item: ListedWorktreeRemoval) -> String? {
  do { try item.check(); return nil } catch { return error.message }
}

func worktreeLossTests(_ t: T) throws {
  let fm = FileManager.default
  for single in [false, true] {
    for immutable in [false, true] {
      try withRemoval { _, path, bulk in
        let dir = path + "/build/gomod"
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        write(dir, "x.go", "cached")
        let file = dir + "/x.go"
        if immutable { t.eq(chflags(file, UInt32(UF_IMMUTABLE)), 0) }
        else { t.eq(chmod(dir, 0o555), 0) }
        defer { _ = chflags(file, 0); _ = chmod(dir, 0o755) }
        if single { write(path, "readme", "pending") }
        let result = single ? Git.removeWorktreeKeepingThreads(path: path) : bulk.remove()
        t.expect(!result.isOK && fm.fileExists(atPath: path + "/readme")
          && fm.fileExists(atPath: file) && Git.currentBranch(path) == "topic", "partial deletion \(result)")
      }
    }
    try withRemoval { repo, path, bulk in
      try git(repo, ["config", "core.fileMode", "false"])
      t.eq(chmod(path + "/readme", 0o755), 0)
      if single {
        _ = try Git.removeWorktreeKeepingThreads(path: path).get()
        _ = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
        t.expect(fm.isExecutableFile(atPath: path + "/readme"))
      } else { t.expect(!bulk.remove().isOK, "ignored mode change") }
    }
    try withRemoval { repo, path, bulk in
      write(path, "note.nb", "input\noutput\n")
      try git(path, ["add", "note.nb"])
      t.eq(rev(path, ["status", "--porcelain"]), "")
      if single {
        write(path, "new.nb", "output\n")
        write(path, "odd\t\"\n🌊.nb", "output\n")
        let branch = try Git.removeWorktreeKeepingThreads(path: path).get()
        t.eq(rev(repo, ["show", (branch ?? "missing") + ":note.nb"]), "input\noutput")
        _ = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
        t.eq(try String(contentsOfFile: path + "/note.nb"), "input\noutput\n")
        t.eq(try String(contentsOfFile: path + "/new.nb"), "output\n")
        t.eq(try String(contentsOfFile: path + "/odd\t\"\n🌊.nb"), "output\n")
        t.eq(rev(path, ["show", ":note.nb"]), "input")
      } else { t.expect(!bulk.remove().isOK, "filter stripped output") }
    }
    for logOnly in [true, false] {
      try withRemoval { repo, path, bulk in
        let commit: String
        if logOnly {
          try git(path, ["switch", "-q", "--detach"])
          try git(path, ["commit", "--allow-empty", "-qm", "private"])
          commit = rev(path, ["rev-parse", "HEAD"])
          try git(path, ["switch", "-q", "topic"])
        } else {
          commit = rev(path, ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "private"])
          try git(path, ["update-ref", "refs/worktree/keep", commit])
        }
        if single {
          let saved = try Git.removeWorktreeKeepingThreads(path: path).get()
          _ = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
          try git(repo, ["gc", "--prune=now"])
          t.expect(saved != nil && rev(repo, ["rev-list", saved ?? "missing"]).contains(commit), "private \(logOnly)")
          t.expect(Shell.run(["git", "cat-file", "-e", commit], cwd: repo).ok)
        } else { t.expect(!bulk.remove().isOK, "private \(logOnly)") }
      }
    }
    try withRemoval { repo, path, bulk in
      try git(path, ["clone", "-q", "--bare", repo, "build/store.git"])
      let result = single ? Git.removeWorktreeKeepingThreads(path: path) : bulk.remove()
      t.expect(!result.isOK && fm.fileExists(atPath: path + "/build/store.git/HEAD"), "bare store")
      if case .failure(let e) = result { t.expect(e.message.contains("store.git"), e.message) }
    }
    try withRemoval { _, path, bulk in
      for dir in ["target", "build/cache"] {
        try fm.createDirectory(atPath: path + "/" + dir, withIntermediateDirectories: true)
      }
      let files = ["dist/.env.local", "dist/local", "target/signing.key", "build/.env.test",
                   "build/cache/dev.pem", "build/cache/a.sqlite-wal", "build/test.db"]
      for file in files { write(path, file, "private") }
      let warning = Git.localFileWarning(path) ?? ""
      for file in files { t.expect(warning.contains(file), "missing \(file)") }
      if !single { t.expect(!bulk.remove().isOK, "ignored files") }
    }
  }
  try withRemoval { repo, path, _ in
    write(path, "private", "limited")
    t.eq(chmod(path + "/private", 0o600), 0)
    _ = try Git.removeWorktreeKeepingThreads(path: path).get()
    _ = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
    var st = stat()
    t.eq(lstat(path + "/private", &st), 0)
    t.eq(st.st_mode & 0o777, 0o600)
  }
  try withRemoval { _, path, bulk in
    t.eq(mkfifo(path + "/pipe", 0o600), 0)
    t.expect(!bulk.remove().isOK && fm.fileExists(atPath: path + "/pipe"), "named pipe")
  }
}

func worktreeDependencyTests(_ t: T) throws {
  for prefix in [".build", "SourcePackages"] {
    try withRemoval { repo, path, bulk in
      try git(repo, ["tag", "1.0.0"])
      let store = prefix + "/repositories/Dep-abcd"
      let dep = prefix + "/checkouts/Dep"
      try git(path, ["clone", "-q", "--mirror", repo, store])
      try git(path, ["clone", "-q", "--shared", store, dep])
      let child = path + "/" + dep
      try git(child, ["switch", "-q", "--detach", "1.0.0"])
      t.expect(refusal(bulk) == nil, refusal(bulk) ?? "")
      t.expect(Git.previewWorktreeRemoval(path).isOK)
      t.expect((try? bulk.preflight()) != nil, "clean \(prefix)")
      write(child, "readme", "local")
      t.expect(refusal(bulk)?.contains("Dep") == true, "dirty dependency in confirmation")
      t.expect(!Git.previewWorktreeRemoval(path).isOK)
      t.expect(!Git.removeWorktreeKeepingThreads(path: path).isOK)
      try git(child, ["restore", "readme"])
      try git(child, ["config", "filter.strip.clean", "sed '/^output/d'"])
      write(child, "note.nb", "input\noutput\n")
      try git(child, ["add", "note.nb"])
      t.eq(rev(child, ["status", "--porcelain"]), "")
      t.expect(refusal(bulk)?.contains("Dep") == true, "hidden filtered package edits")
      // Git can skip a restore of filtered bytes it considers unchanged.
      try git(child, ["config", "--unset", "filter.strip.clean"])
      try FileManager.default.removeItem(atPath: child + "/note.nb")
      try git(child, ["restore", "--source=HEAD", "--staged", "--worktree", "note.nb"])
      t.eq(try String(contentsOfFile: child + "/note.nb"), "input\n")
      t.eq(rev(child, ["status", "--porcelain"]), "")
      t.expect(refusal(bulk) == nil, refusal(bulk) ?? "")
      try git(child, ["update-ref", "refs/stash", "HEAD"])
      t.expect(refusal(bulk)?.contains("Dep") == true, "stash")
      try git(child, ["update-ref", "-d", "refs/stash"])
      try git(child, ["-c", "user.name=T", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false",
                      "commit", "--allow-empty", "-qm", "local"])
      t.expect(refusal(bulk)?.contains("Dep") == true, "local commit")
      try git(child, ["tag", "backed-up"])
      let bare = path + "/" + store
      try git(bare, ["update-ref", "refs/stash", "HEAD"])
      t.expect(refusal(bulk)?.contains("Dep-abcd") == true, "bare stash")
      try git(bare, ["update-ref", "-d", "refs/stash"])
      let local = rev(bare, ["-c", "user.name=T", "-c", "user.email=t@example.invalid", "commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "only here"])
      try git(bare, ["update-ref", "refs/heads/private", local])
      t.expect(refusal(bulk)?.contains("Dep-abcd") == true, "bare local commit")
      try git(bare, ["tag", "private-backup", local])
      t.expect(try bulk.remove().get() == nil, "clean package clones")
    }
  }
}

/// Opt in on macOS hosts allowed to attach a disposable, hidden disk image.
/// Only this test's image is ever mounted. Keep it attached solely inside the fixture.
func worktreeVolumeTests(_ t: T) throws {
  guard ProcessInfo.processInfo.environment["WALRUS_REMOVAL_VOLUMES"] == "1" else { return }
  let fm = FileManager.default
  try withDirectory("volume") { temp in
    let image = temp.path + "/Test.dmg"
    func disk(_ args: [String]) throws {
      let result = Shell.run(["/usr/bin/hdiutil"] + args, timeout: 90)
      if !result.ok { throw GitError(result.stderr) }
    }
    try disk(["create", "-quiet", "-size", "128m", "-fs", "Case-sensitive APFS", "-volname", "WalrusTest", image])
    func mounted(_ dir: String, _ check: () throws -> Void) throws {
      try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
      try disk(["attach", "-nobrowse", "-noautoopen", "-mountpoint", dir, image])
      defer {
        do { try disk(["detach", dir]) }
        catch { print("FAIL test volume detach \(dir) \(error)"); exit(1) }
      }
      try check()
    }
    for single in [false, true] {
      try withRemoval { _, path, bulk in
        let dir = path + "/build/mnt"
        try mounted(dir) {
          write(dir, "external", "external data")
          let result = single ? Git.removeWorktreeKeepingThreads(path: path) : bulk.remove()
          t.expect(!result.isOK && fm.fileExists(atPath: path + "/readme"), "mount \(result)")
          t.eq(try String(contentsOfFile: dir + "/external"), "external data")
        }
      }
    }
    let volume = temp.path + "/case"
    try mounted(volume) {
      for single in [false, true] {
        let repo = volume + "/" + UUID().uuidString
        try git(volume, ["init", "-qb", "main", repo])
        for (key, value) in [("user.name","T"), ("user.email","t@example.invalid"), ("commit.gpgsign","false"),
                             ("core.ignorecase","true")] { try git(repo, ["config", key, value]) }
        write(repo, "readme", "original")
        try git(repo, ["add", "."])
        try git(repo, ["commit", "-qm", "base"])
        let path = try Git.addWorktree(repo: repo, branch: "topic", root: "sibling").get()
        try git(path, ["commit", "--allow-empty", "-qm", "topic"])
        try git(repo, ["merge", "--ff-only", "topic"])
        write(path, "README", "second")
        if single {
          _ = try Git.removeWorktreeKeepingThreads(path: path).get()
          _ = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
          t.eq(try String(contentsOfFile: path + "/README"), "second")
          t.eq(try String(contentsOfFile: path + "/readme"), "original")
        } else {
          var scan = WorktreeScan()
          let row = scan.rows(repo: repo, root: "sibling", checkouts: Git.linkedWorktrees(repo), threads: [])[0]
          t.expect(!ListedWorktreeRemoval(row, repo: repo, managedRoot: "sibling").remove().isOK, "case collision")
        }
      }
    }
  }
}

func worktreeStressTests(_ t: T) throws {
  guard ProcessInfo.processInfo.environment["WALRUS_REMOVAL_STRESS"] == "1" else { return }
  try withRemoval { repo, path, _ in
    let dir = path + "/build"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    for i in 0..<120_000 {
      let fd = open(dir + "/\(i)", O_CREAT | O_EXCL | O_WRONLY, 0o600)
      guard fd >= 0 else { throw GitError("fixture file \(i)") }
      close(fd)
    }
    write(path, "readme", "unsaved")
    Git.removalCheckpoint = { if $0 == .deleting { Thread.sleep(forTimeInterval: 31) } }
    defer { Git.removalCheckpoint = nil }
    let removed = Git.removeWorktreeKeepingThreads(path: path)
    t.expect(removed.isOK, "\(removed)")
    if !removed.isOK {
      t.eq(try String(contentsOfFile: path + "/readme"), "unsaved")
      return
    }
    _ = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get()
    t.eq(try String(contentsOfFile: path + "/readme"), "unsaved")
  }
}

func worktreeLateRemovalTests(_ t: T) throws {
  for single in [false, true] {
    try withRemoval { _, path, bulk in
      if single { write(path, "readme", "early") }
      let file = single ? "readme" : ".env.late"
      Git.removalCheckpoint = { step in
        if step == .locked { write(path, file, "late") }
      }
      defer { Git.removalCheckpoint = nil }
      let result = single ? Git.removeWorktreeKeepingThreads(path: path) : bulk.remove()
      t.expect(!result.isOK, "late write")
      t.eq(try String(contentsOfFile: path + "/" + file), "late")
    }
  }
}

/// Executed in another copy of walrus-tests. Only the caller's temporary fixture,
/// identified by a nonce in its private Git directory, can reach the destructive call.
func removalTestWorker(_ args: [String]) -> Never {
  guard args.count == 3, let nonce = UUID(uuidString: args[1]),
    args[0].hasPrefix(Git.canonicalPath(FileManager.default.temporaryDirectory.path) + "/walrus-git-"),
    Git.canonicalPath(args[0]) == args[0],
    (try? String(contentsOfFile: args[0] + "/.git/removal-test")) == nonce.uuidString else { exit(2) }
  let repo = args[0]
  Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
  if args[2] == "recover" {
    for line in Git.recoverWorktreeRemovals() { print(line) }
    exit(0)
  }
  guard let step = Git.RemovalStep(rawValue: args[2]) else { exit(2) }
  Git.removalCheckpoint = { reached in
    if reached == step { kill(getpid(), SIGKILL) }
  }
  print(Git.removeWorktreeKeepingThreads(path: repo + ".worktrees/topic"))
  exit(3)
}

func worktreeCrashTests(_ t: T) throws {
  let fm = FileManager.default
  for step in Git.RemovalStep.allCases {
    try withRemoval { repo, path, _ in
      let nonce = UUID().uuidString
      write(repo + "/.git", "removal-test", nonce)
      write(path, "readme", "in index")
      try git(path, ["add", "readme"])
      write(path, "readme", "on disk")
      write(path, "extra", "untracked")
      func run(_ action: String) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = ["--removal-worker", repo, nonce, action]
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
      }
      let stopped = try run(step.rawValue)
      guard stopped.0 == SIGKILL else { t.fail("crash \(step): \(stopped)"); return }
      Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
      defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
      t.expect(Git.removalPending(path), "\(step)")
      t.expect(Git.linkedWorktrees(repo).isEmpty, "interrupted row \(step)")
      t.expect(!Git.removeWorktreeKeepingThreads(path: path).isOK, "retry saved partial state \(step)")
      t.expect(!Git.recreateWorktree(repo: repo, path: path, branch: "topic").isOK)
      let recovered = try run("recover")
      t.eq(recovered.0, 0)
      t.expect(!Git.removalPending(path), "\(step): \(recovered.1)")
      t.eq(try run("recover").1, "")
      if [.committed, .deleting, .deleted, .finished].contains(step) {
        t.expect(!fm.fileExists(atPath: path) && recovered.1.contains("Finished removing"), "\(step): \(recovered.1)")
        t.expect(recovered.1.contains("walrus-wt-delete-1"))
        t.expect(try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get().restoredChanges)
      } else {
        t.expect(recovered.1.contains("Restored") && Git.currentBranch(path) == "topic", "\(step): \(recovered.1)")
        t.expect(!Git.worktrees(repo).contains(where: \.isLocked))
      }
      t.eq(try String(contentsOfFile: path + "/readme"), "on disk")
      t.eq(try String(contentsOfFile: path + "/extra"), "untracked")
      t.eq(rev(path, ["show", ":readme"]), "in index")
      t.eq(try fm.contentsOfDirectory(atPath: repo + ".worktrees"), ["topic"])
    }
  }
}

/// Stop part-way through deletion, and separately make rollback impossible.
/// Neither failure may discard the journal or mislead a caller into retrying.
func worktreeInterferenceTests(_ t: T) throws {
  let fm = FileManager.default
  for stop in [Git.RemovalStep.deleting, .moved, .verified, .notes] {
    try withRemoval { repo, path, bulk in
      Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
      defer { Git.configureRemovalRecovery(beside: fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
      var parked = ""
      write(path, "readme", "pending")
      Git.removalCheckpoint = { step in
        guard step == stop else { return }
        t.expect(Git.removalPending(path) && Git.linkedWorktrees(repo).isEmpty)
        t.expect(!bulk.remove().isOK)
        t.expect(GitHubAssignImpl.existingWorktree(repo, "topic") == nil)
        t.expect(Git.recoverWorktreeRemovals().isEmpty)
        t.expect(!Git.addWorktree(repo: repo, branch: "topic", root: "sibling").isOK)
        if step == .notes {
          let notes = rev(repo, ["for-each-ref", "--format=%(refname)", "refs/walrus/removed"])
          let work = notes.split(separator: "\n").first { $0.hasSuffix("/work") }
          t.expect(work != nil)
          if let work { _ = try? git(repo, ["update-ref", "-d", String(work)]) }
          return
        }
        let parent = repo + ".worktrees"
        let entries = (try? fm.contentsOfDirectory(atPath: parent)) ?? []
        guard let name = entries.first(where: { $0.hasPrefix(".walrus-removing-") }) else {
          t.fail("No parked checkout")
          return
        }
        parked = parent + "/" + name
        if step == .deleting {
          t.eq(chmod(parked, 0o555), 0)
        } else if step == .verified {
          write(parked, "readme", "still writing")
        } else {
          let nonce = UUID().uuidString
          write(repo + "/.git", "removal-test", nonce)
          let other = Shell.run([CommandLine.arguments[0], "--removal-worker", repo, nonce, "recover"])
          t.expect(other.ok && other.stdout.isEmpty, "second process took an active removal")
          t.expect(!Shell.run(["git", "add", "readme"], cwd: parked).ok)
          t.expect(Shell.run(["git", "worktree", "prune", "--expire", "now"], cwd: repo).ok)
          t.expect(Git.worktrees(repo).contains { $0.path == path && $0.isLocked })
          try? fm.createDirectory(atPath: path, withIntermediateDirectories: false)
          write(path, "other", "new owner")
        }
      }
      defer { Git.removalCheckpoint = nil }
      let result = Git.removeWorktreeKeepingThreads(path: path)
      Git.removalCheckpoint = nil
      guard case .failure(let error) = result else { t.fail("Unexpected success at \(stop)"); return }
      t.expect(error.message.contains("walrus-wt-delete-1") && !error.message.contains("kept"), error.message)
      if stop == .moved || stop == .deleting {
        t.expect(!parked.isEmpty && error.message.contains(parked), error.message)
        t.expect(Git.removalPending(path))
        t.expect(!Git.removeWorktreeKeepingThreads(path: path).isOK)
        if stop == .moved {
          t.eq(try String(contentsOfFile: path + "/other"), "new owner")
          try fm.removeItem(atPath: path)
        } else { t.eq(chmod(parked, 0o755), 0) }
        let recovered = Git.recoverWorktreeRemovals()
        t.expect(recovered.first?.contains("walrus-wt-delete-1") == true, "\(recovered)")
        if stop == .deleting {
          t.expect(try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get().restoredChanges)
        }
      }
      t.expect(!Git.removalPending(path))
      t.eq(Git.currentBranch(path), "topic")
      t.eq(try String(contentsOfFile: path + "/readme"), stop == .verified ? "still writing" : "pending")
    }
  }
}

func worktreeManyPackagesTests(_ t: T) throws {
  guard ProcessInfo.processInfo.environment["WALRUS_REMOVAL_PACKAGES"] == "1" else { return }
  try withRemoval { repo, path, bulk in
    try git(repo, ["tag", "1.0.0"])
    for i in 0..<16 {
      let store = ".build/repositories/Dep-\(i)"
      try git(path, ["clone", "-q", "--mirror", repo, store])
      try git(path, ["clone", "-q", "--shared", store, ".build/checkouts/Dep-\(i)"])
    }
    let start = Date()
    try bulk.check()
    let checked = Date()
    t.expect(try bulk.remove().get() == nil)
    print("32 package repositories, confirmation \(checked.timeIntervalSince(start)) s, removal \(Date().timeIntervalSince(checked)) s")
  }
}
