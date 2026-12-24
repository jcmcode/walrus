import Foundation
import WalrusCore

func skillScopeTests(_ t: T) throws {
  try withDirectory("scope") { base in
    let f = try SkillFixture(base)
    let plain = base.appendingPathComponent("plain")
    let future = Project(name: "Future", path: plain.path)
    try f.fm.createDirectory(at: plain, withIntermediateDirectories: false)
    try skillWrite(f.original, skillMarkdown("demo"))
    let row = try f.refresh()
    t.eq(row.scope, nil)
    t.expect(!f.fm.fileExists(atPath: f.copy.path))
    var scope = SkillScope(all: true)
    scope.set(f.second.id, false)
    try f.store.choose(row, scope: scope)
    let home = base.appendingPathComponent("home")
    try skillWrite(home.appendingPathComponent(".agents/skills/private/SKILL.md"), "personal")
    try skillWrite(plain.appendingPathComponent(".claude/skills/local/SKILL.md"), "local")
    let rows = try f.store.refresh(projects: [f.project, f.second, future], threads: [], home: home.path)
    t.eq(rows[future.id]?.compactMap(\.source), ["Project · .claude", "Home · .agents"])
    t.expect(f.fm.fileExists(atPath: f.copy.path))
    t.expect(!f.fm.fileExists(atPath: f.other.appendingPathComponent(".agents").path))
    let placed = plain.appendingPathComponent(".agents/skills/demo/SKILL.md")
    t.expect(f.fm.fileExists(atPath: placed.path), rows[future.id]?.first?.issues.map(\.message).joined() ?? "")
    _ = try f.store.refresh(projects: [], threads: [], complete: false)
    t.expect(f.fm.fileExists(atPath: placed.path))
    _ = try f.store.refresh(projects: [future], threads: [])
    t.expect(!f.fm.fileExists(atPath: f.copy.path))
    t.expect(f.fm.fileExists(atPath: placed.path))
    t.expect(!f.fm.fileExists(atPath: home.appendingPathComponent(".agents/skills/demo").path))
    t.expect(!(try String(contentsOf: f.exclude, encoding: .utf8)).contains("Walrus"))
    if let row = try f.store.refresh(projects: [future], threads: [])[future.id]?.first {
      try f.store.choose(row, scope: nil)
      _ = try f.store.refresh(projects: [future], threads: [])
      t.expect(!f.fm.fileExists(atPath: placed.path))
      t.expect(!f.fm.fileExists(atPath: f.original.path))
    } else { t.fail("no library row") }
    let data = Data("{\"projects\":[\"bad\",\"\(future.id)\"],\"all\":12}".utf8)
    t.eq(try JSONDecoder().decode(SkillScope.self, from: data), SkillScope(projects: [future.id]))
  }
}

func skillSafetyTests(_ t: T) throws {
  for obstacle in [".agents", ".claude/skills", ".agents/skills", ".claude/skills/demo", ".git/info/exclude"] {
    try withDirectory("links") { base in
      let f = try SkillFixture(base)
      try f.add()
      let url = f.repo.appendingPathComponent(obstacle)
      let outside = base.appendingPathComponent("outside")
      try f.fm.createDirectory(at: outside, withIntermediateDirectories: true)
      try f.fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      if url == f.exclude { try f.fm.removeItem(at: url) }
      try f.fm.createSymbolicLink(at: url, withDestinationURL: outside)
      t.expect(!(try f.refresh()).issues.isEmpty, obstacle)
      t.eq(try f.fm.contentsOfDirectory(atPath: outside.path), [])
      t.expect(!f.fm.fileExists(atPath: f.copy.appendingPathComponent("SKILL.md").path))
      t.eq(try f.fm.destinationOfSymbolicLink(atPath: url.path), outside.path)
    }
  }
  try withDirectory("negation") { base in
    let f = try SkillFixture(base)
    try f.add()
    try skillWrite(f.repo.appendingPathComponent(".gitignore"), "*\n!*/\n!*.swift\n")
    try skillWrite(f.store.library.appendingPathComponent("demo/example.swift"), "test")
    t.expect(!(try f.refresh()).issues.isEmpty)
    t.expect(!f.fm.fileExists(atPath: f.copy.path))
    f.clean(t, f.repo)
  }
  try withDirectory("tracked") { base in
    let f = try SkillFixture(base)
    try f.add()
    let file = f.copy.appendingPathComponent("SKILL.md")
    try skillWrite(file, "repo")
    t.expect(!(try f.refresh()).issues.isEmpty)
    t.eq(try String(contentsOf: file, encoding: .utf8), "repo")
    try git(f.repo, "add", "-f", ".agents")
    try git(f.repo, "commit", "-qm", "track")
    try f.fm.removeItem(at: f.copy)
    t.expect(!(try f.refresh()).issues.isEmpty)
    try git(f.repo, "add", "-u")
    t.expect(!(try f.refresh()).issues.isEmpty)
    t.expect(!f.fm.fileExists(atPath: f.copy.path))
    t.expect(!(try String(contentsOf: f.exclude, encoding: .utf8)).contains("Walrus"))
  }
  try withDirectory("replaced") { base in
    let f = try SkillFixture(base)
    try f.add()
    let row = try f.refresh()
    try f.fm.moveItem(at: f.copy, to: base.appendingPathComponent("moved"))
    try skillWrite(f.copy.appendingPathComponent("SKILL.md"), skillMarkdown("demo"))
    try f.store.choose(row, scope: SkillScope())
    _ = try f.refresh()
    t.expect(f.fm.fileExists(atPath: f.copy.path), "deleted a folder Walrus didn't make")
    t.expect(f.fm.fileExists(atPath: base.path + "/moved/SKILL.md"))
    t.eq(f.store.verifiedPaths(in: f.repo.path), [])
  }
  try withDirectory("managed") { base in
    let f = try SkillFixture(base)
    try f.add()
    let path = f.repo.path + ".worktrees/orphan"
    try git(f.repo, "worktree", "add", "-qb", "orphan", path)
    let row = try f.refresh()
    t.expect(row.issues.isEmpty, row.issues.map(\.message).joined())
    t.eq(f.store.verifiedPaths(in: path).count, 2)
    try git(f.repo, "worktree", "remove", path)
    try git(f.repo, "worktree", "add", path, "orphan")
    let child = ThreadInfo(projectID: f.project.id, agent: "codex", title: "recreated", cwd: path, isWorktree: true)
    try f.store.beforeLaunch(child, project: f.project)
    t.eq(f.store.verifiedPaths(in: path).count, 2)
    try f.store.choose(row, scope: SkillScope())
    _ = try f.refresh()
    f.clean(t, URL(fileURLWithPath: path))
    t.expect(!(try String(contentsOf: f.exclude, encoding: .utf8)).contains("Walrus"))
  }
  try withDirectory("recovery") { base in
    let f = try SkillFixture(base)
    try f.add()
    let row = try f.refresh()
    try f.fm.removeItem(at: f.link)
    try f.fm.removeItem(at: f.exclude)
    t.expect((try f.refresh()).issues.isEmpty)
    t.eq(f.store.verifiedPaths(in: f.repo.path).count, 2)
    f.clean(t, f.repo)
    try skillWrite(f.copy.appendingPathComponent("extra"), "user")
    try f.store.choose(row, scope: SkillScope())
    let kept = try f.refresh()
    guard let output = kept.issues.first(where: \.output) else { return t.fail("missing saved files") }
    t.eq(try String(contentsOfFile: output.path + "/extra", encoding: .utf8), "user")
    _ = try f.refresh()
    t.expect(!f.fm.fileExists(atPath: f.copy.path))
    f.clean(t, f.repo)
  }
}

func skillRecoveryTests(_ t: T) throws {
  try withDirectory("receipt") { base in
    let f = try SkillFixture(base)
    try f.add()
    let before = try f.refresh()
    let file = base.appendingPathComponent("support/project-skills.json")
    typealias Object = [String: Any]
    func state() throws -> Object {
      guard let data = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Object else {
        throw SkillProblem("Missing state")
      }
      return data
    }
    let initial = try state()
    let replacement = base.appendingPathComponent("revised.md")
    try skillWrite(replacement, skillMarkdown("demo", "New original"))
    try f.store.add(SkillImport(url: replacement), to: f.second.id, replacing: before.hash)
    let after = try f.refresh()
    t.eq(after.scope?.projects, [f.project.id, f.second.id])
    var interrupted = try state()
    guard var receipt = (initial["copies"] as? [Object])?.first,
      let new = (interrupted["copies"] as? [Object])?.first(where: { ($0["path"] as? String) == Git.canonicalPath(f.repo.path) }) else {
      return t.fail("Missing receipt")
    }
    // Simulate quitting after an exchange and before saving its new receipt.
    receipt["pending"] = new["copy"]
    receipt["staging"] = UUID().uuidString
    interrupted["copies"] = [receipt] + ((interrupted["copies"] as? [Object]) ?? []).filter { ($0["path"] as? String) != Git.canonicalPath(f.repo.path) }
    try JSONSerialization.data(withJSONObject: interrupted).write(to: file)
    t.expect((try f.refresh()).issues.isEmpty)
    t.eq(f.store.verifiedPaths(in: f.repo.path).count, 2)
    let copy = f.copy.appendingPathComponent("SKILL.md")
    t.eq(try Data(contentsOf: copy), try Data(contentsOf: replacement))
    let path = base.appendingPathComponent("plain")
    try f.fm.createDirectory(at: path, withIntermediateDirectories: false)
    let future = Project(name: "Other", path: path.path)
    try f.store.choose(after, scope: SkillScope(all: true))
    _ = try f.store.refresh(projects: [future], threads: [], complete: false, removed: [f.project.id])
    t.expect(!f.fm.fileExists(atPath: copy.path))
    t.expect(f.fm.fileExists(atPath: path.appendingPathComponent(".agents/skills/demo/SKILL.md").path))
  }
}

func skillHostTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    let f = try SkillFixture(rig.dir)
    try f.add()
    let capture = rig.dir.appendingPathComponent("at-start")
    let script = """
      import os
      open(\(String(reflecting: capture.path)), "w").write(str(os.path.isfile(".claude/skills/demo/SKILL.md")))
      """ + "\n" + fakeAgentScript
    try script.write(to: rig.script, atomically: true, encoding: .utf8)
    let spec = AgentSpec(id: "fake", name: "Test", command: [rig.python, rig.script.path, rig.dir.appendingPathComponent("pid").path])
    var config = WalrusConfig()
    config.agents = [spec]
    config.browserEnabled = false
    config.subagentsEnabled = false
    let store = makeStore(in: f.store.directory)
    let thread = ThreadInfo(projectID: f.project.id, agent: spec.id, cwd: f.repo.path)
    store.seed(f.project, [thread])
    store.flush()
    for legacy in [true, false] {
      let client = try SessionHostClient(helper: Bundle.main.executableURL!, store: store,
        handoffs: rig.dir.appendingPathComponent("hosts"), bridgePath: "/tmp/walrus-skills-\(UUID()).sock",
        guiBuild: "test", hostFeatures: legacy ? [] : nil)
      defer { try? client.quit() }
      let session = client.session(thread, spec: spec, cached: [])
      client.sessionForDelivery = { _ in session }
      try client.start()
      try client.configure(config, projects: [])
      // AppModel.projects.didSet queues host/config before a new chat.
      client.configureAsync(config, projects: [f.project]) { error in t.expect(error == nil) }
      client.startDrain()
      t.eq(client.supports(.projectSkills), !legacy)
      session.connect()
      guard rig.wait(12, { session.isConnected }) else { return t.fail(session.lastError ?? "connection failed") }
      t.eq(try String(contentsOf: capture, encoding: .utf8), legacy ? "False" : "True")
    }
    try f.fm.removeItem(at: f.link)
    let direct = ThreadSession(thread: thread, spec: spec)
    defer { direct.terminateNow() }
    direct.projectSkills = (f.store, f.project)
    direct.connect()
    t.expect(rig.wait { direct.isConnected })
    t.eq(try String(contentsOf: capture, encoding: .utf8), "True")
    t.eq(f.store.verifiedPaths(in: f.repo.path).count, 2)
  }
}
