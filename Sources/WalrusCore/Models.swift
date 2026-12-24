import Foundation

// Shared data model. UI and the ACP layer both build on these types, so keep
// changes additive.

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
  /// Threads kept in a block at the top of the sidebar, in block order. Stored here because
  /// live sessions overwrite `ThreadInfo`. Older indexes omit it.
  public internal(set) var pinnedThreads: [UUID]?
  /// Model, effort and mode last chosen in the New Thread sheet, per agent ID. Older indexes omit it.
  public internal(set) var lastLaunch: [String: ThreadLaunchOptions]?
  /// Files to copy and a command to run in each worktree Walrus creates for this project.
  /// Only ever set by the user in the app, never read from the repository. Older indexes omit it.
  public var worktreeSetup: WorktreeSetup?
  /// Threads shown as unified chats (one chat, any agent underneath) rather than agent
  /// sessions. Stored here, like `pinnedThreads`, because live sessions overwrite
  /// `ThreadInfo`. Older indexes omit it.
  public internal(set) var unifiedThreads: [UUID]?
  /// Commands the user saved or last ran from the terminal panel's Run menu. Older indexes omit it.
  public var terminalCommands: TerminalCommands?
  /// Where the project is when that isn't this Mac; `path` is then an empty `RemoteAnchor`.
  /// Older indexes omit it.
  public internal(set) var remote: RemoteLocation?
  /// Copies of this local project's repository on devices, where its threads can also run.
  /// Older indexes omit it.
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
    // Only the identity above is essential. Everything else is a preference or cache, so a
    // wrongly typed value loses that field (logged) and never the project, let alone the file.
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
  /// Root directory of the git worktree created for this thread when `cwd` may point to a
  /// subdirectory inside it. Older indexes omit it (falling back to `cwd`).
  public var worktreePath: String?
  /// Resolved commit SHA the worktree branch was created from. Older indexes omit it.
  public var worktreeBaseSHA: String?
  /// Commit SHA marking the child's starting baseline after any carried-over parent changes
  /// (equals `worktreeBaseSHA` when no changes were carried). Older indexes omit it.
  public var worktreeBaselineSHA: String?
  /// The worktree on its device this thread works in, made for it from the project's copy
  /// there. `cwd` is then the copy's anchor, and `branch` the worktree's branch. Nil for a
  /// thread in the copy itself. Older indexes omit it.
  public var remotePath: String?
  /// A turn was running on the device when Walrus last saw it: the agent goes on without us,
  /// so the next launch reconnects to it. Older indexes omit it.
  public var remoteTurn: Bool?
  public var acpSessionID: String?  // set once the agent created/loaded a session
  /// True while the agent's terminal UI owns the conversation. Older indexes omit it.
  public var terminalHandoff: Bool?
  public var model: String?
  public var mode: String?
  /// Chosen agent config-option values (e.g. reasoning effort), keyed by option id,
  /// re-applied on every connect like `model` / `mode`. A requested subagent effort
  /// is stored under `"effort"` until the agent's real option id is known.
  /// Older indexes omit it.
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
  /// Title of the ramble a task came from. Kept after the ramble deletes itself, so its
  /// sessions still read as a group.
  public var rambleTitle: String?
  /// Set when the user switched this thread to another agent and the new one hasn't yet
  /// been sent the conversation so far: the id of the transcript row that marks the switch
  /// (`ChatItem.agentSwitch`). The next prompt carries the handoff (`AgentHandoff`) and
  /// clears it. Older indexes omit it.
  public var pendingAgentHandoff: String?

  public var isSubagent: Bool { parentThreadID != nil }
  /// Hidden helper threads (ramble planners, status runs) stay out of the sidebar, palette,
  /// layouts and notifications. They are read-only by design: they answer only read/search
  /// permissions, get no Walrus MCP, and the subagent bridge refuses them.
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

/// A hidden-helper flag on `ThreadInfo` (`isRamblePlanner`, `isStatusAgent`). The rest of
/// `ThreadInfo` keeps its synthesized coding; only these flags decode defensively, because a
/// wrong-typed value would otherwise fail the thread and make `Store.load()` fall back to an
/// empty state. A value that isn't a recognisable boolean reads as `true`: a garbled helper is
/// safer hidden (and never offered as a runnable thread in auto mode) than shown as a normal one.
/// Encodes exactly like a plain `Bool?` (a nil flag writes no key).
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
  /// Synthesized `Decodable` calls this for `@HelperFlag` properties: a missing key is nil
  /// (like a plain optional) instead of a "key not found" error.
  public func decode(_ type: HelperFlag.Type, forKey key: Key) throws -> HelperFlag {
    try decodeIfPresent(type, forKey: key) ?? HelperFlag(wrappedValue: nil)
  }
}

extension KeyedEncodingContainer {
  /// Synthesized `Encodable` calls this for `@HelperFlag` properties: nil writes no key, as
  /// `encodeIfPresent` does for a plain optional, so the index is byte-for-byte unchanged.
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

  public var symbol: String {
    switch self {
    case .idle: "○"
    case .starting: "◌"
    case .working: "●"
    case .needsInput: "◆"
    case .error: "▲"
    }
  }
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
  /// Seconds the turn took, on the reply that ended it (additive; nil for older transcripts
  /// and for rows from a session host that predates the turn timer).
  public var worked: TimeInterval?
  /// On a user message: how many more times Retry sent it to an agent that already had it
  /// (additive; nil for nearly every row). See `ThreadSession.replayTail`.
  public var resent: Int?
  /// On a user message: the agent never received it. It was put back in the transcript
  /// because nothing could take it back to a composer (additive; nil otherwise). Such a row
  /// is not a turn, so a `session/load` replay is not lined up against it.
  public var unsent: Bool?
  /// On a user message: waiting in the queue of the process that runs the agent, not yet
  /// written to it (additive; nil otherwise, and from builds before it). That process clears
  /// it as it writes the prompt, so one found in a cached transcript outlived the queue that
  /// held it (a crash): `ThreadSession.settleOrphanedQueue` shows it as never sent.
  public var awaitingSend: Bool?
  /// On a user message still `awaitingSend` (or settled as `unsent` from it): it was being
  /// handed to the agent when last saved, so the agent may have it. A `session/load`
  /// replay decides (`ThreadSession.replayAlignment`). Additive; nil otherwise.
  public var dispatched: Bool?
  /// Exact rendered forms of an outgoing attachment prompt. Keeping their hashes lets a
  /// replay identify the turn even after an embedded file changes or its volume goes away.
  package var promptDigests: [Data]?
  /// On an info row: the thread switched agents here (additive; nil otherwise). Older builds
  /// show the row's text instead.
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

/// A file or image attached to a user message.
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

  /// Some adapters send only a terminal reference alongside streamed stdout. Keep the
  /// expanded row and Find in agreement when the adapter also supplies formatted output.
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

  /// Set when this tool call launched a subagent (claude Agent/Task, codex spawn);
  /// holds the subagent's own events. Additive; nil for older transcripts.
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
  /// Unique to this one prompt, minted by the session that owns it. Not the adapter's
  /// JSON-RPC request id, which recurs after a reconnect: an answer kept from an earlier
  /// prompt (a notification banner) must never match a later one.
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
