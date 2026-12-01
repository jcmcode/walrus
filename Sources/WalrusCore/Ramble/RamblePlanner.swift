import Foundation

/// What an agent offers, as the planner and the task cards need it.
public struct AgentOffer: Hashable, Sendable {
  public var id: String
  public var name: String
  public var models: [SessionChoice]
  /// Effort levels per model id (only models a session has used are known).
  public var effortsByModel: [String: [String]]

  public init(id: String, name: String, models: [SessionChoice] = [], effortsByModel: [String: [String]] = [:]) {
    self.id = id
    self.name = name
    self.models = models
    self.effortsByModel = effortsByModel
  }

  /// Efforts for `model`, falling back to every level seen on any model.
  public func efforts(for model: String?) -> [String] {
    if let model, let list = effortsByModel[model], !list.isEmpty { return list }
    var seen: [String] = []
    for list in effortsByModel.values.sorted(by: { $0.count > $1.count }) {
      for e in list where !seen.contains(e) { seen.append(e) }
    }
    return seen
  }
}

/// What the planner is told about the project it plans for (it doesn't run inside it).
public struct RambleProjectBrief: Equatable, Sendable {
  public var name: String
  public var path: String
  /// A compact directory summary built from the project's tracked files.
  public var layout: String
  /// Agent instruction files at the project root (AGENTS.md, CLAUDE.md, …).
  public var instructionFiles: [String]

  public init(name: String, path: String, files: [String], instructionFiles: [String] = []) {
    self.name = name
    self.path = path
    self.layout = Self.layout(files)
    self.instructionFiles = instructionFiles
  }

  var instructionsNote: String {
    guard !instructionFiles.isEmpty else { return "" }
    let list = instructionFiles.joined(separator: ", ")
    return "\nThe project has \(list). Every session loads it automatically, so don't copy its "
      + "general rules into prompts; do include anything from the ramble that adds to or overrides it. "
      + "Read it for the real build and test commands instead of guessing them in acceptance criteria."
  }

  /// Directories (two levels deep) with file counts, plus root files. Bounded so a huge repo
  /// still fits in a prompt.
  static func layout(_ files: [String], maxLines: Int = 60) -> String {
    guard !files.isEmpty else { return "(no files listed)" }
    var dirCounts: [String: Int] = [:]
    var rootFiles: [String] = []
    for f in files {
      let parts = f.split(separator: "/")
      if parts.count == 1 {
        rootFiles.append(f)
      } else {
        let key = parts.prefix(min(2, parts.count - 1)).joined(separator: "/") + "/"
        dirCounts[key, default: 0] += 1
      }
    }
    var lines = dirCounts.keys.sorted().map { "- \($0) (\(dirCounts[$0]!) files)" }
    lines += rootFiles.sorted().map { "- \($0)" }
    if lines.count > maxLines {
      let more = lines.count - maxLines
      lines = Array(lines.prefix(maxLines)) + ["- … \(more) more entries"]
    }
    return lines.joined(separator: "\n")
  }
}

/// The planner's structured answer, parsed from its `walrus-plan` block.
public struct RambleProposal: Equatable, Sendable {
  public var title: String?
  public var summary: String?
  public var tasks: [RambleTask]

  public init(title: String? = nil, summary: String? = nil, tasks: [RambleTask]) {
    self.title = title
    self.summary = summary
    self.tasks = tasks
  }
}

/// Prompts, parsing and merging for the Ramble planner. The planner is a normal
/// read-only ACP session; it ends every reply with a fenced `walrus-plan` JSON block,
/// which works with any agent and needs no extra tool plumbing.
public enum RamblePlanner {
  public static let fence = "walrus-plan"
  static let dumpOpen = "<user_ramble>"
  static let dumpClose = "</user_ramble>"

  // MARK: - Prompts

  /// The first message: the planner's whole job description plus the first ramble.
  /// The planner runs in Walrus's own folder (not the project), so session history and
  /// the project's agent instructions don't steer it; `project` tells it where to look.
  public static func initialMessage(
    ramble text: String, project: RambleProjectBrief, agents: [AgentOffer], defaultAgent: String
  ) -> String {
    """
    You are the planner behind Walrus's Ramble feature. The user just rambled about the \
    project "\(project.name)": ideas, plans, bugs, rules and priorities, possibly dictated, \
    so expect filler, repetition, tangents and half-finished thoughts. Your only job is to \
    turn the ramble into a set of independent coding-agent sessions for the user to approve.

    The project is at \(project.path) (your working directory is a private Walrus folder, \
    not the project). Its layout:
    \(project.layout)
    \(project.instructionsNote)

    How the sessions will run:
    - Each approved task starts a fresh agent session in its own git worktree of the project, \
    with your prompt as its first message, in an autonomous mode. That agent never sees this \
    ramble, so each prompt must stand on its own and carry every rule, constraint, preference \
    and detail from the ramble that applies to it. Losing information is the worst failure here.
    - Tasks run in parallel unless one depends on another. A dependent task starts after its \
    dependencies finish, on a branch that already contains their work. Only add a dependency \
    when the later task truly needs the earlier one's code.

    Do this:
    1. Read the ramble closely. You may read files in the project (by absolute path) to make \
    prompts concrete: real file names, types and commands. Read only what you need. Do not \
    edit anything, run anything that changes state, or call ExitPlanMode. Do not start, \
    spawn or delegate to other agents: you only propose tasks, and the user decides what runs.
    2. Split the work into focused tasks, each one a coherent change one agent can finish \
    and verify. Merge duplicates; split anything sprawling. Fold ideas too vague to act on \
    into the summary as open questions rather than inventing requirements.
    3. Write each prompt as a refined, structured brief in Markdown with these sections: \
    **Goal**, **Context** (relevant background from the ramble and code), **Requirements** \
    (including every applicable rule the user stated, phrased as instructions), \
    **Acceptance criteria** (how the agent verifies it is done), and **Out of scope** \
    when useful. Write it in the second person to the agent. Paths in prompts should be \
    relative to the project root, since each session runs in its own checkout.
    4. Pick an agent, model and effort per task: cheaper/faster for mechanical or small \
    work, stronger models and higher effort for design-heavy, subtle or risky work. Use \
    only ids from this list (omit model or effort to use the agent's default):
    \(agentCatalog(agents, defaultAgent: defaultAgent))

    Reply with a few sentences on how you read the ramble (main goals, assumptions, open \
    questions), then end your reply with the complete plan in exactly this format:

    ```\(fence)
    {
      "title": "3-6 word name for this ramble",
      "summary": "2-4 sentences: goals, global rules, open questions",
      "tasks": [
        {
          "id": "short-stable-id",
          "title": "Imperative title, under 60 characters",
          "phase": "optional group label",
          "agent": "\(defaultAgent)",
          "model": "model id or omit",
          "effort": "effort id or omit",
          "depends_on": ["other-task-id"],
          "rationale": "one line on the agent/model/effort choice",
          "prompt": "the full Markdown brief"
        }
      ]
    }
    ```

    The block must be valid JSON (escape newlines in strings as \\n). Later the user may \
    add more thoughts or ask for changes; you will then get the current board and must \
    reply with a complete revised block again, keeping ids stable for tasks that carry over.

    \(dumpOpen)
    \(text)
    \(dumpClose)
    """
  }

  /// A follow-up: new thoughts or instructions, plus the board as the user left it.
  public static func followUpMessage(ramble text: String, board: Ramble) -> String {
    """
    \(dumpOpen)
    \(text)
    \(dumpClose)

    Above is more from the user: new ideas, rules, corrections or instructions about the \
    plan. Apply it. Rules that affect existing tasks must be written into those prompts.

    The current board follows. "locked" tasks are approved or running: you cannot change \
    them and should not repeat them, but other tasks may depend on them. "user_edited" \
    tasks were changed by hand: keep those edits unless the user asks otherwise. \
    "dismissed" tasks were rejected: do not propose them again unless asked.

    ```json
    \(boardJSON(board))
    ```

    Reply briefly with what changed, then end with the complete revised ```\(fence) block \
    (every task that should remain on the board, not just the changed ones).
    """
  }

  static func agentCatalog(_ agents: [AgentOffer], defaultAgent: String) -> String {
    guard !agents.isEmpty else { return "- \(defaultAgent): default options only" }
    return agents.map { a in
      var line = "- \(a.id) (\(a.name))"
      if a.models.isEmpty {
        line += ": models unknown, omit model"
      } else {
        line += ": models " + a.models.map(\.id).joined(separator: ", ")
      }
      let efforts = a.efforts(for: nil)
      line += efforts.isEmpty ? "; effort unknown, omit effort" : "; effort " + efforts.joined(separator: ", ")
      return line
    }.joined(separator: "\n")
  }

  static func boardJSON(_ board: Ramble) -> String {
    let tasks: [[String: Any]] = board.tasks.map { t in
      var o: [String: Any] = [
        "id": t.key, "title": t.title, "agent": t.agent, "depends_on": t.dependsOn,
        "prompt": t.prompt,
      ]
      if let m = t.model { o["model"] = m }
      if let e = t.effort { o["effort"] = e }
      if let p = t.phase { o["phase"] = p }
      switch t.status {
      case .queued, .launching, .started: o["state"] = "locked"
      case .dismissed: o["state"] = "dismissed"
      case .proposed: o["state"] = t.userEdited ? "user_edited" : "proposed"
      }
      if t.isLocked { o.removeValue(forKey: "prompt") }  // the planner can't change it anyway
      return o
    }
    let data = try? JSONSerialization.data(
      withJSONObject: tasks, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    return data.flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
  }

  // MARK: - Parsing

  /// The proposal in the last complete `walrus-plan` block (falling back to a ```json block
  /// with a `tasks` array). Nil while the block is still streaming or unparseable.
  public static func parse(_ reply: String) -> RambleProposal? {
    guard let body = planBlock(in: reply)?.body,
      let data = body.data(using: .utf8),
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let raw = root["tasks"] as? [[String: Any]]
    else { return nil }
    var used = Set<String>()
    var tasks: [RambleTask] = []
    for (i, t) in raw.enumerated() {
      let prompt = string(t, "prompt") ?? ""
      let title = string(t, "title") ?? String((prompt.split(separator: "\n").first ?? "").prefix(60))
      guard !prompt.isEmpty || !title.isEmpty else { continue }
      var key = string(t, "id") ?? "t\(i + 1)"
      while used.contains(key) { key += "-\(i + 1)" }
      used.insert(key)
      tasks.append(
        RambleTask(
          key: key, title: title, prompt: prompt.isEmpty ? title : prompt,
          agent: string(t, "agent") ?? "", model: string(t, "model"), effort: string(t, "effort"),
          dependsOn: strings(t, "depends_on") ?? strings(t, "dependsOn") ?? [],
          phase: string(t, "phase"), rationale: string(t, "rationale")))
    }
    return RambleProposal(title: string(root, "title"), summary: string(root, "summary"), tasks: tasks)
  }

  /// `reply` without its plan block, for display.
  public static func prose(_ reply: String) -> String {
    guard let block = planBlock(in: reply) else {
      // Hide a block that is still streaming in.
      if let open = reply.range(of: "```\(fence)", options: .backwards) {
        return String(reply[..<open.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
      }
      return reply.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var s = reply
    s.removeSubrange(block.range)
    return s.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// The user's own words from a message built by `initialMessage` / `followUpMessage`.
  public static func rambleText(inMessage message: String) -> String? {
    guard let open = message.range(of: dumpOpen),
      let close = message.range(of: dumpClose, range: open.upperBound..<message.endIndex)
    else { return nil }
    return String(message[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func planBlock(in reply: String) -> (range: Range<String.Index>, body: String)? {
    for tag in [fence, "json"] {
      var searchEnd = reply.endIndex
      while let open = reply.range(of: "```\(tag)", options: .backwards, range: reply.startIndex..<searchEnd) {
        searchEnd = open.lowerBound
        guard let lineEnd = reply[open.upperBound...].firstIndex(of: "\n") else { continue }
        // The language tag must end the fence line ("```json5" is not "```json").
        guard reply[open.upperBound..<lineEnd].trimmingCharacters(in: .whitespaces).isEmpty else { continue }
        guard let close = reply.range(of: "\n```", range: lineEnd..<reply.endIndex) else { continue }
        // An empty block closes right after the fence line; slicing past it would trap.
        let bodyStart = reply.index(after: lineEnd)
        let body = bodyStart < close.lowerBound ? String(reply[bodyStart..<close.lowerBound]) : ""
        if tag == "json" && !body.contains("\"tasks\"") { continue }
        return (open.lowerBound..<close.upperBound, body)
      }
    }
    return nil
  }

  private static func string(_ o: [String: Any], _ key: String) -> String? {
    let v: String?
    if let s = o[key] as? String { v = s } else if let n = o[key] as? NSNumber { v = n.stringValue } else { v = nil }
    let t = v?.trimmingCharacters(in: .whitespacesAndNewlines)
    return (t?.isEmpty == false) ? t : nil
  }

  private static func strings(_ o: [String: Any], _ key: String) -> [String]? {
    if let a = o[key] as? [Any] {
      return a.compactMap { ($0 as? String) ?? ($0 as? NSNumber)?.stringValue }
        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    if let s = o[key] as? String { return s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
    return nil
  }

  // MARK: - Merging

  /// Fold a proposal into the board. Locked tasks never change; proposed tasks are replaced
  /// by the planner's versions (it was shown the user's edits); proposed tasks it dropped are
  /// removed; dismissed ones stay dismissed unless it proposes them again.
  /// Unknown agents fall back to `defaultAgent`; dependencies are sanitized.
  public static func apply(
    _ proposal: RambleProposal, to ramble: inout Ramble, agents: [String], defaultAgent: String
  ) {
    if let t = proposal.title, ramble.entries.count <= 1 || ramble.title == "Ramble" { ramble.title = t }
    if let s = proposal.summary { ramble.summary = s }
    let locked = ramble.tasks.filter(\.isLocked)
    let lockedKeys = Set(locked.map(\.key))
    var incoming: [RambleTask] = []
    for var t in proposal.tasks where !lockedKeys.contains(t.key) {
      if !agents.contains(t.agent) { t.agent = agents.contains(defaultAgent) ? defaultAgent : (agents.first ?? defaultAgent) }
      // Only the user sets a proposed task's branch; it isn't the planner's to drop.
      if let old = ramble.task(t.key), let b = old.branch { t.branch = b }
      incoming.append(t)
    }
    let incomingKeys = Set(incoming.map(\.key))
    let dismissed = ramble.tasks.filter { $0.status == .dismissed && !incomingKeys.contains($0.key) }
    ramble.tasks = locked + incoming + dismissed
    sanitizeDependencies(&ramble.tasks)
    ramble.updated = Date()
  }

  /// Drop self, unknown and cycle-forming dependencies (later edges lose).
  public static func sanitizeDependencies(_ tasks: inout [RambleTask]) {
    let keys = Set(tasks.map(\.key))
    var edges: [String: [String]] = [:]
    func reaches(_ from: String, _ target: String) -> Bool {
      var stack = [from]
      var seen = Set<String>()
      while let k = stack.popLast() {
        if k == target { return true }
        guard seen.insert(k).inserted else { continue }
        stack.append(contentsOf: edges[k] ?? [])
      }
      return false
    }
    for i in tasks.indices {
      var kept: [String] = []
      for d in tasks[i].dependsOn where d != tasks[i].key && keys.contains(d) && !kept.contains(d) {
        // Adding key → d closes a cycle when d already reaches key.
        if reaches(d, tasks[i].key) { continue }
        kept.append(d)
        edges[tasks[i].key, default: []].append(d)
      }
      tasks[i].dependsOn = kept
    }
  }
}

// MARK: - Scheduling

/// How a task should start: where its worktree branches from and the prompt it gets.
public struct RambleLaunchPlan: Equatable, Sendable {
  /// Directory whose HEAD the new worktree branches from (a dependency's worktree, or the project).
  /// Any directory in the repository (the project), for running git.
  public var baseCWD: String
  /// Branch the new worktree starts from (the first finished dependency's), or nil for the
  /// project's HEAD. A branch, not a checkout, so switching that checkout doesn't matter.
  public var baseRef: String?
  public var branch: String
  public var prompt: String
}

public enum RambleScheduler {
  /// Keys to approve for `key`: the task itself plus every proposed task it (transitively)
  /// depends on, since a dependent can't start without them.
  public static func approvalSet(for key: String, in ramble: Ramble) -> [String] {
    var out: [String] = []
    var stack = [key]
    while let k = stack.popLast() {
      guard !out.contains(k), let t = ramble.task(k), t.status == .proposed else { continue }
      out.append(k)
      stack.append(contentsOf: t.dependsOn)
    }
    return out
  }

  /// A dependency no longer blocks once it finished, was dismissed, or disappeared.
  public static func isSatisfied(_ dep: String, in ramble: Ramble) -> Bool {
    guard let t = ramble.task(dep) else { return true }
    return t.status == .dismissed || t.completed
  }

  /// Dependencies still blocking `task`.
  public static func blockers(of task: RambleTask, in ramble: Ramble) -> [RambleTask] {
    task.dependsOn.filter { !isSatisfied($0, in: ramble) }.compactMap { ramble.task($0) }
  }

  /// Queued tasks whose dependencies are all satisfied.
  public static func ready(in ramble: Ramble) -> [RambleTask] {
    ramble.tasks.filter { $0.status == .queued && blockers(of: $0, in: ramble).isEmpty }
  }

  /// Every kept task has started (nothing proposed, queued or launching) and at least
  /// one did: the ramble has done its job. An all-dismissed board stays for revising.
  public static func isFinished(_ ramble: Ramble) -> Bool {
    let kept = ramble.tasks.filter { $0.status != .dismissed }
    return !ramble.pendingRevision && !kept.isEmpty && kept.allSatisfy { $0.status == .started && $0.dispatched }
  }

  /// True when another live task builds on `task`.
  public static func hasDependents(_ task: RambleTask, in ramble: Ramble) -> Bool {
    ramble.tasks.contains { $0.status != .dismissed && $0.dependsOn.contains(task.key) }
  }

  /// Only finished dependencies count: branch from the first one's branch and name the
  /// rest (by branch, even if their thread was deleted) to merge.
  /// Unfinished ones (“Start Now”) are named so the agent doesn't assume their work is there.
  public static func launchPlan(
    for task: RambleTask, in ramble: Ramble, projectPath: String, threads: [UUID: ThreadInfo],
    suffix: String = String(UUID().uuidString.prefix(6)).lowercased()
  ) -> RambleLaunchPlan {
    let deps = task.dependsOn.compactMap { ramble.task($0) }.filter { $0.status != .dismissed }
    let finished: [(task: RambleTask, branch: String)] = deps.filter(\.completed).compactMap { t in
      guard let branch = t.branch ?? t.threadID.flatMap({ threads[$0] })?.branch else { return nil }
      return (t, branch)
    }
    let baseIndex = finished.isEmpty ? nil : 0
    var notes: [String] = []
    if let i = baseIndex {
      notes.append(
        "This task builds on “\(finished[i].task.title)”, whose work is already on your branch (based on `\(finished[i].branch)`).")
    }
    let merges = finished.indices.filter { $0 != baseIndex }.map { finished[$0] }
    if !merges.isEmpty {
      let list = merges.map { "`\($0.branch)` (“\($0.task.title)”)" }.joined(separator: ", ")
      notes.append(
        "Before starting, merge these branches, which hold work this task depends on: \(list). "
          + "Use `git merge --no-edit <branch>` and resolve any conflicts carefully.")
    }
    let unfinished = deps.filter { !$0.completed }
    if !unfinished.isEmpty {
      let list = unfinished.map { "“\($0.title)”" }.joined(separator: ", ")
      notes.append(
        "This task was started before \(list) finished; that work is not on your branch, so don't rely on it.")
    }
    if hasDependents(task, in: ramble) {
      notes.append(
        "Other tasks will build on this branch. When you finish, commit your work on it with a clear message.")
    }
    var prompt = task.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    if !notes.isEmpty {
      prompt += "\n\n---\n" + notes.map { "- \($0)" }.joined(separator: "\n")
    }
    let branch = task.branch?.trimmingCharacters(in: .whitespaces).nilIfEmpty
      ?? "ramble/\(slug(task.title))-\(suffix)"
    return RambleLaunchPlan(
      baseCWD: projectPath, baseRef: baseIndex.map { finished[$0].branch }, branch: branch, prompt: prompt)
  }

  public static func slug(_ text: String) -> String {
    let cleaned = text.lowercased().map { ch -> Character in
      (ch.isASCII && (ch.isLetter || ch.isNumber)) ? ch : "-"
    }
    let s = String(cleaned).split(separator: "-").prefix(5).joined(separator: "-")
    return s.isEmpty ? "task" : s
  }

  /// Whether a turn that ended with `stopReason` counts as the task having finished.
  public static func countsAsCompletion(stopReason: String?) -> Bool {
    switch stopReason {
    case "cancelled", "refusal": return false
    default: return true
    }
  }
}

extension String {
  fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
