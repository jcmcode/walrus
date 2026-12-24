import Foundation
import WalrusCore

private let copyPath = "/.agents/skills/demo"
private let linkPath = "/.claude/skills/demo"
private func present(_ path: String) -> Bool { access(path, F_OK) == 0 }
private func chat(_ project: Project, _ path: String) -> ThreadInfo {
  ThreadInfo(projectID: project.id, agent: "test", cwd: path, isWorktree: project.path != path)
}

func skillRaceChild() throws -> Never {
  let args = CommandLine.arguments
  let base = URL(fileURLWithPath: args[2])
  var project = Project(name: "Main", path: base.path + "/main")
  project.id = UUID(uuidString: args[3])!
  let store = SkillStore(directory: base.appendingPathComponent("support"))
  let paths = Array(args.dropFirst(5))
  let index = Int(args[4])!
  try skillWrite(base.appendingPathComponent("ready\(index)"), "")
  guard spin(10, until: { present(base.path + "/go") }) else { exit(8) }
  do {
    if index < 0 {
      let rows = try store.refresh(projects: [project], threads: paths.map { chat(project, $0) })
      let issues = rows[project.id]?.first?.issues ?? []
      for issue in issues { print("Refresh reported", issue.path, issue.message) }
      exit(rows[project.id]?.first?.issues.isEmpty == true ? 0 : 2)
    }
    let path = paths[index]
    try store.beforeLaunch(chat(project, path), project: project)
    let missing = !present(path + linkPath + "/SKILL.md") || !present(path + copyPath + "/SKILL.md")
    let warning = store.warning(for: project.id)
    if let warning { print("Launch reported", path, warning) }
    exit((missing ? 1 : 0) + (warning == nil ? 0 : 2))
  } catch { print(error); exit(index < 0 ? 2 : 3) }
}

/// Independent processes share the initial selection but no receipts, checkout
/// locks or Git exclusions. Check at launch return, before a refresh can heal it.
func skillRaceTests(_ t: T) throws {
  let long = ProcessInfo.processInfo.environment["WALRUS_SKILLS_RACE"] == "1"
  for count in [1, 4, 2] {
    var rounds = 0, missing = 0, warnings = 0, exposed = 0
    let end = Date().addingTimeInterval(long ? 60 : 0)
    repeat {
      try withDirectory("race") { base in
        let f = try SkillFixture(base)
        try f.add()
        var paths = [String]()
        for i in 0..<count {
          let path = base.path + "/w\(i)"
          try git(f.repo, "worktree", "add", "-qb", "w\(i)", path)
          paths.append(path)
        }
        let indices = (count == 4 ? 0 : -1)..<count
        let children = try indices.map { index in
          let process = Process()
          process.executableURL = Bundle.main.executableURL
          process.arguments = ["--skills-race", base.path, f.project.id.uuidString, String(index)] + paths
          try process.run()
          return process
        }
        t.expect(spin(10) { indices.allSatisfy { present(base.path + "/ready\($0)") } })
        try skillWrite(base.appendingPathComponent("go"), "")
        var visible = false
        while children.contains(where: \.isRunning) {
          if (paths + [f.repo.path]).contains(where: { present($0 + copyPath + "/SKILL.md") }),
            let rules = try? String(contentsOf: f.exclude, encoding: .utf8),
            !rules.contains(copyPath) || !rules.contains(linkPath) { visible = true }
          usleep(1000)
        }
        var warned = false
        for child in children {
          child.waitUntilExit()
          t.expect(child.terminationReason == .exit && (0...3).contains(child.terminationStatus))
          if child.terminationStatus & 1 != 0 { missing += 1 }
          if child.terminationStatus & 2 != 0 { warned = true }
        }
        if warned { warnings += 1 }
        if visible { exposed += 1 }
        for path in paths { f.clean(t, URL(fileURLWithPath: path)) }
        f.clean(t, f.repo)
      }
      rounds += 1
    } while Date() < end
    print("  R \(count) launches, \(rounds) rounds, \(missing) missing, \(warnings) warned, \(exposed) exposed")
    t.eq(missing, 0)
    t.eq(warnings, 0)
    t.eq(exposed, 0)
  }
}

private typealias JSON = [String: Any]
private extension SkillFixture {
  var settings: URL { store.directory.appendingPathComponent("project-skills.json") }
  func off(_ t: T, _ path: String) {
    t.expect(!present(path + copyPath), path)
    t.expect((try? fm.destinationOfSymbolicLink(atPath: path + linkPath)) == nil, path)
  }
}

func skillRecordTests(_ t: T) throws {
  for kind in ["U1", "U2", "U3", "U7", "U5", "C2d", "remove", "remove-damaged"] {
    try withDirectory(kind) { base in
      let f = try SkillFixture(base)
      try f.add()
      _ = try f.refresh()
      var state = try JSONSerialization.jsonObject(with: Data(contentsOf: f.settings)) as! JSON
      var copies = state["copies"] as! [JSON]
      switch kind {
      case "U1": state["scopes"] = ["demo": ["all": true, "future": 7]]
      case "U2": copies[0]["future"] = "value"
      case "U3":
        copies.append(["name": "demo", "path": f.other.path, "future": "unknown"])
      case "U5":
        copies[0]["linkStage"] = ["id": UUID().uuidString, "parent": f.store.directory.path + "/skill-copies"]
        try f.fm.removeItem(at: f.store.directory.appendingPathComponent("skill-copies"))
      default: state["scopes"] = ["demo": "invalid"]
      }
      state["copies"] = copies
      try JSONSerialization.data(withJSONObject: state).write(to: f.settings)
      if kind.contains("damaged") || kind == "C2d" {
        try skillWrite(f.copy.appendingPathComponent("output/story.txt"), "my output")
        try skillWrite(f.settings, "{")
        _ = try? f.refresh()
      }
      let row = try f.refresh()
      t.expect(present(f.copy.path), kind)
      if kind == "U3" {
        t.eq(try f.store.checkedPaths(in: f.repo.path).count, 2)
        t.eq(f.store.warning(for: f.project.id), nil)
      }
      if kind == "U5" {
        try skillWrite(f.original, skillMarkdown("demo", "new"))
        t.expect(try f.refresh().issues.isEmpty)
        t.eq(try Data(contentsOf: f.copy.appendingPathComponent("SKILL.md")), try Data(contentsOf: f.original))
      }
      if kind == "C2d" {
        try f.store.choose(row, scope: SkillScope(projects: [f.project.id]))
        t.eq(try f.refresh().issues.count, 0)
        t.eq(f.store.verifiedPaths(in: f.repo.path).count, 2)
      }
      try f.store.choose(f.refresh(), scope: kind.hasPrefix("remove") ? nil : SkillScope())
      let text = try String(contentsOf: f.settings, encoding: .utf8)
      if ["U1", "U2", "U3"].contains(kind) { t.expect(text.contains("future")) }
      t.expect(!text.contains("invalid"))
      let result = try f.store.refresh(projects: [f.project, f.second], threads: [])
      if kind.contains("damaged") || kind == "C2d" {
        t.expect(result[f.project.id]?.flatMap(\.issues).contains { $0.output && present($0.path + "/output/story.txt") } == true)
      }
      f.off(t, f.repo.path)
      t.expect(!String(decoding: try Data(contentsOf: f.exclude), as: UTF8.self).contains("Walrus"))
      t.eq(f.store.warning(for: f.project.id), nil)
    }
  }
  try withDirectory("retry-exclude") { base in
    let f = try SkillFixture(base)
    try f.add()
    let row = try f.refresh()
    let good = try Data(contentsOf: f.exclude)
    try skillWrite(f.exclude, "# >>> Walrus project skills\nbroken")
    try f.store.choose(row, scope: SkillScope())
    t.expect(try f.refresh().issues.isEmpty == false)
    f.off(t, f.repo.path)
    try good.write(to: f.exclude)
    t.expect(try f.refresh().issues.isEmpty)
    t.expect(!String(decoding: try Data(contentsOf: f.exclude), as: UTF8.self).contains("Walrus"))
  }
  // V4, a copy brought into another clone by hand, is the user's: see skillHandMovedTests.
  for kind in ["V1", "V2", "V5", "G5"] {
    try withDirectory(kind) { base in
      let f = try SkillFixture(base)
      try f.add()
      let tree = try Git.addWorktree(from: f.repo.path, newBranch: "topic", root: "sibling").get()
      _ = try f.refresh()
      let moved = base.appendingPathComponent("moved")
      var project = f.project, path = f.repo.path
      switch kind {
      case "V1":
        for url in [f.copy, f.link] {
          let backup = base.appendingPathComponent(UUID().uuidString)
          try f.fm.moveItem(at: url, to: backup)
          try f.fm.copyItem(at: backup, to: url)
        }
      case "V2":
        try git(f.repo, "worktree", "move", tree.path, moved.path)
        path = moved.path
      case "V5":
        try git(f.repo, "worktree", "remove", tree.path)
        try f.fm.moveItem(at: f.repo, to: moved)
        path = moved.path
        project = Project(name: "Again", path: path)
      default:
        let stash = Shell.run(["git", "-c", "user.name=T", "-c", "user.email=t@example.com",
          "stash", "push", "-a"], cwd: f.repo.path)
        guard stash.ok else { throw GitError(stash.stderr) }
        // Some Git versions leave the ignored files on disk after stashing.
        if present(f.copy.path) { try f.fm.removeItem(at: f.copy) }
        if (try? f.fm.destinationOfSymbolicLink(atPath: f.link.path)) != nil { try f.fm.removeItem(at: f.link) }
        try git(f.repo, "stash", "pop")
      }
      let projects = [project, f.second]
      let row = try f.store.refresh(projects: projects, threads: [])[project.id]!.first!
      try f.store.choose(row, scope: SkillScope(all: true))
      let on = try f.store.refresh(projects: projects, threads: [])[project.id]!.first!
      t.eq(f.store.verifiedPaths(in: path).count, 2)
      t.expect(present(project.path + copyPath))
      f.clean(t, URL(fileURLWithPath: path))
      try f.store.choose(on, scope: SkillScope())
      _ = try f.store.refresh(projects: projects, threads: [])
      f.off(t, path)
    }
  }
}

func skillSiblingTests(_ t: T) throws {
  for kind in ["A1", "A1b", "A2", "A3"] {
    try withDirectory(kind) { base in
      let f = try SkillFixture(base)
      try f.add()
      let a = try Git.addWorktree(from: f.repo.path, newBranch: "a", root: "sibling").get()
      let b = try Git.addWorktree(from: f.repo.path, newBranch: "b", root: "sibling").get()
      _ = try f.refresh()
      let bad = URL(fileURLWithPath: b.path)
      try f.fm.removeItem(at: bad.appendingPathComponent(".claude"))
      if kind == "A1" || kind == "A2" {
        try f.fm.removeItem(atPath: b.path + copyPath)
        try skillWrite(bad.appendingPathComponent(".agents/skills/demo/SKILL.md"), "personal")
      } else if kind == "A1b" {
        try skillWrite(bad.appendingPathComponent(".claude"), "mine")
      } else {
        try f.fm.createDirectory(atPath: b.path + "/.claude", withIntermediateDirectories: true)
        try f.fm.createSymbolicLink(atPath: b.path + "/.claude/skills", withDestinationPath: f.other.path)
      }
      if kind == "A2" { try skillWrite(f.copy.appendingPathComponent("SKILL.md"), skillMarkdown("demo", "edited")) }
      try f.store.beforeLaunch(chat(f.project, a.path), project: f.project)
      f.clean(t, f.repo)
      t.expect(present(a.path + copyPath))
      t.expect(present(f.copy.path))
      let row = try f.refresh()
      t.expect(row.issues.filter { $0.path == b.path && $0.message.contains("precedence") }.count <= 1)
      if ["A1", "A2"].contains(kind) {
        t.expect(Shell.run(["git", "status", "--porcelain"], cwd: b.path).stdout.contains(".agents"))
        t.eq(try String(contentsOfFile: b.path + copyPath + "/SKILL.md", encoding: .utf8), "personal")
        try f.fm.removeItem(atPath: b.path + copyPath)
      } else {
        t.expect(present(f.copy.path) && present(a.path + copyPath))
        try f.fm.removeItem(atPath: b.path + "/.claude")
      }
      f.clean(t, f.repo)
      _ = try f.refresh()
      t.eq(f.store.warning(for: f.project.id), nil)
      t.expect(present(f.copy.path))
    }
  }
  try withDirectory("A4") { base in
    let f = try SkillFixture(base)
    try f.add()
    try skillWrite(f.exclude, ".claude/\n")
    try skillWrite(f.repo.appendingPathComponent(".claude/skills/mine/SKILL.md"), skillMarkdown("mine"))
    let a = try Git.addWorktree(from: f.repo.path, newBranch: "topic", root: "sibling").get()
    let b = base.path + "/ext"
    try git(f.repo, "worktree", "add", "-qb", "ext", b)
    let ext = Project(name: "Ext", path: b)
    let projects = [f.project, ext]
    let row = try f.store.refresh(projects: projects, threads: [])[f.project.id]!.first!
    for path in [a.path, b] {
      t.expect(present(path + "/.claude/skills/mine/SKILL.md"))
      f.clean(t, URL(fileURLWithPath: path))
    }
    f.off(t, b)
    t.eq(f.store.verifiedPlacedFiles(in: b), [".claude/skills/mine"])
    _ = try f.store.refresh(projects: [f.project], threads: [])
    t.expect(!present(b + "/.claude"))
    _ = try f.store.refresh(projects: projects, threads: [])
    try f.store.choose(row, scope: SkillScope())
    _ = try f.store.refresh(projects: projects, threads: [])
    for path in [a.path, b] {
      t.expect(!present(path + "/.claude"))
      t.expect(!present(path + "/.agents"))
    }
    t.expect(present(f.repo.path + "/.claude/skills/mine/SKILL.md"))
  }
  try withDirectory("A5") { base in
    let f = try SkillFixture(base)
    try f.add()
    let pkg = Project(name: "pkg", path: f.repo.path + "/pkg")
    try f.fm.createDirectory(atPath: pkg.path, withIntermediateDirectories: true)
    let rows = try f.store.refresh(projects: [f.project, pkg], threads: [])
    for project in [f.project, pkg] {
      t.expect(rows[project.id]?.first?.issues.contains { $0.message.contains("visible") } == true)
    }
  }
}

func skillSavedTests(_ t: T) throws {
  for kind in ["A6", "removed", "A7", "O1", "O1b", "O1c", "O2", "O5", "O6", "D8b", "D8c"] {
    try withDirectory(kind) { base in
      let f = try SkillFixture(base)
      try f.add()
      try skillWrite(f.original.deletingLastPathComponent().appendingPathComponent("data.txt"), "old")
      let row = try f.refresh()
      let new = "references/new.md"
      let file = f.copy.appendingPathComponent("SKILL.md")
      switch kind {
      case "A6", "removed", "A7":
        try skillWrite(file, skillMarkdown("demo", "Read " + new))
        try skillWrite(f.copy.appendingPathComponent(new), "user")
        if kind == "A6" {
          try skillWrite(f.copy.appendingPathComponent("output/result"), "generated")
          try f.store.choose(row, scope: SkillScope())
        }
        let projects = kind == "removed" ? [f.second] : [f.project, f.second]
        let rows = try f.store.refresh(projects: projects, threads: [])
        if kind != "A7" { f.off(t, f.repo.path) }
        guard let edited = rows[projects[0].id]?.first, let issue = edited.issues.first(where: { $0.edit != nil })
        else { return t.fail("Missing edit for \(kind)") }
        t.eq(issue.output, kind != "A7")
        try f.store.resolve(issue, row: edited, keep: true)
        t.eq(try String(contentsOfFile: f.original.deletingLastPathComponent().path + "/" + new, encoding: .utf8), "user")
        if kind == "A6" {
          let saved = try f.refresh()
          t.expect(saved.issues.contains { $0.output && $0.edit == nil && present($0.path + "/output/result") })
          try f.store.choose(saved, scope: SkillScope(projects: [f.project.id]))
          _ = try f.refresh()
          t.expect(present(f.copy.path + "/output/result"))
        }
      case "O1", "O1b", "O1c":
        let relative = kind == "O1" ? "__pycache__/mod.pyc" : "output/report.md"
        let output = f.copy.appendingPathComponent(relative)
        try skillWrite(output, "result")
        try skillWrite(f.copy.appendingPathComponent(".DS_Store"), "finder")
        try f.store.choose(row, scope: SkillScope())
        let rows = try f.store.refresh(projects: [f.project, f.second], threads: [])
        t.eq(rows[f.project.id]?.first?.issues.filter(\.output).count, kind == "O1" ? 0 : 1)
        t.eq(rows[f.second.id]?.first?.issues.filter(\.output).count, 0)
        try f.store.choose(f.refresh(), scope: SkillScope(projects: [f.project.id]))
        let on = try f.refresh()
        if kind != "O1" { t.eq(try String(contentsOf: output, encoding: .utf8), "result") }
        t.expect(!on.issues.contains(where: \.output))
      case "O2":
        try skillWrite(f.copy.appendingPathComponent("cache/result"), "mine")
        try skillWrite(f.original.deletingLastPathComponent().appendingPathComponent("cache"), "shipped")
        _ = try f.refresh()
        t.eq(try String(contentsOfFile: f.copy.path + "/cache", encoding: .utf8), "shipped")
        try f.store.choose(f.refresh(), scope: SkillScope())
        t.expect(try f.refresh().issues.contains { present($0.path + "/cache/result") })
      case "O5":
        let wt = try Git.addWorktree(from: f.repo.path, newBranch: "topic", root: "sibling").get()
        _ = try f.refresh()
        let output = URL(fileURLWithPath: wt.path + copyPath + "/output/report.md")
        try skillWrite(output, "valuable")
        t.eq(Set(f.store.verifiedPlacedFiles(in: wt.path)), [".agents/skills/demo/data.txt", ".agents/skills/demo/SKILL.md", ".claude/skills/demo"])
        if case .success = Git.discardUnusedWorktree(wt, skills: f.store) { t.fail("deleted script output") }
        t.expect(present(output.path))
      case "D8c":
        // A script started before four quick saves, and generations only until a limit.
        let old = open(f.copy.path, O_RDONLY | O_DIRECTORY)
        defer { close(old) }
        func generations() throws -> Int {
          let agents = f.repo.appendingPathComponent(".agents")
          return try f.fm.contentsOfDirectory(at: agents, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".walrus-") }
            .reduce(0) { try $0 + f.fm.contentsOfDirectory(atPath: $1.path).count }
        }
        for i in 0..<4 {
          try skillWrite(f.original, skillMarkdown("demo", "save \(i)"))
          _ = try f.refresh()
        }
        t.eq(faccessat(old, "data.txt", R_OK, 0), 0)
        for i in 0..<20 {
          try skillWrite(f.original, skillMarkdown("demo", "more \(i)"))
          _ = try f.refresh()
        }
        t.eq(try generations(), 20)
        // Large ones count by size: three of 25 MB are over it, and two always stay.
        let asset = f.original.deletingLastPathComponent().appendingPathComponent("asset")
        for i in 0..<4 {
          try Data(repeating: UInt8(i), count: 25 * 1024 * 1024).write(to: asset)
          _ = try f.refresh()
        }
        t.eq(try generations(), 2)
        try f.store.choose(f.refresh(), scope: SkillScope())
        _ = try f.refresh()
        t.eq(try? generations(), nil)
      default:
        let old = open(f.copy.path, O_RDONLY | O_DIRECTORY)
        defer { close(old) }
        try skillWrite(f.original, skillMarkdown("demo", "new"))
        _ = try f.refresh()
        if kind == "D8b" {
          try f.store.beforeLaunch(chat(f.project, f.repo.path), project: f.project)
          t.eq(faccessat(old, "data.txt", R_OK, 0), 0)
        } else {
          let handle = openat(old, "../../../result.txt", O_CREAT | O_EXCL | O_WRONLY, 0o600)
          if handle >= 0 { close(handle) }
          t.expect(present(f.repo.path + "/result.txt"))
          t.expect(!present(base.path + "/result.txt"))
        }
      }
    }
  }
}

func skillCollectionTests(_ t: T) throws {
  try withDirectory("collection") { base in
    let root = base.appendingPathComponent("collection")
    for name in ["a", "b", "c"] { try skillWrite(root.appendingPathComponent(name + "/SKILL.md"), skillMarkdown("demo")) }
    let good = try SkillImport.options(root)
    t.eq(good.map(\.choice), ["demo — a", "demo — b", "demo — c"])
    let bad = root.appendingPathComponent("broken/SKILL.md")
    try skillWrite(bad, "Not finished")
    t.eq(try SkillImport.options(root).count, 3)
    t.expect(try SkillImport.options(root).first?.skipped.first?.contains("broken") == true)
    try skillWrite(bad, skillMarkdown("broken"))
    try FileManager.default.createSymbolicLink(atPath: root.path + "/broken/file", withDestinationPath: "../a/SKILL.md")
    let zipped = try SkillImport.options(skillZip(base, "collection"))
    t.eq(zipped.count, 3)
    t.expect(zipped.first?.skipped.first?.contains("shortcut") == true)
  }
}

func skillDeadlineTests(_ t: T) throws {
  try withDirectory("deadline") { base in
    let f = try SkillFixture(base)
    try f.add()
    let lock = open(f.store.directory.path + "/project-skills.lock", O_RDONLY)
    defer { close(lock) }
    t.eq(flock(lock, LOCK_EX), 0)
    let group = DispatchGroup()
    let start = Date()
    for _ in 0..<80 {
      group.enter()
      Task.detached {
        await f.store.prepareLaunch(chat(f.project, f.repo.path), project: f.project)
        group.leave()
      }
    }
    let result = group.wait(timeout: .now() + 12)
    let seconds = Date().timeIntervalSince(start)
    print("  80 blocked launches in \(seconds)s")
    t.expect(result == .success && seconds < 3)
    t.expect(spin { f.store.warning(for: f.project.id) != nil })
    t.eq(flock(lock, LOCK_UN), 0)
    _ = try f.refresh()
    t.eq(f.store.warning(for: f.project.id), nil)
  }
}

/// Only the child gets a slow Git. A later successful preparation must
/// clear its timeout without another launch or an app refresh.
func skillTimeoutTests(_ t: T) throws {
  if ProcessInfo.processInfo.environment["WALRUS_TEST_SLOW_SKILLS"] != nil {
    try withDirectory("slow") { base in
      let f = try SkillFixture(base)
      try f.add()
      let start = Date()
      let group = DispatchGroup()
      group.enter()
      Task.detached {
        await f.store.prepareLaunch(chat(f.project, f.repo.path), project: f.project)
        group.leave()
      }
      t.expect(group.wait(timeout: .now() + 2.8) == .success)
      t.expect(spin { f.store.warning(for: f.project.id)?.contains("Start a new chat") == true })
      print("  Slow Git released launch in \(Date().timeIntervalSince(start))s")
      t.expect(spin(12) { present(f.link.path + "/SKILL.md") && f.store.warning(for: f.project.id) == nil })
    }
    return
  }
  try withDirectory("slow-git") { dir in
    let shell = dir.appendingPathComponent("shell")
    try skillWrite(shell, "#!/bin/sh\nprintf '__WALRUS_PATH__%s:%s__WALRUS_END__' \"$SLOW_PATH\" \"$PATH\"\n", mode: 0o755)
    try skillWrite(dir.appendingPathComponent("git"), """
      #!/bin/sh
      case "$*" in *--git-common-dir*) sleep 3 ;; esac
      exec /usr/bin/git "$@"
      """, mode: 0o755)
    let child = Process()
    child.executableURL = Bundle.main.executableURL
    child.environment = ProcessInfo.processInfo.environment.merging([
      "SHELL": shell.path, "SLOW_PATH": dir.path, "WALRUS_TEST_SLOW_SKILLS": "1"
    ]) { _, new in new }
    child.arguments = ["skills.regression.timeout"]
    try child.run()
    child.waitUntilExit()
    t.eq(child.terminationStatus, 0)
  }
}
