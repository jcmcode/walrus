import Foundation
import WalrusCore

private let sampleReply = """
  I read this as two goals: faster CI and a cleaner settings screen.

  ```walrus-plan
  {
    "title": "CI and settings cleanup",
    "summary": "Speed up CI; tidy settings. Always use 2-space indentation.",
    "tasks": [
      {"id": "ci", "title": "Cache SwiftPM in CI", "agent": "codex", "model": "gpt-5", "effort": "low",
       "depends_on": [], "prompt": "**Goal**\\nCache builds."},
      {"id": "settings", "title": "Split settings view", "agent": "claude", "effort": "high",
       "depends_on": ["ci", "settings", "missing"], "phase": "UI", "prompt": "**Goal**\\nSplit it."},
      {"id": "docs", "title": "Document settings", "agent": "mystery", "depends_on": "settings",
       "prompt": "Write docs."}
    ]
  }
  ```
  """

func rambleParseTests(_ t: T) throws {
  let p = RamblePlanner.parse(sampleReply)
  t.expect(p != nil, "parses the plan block")
  t.eq(p?.title, "CI and settings cleanup")
  t.eq(p?.tasks.map(\.key), ["ci", "settings", "docs"])
  t.eq(p?.tasks.first?.prompt, "**Goal**\nCache builds.")
  t.eq(p?.tasks.first?.model, "gpt-5")
  t.eq(p?.tasks[1].phase, "UI")
  t.eq(p?.tasks[2].dependsOn, ["settings"])  // a bare string is accepted
  t.eq(RamblePlanner.prose(sampleReply), "I read this as two goals: faster CI and a cleaner settings screen.")

  // Still streaming: no proposal, and the partial block is hidden.
  let partial = "Thinking it over.\n\n```walrus-plan\n{\"tasks\": ["
  t.expect(RamblePlanner.parse(partial) == nil)
  t.eq(RamblePlanner.prose(partial), "Thinking it over.")

  // A ```json fallback is accepted only when it carries tasks.
  let json = "ok\n```json\n{\"tasks\":[{\"title\":\"A\",\"prompt\":\"do a\"}]}\n```"
  t.eq(RamblePlanner.parse(json)?.tasks.map(\.key), ["t1"])
  t.expect(RamblePlanner.parse("```json\n{\"x\":1}\n```") == nil)
  // An empty plan block must not crash (closing fence right after the opening line).
  t.expect(RamblePlanner.parse("```walrus-plan\n```") == nil)
  t.eq(RamblePlanner.prose("hi\n```walrus-plan\n```"), "hi")

  // The user's words round-trip through the planner messages.
  let brief = RambleProjectBrief(
    name: "walrus", path: "/tmp/walrus",
    files: ["Package.swift", "Sources/Walrus/App.swift", "Sources/Walrus/Views/A.swift", "Sources/Core/B.swift", "README.md"],
    instructionFiles: ["AGENTS.md"])
  t.eq(brief.layout, "- Sources/Core/ (1 files)\n- Sources/Walrus/ (2 files)\n- Package.swift\n- README.md")
  let first = RamblePlanner.initialMessage(
    ramble: "fix  the thing", project: brief,
    agents: [AgentOffer(id: "claude", name: "Claude", models: [SessionChoice(id: "sonnet", name: "Sonnet")],
      effortsByModel: ["sonnet": ["low", "high"]])],
    defaultAgent: "claude")
  t.eq(RamblePlanner.rambleText(inMessage: first), "fix  the thing")
  t.expect(first.contains("The project is at /tmp/walrus"))
  t.expect(first.contains("The project has AGENTS.md. Every session loads it"))
  let big = RambleProjectBrief(name: "x", path: "/x", files: (0..<100).map { "d\($0)/f.swift" })
  t.eq(big.layout.split(separator: "\n").count, 61)
  t.expect(big.layout.hasSuffix("- … 40 more entries"))
  t.expect(first.contains("models sonnet; effort low, high"))
}

func rambleMergeTests(_ t: T) throws {
  var ramble = Ramble(projectID: UUID())
  ramble.entries = [RambleEntry(text: "x")]
  RamblePlanner.apply(RamblePlanner.parse(sampleReply)!, to: &ramble, agents: ["claude", "codex"], defaultAgent: "claude")
  t.eq(ramble.title, "CI and settings cleanup")
  t.eq(ramble.task("settings")?.dependsOn, ["ci"])  // self + unknown dropped
  t.eq(ramble.task("docs")?.agent, "claude")  // unknown agent falls back

  // Lock "ci", dismiss "docs", then the planner revises: locked survives untouched,
  // an omitted proposal disappears, dismissed stays hidden.
  ramble.tasks[0].status = .started
  ramble.tasks[0].threadID = UUID()
  ramble.tasks[2].status = .dismissed
  let revision = RambleProposal(tasks: [
    RambleTask(key: "ci", title: "Rewritten", prompt: "nope", agent: "codex"),
    RambleTask(key: "lint", title: "Add lint", prompt: "lint", agent: "codex", dependsOn: ["ci"]),
  ])
  RamblePlanner.apply(revision, to: &ramble, agents: ["claude", "codex"], defaultAgent: "claude")
  t.eq(ramble.tasks.map(\.key), ["ci", "lint", "docs"])
  t.eq(ramble.task("ci")?.title, "Cache SwiftPM in CI")
  t.eq(ramble.task("docs")?.status, .dismissed)
  t.eq(ramble.visibleTasks.map(\.key), ["ci", "lint"])

  // Cycles are broken (the later edge loses).
  var tasks = [
    RambleTask(key: "a", title: "A", prompt: "a", agent: "claude", dependsOn: ["b"]),
    RambleTask(key: "b", title: "B", prompt: "b", agent: "claude", dependsOn: ["c"]),
    RambleTask(key: "c", title: "C", prompt: "c", agent: "claude", dependsOn: ["a"]),
  ]
  RamblePlanner.sanitizeDependencies(&tasks)
  t.eq(tasks.map(\.dependsOn), [["b"], ["c"], []])

  // The board the planner sees marks locked/edited/dismissed and omits locked prompts.
  ramble.tasks[1].userEdited = true
  let follow = RamblePlanner.followUpMessage(ramble: "also lint", board: ramble)
  t.eq(RamblePlanner.rambleText(inMessage: follow), "also lint")
  t.expect(follow.contains("\"state\" : \"locked\""))
  t.expect(follow.contains("\"state\" : \"user_edited\""))
  t.expect(follow.contains("\"state\" : \"dismissed\""))
  t.expect(!follow.contains("**Goal**\\nCache builds."), "locked prompt omitted")

  // Old/minimal JSON decodes; an interrupted launch is requeued.
  let raw = #"{"id":"\#(UUID().uuidString)","projectID":"\#(UUID().uuidString)","tasks":[{"key":"k","status":"launching"}]}"#
  let decoded = try JSONDecoder().decode(Ramble.self, from: Data(raw.utf8))
  t.eq(decoded.tasks.first?.status, .queued)
  t.eq(decoded.title, "Ramble")
}

func rambleScheduleTests(_ t: T) throws {
  var ramble = Ramble(projectID: UUID())
  ramble.tasks = [
    RambleTask(key: "a", title: "Build API", prompt: "api", agent: "claude"),
    RambleTask(key: "b", title: "Build UI", prompt: "ui", agent: "claude"),
    RambleTask(key: "c", title: "Wire it up!", prompt: "wire", agent: "claude", dependsOn: ["a", "b"]),
  ]
  // Approving c pulls in its proposed dependencies.
  t.eq(Set(RambleScheduler.approvalSet(for: "c", in: ramble)), ["a", "b", "c"])
  for i in ramble.tasks.indices { ramble.tasks[i].status = .queued }
  t.eq(RambleScheduler.ready(in: ramble).map(\.key), ["a", "b"])

  // a finished, b dismissed → c is ready.
  ramble.tasks[0].status = .started
  ramble.tasks[0].completed = true
  ramble.tasks[1].status = .dismissed
  t.eq(RambleScheduler.ready(in: ramble).map(\.key), ["c"])

  // Launch plans: c branches from a's worktree and merges b's branch.
  ramble.tasks[1].status = .started
  ramble.tasks[1].completed = true
  let pid = ramble.projectID
  var ta = ThreadInfo(projectID: pid, agent: "claude", cwd: "/repo.worktrees/a", branch: "ramble/a", isWorktree: true)
  var tb = ThreadInfo(projectID: pid, agent: "claude", cwd: "/repo.worktrees/b", branch: "ramble/b", isWorktree: true)
  ta.rambleID = ramble.id
  tb.rambleID = ramble.id
  ramble.tasks[0].threadID = ta.id
  ramble.tasks[1].threadID = tb.id
  let plan = RambleScheduler.launchPlan(
    for: ramble.tasks[2], in: ramble, projectPath: "/repo", threads: [ta.id: ta, tb.id: tb], suffix: "x1")
  t.eq(plan.baseCWD, "/repo")
  t.eq(plan.baseRef, "ramble/a")
  t.eq(plan.branch, "ramble/wire-it-up-x1")
  t.expect(plan.prompt.hasPrefix("wire\n\n---\n"))
  t.expect(plan.prompt.contains("`ramble/b`"), "names the branch to merge")
  t.expect(!plan.prompt.contains("commit your work"), "no dependents → no commit note")

  // A deleted upstream thread is merged by its branch; "Start Now" before a dependency
  // finishes branches from the project and says so.
  var noA = ramble
  noA.tasks[1].branch = "ramble/b"
  let p2 = RambleScheduler.launchPlan(for: noA.tasks[2], in: noA, projectPath: "/repo", threads: [ta.id: ta], suffix: "x")
  t.eq(p2.baseRef, "ramble/a")
  t.expect(p2.prompt.contains("`ramble/b`"))
  var early = ramble
  early.tasks[1].completed = false
  let p3 = RambleScheduler.launchPlan(for: early.tasks[2], in: early, projectPath: "/repo", threads: [ta.id: ta, tb.id: tb], suffix: "x")
  t.expect(p3.prompt.contains("started before “Build UI” finished"))
  t.expect(!p3.prompt.contains("`ramble/b`"), "an unfinished dependency isn't merged")
  t.eq(p3.baseRef, "ramble/a")

  // An upstream task is told to commit; an independent one gets its prompt untouched.
  let upstream = RambleScheduler.launchPlan(for: ramble.tasks[0], in: ramble, projectPath: "/repo", threads: [:])
  t.eq(upstream.baseCWD, "/repo")
  t.eq(upstream.baseRef, nil)
  t.expect(upstream.prompt.contains("commit your work"))
  var solo = Ramble(projectID: pid)
  solo.tasks = [RambleTask(key: "s", title: "Solo", prompt: "  solo  ", agent: "claude", branch: "mine")]
  let soloPlan = RambleScheduler.launchPlan(for: solo.tasks[0], in: solo, projectPath: "/repo", threads: [:])
  t.eq(soloPlan.prompt, "solo")
  t.eq(soloPlan.branch, "mine")

  // Finished once every kept task started; an all-dismissed board is not.
  var done = Ramble(projectID: pid)
  done.tasks = [
    RambleTask(key: "a", title: "A", prompt: "a", agent: "claude", status: .started),
    RambleTask(key: "b", title: "B", prompt: "b", agent: "claude", status: .dismissed),
  ]
  t.expect(!RambleScheduler.isFinished(done), "not until its first prompt was sent")
  done.tasks[0].dispatched = true
  t.expect(RambleScheduler.isFinished(done))
  done.pendingRevision = true
  t.expect(!RambleScheduler.isFinished(done), "a pending revision keeps it")
  done.pendingRevision = false
  done.tasks[0].status = .queued
  t.expect(!RambleScheduler.isFinished(done))
  done.tasks[0].status = .dismissed
  t.expect(!RambleScheduler.isFinished(done))
  t.expect(!RambleScheduler.isFinished(Ramble(projectID: pid)))

  t.expect(RambleScheduler.countsAsCompletion(stopReason: "end_turn"))
  t.expect(!RambleScheduler.countsAsCompletion(stopReason: "cancelled"))
  t.eq(ThreadSession.preferredReadOnlyModeID(in: [
    SessionChoice(id: "default", name: "Default"), SessionChoice(id: "plan", name: "Plan Mode"),
  ]), "plan")
  t.eq(ThreadSession.preferredReadOnlyModeID(in: [
    SessionChoice(id: "auto", name: "Auto"), SessionChoice(id: "read-only", name: "Read Only"),
  ]), "read-only")
  // Modes that mention reading but can write never qualify.
  t.eq(ThreadSession.preferredReadOnlyModeID(in: [
    SessionChoice(id: "rw", name: "Read/write"), SessionChoice(id: "acceptEdits", name: "Accept Edits"),
    SessionChoice(id: "plan-exec", name: "Plan and execute"),
  ]), nil)
}

/// Real git: a dependent starts from the recorded branch (whatever its checkout shows),
/// and an interrupted launch's checkout is reused instead of colliding.
func rambleGitTests(_ t: T) throws {
  let fm = FileManager.default
  let dir = fm.temporaryDirectory.appendingPathComponent("ramble-git-\(UUID().uuidString)")
  let repo = dir.appendingPathComponent("repo").path
  try fm.createDirectory(atPath: repo, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: dir) }
  @discardableResult func git(_ args: String...) -> String {
    Shell.run(["git", "-C", repo, "-c", "user.email=t@t", "-c", "user.name=t"] + args).stdout
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
  git("init", "-q", "-b", "main")
  git("commit", "-q", "--allow-empty", "-m", "root")
  git("checkout", "-q", "-b", "ramble/dep")
  git("commit", "-q", "--allow-empty", "-m", "dep work")
  let depHead = git("rev-parse", "ramble/dep")
  git("checkout", "-q", "main")
  let root = dir.appendingPathComponent("wt").path

  let first = Git.addOrReuseWorktree(from: repo, newBranch: "ramble/next", root: root, base: "ramble/dep")
  guard case .success(let made) = first else { return t.fail("create failed: \(first)") }
  t.eq(made.reused, false)
  t.eq(git("rev-parse", "ramble/next"), depHead)

  let again = Git.addOrReuseWorktree(from: repo, newBranch: "ramble/next", root: root, base: "ramble/dep")
  guard case .success(let reused) = again else { return t.fail("reuse failed: \(again)") }
  t.eq(reused.reused, true)
  t.eq(URL(fileURLWithPath: reused.worktree.path).resolvingSymlinksInPath().path,
    URL(fileURLWithPath: made.worktree.path).resolvingSymlinksInPath().path)

  // A branch already checked out elsewhere (here: the main checkout) is never reused.
  let mine = Git.addOrReuseWorktree(from: repo, newBranch: "main", root: root, base: nil)
  if case .success(let m) = mine { t.fail("reused the user's checkout at \(m.worktree.path)") }

  // A base branch that no longer exists fails cleanly (the card shows the error).
  if case .success = Git.addOrReuseWorktree(from: repo, newBranch: "ramble/x", root: root, base: "gone") {
    t.fail("expected a missing base to fail")
  }
}
