import Foundation
import WalrusCore

private let copyPath = ".agents/skills/demo"
private let linkPath = ".claude/skills/demo"
private typealias JSON = [String: Any]

private func chat(_ project: Project, _ path: String) -> ThreadInfo {
  ThreadInfo(projectID: project.id, agent: "test", cwd: path, isWorktree: project.path != path)
}

/// Every file and link below the skill folders with its identity, so a folder that was taken
/// away and put back counts as changed too.
private func contents(_ dir: URL) -> [String: String] {
  var found = [String: String]()
  for provider in [".agents", ".claude"] {
    let root = dir.path + "/" + provider
    for path in [""] + ((try? FileManager.default.subpathsOfDirectory(atPath: root)) ?? []).map({ "/" + $0 }) {
      var info = stat()
      guard lstat(root + path, &info) == 0 else { continue }
      let link = (try? FileManager.default.destinationOfSymbolicLink(atPath: root + path)) ?? ""
      let body = info.st_mode & S_IFMT == S_IFREG ? (try? String(contentsOfFile: root + path, encoding: .utf8)) ?? "?" : link
      found[provider + path] = "\(info.st_ino) \(info.st_mode) \(body)"
    }
  }
  return found
}

private extension SkillFixture {
  var settings: URL { store.directory.appendingPathComponent("project-skills.json") }
  func has(_ dir: URL, _ path: String) -> Bool { (try? fm.attributesOfItem(atPath: dir.path + "/" + path)) != nil }
  func rules(_ dir: URL) -> String { (try? String(contentsOf: dir.appendingPathComponent(".git/info/exclude"), encoding: .utf8)) ?? "" }

  /// A skill made by hand, with the link Claude needs and something no library has.
  func handmade(_ dir: URL, _ body: String = "Test", extra: Bool = true) throws {
    try skillWrite(dir.appendingPathComponent(copyPath + "/SKILL.md"), skillMarkdown("demo", body))
    if extra { try skillWrite(dir.appendingPathComponent(copyPath + "/notes.txt"), "my notes") }
    try fm.createDirectory(at: dir.appendingPathComponent(".claude/skills"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(atPath: dir.path + "/" + linkPath, withDestinationPath: "../../.agents/skills/demo")
  }

  func row(_ projects: [Project], _ id: UUID) throws -> SkillRow {
    guard let row = try store.refresh(projects: projects, threads: [])[id]?.first(where: { $0.source == nil }) else {
      throw SkillProblem("No row")
    }
    return row
  }

  func editState(_ body: (inout JSON) -> Void) throws {
    var state = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as! JSON
    body(&state)
    try JSONSerialization.data(withJSONObject: state).write(to: settings)
  }
}

/// A folder with the same contents as a library skill is still the user's. On in another
/// project, off here.
func skillForeignTests(_ t: T) throws {
  for kind in ["untracked", "ignored", "plain", "older"] {
    for action in ["refresh", "launch", "off", "remove"] {
      try withDirectory("foreign") { base in
        let f = try SkillFixture(base)
        let label = kind + " " + action
        try f.add()
        let there = kind == "plain" ? base.appendingPathComponent("plain") : f.other
        let project = Project(name: "There", path: there.path)
        let projects = [f.project, project]
        try f.handmade(there)
        if kind == "ignored" { try skillWrite(there.appendingPathComponent(".gitignore"), ".agents/\n.claude/\n") }
        if kind == "older" {
          _ = try f.store.refresh(projects: [f.project], threads: [], complete: false)
          try skillWrite(f.original, skillMarkdown("demo", "Newer"))
        }
        let before = contents(there)
        switch action {
        case "refresh": _ = try f.row(projects, f.project.id)
        case "launch": try f.store.beforeLaunch(chat(project, there.path), project: project)
        default:
          let row = try f.row(projects, f.project.id)
          try f.store.choose(row, scope: action == "off" ? SkillScope() : nil)
        }
        for _ in 0..<2 {
          let rows = try f.store.refresh(projects: projects, threads: [])
          t.eq(contents(there), before, line: #line)
          t.expect(rows[project.id]?.contains { $0.source == "Project · .agents" } == true, label)
          t.expect(rows.values.flatMap { $0 }.flatMap(\.issues).allSatisfy { !$0.output }, label)
        }
        t.eq(f.store.verifiedPaths(in: there.path), [])
        t.expect(!f.rules(there).contains("Walrus"), label)
        t.eq(f.has(f.repo, copyPath), ["refresh", "launch"].contains(action), line: #line)
      }
    }
  }
}

/// Added to Walrus from the project that already had it, or switched on over it.
func skillOwnFolderTests(_ t: T) throws {
  for (git, removes) in [(true, false), (true, true), (false, false), (false, true)] {
    try withDirectory("own") { base in
      let f = try SkillFixture(base)
      let dir = git ? f.repo : base.appendingPathComponent("plain")
      let project = git ? f.project : Project(name: "Plain", path: dir.path)
      try f.handmade(dir, extra: false)
      let before = contents(dir)
      try f.store.add(SkillImport(url: dir.appendingPathComponent(copyPath)), to: project.id)
      for _ in 0..<2 {
        let row = try f.row([project], project.id)
        t.expect(row.issues.contains { $0.message.contains("An existing skill takes precedence.") }, "\(row.issues.map(\.message))")
        t.eq(contents(dir), before)
        try f.store.beforeLaunch(chat(project, dir.path), project: project)
        t.eq(contents(dir), before)
      }
      if git {
        t.expect(Shell.run(["git", "status", "--porcelain", "-uall"], cwd: dir.path).stdout.contains(copyPath), "Git hides the user's skill")
      }
      t.eq(f.store.verifiedPlacedFiles(in: dir.path), [])
      try f.store.choose(f.row([project], project.id), scope: removes ? nil : SkillScope())
      _ = try f.store.refresh(projects: [project], threads: [])
      _ = try f.store.refresh(projects: [], threads: [])
      t.eq(contents(dir), before)
      t.expect(!f.rules(dir).contains("Walrus"))
      if removes { return }
      // Once theirs is gone the skill is placed as usual, and that copy is Walrus's.
      try f.fm.removeItem(at: dir.appendingPathComponent(".agents"))
      try f.fm.removeItem(at: dir.appendingPathComponent(".claude"))
      try f.store.choose(f.row([project], project.id), scope: SkillScope(projects: [project.id]))
      t.expect(try f.row([project], project.id).issues.isEmpty)
      t.eq(f.store.verifiedPaths(in: dir.path).count, 2)
      try f.store.choose(f.row([project], project.id), scope: SkillScope())
      _ = try f.store.refresh(projects: [project], threads: [])
      t.expect(!f.has(dir, copyPath) && !f.has(dir, linkPath))
    }
  }
}

/// Walrus's rules can hide a skill the user makes in another worktree. Taking that worktree
/// away keeps it, and a snapshot of all changes carries it.
func skillOwnRemovalTests(_ t: T) throws {
  func fixture(_ body: (SkillFixture, URL, [Project]) throws -> Void) throws {
    try withDirectory("own-tree") { base in
      let f = try SkillFixture(base)
      try f.add()
      let tree = base.appendingPathComponent("ext")
      try git(f.repo, "worktree", "add", "-qb", "ext", tree.path)
      let projects = [f.project, Project(name: "Ext", path: tree.path)]
      _ = try f.store.refresh(projects: projects, threads: [])
      Git.configureRemovalRecovery(beside: f.store.directory.appendingPathComponent("state.json"))
      defer { Git.configureRemovalRecovery(beside: f.fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
      try body(f, tree, projects)
    }
  }
  try fixture { f, tree, projects in
    try f.handmade(tree, extra: false)
    t.expect(f.rules(f.repo).contains(copyPath), "the rule should hide it")
    t.eq(f.store.verifiedPlacedFiles(in: tree.path), [])
    let wt = Git.worktrees(f.repo.path).first { $0.path == Git.canonicalPath(tree.path) }
    t.expect(wt != nil)
    t.expect(try Git.previewWorktreeRemoval(tree.path).get()?.contains("demo") == true)
    t.expect(Git.removeWorktreeKeepingThreads(path: tree.path).isOK)
    let saved = try f.row([f.project], f.project.id).issues.filter(\.output)
    t.eq(saved.compactMap { try? String(contentsOfFile: $0.path + "/SKILL.md", encoding: .utf8) }, [skillMarkdown("demo")])
  }
  // The same folder found by a refresh pauses the name instead of deleting it.
  try fixture { f, tree, projects in
    try f.handmade(tree)
    let before = contents(tree)
    let row = try f.row(projects, f.project.id)
    t.expect(row.issues.contains { $0.path == Git.canonicalPath(tree.path) && $0.message.contains("precedence") })
    t.eq(contents(tree), before)
    t.expect(!f.rules(f.repo).contains("Walrus"))
    let made = try Git.createSubagentWorktree(parentCWD: tree.path, branch: "child", root: "sibling", changes: .all, skills: f.store).get()
    t.expect(f.has(URL(fileURLWithPath: made.cwd), copyPath + "/notes.txt"), "the user's skill was left out")
  }
}

/// A Walrus folder the user moved or renamed by hand isn't at a place Walrus put it.
func skillHandMovedTests(_ t: T) throws {
  for kind in ["moved", "renamed", "copied"] {
    try withDirectory("hand") { base in
      let f = try SkillFixture(base)
      try f.add()
      _ = try f.row([f.project], f.project.id)
      let there = kind == "renamed" ? f.repo : f.other, name = kind == "renamed" ? "mine" : "demo"
      let target = there.appendingPathComponent(".agents/skills/" + name)
      try f.fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      if kind == "copied" { try f.fm.copyItem(at: f.copy, to: target) } else { try f.fm.moveItem(at: f.copy, to: target) }
      if kind == "renamed" {
        try skillWrite(target.appendingPathComponent("SKILL.md"), skillMarkdown("mine", "Rewritten"))
        try skillWrite(target.appendingPathComponent("more.md"), "more")
      }
      let made = try Git.createSubagentWorktree(parentCWD: there.path, branch: "child", root: "sibling", changes: .all, skills: f.store).get()
      let carried = URL(fileURLWithPath: made.cwd).appendingPathComponent(".agents/skills/" + name)
      t.eq(try? f.fm.contentsOfDirectory(atPath: carried.path).sorted(), kind == "renamed" ? ["SKILL.md", "more.md"] : ["SKILL.md"])
      _ = try f.refresh()
      t.expect(f.has(there, ".agents/skills/" + name + "/SKILL.md"), kind)
      try f.store.choose(f.refresh(), scope: SkillScope())
      _ = try f.refresh()
      t.expect(f.has(there, ".agents/skills/" + name + "/SKILL.md"), kind)
    }
  }
}

/// What Walrus did place comes back under its control when the records are lost.
func skillReclaimTests(_ t: T) throws {
  for kind in ["missing", "damaged", "older", "restored"] {
    try withDirectory("reclaim") { base in
      let f = try SkillFixture(base)
      try f.add()
      let plain = base.appendingPathComponent("plain")
      try f.fm.createDirectory(at: plain, withIntermediateDirectories: false)
      let projects = [f.project, Project(name: "Plain", path: plain.path)]
      let on = SkillScope(projects: Set(projects.map(\.id)))
      let old = try Data(contentsOf: f.settings)
      try f.store.choose(f.row(projects, f.project.id), scope: on)
      let tree = URL(fileURLWithPath: try Git.addWorktree(from: f.repo.path, newBranch: "topic", root: "sibling").get().path)
      _ = try f.row(projects, f.project.id)
      let dirs = [f.repo, tree, plain]
      for dir in dirs { t.eq(f.store.verifiedPaths(in: dir.path).count, 2) }
      try skillWrite(f.copy.appendingPathComponent("output/story.txt"), "my output")
      switch kind {
      case "missing": try f.fm.removeItem(at: f.settings)
      case "damaged":
        try skillWrite(f.settings, "{")
        _ = try? f.row(projects, f.project.id)
      case "older": try old.write(to: f.settings)
      default:
        // Time Machine brings back the same files under new identities.
        for dir in dirs {
          let backup = base.appendingPathComponent(UUID().uuidString)
          try f.fm.moveItem(at: dir.appendingPathComponent(".agents"), to: backup)
          try f.fm.copyItem(at: backup, to: dir.appendingPathComponent(".agents"))
        }
      }
      try f.store.choose(f.row(projects, f.project.id), scope: on)
      let row = try f.row(projects, f.project.id)
      t.eq(row.issues.map(\.message), [], line: #line)
      for dir in dirs { t.eq(f.store.verifiedPaths(in: dir.path).count, 2) }
      f.clean(t, f.repo)
      f.clean(t, tree)
      try f.store.choose(row, scope: SkillScope())
      let off = try f.row(projects, f.project.id)
      t.eq(off.issues.filter(\.output).count, 1)
      for dir in dirs { t.expect(!f.has(dir, copyPath) && !f.has(dir, linkPath), kind + " " + dir.lastPathComponent) }
      t.expect(!f.rules(f.repo).contains("Walrus"))
    }
  }
  // The same loss beside a skill made by hand.
  try withDirectory("reclaim-own") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    try f.handmade(f.other)
    let before = contents(f.other)
    try f.fm.removeItem(at: f.settings)
    try f.store.choose(f.refresh(), scope: SkillScope(projects: [f.project.id]))
    t.expect(try f.refresh().issues.isEmpty)
    try f.store.choose(f.refresh(), scope: nil)
    _ = try f.store.refresh(projects: [f.project, f.second], threads: [])
    t.expect(!f.has(f.repo, copyPath))
    t.eq(contents(f.other), before)
  }
  // A folder the user committed is theirs, also once they stop tracking it.
  try withDirectory("adopted") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    try git(f.repo, "add", "-f", ".agents")
    try git(f.repo, "commit", "-qm", "adopt")
    _ = try f.refresh()
    try git(f.repo, "rm", "-rq", "--cached", ".agents")
    try git(f.repo, "commit", "-qm", "stop tracking")
    _ = try f.refresh()
    try f.store.choose(f.refresh(), scope: SkillScope())
    _ = try f.refresh()
    t.expect(f.has(f.repo, copyPath + "/SKILL.md"))
  }
}

/// Quit while placing or removing. A folder made at that path meanwhile isn't Walrus's.
func skillInterruptedTests(_ t: T) throws {
  for kind in ["placing", "removing"] {
    for own in [true, false] {
      try withDirectory("interrupted") { base in
        let f = try SkillFixture(base)
        try f.add()
        let row = try f.refresh()
        let id = UUID(), stage = f.store.directory.appendingPathComponent("skill-copies")
        let staged = stage.appendingPathComponent("walrus-skill-" + id.uuidString)
        try f.fm.moveItem(at: f.copy, to: staged)
        try f.fm.removeItem(at: f.link)
        try f.editState { state in
          var copies = state["copies"] as! [JSON]
          copies[0]["staging"] = id.uuidString
          copies[0]["stageParent"] = Git.canonicalPath(stage.path)
          copies[0]["removing"] = kind == "removing"
          copies[0]["link"] = nil
          if kind == "placing" {
            copies[0]["pending"] = copies[0]["copy"]
            copies[0]["copy"] = nil
          }
          state["copies"] = copies
        }
        if own { try f.handmade(f.repo) }
        let before = contents(f.repo)
        if kind == "removing" { try f.store.choose(row, scope: SkillScope()) }
        for _ in 0..<2 { _ = try f.refresh() }
        if own { t.eq(contents(f.repo), before) }
        else { t.eq(f.has(f.repo, copyPath), kind == "placing") }
        try f.store.choose(f.refresh(), scope: SkillScope())
        _ = try f.refresh()
        t.eq(f.has(f.repo, copyPath), own)
        t.expect(!f.has(stage, staged.lastPathComponent), "\(kind) left a staged copy")
        t.expect(!f.rules(f.repo).contains("Walrus"))
      }
    }
  }
}

/// Settings that couldn't be read were set aside. The refusal has to name a way out that works.
func skillSetAsideTests(_ t: T) throws {
  try withDirectory("set-aside") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    try skillWrite(f.settings, "{")
    for _ in 0..<3 { _ = try? f.refresh() }
    try skillWrite(f.other.appendingPathComponent(".agents/skills/mine/SKILL.md"), "mine")
    func spawn(_ branch: String) -> Result<SubagentWorktreeResult, GitError> {
      Git.createSubagentWorktree(parentCWD: f.other.path, branch: branch, root: "sibling", changes: .all, skills: f.store)
    }
    guard case .failure(let error) = spawn("a") else { return t.fail("carried a skill it couldn't identify") }
    t.expect(error.message.contains(".agents/skills/mine") && error.message.contains("stage it") && error.message.contains("hoose projects"), error.message)
    try git(f.other, "add", ".agents/skills/mine")
    t.expect(f.has(URL(fileURLWithPath: try spawn("b").get().cwd), ".agents/skills/mine/SKILL.md"))
    try git(f.other, "rm", "-rq", "--cached", ".agents")
    try f.store.choose(f.refresh(), scope: SkillScope(projects: [f.project.id]))
    t.expect(f.has(URL(fileURLWithPath: try spawn("c").get().cwd), ".agents/skills/mine/SKILL.md"))
  }
}

/// Keep and Discard confirmed while something holds the checkout, then quit.
func skillChoiceTests(_ t: T) throws {
  for keep in [true, false] {
    for changed in [false, true] {
      try withDirectory("choice") { base in
        let f = try SkillFixture(base)
        try f.add()
        _ = try f.refresh()
        let file = f.copy.appendingPathComponent("SKILL.md")
        let edited = skillMarkdown("demo", "my edit"), first = skillMarkdown("demo")
        try skillWrite(file, edited)
        let row = try f.refresh()
        guard let issue = row.issues.first(where: { $0.edit != nil }) else { return t.fail("no edit") }
        let locks = try f.fm.contentsOfDirectory(atPath: f.store.directory.path)
          .filter { $0.hasPrefix("skills-") && $0.count == "skills-0000.lock".count }
          .map { open(f.store.directory.path + "/" + $0, O_RDONLY) }
        for lock in locks { t.eq(flock(lock, LOCK_EX), 0) }
        let work = SkillWork(), store = f.store, start = Date()
        work.change { try? store.resolve(issue, row: row, keep: keep) }
        t.expect(!work.finishChanges(within: 0.5))
        t.expect(Date().timeIntervalSince(start) < 2)
        // What the process leaves when it exits here. Let it finish, then put that back.
        let left = try Data(contentsOf: f.settings)
        for lock in locks { close(lock) }
        t.expect(work.finishChanges(within: 10))
        t.expect(try !String(contentsOf: f.settings, encoding: .utf8).contains("my edit"))
        let done = SkillStore(directory: f.store.directory)
        t.eq(done.finishChoices(), nil)
        try left.write(to: f.settings)
        try skillWrite(f.original, first)
        if changed { try skillWrite(file, edited + " and more") }

        let next = SkillStore(directory: f.store.directory)
        t.eq(next.finishChoices() != nil, changed)
        t.eq(try String(contentsOf: f.original, encoding: .utf8), keep && !changed ? edited : first)
        let after = try f.refresh()
        t.eq(after.issues.contains { $0.edit != nil }, changed)
        t.eq(try String(contentsOf: file, encoding: .utf8), changed ? edited + " and more" : keep ? edited : first)
        t.eq(next.finishChoices(), nil)
      }
    }
  }
}
