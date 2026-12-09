import Foundation

/// A per-project Ramble: free-form ideas the user typed (or later dictated), the
/// hidden planner session that organizes them, and the agent tasks it proposed.
/// Approved tasks become ordinary threads tagged with `ThreadInfo.rambleID`.
public struct Ramble: Codable, Identifiable, Hashable, Sendable {
  /// A pre-launch read checks the saved status before restart recovery changes it.
  static let preserveLaunchStatus = CodingUserInfoKey(rawValue: "walrus.preserveRambleLaunchStatus")!

  public var id: UUID
  public var projectID: UUID
  public var title: String
  public var created: Date
  public var updated: Date
  /// The read-only planner thread (hidden from the sidebar). Nil until the first organize.
  public var plannerThreadID: UUID?
  /// Everything the user has rambled, oldest first. Kept here as well as in the planner
  /// transcript so the ramble survives a planner that is reset or swapped for another agent.
  public var entries: [RambleEntry]
  /// The planner's short read of the whole ramble (goals, constraints, open questions).
  public var summary: String?
  public var tasks: [RambleTask]
  /// Text typed but not yet sent to the planner.
  public var draft: String?
  public var archived: Bool
  /// The planner got its first message (brief + entries). False after a quit mid-prep, so
  /// the next submission restarts it instead of sending a follow-up to an unbriefed agent.
  public var plannerBriefed: Bool
  /// A submission whose plan hasn't been applied yet. The ramble never deletes itself
  /// while this is set, so a failed revision stays retryable.
  public var pendingRevision: Bool

  public init(id: UUID = UUID(), projectID: UUID, title: String = "Ramble") {
    self.id = id
    self.projectID = projectID
    self.title = title
    self.created = Date()
    self.updated = Date()
    self.entries = []
    self.tasks = []
    self.archived = false
    self.plannerBriefed = false
    self.pendingRevision = false
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    projectID = try c.decode(UUID.self, forKey: .projectID)
    title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Ramble"
    created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
    updated = try c.decodeIfPresent(Date.self, forKey: .updated) ?? created
    plannerThreadID = try c.decodeIfPresent(UUID.self, forKey: .plannerThreadID)
    entries = try c.decodeIfPresent([RambleEntry].self, forKey: .entries) ?? []
    summary = try c.decodeIfPresent(String.self, forKey: .summary)
    tasks = try c.decodeIfPresent([RambleTask].self, forKey: .tasks) ?? []
    draft = try c.decodeIfPresent(String.self, forKey: .draft)
    archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
    plannerBriefed = try c.decodeIfPresent(Bool.self, forKey: .plannerBriefed) ?? (plannerThreadID != nil)
    pendingRevision = try c.decodeIfPresent(Bool.self, forKey: .pendingRevision) ?? false
    if decoder.userInfo[Self.preserveLaunchStatus] as? Bool == true { return }
    // A launch interrupted by quitting never got its thread: hand the card back. Its saved
    // branch makes the retry reuse any checkout that launch already made.
    for i in tasks.indices where tasks[i].status == .launching {
      tasks[i].status = .proposed
      tasks[i].launchError = "Walrus quit while this was starting. Approve it again."
    }
  }

  /// The project can be changed only before the planner has seen anything. Its brief
  /// (file list, instructions, agent defaults) and any tasks and worktrees are tied to one
  /// project, so once planning starts the picker locks rather than restarting the planner
  /// and silently discarding work. To aim elsewhere after that, start a new ramble.
  public var canRetarget: Bool {
    plannerThreadID == nil && entries.isEmpty && tasks.isEmpty
  }

  /// Aim an untouched ramble at another project. False (and unchanged) once planning began.
  @discardableResult
  public mutating func retarget(to projectID: UUID) -> Bool {
    guard canRetarget else { return false }
    self.projectID = projectID
    return true
  }

  public func task(_ key: String) -> RambleTask? { tasks.first { $0.key == key } }

  /// Tasks still on the board (not dismissed), in planner order.
  public var visibleTasks: [RambleTask] { tasks.filter { $0.status != .dismissed } }

  public var startedCount: Int { tasks.filter { $0.threadID != nil }.count }
}

public struct RambleEntry: Codable, Identifiable, Hashable, Sendable {
  public var id: UUID
  public var text: String
  public var date: Date

  public init(id: UUID = UUID(), text: String, date: Date = Date()) {
    self.id = id
    self.text = text
    self.date = date
  }
}

/// One proposed agent session. Tasks are independent: each starts on its own as soon as
/// it's approved. Work that has to happen in order is one task with steps, not a chain.
/// The planner owns proposed tasks; once approved, a task is frozen.
public struct RambleTask: Codable, Identifiable, Hashable, Sendable {
  public enum Status: String, Codable, Sendable {
    /// On the board, waiting for the user.
    case proposed
    /// Worktree being created / thread being started.
    case launching
    /// Running as `threadID`.
    case started
    case dismissed
  }

  /// Stable id chosen by the planner ("t1", "auth-refactor"), kept across revisions.
  public var key: String
  public var title: String
  public var prompt: String
  public var agent: String
  public var model: String?
  public var effort: String?
  /// Branch for the task's worktree. Nil picks `ramble/<slug>-<suffix>` at launch.
  public var branch: String?
  /// Optional grouping label ("Foundation", "Polish").
  public var phase: String?
  /// One line on why the planner chose this agent/model/effort.
  public var rationale: String?
  public var status: Status
  /// The user changed this task by hand; the planner is told so it keeps those edits.
  public var userEdited: Bool
  public var threadID: UUID?
  /// Why the last launch failed (shown on the card).
  public var launchError: String?
  /// The session took its first prompt (seen working, or a turn ended). Persisted so a
  /// quit before dispatch leaves the card retryable instead of deleting the ramble.
  public var dispatched: Bool
  /// Names this launch's private receipt across a restart. The ID alone grants no setup.
  package var worktreeLaunchID: UUID?

  public var id: String { key }

  public init(
    key: String, title: String, prompt: String, agent: String, model: String? = nil,
    effort: String? = nil, branch: String? = nil, phase: String? = nil,
    rationale: String? = nil, status: Status = .proposed
  ) {
    self.key = key
    self.title = title
    self.prompt = prompt
    self.agent = agent
    self.model = model
    self.effort = effort
    self.branch = branch
    self.phase = phase
    self.rationale = rationale
    self.status = status
    self.userEdited = false
    self.dispatched = false
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    key = try c.decode(String.self, forKey: .key)
    title = try c.decodeIfPresent(String.self, forKey: .title) ?? key
    prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
    agent = try c.decodeIfPresent(String.self, forKey: .agent) ?? "claude"
    model = try c.decodeIfPresent(String.self, forKey: .model)
    effort = try c.decodeIfPresent(String.self, forKey: .effort)
    branch = try c.decodeIfPresent(String.self, forKey: .branch)
    phase = try c.decodeIfPresent(String.self, forKey: .phase)
    rationale = try c.decodeIfPresent(String.self, forKey: .rationale)
    // Unknown statuses (from other builds) fall back to proposed rather than failing the
    // whole state file.
    let raw = try c.decodeIfPresent(String.self, forKey: .status)
    status = raw.flatMap(Status.init(rawValue:)) ?? .proposed
    userEdited = try c.decodeIfPresent(Bool.self, forKey: .userEdited) ?? false
    threadID = try c.decodeIfPresent(UUID.self, forKey: .threadID)
    launchError = try c.decodeIfPresent(String.self, forKey: .launchError)
    dispatched = try c.decodeIfPresent(Bool.self, forKey: .dispatched) ?? false
    worktreeLaunchID = try? c.decode(UUID.self, forKey: .worktreeLaunchID)
    if status == .started && threadID == nil { status = .proposed }
  }

  /// Approved or running: the planner may no longer rewrite it.
  public var isLocked: Bool { status == .launching || status == .started }

  /// Git hasn't run. Return this attempt to the board with any earlier creation receipt
  /// still attached. A late save failure must not change a different attempt.
  package mutating func retryUnsavedLaunch(_ launchID: UUID, branch: String) {
    guard status == .launching, worktreeLaunchID == launchID, self.branch == branch else { return }
    status = .proposed
    launchError = "Walrus couldn't verify this launch in saved state. Check disk space and permissions, then approve again."
  }
}

/// Which agent the planner runs on. Defaults to Claude Sonnet at medium effort.
public struct PlannerSettings: Codable, Hashable, Sendable {
  public var agent: String
  public var model: String?
  public var effort: String?

  public init(agent: String = "claude", model: String? = "sonnet", effort: String? = "medium") {
    self.agent = agent
    self.model = model
    self.effort = effort
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = PlannerSettings()
    agent = try c.decodeIfPresent(String.self, forKey: .agent) ?? d.agent
    model = try c.decodeIfPresent(String.self, forKey: .model)
    effort = try c.decodeIfPresent(String.self, forKey: .effort)
  }
}
