import Foundation

/// What an agent offers, as the planner and the task cards need it.
public struct AgentOffer: Codable, Hashable, Sendable {
  public var id: String
  public var name: String
  public var models: [SessionChoice]
  /// Effort levels per model id (only models a session has used are known).
  public var effortsByModel: [String: [String]]
  /// Some agents advertise an effort setting without offering any model choices.
  public var effortsWithoutModel: [String]?
  /// Modes the agent advertised (every one; subagent filtering happens elsewhere).
  public var modes: [SessionChoice]
  /// The agent's other settings (Claude's fast mode and ultracode, …) per model id, without
  /// effort. A model seen with none has an empty list; an unseen model is absent. `current`
  /// is what a new session starts with, nil when that isn't known.
  public var settingsByModel: [String: [SessionSetting]]
  /// The same, for an agent that offers no model choices.
  public var settingsWithoutModel: [SessionSetting]?
  /// The model a session starts on when none is picked, as last seen. Not always the one
  /// called "default": the user can pin a model in the agent's own settings.
  public var startModel: String?

  public init(
    id: String, name: String, models: [SessionChoice] = [], effortsByModel: [String: [String]] = [:],
    effortsWithoutModel: [String]? = nil, modes: [SessionChoice] = [],
    settingsByModel: [String: [SessionSetting]] = [:], settingsWithoutModel: [SessionSetting]? = nil,
    startModel: String? = nil
  ) {
    self.id = id
    self.name = name
    self.models = models
    self.effortsByModel = effortsByModel
    self.effortsWithoutModel = effortsWithoutModel
    self.modes = modes
    self.settingsByModel = settingsByModel
    self.settingsWithoutModel = settingsWithoutModel
    self.startModel = startModel
  }

  /// Older hosts omit newer option fields.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    models = try c.decode([SessionChoice].self, forKey: .models)
    effortsByModel = try c.decode([String: [String]].self, forKey: .effortsByModel)
    effortsWithoutModel = try c.decodeIfPresent([String].self, forKey: .effortsWithoutModel)
    // A malformed list must not make the whole offer undecodable (older/newer hosts).
    modes = (try? c.decodeIfPresent([SessionChoice].self, forKey: .modes)) ?? []
    settingsByModel =
      (try? c.decodeIfPresent([String: [SessionSetting]].self, forKey: .settingsByModel)) ?? [:]
    settingsWithoutModel = try? c.decodeIfPresent([SessionSetting].self, forKey: .settingsWithoutModel)
    startModel = try? c.decodeIfPresent(String.self, forKey: .startModel)
  }

  /// Whether any session has said which settings this agent has (possibly none). Not one that
  /// still had them in its model ids (Cursor, before Walrus asked for them apart).
  public var knowsSettings: Bool {
    (!settingsByModel.isEmpty || settingsWithoutModel != nil)
      && !models.contains { ThreadSession.modelWithoutParameters($0.id) != nil }
  }

  /// Whether that is known for every model offered, not only the ones used so far.
  public var knowsEveryModel: Bool { knowsSettings && models.allSatisfy { settingsByModel[$0.id] != nil } }

  /// Efforts for `model` (nil: the one a session starts on), falling back to every level seen
  /// on any model while this one hasn't been used. A model known to have none has none.
  public func efforts(for model: String?) -> [String] {
    if models.isEmpty, let effortsWithoutModel { return effortsWithoutModel }
    if let id = model ?? startModel {
      if let list = effortsByModel[id], !list.isEmpty { return list }
      if settingsByModel[id] != nil { return [] }
    }
    return allEfforts
  }

  /// Every level seen on any model.
  public var allEfforts: [String] {
    if models.isEmpty, let effortsWithoutModel { return effortsWithoutModel }
    var seen: [String] = []
    for list in effortsByModel.values.sorted(by: { $0.count > $1.count }) {
      for e in list where !seen.contains(e) { seen.append(e) }
    }
    return seen
  }

  /// Settings for `model` (nil: the one a session starts on), falling back to every setting seen
  /// on any model while this one hasn't been used. One it turns out not to have is dropped
  /// when the session connects.
  public func settings(for model: String?) -> [SessionSetting] {
    if models.isEmpty, let settingsWithoutModel { return settingsWithoutModel }
    if let id = model ?? startModel, let known = settingsByModel[id] { return known }
    var seen: [SessionSetting] = []
    // Sorted by model id too, so the order can't change between redraws.
    let lists = settingsByModel.sorted { ($1.value.count, $0.key) < ($0.value.count, $1.key) }
    for s in lists.flatMap(\.value) where !seen.contains(where: { $0.id == s.id }) { seen.append(s) }
    return seen
  }

  /// The settings a chat started with `launch` would have, with its picks as the current values.
  public func settings(for launch: ThreadLaunchOptions) -> [SessionSetting] {
    settings(for: launch.model).map { s in
      var s = s
      if let pick = launch.settings?[s.id] { s.current = pick }
      return s
    }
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
    - All approved tasks start at once, in parallel, each on its own branch. Tasks that touch \
    the same files are fine: the branches are merged later. Tasks never wait for each other.
    - So when work has to happen in order (one part needs another's code), make it ONE task \
    with a **Steps** section listing the stages in order, instead of separate tasks. Tell \
    that agent it may use subagents for steps that are independent of each other.

    Do this:
    1. Read the ramble closely. You may read files in the project (by absolute path) to make \
    prompts concrete: real file names, types and commands. Read only what you need. Do not \
    edit anything, run anything that changes state, or call ExitPlanMode. Do not start, \
    spawn or delegate to other agents: you only propose tasks, and the user decides what runs.
    2. Split the work into focused tasks, each one a coherent change one agent can finish \
    and verify. Merge duplicates; split anything sprawling into independent tasks, or into \
    steps of one task when they must happen in order. Fold ideas too vague to act on into \
    the summary as open questions rather than inventing requirements.
    3. Write each prompt as a refined, structured brief in Markdown with these sections: \
    **Goal**, **Context** (relevant background from the ramble and code), **Steps** (only \
    for ordered multi-stage work), **Requirements** (including every applicable rule the \
    user stated, phrased as instructions), \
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
    plan. Apply it. Rules that affect existing tasks must be written into those prompts. \
    Keep tasks independent (they all start at once); ordered work goes in one task's \
    **Steps** section.

    The current board follows. "locked" tasks are approved or running: you cannot change \
    them and should not repeat them. "user_edited" \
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
      let efforts = a.allEfforts
      line += efforts.isEmpty ? "; effort unknown, omit effort" : "; effort " + efforts.joined(separator: ", ")
      return line
    }.joined(separator: "\n")
  }

  static func boardJSON(_ board: Ramble) -> String {
    let tasks: [[String: Any]] = board.tasks.map { t in
      var o: [String: Any] = [
        "id": t.key, "title": t.title, "agent": t.agent,
        "prompt": t.prompt,
      ]
      if let m = t.model { o["model"] = m }
      if let e = t.effort { o["effort"] = e }
      if let p = t.phase { o["phase"] = p }
      switch t.status {
      case .launching, .started: o["state"] = "locked"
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

  /// Most tasks read from one reply; a plan this long is already past what a person can review.
  package static let maxTasks = 100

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
    // A runaway reply must not become hundreds of cards (and, once approved, sessions).
    for (i, t) in raw.prefix(maxTasks).enumerated() {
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
    FencedBlock.last(in: reply, tags: [fence, "json"]) { tag, body in tag != "json" || body.contains("\"tasks\"") }
  }

  /// A trimmed, non-empty string field; agents sometimes write numbers bare. `StatusParser`
  /// reads its block the same way.
  static func string(_ o: [String: Any], _ key: String) -> String? {
    let v: String?
    if let s = o[key] as? String { v = s } else if let n = o[key] as? NSNumber { v = n.stringValue } else { v = nil }
    let t = v?.trimmingCharacters(in: .whitespacesAndNewlines)
    return (t?.isEmpty == false) ? t : nil
  }

  // MARK: - Merging

  /// Fold a proposal into the board. Locked tasks never change; proposed tasks are replaced
  /// by the planner's versions (it was shown the user's edits); proposed tasks it dropped are
  /// removed; dismissed ones stay dismissed unless it proposes them again.
  /// Unknown agents fall back to `defaultAgent`.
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
      if let old = ramble.task(t.key), let b = old.branch {
        t.branch = b
        t.worktreeLaunchID = old.worktreeLaunchID
      }
      incoming.append(t)
    }
    let incomingKeys = Set(incoming.map(\.key))
    let dismissed = ramble.tasks.filter { $0.status == .dismissed && !incomingKeys.contains($0.key) }
    ramble.tasks = locked + incoming + dismissed
    ramble.updated = Date()
  }
}

// MARK: - Launching

/// How a task starts: its worktree branch (from the project's HEAD) and first prompt.
public struct RambleLaunchPlan: Equatable, Sendable {
  public var branch: String
  public var prompt: String
}

public enum RambleScheduler {
  public static func launchPlan(
    for task: RambleTask, suffix: String = String(UUID().uuidString.prefix(6)).lowercased()
  ) -> RambleLaunchPlan {
    let custom = task.branch?.trimmingCharacters(in: .whitespaces) ?? ""
    let branch = custom.isEmpty ? "ramble/\(slug(task.title))-\(suffix)" : custom
    return RambleLaunchPlan(branch: branch, prompt: task.prompt.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  /// Every kept task has started and taken its first prompt, and no revision is pending:
  /// the ramble has done its job. An all-dismissed board stays for revising.
  public static func isFinished(_ ramble: Ramble) -> Bool {
    let kept = ramble.tasks.filter { $0.status != .dismissed }
    return !ramble.pendingRevision && !kept.isEmpty && kept.allSatisfy { $0.status == .started && $0.dispatched }
  }

  public static func slug(_ text: String, words: Int = 5) -> String {
    let cleaned = text.lowercased().map { ch -> Character in
      (ch.isASCII && (ch.isLetter || ch.isNumber)) ? ch : "-"
    }
    let s = String(cleaned).split(separator: "-").prefix(words).joined(separator: "-")
    return s.isEmpty ? "task" : s
  }
}

@MainActor
extension ThreadSession {
  /// The planner is read-only: let it read the project (outside its own folder), refuse
  /// anything else, including leaving plan mode.
  public func answerPlannerPermission() {
    guard let p = permission else { return }
    let readOnly = ["read", "search"].contains(p.tool?.kind ?? "")
    let pick =
      readOnly
      ? p.options.first { $0.kind == "allow_once" } ?? p.options.first { $0.kind.hasPrefix("allow") }
      : p.options.first { $0.kind == "reject_once" } ?? p.options.first { $0.kind.hasPrefix("reject") }
    if let pick {
      respond(promptID: p.id, optionID: pick.id)
    } else {
      cancel()  // nothing safe to choose: stop the turn rather than leave it waiting
    }
  }

  /// The assistant text after the last user message (a reply may be split by tool calls).
  public var latestAssistantReply: String {
    SubagentCoordinator.itemsSinceLastUser(items).filter { $0.kind == .assistant }.map(\.text)
      .joined(separator: "\n\n")
  }
}
