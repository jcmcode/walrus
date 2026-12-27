import Darwin
import Foundation
import WalrusCore

/// Every destructive scenario owns its repository and all linked checkouts.
func withRemoval(underTmp: Bool = false, _ body: (String, String, ListedWorktreeRemoval) throws -> Void) throws {
  let fm = FileManager.default
  let repo: String
  if underTmp {
    repo = "/private/tmp/walrus-packages-\(UUID())"
    try fm.createDirectory(atPath: repo, withIntermediateDirectories: false)
  } else { repo = Git.canonicalPath(makeRepo()) }
  defer { removeCheckout(repo) }
  if underTmp {
    try git(repo, ["init", "-qb", "main"])
    try git(repo, ["config", "user.email", "t@example.invalid"])
    try git(repo, ["config", "user.name", "T"])
    try git(repo, ["config", "commit.gpgsign", "false"])
  }
  try fm.createDirectory(atPath: repo + "/dist", withIntermediateDirectories: true)
  write(repo, "dist/index.html", "source")
  write(repo, "readme", "original\n")
  write(repo, ".gitignore", ".build/\nbuild/\nSourcePackages/\n.env*\n*.key\n*.pem\n*.sqlite*\n*.db\nlocal\n")
  write(repo, ".gitattributes", "*.nb filter=strip\n")
  try git(repo, ["config", "filter.strip.clean", "sed '/^output/d'"])
  write(repo, "note.nb", "input\n")
  try gitCommit(repo, "base")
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

/// Another copy of walrus-tests that runs `action` in `repo`. It only does so for a repository
/// holding the nonce written here.
func removalProcess(_ repo: String, _ action: String) -> Process {
  let nonce = UUID().uuidString
  write(repo + "/.git", "removal-test", nonce)
  let process = Process()
  process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
  process.arguments = ["--removal-worker", repo, nonce, action]
  return process
}

@discardableResult
func removalWorker(_ repo: String, _ action: String) -> Shell.Result {
  let process = removalProcess(repo, action)
  return Shell.run([process.executableURL!.path] + (process.arguments ?? []))
}

/// The worker's exit status and output, however it ends.
func removalOutput(_ repo: String, _ action: String) throws -> (status: Int32, out: String) {
  let process = removalProcess(repo, action), pipe = Pipe()
  process.standardOutput = pipe
  try process.run()
  let data = pipe.fileHandleForReading.readDataToEndOfFile()
  process.waitUntilExit()
  return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

/// The worker's exit status alone. Unread output can't keep this waiting on what it started.
func removalStatus(_ repo: String, _ action: String) throws -> Int32 {
  let process = removalProcess(repo, action)
  process.standardOutput = FileHandle.nullDevice
  try process.run()
  process.waitUntilExit()
  return process.terminationStatus
}

/// Keeps removal journals in `repo`'s own Git folder, where its workers leave them.
func useRemovalRecovery(in repo: String) {
  Git.configureRemovalRecovery(beside: URL(fileURLWithPath: repo + "/.git/test-state"))
}

/// Points removal recovery at nothing, so no later test sees this one's journals.
func forgetRemovalRecovery() {
  Git.configureRemovalRecovery(beside: FileManager.default.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state"))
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
  // Only directly inside an ignored `.build` is index-build SourceKit-LSP's.
  try withRemoval { repo, path, bulk in
    try git(path, ["clone", "-q", repo, "index-build/checkouts/Dep"])
    t.expect(refusal(bulk)?.contains("nested Git repository") == true, "index-build outside .build")
  }
  for prefix in [".build", ".build/index-build", "SourcePackages"] {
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
      // Without mirror configuration even bare local branches need coverage.
      try git(bare, ["config", "--unset", "remote.origin.mirror"])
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
  try withDirectory("git-volume") { temp in
    var image = temp.path + "/Test.dmg"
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
    let volume = Git.canonicalPath(temp.path) + "/case"
    // The journal lives on a different disk. A missing case-sensitive
    // volume must be reported before calculating the case-folded record key.
    for step in [Git.RemovalStep.moved, .committed] {
      let repo = volume + "/Upper-\(UUID())"
      let path = repo + ".worktrees/topic"
      let state = temp.appendingPathComponent("state-\(step)")
      try fm.createDirectory(at: state, withIntermediateDirectories: true)
      try mounted(volume) {
        try git(volume, ["init", "-qb", "main", repo])
        for (key, value) in [("user.name","T"), ("user.email","t@example.invalid"), ("commit.gpgsign","false")] {
          try git(repo, ["config", key, value])
        }
        try git(repo, ["commit", "--allow-empty", "-qm", "base"])
        _ = try Git.addWorktree(repo: repo, branch: "topic", root: "sibling").get()
        write(path, "pending", "edited")
        try interruptRemoval(Git.canonicalPath(repo), step)
        try fm.moveItem(atPath: repo + "/.git/worktree-removals", toPath: state.path + "/worktree-removals")
      }
      Git.configureRemovalRecovery(beside: state.appendingPathComponent("test-state"))
      defer { forgetRemovalRecovery() }
      let away = Git.recoverWorktreeRemovals(projects: [])
      t.expect(away.contains { $0.message.contains("disk") } && Git.recoverWorktreeRemovals(projects: []) == away)
      // The folder isn't gone, so there is nothing to dismiss, however old the notice is.
      t.expect(!away.contains(where: \.canDismiss))
      if let notice = away.first, let record = try fm.contentsOfDirectory(atPath: state.path + "/worktree-removals").first(where: { $0.hasSuffix(".json") }) {
        let forced = Git.RemovalNotice(project: notice.project, path: notice.path, message: "", reveal: nil,
          record: state.path + "/worktree-removals/" + record)
        t.expect(!Git.dismissRemoval(forced).isOK && Git.recoverWorktreeRemovals(projects: []) == away)
      }
      try mounted(volume) {
        let recovered = Git.recoverWorktreeRemovals()
        t.expect(!Git.removalPending(path), "\(recovered)")
        if step == .committed { _ = try Git.recreateWorktree(repo: repo, path: path, branch: "topic").get() }
        t.eq(try String(contentsOfFile: path + "/pending"), "edited")
      }
    }
    try mounted(volume) {
      for single in [false, true] {
        let repo = volume + "/" + UUID().uuidString
        try git(volume, ["init", "-qb", "main", repo])
        for (key, value) in [("user.name","T"), ("user.email","t@example.invalid"), ("commit.gpgsign","false"),
                             ("core.ignorecase","true")] { try git(repo, ["config", key, value]) }
        write(repo, "readme", "original")
        try gitCommit(repo, "base")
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
    image = temp.path + "/Portable.dmg"
    try disk(["create", "-quiet", "-size", "128m", "-fs", "ExFAT", "-volname", "WalrusTest", image])
    try mounted(volume) {
      let repo = volume + "/portable"
      try git(volume, ["init", "-qb", "main", repo])
      for (key, value) in [("user.name","T"), ("user.email","t@example.invalid"), ("commit.gpgsign","false")] {
        try git(repo, ["config", key, value])
      }
      try git(repo, ["commit", "--allow-empty", "-qm", "base"])
      let path = try Git.addWorktree(repo: repo, branch: "topic", root: "sibling").get()
      guard case .failure(let error) = Git.removeWorktreeKeepingThreads(path: path) else {
        t.fail("ExFAT has no hard links")
        return
      }
      t.expect(error.message.contains("hard links") && !error.message.contains("Git is using"), error.message)
      t.eq(Git.currentBranch(path), "topic")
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
  if args[2].hasSuffix("-nothing") {
    signal(SIGXFSZ, SIG_IGN)
    var limit = rlimit()
    guard getrlimit(RLIMIT_FSIZE, &limit) == 0 else { exit(4) }
    limit.rlim_cur = 0
    guard setrlimit(RLIMIT_FSIZE, &limit) == 0 else { exit(4) }
  }
  if args[2].hasPrefix("recover") {
    for line in Git.recoverWorktreeRemovals() { print(line) }
    exit(0)
  }
  if args[2] == "aside" {
    Git.asideCheckpoint = { _, _ in kill(getpid(), SIGKILL) }
    print(Git.recoverWorktreeRemovals())
    exit(3)
  }
  if args[2] == "recreate-limited" {
    // Every write past this fails, in Git too.
    signal(SIGXFSZ, SIG_IGN)
    var limit = rlimit()
    guard getrlimit(RLIMIT_FSIZE, &limit) == 0 else { exit(4) }
    limit.rlim_cur = 1 << 20
    guard setrlimit(RLIMIT_FSIZE, &limit) == 0 else { exit(4) }
  }
  if args[2].hasPrefix("recreate-") {
    Git.recreateCheckpoint = { reached in
      if args[2] == "recreate-" + reached.rawValue { kill(getpid(), SIGKILL) }
    }
    print(Git.recreateWorktree(repo: repo, path: repo + ".worktrees/topic", branch: "topic"))
    exit(3)
  }
  for action in ["remove-branch-", "discard-"] where args[2].hasPrefix(action) {
    Git.removalCheckpoint = { reached in
      if args[2] == action + reached.rawValue { kill(getpid(), SIGKILL) }
    }
    let path = repo + ".worktrees/fresh"
    if action == "discard-" {
      print(Git.addWorktree(from: repo, newBranch: "fresh", root: "sibling").map { Git.discardUnusedWorktree($0) })
    } else {
      if !FileManager.default.fileExists(atPath: path) { _ = Git.addWorktree(repo: repo, branch: "fresh", root: "sibling") }
      print(Git.removeWorktreeAndBranch(repo: repo, path: path, branch: "fresh", force: false))
    }
    exit(3)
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
      write(path, "readme", "in index")
      try git(path, ["add", "readme"])
      write(path, "readme", "on disk")
      write(path, "extra", "untracked")
      let stopped = try removalOutput(repo, step.rawValue)
      guard stopped.0 == SIGKILL else { t.fail("crash \(step): \(stopped)"); return }
      useRemovalRecovery(in: repo)
      defer { forgetRemovalRecovery() }
      t.expect(Git.removalPending(path), "\(step)")
      t.expect(Git.linkedWorktrees(repo).isEmpty, "interrupted row \(step)")
      t.expect(try !Git.checkouts(repo).trees.contains { $0.path == path }, "pending in checkout switcher \(step)")
      t.expect(!Git.removeWorktreeKeepingThreads(path: path).isOK, "retry saved partial state \(step)")
      t.expect(!Git.recreateWorktree(repo: repo, path: path, branch: "topic").isOK)
      let recovered = try removalOutput(repo, "recover")
      t.eq(recovered.0, 0)
      t.expect(!Git.removalPending(path), "\(step): \(recovered.1)")
      t.eq(try removalOutput(repo, "recover").1, "")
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
      useRemovalRecovery(in: repo)
      defer { forgetRemovalRecovery() }
      var parked = ""
      write(path, "readme", "pending")
      Git.removalCheckpoint = { step in
        guard step == stop else { return }
        t.expect(Git.removalPending(path) && Git.linkedWorktrees(repo).isEmpty)
        t.expect(!bulk.remove().isOK)
        t.expect(GitHubAssign.existingWorktree(repo, "topic") == nil)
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
          let other = removalWorker(repo, "recover")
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

/// Only accepts prepared temporary SwiftPM fixtures. Copy again for each run
/// and repoint both absolute paths before invoking Git inside a copied package.
func worktreeCopiedPackagesTests(_ t: T) throws {
  guard let source = ProcessInfo.processInfo.environment["WALRUS_REMOVAL_FIXTURE"] else { return }
  let fm = FileManager.default
  guard Git.canonicalPath(source).hasPrefix("/private/tmp/") else { throw GitError("Expected a temporary fixture.") }
  for mode in ["bulk", "single", "edit", "commit", "stash"] {
    try withRemoval(underTmp: true) { repo, path, _ in
      print("Disposable repo \(repo)")
      let build = path + "/.build"
      let copy = Shell.run(["/bin/cp", "-cR", source, build], timeout: 90)
      guard copy.ok else { throw GitError(copy.stderr) }
      for name in try fm.contentsOfDirectory(atPath: build + "/checkouts") {
        let admin = build + "/checkouts/" + name + "/.git"
        let alternate = admin + "/objects/info/alternates"
        let old = try String(contentsOfFile: alternate).trimmingCharacters(in: .newlines)
        let mirror = (old as NSString).deletingLastPathComponent
        let new = build + "/repositories/" + (mirror as NSString).lastPathComponent
        guard Git.canonicalPath(alternate) == alternate, Git.canonicalPath(admin + "/config") == admin + "/config",
          Git.canonicalPath(new) == new, fm.fileExists(atPath: new + "/objects")
        else { throw GitError("Unexpected package layout.") }
        for file in [alternate, admin + "/config"] {
          let text = try String(contentsOfFile: file)
          guard text.contains(mirror) else { throw GitError("Missing package mirror path.") }
          try text.replacingOccurrences(of: mirror, with: new).write(toFile: file, atomically: true, encoding: .utf8)
        }
      }
      let child = build + "/checkouts/Sparkle"
      let local = ["-c", "core.hooksPath=/dev/null", "-c", "user.name=T", "-c", "user.email=t@example.invalid",
                   "-c", "commit.gpgsign=false"]
      switch mode {
      case "edit":
        try "edited\n".write(toFile: child + "/Package.swift", atomically: true, encoding: .utf8)
      case "commit":
        // SwiftPM makes this file read-only. Change only the disposable copy.
        let log = child + "/.git/logs/HEAD"
        guard Git.canonicalPath(log) == log, chmod(log, 0o600) == 0 else { throw GitError("Cannot prepare copied log.") }
        try git(child, local + ["commit", "--allow-empty", "-qm", "local-only"])
      case "stash":
        // Construct the two-parent commit and reflog directly in the copy.
        let index = try git(child, local + ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "index"])
          .trimmingCharacters(in: .newlines)
        try "saved only\n".write(toFile: child + "/Package.swift", atomically: true, encoding: .utf8)
        try git(child, local + ["add", "Package.swift"])
        let tree = try git(child, local + ["write-tree"]).trimmingCharacters(in: .newlines)
        let stash = try git(child, local + ["commit-tree", tree, "-p", "HEAD", "-p", index, "-m", "local work"])
          .trimmingCharacters(in: .newlines)
        try git(child, local + ["update-ref", "--create-reflog", "refs/stash", stash])
        try git(child, local + ["restore", "--source=HEAD", "--staged", "--worktree", "Package.swift"])
        t.eq(rev(child, ["status", "--porcelain"]), "")
        t.eq(rev(child, ["show", "refs/stash:Package.swift"]), "saved only")
      default: break
      }
      let start = Date()
      var scan = WorktreeScan()
      let rows = scan.rows(repo: repo, root: "sibling", checkouts: Git.linkedWorktrees(repo), threads: [])
      guard let row = rows.first, row.merged, !row.dirty, row.id == path else { throw GitError("Expected a clean merged checkout.") }
      let bulk = ListedWorktreeRemoval(row, repo: repo, managedRoot: "sibling")
      let single = ListedWorktreeRemoval(row, repo: repo, managedRoot: nil)
      defer { print("SwiftPM \(mode) \(Date().timeIntervalSince(start)) s") }
      if mode == "bulk" || mode == "single" {
        let item = mode == "bulk" ? bulk : single
        do {
          if mode == "bulk" { try bulk.check() }
          else { t.eq(try Git.previewWorktreeRemoval(path).get(), nil) }
          let checked = Date()
          try item.preflight()
          let prepared = Date()
          let branch = try item.remove().get()
          print("check \(checked.timeIntervalSince(start)), preflight \(prepared.timeIntervalSince(checked)), remove \(Date().timeIntervalSince(prepared))")
          t.eq(branch, nil)
          t.expect(!fm.fileExists(atPath: path) && Git.linkedWorktrees(repo).isEmpty)
          t.expect(!rev(repo, ["branch", "--list", "topic"]).isEmpty)
        } catch { t.fail("\(mode) \(error)") }
      } else {
        let reason = refusal(bulk) ?? ""
        print("\(mode) \(reason)")
        t.expect(reason.contains("Sparkle") && reason.contains("checkouts"), reason)
        if mode == "stash" { t.expect(reason.contains("stash"), reason) }
        t.expect(!Git.previewWorktreeRemoval(path).isOK)
        t.expect(!bulk.remove().isOK && !single.remove().isOK)
        t.expect(fm.fileExists(atPath: child + "/Package.swift"))
      }
    }
  }
}

/// A SwiftPM mirror copies all remote namespaces, including untagged branch
/// heads. A different refspec, a stash or history only in a log is unsafe.
func worktreeMirrorTests(_ t: T) throws {
  try withRemoval { repo, path, bulk in
    try git(repo, ["branch", "untagged"])
    let bare = path + "/.build/repositories/Dep-abcd"
    try git(path, ["clone", "-q", "--mirror", repo, bare])
    t.expect(refusal(bulk) == nil, refusal(bulk) ?? "")
    try git(bare, ["config", "--add", "remote.origin.fetch", "+refs/heads/*:refs/heads/*"])
    t.expect(refusal(bulk)?.contains("Dep-abcd") == true)
    try git(bare, ["config", "--replace-all", "remote.origin.fetch", "+refs/*:refs/*"])
    try git(bare, ["config", "remote.origin.mirror", "false"])
    t.expect(refusal(bulk)?.contains("Dep-abcd") == true)
    try git(bare, ["config", "remote.origin.mirror", "true"])
    try git(bare, ["update-ref", "refs/stash", "HEAD"])
    t.expect(refusal(bulk)?.contains("stash") == true)
    try git(bare, ["update-ref", "-d", "refs/stash"])
    write(bare, "index", "unexpected")
    t.expect(refusal(bulk)?.contains("Dep-abcd") == true)
    try FileManager.default.removeItem(atPath: bare + "/index")
    try FileManager.default.createDirectory(atPath: bare + "/worktrees", withIntermediateDirectories: false)
    t.expect(refusal(bulk)?.contains("Dep-abcd") == true)
    try FileManager.default.removeItem(atPath: bare + "/worktrees")
    t.expect(refusal(bulk) == nil, refusal(bulk) ?? "")
    let local = rev(repo, ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "reflog only"])
    try git(bare, ["-c", "protocol.file.allow=always", "fetch", "-q", "--no-tags", repo, local])
    let ref = "refs/heads/untagged"
    try git(bare, ["update-ref", "--create-reflog", ref, local])
    try git(bare, ["update-ref", ref, "HEAD"])
    t.expect(refusal(bulk)?.contains("Dep-abcd") == true)
    t.expect(!Git.removeWorktreeKeepingThreads(path: path).isOK)
    try git(bare, ["tag", "covered", local])
    t.eq(try bulk.remove().get(), nil)
  }
}

func worktreeInstalledPackageTests(_ t: T) throws {
  let fm = FileManager.default
  try withRemoval { repo, path, bulk in
    let child = path + "/.build/checkouts/PublicKeys"
    write(repo, "fixture.pem", "public fixture")
    try git(repo, ["add", "-f", "fixture.pem"])
    try git(repo, ["update-index", "--add", "--cacheinfo", "160000", rev(repo, ["rev-parse", "HEAD"]), "vendor"])
    try git(repo, ["commit", "-qm", "test fixtures"])
    try git(path, ["clone", "-q", repo, child])
    let single = ListedWorktreeRemoval(bulk.row, repo: repo, managedRoot: nil)
    t.expect(refusal(single) == nil, refusal(single) ?? "")
    try fm.createDirectory(atPath: child + "/vendor", withIntermediateDirectories: true)
    write(child, "vendor/data", "not a clone")
    t.expect(refusal(single)?.contains("PublicKeys") == true)
    try fm.removeItem(atPath: child + "/vendor/data")
    t.eq(try Git.previewWorktreeRemoval(path).get(), nil)
    write(child, "fixture.pem", "changed")
    t.expect(refusal(single)?.contains("PublicKeys") == true)
  }

  for node in [false, true] {
    try withRemoval { repo, path, bulk in
      write(repo + "/.git/info", "exclude", "node_modules/\n.venv/\n")
      write(repo, ".env", "same")
      write(path, ".env", "same")
      let outside = repo + "/external"
      try fm.createDirectory(atPath: outside, withIntermediateDirectories: true)
      write(outside, "python", "interpreter")
      if node {
        let child = path + "/node_modules/@scope/dep"
        try git(path, ["clone", "-q", repo, child])
        try fm.createSymbolicLink(atPath: path + "/node_modules/link", withDestinationPath: outside)
        write(child, "readme", "local edit")
        t.expect(refusal(bulk)?.contains("@scope/dep") == true)
        try git(child, ["restore", "readme"])
        try git(child, ["update-ref", "refs/stash", "HEAD"])
        t.expect(refusal(bulk)?.contains("stash") == true)
        try git(child, ["update-ref", "-d", "refs/stash"])
        for i in 0..<520 {
          try fm.createDirectory(atPath: path + "/node_modules/pkg\(i)/dist", withIntermediateDirectories: true)
        }
      } else {
        if let venv = ProcessInfo.processInfo.environment["WALRUS_REMOVAL_VENV"] {
          guard Git.canonicalPath(venv).hasPrefix("/private/tmp/"),
            Shell.run(["/bin/cp", "-cR", venv, path + "/.venv"]).ok else { throw GitError("Expected a temporary venv.") }
        } else {
          try fm.createDirectory(atPath: path + "/.venv/bin", withIntermediateDirectories: true)
          write(path, ".venv/pyvenv.cfg", "home = \(outside)")
        }
        try fm.createSymbolicLink(atPath: path + "/.venv/bin/fixture", withDestinationPath: outside + "/python")
        write(path, ".venv/local.key", "not installed")
        t.expect(refusal(bulk)?.contains("local.key") == true)
        try fm.removeItem(atPath: path + "/.venv/local.key")
      }
      do { try bulk.preflight() } catch { t.fail("\(error)") }
      t.eq(try bulk.remove().get(), nil)
      t.eq(try String(contentsOfFile: outside + "/python"), "interpreter")
    }
  }
}

/// Build databases and certificates are exceptions only with independent
/// evidence from the package manager. A matching pathname isn't enough.
func worktreeGeneratedFilesTests(_ t: T) throws {
  for folder in ["/.build", "/.build/index-build"] {
    try withRemoval { _, path, bulk in
      let fm = FileManager.default
      let build = path + folder
      try fm.createDirectory(atPath: build, withIntermediateDirectories: true)
      write(build, "workspace-state.json", "{}")
      write(build, "build.db", "personal data")
      t.expect(refusal(bulk)?.contains("build.db") == true)
      try fm.removeItem(atPath: build + "/build.db")
      let schema = """
        CREATE TABLE info (client_version INTEGER, iteration INTEGER);
        CREATE TABLE key_names (id INTEGER PRIMARY KEY, key STRING UNIQUE);
        CREATE TABLE rule_results (signature INTEGER, built_at INTEGER, computed_at INTEGER, dependencies BLOB);
        """
      t.expect(Shell.run(["/usr/bin/sqlite3", "build.db", schema], cwd: build).ok)
      t.expect(refusal(bulk) == nil, refusal(bulk) ?? "")
      t.expect(Shell.run(["/usr/bin/sqlite3", "build.db", "CREATE TABLE personal (name TEXT)"], cwd: build).ok)
      t.expect(refusal(bulk)?.contains("build.db") == true)
    }
  }
  try withRemoval { repo, path, bulk in
    write(repo + "/.git/info", "exclude", ".venv/\n")
    let site = path + "/.venv/lib/python3/site-packages"
    let bundle = "pip/_vendor/certifi/cacert.pem"
    let record = "pip-1.dist-info/RECORD"
    for file in [bundle, record] {
      try FileManager.default.createDirectory(atPath: site + "/" + (file as NSString).deletingLastPathComponent,
                                             withIntermediateDirectories: true)
    }
    write(site, bundle, "public-test")
    t.expect(refusal(bulk)?.contains("cacert.pem") == true)
    write(site, record, "\(bundle),sha256=psK6fJcB_kVVzgAdk6W9iL5ggBvVjdii4J175X-vQY8,11\r\n")
    t.expect(refusal(bulk) == nil, refusal(bulk) ?? "")
    write(site, bundle, "edited-test")
    t.expect(refusal(bulk)?.contains("cacert.pem") == true)
  }
}
