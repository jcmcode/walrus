import Foundation
import WalrusCore

private func rejects(_ t: T, _ body: () throws -> Void, line: UInt = #line) {
  do { try body(); t.fail("accepted invalid input", line: line) }
  catch { t.expect(true) }
}

func skillWrite(_ url: URL, _ text: String, mode: mode_t = 0o644) throws {
  try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
  try Data(text.utf8).write(to: url, options: .atomic)
  chmod(url.path, mode)
}

func skillMarkdown(_ name: String, _ body: String = "Test", summary: String = "Use for a test.") -> String {
  "---\nname: \(name)\ndescription: \(summary)\n---\n\(body)"
}

func skillZip(_ base: URL, _ entries: String..., output: URL? = nil) throws -> URL {
  let url = (output ?? base).appendingPathComponent("\(UUID()).zip")
  let result = Shell.run(["/usr/bin/zip", "-qyr", url.path] + entries, cwd: base.path)
  guard result.ok else { throw SkillProblem("zip failed") }
  return url
}

func skillImportTests(_ t: T) throws {
  try withDirectory("import") { base in
    let fm = FileManager.default
    let plain = base.appendingPathComponent("Guide.md")
    let folder = base.appendingPathComponent("two-words")
    let file = folder.appendingPathComponent("SKILL.md")
    let script = folder.appendingPathComponent("scripts/tool")
    try skillWrite(plain, "Do this.")
    let draft = try SkillImport(url: plain)
    t.expect(draft.incomplete)
    let completed = try draft.completed(name: "demo", summary: "A: quoted \"phrase\"")
    t.eq(completed.summary, "A: quoted \"phrase\"")
    t.eq(completed.name, "demo")
    for name in ["UP", "a--b", "a_b", "-a", "b-", "a/b", String(repeating: "x", count: 65), ""] {
      rejects(t) { _ = try draft.completed(name: name, summary: "x") }
    }
    t.eq(try draft.completed(name: String(repeating: "x", count: 64), summary: String(repeating: "y", count: 1024)).files.count, 1)
    rejects(t) { _ = try draft.completed(name: "demo", summary: String(repeating: "z", count: 1025)) }
    try skillWrite(plain, "---\nname: single\nlicense: MIT\n---\nBody")
    t.eq(try SkillImport(url: plain).completed(name: "", summary: "One").name, "single")
    try skillWrite(script, "#!/bin/sh\nexit 1", mode: 0o755)
    rejects(t) { _ = try SkillImport(url: script) }
    rejects(t) { _ = try SkillImport(url: folder) }
    try skillWrite(file, skillMarkdown("wrong"))
    t.eq(try SkillImport(url: folder).name, "wrong")
    for text in ["missing header", skillMarkdown("two-words", summary: "   "),
      "---\nname: wrong\nname: two-words\ndescription: test\n---\n", skillMarkdown("two-words", summary: "[bad]")] {
      try skillWrite(file, text)
      rejects(t) { _ = try SkillImport(url: folder) }
    }
    try skillWrite(file, skillMarkdown("two-words", String(repeating: "test text\n", count: 100),
      summary: ">-\n  Folded\n  description"))
    for path in [".git/config", ".DS_Store", "__MACOSX/extra"] {
      try skillWrite(folder.appendingPathComponent(path), "omit")
    }
    for url in [folder, try skillZip(folder, "SKILL.md", "scripts", output: base), try skillZip(base, "two-words")] {
      let skill = try SkillImport(url: url)
      t.eq(skill.summary, "Folded description")
      t.eq(skill.files.count, 2)
      t.expect(skill.files.contains { $0.path == "scripts/tool" && $0.executable && $0.script })
    }
    rejects(t) { _ = try SkillImport(url: skillZip(base, "two-words", "Guide.md")) }
    let link = folder.appendingPathComponent("link")
    try fm.createSymbolicLink(at: link, withDestinationURL: plain)
    rejects(t) { _ = try SkillImport(url: folder) }
    rejects(t) { _ = try SkillImport(url: skillZip(base, "two-words")) }
    try fm.removeItem(at: link)
    t.eq(mkfifo(link.path, 0o600), 0)
    rejects(t) { _ = try SkillImport(url: folder) }
    try fm.removeItem(at: link)
    try skillWrite(folder.appendingPathComponent("safe"), "data")
    let archive = try skillZip(folder, "SKILL.md", "safe")
    let original = try Data(contentsOf: archive)
    for unsafe in ["../x", "/bad", "C:/x", "..\\x"] {
      var bytes = original
      while let r = bytes.range(of: Data("safe".utf8)) { bytes.replaceSubrange(r, with: unsafe.utf8) }
      try bytes.write(to: archive)
      rejects(t) { _ = try SkillImport(url: archive) }
    }
    for value in [Data(original.dropLast()), Data([80, 75, 5, 6])] {
      try value.write(to: archive)
      rejects(t) { _ = try SkillImport(url: archive) }
    }
    try skillWrite(folder.appendingPathComponent("safe"), String(repeating: "a", count: 4000000))
    rejects(t) { _ = try SkillImport(url: skillZip(folder, "SKILL.md", "safe")) }
    let handle = try FileHandle(forWritingTo: plain)
    try handle.truncate(atOffset: 33 * 1024 * 1024)
    try handle.close()
    rejects(t) { _ = try SkillImport(url: plain) }
    var excessive = original
    let end = excessive.count - 22
    for index in [end + 9, end + 11] { excessive[index] = 10 }
    try excessive.write(to: archive)
    rejects(t) { _ = try SkillImport(url: archive) }
  }
}

func present(_ path: String) -> Bool { access(path, F_OK) == 0 }

/// A chat in `path`: a worktree chat when that isn't the project's own folder.
func skillChat(_ project: Project, _ path: String, archived: Bool = false) -> ThreadInfo {
  var thread = ThreadInfo(projectID: project.id, agent: "test", cwd: path, isWorktree: project.path != path)
  thread.archived = archived
  return thread
}

struct SkillFixture {
  let base: URL
  let repo: URL
  let other: URL
  let project: Project
  let second: Project
  let store: SkillStore
  let fm = FileManager.default
  var original: URL { store.library.appendingPathComponent("demo/SKILL.md") }
  var exclude: URL { repo.appendingPathComponent(".git/info/exclude") }
  var copy: URL { repo.appendingPathComponent(".agents/skills/demo") }
  var link: URL { repo.appendingPathComponent(".claude/skills/demo") }
  var settings: URL { store.directory.appendingPathComponent("project-skills.json") }
  /// Whether anything, even a broken link, is at `path` below `dir`.
  func has(_ dir: URL, _ path: String) -> Bool { (try? fm.attributesOfItem(atPath: dir.path + "/" + path)) != nil }

  init(_ base: URL) throws {
    self.base = base
    repo = base.appendingPathComponent("main")
    other = base.appendingPathComponent("other")
    store = SkillStore(directory: base.appendingPathComponent("support"))
    project = Project(name: "Main", path: repo.path)
    second = Project(name: "Other", path: other.path)
    for dir in [repo, other] {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      try git(dir, "init", "-q")
      try git(dir, "commit", "--allow-empty", "-qm", "initial")
    }
    try store.prepare()
  }

  func add() throws {
    let file = base.appendingPathComponent("name.md")
    try skillWrite(file, skillMarkdown("demo"))
    try store.add(SkillImport(url: file), to: project.id)
  }

  func refresh(_ threads: [ThreadInfo] = []) throws -> SkillRow {
    let rows = try store.refresh(projects: [project, second], threads: threads)
    guard let row = rows[project.id]?.first(where: { $0.source == nil }) else { throw SkillProblem("No row") }
    return row
  }

  func clean(_ t: T, _ url: URL) {
    let r = Shell.run(["git", "status", "--porcelain", "--untracked-files=all"], cwd: url.path)
    t.expect(r.ok && r.stdout.isEmpty, r.stdout + r.stderr)
    t.expect(!Git.isDirty(url.path))
  }
}

/// A fixture in its own folder with the `demo` skill added to the main project, and with
/// `placed` its copy already there.
func withAddedSkill(_ label: String, placed: Bool = false, _ body: (SkillFixture, URL) throws -> Void) throws {
  try withDirectory(label) { base in
    let fixture = try SkillFixture(base)
    try fixture.add()
    if placed { _ = try fixture.refresh() }
    try body(fixture, base)
  }
}

func skillSyncTests(_ t: T) throws {
  try withDirectory("sync") { base in
    let f = try SkillFixture(base)
    let original = Data([0x23, 0x80, 10]) + Data("user line".utf8)
    try original.write(to: f.exclude)
    try f.add()
    rejects(t) { try f.add() }
    let wt = base.appendingPathComponent("tree")
    try git(f.repo, "worktree", "add", "-qb", "test", wt.path)
    let thread = ThreadInfo(projectID: f.project.id, agent: "codex", title: "Tree", cwd: wt.path, isWorktree: true)
    let row = try f.refresh([thread])
    t.expect(row.issues.isEmpty, row.issues.map(\.message).joined())
    t.eq(row.scope?.enabled(f.project.id), true)
    t.eq(row.scope?.enabled(f.second.id), false)
    t.expect(!f.fm.fileExists(atPath: f.other.appendingPathComponent(".agents").path))
    for dir in [f.repo, wt] {
      f.clean(t, dir)
      t.eq(try f.fm.destinationOfSymbolicLink(atPath: dir.appendingPathComponent(".claude/skills/demo").path), "../../.agents/skills/demo")
      t.eq(try Data(contentsOf: dir.appendingPathComponent(".agents/skills/demo/SKILL.md")), Data(skillMarkdown("demo").utf8))
      t.eq(f.store.verifiedPaths(in: dir.path).count, 2)
    }
    try git(f.repo, "add", "-A")
    f.clean(t, f.repo)
    let setup = WorktreeSetup(copy: [".agents", ".claude", ".agents/skills/demo"])
    let setupDir = base.appendingPathComponent("setup")
    try f.fm.createDirectory(at: setupDir, withIntermediateDirectories: false)
    let report = setup.apply(from: f.repo.path, to: setupDir.path, excluding: f.store.verifiedPaths(in: f.repo.path))
    t.expect(report.copied.isEmpty)
    t.expect(!f.fm.fileExists(atPath: setupDir.appendingPathComponent(".agents/skills/demo").path))
    let sub = try Git.createSubagentWorktree(parentCWD: f.repo.path, branch: "child", root: "sibling", changes: .all).get()
    t.expect(!sub.changesCarried)
    let child = ThreadInfo(projectID: f.project.id, agent: "codex", title: "Child", cwd: sub.cwd, isWorktree: true)
    try f.store.beforeLaunch(child, project: f.project)
    t.eq(f.store.verifiedPaths(in: sub.cwd).count, 2)
    try skillWrite(f.original, skillMarkdown("demo", "updated"))
    let changed = try f.refresh()
    t.expect(changed.issues.isEmpty, changed.issues.map(\.message).joined())
    let copy = f.copy.appendingPathComponent("SKILL.md")
    t.eq(try Data(contentsOf: copy), Data(skillMarkdown("demo", "updated").utf8))
    rejects(t) { try f.store.choose(row, scope: nil) }
    try skillWrite(copy, skillMarkdown("demo", "local"))
    var edited = try f.refresh()
    t.eq(f.store.verifiedPaths(in: f.repo.path), [])
    guard let issue = edited.issues.first else { t.fail("missing edited copy"); return }
    try f.store.resolve(issue, row: edited, keep: true)
    t.eq(try Data(contentsOf: f.original), Data(skillMarkdown("demo", "local").utf8))
    try skillWrite(copy, skillMarkdown("demo", "other"))
    edited = try f.refresh()
    guard let discard = edited.issues.first else { t.fail("missing discard"); return }
    try skillWrite(copy, skillMarkdown("demo", "racing"))
    rejects(t) { try f.store.resolve(discard, row: edited, keep: false) }
    edited = try f.refresh()
    if let current = edited.issues.first { try f.store.resolve(current, row: edited, keep: false) }
    let final = try f.refresh()
    t.eq(try Data(contentsOf: copy), try Data(contentsOf: f.original))
    try f.store.choose(final, scope: SkillScope())
    _ = try f.refresh()
    t.eq(try Data(contentsOf: f.exclude), original)
    t.expect(!f.fm.fileExists(atPath: f.copy.path))
    t.expect((try? f.fm.destinationOfSymbolicLink(atPath: f.link.path)) == nil)
    for dir in [f.repo, wt, URL(fileURLWithPath: sub.cwd)] { f.clean(t, dir) }
  }
}
