import Foundation

/// A per-project Ramble: free-form ideas the user typed (or later dictated), the
/// hidden planner session that organizes them, and the agent tasks it proposed.
/// Approved tasks become ordinary threads tagged with `ThreadInfo.rambleID`.
public struct Ramble: Codable, Identifiable, Hashable, Sendable {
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
    self.plannerThreadID = nil
    self.entries = []
    self.summary = nil
    self.tasks = []
    self.draft = nil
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
    // A launch interrupted by quitting never got its thread; let the scheduler retry it.
    for i in tasks.indices where tasks[i].status == .launching { tasks[i].status = .queued }
  }

  public func task(_ key: String) -> RambleTask? { tasks.first { $0.key == key } }

  /// Tasks still on the board (not dismissed), in planner order.
  public var visibleTasks: [RambleTask] { tasks.filter { $0.status != .dismissed } }

  public var startedCount: Int { tasks.filter { $0.threadID != nil }.count }
  public var completedCount: Int { tasks.filter { $0.completed }.count }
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

/// One proposed agent session. The planner owns proposed tasks; once the user approves
/// one it is frozen (the planner can see it but no longer rewrite it).
public struct RambleTask: Codable, Identifiable, Hashable, Sendable {
  public enum Status: String, Codable, Sendable {
    /// On the board, waiting for the user.
    case proposed
    /// Approved; starts as soon as every dependency has finished.
    case queued
    /// Worktree being created / thread being started.
    case launching
    /// Running as `threadID`.
    case started
    case dismissed
  }

  /// Stable id chosen by the planner ("t1", "auth-refactor"), used for dependencies.
  public var key: String
  public var title: String
  public var prompt: String
  public var agent: String
  public var model: String?
  public var effort: String?
  /// Branch for the task's worktree. Nil picks `ramble/<slug>-<suffix>` at launch.
  public var branch: String?
  public var dependsOn: [String]
  /// Optional grouping label ("Foundation", "Polish").
  public var phase: String?
  /// One line on why the planner chose this agent/model/effort.
  public var rationale: String?
  public var status: Status
  /// The user changed this task by hand; the planner is told so it keeps those edits.
  public var userEdited: Bool
  public var threadID: UUID?
  /// The task's first turn finished (or the user marked it done), so dependents may start.
  public var completed: Bool
  /// Why the last launch failed (shown on the card).
  public var launchError: String?
  /// The session took its first prompt (seen working, or a turn ended). Persisted so a
  /// quit before dispatch leaves the card retryable instead of deleting the ramble.
  public var dispatched: Bool
  /// The exact first prompt sent (task prompt plus dependency notes), for a retry.
  public var sentPrompt: String?

  public var id: String { key }

  public init(
    key: String, title: String, prompt: String, agent: String, model: String? = nil,
    effort: String? = nil, branch: String? = nil, dependsOn: [String] = [], phase: String? = nil,
    rationale: String? = nil, status: Status = .proposed
  ) {
    self.key = key
    self.title = title
    self.prompt = prompt
    self.agent = agent
    self.model = model
    self.effort = effort
    self.branch = branch
    self.dependsOn = dependsOn
    self.phase = phase
    self.rationale = rationale
    self.status = status
    self.userEdited = false
    self.threadID = nil
    self.completed = false
    self.launchError = nil
    self.dispatched = false
    self.sentPrompt = nil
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
    dependsOn = try c.decodeIfPresent([String].self, forKey: .dependsOn) ?? []
    phase = try c.decodeIfPresent(String.self, forKey: .phase)
    rationale = try c.decodeIfPresent(String.self, forKey: .rationale)
    status = try c.decodeIfPresent(Status.self, forKey: .status) ?? .proposed
    userEdited = try c.decodeIfPresent(Bool.self, forKey: .userEdited) ?? false
    threadID = try c.decodeIfPresent(UUID.self, forKey: .threadID)
    completed = try c.decodeIfPresent(Bool.self, forKey: .completed) ?? false
    launchError = try c.decodeIfPresent(String.self, forKey: .launchError)
    dispatched = try c.decodeIfPresent(Bool.self, forKey: .dispatched) ?? false
    sentPrompt = try c.decodeIfPresent(String.self, forKey: .sentPrompt)
  }

  /// Approved or running: the planner may no longer rewrite it.
  public var isLocked: Bool { status == .queued || status == .launching || status == .started }
}

/// Which agent the planner runs on. Defaults to a cheap, fast model at low effort.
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
