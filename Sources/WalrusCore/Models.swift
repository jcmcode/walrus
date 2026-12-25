import Foundation

// Keep shared UI and ACP model changes additive.

public struct Project: Codable, Identifiable, Hashable, Sendable {
  public var id: UUID
  public var name: String
  public var path: String  // absolute path to the repo root
  public var threadOrder: [UUID]?  // thread and group IDs after a manual sidebar reorder
  /// The sidebar owns membership so live session updates cannot overwrite it.
  public internal(set) var threadGroups: [ThreadGroup]?
  /// Accent key from `ProjectColors.palette` (nil → derived from the id). Older indexes omit it.
  public var color: String?
  /// Agent new threads in this project start with (nil → `lastAgent`, then the global default).
  public var defaultAgent: String?
  /// Agent most recently used to start a thread in this project.
  public var lastAgent: String?
  /// This project's Status settings override and last report. Older indexes omit it.
  public var status: ProjectStatus?
  /// Keep pin order on the project because live sessions overwrite ThreadInfo. Optional in older
  /// indexes.
  public internal(set) var pinnedThreads: [UUID]?
  /// Model, effort and mode last chosen in the New Thread sheet, per agent ID. Older indexes omit it.
  public internal(set) var lastLaunch: [String: ThreadLaunchOptions]?
  /// Only users may configure worktree copies and commands in-app. Never load them from the
  /// repository. Legacy indexes omit this.
  public var worktreeSetup: WorktreeSetup?
  /// Keep unified chat IDs outside session-overwritten ThreadInfo. Older indexes omit them.
  public internal(set) var unifiedThreads: [UUID]?
  /// Commands the user saved or last ran from the terminal panel's Run menu. Older indexes omit it.
  public var terminalCommands: TerminalCommands?
  /// Remote projects use an empty RemoteAnchor for path. Legacy indexes omit this field.
  public internal(set) var remote: RemoteLocation?
  /// Device copies where local project threads can run. Absent in older indexes.
  public internal(set) var copies: [RemoteCopy]?

  public init(id: UUID = UUID(), name: String, path: String) {
    self.id = id
    self.name = name
    self.path = path
  }

  /// Optional feature data may differ across builds. Keep the project readable if it cannot decode.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    path = try c.decode(String.self, forKey: .path)
    // Only identity is required. Log and discard bad preferences or caches individually to preserve
    // the project.
    func field<V: Decodable>(_ key: CodingKeys, _ type: V.Type) -> V? {
      c.lenient(type, forKey: key, in: "project", decoder: decoder)
    }
    threadOrder = field(.threadOrder, [UUID].self)
    threadGroups = field(.threadGroups, [ThreadGroup].self)
    color = field(.color, String.self)
    defaultAgent = field(.defaultAgent, String.self)
    lastAgent = field(.lastAgent, String.self)
    status = field(.status, ProjectStatus.self)
    pinnedThreads = field(.pinnedThreads, [UUID].self)
    lastLaunch = field(.lastLaunch, [String: ThreadLaunchOptions].self)
    worktreeSetup = field(.worktreeSetup, WorktreeSetup.self)
    unifiedThreads = field(.unifiedThreads, [UUID].self)
    terminalCommands = field(.terminalCommands, TerminalCommands.self)
    // Losing this can't turn the project into a local one: its path is still an anchor.
    remote = field(.remote, RemoteLocation.self)
    copies = c.lossyArray(RemoteCopy.self, forKey: .copies, in: "project", decoder: decoder)
  }
}

/// A chat thread with one agent, bound to a working directory (repo root or worktree).
public struct ThreadInfo: Codable, Identifiable, Hashable, Sendable {
  public var id: UUID
  public var projectID: UUID
  public var agent: String  // AgentSpec.id
  public var title: String
  public var cwd: String
  public var branch: String?
  public var isWorktree: Bool
  /// cwd may be a subdirectory. Legacy indexes use it as the worktree root.
  public var worktreePath: String?
  /// Resolved commit SHA the worktree branch was created from. Older indexes omit it.
  public var worktreeBaseSHA: String?
  /// Child baseline after inherited changes, otherwise worktreeBaseSHA. Absent in older indexes.
  public var worktreeBaselineSHA: String?
  /// For device worktrees cwd anchors the project copy and branch names the worktree branch. Nil for
  /// the copy itself or legacy indexes.
  public var remotePath: String?
  /// Reconnect on launch because remote turns continue while disconnected. Absent in older indexes.
  public var remoteTurn: Bool?
  public var acpSessionID: String?  // set once the agent created/loaded a session
  /// True while the agent's terminal UI owns the conversation. Older indexes omit it.
  public var terminalHandoff: Bool?
  public var model: String?
  public var mode: String?
  /// Reapply by option ID on connect. Store subagent effort under "effort" until the real ID is
  /// known. Absent in older indexes.
  public var settings: [String: String]?
  public var created: Date
  public var updated: Date
  public var archived: Bool
  /// GitHub issue/PR this thread was assigned from (nil for ordinary threads).
  public var linkedItem: GitHubRef?
  /// Parent thread when this session was spawned as a Walrus cross-agent subagent.
  public var parentThreadID: UUID?
  /// Nesting depth for cross-agent subagents (nil/0 = top-level user thread).
  public var subagentDepth: Int?
  /// Optional short role label shown in the subagent strip (e.g. "Code review").
  public var subagentRole: String?
  /// Ramble this thread belongs to: a task it launched, or its planner. Older indexes omit it.
  public var rambleID: UUID?
  /// The `RambleTask.key` this thread runs (nil for the planner).
  public var rambleTaskKey: String?
  /// The ramble's hidden planner session (never shown in the sidebar).
  @HelperFlag public var isRamblePlanner: Bool? = nil
  /// A per-project Status run's hidden read-only session (see `StatusFeature`). Older indexes omit it.
  @HelperFlag public var isStatusAgent: Bool? = nil
  /// Keep sessions grouped after the originating ramble deletes itself.
  public var rambleTitle: String?
  /// Pending switch row ID. Include AgentHandoff with the next prompt, then clear it. Legacy indexes
  /// omit it.
  public var pendingAgentHandoff: String?

  public var isSubagent: Bool { parentThreadID != nil }
  /// Hide helpers from navigation, layouts and notifications. Allow read/search permissions only,
  /// with no Walrus MCP or subagent bridge access.
  public var isHidden: Bool { isRamblePlanner == true || isStatusAgent == true }

  /// Root path of this thread's worktree (falls back to `cwd` for legacy threads).
  public var effectiveWorktreePath: String { worktreePath ?? cwd }

  public init(
    id: UUID = UUID(), projectID: UUID, agent: String, title: String = "New thread",
    cwd: String, branch: String? = nil, isWorktree: Bool = false,
    worktreePath: String? = nil, worktreeBaseSHA: String? = nil, worktreeBaselineSHA: String? = nil,
    parentThreadID: UUID? = nil, subagentDepth: Int? = nil, subagentRole: String? = nil
  ) {
    self.id = id
    self.projectID = projectID
    self.agent = agent
    self.title = title
    self.cwd = cwd
    self.branch = branch
    self.isWorktree = isWorktree
    self.worktreePath = worktreePath
    self.worktreeBaseSHA = worktreeBaseSHA
    self.worktreeBaselineSHA = worktreeBaselineSHA
    self.created = Date()
    self.updated = Date()
    self.archived = false
    self.parentThreadID = parentThreadID
    self.subagentDepth = subagentDepth
    self.subagentRole = subagentRole
  }
}

/// Decode helper flags independently to preserve the thread. Treat malformed flags as true so
/// helpers stay hidden and can't run automatically. Preserve Bool? encoding.
@propertyWrapper
public struct HelperFlag: Codable, Hashable, Sendable {
  public var wrappedValue: Bool?
  public init(wrappedValue: Bool?) { self.wrappedValue = wrappedValue }

  public init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if c.decodeNil() {
      wrappedValue = nil
    } else if let b = try? c.decode(Bool.self) {
      wrappedValue = b
    } else if let n = try? c.decode(Int.self) {
      wrappedValue = n != 0
    } else if let s = try? c.decode(String.self) {
      let v = s.trimmingCharacters(in: .whitespaces).lowercased()
      wrappedValue = !["false", "no", "0", "off"].contains(v)
    } else {
      wrappedValue = true
    }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    try c.encode(wrappedValue)
  }
}

extension KeyedDecodingContainer {
  /// Missing helper flags decode as nil under synthesized Decodable.
  public func decode(_ type: HelperFlag.Type, forKey key: Key) throws -> HelperFlag {
    try decodeIfPresent(type, forKey: key) ?? HelperFlag(wrappedValue: nil)
  }
}

extension KeyedEncodingContainer {
  /// Omit nil flags to preserve optional encoding.
  public mutating func encode(_ value: HelperFlag, forKey key: Key) throws {
    try encodeIfPresent(value.wrappedValue, forKey: key)
  }
}

public enum ThreadStatus: String, Codable, Sendable {
  case idle  // nothing running
  case starting  // agent process launching / session being created
  case working  // turn in progress
  case needsInput  // waiting on a permission decision
  case error
}

// MARK: - Transcript

public struct ChatItem: Identifiable, Codable, Hashable, Sendable {
  public enum Kind: String, Codable, Sendable {
    case user, assistant, thought, tool, plan, error, info
  }

  public var id: String
  public var kind: Kind
  public var text: String  // markdown for assistant/user/thought, message for error/info
  public var tool: ToolInfo?
  public var plan: [PlanEntry]?
  public var date: Date
  /// Files / images attached to a user message (additive; nil for older transcripts).
  public var attachments: [Attachment]?
  /// Turn duration in seconds on the final reply. Nil for older transcripts and hosts.
  public var worked: TimeInterval?
  /// Extra deliveries to an agent that already received this message. See ThreadSession.replayTail.
  public var resent: Int?
  /// Undelivered prompt retained because no composer could take it. Exclude from session/load turn
  /// alignment.
  public var unsent: Bool?
  /// The agent process clears this queue marker on write. After a crash settleOrphanedQueue treats
  /// surviving markers as unsent. Older builds omit it.
  public var awaitingSend: Bool?
  /// A write in progress at save time may have reached the agent. Resolve queued or orphaned rows
  /// through session/load replayAlignment.
  public var dispatched: Bool?
  /// Hash rendered attachment prompts so replay survives file changes and unavailable volumes.
  package var promptDigests: [Data]?
  /// Marks an agent switch. Older builds display the info text.
  public var agentSwitch: AgentSwitchNote?

  public init(
    id: String = UUID().uuidString, kind: Kind, text: String = "", tool: ToolInfo? = nil,
    plan: [PlanEntry]? = nil, date: Date = Date(), attachments: [Attachment]? = nil,
    worked: TimeInterval? = nil
  ) {
    self.attachments = attachments
    self.worked = worked
    self.id = id
    self.kind = kind
    self.text = text
    self.tool = tool
    self.plan = plan
    self.date = date
  }
}

public struct Attachment: Codable, Hashable, Sendable, Identifiable {
  public enum Kind: String, Codable, Sendable { case file, image }
  public var id: String
  public var kind: Kind
  public var path: String  // absolute path on disk
  public var name: String  // display name (relative path for @mentions)
  public var mimeType: String?

  public init(
    id: String = UUID().uuidString, kind: Kind, path: String, name: String? = nil,
    mimeType: String? = nil
  ) {
    self.id = id
    self.kind = kind
    self.path = path
    self.name = name ?? (path as NSString).lastPathComponent
    self.mimeType = mimeType
  }
}

public struct ToolInfo: Codable, Hashable, Sendable {
  public var id: String  // ACP toolCallId
  public var title: String
  public var kind: String?  // read, edit, delete, move, search, execute, think, fetch, other
  public var status: String  // pending, in_progress, completed, failed
  public var content: [ToolContent]
  public var locations: [String]
  public var rawInput: String?  // pretty JSON, for the expanded view
  public var rawOutput: String?

  /// Keep Find and expanded rows consistent when adapters mix terminal references, streamed stdout
  /// and formatted output.
  package var displayedContent: [ToolContent] {
    guard let rawOutput else { return content }
    for entry in content {
      switch entry {
      case .diff: return content
      case .text(let text) where text.contains(where: { !$0.isWhitespace }): return content
      default: continue
      }
    }
    let trimmed = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed != "exit code 0", trimmed != "{}" else { return content }
    return content + [.text(rawOutput)]
  }

  /// Events from Claude Agent/Task or Codex spawn. Nil in older transcripts.
  public var subagent: SubagentInfo?

  public init(
    id: String, title: String, kind: String? = nil, status: String = "pending",
    content: [ToolContent] = [], locations: [String] = [], rawInput: String? = nil,
    rawOutput: String? = nil, subagent: SubagentInfo? = nil
  ) {
    self.subagent = subagent
    self.id = id
    self.title = title
    self.kind = kind
    self.status = status
    self.content = content
    self.locations = locations
    self.rawInput = rawInput
    self.rawOutput = rawOutput
  }
}

public enum ToolContent: Codable, Hashable, Sendable {
  case text(String)
  case diff(path: String, oldText: String?, newText: String)
  case terminal(id: String)
}

public struct PlanEntry: Codable, Hashable, Sendable {
  public var content: String
  public var status: String  // pending, in_progress, completed
  public var priority: String?

  public init(content: String, status: String, priority: String? = nil) {
    self.content = content
    self.status = status
    self.priority = priority
  }
}

// MARK: - Interactive state (not persisted)

public struct PermissionOption: Codable, Hashable, Sendable, Identifiable {
  public var id: String  // optionId
  public var name: String
  public var kind: String  // allow_once, allow_always, reject_once, reject_always

  public init(id: String, name: String, kind: String) {
    self.id = id
    self.name = name
    self.kind = kind
  }
}

public struct PermissionPrompt: Codable, Hashable, Sendable, Identifiable {
  /// Mint unique prompt IDs in the owning session. Adapter RPC IDs repeat after reconnect and could
  /// let stale banners answer new prompts.
  public var id: String
  public var tool: ToolInfo?
  public var options: [PermissionOption]

  public init(id: String, tool: ToolInfo?, options: [PermissionOption]) {
    self.id = id
    self.tool = tool
    self.options = options
  }
}

/// A selectable value the agent advertises: a mode, a model, or an option value.
public struct SessionChoice: Codable, Hashable, Sendable, Identifiable {
  public var id: String
  public var name: String
  public var detail: String?

  public init(id: String, name: String, detail: String? = nil) {
    self.id = id
    self.name = name
    self.detail = detail
  }
}

/// A generic agent-advertised setting (e.g. reasoning effort) rendered as a picker.
public struct SessionSetting: Codable, Hashable, Sendable, Identifiable {
  public var id: String
  public var name: String
  public var current: String?
  public var choices: [SessionChoice]
  /// ACP option category (`thought_level`, `speed`, `model_config`, …) when advertised.
  public var category: String?
  public var detail: String?

  public init(
    id: String, name: String, current: String?, choices: [SessionChoice],
    category: String? = nil, detail: String? = nil
  ) {
    self.id = id
    self.name = name
    self.current = current
    self.choices = choices
    self.category = category
    self.detail = detail
  }

  private static let onValues: Set<String> = ["on", "true", "enabled", "yes", "1"]
  private static let offValues: Set<String> = ["off", "false", "disabled", "no", "0"]

  /// Two-choice on/off options render as a toggle chip rather than a dropdown.
  public var isToggle: Bool {
    guard choices.count == 2 else { return false }
    func norm(_ c: SessionChoice) -> String {
      (c.id.isEmpty ? c.name : c.id).lowercased()
    }
    let v = Set(choices.map(norm))
    return v.count == 2 && v.contains { Self.onValues.contains($0) }
      && v.contains { Self.offValues.contains($0) }
  }

  /// The "on" / "off" choice for a toggle (nil if not a toggle).
  public var onChoice: SessionChoice? {
    isToggle ? choices.first { Self.onValues.contains($0.id.lowercased()) } : nil
  }
  public var offChoice: SessionChoice? {
    isToggle ? choices.first { Self.offValues.contains($0.id.lowercased()) } : nil
  }
  public var isOn: Bool { onChoice.map { $0.id == current } ?? false }
}

// MARK: - Usage

public struct UsageGauge: Codable, Hashable, Sendable, Identifiable {
  public var id: String { label }
  public var label: String  // "5h", "7d", "weekly"
  public var percent: Double  // 0...100
  public var resetsAt: Date?

  public init(label: String, percent: Double, resetsAt: Date? = nil) {
    self.label = label
    self.percent = percent
    self.resetsAt = resetsAt
  }
}

public struct UsageSnapshot: Codable, Hashable, Sendable, Identifiable {
  public var id: String { agent }
  public var agent: String  // AgentSpec.id
  public var gauges: [UsageGauge]
  public var updated: Date?

  public init(agent: String, gauges: [UsageGauge], updated: Date? = nil) {
    self.agent = agent
    self.gauges = gauges
    self.updated = updated
  }
}
