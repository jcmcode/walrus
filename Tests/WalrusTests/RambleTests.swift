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
       "prompt": "**Goal**\\nCache builds."},
      {"id": "settings", "title": "Split settings view", "agent": "claude", "effort": "high",
       "phase": "UI", "prompt": "**Goal**\\nSplit it."},
      {"id": "docs", "title": "Document settings", "agent": "mystery", "prompt": "Write docs."}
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
  t.eq(RamblePlanner.prose(sampleReply), "I read this as two goals: faster CI and a cleaner settings screen.")

  // Still streaming: no proposal, and the partial block is hidden.
  let partial = "Thinking it over.\n\n```walrus-plan\n{\"tasks\": ["
  t.expect(RamblePlanner.parse(partial) == nil)
  t.eq(RamblePlanner.prose(partial), "Thinking it over.")

  // A ```json fallback is accepted only when it carries tasks.
  let json = "ok\n```json\n{\"tasks\":[{\"title\":\"A\",\"prompt\":\"do a\"}]}\n```"
  t.eq(RamblePlanner.parse(json)?.tasks.map(\.key), ["t1"])
  t.expect(RamblePlanner.parse("```json\n{\"x\":1}\n```") == nil)
  // A runaway reply is cut at the task cap rather than becoming hundreds of cards.
  let many = (0..<(RamblePlanner.maxTasks + 50)).map { "{\"title\":\"T\($0)\",\"prompt\":\"p\"}" }.joined(separator: ",")
  t.eq(RamblePlanner.parse("```walrus-plan\n{\"tasks\":[\(many)]}\n```")?.tasks.count, RamblePlanner.maxTasks)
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
  t.expect(first.contains("Tasks never wait for each other"), "the planner is told tasks are independent")
  t.expect(!first.contains("depends_on"))
}

func rambleMergeTests(_ t: T) throws {
  var ramble = Ramble(projectID: UUID())
  ramble.entries = [RambleEntry(text: "x")]
  RamblePlanner.apply(RamblePlanner.parse(sampleReply)!, to: &ramble, agents: ["claude", "codex"], defaultAgent: "claude")
  t.eq(ramble.title, "CI and settings cleanup")
  t.eq(ramble.task("docs")?.agent, "claude")  // unknown agent falls back

  // Lock "ci", dismiss "docs", then the planner revises: locked survives untouched,
  // an omitted proposal disappears, dismissed stays hidden.
  ramble.tasks[0].status = .started
  ramble.tasks[0].threadID = UUID()
  ramble.tasks[2].status = .dismissed
  let revision = RambleProposal(tasks: [
    RambleTask(key: "ci", title: "Rewritten", prompt: "nope", agent: "codex"),
    RambleTask(key: "lint", title: "Add lint", prompt: "lint", agent: "codex"),
  ])
  RamblePlanner.apply(revision, to: &ramble, agents: ["claude", "codex"], defaultAgent: "claude")
  t.eq(ramble.tasks.map(\.key), ["ci", "lint", "docs"])
  t.eq(ramble.task("ci")?.title, "Cache SwiftPM in CI")
  t.eq(ramble.task("docs")?.status, .dismissed)
  t.eq(ramble.visibleTasks.map(\.key), ["ci", "lint"])

  // A branch the user set on a proposal survives revisions (twice).
  ramble.tasks[1].branch = "my-lint"
  RamblePlanner.apply(revision, to: &ramble, agents: ["claude", "codex"], defaultAgent: "claude")
  RamblePlanner.apply(revision, to: &ramble, agents: ["claude", "codex"], defaultAgent: "claude")
  t.eq(ramble.task("lint")?.branch, "my-lint")

  // The board the planner sees marks locked/edited/dismissed and omits locked prompts.
  ramble.tasks[1].userEdited = true
  let follow = RamblePlanner.followUpMessage(ramble: "also lint", board: ramble)
  t.eq(RamblePlanner.rambleText(inMessage: follow), "also lint")
  t.expect(follow.contains("\"state\" : \"locked\""))
  t.expect(follow.contains("\"state\" : \"user_edited\""))
  t.expect(follow.contains("\"state\" : \"dismissed\""))
  t.expect(!follow.contains("**Goal**\\nCache builds."), "locked prompt omitted")
  t.expect(follow.contains("Keep tasks independent"), "follow-ups restate the independence rule")

  // Minimal JSON decodes; an interrupted launch goes back to the user; unknown statuses
  // (e.g. "queued" from a dev build) don't break the state file.
  let raw = #"{"id":"\#(UUID().uuidString)","projectID":"\#(UUID().uuidString)","tasks":[{"key":"k","status":"launching"},{"key":"q","status":"queued","dependsOn":["k"]}]}"#
  let decoded = try JSONDecoder().decode(Ramble.self, from: Data(raw.utf8))
  t.eq(decoded.tasks.map(\.status), [.proposed, .proposed])
  t.expect(decoded.tasks[0].launchError != nil)
  t.eq(decoded.title, "Ramble")
}

func rambleScheduleTests(_ t: T) throws {
  // Launch plans: the prompt as written (trimmed), on the card's branch or a generated one.
  let task = RambleTask(key: "w", title: "Wire it up!", prompt: "  wire  ", agent: "claude")
  let plan = RambleScheduler.launchPlan(for: task, suffix: "x1")
  t.eq(plan.branch, "ramble/wire-it-up-x1")
  t.eq(plan.prompt, "wire")
  t.eq(RambleScheduler.launchPlan(for: RambleTask(key: "s", title: "S", prompt: "s", agent: "claude", branch: "mine")).branch, "mine")

  // Finished once every kept task started and took its prompt; an all-dismissed board is not.
  let pid = UUID()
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
  var typing = done
  typing.pendingRevision = false
  typing.draft = "and one more thing"
  t.expect(!RambleScheduler.isFinished(typing), "unsent text keeps it")
  typing.draft = " \n"
  t.expect(RambleScheduler.isFinished(typing), "blank text doesn't")
  done.pendingRevision = false
  done.tasks[0].status = .launching
  t.expect(!RambleScheduler.isFinished(done))
  done.tasks[0].status = .dismissed
  t.expect(!RambleScheduler.isFinished(done))
  t.expect(!RambleScheduler.isFinished(Ramble(projectID: pid)))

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

/// Real git: an interrupted launch's checkout is reused instead of colliding, and a branch
/// checked out elsewhere is never handed to an agent.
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
  let mainHead = git("rev-parse", "main")
  let root = dir.appendingPathComponent("wt").path

  let first = Git.addOrReuseWorktree(from: repo, newBranch: "ramble/next", root: root)
  guard case .success(let made) = first else { return t.fail("create failed: \(first)") }
  t.eq(made.reused, false)
  t.eq(git("rev-parse", "ramble/next"), mainHead)

  let again = Git.addOrReuseWorktree(from: repo, newBranch: "ramble/next", root: root)
  guard case .success(let reused) = again else { return t.fail("reuse failed: \(again)") }
  t.eq(reused.reused, true)
  t.eq(URL(fileURLWithPath: reused.worktree.path).resolvingSymlinksInPath().path,
    URL(fileURLWithPath: made.worktree.path).resolvingSymlinksInPath().path)

  // A branch already checked out elsewhere (here: the main checkout) is never reused.
  let mine = Git.addOrReuseWorktree(from: repo, newBranch: "main", root: root)
  t.expect((try? mine.get()) == nil, "the user's own checkout must not be reused")
}

func rambleRetargetTests(_ t: T) throws {
  let a = UUID(), b = UUID()
  var r = Ramble(projectID: a)
  t.expect(r.canRetarget, "fresh ramble can retarget")
  t.expect(r.retarget(to: b), "retarget succeeds")
  t.eq(r.projectID, b)
  r.entries = [RambleEntry(text: "hi")]
  t.expect(!r.canRetarget, "locked after first entry")
  t.expect(!r.retarget(to: a), "retarget refused")
  t.eq(r.projectID, b)
  var p = Ramble(projectID: a)
  p.plannerThreadID = UUID()
  t.expect(!p.canRetarget, "locked once planner exists")
}
