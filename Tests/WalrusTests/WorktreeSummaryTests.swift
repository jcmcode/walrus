import Foundation
import WalrusCore

func worktreeSummaryTests(_ t: T) throws {
  let repo = Git.canonicalPath(makeRepo())
  defer { removeCheckout(repo) }
  let fm = FileManager.default
  func commit(_ path: String, _ file: String, _ value: String) throws {
    write(path, file, value)
    try git(path, ["add", file])
    try git(path, ["commit", "-qm", value])
  }
  func add(_ branch: String) throws -> String {
    try Git.addWorktree(repo: repo, branch: branch, root: "sibling").get()
  }
  try commit(repo, "shared", "original")
  t.eq(Git.linkedWorktrees(repo).count, 0)
  try git(repo, ["branch", "-m", "trunk"])
  try git(repo, ["update-ref", "refs/remotes/origin/trunk", "HEAD"])
  try git(repo, ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk"])
  let fresh = try add("fresh")
  let merged = try add("merged")
  try commit(merged, "merged.txt", "landed")
  try git(repo, ["merge", "--no-ff", "-qm", "land", "merged"])
  let conflict = try add("conflict")
  try commit(conflict, "shared", "topic")
  try commit(repo, "shared", "trunk")
  let clean = try add("clean")
  try commit(clean, "own", "ready")
  let dirty = try add("dirty")
  write(dirty, "shared", "edited")
  let untracked = try add("untracked")
  try git(repo, ["config", "status.showUntrackedFiles", "no"])
  write(untracked, "new", "untracked contents")
  let detached = try add("detached")
  try git(detached, ["switch", "--detach"])
  let locked = try add("locked")
  try git(repo, ["worktree", "lock", locked])
  let missing = try add("missing")
  try fm.removeItem(atPath: missing)
  let atBase = try add("new")
  var chat = ThreadInfo(projectID: UUID(), agent: "fixture", cwd: clean, isWorktree: true)
  let older = chat
  chat.id = UUID()
  chat.created = older.created.addingTimeInterval(1)
  var scan = WorktreeScan()
  func rows() -> [WorktreeSummary] {
    scan.rows(repo: repo, root: "sibling", checkouts: Git.linkedWorktrees(repo), threads: [older, chat])
  }
  let all = rows()
  t.eq(all.count, 10)
  t.expect(!all.contains { $0.id == repo })
  func row(_ path: String) throws -> WorktreeSummary {
    guard let value = all.first(where: { $0.id == path }) else { throw GitError("Missing row for \(path)") }
    return value
  }
  let landed = try row(merged)
  t.eq(landed.state(busy: false), "Merged")
  t.eq(landed.state(busy: true), "In use")
  t.expect(landed.chat == nil)
  t.eq(all.sorted { $0.precedes($1, working: []) }.first?.id, merged)
  t.eq(all.filter { $0.refusal(busy: false, terminal: false) == nil }.map(\.id), [merged])
  t.expect(landed.refusal(busy: true, terminal: false) != nil)
  t.expect(landed.refusal(busy: false, terminal: true) != nil)
  t.expect(try row(fresh).behind ?? 0 > 0)
  t.expect(try !row(fresh).merged)
  t.expect(try !row(atBase).merged && row(atBase).behind == 0)
  t.eq(try row(clean).state(busy: false), "Ready to merge")
  t.eq(try row(clean).chat, chat.id)
  t.eq(try row(clean).users.count, 2)
  t.eq(try row(dirty).state(busy: false), "Unsaved changes")
  t.eq(try row(untracked).state(busy: false), "Unsaved changes")
  t.eq(try row(detached).state(busy: false), "Detached HEAD")
  t.expect(try row(locked).checkout.isLocked)
  t.expect(try row(missing).problem != nil)
  t.eq(try row(conflict).state(busy: false), "Conflicts with trunk")
  for part in [conflict, "shared", "1 ahead", "1 behind"] { t.expect(try row(conflict).help.contains(part)) }
  t.eq(rows().first { $0.id == conflict }?.conflicts, ["shared"])
  try commit(conflict, "shared", "trunk")
  t.eq(rows().first { $0.id == conflict }?.conflicts, [])

  func removal(_ row: WorktreeSummary, root: String? = "sibling") -> ListedWorktreeRemoval {
    ListedWorktreeRemoval(row, repo: repo, managedRoot: root)
  }
  let request = removal(landed)
  let terminals = ListedWorktreeRemoval(landed, repo: repo, managedRoot: "sibling", terminalNames: ["drawer"])
  t.expect(terminals.hasTerminal(["drawer-2"]) && !terminals.hasTerminal(["drawer2"]))
  t.expect(!removal(landed, root: repo + "/elsewhere").remove().isOK)
  for path in [fresh, atBase, detached, locked, missing, clean] {
    t.expect(try !removal(row(path)).remove().isOK)
  }
  if let main = Git.worktrees(repo).first {
    t.expect(!removal(WorktreeSummary(main), root: nil).remove().isOK)
  } else { t.fail("missing main checkout") }
  // Each change happens after the user was shown the clean, merged row.
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/bin/sleep")
  process.arguments = ["60"]
  process.currentDirectoryURL = URL(fileURLWithPath: merged)
  try process.run()
  t.expect(!request.remove().isOK && fm.fileExists(atPath: merged))
  process.terminate()
  process.waitUntilExit()
  write(merged, "late", "keep me")
  t.expect(!request.remove().isOK && fm.fileExists(atPath: merged + "/late"))
  try fm.removeItem(atPath: merged + "/late")
  try git(merged, ["update-index", "--assume-unchanged", "merged.txt"])
  write(merged, "merged.txt", "hidden change")
  t.expect(!request.remove().isOK && fm.fileExists(atPath: merged))
  try git(merged, ["update-index", "--no-assume-unchanged", "merged.txt"])
  try git(merged, ["restore", "merged.txt"])
  try git(repo, ["worktree", "lock", merged])
  t.expect(!request.remove().isOK)
  try git(repo, ["worktree", "unlock", merged])
  try git(merged, ["switch", "-qc", "replacement"])
  t.expect(!request.remove().isOK)
  try git(merged, ["switch", "-q", "merged"])
  let admin = rev(merged, ["rev-parse", "--absolute-git-dir"])
  guard admin.hasPrefix(repo + "/.git/worktrees/") else { return t.fail("unexpected registration") }
  write(admin, "MERGE_HEAD", rev(repo, ["rev-parse", "HEAD"]) + "\n")
  t.expect(!request.remove().isOK)
  try fm.removeItem(atPath: admin + "/MERGE_HEAD")
  try commit(repo, "later", "base moved")
  t.expect(!request.remove().isOK)
  guard let updated = rows().first(where: { $0.id == merged }) else { return t.fail("lost merged row") }
  t.expect(try removal(updated).remove().get() == nil)
  t.expect(!fm.fileExists(atPath: merged))
  t.eq(rev(repo, ["rev-parse", "refs/heads/merged"]), landed.checkout.head)
  guard let saved = try removal(row(untracked), root: nil).remove().get() else { return t.fail("no recovery") }
  t.eq(rev(repo, ["show", saved + ":new"]), "untracked contents")
  t.eq(rev(repo, ["rev-parse", "refs/heads/untracked"]), try row(untracked).checkout.head)
  t.expect(fm.fileExists(atPath: repo + "/shared"))
}

func worktreeSizeTests(_ t: T) throws {
  let dir = scratchDir("size")
  let other = scratchDir("outside")
  let fm = FileManager.default
  defer {
    try? fm.removeItem(atPath: dir)
    try? fm.removeItem(atPath: other)
  }
  try Data(repeating: 1, count: 1_048_576).write(to: URL(fileURLWithPath: other + "/large"))
  try fm.createSymbolicLink(atPath: dir + "/link", withDestinationPath: other)
  t.expect(WorktreeSizes.allocated(dir + "/link") == nil)
  t.expect((WorktreeSizes.allocated(dir) ?? Int64.max) < 1_048_576)
  try fm.copyItem(atPath: other + "/large", toPath: dir + "/.hidden")
  try fm.linkItem(atPath: dir + "/.hidden", toPath: dir + "/alias")
  let size = WorktreeSizes.allocated(dir) ?? -1
  t.expect(size >= 1_048_576 && size < 2_097_152)
  write(dir, "transient", "temporary")
  let after = WorktreeSizes.allocated(dir) { path in
    if path.hasSuffix("/transient") { try? fm.removeItem(atPath: path) }
  }
  t.expect(!fm.fileExists(atPath: dir + "/transient"))
  t.expect(after != nil)
  let unknown = WorktreeSummary(GitWorktree(path: dir))
  var measured = unknown
  measured.bytes = size
  t.eq(WorktreeSummary.totalBytes([measured]), size)
  t.eq(WorktreeSummary.totalBytes([measured, unknown]), nil)
}

func worktreeIdentityTests(_ t: T) throws {
  let repo = Git.canonicalPath(makeRepo())
  defer { removeCheckout(repo) }
  try git(repo, ["commit", "--allow-empty", "-qm", "initial"])
  let linked = try Git.addWorktree(repo: repo, branch: "Project", root: "sibling").get()
  let wt = try Git.addWorktree(repo: repo, branch: "Café", root: "sibling").get()
  try git(wt, ["commit", "--allow-empty", "-qm", "topic"])
  try git(repo, ["merge", "--ff-only", "Café"])
  let sensitive = try URL(fileURLWithPath: wt).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
    .volumeSupportsCaseSensitiveNames == true
  let nfd = wt.decomposedStringWithCanonicalMapping
  let alternate = nfd.replacingOccurrences(of: "Caf", with: "caf")
  let alias = sensitive ? nfd : alternate
  for folds in [false, true] {
    let key = Git.checkoutKey(wt, ignoringCase: folds)
    t.eq(Git.containsCheckoutKey(key, Git.checkoutKey(alternate + "/src", ignoringCase: folds)), folds)
    t.expect(Git.containsCheckoutKey(key, Git.checkoutKey(nfd + "/src", ignoringCase: folds)))
    t.expect(!Git.containsCheckoutKey(key, key + "-other"))
  }
  t.eq(Git.path(alternate + "/sub", isInside: wt), !sensitive)
  t.expect(Git.path(nfd, isInside: wt))
  t.eq(CheckoutProcesses.parse("p100\ncsh\nn" + alternate + "/src\n", root: wt).count, sensitive ? 0 : 1)
  t.expect(!Git.path(nfd + "-other", isInside: wt))
  let thread = ThreadInfo(projectID: UUID(), agent: "fixture", cwd: alias, isWorktree: true)
  let child = ThreadInfo(projectID: UUID(), agent: "fixture", cwd: wt + "/sub")
  t.expect(WorktreeRelease.uses(child, root: alias))
  t.expect(WorktreeRelease(thread: thread, in: [thread], projects: [Project(name: "inside", path: wt)]) == nil)
  t.eq(WorktreeRelease(thread: thread, in: [thread, child], projects: [])?.users.count, 2)
  t.expect(ThreadDeletion(deletingThread: thread.id, from: [thread, child], projects: []).worktrees().isEmpty)
  var scan = WorktreeScan()
  let list = Git.linkedWorktrees(linked)
  t.eq(list.map(\.path), [wt])
  let rows = scan.rows(repo: linked, root: "sibling", checkouts: list, threads: [thread, child])
  guard let row = rows.first(where: { $0.id == wt }) else { return t.fail("no sibling row") }
  t.eq(row.chat, thread.id)
  t.eq(row.users, [thread.id, child.id])
  t.expect(row.managed)
  t.expect(try { try ListedWorktreeRemoval(row, repo: linked, managedRoot: "sibling").check(); return true }())
  let aliasRepo = sensitive ? repo : repo.replacingOccurrences(of: "walrus-git-", with: "WALRUS-GIT-")
  let mainRows = scan.rows(repo: aliasRepo, root: "sibling", checkouts: Git.linkedWorktrees(aliasRepo), threads: [])
  t.expect(mainRows.count == 2 && mainRows.allSatisfy(\.managed))
}

func worktreeRebaseTests(_ t: T) throws {
  let repo = Git.canonicalPath(makeRepo())
  defer { removeCheckout(repo) }
  try git(repo, ["commit", "--allow-empty", "-qm", "initial"])
  func add(_ branch: String) throws -> String { try Git.addWorktree(repo: repo, branch: branch, root: "sibling").get() }
  func commit(_ path: String, _ name: String) throws {
    write(path, name, name)
    try git(path, ["add", name])
    try git(path, ["commit", "-qm", name])
  }
  let topic = try add("topic")
  let vanished = try add("vanished")
  let fresh = try add("fresh")
  let fast = try add("fast")
  try commit(topic, "own")
  // A fresh branch inherits a commit but has never made one itself.
  let inherited = repo + ".worktrees/inherited"
  try git(repo, ["worktree", "add", "-b", "inherited", inherited, "topic"])
  try commit(vanished, "same")
  try commit(repo, "same")
  try commit(repo, "base")
  for path in [topic, vanished, fresh, inherited] { try git(path, ["rebase", "main"]) }
  try git(fast, ["merge", "--ff-only", "main"])
  t.expect(rev(topic, ["reflog", "-1", "--format=%gs"]).hasPrefix("rebase (finish):"))
  t.eq(rev(vanished, ["rev-parse", "HEAD"]), rev(repo, ["rev-parse", "HEAD"]))
  var scan = WorktreeScan()
  func merged() -> [String] {
    scan.rows(repo: repo, root: "sibling", checkouts: Git.linkedWorktrees(repo), threads: [])
      .filter(\.merged).map(\.name)
  }
  t.eq(merged(), [])
  try git(repo, ["merge", "--ff-only", "topic"])
  try git(repo, ["merge", "--no-ff", "-qm", "inherit", "inherited"])
  t.expect(rev(inherited, ["reflog", "-1", "--format=%gs", "refs/heads/inherited"]).hasPrefix("rebase (finish):"))
  t.eq(merged(), ["topic"])
  try git(topic, ["reflog", "expire", "--expire=now", "refs/heads/topic"])
  t.eq(merged(), [])
}

func worktreePreflightTests(_ t: T) throws {
  let repo = Git.canonicalPath(makeRepo())
  defer { removeCheckout(repo) }
  let fm = FileManager.default
  write(repo, ".gitignore", "build/\n.env*\n*.db\n*.key\nlocal\n")
  try git(repo, ["add", ".gitignore"])
  try git(repo, ["commit", "-qm", "initial"])
  let path = try Git.addWorktree(repo: repo, branch: "topic", root: "sibling").get()
  write(path, "tracked", "original")
  try git(path, ["add", "tracked"])
  try git(path, ["commit", "-qm", "topic"])
  try git(repo, ["merge", "--ff-only", "topic"])
  var scan = WorktreeScan()
  let rows = scan.rows(repo: repo, root: "sibling", checkouts: Git.linkedWorktrees(repo), threads: [])
  guard let row = rows.first, row.merged else { return t.fail("expected a merged checkout") }
  let item = ListedWorktreeRemoval(row, repo: repo, managedRoot: "sibling")
  func refusal(_ request: ListedWorktreeRemoval) -> String? {
    do { try request.preflight(); return nil } catch { return error.message }
  }
  t.expect(row.bytes == nil && refusal(item) == nil)
  var unknown = item
  unknown.processes = { _ in nil }
  t.expect(refusal(unknown)?.contains("running processes") == true)
  try git(repo, ["worktree", "lock", path])
  t.expect(refusal(item) != nil)
  try git(repo, ["worktree", "unlock", path])
  for flag in ["assume-unchanged", "skip-worktree"] {
    try git(path, ["update-index", "--" + flag, "tracked"])
    var race = item
    race.processes = { dir in write(dir, "tracked", "during process check"); return [] }
    t.expect(!race.remove().isOK && fm.fileExists(atPath: path))
    t.eq(rev(path, ["status", "--porcelain"]), "")
    t.expect(refusal(item)?.contains("unsaved") == true)
    try git(path, ["update-index", "--no-" + flag, "tracked"])
    try git(path, ["restore", "tracked"])
  }
  let build = path + "/build"
  try fm.createDirectory(atPath: build, withIntermediateDirectories: true)
  write(build, "object", "build output")
  write(path, ".env", "same")
  write(repo, ".env", "same")
  t.eq(Git.localFileWarning(path), nil)
  t.expect(refusal(item) == nil)
  try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: path + "/.env")
  t.expect(refusal(item)?.contains(".env") == true)
  try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path + "/.env")
  write(path, ".env", "diff")
  write(path, ".env.local", "temporary")
  write(path, "storage.db", "local data")
  write(path, "local", "custom")
  try fm.createDirectory(atPath: path + "/config", withIntermediateDirectories: true)
  write(path, "config/dev.key", "fixture")
  let warning = Git.localFileWarning(path)
  for name in [".env", ".env.local", "storage.db", "local", "config/dev.key"] {
    t.expect(warning?.contains(name.debugDescription) == true)
  }
  t.eq(refusal(item), warning)
  t.expect(!item.remove().isOK)
  t.expect(refusal(ListedWorktreeRemoval(row, repo: repo, managedRoot: nil)) == nil)
  for file in [".env", ".env.local", "storage.db", "local", "config/dev.key"] {
    try fm.removeItem(atPath: path + "/" + file)
  }
  try fm.createSymbolicLink(atPath: path + "/.env", withDestinationPath: repo + "/.env")
  t.expect(refusal(item)?.contains(".env") == true)
  try fm.removeItem(atPath: path + "/.env")
  var lateConfig = item
  lateConfig.processes = { dir in write(dir, ".env", "late"); return [] }
  t.expect(!lateConfig.remove().isOK && fm.fileExists(atPath: path + "/.env"))
  try fm.removeItem(atPath: path + "/.env")
  var nested = item
  nested.processes = { dir in
    guard Shell.run(["git", "init", "-q", "build/embedded"], cwd: dir).ok else { return nil }
    return []
  }
  t.expect(!nested.remove().isOK && fm.fileExists(atPath: build + "/embedded/.git"))
  // Git may report embedded/ in the ignored listing before the physical walk.
  t.expect(refusal(item)?.contains("embedded") == true)
  let single = ListedWorktreeRemoval(row, repo: repo, managedRoot: nil)
  t.expect(refusal(single)?.contains("nested") == true)
  t.expect(!single.remove().isOK && fm.fileExists(atPath: build + "/embedded/.git"))
  try fm.removeItem(atPath: build + "/embedded")
  var lateNested = single
  lateNested.processes = nested.processes
  t.expect(!lateNested.remove().isOK && fm.fileExists(atPath: build + "/embedded/.git"))
  try fm.removeItem(atPath: build + "/embedded")
  t.expect(row.bytes == nil && item.remove().isOK && !fm.fileExists(atPath: path))
}
