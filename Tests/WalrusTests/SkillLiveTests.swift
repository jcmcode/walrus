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
    let zipped = base.appendingPathComponent(names[2])
    let run = "Run `sh .agents/skills/\(names[0])/scripts/run.sh` from the checkout root. Return its exact output."
    try skillWrite(multi.appendingPathComponent("SKILL.md"), skillMarkdown(names[0], run))
    try skillWrite(multi.appendingPathComponent("scripts/run.sh"), """
      #!/bin/sh
      cd "$(dirname "$0")" || exit 1
      . ./helper.sh
      answer
      """, mode: 0o755)
    try skillWrite(multi.appendingPathComponent("scripts/helper.sh"), "answer() { cat ../references/value; }")
    try skillWrite(multi.appendingPathComponent("references/value"), a + "\n")
    try skillWrite(single, skillMarkdown(names[1], "Return \(b)"))
    try skillWrite(zipped.appendingPathComponent("SKILL.md"), skillMarkdown(names[2], "Read references/value relative to this skill. Return its contents."))
    try skillWrite(zipped.appendingPathComponent("references/value"), c)
    for url in [multi, single, try skillZip(base, names[2])] {
      try f.store.add(SkillImport(url: url), to: f.project.id)
    }
    let rows = try f.store.refresh(projects: [f.project, f.second], threads: [])
    t.eq(rows[f.project.id]?.count, 3)
    for row in rows[f.project.id] ?? [] { t.expect(row.issues.isEmpty, row.issues.map(\.message).joined()) }
    let wt = base.appendingPathComponent("fresh")
    var checkouts = [f.repo, f.other]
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
    try git(f.repo, "worktree", "add", "-qb", "fresh", wt.path)
    checkouts.append(wt)
    let thread = ThreadInfo(projectID: f.project.id, agent: "codex", title: "Test", cwd: wt.path, isWorktree: true)
    try f.store.beforeLaunch(thread, project: f.project)
    check("fresh", wt, [a, b, c])
    try skillWrite(f.store.library.appendingPathComponent(names[0] + "/references/value"), d + "\n")
    let updated = try f.store.refresh(projects: [f.project, f.second], threads: [thread])
    check("edited", wt, [d, b, c])
    for row in updated[f.project.id] ?? [] where row.source == nil { try f.store.choose(row, scope: SkillScope()) }
    _ = try f.store.refresh(projects: [f.project, f.second], threads: [thread])
    for folder in checkouts {
      for name in names {
        t.expect(!f.fm.fileExists(atPath: folder.appendingPathComponent(".agents/skills/" + name).path))
        t.expect((try? f.fm.destinationOfSymbolicLink(atPath: folder.appendingPathComponent(".claude/skills/" + name).path)) == nil)
      }
    }
    check("disabled", wt, [])
  }
}
