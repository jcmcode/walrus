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
    // Its files match the library's, so a snapshot asks. Staging it is the answer.
    func spawn() -> Result<SubagentWorktreeResult, GitError> {
      Git.createSubagentWorktree(parentCWD: tree.path, branch: "child", root: "sibling", changes: .all, skills: f.store)
    }
    guard case .failure(let error) = spawn() else { return t.fail("took a skill along without asking") }
    t.expect(error.message.contains(copyPath) && error.message.contains("stage it"), error.message)
    try git(tree, "add", copyPath, linkPath)
    t.expect(f.has(URL(fileURLWithPath: try spawn().get().cwd), copyPath + "/notes.txt"), "the user's skill was left out")
  }
}

/// A Walrus folder the user moved or renamed by hand isn't at a place Walrus put it, whatever
/// became of the place it came from.
func skillHandMovedTests(_ t: T) throws {
  for kind in ["renamed", "copied", "project", "project-deleted", "project-renamed", "worktree", "worktree-deleted"] {
    for edited in [false, true] {
      try withDirectory("hand") { base in
        let f = try SkillFixture(base)
        try f.add()
        let tree = base.appendingPathComponent("tree")
        if kind.hasPrefix("worktree") { try git(f.repo, "worktree", "add", "-qb", "tree", tree.path) }
        let from = Project(name: "From", path: kind.hasPrefix("worktree") ? tree.path : f.repo.path)
        let into = kind.hasPrefix("worktree") ? f.project : kind == "renamed" ? from : f.second
        try f.store.choose(f.refresh(), scope: SkillScope(projects: [from.id]))
        _ = try f.store.refresh(projects: [from, into], threads: [])
        let label = kind + (edited ? " edited" : ""), name = kind == "renamed" ? "mine" : "demo"
        let there = URL(fileURLWithPath: into.path), folder = ".agents/skills/" + name
        let source = URL(fileURLWithPath: from.path).appendingPathComponent(copyPath), target = there.appendingPathComponent(folder)
        t.expect(f.fm.fileExists(atPath: source.path), label)
        try f.fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if kind == "copied" { try f.fm.copyItem(at: source, to: target) } else { try f.fm.moveItem(at: source, to: target) }
        if edited {
          try skillWrite(target.appendingPathComponent("SKILL.md"), skillMarkdown(name, "Rewritten"))
          try skillWrite(target.appendingPathComponent("more.md"), "more")
        }
        if kind.hasSuffix("-deleted") { try f.fm.removeItem(atPath: from.path) }
        if kind.hasSuffix("-renamed") { try f.fm.moveItem(atPath: from.path, toPath: base.path + "/elsewhere") }
        let before = contents(there).filter { $0.key.hasPrefix(folder) }

        Git.configureRemovalRecovery(beside: f.store.directory.appendingPathComponent("state.json"))
        defer { Git.configureRemovalRecovery(beside: f.fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
        // The shared rule still hides one moved between worktrees.
        if !kind.hasPrefix("worktree") {
          switch Git.createSubagentWorktree(parentCWD: there.path, branch: "child", root: "sibling", changes: .all, skills: f.store) {
          case .success(let made):
            t.expect(edited || kind == "renamed", label + ": didn't ask")
            t.eq((try? f.fm.contentsOfDirectory(atPath: made.cwd + "/" + folder))?.sorted(), edited ? ["SKILL.md", "more.md"] : ["SKILL.md"])
          case .failure(let error): t.expect(!edited && kind != "renamed" && error.message.contains(folder), label + ": " + error.message)
          }
          // Unchanged files could be a copy whose record was lost, so those it asks about.
          if let left = try Git.stageAll(there.path).get() {
            t.expect(!edited && kind != "renamed" && left.contains(folder), label + ": " + left)
            t.expect((try? Git.stage(there.path, path: folder + "/SKILL.md").get()) != nil, label)
          }
          t.expect(Shell.run(["git", "diff", "--cached", "--name-only"], cwd: there.path).stdout.contains(folder + "/SKILL.md"), label)
          try git(there, "rm", "-rq", "--cached", ".agents")
        }
        let projects = [from, into].filter { f.fm.fileExists(atPath: $0.path) }
        for _ in 0..<2 {
          try f.store.beforeLaunch(chat(into, into.path), project: into)
          t.eq(contents(there).filter { $0.key.hasPrefix(folder) }, before)
          _ = try f.store.refresh(projects: projects, threads: [])
          t.eq(contents(there).filter { $0.key.hasPrefix(folder) }, before)
        }
        try f.store.choose(f.row([into], into.id), scope: nil)
        _ = try f.store.refresh(projects: projects, threads: [])
        t.eq(contents(there).filter { $0.key.hasPrefix(folder) }, before)
        t.expect(Shell.run(["git", "status", "--porcelain", "-uall"], cwd: there.path).stdout.contains(folder), label + " is hidden")
      }
    }
  }
}

/// The user takes the folder out and puts it back, with the tools that keep every attribute.
func skillPutBackTests(_ t: T) throws {
  for tool in ["mv", "cp", "ditto", "tar"] {
    for kind in ["on", "on-replaced", "off", "removed", "project-gone"] {
      try withDirectory("put-back") { base in
        let f = try SkillFixture(base)
        let label = tool + " " + kind
        try f.add()
        let row = try f.refresh()
        let aside = base.appendingPathComponent("aside"), skills = f.copy.deletingLastPathComponent()
        try f.fm.createDirectory(at: aside, withIntermediateDirectories: false)
        func transfer(_ from: URL, _ to: URL) throws {
          let result = switch tool {
          case "mv": Shell.run(["mv", from.path + "/demo", to.path + "/demo"])
          case "cp": Shell.run(["cp", "-Rp", from.path + "/demo", to.path + "/demo"])
          case "ditto": Shell.run(["ditto", from.path + "/demo", to.path + "/demo"])
          default: Shell.run(["sh", "-c", "tar -C '\(from.path)' -cf - demo | tar -C '\(to.path)' -xpf -"])
          }
          guard result.ok else { throw GitError(result.stderr) }
        }
        try transfer(skills, aside)
        switch kind {
        case "on": break
        case "on-replaced": _ = try f.refresh()
        case "off": try f.store.choose(row, scope: SkillScope())
        case "removed": try f.store.choose(row, scope: nil)
        default: break
        }
        let projects = kind == "project-gone" ? [f.second] : [f.project, f.second]
        if kind != "on" { _ = try f.store.refresh(projects: projects, threads: []) }
        if f.fm.fileExists(atPath: f.copy.path) { try f.fm.removeItem(at: f.copy) }
        try f.fm.createDirectory(at: skills, withIntermediateDirectories: true)
        try transfer(aside, skills)
        let before = contents(f.repo).filter { $0.key.hasPrefix(copyPath) }
        for _ in 0..<2 {
          try f.store.beforeLaunch(chat(f.project, f.repo.path), project: f.project)
          t.eq(contents(f.repo).filter { $0.key.hasPrefix(copyPath) }, before)
          _ = try f.store.refresh(projects: projects, threads: [])
          t.eq(contents(f.repo).filter { $0.key.hasPrefix(copyPath) }, before)
        }
        // The very folder, moved back before Walrus noticed: nothing was withdrawn.
        let same = tool == "mv" && kind == "on"
        t.eq(f.store.verifiedPaths(in: f.repo.path).count, same ? 2 : 0)
        t.eq(Shell.run(["git", "status", "--porcelain", "-uall"], cwd: f.repo.path).stdout.contains(copyPath), !same)
        guard kind.hasPrefix("on") else { return }
        t.eq(try f.refresh().issues.contains { $0.message.contains("can’t tell") }, !same)
        try f.store.choose(f.refresh(), scope: SkillScope())
        _ = try f.refresh()
        t.eq(f.has(f.repo, copyPath), !same)
      }
    }
  }
}

/// Nothing proves a copy is Walrus's once its record is lost, or when a stash or a backup made it
/// anew. It stays, Git shows it, the row says what to do, and doing that puts things right.
func skillLeftBehindTests(_ t: T) throws {
  for kind in ["missing", "damaged", "older", "backup", "stash"] {
    try withDirectory("left-behind") { base in
      let f = try SkillFixture(base)
      try f.add()
      let old = try Data(contentsOf: f.settings)
      _ = try f.refresh()
      let story = f.copy.appendingPathComponent("output/story.txt")
      try skillWrite(story, "my output")
      switch kind {
      case "missing": try f.fm.removeItem(at: f.settings)
      case "damaged":
        try skillWrite(f.settings, "{")
        _ = try? f.refresh()
      case "older": try old.write(to: f.settings)
      case "backup":
        for url in [f.copy, f.link] {
          let backup = base.appendingPathComponent(UUID().uuidString)
          try f.fm.moveItem(at: url, to: backup)
          try f.fm.copyItem(at: backup, to: url)
        }
      default:
        let stash = Shell.run(["git", "-c", "user.name=T", "-c", "user.email=t@example.com", "stash", "push", "-a"], cwd: f.repo.path)
        guard stash.ok else { throw GitError(stash.stderr) }
        // Some Git versions leave the ignored files on disk after stashing.
        if f.has(f.repo, copyPath) { try f.fm.removeItem(at: f.copy) }
        if f.has(f.repo, linkPath) { try f.fm.removeItem(at: f.link) }
        try git(f.repo, "stash", "pop")
      }
      let before = contents(f.repo).filter { $0.key.hasPrefix(copyPath) || $0.key == linkPath }
      func same(_ line: UInt = #line) {
        t.eq(contents(f.repo).filter { $0.key.hasPrefix(copyPath) || $0.key == linkPath }, before, line: line)
      }
      if kind == "missing" || kind == "damaged" { try f.store.choose(f.refresh(), scope: SkillScope(projects: [f.project.id])) }
      for _ in 0..<2 {
        let issues = try f.refresh().issues
        t.expect(issues.contains { $0.message.contains("Delete that folder") }, "\(kind): \(issues.map(\.message))")
        same()
      }
      t.expect(Shell.run(["git", "status", "--porcelain", "-uall"], cwd: f.repo.path).stdout.contains(copyPath), kind)
      try f.store.choose(f.refresh(), scope: SkillScope())
      for _ in 0..<2 {
        let rows = try f.store.refresh(projects: [f.project], threads: [])
        t.expect(rows[f.project.id]?.contains { $0.source == "Project · .agents" } == true, kind)
        same()
      }
      // Just what the row says. The link that led to the folder is no obstacle.
      try f.store.choose(f.refresh(), scope: SkillScope(projects: [f.project.id]))
      t.expect(try f.refresh().issues.contains { $0.message.contains("Delete that folder") }, kind)
      try f.fm.removeItem(at: f.copy)
      t.eq(try f.refresh().issues.map(\.message), [])
      t.eq(f.store.verifiedPaths(in: f.repo.path).count, 2)
      f.clean(t, f.repo)
    }
  }
  // Without Git the row has to say it as well.
  try withDirectory("plain-restored") { base in
    let f = try SkillFixture(base)
    try f.add()
    let plain = base.appendingPathComponent("plain"), project = Project(name: "Plain", path: plain.path)
    try f.fm.createDirectory(at: plain, withIntermediateDirectories: false)
    try f.store.choose(f.refresh(), scope: SkillScope(projects: [project.id]))
    _ = try f.row([project], project.id)
    try f.fm.copyItem(at: plain, to: base.appendingPathComponent("backup"))
    try f.fm.removeItem(at: plain)
    try f.fm.moveItem(at: base.appendingPathComponent("backup"), to: plain)
    let before = contents(plain)
    for _ in 0..<2 {
      t.expect(try f.row([project], project.id).issues.contains { $0.message.contains("Delete that folder") })
      t.eq(contents(plain), before)
    }
    try f.fm.removeItem(at: plain.appendingPathComponent(copyPath))
    t.eq(try f.row([project], project.id).issues.map(\.message), [])
    t.eq(f.store.verifiedPaths(in: plain.path).count, 2)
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
  // A record from before the checkout's identity was kept: the next refresh adds it.
  try withDirectory("no-root") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    try f.editState { state in
      state["copies"] = (state["copies"] as! [JSON]).map { $0.filter { $0.key != "root" } }
    }
    t.expect(try f.refresh().issues.isEmpty)
    let moved = base.appendingPathComponent("moved")
    try f.fm.moveItem(at: f.repo, to: moved)
    let project = Project(name: "Again", path: moved.path)
    try f.store.choose(f.row([project], project.id), scope: SkillScope(projects: [project.id]))
    t.expect(try f.row([project], project.id).issues.isEmpty)
    t.eq(f.store.verifiedPaths(in: moved.path).count, 2)
  }
}

/// Replaced copies that lost their identity, then the user's own skill in the copy's place. It
/// must reach Git, and the old copies may not hold up anything or disappear unseen.
func skillLostGenerationTests(_ t: T) throws {
  for how in ["stash", "backup", "number"] {
    for end in ["on", "off", "remove"] {
      try withDirectory("generation") { base in
        let f = try SkillFixture(base)
        let label = how + " " + end
        try f.add()
        let tree = try Git.addWorktree(from: f.repo.path, newBranch: "topic", root: "sibling").get().path
        _ = try f.refresh()
        try skillWrite(f.original, skillMarkdown("demo", "New"))
        _ = try f.refresh()
        let dirs = [f.repo, URL(fileURLWithPath: tree)]
        func generations(_ dir: URL) -> [String] {
          ((try? f.fm.contentsOfDirectory(atPath: dir.path + "/.agents")) ?? []).filter { $0.hasPrefix(".walrus-") }
        }
        for dir in dirs { t.eq(generations(dir).count, 1) }
        for dir in dirs {
          switch how {
          case "stash":
            let stash = Shell.run(["git", "-c", "user.name=T", "-c", "user.email=t@example.com", "stash", "push", "-a"], cwd: dir.path)
            guard stash.ok else { throw GitError(stash.stderr) }
            for provider in [".agents", ".claude"] { try? f.fm.removeItem(at: dir.appendingPathComponent(provider)) }
            try git(dir, "stash", "pop")
          case "backup":
            for provider in [".agents", ".claude"] {
              let live = dir.appendingPathComponent(provider), backup = base.appendingPathComponent(UUID().uuidString)
              try f.fm.moveItem(at: live, to: backup)
              try f.fm.copyItem(at: backup, to: live)
            }
          default: break
          }
        }
        if how == "number" {
          let state = try JSONSerialization.jsonObject(with: Data(contentsOf: f.settings))
          try JSONSerialization.data(withJSONObject: editStamps(state) { $0["device"] = 7 }).write(to: f.settings)
        }
        _ = try f.refresh()
        for dir in dirs {
          try f.fm.removeItem(at: dir.appendingPathComponent(copyPath))
          try skillWrite(dir.appendingPathComponent(copyPath + "/SKILL.md"), "personal")
        }
        if end != "on" { try f.store.choose(f.refresh(), scope: end == "off" ? SkillScope() : nil) }
        let mine = dirs.map { contents($0).filter { $0.key.hasPrefix(copyPath) } }
        for _ in 0..<2 {
          let rows = try f.store.refresh(projects: [f.project], threads: [chat(f.project, tree)])[f.project.id] ?? []
          t.eq(dirs.map { contents($0).filter { $0.key.hasPrefix(copyPath) } }, mine)
          for dir in dirs {
            t.expect(Shell.run(["git", "status", "--porcelain", "-uall"], cwd: dir.path).stdout.contains(copyPath), label + ": hidden")
            // On a known disk with a new number they are still Walrus's, and cleaned up as such.
            for name in generations(dir) where how != "number" {
              t.expect(rows.contains { $0.url.lastPathComponent == name && !$0.issues.isEmpty }, label + ": nobody mentions \(name)")
            }
          }
          t.expect(!f.rules(f.repo).contains("/.agents/skills/demo"), label)
        }
        if how != "number" { for dir in dirs { t.eq(generations(dir).count, 1) } }
        Git.configureRemovalRecovery(beside: f.store.directory.appendingPathComponent("state.json"))
        defer { Git.configureRemovalRecovery(beside: f.fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
        let left = try Git.stageAll(f.repo.path).get()
        t.expect(Shell.run(["git", "diff", "--cached", "--name-only"], cwd: f.repo.path).stdout.contains(copyPath), label)
        t.expect(!Shell.run(["git", "diff", "--cached", "--name-only"], cwd: f.repo.path).stdout.contains(".walrus-"), label)
        if how != "number" { t.expect(left?.contains(".walrus-") == true, label + ": " + (left ?? "silent")) }
        try git(f.repo, "rm", "-rq", "--cached", ".agents")
        let made = try Git.createSubagentWorktree(parentCWD: f.repo.path, branch: "child", root: "sibling", changes: .all, skills: f.store).get()
        t.eq(try? String(contentsOfFile: made.cwd + "/" + copyPath + "/SKILL.md", encoding: .utf8), "personal")
        t.eq(generations(URL(fileURLWithPath: made.cwd)), [])
        let recovery = try Git.removeWorktreeKeepingThreads(path: tree).get()
        t.expect(recovery.map { Shell.run(["git", "ls-tree", "-r", "--name-only", $0], cwd: f.repo.path).stdout.contains(copyPath) } == true, label)
      }
    }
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

/// Settings that couldn't be read were set aside. A skill Walrus never had is carried, and the
/// refusal for one it had names ways out that work.
func skillSetAsideTests(_ t: T) throws {
  try withDirectory("set-aside") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    try skillWrite(f.settings, "{")
    func spawn(_ branch: String) -> Result<SubagentWorktreeResult, GitError> {
      Git.createSubagentWorktree(parentCWD: f.other.path, branch: branch, root: "sibling", changes: .all, skills: f.store)
    }
    try skillWrite(f.other.appendingPathComponent(".agents/skills/mine/SKILL.md"), "mine")
    t.expect(f.has(URL(fileURLWithPath: try spawn("a").get().cwd), ".agents/skills/mine/SKILL.md"))
    for _ in 0..<3 { _ = try? f.refresh() }
    try skillWrite(f.other.appendingPathComponent(copyPath + "/SKILL.md"), "also mine")
    guard case .failure(let error) = spawn("b") else { return t.fail("carried a skill it couldn't identify") }
    t.expect(error.message.contains(copyPath) && error.message.contains("stage it") && error.message.contains("hoose projects"), error.message)
    try git(f.other, "add", copyPath)
    t.expect(f.has(URL(fileURLWithPath: try spawn("c").get().cwd), copyPath + "/SKILL.md"))
    try git(f.other, "rm", "-rq", "--cached", ".agents")
    try f.store.choose(f.refresh(), scope: SkillScope(projects: [f.project.id]))
    t.expect(f.has(URL(fileURLWithPath: try spawn("d").get().cwd), copyPath + "/SKILL.md"))
  }
}

/// The checkout moved, and something answers at its old path again.
func skillRelocatedTests(_ t: T) throws {
  for git in [true, false] {
    for kind in ["link", "capitals", "parent-capitals", "clone"] {
      for launches in [false, true] {
        try withDirectory("relocated") { base in
          let f = try SkillFixture(base)
          try f.add()
          let parent = base.appendingPathComponent("folder"), old = parent.appendingPathComponent("app")
          try f.fm.createDirectory(at: old, withIntermediateDirectories: true)
          func sh(_ args: String...) throws {
            let r = Shell.run(args)
            guard r.ok else { throw GitError(r.stderr) }
          }
          if git {
            try sh("git", "init", "-q", old.path)
            try sh("git", "-C", old.path, "-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgSign=false", "commit", "--allow-empty", "-qm", "first")
          }
          var project = Project(name: "App", path: old.path)
          try f.store.choose(f.refresh(), scope: SkillScope(projects: [project.id]))
          t.expect(try f.row([project], project.id).issues.isEmpty)
          let now = kind == "capitals" ? parent.appendingPathComponent("APP")
            : kind == "parent-capitals" ? base.appendingPathComponent("FOLDER/app") : base.appendingPathComponent("moved")
          switch kind {
          case "capitals": try sh("mv", old.path, now.path)
          case "parent-capitals": try sh("mv", parent.path, base.path + "/FOLDER")
          default:
            try sh("mv", old.path, now.path)
            if kind == "link" { try f.fm.createSymbolicLink(at: old, withDestinationURL: now) }
            else if git { try sh("git", "clone", "-q", now.path, old.path) }
            else { try f.fm.createDirectory(at: old, withIntermediateDirectories: false) }
          }
          guard f.has(now, copyPath) else { return t.fail("bad fixture") }
          if kind == "clone" {
            project.path = now.path
          }
          let label = "\(kind) git \(git) launch \(launches)"
          if launches {
            try f.store.beforeLaunch(chat(project, project.path), project: project)
            t.eq(f.store.warning(for: project.id), nil)
          }
          for _ in 0..<2 {
            let issues = try f.row([project], project.id).issues
            t.expect(issues.isEmpty, "\(label): \(issues.map(\.message))")
          }
          t.eq(f.store.verifiedPaths(in: now.path).count, 2)
          if git {
            f.clean(t, now)
            try skillWrite(now.appendingPathComponent(".gitignore"), "!.agents/**\n!.claude/**\n")
            Git.configureRemovalRecovery(beside: f.store.directory.appendingPathComponent("state.json"))
            defer { Git.configureRemovalRecovery(beside: f.fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
            t.eq(try Git.stageAll(now.path).get(), nil)
            t.eq(Shell.run(["git", "diff", "--cached", "--name-only"], cwd: now.path).stdout, ".gitignore\n")
          }
          try f.store.choose(f.row([project], project.id), scope: SkillScope())
          _ = try f.store.refresh(projects: [project], threads: [])
          t.expect(!f.has(now, copyPath) && !f.has(now, linkPath), label)
        }
      }
    }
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

/// What a copy goes through in its life, right after `change` did something to its disk or to
/// what the records say about it. `known`: it is still proven to be Walrus's.
private func skillLife(_ t: T, _ label: String, known: Bool, in make: (_ body: (URL) throws -> Void) throws -> Void,
  change: @escaping (SkillFixture) throws -> Void) throws {
  for step in ["enabled", "update", "off", "remove", "launch", "stage", "commit", "baseline", "worktree", "saved", "own"] {
    try make { base in
      let f = try SkillFixture(base)
      let note = label + " " + step
      try f.add()
      let tree = try Git.addWorktree(from: f.repo.path, newBranch: "topic", root: "sibling").get().path
      _ = try f.refresh()
      let row = try f.refresh()
      for (key, value) in [("user.name", "T"), ("user.email", "t@example.com"), ("commit.gpgSign", "false")] { try git(f.repo, "config", key, value) }
      Git.configureRemovalRecovery(beside: f.store.directory.appendingPathComponent("state.json"))
      defer { Git.configureRemovalRecovery(beside: f.fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
      func says(_ row: SkillRow) -> Bool { row.issues.contains { $0.message.contains("can’t confirm") } }
      func show() throws {
        try skillWrite(f.repo.appendingPathComponent(".gitignore"), "!.agents/**\n!.claude/**\n")
        try skillWrite(f.repo.appendingPathComponent("notes.txt"), "notes")
      }
      if step == "saved" {
        try skillWrite(URL(fileURLWithPath: tree + "/" + copyPath + "/output/a.txt"), "a")
        t.expect(Git.removeWorktreeKeepingThreads(path: tree).isOK, note)
      }
      if step == "own" {
        // The user's own folder in the copy's place is theirs, however little is known.
        try f.fm.removeItem(at: f.copy)
        try skillWrite(f.copy.appendingPathComponent("SKILL.md"), skillMarkdown("demo"))
      }
      try change(f)
      let before = contents(f.repo)
      func untouched(_ line: UInt = #line) { t.eq(contents(f.repo), before, line: line) }
      switch step {
      case "enabled", "launch":
        for _ in 0..<2 {
          if step == "launch" {
            try f.store.beforeLaunch(chat(f.project, f.repo.path), project: f.project)
            t.eq(f.store.warning(for: f.project.id) == nil, known)
          } else { t.eq(try says(f.refresh()), !known) }
        }
        untouched()
        f.clean(t, f.repo)
        t.expect(f.rules(f.repo).contains(copyPath), note)
        t.eq(f.store.verifiedPaths(in: f.repo.path).count, known ? 2 : 0)
      case "update":
        try skillWrite(f.original, skillMarkdown("demo", "New"))
        t.eq(try says(f.refresh()), !known)
        if known { t.eq(try String(contentsOf: f.copy.appendingPathComponent("SKILL.md"), encoding: .utf8), skillMarkdown("demo", "New")) } else { untouched() }
        f.clean(t, f.repo)
      case "off", "remove":
        try f.store.choose(row, scope: step == "off" ? SkillScope() : nil)
        for _ in 0..<2 {
          let rows = try f.store.refresh(projects: [f.project], threads: [])
          t.eq(rows[f.project.id]?.contains(where: says) == true, !known)
        }
        f.clean(t, f.repo)
        if known { t.expect(!f.has(f.repo, copyPath) && !f.has(f.repo, linkPath) && !f.rules(f.repo).contains("Walrus"), note) } else {
          untouched()
          // Doing what the row says ends it.
          for dir in [f.repo.path, tree] {
            try f.fm.removeItem(atPath: dir + "/" + copyPath)
            try f.fm.removeItem(atPath: dir + "/" + linkPath)
          }
          t.expect(try f.store.refresh(projects: [f.project], threads: [])[f.project.id]?.contains(where: says) != true, note)
          t.expect(!f.rules(f.repo).contains("Walrus"), note)
        }
      case "stage", "commit":
        try skillWrite(f.original, skillMarkdown("demo", "New"))
        try show()
        guard let seen = Git.status(f.repo.path) else { return t.fail("no status") }
        let said = try (step == "stage" ? Git.stageAll(f.repo.path) : Git.commit(f.repo.path, message: "x", reviewed: seen, stageAllIfNone: true)).get()
        t.expect(known ? said == nil : said?.contains(copyPath) == true, note + ": " + (said ?? "silent"))
        let paths = Shell.run(["git", "ls-files"], cwd: f.repo.path).stdout
        t.eq(paths, ".gitignore\nnotes.txt\n")
        untouched()
      case "baseline":
        try skillWrite(f.original, skillMarkdown("demo", "New"))
        try show()
        let made = Git.createSubagentWorktree(parentCWD: f.repo.path, branch: "child", root: "sibling", changes: .all, skills: f.store)
        switch made {
        case .success(let made): t.expect(known && !f.has(URL(fileURLWithPath: made.cwd), copyPath), note)
        case .failure(let error): t.expect(!known && error.message.contains(copyPath), note + ": " + error.message)
        }
      case "worktree":
        try skillWrite(URL(fileURLWithPath: tree + "/" + copyPath + "/output/a.txt"), "a")
        t.expect(Git.removeWorktreeKeepingThreads(path: tree).isOK, note)
        let saved = try f.refresh().issues.filter(\.output)
        t.eq(saved.compactMap { try? String(contentsOfFile: $0.path + "/output/a.txt", encoding: .utf8) }, ["a"])
      case "saved":
        func listed() throws -> [SkillIssue] { try f.refresh().issues.filter { $0.output && f.fm.fileExists(atPath: $0.path + "/output/a.txt") } }
        t.eq(try listed().map { $0.message.contains("can’t confirm") }, [!known])
        _ = try Git.recreateWorktree(repo: f.repo.path, path: tree, branch: "topic").get()
        // Returned, or still listed. Never neither.
        // From another disk they come back as a copy, and the saved ones stay listed as well.
        var here = stat(), there = stat()
        _ = (stat(f.repo.path, &here), stat(f.store.directory.path, &there))
        t.eq(try listed().count, known && here.st_dev == there.st_dev ? 0 : 1)
        t.eq(f.fm.fileExists(atPath: tree + "/" + copyPath + "/output/a.txt"), known)
      default:
        for scope in [SkillScope(projects: [f.project.id]), SkillScope(), nil] {
          if let now = try f.store.refresh(projects: [f.project], threads: [])[f.project.id]?.first(where: { $0.source == nil }) { try f.store.choose(now, scope: scope) }
          _ = try f.store.refresh(projects: [f.project], threads: [])
          t.eq(contents(f.repo).filter { $0.key.hasPrefix(copyPath) }, before.filter { $0.key.hasPrefix(copyPath) })
        }
      }
    }
  }
}

/// Every record that names a disk, as another mount, an older build or another disk leaves it.
private func editStamps(_ value: Any, _ edit: (inout JSON) -> Void) -> Any {
  if let list = value as? [Any] { return list.map { editStamps($0, edit) } }
  guard var object = value as? JSON else { return value }
  for (key, item) in object { object[key] = editStamps(item, edit) }
  if object["inode"] != nil { edit(&object) }
  return object
}

func skillDiskTests(_ t: T) throws {
  let cases: [(String, Bool, (inout JSON) -> Void)] = [
    ("another number", true, { $0["device"] = 7 }),
    ("older build", true, { $0["volume"] = nil }),
    ("older build, another number", true, { $0["device"] = 7; $0["volume"] = nil }),
    ("another disk", false, { $0["volume"] = "00112233445566778899AABBCCDDEEFF" }),
    ("disk without an ID", false, { $0["volume"] = "" }),
  ]
  for (label, known, edit) in cases {
    try skillLife(t, label, known: known, in: { try withDirectory("disk", $0) }) { f in
      let state = try JSONSerialization.jsonObject(with: Data(contentsOf: f.settings))
      try JSONSerialization.data(withJSONObject: editStamps(state, edit)).write(to: f.settings)
    }
  }
  // Only an older copy can't be confirmed. It stays, and the row says where.
  try withDirectory("disk-retired") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    try skillWrite(f.original, skillMarkdown("demo", "New"))
    _ = try f.refresh()
    try f.editState { state in
      state["copies"] = (state["copies"] as! [JSON]).map { copy in
        var copy = copy
        copy["retired"] = editStamps(copy["retired"]!) { $0["volume"] = "00112233445566778899AABBCCDDEEFF" }
        return copy
      }
    }
    try f.store.choose(f.refresh(), scope: SkillScope())
    for _ in 0..<2 {
      let issue = try f.refresh().issues.first { $0.message.contains("older copy") }
      t.expect(issue.map { f.fm.fileExists(atPath: $0.path + "/SKILL.md") } == true, "the older copy isn't named")
      t.expect(!f.has(f.repo, copyPath))
      f.clean(t, f.repo)
    }
    if let issue = try f.refresh().issues.first(where: { $0.message.contains("older copy") }) { try f.fm.removeItem(atPath: issue.path) }
    t.eq(try f.refresh().issues.map(\.message), [])
    _ = try f.refresh()
    t.expect(!f.rules(f.repo).contains("Walrus"), f.rules(f.repo))
  }
  // A record with only a number proves nothing about a folder that moved, unless the number fits.
  for number in [true, false] {
    try withDirectory("disk-moved") { base in
      let f = try SkillFixture(base)
      try f.add()
      _ = try f.refresh()
      let state = try JSONSerialization.jsonObject(with: Data(contentsOf: f.settings))
      try JSONSerialization.data(withJSONObject: editStamps(state) { stamp in
        stamp["volume"] = nil
        if !number { stamp["device"] = 7 }
      }).write(to: f.settings)
      let moved = base.appendingPathComponent("moved")
      try f.fm.moveItem(at: f.repo, to: moved)
      let project = Project(name: "Again", path: moved.path), before = contents(moved)
      try f.store.choose(f.row([project], project.id), scope: SkillScope())
      _ = try f.store.refresh(projects: [project], threads: [])
      t.eq(f.has(moved, copyPath), !number)
      if !number { t.eq(contents(moved), before) }
    }
  }
}

/// Opt in where a disposable, hidden disk image may be attached. It comes back under another
/// device number, as disks do after a restart.
func skillImageTests(_ t: T) throws {
  guard ProcessInfo.processInfo.environment["WALRUS_SKILLS_IMAGE"] == "1" else { return }
  func disk(_ args: String...) throws {
    let result = Shell.run(["/usr/bin/hdiutil"] + args, timeout: 90)
    guard result.ok else { throw GitError(result.stderr) }
  }
  func attach(_ image: String, _ dir: String) throws {
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try disk("attach", "-quiet", "-nobrowse", "-noautoopen", "-mountpoint", dir, image)
  }
  func device(_ path: String) -> dev_t {
    var info = stat()
    return stat(path, &info) == 0 ? info.st_dev : -1
  }
  try withDirectory("image") { temp in
    let image = temp.path + "/skills.dmg", other = temp.path + "/other.dmg", dir = temp.path + "/disk", spare = temp.path + "/spare"
    for file in [image, other] { try disk("create", "-quiet", "-size", "64m", "-fs", "APFS", "-volname", "WalrusTest", file) }
    for storeInside in [true, false] {
      var numbers = Set<dev_t>()
      try skillLife(t, "image, store \(storeInside ? "inside" : "outside")", known: true, in: { body in
        try attach(image, dir)
        defer {
          for place in [dir, spare] where device(place) != device(temp.path) {
            do { try disk("detach", "-quiet", "-force", place) } catch { print("FAIL test image detach \(place) \(error)"); exit(1) }
          }
        }
        let base = URL(fileURLWithPath: dir + "/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        if !storeInside {
          let support = temp.appendingPathComponent(UUID().uuidString)
          try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false)
          try FileManager.default.createSymbolicLink(at: base.appendingPathComponent("support"), withDestinationURL: support)
        }
        try body(base)
      }) { _ in
        let before = device(dir)
        try disk("detach", "-quiet", "-force", dir)
        try attach(other, spare)
        try attach(image, dir)
        numbers.formUnion([before, device(dir)])
        t.expect(device(dir) != before, "the number didn't change")
      }
      print("  device numbers", numbers.sorted())
    }
  }
}
