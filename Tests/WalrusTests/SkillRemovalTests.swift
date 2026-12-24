import Foundation
import WalrusCore

private func present(_ path: String) -> Bool { access(path, F_OK) == 0 }
private func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
private extension T {
  func eq<V: Equatable>(_ a: V, _ b: V, _ note: String, line: UInt = #line) { expect(a == b, "\(note): \(a) != \(b)", line: line) }
}
private let copy = "/.agents/skills/demo"

/// A project with one skill, placed in one worktree. Removal finds the store through
/// `configureRemovalRecovery` alone, as in the app and the session host.
private struct Removal {
  let f: SkillFixture
  let tree: String
  let thread: ThreadInfo
  var copies: String { f.store.directory.path + "/skill-copies" }

  func refresh() throws -> SkillRow { try f.refresh([thread]) }
  func edit(_ body: String = "Edited here") throws {
    try skillWrite(URL(fileURLWithPath: tree + copy + "/SKILL.md"), skillMarkdown("demo", body))
  }
  func output(_ path: String = "output/result.txt", _ body: String = "result") throws {
    try skillWrite(URL(fileURLWithPath: tree + copy + "/" + path), body)
  }
  func saved() throws -> [SkillIssue] { try refresh().issues.filter(\.output) }
  func remove() -> Result<String?, GitError> { Git.removeWorktreeKeepingThreads(path: tree) }
  func recreate() throws { _ = try Git.recreateWorktree(repo: f.repo.path, path: tree, branch: "topic").get() }
  /// Merged into main, as Remove All Merged wants it.
  func bulk() throws -> ListedWorktreeRemoval {
    try git(URL(fileURLWithPath: tree), "commit", "--allow-empty", "-qm", "work")
    try git(f.repo, "merge", "-q", "--ff-only", "topic")
    var scan = WorktreeScan()
    guard let row = scan.rows(repo: f.repo.path, root: "sibling", checkouts: Git.linkedWorktrees(f.repo.path), threads: []).first,
      row.merged else { throw GitError("bad fixture") }
    var item = ListedWorktreeRemoval(row, repo: f.repo.path, managedRoot: "sibling")
    item.processes = { _ in [] }
    return item
  }
}

private func withSkill(_ label: String, before: (SkillFixture) throws -> Void = { _ in }, _ body: (Removal) throws -> Void) throws {
  try withDirectory(label) { base in
    let f = try SkillFixture(base)
    try f.add()
    try before(f)
    Git.configureRemovalRecovery(beside: f.store.directory.appendingPathComponent("state.json"))
    defer { Git.configureRemovalRecovery(beside: f.fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
    let tree = try Git.addWorktree(from: f.repo.path, newBranch: "topic", root: "sibling").get().path
    let r = Removal(f: f, tree: tree, thread: ThreadInfo(projectID: f.project.id, agent: "test", cwd: tree, isWorktree: true))
    _ = try r.refresh()
    guard present(tree + copy + "/SKILL.md") else { throw GitError("The skill wasn't placed.") }
    try body(r)
  }
}

private func message<T>(_ result: Result<T, GitError>) -> String {
  if case .failure(let error) = result { return error.message }
  return "removed"
}

/// Each function that takes a checkout away, with an edit and output, then output alone.
func skillRemovalPathTests(_ t: T) throws {
  let paths: [(String, (Removal) -> Result<Void, GitError>)] = [
    ("archive", { $0.remove().map { _ in } }),
    ("delete", { Git.removeWorktreeKeepingBranch(path: $0.tree).map { _ in } }),
    ("new chat rollback", { Git.removeWorktreeAndBranch(repo: $0.f.repo.path, path: $0.tree, branch: "topic", force: false) }),
    ("forced", { Git.removeWorktreeAndBranch(repo: $0.f.repo.path, path: $0.tree, branch: "topic", force: true) }),
    ("single", { Git.removeWorktree(repo: $0.f.repo.path, path: $0.tree) }),
    ("listed", { r in
      guard let bulk = try? r.bulk() else { return .failure(GitError("bad fixture")) }
      var item = ListedWorktreeRemoval(bulk.row, repo: bulk.repo, managedRoot: nil)
      item.processes = { _ in [] }
      return item.remove().map { _ in }
    }),
    ("graph", { r in
      let plan = Git.planOperation(.removeWorktree(path: r.tree), cwd: r.f.repo.path)
      switch Git.runOperation(plan, repo: r.f.repo.path, root: "sibling") {
      case .success: return .success(())
      case .failure(let error): return .failure(GitError("\(error)"))
      }
    }),
  ]
  for (name, remove) in paths {
    for edited in [true, false] {
      try withSkill("path") { r in
        if edited { try r.edit() }
        try r.output()
        let outcome = remove(r)
        t.expect(outcome.isOK, "\(name): \(message(outcome))")
        t.expect(!present(r.tree), name)
        let issues = try r.saved()
        t.eq(issues.count, 1, name)
        guard let issue = issues.first else { return }
        t.eq(issue.edit != nil, edited, name)
        t.eq(text(issue.path + "/output/result.txt"), "result", name)
        t.eq(text(issue.path + "/SKILL.md"), edited ? skillMarkdown("demo", "Edited here") : nil, name)
      }
    }
  }
  // Automatic cleanup of a subagent, whose folder is matched by its mark first.
  try withSkill("subagent") { r in
    let made = try Git.createSubagentWorktree(parentCWD: r.f.repo.path, branch: "subagent/demo", root: "sibling").get()
    var child = ThreadInfo(projectID: r.f.project.id, agent: "test", cwd: made.cwd, branch: "subagent/demo",
      isWorktree: true, parentThreadID: UUID(), subagentDepth: 1)
    child.worktreePath = made.worktreePath
    _ = try r.f.refresh([r.thread, child])
    try skillWrite(URL(fileURLWithPath: made.worktreePath + copy + "/output/child.txt"), "from the child")
    t.expect(Git.isSubagentCheckout(repo: r.f.repo.path, thread: child))
    t.expect(Git.removeWorktreeKeepingBranch(path: made.worktreePath).isOK)
    _ = Git.cleanUpSubagentBranch(repo: r.f.repo.path, thread: child, landedIn: [], requireNote: false)
    t.expect(!present(made.worktreePath))
    let issue = try r.f.refresh([r.thread]).issues.first(where: \.output)
    t.eq(issue.flatMap { text($0.path + "/output/child.txt") }, "from the child")
    t.eq(try r.f.fm.contentsOfDirectory(atPath: r.copies).count, 1)
  }
  // A fresh checkout is only discarded when nothing was added to it.
  try withSkill("fresh") { r in
    let wt = try Git.addWorktree(from: r.f.repo.path, newBranch: "fresh", root: "sibling").get()
    let thread = ThreadInfo(projectID: r.f.project.id, agent: "test", cwd: wt.path, isWorktree: true)
    _ = try r.f.refresh([r.thread, thread])
    try skillWrite(URL(fileURLWithPath: wt.path + copy + "/output/a.txt"), "a")
    t.expect(message(Git.discardUnusedWorktree(wt)).contains("output/a.txt"))
    t.expect(present(wt.path + copy + "/output/a.txt"))
    try r.f.fm.removeItem(atPath: wt.path + copy + "/output")
    t.expect(Git.discardUnusedWorktree(wt).isOK)
  }
}

func skillRemovalCaseTests(_ t: T) throws {
  // Archive and restore: output returns to the copy, and an edit stays for review.
  try withSkill("restore-output") { r in
    try r.output()
    try r.output("__pycache__/tool.pyc", "cache")
    t.eq(try Git.previewWorktreeRemoval(r.tree).get(), "Changed files in demo will be saved in Skills.")
    t.expect(r.remove().isOK)
    guard let issue = try r.saved().first else { return t.fail("not saved") }
    t.expect(!present(issue.path + "/__pycache__"))
    try r.recreate()
    t.eq(try r.refresh().issues.count, 0)
    t.eq(text(r.tree + copy + "/output/result.txt"), "result")
    t.expect(!present(issue.path))
  }
  try withSkill("restore-edit") { r in
    try r.edit()
    t.expect(r.remove().isOK)
    try r.recreate()
    let row = try r.refresh()
    t.eq(text(r.tree + copy + "/SKILL.md"), skillMarkdown("demo"))
    guard let issue = row.issues.first(where: \.output) else { return t.fail("not saved") }
    try r.f.store.resolve(issue, row: row, keep: true)
    _ = try r.refresh()
    t.eq(text(r.tree + copy + "/SKILL.md"), skillMarkdown("demo", "Edited here"))
  }
  // Nothing to save leaves nothing behind.
  try withSkill("pristine") { r in
    try r.output("__pycache__/tool.pyc", "cache")
    try r.output(".DS_Store", "finder")
    t.eq(try Git.previewWorktreeRemoval(r.tree).get(), nil)
    t.expect(r.remove().isOK)
    t.eq(try r.saved().count, 0)
    t.eq((try? r.f.fm.contentsOfDirectory(atPath: r.copies)) ?? [], [])
  }
  // Links and permissions survive, and a file the user removed is an edit.
  try withSkill("kinds") { r in
    try r.f.fm.removeItem(atPath: r.tree + copy + "/SKILL.md")
    try r.output("run.sh", "#!/bin/sh")
    chmod(r.tree + copy + "/run.sh", 0o500)
    try r.f.fm.createSymbolicLink(atPath: r.tree + copy + "/latest", withDestinationPath: "run.sh")
    t.expect(r.remove().isOK)
    guard let issue = try r.saved().first else { return t.fail("not saved") }
    t.expect(issue.edit != nil)
    t.eq(try r.f.fm.destinationOfSymbolicLink(atPath: issue.path + "/latest"), "run.sh")
    t.eq((try r.f.fm.attributesOfItem(atPath: issue.path + "/run.sh")[.posixPermissions] as? Int), 0o500)
  }
  // A script still running in a replaced copy writes there, not in the live one.
  try withSkill("replaced") { r in
    try r.output("output/first.txt", "first")
    let old = open(r.tree + copy, O_RDONLY | O_DIRECTORY)
    defer { close(old) }
    try skillWrite(r.f.original, skillMarkdown("demo", "Update"))
    _ = try r.refresh()
    let file = openat(old, "output/late.txt", O_CREAT | O_EXCL | O_WRONLY, 0o600)
    guard file >= 0 else { return t.fail("old copy is gone") }
    _ = "late".withCString { Darwin.write(file, $0, 4) }
    close(file)
    t.expect(r.remove().isOK)
    let issues = try r.saved()
    t.eq(issues.count, 2)
    t.eq(issues.compactMap { text($0.path + "/output/late.txt") }, ["late"])
    t.eq(issues.compactMap { text($0.path + "/output/first.txt") }, ["first"])
  }
  // Walrus's rule hides these paths from Git even without a receipt for them.
  try withSkill("no-receipt") { r in
    try r.edit()
    let file = r.f.store.directory.appendingPathComponent("project-skills.json")
    var state = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    state["copies"] = (state["copies"] as! [[String: Any]]).filter { $0["path"] as? String != r.tree }
    try JSONSerialization.data(withJSONObject: state).write(to: file)
    t.expect(r.remove().isOK)
    t.eq(try r.saved().compactMap { text($0.path + "/SKILL.md") }, [skillMarkdown("demo", "Edited here")])
  }
  try withSkill("personal") { r in
    let other = try Git.addWorktree(from: r.f.repo.path, newBranch: "other", root: "sibling").get().path
    try skillWrite(URL(fileURLWithPath: other + copy + "/SKILL.md"), "personal")
    try skillWrite(URL(fileURLWithPath: other + "/.claude/skills/demo/notes.md"), "claude notes")
    t.expect(Git.removeWorktreeKeepingThreads(path: other).isOK)
    let issues = try r.saved()
    t.eq(Set(issues.compactMap { text($0.path + "/SKILL.md") ?? text($0.path + "/notes.md") }), ["personal", "claude notes"])
  }
  // Git keeps the tracked skill. The rule still hides a file added beside it.
  try withSkill("tracked") { r in
    let tree = try Git.addWorktree(from: r.f.repo.path, newBranch: "tracks", root: "sibling").get().path
    let url = URL(fileURLWithPath: tree)
    try skillWrite(URL(fileURLWithPath: tree + copy + "/SKILL.md"), "tracked")
    try git(url, "add", "-f", ".agents/skills/demo/SKILL.md")
    try git(url, "commit", "-qm", "skill")
    try skillWrite(URL(fileURLWithPath: tree + copy + "/added.md"), "added")
    t.expect(Git.removeWorktreeKeepingThreads(path: tree).isOK)
    let row = try r.f.store.refresh(projects: [r.f.project], threads: [r.thread])[r.f.project.id]?.first { $0.source == nil }
    let saved = row?.issues.filter(\.output) ?? []
    t.eq(saved.compactMap { text($0.path + "/added.md") }, ["added"])
    t.expect(saved.allSatisfy { !present($0.path + "/SKILL.md") })
  }
}

/// A branch can re-include the skill folders. Then Git sees Walrus's copies too, and only
/// what is the user's may reach the recovery branch.
func skillRemovalShownTests(_ t: T) throws {
  func files(_ r: Removal, _ branch: String?) -> Set<String> {
    guard let branch else { return [] }
    return Set(rev(r.f.repo.path, ["diff", "--name-only", "topic", branch]).split(separator: "\n").map(String.init))
  }
  /// The copy is placed first, then the rules change under it, as after a branch switch.
  func shown(_ body: (Removal) throws -> Void) throws {
    try withSkill("shown") { r in
      try skillWrite(r.f.original, skillMarkdown("demo", "Update"))
      _ = try r.refresh()
      let tree = URL(fileURLWithPath: r.tree)
      try skillWrite(tree.appendingPathComponent(".gitignore"), "!.agents/**\n!.claude/**\n")
      try git(tree, "add", ".gitignore")
      try git(tree, "commit", "-qm", "show skills")
      t.expect(rev(r.tree, ["status", "--porcelain", "-uall"]).contains(".agents/skills/demo/SKILL.md"))
      try body(r)
    }
  }
  for clean in [true, false] {
    try shown { r in
      let result = clean ? Git.removeWorktreeAndBranch(repo: r.f.repo.path, path: r.tree, branch: "", force: false).map { nil } : r.remove()
      t.expect(result.isOK, message(result))
      t.eq(try result.get(), nil as String?)
      t.eq(rev(r.f.repo.path, ["branch", "--list", "walrus-wt-delete-*"]), "")
      t.eq(try r.saved().count, 0)
    }
  }
  try shown { r in
    let tree = URL(fileURLWithPath: r.tree)
    try skillWrite(tree.appendingPathComponent(".agents/skills/team/SKILL.md"), "team")
    try git(tree, "add", ".agents/skills/team/SKILL.md")
    try git(tree, "commit", "-qm", "team skill")
    try skillWrite(tree.appendingPathComponent(".agents/skills/team/SKILL.md"), "team edit")
    try skillWrite(tree.appendingPathComponent(".agents/skills/team/more.md"), "more")
    try skillWrite(tree.appendingPathComponent(".agents/skills/mine/SKILL.md"), "mine")
    try r.f.fm.createSymbolicLink(atPath: r.tree + "/.claude/skills/mine", withDestinationPath: "../../.agents/skills/mine")
    try r.edit()
    try r.output()
    let branch = try r.remove().get()
    t.eq(files(r, branch), [".agents/skills/team/SKILL.md", ".agents/skills/team/more.md", ".agents/skills/mine/SKILL.md", ".claude/skills/mine"])
    let issues = try r.saved()
    t.eq(issues.count, 1)
    t.eq(issues.first.flatMap { text($0.path + "/SKILL.md") }, skillMarkdown("demo", "Edited here"))
    t.eq(issues.first.flatMap { text($0.path + "/output/result.txt") }, "result")
    try r.recreate()
    t.eq(text(r.tree + "/.agents/skills/mine/SKILL.md"), "mine")
  }
  // The user's own skill took the copy's place. Git has it, so Skills doesn't need it too.
  try shown { r in
    try r.f.fm.removeItem(atPath: r.tree + copy)
    try skillWrite(URL(fileURLWithPath: r.tree + copy + "/SKILL.md"), "personal")
    let branch = try r.remove().get()
    t.expect(files(r, branch).contains(".agents/skills/demo/SKILL.md"))
    t.eq(try r.saved().count, 0)
  }
  // Moved before a refresh noticed: known by identity, though no record names this folder.
  try shown { r in
    let moved = r.tree + "-moved"
    try r.output()
    try git(r.f.repo, "worktree", "move", r.tree, moved)
    let branch = try Git.removeWorktreeKeepingThreads(path: moved).get()
    t.eq(branch, nil)
    let row = try r.f.store.refresh(projects: [r.f.project], threads: [])[r.f.project.id]?.first { $0.source == nil }
    t.eq(row?.issues.compactMap { text($0.path + "/output/result.txt") } ?? [], ["result"])
  }
  // It can't tell whose this is.
  try shown { r in
    let file = r.f.store.directory.appendingPathComponent("project-skills.json")
    var state = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    state["copies"] = (state["copies"] as! [Any]) + [["name": "mine", "path": 7]]
    try JSONSerialization.data(withJSONObject: state).write(to: file)
    try skillWrite(URL(fileURLWithPath: r.tree + "/.agents/skills/mine/SKILL.md"), "mine")
    let outcome = r.remove()
    t.expect(message(outcome).contains(".agents/skills/mine"), message(outcome))
    t.eq(text(r.tree + "/.agents/skills/mine/SKILL.md"), "mine")
  }
}

func skillRemovalBulkTests(_ t: T) throws {
  func check(_ item: ListedWorktreeRemoval) -> String? {
    do { try item.check(); return nil } catch { return error.message }
  }
  // More names than Git's listing is allowed to print for ordinary ignored files.
  try withSkill("bulk", before: { f in
    let folder = f.original.deletingLastPathComponent()
    let long = String(repeating: "n", count: 180)
    for i in 0..<900 { try skillWrite(folder.appendingPathComponent("data/\(long)-\(i).txt"), "\(i)") }
    try skillWrite(folder.appendingPathComponent("data/test.pem"), "fixture")
  }) { r in
    // An update leaves a replaced copy in the worktree as well.
    try skillWrite(r.f.original, skillMarkdown("demo", "Update"))
    _ = try r.refresh()
    let item = try r.bulk()
    t.eq(Git.localFileWarning(r.tree), nil)
    t.eq(check(item), nil)
    let outcome = item.remove()
    t.expect(outcome.isOK, message(outcome))
    t.expect(!present(r.tree))
    t.eq(try r.saved().count, 0)
  }
  // Anything of the user's own still blocks, wherever it is.
  for (file, body) in [(".env", "SECRET=1"), (".agents/skills/mine/notes.txt", "mine")] {
    try withSkill("ignored", before: { f in
      try skillWrite(f.repo.appendingPathComponent(".gitignore"), ".env\n.agents/skills/mine\n")
      try git(f.repo, "add", ".gitignore")
      try git(f.repo, "commit", "-qm", "ignore")
    }) { r in
      let item = try r.bulk()
      try skillWrite(URL(fileURLWithPath: r.tree + "/" + file), body)
      let reason = check(item) ?? "allowed"
      t.expect(reason.contains(file) && !reason.contains("demo"), reason)
      t.expect(!item.remove().isOK)
      t.eq(text(r.tree + "/" + file), body)
    }
  }
  // Remove All Merged never saves. "build" would otherwise pass as disposable output.
  for file in ["SKILL.md", "output/a.txt", "build/result.txt", "node_modules/a/index.js"] {
    try withSkill("changed") { r in
      let item = try r.bulk()
      try r.output(file, "changed")
      t.expect(check(item)?.contains("demo/" + file) == true, "\(file): \(check(item) ?? "allowed")")
      t.expect(!item.remove().isOK)
      t.eq(text(r.tree + copy + "/" + file), "changed")
    }
  }
}

/// Anything that can't be read or saved keeps the worktree, with the reason.
func skillRemovalUnsafeTests(_ t: T) throws {
  func kept(_ r: Removal, _ words: String, line: UInt = #line) {
    let outcome = r.remove()
    t.expect(message(outcome).contains(words), message(outcome), line: line)
    t.expect(present(r.tree + "/.git") && present(r.tree + copy), line: line)
    t.expect(!Git.removalPending(r.tree), line: line)
  }
  for damage in ["{", "record"] {
    try withSkill("state") { r in
      try r.edit()
      let file = r.f.store.directory.appendingPathComponent("project-skills.json")
      if damage == "record" {
        var state = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        state["copies"] = (state["copies"] as! [Any]) + [["future": true]]
        try JSONSerialization.data(withJSONObject: state).write(to: file)
      } else { try skillWrite(file, damage) }
      for _ in 0..<2 { kept(r, "can’t read its skill records") }
      // It says nothing about a checkout with no skill in it.
      let plain = try Git.addWorktree(from: r.f.repo.path, newBranch: "plain", root: "sibling").get().path
      t.expect(Git.removeWorktreeKeepingThreads(path: plain).isOK)
    }
  }
  for file in ["SKILL.md", "output/secret"] {
    try withSkill("unreadable") { r in
      try r.output("output/secret", "secret")
      chmod(r.tree + copy + "/" + file, 0)
      kept(r, "skill files")
      chmod(r.tree + copy + "/" + file, 0o600)
      t.expect(r.remove().isOK)
      t.eq(try r.saved().count, 1)
    }
  }
  try withSkill("unwritable") { r in
    try r.output()
    _ = try r.f.store.refresh(projects: [r.f.project], threads: [r.thread])
    try? r.f.fm.createDirectory(atPath: r.copies, withIntermediateDirectories: true)
    chmod(r.copies, 0o500)
    kept(r, "Permission denied")
    chmod(r.copies, 0o700)
    t.expect(r.remove().isOK)
    t.eq(try r.saved().count, 1)
  }
  // A write after the save undoes the removal, and the copy that is no longer needed.
  try withSkill("late") { r in
    try r.output()
    Git.removalCheckpoint = { step in
      guard step == .moved, let parked = try? r.f.fm.contentsOfDirectory(atPath: (r.tree as NSString).deletingLastPathComponent)
        .first(where: { $0.hasPrefix(".walrus-removing-") }) else { return }
      try? skillWrite(URL(fileURLWithPath: (r.tree as NSString).deletingLastPathComponent + "/" + parked + copy + "/output/late.txt"), "late")
    }
    defer { Git.removalCheckpoint = nil }
    kept(r, "restored")
    Git.removalCheckpoint = nil
    t.eq(text(r.tree + copy + "/output/late.txt"), "late")
    // The set of files changed, so the first copy isn't a duplicate by content, but both files are live.
    t.eq(try r.saved().count, 0)
    t.eq(try r.f.fm.contentsOfDirectory(atPath: r.copies), [])
    t.expect(r.remove().isOK)
    t.eq(try r.saved().compactMap { text($0.path + "/output/late.txt") }, ["late"])
  }
}

/// The helper from the removal tests, killed between saving and removing.
func skillRemovalCrashTests(_ t: T) throws {
  for step in [Git.RemovalStep.skills, .notes, .moved, .unregistered, .committed, .deleting] {
    try withRemoval { repo, tree, _ in
      let support = URL(fileURLWithPath: repo + "/.git")
      let store = SkillStore(directory: support)
      let project = Project(name: "Main", path: repo)
      let thread = ThreadInfo(projectID: project.id, agent: "test", cwd: tree, isWorktree: true)
      try store.prepare()
      let file = support.appendingPathComponent("name.md")
      try skillWrite(file, skillMarkdown("demo"))
      try store.add(SkillImport(url: file), to: project.id)
      _ = try store.refresh(projects: [project], threads: [thread])
      try skillWrite(URL(fileURLWithPath: tree + copy + "/SKILL.md"), skillMarkdown("demo", "Edited here"))
      try skillWrite(URL(fileURLWithPath: tree + copy + "/output/result.txt"), "result")
      let nonce = UUID().uuidString
      write(repo + "/.git", "removal-test", nonce)
      func run(_ action: String) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = ["--removal-worker", repo, nonce, action]
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
      }
      func copies() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: repo + "/.git/skill-copies")) ?? [] }
      let done = [.committed, .deleting].contains(step)
      for round in 0..<(done ? 1 : 3) {
        t.eq(try run(step.rawValue), SIGKILL, "\(step)")
        t.eq(copies().count, 1, "\(step), round \(round)")
        t.eq(try run("recover"), 0)
        t.eq(present(tree + copy + "/output/result.txt"), !done, "\(step)")
        if !done { t.eq(text(tree + copy + "/SKILL.md"), skillMarkdown("demo", "Edited here")) }
        // Stopped before the record was written, or halfway through the copy.
        if !done, round < 2, let name = copies().first {
          let state = support.appendingPathComponent("project-skills.json")
          var values = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as! [String: Any]
          values["saved"] = [Any]()
          try JSONSerialization.data(withJSONObject: values).write(to: state)
          if round == 1 {
            let part = repo + "/.git/skill-copies/.saving-" + name
            try FileManager.default.moveItem(atPath: repo + "/.git/skill-copies/" + name, toPath: part)
            try FileManager.default.removeItem(atPath: part + "/output/result.txt")
          }
        }
      }
      if !done { _ = try run("finished") }
      Git.configureRemovalRecovery(beside: support.appendingPathComponent("test-state"))
      defer { Git.configureRemovalRecovery(beside: FileManager.default.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
      _ = Git.recoverWorktreeRemovals()
      t.expect(!present(tree), "\(step)")
      let row = try store.refresh(projects: [project], threads: [thread])[project.id]?.first { $0.source == nil }
      let saved = row?.issues.filter(\.output) ?? []
      t.eq(saved.count, 1, "\(step)")
      t.eq(saved.first.flatMap { text($0.path + "/output/result.txt") }, "result")
      t.eq(copies().count, 1, "\(step)")
    }
  }
}

/// A project with one skill and the helper from the removal tests. `below` puts the project in a
/// folder of the repository.
private func withInterrupted(below: Bool = false, _ body: (_ repo: String, _ tree: String, _ skill: String, _ run: (String) throws -> Int32,
  _ refresh: () throws -> SkillRow?, _ launch: () throws -> String?) throws -> Void) throws {
  try withRemoval { repo, tree, _ in
    let support = URL(fileURLWithPath: repo + "/.git"), sub = below ? "/pkg" : ""
    if below {
      for dir in [repo, tree] { try skillWrite(URL(fileURLWithPath: dir + "/pkg/file"), "x") }
      for dir in [repo, tree] {
        try git(URL(fileURLWithPath: dir), "add", "pkg")
        try git(URL(fileURLWithPath: dir), "commit", "-qm", "pkg")
      }
    }
    let store = SkillStore(directory: support)
    let project = Project(name: "Main", path: repo + sub)
    var thread = ThreadInfo(projectID: project.id, agent: "test", cwd: tree + sub, isWorktree: true)
    thread.worktreePath = tree + sub
    try store.prepare()
    try skillWrite(support.appendingPathComponent("name.md"), skillMarkdown("demo"))
    try store.add(SkillImport(url: support.appendingPathComponent("name.md")), to: project.id)
    // A personal skill in main is linked into the worktree, and that must wait as well.
    try skillWrite(support.appendingPathComponent("info/exclude"), ".claude/\n")
    try skillWrite(URL(fileURLWithPath: repo + "/.claude/skills/mine/SKILL.md"), skillMarkdown("mine"))
    func refresh() throws -> SkillRow? {
      try store.refresh(projects: [project], threads: [thread])[project.id]?.first { $0.source == nil }
    }
    _ = try refresh()
    guard present(tree + sub + copy + "/SKILL.md") else { throw GitError("The skill wasn't placed.") }
    let nonce = UUID().uuidString
    write(repo + "/.git", "removal-test", nonce)
    Git.configureRemovalRecovery(beside: support.appendingPathComponent("test-state"))
    defer { Git.configureRemovalRecovery(beside: FileManager.default.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
    try body(repo, tree, tree + sub + copy, { action in
      let p = Process()
      p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      p.arguments = ["--removal-worker", repo, nonce, action]
      p.standardOutput = FileHandle.nullDevice
      try p.run()
      p.waitUntilExit()
      return p.terminationStatus
    }, refresh, {
      try store.beforeLaunch(thread, project: project)
      return store.warning(for: project.id)
    })
  }
}

/// A recreate or a removal was cut off, and a refresh or a chat gets there before recovery does.
func skillInterruptedCheckoutTests(_ t: T) throws {
  for below in [false, true] {
    try withInterrupted(below: below) { repo, tree, skill, run, refresh, launch in
      let note = below ? "in a folder" : "at the root"
      write(tree, "readme", "edited")
      t.expect(Git.removeWorktreeKeepingThreads(path: tree).isOK, note)
      _ = try refresh()
      t.eq(try run("recreate-added"), SIGKILL, note)
      t.expect(Git.removalPending(tree) && present(tree), note)
      _ = try refresh()
      t.eq(try launch(), nil as String?, note)
      t.expect(!present(skill) && !present(tree + "/.claude"), note + ": filled a checkout that isn't finished")
      let notices = Git.recoverWorktreeRemovals()
      t.expect(notices.count == 1 && notices[0].contains("are back"), "\(note): \(notices)")
      t.eq(try FileManager.default.contentsOfDirectory(atPath: repo + ".worktrees"), ["topic"], note)
      t.eq(text(tree + "/readme"), "edited", note)
      t.eq(try refresh()?.issues.map(\.message), [], note)
      t.expect(present(skill + "/SKILL.md"), note + ": the skill didn't come after recovery")
    }
  }
  // The branch moved while the checkout was parked, so recovery gave up the path. It can still
  // come back, and then its copy has to be known.
  try withInterrupted { repo, tree, skill, run, refresh, _ in
    t.eq(try run("moved"), SIGKILL)
    let old = rev(repo, ["rev-parse", "topic"])
    try git(URL(fileURLWithPath: repo), "commit", "--allow-empty", "-qm", "later")
    try git(URL(fileURLWithPath: repo), "update-ref", "refs/heads/topic", "HEAD")
    _ = Git.recoverWorktreeRemovals()
    t.expect(!present(tree) && !Git.removalPending(tree))
    for _ in 0..<2 { _ = try refresh() }
    try git(URL(fileURLWithPath: repo), "update-ref", "refs/heads/topic", old)
    _ = Git.recoverWorktreeRemovals()
    t.expect(present(skill + "/SKILL.md"), "the checkout didn't come back")
    t.eq(try refresh()?.issues.map(\.message), [])
    t.eq(rev(tree, ["status", "--porcelain"]), "")
    // Once it is removed for good, nothing is kept for it.
    t.expect(Git.removeWorktreeKeepingThreads(path: tree).isOK)
    _ = try refresh()
    let state = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: repo + "/.git/project-skills.json"))) as! [String: Any]
    t.eq((state["copies"] as! [[String: Any]]).filter { $0["path"] as? String == tree }.count, 0)
  }
}

/// Refreshes from the window and the session host run while a checkout goes away, and so do
/// confirmed changes. In odd rounds Git shows the copy, so a refresh tries to withdraw it.
func skillRemovalRaceTests(_ t: T) throws {
  for round in 0..<6 {
    try withSkill("race") { r in
      if round % 2 == 1 {
        let tree = URL(fileURLWithPath: r.tree)
        try skillWrite(tree.appendingPathComponent(".gitignore"), "!.agents/**\n!.claude/**\n")
        try git(tree, "add", ".gitignore")
        try git(tree, "commit", "-qm", "show skills")
      }
      try r.output("output/result.txt", "round \(round)")
      let stop = DispatchSemaphore(value: 0)
      /// Peeks, so every lane sees it.
      @Sendable func stopped() -> Bool {
        guard stop.wait(timeout: .now()) == .success else { return false }
        stop.signal()
        return true
      }
      let group = DispatchGroup()
      // Separate stores, as in two processes: the locks are files, not objects.
      for lane in 0..<2 {
        let store = SkillStore(directory: r.f.store.directory)
        DispatchQueue.global().async(group: group) {
          var turn = 0
          while !stopped() {
            turn += 1
            if lane == 0 { try? skillWrite(r.f.original, skillMarkdown("demo", "Update \(turn)")) }
            _ = try? store.refresh(projects: [r.f.project, r.f.second], threads: [r.thread])
          }
        }
      }
      let work = SkillWork(), changes = SkillStore(directory: r.f.store.directory)
      @Sendable func change() {
        guard !stopped() else { return }
        work.change {
          if let row = try? changes.refresh(projects: [r.f.project], threads: [], complete: false)[r.f.project.id]?.first(where: { $0.scope != nil }),
            var scope = row.scope {
            scope.set(r.f.second.id, !scope.enabled(r.f.second.id))
            try? changes.choose(row, scope: scope)
          }
          change()
        }
      }
      change()
      let deadline = Date().addingTimeInterval(60)
      var outcome = r.remove()
      while !outcome.isOK, Date() < deadline {
        // Withdrawn by a refresh, or still where it was. Never neither.
        let here = text(r.tree + copy + "/output/result.txt") == "round \(round)"
        t.expect(try here || r.saved().contains { text($0.path + "/output/result.txt") == "round \(round)" }, message(outcome))
        outcome = r.remove()
      }
      stop.signal()
      t.expect(group.wait(timeout: .now() + 60) == .success, "deadlock")
      t.expect(work.finishChanges(within: 30), "a confirmed change never finished")
      t.expect(outcome.isOK, message(outcome))
      t.expect(!present(r.tree))
      t.expect(try r.saved().contains { text($0.path + "/output/result.txt") == "round \(round)" }, "round \(round)")
    }
  }
}

/// Saved output goes back only to the worktree it came from, brought back by Recreate.
func skillRemovalReturnTests(_ t: T) throws {
  func fresh(_ r: Removal) throws -> Git.NewWorktree {
    try git(r.f.repo, "branch", "-D", "topic")
    let made = try Git.addWorktree(from: r.f.repo.path, newBranch: "topic", root: "sibling").get()
    t.eq(made.path, r.tree)
    return made
  }
  let deletes: [(Removal) throws -> Void] = [
    { _ = try Git.removeWorktreeKeepingBranch(path: $0.tree).get() },
    // Archived first, then deleted, or its path simply used again.
    { _ = try $0.remove().get(); Git.forgetRemovedWorktree(repo: $0.f.repo.path, path: $0.tree) },
    { _ = try $0.remove().get() },
  ]
  for delete in deletes {
    try withSkill("next-chat") { r in
      try r.output()
      try delete(r)
      var made = try fresh(r)
      for _ in 0..<2 {
        t.eq(try r.saved().compactMap { text($0.path + "/output/result.txt") }, ["result"])
        t.expect(!present(r.tree + copy + "/output"))
        let outcome = Git.discardUnusedWorktree(made)
        t.expect(outcome.isOK, message(outcome))
        made = try Git.addWorktree(from: r.f.repo.path, newBranch: "topic", root: "sibling").get()
      }
      // The new chat's own output does return, and only that.
      _ = try r.refresh()
      try r.output("output/new.txt", "new")
      _ = try r.remove().get()
      try r.recreate()
      _ = try r.refresh()
      t.eq(text(r.tree + copy + "/output/new.txt"), "new")
      t.expect(!present(r.tree + copy + "/output/result.txt"))
      t.eq(try r.saved().compactMap { text($0.path + "/output/result.txt") }, ["result"])
    }
  }
  // Files saved when the skill was turned off belong to that chat too.
  try withSkill("turned-off") { r in
    try r.output()
    try r.f.store.choose(r.refresh(), scope: SkillScope())
    _ = try r.refresh()
    _ = try Git.removeWorktreeKeepingBranch(path: r.tree).get()
    _ = try fresh(r)
    try r.f.store.choose(r.refresh(), scope: SkillScope(projects: [r.f.project.id]))
    t.eq(try r.saved().count, 1)
    t.expect(!present(r.tree + copy + "/output"))
  }
  // Interrupted after saving: the files never left, so the saved copy isn't an older version.
  try withRemoval { repo, tree, _ in
    let support = URL(fileURLWithPath: repo + "/.git"), store = SkillStore(directory: URL(fileURLWithPath: repo + "/.git"))
    let project = Project(name: "Main", path: repo)
    let thread = ThreadInfo(projectID: project.id, agent: "test", cwd: tree, isWorktree: true)
    func issues() throws -> [SkillIssue] {
      try store.refresh(projects: [project], threads: [thread])[project.id]?.first { $0.source == nil }?.issues ?? []
    }
    try store.prepare()
    let file = support.appendingPathComponent("name.md")
    try skillWrite(file, skillMarkdown("demo"))
    try store.add(SkillImport(url: file), to: project.id)
    _ = try issues()
    let output = URL(fileURLWithPath: tree + copy + "/output/result.txt")
    try skillWrite(output, "v1")
    try interruptRemoval(repo, .skills)
    Git.configureRemovalRecovery(beside: support.appendingPathComponent("test-state"))
    defer { Git.configureRemovalRecovery(beside: FileManager.default.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
    _ = Git.recoverWorktreeRemovals()
    t.eq(try issues().count, 0)
    t.eq(try FileManager.default.contentsOfDirectory(atPath: repo + "/.git/skill-copies").filter { $0.hasPrefix("walrus-skill") }, [])
    try skillWrite(output, "v2")
    _ = try Git.removeWorktreeKeepingThreads(path: tree).get()
    _ = try Git.recreateWorktree(repo: repo, path: tree, branch: "topic").get()
    t.eq(try issues().count, 0)
    t.eq(text(output.path), "v2")
  }
}

/// One damaged entry must hide nothing else, and a list that can't be read can't record more.
func skillRemovalSavedListTests(_ t: T) throws {
  for damage in ["entry", "list"] {
    try withSkill("list") { r in
      let other = try Git.addWorktree(from: r.f.repo.path, newBranch: "other", root: "sibling").get().path
      let thread = ThreadInfo(projectID: r.f.project.id, agent: "test", cwd: other, isWorktree: true)
      _ = try r.f.refresh([r.thread, thread])
      try skillWrite(URL(fileURLWithPath: other + copy + "/output/first.txt"), "first")
      _ = try Git.removeWorktreeKeepingBranch(path: other).get()
      let file = r.f.store.directory.appendingPathComponent("project-skills.json")
      var state = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
      let entries = state["saved"] as! [Any]
      t.eq(entries.count, 1)
      let strange: [String: Any] = ["name": "demo", "future": 7]
      state["saved"] = damage == "entry" ? [strange] + entries : ["entries": entries] as Any
      try JSONSerialization.data(withJSONObject: state).write(to: file)
      try r.output()
      let outcome = r.remove()
      if damage == "entry" {
        t.expect(outcome.isOK, message(outcome))
        t.eq(Set(try r.saved().flatMap { [text($0.path + "/output/first.txt"), text($0.path + "/output/result.txt")] }.compactMap { $0 }), ["first", "result"])
        let after = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        t.expect((after["saved"] as! [[String: Any]]).contains { $0["future"] as? Int == 7 })
      } else {
        t.expect(!outcome.isOK && text(r.tree + copy + "/output/result.txt") == "result", message(outcome))
        t.expect(!Git.removalPending(r.tree))
      }
    }
  }
}
