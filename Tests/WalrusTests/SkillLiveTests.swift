import Foundation
import WalrusCore

/// Explicit, billable CLI smoke check. No config or credentials are staged.
/// Each phase runs the four providers side by side against one throwaway tree.
func skillLiveTests(_ t: T) throws {
  guard ProcessInfo.processInfo.environment["WALRUS_SKILLS_LIVE"] == "1" else { return }
  try withDirectory("skill-live") { base in
    let f = try SkillFixture(base)
    let agents = [
      ["claude", "--model", "haiku", "--no-session-persistence", "--allowedTools", "Skill,Read,Bash(sh *)", "-p"],
      ["codex", "exec", "--ephemeral", "-m", "gpt-6-luna", "-c", "model_reasoning_effort=\"low\"", "-s", "read-only"],
      ["cursor-agent", "--model", "auto", "--trust", "--auto-review", "-p"],
      ["agy", "--model", "gemini-4-hydrogen-low", "--mode", "auto", "--print-timeout", "95s", "-p"],
    ].filter { Shell.which($0[0]) != nil }
    t.expect(!agents.isEmpty)
    let suffix = String(UUID().uuidString.prefix(6)).lowercased()
    let names = ["multi-", "single-", "zipped-"].map { "probe-" + $0 + suffix }
    func word() -> String { String(UUID().uuidString.prefix(8)).lowercased() }
    let a = word(), b = word(), c = word(), d = word()
    let multi = base.appendingPathComponent(names[0])
    let single = base.appendingPathComponent("loose.md")
    let zipped = base.appendingPathComponent(names[2] + "-main")
    let run = "Run `sh .agents/skills/\(names[0])/scripts/run.sh` from the checkout root. Return its exact output."
    try skillWrite(multi.appendingPathComponent("SKILL.md"), skillMarkdown(names[0], run))
    try skillWrite(multi.appendingPathComponent("scripts/run.sh"), """
      #!/bin/sh
      cd "$(dirname "$0")" || exit 1
      . ./helper.sh
      # The CLI sandbox may allow reading only. The fixture also runs this
      # same script directly and requires its output before refreshing.
      (mkdir -p output && answer > "output/$$.txt") 2>/dev/null || true
      answer
      """, mode: 0o755)
    try skillWrite(multi.appendingPathComponent("scripts/helper.sh"), "answer() { cat ../references/value; }")
    try skillWrite(multi.appendingPathComponent("references/value"), a + "\n")
    try skillWrite(single, skillMarkdown(names[1], "The result of this skill is the literal string \(b). Return it exactly."))
    try skillWrite(zipped.appendingPathComponent("SKILL.md"), skillMarkdown(names[2], "Read references/value relative to this skill. Return its contents."))
    try skillWrite(zipped.appendingPathComponent("references/value"), c)
    for url in [multi, single, try skillZip(base, zipped.lastPathComponent)] {
      try f.store.add(SkillImport(url: url), to: f.project.id)
    }
    let sibling = base.appendingPathComponent("sibling")
    try git(f.repo, "worktree", "add", "-qb", "sibling", sibling.path)
    let separate = Project(name: "Sibling", path: sibling.path)
    let sub = f.other.appendingPathComponent("nested")
    try git(f.other, "-c", "protocol.file.allow=always", "submodule", "add", "-q", f.repo.path, "nested")
    try git(f.other, "commit", "-qm", "Add submodule")
    let module = Project(name: "Module", path: sub.path)
    let projects = [f.project, f.second, separate, module]
    let mine = "personal-" + suffix
    try skillWrite(f.exclude, "/.claude/skills/" + mine + "\n")
    try skillWrite(f.repo.appendingPathComponent(".claude/skills/" + mine + "/SKILL.md"),
      skillMarkdown(mine, "Reply OK. No tools."))
    func claudeCatalog(_ phase: String, _ folder: URL, enabled: Bool) {
      let result = Shell.run(["claude", "--model", "haiku", "--verbose", "--no-session-persistence",
        "--output-format", "stream-json", "-p", "Reply OK without using tools or delegating."], cwd: folder.path, timeout: 65)
      let catalog = result.stdout.split(separator: "\n").compactMap { line -> [String]? in
        let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        return json?["skills"] as? [String]
      }.first ?? []
      let counts = ([mine] + names).map { name in catalog.filter { $0 == name }.count }
      print("skills Claude catalog \(phase) personal and shared \(counts)")
      t.expect(result.ok)
      t.eq(counts, enabled ? [1, 1, 1, 1] : [1, 0, 0, 0])
    }
    claudeCatalog("before", sibling, enabled: false)
    let rows = try f.store.refresh(projects: projects, threads: [])
    t.eq(rows[f.project.id]?.filter { $0.source == nil }.count, 3)
    for row in rows[f.project.id] ?? [] { t.expect(row.issues.isEmpty, row.issues.map(\.message).joined()) }
    let wt = base.appendingPathComponent("fresh")
    var checkouts = [f.repo, f.other, sibling, sub]
    func check(_ phase: String, _ folder: URL, _ expected: [String]) {
      for url in checkouts { f.clean(t, url) }
      let intro = "Use only the initial available skills list, without searching the filesystem. Count exact entries including duplicates for these names in order: \(names.joined(separator: ", "))."
      let task = expected.isEmpty ? " No tools. Reply only with the three counts separated by spaces, zeros if absent." :
        " Invoke each listed skill in that order. Read only their files and run only their requested sh script. Do not delegate, edit or search. Reply only with the three counts separated by spaces followed by the three resulting values separated by spaces."
      let lock = NSLock()
      DispatchQueue.concurrentPerform(iterations: agents.count) { index in
        let command = agents[index]
        let start = Date()
        let r = Shell.run(command + [intro + task], cwd: folder.path, timeout: 108)
        let answer = r.stdout.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let wanted = expected.isEmpty ? "0 0 0" : "1 1 1 " + expected.joined(separator: " ")
        lock.withLock {
          print("skills \(phase) \(command[0]) \(Int(Date().timeIntervalSince(start)))s exit \(r.status) \(answer.prefix(140))")
          t.expect(r.ok, "\(phase) \(command[0])")
          t.eq(String(answer.prefix(140)), wanted)
        }
      }
      for url in checkouts { f.clean(t, url) }
    }
    check("main", f.repo, [a, b, c])
    check("off-project", f.other, [])
    t.expect(f.fm.fileExists(atPath: sibling.path + "/.claude/skills"))
    check("same-repository-off", sibling, [])
    claudeCatalog("sibling-off", sibling, enabled: false)
    for row in rows[f.project.id] ?? [] where row.source == nil {
      try f.store.choose(row, scope: SkillScope(projects: [f.project.id, module.id]))
    }
    _ = try f.store.refresh(projects: projects, threads: [])
    check("submodule", sub, [a, b, c])
    try git(f.repo, "worktree", "add", "-qb", "fresh", wt.path)
    checkouts.append(wt)
    let thread = ThreadInfo(projectID: f.project.id, agent: "codex", title: "Test", cwd: wt.path, isWorktree: true)
    try f.store.beforeLaunch(thread, project: f.project)
    check("fresh", wt, [a, b, c])
    claudeCatalog("worktree-on", wt, enabled: true)
    let relative = ".agents/skills/" + names[0] + "/scripts/"
    let written = Shell.run(["sh", relative + "run.sh"], cwd: wt.path)
    t.expect(written.ok)
    let output = wt.appendingPathComponent(relative + "output")
    let additions = try f.fm.contentsOfDirectory(atPath: output.path)
    t.expect(!additions.isEmpty)
    try skillWrite(f.store.library.appendingPathComponent(names[0] + "/references/value"), d + "\n")
    let updated = try f.store.refresh(projects: projects, threads: [thread])
    for file in additions { t.eq(try String(contentsOf: output.appendingPathComponent(file), encoding: .utf8), a + "\n") }
    check("edited", wt, [d, b, c])
    for row in updated[f.project.id] ?? [] where row.source == nil { try f.store.choose(row, scope: SkillScope()) }
    let off = try f.store.refresh(projects: projects, threads: [thread])
    let saved = off[f.project.id]?.flatMap(\.issues).filter(\.output) ?? []
    for file in additions {
      t.expect(saved.contains { f.fm.fileExists(atPath: $0.path + "/scripts/output/" + file) })
    }
    for folder in checkouts {
      for name in names {
        t.expect(!f.fm.fileExists(atPath: folder.appendingPathComponent(".agents/skills/" + name).path))
        t.expect((try? f.fm.destinationOfSymbolicLink(atPath: folder.appendingPathComponent(".claude/skills/" + name).path)) == nil)
      }
    }
    check("disabled", wt, [])
    claudeCatalog("after-off", wt, enabled: false)
    // Use an in-project bundle with the actual installer. A unique description
    // distinguishes its listing from any similarly named personal installation.
    let marker = "proof-" + word()
    let bundle = f.other.appendingPathComponent("Probe.app/Contents/Resources/walrus-subagents/SKILL.md")
    try skillWrite(bundle, skillMarkdown("walrus-subagents", "Do not run anything.", summary: marker))
    let root = f.other.appendingPathComponent(".agents/skills")
    try SubagentSkill.installGlobalSkill(root: root, bundledFile: bundle)
    try git(f.other, "add", "Probe.app", ".agents", ".claude")
    try git(f.other, "commit", "-qm", "Test linked skill folders")
    let prompt = "Without tools or filesystem access, use only your initial skills list. For walrus-subagents, return its description that starts with proof- exactly, or absent. No other text. Never delegate."
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: agents.count) { index in
      let command = agents[index]
      let start = Date()
      if command[0] == "codex" {
        // Ask the catalog itself. A model can paraphrase a description or
        // confuse this probe with another skill of the same name.
        let input = """
          {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"test","version":"1"}}}
          {"jsonrpc":"2.0","method":"initialized"}
          {"jsonrpc":"2.0","id":2,"method":"skills/list","params":{}}

          """
        let result = Shell.runWithInput("/bin/sh", ["-c", "(cat; sleep 3) | codex app-server"],
          input: input, cwd: f.other.path, timeout: 20)
        typealias Object = [String: Any]
        var matches = 0
        for line in result.stdout.split(separator: "\n") {
          guard let response = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object,
            let value = response["result"] as? Object, let lists = value["data"] as? [Object] else { continue }
          for list in lists {
            let entries = list["skills"] as? [Object] ?? []
            matches += entries.filter {
              $0["name"] as? String == "walrus-subagents" && $0["description"] as? String == marker
            }.count
          }
        }
        lock.withLock {
          print("skills linked-folder codex catalog \(Int(Date().timeIntervalSince(start)))s matches \(matches)")
          t.eq(matches, 1)
        }
        return
      }
      let result = Shell.run(command + [prompt], cwd: f.other.path, timeout: 108)
      let answer = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      lock.withLock {
        let found = result.ok && answer == marker
        print("skills linked-folder \(command[0]) \(Int(Date().timeIntervalSince(start)))s exit \(result.status) verified \(found)")
        t.expect(found, command[0])
      }
    }
    f.clean(t, f.other)
  }
}
