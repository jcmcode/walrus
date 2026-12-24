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
}
