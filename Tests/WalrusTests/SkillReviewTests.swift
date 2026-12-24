import Foundation
import WalrusCore

func skillDownloadTests(_ t: T) throws {
  try withDirectory("download") { root in
    let fm = FileManager.default
    let dir = root.appendingPathComponent("demo-main")
    let file = dir.appendingPathComponent("SKILL.md")
    try skillWrite(file, skillMarkdown("demo"))
    let duplicate = root.appendingPathComponent("demo 2")
    try fm.copyItem(at: dir, to: duplicate)
    let link = root.appendingPathComponent("link")
    try fm.createSymbolicLink(at: link, withDestinationURL: dir)
    let parent = root.appendingPathComponent("parent")
    try fm.createSymbolicLink(at: parent, withDestinationURL: root)
    for url in [dir, duplicate, link, parent.appendingPathComponent("demo-main"), try skillZip(root, "demo-main")] {
      t.eq(try SkillImport(url: url).name, "demo")
    }
    let package = root.appendingPathComponent("test.skill")
    try fm.moveItem(at: skillZip(duplicate, "SKILL.md"), to: package)
    t.eq(try SkillImport(url: package).name, "demo")
    try skillWrite(dir.appendingPathComponent("data.csv"), String(repeating: "1,2\n", count: 250000))
    t.eq(try SkillImport(url: skillZip(dir, "SKILL.md", "data.csv")).files.count, 2)
    try skillWrite(dir.appendingPathComponent("ref/item.md"), "reference")
    try fm.createSymbolicLink(atPath: dir.path + "/latest.md", withDestinationPath: "ref/item.md")
    try skillWrite(dir.appendingPathComponent("node_modules/tool/run"), "script", mode: 0o755)
    try fm.createDirectory(at: dir.appendingPathComponent("node_modules/.bin"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(atPath: dir.path + "/node_modules/.bin/run", withDestinationPath: "../tool/run")
    for url in [dir, try skillZip(root, "demo-main")] {
      t.expect(try SkillImport(url: url).files.contains { $0.path == "latest.md" })
      t.expect(try SkillImport(url: url).files.contains { $0.path == "node_modules/.bin/run" && $0.executable })
    }
    try fm.createSymbolicLink(at: dir.appendingPathComponent("absolute"), withDestinationURL: dir.appendingPathComponent("ref/item.md"))
    t.expect(try SkillImport(url: dir).files.contains { $0.path == "absolute" })
    let batch = root.appendingPathComponent("batch")
    for name in ["one", "two"] { try skillWrite(batch.appendingPathComponent(name + "/SKILL.md"), skillMarkdown(name)) }
    for url in [batch, try skillZip(root, "batch")] {
      t.eq(try SkillImport.options(url).map(\.name), ["one", "two"])
    }
    for text in [skillMarkdown("demo").replacingOccurrences(of: "\n", with: "\r"),
      skillMarkdown("demo").replacingOccurrences(of: "\n---", with: "\n--- ")] {
      try skillWrite(file, text)
      t.eq(try SkillImport(url: file).name, "demo")
    }
    try skillWrite(file, skillMarkdown("demo", summary: "Use when: asked"))
    do { _ = try SkillImport(url: file); t.fail("expected a tip") }
    catch { t.expect(error.localizedDescription.contains("3") && error.localizedDescription.contains("quote")) }
    try skillWrite(file, "---\n  name: \"\"\n  description: >-\n    \n  license: MIT\n---\nBody")
    t.eq(try SkillImport(url: file).completed(name: "demo", summary: "Test").name, "demo")
    for text in [skillMarkdown("Demo"), skillMarkdown("two words"), skillMarkdown("demo", summary: String(repeating: "a", count: 1025))] {
      try skillWrite(file, text)
      t.expect(try SkillImport(url: file).incomplete)
    }
  }
}

func skillDamageTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    let f = try SkillFixture(rig.dir)
    let spec = AgentSpec(id: "fake", name: "Test", command: [rig.python, rig.script.path, rig.dir.appendingPathComponent("pid").path])
    let thread = ThreadInfo(projectID: f.project.id, agent: spec.id, cwd: f.repo.path)
    let file = f.store.directory.appendingPathComponent("project-skills.json")
    let lock = f.store.directory.appendingPathComponent("project-skills.lock")
    for problem in ["{", "", #"{"copies":[{}]}"#, "link", "permissions", "wait"] {
      try skillWrite(file, problem.hasPrefix("{") || problem.isEmpty ? problem : "{}")
      try skillWrite(lock, "", mode: problem == "permissions" ? 0o400 : 0o600)
      if problem == "link" {
        try f.fm.removeItem(at: f.store.library)
        try f.fm.createSymbolicLink(at: f.store.library, withDestinationURL: f.other)
      }
      let fd = open(lock.path, O_RDONLY)
      defer { close(fd) }
      if problem == "wait" { t.eq(flock(fd, LOCK_EX), 0) }
      let direct = ThreadSession(thread: thread, spec: spec)
      defer { direct.terminateNow() }
      direct.projectSkills = (f.store, f.project)
      direct.connect()
      t.expect(rig.wait(3.8) { direct.isConnected || direct.lastError != nil } && direct.isConnected, problem)
      t.expect(f.store.warning(for: f.project.id) != nil, problem)
      if problem == "link" {
        try f.fm.removeItem(at: f.store.library)
        try f.store.prepare()
      }
    }
  }
  try withDirectory("future") { root in
    let f = try SkillFixture(root)
    try f.add()
    _ = try f.refresh()
    let file = f.store.directory.appendingPathComponent("project-skills.json")
    typealias Object = [String: Any]
    var state = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! Object
    var scopes = state["scopes"] as! Object
    scopes["future"] = ["all": "unknown"]
    state["scopes"] = scopes
    try JSONSerialization.data(withJSONObject: state).write(to: file)
    t.eq(try f.refresh().scope?.enabled(f.project.id), true)
    t.expect(f.fm.fileExists(atPath: f.copy.path))
    state["copies"] = (state["copies"] as! [Object]) + [["future": true]]
    try JSONSerialization.data(withJSONObject: state).write(to: file)
    t.eq(try f.refresh().scope?.enabled(f.project.id), true)
    t.expect(try JSONDecoder().decode(SkillScope.self, from: Data(#"{"all":true}"#.utf8)).all)
    try f.store.choose(f.refresh(), scope: SkillScope(all: true))
    t.expect(try String(contentsOf: file, encoding: .utf8).contains("unknown"))
    t.expect(try String(contentsOf: file, encoding: .utf8).contains("future"))
    t.expect((try? f.store.checkedPaths(in: f.repo.path)) == nil)
  }
}

func skillOutputTests(_ t: T) throws {
  try withDirectory("failed-verification") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    let file = f.store.directory.appendingPathComponent("project-skills.json")
    try skillWrite(file, "{")
    let id = UUID()
    guard let folder = FreshWorktrees.Folder(f.other.path) else { return t.fail("missing checkout") }
    let log = base.appendingPathComponent("setup.log")
    WorktreeSetupRuns.start(thread: id, setup: WorktreeSetup(copy: [".agents", ".claude"]),
      from: f.repo.path, to: f.other.path, folder: folder, session: "ignored", skillDirectory: f.store.directory) {
      try? $0.lines.joined().write(to: log, atomically: true, encoding: .utf8)
    }
    t.expect(spin { f.fm.fileExists(atPath: log.path) })
    t.expect(try String(contentsOf: log, encoding: .utf8).contains("Skipped skill folders"))
    t.expect(!f.fm.fileExists(atPath: f.other.path + "/.agents/skills/demo"))
    let backups = try f.fm.contentsOfDirectory(at: f.store.directory, includingPropertiesForKeys: nil)
    t.expect(backups.contains { $0.lastPathComponent.hasPrefix("unreadable-") && (try? Data(contentsOf: $0)) == Data("{".utf8) })
    _ = try f.refresh()
    t.expect(f.fm.fileExists(atPath: f.copy.path))
  }
  try withDirectory("retention") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    let extras = f.copy.appendingPathComponent("output/test")
    try skillWrite(extras, "generated")
    try skillWrite(f.copy.appendingPathComponent("SKILL.md"), skillMarkdown("demo", "edited"))
    let row = try f.refresh()
    guard let issue = row.issues.first(where: { $0.edit != nil }) else { return t.fail("missing edit") }
    try f.store.resolve(issue, row: row, keep: true)
    t.expect(!f.fm.fileExists(atPath: f.original.deletingLastPathComponent().path + "/output"))
    let stage = f.store.directory.appendingPathComponent("skill-copies")
    for i in 0..<5 {
      try skillWrite(f.original, skillMarkdown("demo", "update \(i)"))
      _ = try f.refresh()
      t.expect(try f.fm.contentsOfDirectory(atPath: stage.path).count <= 2)
      t.eq(try String(contentsOf: extras, encoding: .utf8), "generated")
    }
    try f.store.beforeLaunch(ThreadInfo(projectID: f.project.id, agent: "test", cwd: f.repo.path), project: f.project)
    t.eq(try f.fm.contentsOfDirectory(atPath: stage.path), [])
    let agents = f.copy.deletingLastPathComponent().deletingLastPathComponent()
    let history = try f.fm.contentsOfDirectory(at: agents, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix(".walrus-") }
    t.eq(history.count, 1)
    if let folder = history.first {
      // Four updates in quick succession, and a script can still be running in any of them.
      t.eq(try f.fm.contentsOfDirectory(atPath: folder.path).count, 5)
      t.expect(try f.store.checkedPaths(in: f.repo.path).contains(".agents/" + folder.lastPathComponent))
    }
  }
  for path in ["__pycache__/helper.pyc", "output/result.json", ".DS_Store", ""] {
    try withDirectory("outputs") { base in
      let f = try SkillFixture(base)
      try f.add()
      _ = try f.refresh()
      let old = open(f.copy.path, O_RDONLY | O_DIRECTORY)
      defer { close(old) }
      if !path.isEmpty { try skillWrite(f.copy.appendingPathComponent(path), "script output") }
      else { chmod(f.copy.path, 0o555) }
      t.eq(f.store.verifiedPaths(in: f.repo.path).count, 2)
      try skillWrite(f.original, skillMarkdown("demo", "new"))
      let row = try f.refresh()
      t.expect(!row.issues.contains { $0.edit != nil })
      t.eq(try Data(contentsOf: f.copy.appendingPathComponent("SKILL.md")), try Data(contentsOf: f.original))
      t.eq(faccessat(old, "SKILL.md", R_OK, 0), 0, line: #line)
      if path.isEmpty { _ = fchmod(old, 0o755) }
      else { t.eq(try String(contentsOf: f.copy.appendingPathComponent(path), encoding: .utf8), "script output") }
      try f.store.choose(row, scope: SkillScope())
      let off = try f.refresh()
      t.expect(!f.fm.fileExists(atPath: f.copy.path))
      t.expect((try? f.fm.destinationOfSymbolicLink(atPath: f.link.path)) == nil)
      if path == ".DS_Store" || path.hasPrefix("__pycache__") {
        t.expect(!off.issues.contains(where: \.output))
        let stage = f.store.directory.appendingPathComponent("skill-copies")
        t.expect(try f.fm.contentsOfDirectory(atPath: stage.path).contains { f.fm.fileExists(atPath: stage.path + "/" + $0 + "/" + path) })
      } else if !path.isEmpty {
        t.expect(off.issues.contains { f.fm.fileExists(atPath: $0.path + "/" + path) && $0.edit == nil })
      }
      t.expect(!(try String(contentsOf: f.exclude, encoding: .utf8)).contains("Walrus"))
    }
  }
  try withDirectory("broken") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    try f.fm.createSymbolicLink(atPath: f.original.deletingLastPathComponent().path + "/bad", withDestinationPath: "../outside")
    try skillWrite(f.store.library.appendingPathComponent("Bad Name/SKILL.md"), "bad")
    let rows = try f.store.refresh(projects: [f.project], threads: [])[f.project.id] ?? []
    t.expect(rows.contains { $0.name == "Bad Name" && !$0.issues.isEmpty })
    if let row = rows.first(where: { $0.name == "demo" }) {
      t.expect(try f.store.choose(row, scope: SkillScope()) == ())
      t.expect(try f.store.choose(f.refresh(), scope: nil) == ())
    }
  }
}

func skillLayoutTests(_ t: T) throws {
  try withDirectory("remove-project") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    try skillWrite(f.copy.appendingPathComponent("output/result.json"), "mine")
    let setup = WorktreeSetup(copy: [".agents", ".claude"])
    let report = setup.apply(from: f.repo.path, to: f.other.path, excluding: try f.store.checkedPaths(in: f.repo.path))
    t.expect(report.copied.isEmpty)
    t.expect(!f.fm.fileExists(atPath: f.other.path + "/.agents/skills/demo"))
    let rows = try f.store.refresh(projects: [f.second], threads: [])
    t.expect(!f.fm.fileExists(atPath: f.copy.path))
    t.expect((try? f.fm.destinationOfSymbolicLink(atPath: f.link.path)) == nil)
    let outputs = rows[f.second.id]?.flatMap(\.issues).filter(\.output) ?? []
    t.expect(outputs.isEmpty)
    let stage = f.store.directory.appendingPathComponent("skill-copies")
    t.expect(try f.fm.contentsOfDirectory(at: stage, includingPropertiesForKeys: nil).contains {
      (try? String(contentsOfFile: $0.path + "/output/result.json", encoding: .utf8)) == "mine"
    })
    t.expect(!(try String(contentsOf: f.exclude, encoding: .utf8)).contains("Walrus"))
  }
  try withDirectory("bad-original") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    try f.fm.createSymbolicLink(atPath: f.original.deletingLastPathComponent().path + "/bad", withDestinationPath: "../outside")
    let invalid = try f.refresh()
    let replacement = base.appendingPathComponent("replacement.md")
    try skillWrite(replacement, skillMarkdown("demo", "replacement"))
    try f.store.add(SkillImport(url: replacement), to: f.second.id, replacing: invalid.hash)
    let row = try f.refresh()
    t.eq(row.scope?.projects, [f.project.id, f.second.id])
    t.eq(try Data(contentsOf: f.copy.appendingPathComponent("SKILL.md")), try Data(contentsOf: replacement))
  }
  for kind in ["module", "separate", "bare", "case", "alias", "claude", "later", "removed", "negate", "file", "agents-file", "reverse", "outside", "agents-outside"] {
    try withDirectory("layouts") { base in
      let f = try SkillFixture(base)
      try f.add()
      var path = f.repo.path
      let alias = base.appendingPathComponent("alias")
      let skills = f.repo.appendingPathComponent(kind.hasPrefix("agents-") ? ".agents/skills" : ".claude/skills")
      switch kind {
      case "module":
        try git(f.repo, "-c", "protocol.file.allow=always", "submodule", "add", "-q", f.other.path, "sub")
        path += "/sub"
      case "separate": try git(f.repo, "init", "--separate-git-dir", base.path + "/meta")
      case "bare":
        try git(base, "clone", "-q", "--bare", f.repo.path, "bare.git")
        try git(base.appendingPathComponent("bare.git"), "worktree", "add", "-qb", "wt", base.path + "/wt")
        path = base.path + "/wt"
      case "case":
        path = base.path + "/Main"
        if !f.fm.fileExists(atPath: path) { return }
      case "alias":
        try f.fm.createSymbolicLink(at: alias, withDestinationURL: base)
        path = alias.path + "/main"
      case "negate": try skillWrite(f.repo.appendingPathComponent(".gitignore"), "!.claude/skills/**\n")
      case "file", "agents-file": try skillWrite(skills, "mine")
      case "reverse", "outside", "agents-outside", "claude":
        let dst = kind == "reverse" ? f.repo.appendingPathComponent(".agents/skills") : skills
        try f.fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try f.fm.createSymbolicLink(atPath: dst.path, withDestinationPath: kind == "reverse" ? "../.claude/skills" : (kind.hasSuffix("outside") ? base.path : "../.agents/skills"))
      default: break
      }
      if ["file", "agents-file", "reverse", "outside", "agents-outside", "claude"].contains(kind) {
        try git(f.repo, "add", "-A")
        try git(f.repo, "commit", "-qm", "layout")
      }
      let project = Project(name: "Project", path: path)
      try f.store.choose(f.refresh(), scope: SkillScope(projects: [project.id]))
      func refresh() throws -> SkillRow {
        guard let row = try f.store.refresh(projects: [project], threads: [])[project.id]?.first else { throw SkillProblem("No skill") }
        return row
      }
      let row = try refresh()
      if ["file", "agents-file", "reverse", "outside", "agents-outside"].contains(kind) {
        t.expect(row.issues.contains { $0.message.contains("link") || $0.message.contains("file") }, kind)
        return
      }
      if kind == "negate" {
        t.expect(!(try String(contentsOf: f.exclude, encoding: .utf8)).contains("Walrus"))
      } else {
        t.expect(f.fm.fileExists(atPath: path + "/.claude/skills/demo/SKILL.md"), kind)
        t.expect(row.issues.isEmpty, kind + String(describing: row.issues.map(\.message)))
      }
      if kind == "later" {
        try f.fm.removeItem(at: skills)
        try f.fm.createSymbolicLink(atPath: skills.path, withDestinationPath: "../.agents/skills")
      }
      if kind == "removed" { try f.fm.removeItem(at: f.repo.appendingPathComponent(".git")) }
      try f.store.choose(row, scope: SkillScope())
      _ = try refresh()
      t.expect(!f.fm.fileExists(atPath: path + "/.agents/skills/demo"), kind)
    }
  }
}

func skillGitReviewTests(_ t: T) throws {
  try withDirectory("saved-copy") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    // Model the ignored-files parent Git records for an all-files stash.
    // Use plumbing only, in this disposable repository.
    func object(_ args: [String]) throws -> String {
      let result = Shell.run(["git", "-c", "user.name=T", "-c", "user.email=t@example.com",
        "-c", "commit.gpgSign=false"] + args, cwd: f.repo.path)
      guard result.ok else { throw GitError(result.stderr) }
      return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    try git(f.repo, "add", "-f", ".agents", ".claude")
    let tree = try object(["write-tree"])
    let saved = try object(["commit-tree", tree, "-m", "ignored"])
    let index = try object(["commit-tree", "HEAD^{tree}", "-m", "index"])
    let stash = try object(["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-p", index, "-p", saved, "-m", "fixture"])
    try git(f.repo, "update-ref", "refs/stash", stash)
    try git(f.repo, "read-tree", "HEAD")
    try f.fm.removeItem(at: f.copy)
    try f.fm.removeItem(at: f.link)
    t.expect(try f.refresh().issues.contains { $0.message.contains("stash") })
    t.expect(!f.fm.fileExists(atPath: f.copy.path))
    try git(f.repo, "update-ref", "-d", "refs/stash")
    _ = try f.refresh()
    t.eq(f.store.verifiedPaths(in: f.repo.path).count, 2)
  }
  try withDirectory("fallback") { base in
    let f = try SkillFixture(base)
    try f.add()
    let path = base.path + "/linked"
    try git(f.repo, "worktree", "add", "-qb", "linked", path)
    let sibling = Project(name: "Sibling", path: path)
    _ = try f.store.refresh(projects: [f.project, sibling], threads: [])
    let skills = path + "/.claude/skills"
    t.eq(try f.fm.contentsOfDirectory(atPath: skills), [])
    try f.fm.removeItem(atPath: skills)
    try f.store.beforeLaunch(ThreadInfo(projectID: sibling.id, agent: "test", cwd: path), project: sibling)
    t.eq(try f.fm.contentsOfDirectory(atPath: skills), [])
    t.expect(!f.fm.fileExists(atPath: path + "/.agents/skills/demo"))
  }
  for kind in ["sibling", "tracked", "deleted", "offline", "undo", "partial", "legacy"] {
    try withDirectory("shared") { base in
      let f = try SkillFixture(base)
      try f.add()
      let wt = try Git.addWorktree(from: f.repo.path, newBranch: "topic", root: "sibling").get()
      let state = f.store.directory.appendingPathComponent("project-skills.json")
      let other = Project(name: "Other", path: wt.path)
      let row = try f.refresh()
      switch kind {
      case "sibling":
        let projects = [f.project, other]
        _ = try f.store.refresh(projects: projects, threads: [])
        try skillWrite(URL(fileURLWithPath: wt.path + "/.agents/skills/demo/SKILL.md"), "mine")
        let rows = try f.store.refresh(projects: projects, threads: [])
        t.expect(rows[f.project.id]?.first?.issues.isEmpty == false)
        t.expect(Shell.run(["git", "status", "--porcelain"], cwd: wt.path).stdout.contains(".agents"))
        t.expect(!f.fm.fileExists(atPath: f.copy.path))
      case "tracked":
        try git(f.repo, "add", "-f", ".agents")
        try git(f.repo, "commit", "-qm", "own")
        try f.store.choose(row, scope: SkillScope())
        t.expect(try f.refresh().issues.isEmpty)
        t.expect(f.fm.fileExists(atPath: f.copy.path))
        t.expect(!(try String(contentsOf: f.exclude, encoding: .utf8)).contains("Walrus"))
      case "deleted":
        try git(f.repo, "worktree", "remove", wt.path)
        _ = try f.refresh()
        t.expect(!String(decoding: try Data(contentsOf: state), as: UTF8.self).replacingOccurrences(of: "\\/", with: "/").contains(wt.path))
      case "offline":
        let away = base.path + "/away"
        try f.fm.moveItem(atPath: wt.path, toPath: away)
        try f.store.choose(row, scope: SkillScope())
        _ = try f.refresh()
        t.expect(try String(contentsOf: f.exclude, encoding: .utf8).contains("Walrus"))
        try f.fm.moveItem(atPath: away, toPath: wt.path)
        _ = try f.refresh()
        t.expect(!f.fm.fileExists(atPath: wt.path + "/.agents/skills/demo"))
      case "undo":
        t.expect(try Git.discardUnusedWorktree(wt, skills: f.store).get() == ())
      case "partial":
        typealias Object = [String: Any]
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as! Object
        var records = json["copies"] as! [Object]
        guard let index = records.firstIndex(where: { $0["path"] as? String == Git.canonicalPath(f.repo.path) }) else { return t.fail("missing copy") }
        let id = UUID()
        records[index]["staging"] = id.uuidString
        let stage = f.repo.appendingPathComponent(".git/walrus-skill-" + id.uuidString)
        try f.fm.moveItem(at: f.copy, to: stage)
        try f.fm.removeItem(at: stage.appendingPathComponent("SKILL.md"))
        json["copies"] = records
        try JSONSerialization.data(withJSONObject: json).write(to: state)
        _ = try f.refresh()
        t.expect(!f.fm.fileExists(atPath: stage.path))
        t.expect(f.fm.fileExists(atPath: f.copy.path))
      default:
        let root = base.appendingPathComponent(".agents/skills")
        let dir = SubagentSkill.globalSkillDir(root: root)
        let bundle = base.appendingPathComponent("Test.app/Contents/Resources/walrus-subagents/SKILL.md")
        try skillWrite(bundle, "bundled")
        try skillWrite(dir.appendingPathComponent("SKILL.md"), SubagentSkill.skillMarkdown)
        try skillWrite(dir.appendingPathComponent(".DS_Store"), "extra")
        try SubagentSkill.installGlobalSkill(root: root, bundledFile: bundle)
        t.eq(try String(contentsOf: dir.appendingPathComponent("SKILL.md"), encoding: .utf8), "bundled")
        let backups = root.deletingLastPathComponent().appendingPathComponent("walrus-skill-backups")
        let kept = try f.fm.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
        t.expect(kept.contains { (try? Data(contentsOf: $0.appendingPathComponent(".DS_Store"))) == Data("extra".utf8) })
        try f.fm.removeItem(at: dir)
        try skillWrite(dir, "mine")
        t.expect(try SubagentSkill.installGlobalSkill(root: root, bundledFile: bundle) == ())
      }
    }
  }
}

func skillSpeedTests(_ t: T) throws {
  try withDirectory("speed") { base in
    let f = try SkillFixture(base)
    for i in 0..<4 {
      let file = base.appendingPathComponent("test.md")
      try skillWrite(file, skillMarkdown("demo-\(i)"))
      try f.store.add(SkillImport(url: file), to: f.project.id)
    }
    for i in 0..<25 { try git(f.repo, "worktree", "add", "-qb", "topic\(i)", f.repo.path + ".worktrees/topic\(i)") }
    _ = try f.refresh()
    let trace = base.appendingPathComponent("trace")
    let process = Process()
    process.executableURL = Bundle.main.executableURL
    process.arguments = ["--refresh-skills", base.path, f.project.id.uuidString]
    var env = ProcessInfo.processInfo.environment
    env["GIT_TRACE2_EVENT"] = trace.path
    process.environment = env
    let start = Date()
    try process.run()
    _ = spin(4) { f.fm.fileExists(atPath: trace.path) }
    let launch = Date()
    try f.store.beforeLaunch(ThreadInfo(projectID: f.project.id, agent: "test", cwd: f.repo.path), project: f.project)
    let elapsed = Date().timeIntervalSince(launch)
    process.waitUntilExit()
    t.eq(process.terminationStatus, 0)
    let count = try String(contentsOf: trace, encoding: .utf8).split(separator: "\n").filter { $0.contains(#""event":"start""#) }.count
    print("  26 checkouts, \(count) Git commands, \(Date().timeIntervalSince(start))s with launch \(elapsed)s")
    t.expect((1...104).contains(count))
    t.expect(elapsed < 1)
  }
}

func skillRefreshChild() throws {
  let base = URL(fileURLWithPath: CommandLine.arguments[2])
  var project = Project(name: "Main", path: base.path + "/main")
  project.id = UUID(uuidString: CommandLine.arguments[3])!
  let store = SkillStore(directory: base.appendingPathComponent("support"))
  let rows = try store.refresh(projects: [project], threads: [])
  guard rows[project.id]?.count == 4, rows[project.id]?.allSatisfy({ $0.issues.isEmpty }) == true else { exit(1) }
  exit(0)
}

/// Opt in with an empty, disposable, small volume. Never fill the startup disk.
func skillVolumeTests(_ t: T) throws {
  guard let volume = ProcessInfo.processInfo.environment["WALRUS_SKILLS_TEST_VOLUME"] else { return }
  try withDirectory("volume") { base in
    let f = try SkillFixture(base)
    var here = stat(), disk = stat()
    guard stat(base.path, &here) == 0, stat(volume, &disk) == 0, disk.st_dev != here.st_dev,
      let capacity = try f.fm.attributesOfFileSystem(forPath: volume)[.systemSize] as? NSNumber, capacity.intValue <= 128 * 1024 * 1024
    else { return t.fail("Expected a separate disposable volume up to 128 MiB") }
    let dir = URL(fileURLWithPath: volume).appendingPathComponent(UUID().uuidString)
    try f.fm.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? f.fm.removeItem(at: dir) }
    try f.add()
    let wt = dir.appendingPathComponent("other")
    try git(f.repo, "worktree", "add", "-qb", "elsewhere", wt.path)
    let thread = ThreadInfo(projectID: f.project.id, agent: "test", cwd: wt.path, isWorktree: true)
    _ = try f.refresh([thread])
    t.eq(f.store.verifiedPaths(in: wt.path).count, 2)
    let plain = dir.appendingPathComponent("plain")
    try f.fm.createDirectory(at: plain, withIntermediateDirectories: false)
    let project = Project(name: "Plain", path: plain.path)
    try f.store.choose(f.refresh([thread]), scope: SkillScope(all: true))
    try Data(repeating: 3, count: 12 * 1024 * 1024).write(to: f.original.deletingLastPathComponent().appendingPathComponent("asset"))
    let space = try f.fm.attributesOfFileSystem(forPath: dir.path)[.systemFreeSize] as! NSNumber
    let fill = dir.appendingPathComponent("fill")
    try Data(repeating: 1, count: max(0, space.intValue - 4 * 1024 * 1024)).write(to: fill)
    func run() throws -> [UUID: [SkillRow]] {
      try f.store.refresh(projects: [project, f.project], threads: [thread])
    }
    for _ in 0..<2 { t.expect(try run()[project.id]?.first?.issues.isEmpty == false) }
    try f.fm.removeItem(at: fill)
    t.expect(try run()[project.id]?.first?.issues.isEmpty == true)
    t.expect(!(try f.fm.contentsOfDirectory(atPath: plain.path)).contains { $0.hasPrefix("walrus-") })
    t.eq(f.store.verifiedPaths(in: wt.path).count, 2)
    // Saved files cross to the support folder's disk and back again.
    Git.configureRemovalRecovery(beside: f.store.directory.appendingPathComponent("state.json"))
    defer { Git.configureRemovalRecovery(beside: f.fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
    let output = wt.appendingPathComponent(".agents/skills/demo/output/result.txt")
    try skillWrite(output, "result")
    _ = try Git.removeWorktreeKeepingThreads(path: Git.canonicalPath(wt.path)).get()
    let saved = try run()[f.project.id]?.first?.issues.first(where: \.output)
    t.eq(saved.flatMap { try? String(contentsOfFile: $0.path + "/output/result.txt", encoding: .utf8) }, "result")
    _ = try Git.recreateWorktree(repo: f.repo.path, path: Git.canonicalPath(wt.path), branch: "elsewhere").get()
    _ = try run()
    t.eq(try String(contentsOf: output, encoding: .utf8), "result")
  }
}
