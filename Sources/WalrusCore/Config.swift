import Foundation

/// command[0] accepts ~ and $ADAPTERS (managed install directory).
public struct AgentSpec: Codable, Hashable, Sendable, Identifiable {
  public var id: String  // stable key, e.g. "claude"
  public var name: String  // display name
  public var command: [String]  // ACP stdio server command
  public var env: [String: String]
  /// {id} expands to the ACP session ID for TUI resume.
  public var resumeCommand: String?
  /// Command for a fresh TUI session (used when there's no session id yet).
  public var tuiCommand: String?
  /// npm package to auto-install into the adapters dir, e.g. "pkg@1.2.3".
  public var npmPackage: String?
  public var enabled: Bool
  /// Attach Walrus's cross-agent MCP bridge + skill to this agent's Chat & Terminal UI sessions.
  public var canInvokeSubagents: Bool
  /// Allow other Walrus agents to launch this agent as a cross-agent subagent.
  public var allowAsSubagent: Bool

  public init(
    id: String, name: String, command: [String], env: [String: String] = [:],
    resumeCommand: String? = nil, tuiCommand: String? = nil, npmPackage: String? = nil,
    enabled: Bool = true, canInvokeSubagents: Bool = true, allowAsSubagent: Bool = true
  ) {
    self.id = id
    self.name = name
    self.command = command
    self.env = env
    self.resumeCommand = resumeCommand
    self.tuiCommand = tuiCommand
    self.npmPackage = npmPackage
    self.enabled = enabled
    self.canInvokeSubagents = canInvokeSubagents
    self.allowAsSubagent = allowAsSubagent
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    command = try c.decode([String].self, forKey: .command)
    env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
    resumeCommand = try c.decodeIfPresent(String.self, forKey: .resumeCommand)
    tuiCommand = try c.decodeIfPresent(String.self, forKey: .tuiCommand)
    npmPackage = try c.decodeIfPresent(String.self, forKey: .npmPackage)
    enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    canInvokeSubagents = try c.decodeIfPresent(Bool.self, forKey: .canInvokeSubagents) ?? true
    allowAsSubagent = try c.decodeIfPresent(Bool.self, forKey: .allowAsSubagent) ?? true
  }

  /// Main-thread PATH checks use Claude and Codex CLIs because Walrus preinstalls adapters
  /// independently.
  public var isInstalled: Bool { Self.isInstalled(self, which: Shell.which(_:path:)) }

  package static func isInstalled(_ spec: AgentSpec, which: (String, String?) -> String?) -> Bool {
    let path = spec.env["PATH"].map(Paths.expand)
    let tuiExe = CommandLine.split(spec.tuiCommand ?? spec.id).first.map(Paths.expand) ?? ""
    let tui = !tuiExe.isEmpty && (which(tuiExe, path) != nil || which(tuiExe, nil) != nil)
    if spec.npmPackage != nil { return tui }
    let acp = spec.command.first.map { which(Paths.expand($0), path) != nil } ?? false
    return acp || tui
  }

  public static let defaults: [AgentSpec] = [
    AgentSpec(
      id: "claude", name: "Claude",
      command: ["$ADAPTERS/node_modules/.bin/claude-agent-acp"],
      resumeCommand: "claude --resume {id}", tuiCommand: "claude",
      npmPackage: "@agentclientprotocol/claude-agent-acp@0.113.0"),
    AgentSpec(
      id: "codex", name: "Codex",
      command: ["$ADAPTERS/node_modules/.bin/codex-acp"],
      resumeCommand: "codex resume {id}", tuiCommand: "codex",
      npmPackage: "@agentclientprotocol/codex-acp@2.12.1"),
    AgentSpec(
      id: "agy", name: "Antigravity",
      command: ["agy", "acp"],
      resumeCommand: "agy --conversation {id}", tuiCommand: "agy"),
    AgentSpec(
      id: "grok", name: "Grok",
      command: ["grok", "agent", "--no-leader", "stdio"],
      resumeCommand: "grok --resume {id}", tuiCommand: "grok"),
    // Cursor separates ACP and CLI chats. --resume with an ACP ID opens an empty chat, so start
    // fresh.
    AgentSpec(
      id: "cursor", name: "Cursor",
      command: ["cursor-agent", "acp"], tuiCommand: "cursor-agent"),
  ]

  /// Treat legacy built-ins as already offered so migration respects deletions.
  static let legacyDefaultIDs = ["claude", "codex", "agy"]
}

/// User policy governing whether cross-agent subagents default to or may use git worktrees.
public enum SubagentWorktreePolicy: String, Codable, Hashable, Sendable, CaseIterable {
  /// Default to `"inherit"`, allow `"worktree"` when requested.
  case preferInherit = "prefer_inherit"
  /// Default to `"worktree"` inside git repos (falling back to `"inherit"` outside git), allow `"inherit"` when requested.
  case preferWorktree = "prefer_worktree"
  /// Require every subagent to run in its own git worktree (reject `"inherit"`).
  case require = "require"
  /// Forbid git worktrees for subagents (reject `"worktree"`).
  case forbid = "forbid"
}

public enum WindowMaterial: String, CaseIterable, Codable, Sendable {
  case opaque, transparent, foggy, glass
}

/// Each theme remembers its own adjustments when the user switches away and back.
public struct ThemeSurfaceOptions: Codable, Hashable, Sendable {
  public var material: WindowMaterial?
  public var tintHex: String?

  public init(material: WindowMaterial? = nil, tintHex: String? = nil) {
    self.material = material
    self.tintHex = tintHex
  }

  public init(from decoder: Decoder) throws {
    let c = try? decoder.container(keyedBy: CodingKeys.self)
    material = try? c?.decode(WindowMaterial.self, forKey: .material)
    tintHex = try? c?.decode(String.self, forKey: .tintHex)
  }
}

public struct WalrusConfig: Codable, Hashable, Sendable {
  public var agents: [AgentSpec]
  /// Machines reached over SSH (Settings › Devices). Never holds a password or key.
  public var devices: [RemoteDevice] {
    get { remoteDevices ?? [] }
    set { remoteDevices = newValue.isEmpty ? nil : newValue }
  }
  /// Disabling Devices also prevents existing remote threads from connecting.
  public var remoteDevicesEnabled: Bool {
    get { remoteDevicesOn == true }
    set { remoteDevicesOn = newValue ? true : nil }
  }
  /// Optional so that a config that never used devices is saved exactly as before.
  private var remoteDevices: [RemoteDevice]?
  private var remoteDevicesOn: Bool?
  public var defaultAgent: String {
    didSet { hasExplicitDefaultAgent = true }
  }
  /// Distinguishes the factory fallback from a saved choice, even when both name Claude.
  public private(set) var hasExplicitDefaultAgent: Bool
  public var configuredDefaultAgent: String? {
    get { hasExplicitDefaultAgent ? defaultAgent : nil }
    set {
      defaultAgent = newValue ?? Self.factoryDefaultAgent
      hasExplicitDefaultAgent = newValue != nil
    }
  }
  private static let factoryDefaultAgent = "claude"
  /// Prefer the project's last agent, then the global last agent. Disabling recall uses project or
  /// global defaults.
  public var rememberLastAgent: Bool = true
  /// "sibling" → <repo>.worktrees/<branch>; otherwise an absolute directory.
  public var worktreeRoot: String
  /// Optional for older configs. Archive may remove the checkout but preserves the branch and
  /// uncommitted work for recreation.
  public var archiveRemovesWorktree: Bool = true
  public var notifications: Bool
  /// Banner settings never filter the in-app feed.
  public var notifyNeedsInput: Bool = true
  public var notifyFinished: Bool = true
  public var notifyErrors: Bool = true
  public var notifySound: Bool = true
  public var notifyGitHub: Bool = true
  public var notifyUsage: Bool = true
  /// Per-agent window (5h or 7d). Missing or auto picks the closest limit.
  public var usageCompactWindow: [String: String] = [:]
  public var chatFontSize: Double
  /// Seconds between usage refreshes.
  public var usageRefresh: Double
  package var usageRefreshDisplaySeconds: String {
    if let wholeSeconds = Int(exactly: usageRefresh.rounded(.towardZero)) {
      return String(wholeSeconds)
    }
    return String(usageRefresh)
  }
  /// Hex accent and dark/system mode. An empty font uses Ghostty's family or SF Mono.
  public var accentHex: String
  public var componentFinish = "automatic"
  public var themeSurfaces: [String: ThemeSurfaceOptions] = [:]
  public var currentSurface: ThemeSurfaceOptions {
    get { themeSurfaces[appearance] ?? ThemeSurfaceOptions() }
    set { themeSurfaces[appearance] = newValue == ThemeSurfaceOptions() ? nil : newValue }
  }
  public var appearance: String
  /// Unknown glyph or palette IDs fall back to classic.
  public var appIcon = AppIconSettings()
  public var monoFont: String
  public var compact: Bool
  /// Use Walrus theme colors and font unless the user opts into Ghostty config.
  public var terminalUsesGhosttyConfig: Bool = false
  /// Embedded terminal font size in points (Walrus-themed terminals).
  public var terminalFontSize: Double = 13
  /// Poll GitHub (via `gh`) for each project's open issues and PRs.
  public var githubPolling: Bool
  /// Seconds between GitHub polls.
  public var githubPollInterval: Double
  /// Expose Walrus's cross-agent subagent MCP bridge to every ACP session.
  public var subagentsEnabled: Bool = true
  /// Auto-approve permission prompts inside spawned cross-agent subagents.
  public var subagentAutoApprove: Bool = true
  /// Maximum nesting depth for recursive cross-agent subagents (1 = no sub-subagents).
  public var subagentMaxDepth: Int = 3
  /// Policy controlling default and permitted git worktree usage for spawned subagents.
  public var subagentWorktreePolicy: SubagentWorktreePolicy = .preferInherit
  /// True once the user has gone through (or dismissed) the in-app cross-agent subagent setup flow.
  public var subagentsSetupComplete: Bool = false
  /// Nil lets installation infer the preference for users of versions that only tracked the file.
  public var globalSubagentSkillEnabled: Bool?
  public var planner: PlannerSettings = PlannerSettings()
  /// Status: master switch, top-bar options and the default run settings (a project may override them).
  public var status: StatusConfig = StatusConfig()
  /// Optional Dynamic Island. Off until the user enables it; see `IslandConfig`.
  public var island: IslandConfig = IslandConfig()
  /// Give every agent session the built-in Walrus browser (`browser_*` tools in the walrus MCP).
  public var browserEnabled: Bool = true
  /// New pages can stay offscreen until the user opens them from the thread.
  public var browserAutoOpen: Bool = true
  /// Let the Walrus browser open sites other than local addresses (localhost, 127.0.0.1, …).
  public var browserAllowExternal: Bool = false
  /// Accept app names, bundle IDs or ExternalEditor templates. Empty uses the default app.
  public var externalEditor: String = ""
  /// The built-in code editor (`externalEditor` is the app files open in from its menu).
  public var editor: EditorSettings = EditorSettings()
  /// ⌘N defaults to unified chat. ⇧⌘N creates the other kind. Existing threads keep their kind.
  public var unifiedByDefault: Bool = true
  /// Name new worktrees from the first message. Local is optional in Git and mandatory elsewhere.
  public var unifiedWorktreeByDefault: Bool = true
  /// Track offered built-ins to respect deletions across upgrades.
  public var knownDefaultAgents: [String] = AgentSpec.defaults.map(\.id)

  /// The walrus MCP bridge runs when any of its tool families is on.
  public var bridgeEnabled: Bool { subagentsEnabled || browserEnabled }

  public init(
    agents: [AgentSpec] = AgentSpec.defaults, defaultAgent: String? = nil,
    rememberLastAgent: Bool = true,
    worktreeRoot: String = "sibling", notifications: Bool = true, chatFontSize: Double = 13,
    usageRefresh: Double = 60, accentHex: String = "#7C9CFF", appearance: String = "dark",
    monoFont: String = "", compact: Bool = false, githubPolling: Bool = true,
    githubPollInterval: Double = 120, subagentsEnabled: Bool = true,
    subagentAutoApprove: Bool = true, subagentMaxDepth: Int = 3,
    subagentWorktreePolicy: SubagentWorktreePolicy = .preferInherit,
    subagentsSetupComplete: Bool = false, globalSubagentSkillEnabled: Bool? = nil
  ) {
    self.githubPolling = githubPolling
    self.githubPollInterval = githubPollInterval
    self.subagentsEnabled = subagentsEnabled
    self.subagentAutoApprove = subagentAutoApprove
    self.subagentMaxDepth = subagentMaxDepth
    self.subagentWorktreePolicy = subagentWorktreePolicy
    self.subagentsSetupComplete = subagentsSetupComplete
    self.globalSubagentSkillEnabled = globalSubagentSkillEnabled
    self.accentHex = accentHex
    self.appearance = appearance
    self.monoFont = monoFont
    self.compact = compact
    self.agents = agents
    self.defaultAgent = defaultAgent ?? Self.factoryDefaultAgent
    self.hasExplicitDefaultAgent = defaultAgent != nil
    self.rememberLastAgent = rememberLastAgent
    self.worktreeRoot = worktreeRoot
    self.notifications = notifications
    self.chatFontSize = chatFontSize
    self.usageRefresh = usageRefresh
  }

  // Tolerate missing keys so older/hand-written configs keep loading.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = WalrusConfig()
    // A missing key takes the default; a mistyped one still fails the decode.
    func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) throws -> T {
      try c.decodeIfPresent(T.self, forKey: key) ?? fallback
    }
    // Decode independently so one unknown value can't reset the entire config on save.
    func tolerant<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
      (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback
    }
    agents = try value(.agents, d.agents)
    remoteDevices = c.lossyArray(RemoteDevice.self, forKey: .remoteDevices, in: "config", decoder: decoder)
    remoteDevicesOn = try? c.decodeIfPresent(Bool.self, forKey: .remoteDevicesOn)
    // Append unseen built-ins only. Match IDs case-insensitively like subagent dispatch so custom
    // agents can't shadow duplicates.
    let savedKnown =
      try c.decodeIfPresent([String].self, forKey: .knownDefaultAgents) ?? AgentSpec.legacyDefaultIDs
    let known = Set(savedKnown.map { $0.lowercased() })
    let present = Set(agents.map { $0.id.lowercased() })
    agents += AgentSpec.defaults.filter {
      !known.contains($0.id.lowercased()) && !present.contains($0.id.lowercased())
    }
    // Keep ids a newer build recorded, so a downgrade and re-upgrade can't revive a deleted one.
    knownDefaultAgents = savedKnown + d.knownDefaultAgents.filter { !known.contains($0.lowercased()) }
    let savedDefault = try c.decodeIfPresent(String.self, forKey: .defaultAgent)
    defaultAgent = savedDefault ?? d.defaultAgent
    // Older configs always saved a default. Preserve it where its origin is ambiguous.
    let savedExplicit = try c.decodeIfPresent(Bool.self, forKey: .hasExplicitDefaultAgent)
    hasExplicitDefaultAgent = savedDefault != nil && (savedExplicit ?? true)
    rememberLastAgent = try value(.rememberLastAgent, d.rememberLastAgent)
    worktreeRoot = try value(.worktreeRoot, d.worktreeRoot)
    archiveRemovesWorktree = tolerant(.archiveRemovesWorktree, d.archiveRemovesWorktree)
    notifications = try value(.notifications, d.notifications)
    notifyNeedsInput = tolerant(.notifyNeedsInput, d.notifyNeedsInput)
    notifyFinished = tolerant(.notifyFinished, d.notifyFinished)
    notifyErrors = tolerant(.notifyErrors, d.notifyErrors)
    notifySound = try value(.notifySound, d.notifySound)
    notifyGitHub = try value(.notifyGitHub, d.notifyGitHub)
    notifyUsage = try value(.notifyUsage, d.notifyUsage)
    usageCompactWindow = tolerant(.usageCompactWindow, d.usageCompactWindow)
    chatFontSize = try value(.chatFontSize, d.chatFontSize)
    usageRefresh = try value(.usageRefresh, d.usageRefresh)
    accentHex = try value(.accentHex, d.accentHex)
    componentFinish = tolerant(.componentFinish, d.componentFinish)
    themeSurfaces = tolerant(.themeSurfaces, d.themeSurfaces)
    appearance = try value(.appearance, d.appearance)
    appIcon = tolerant(.appIcon, d.appIcon)
    monoFont = try value(.monoFont, d.monoFont)
    compact = try value(.compact, d.compact)
    terminalUsesGhosttyConfig = try value(.terminalUsesGhosttyConfig, d.terminalUsesGhosttyConfig)
    terminalFontSize = try value(.terminalFontSize, d.terminalFontSize)
    githubPolling = try value(.githubPolling, d.githubPolling)
    githubPollInterval = try value(.githubPollInterval, d.githubPollInterval)
    subagentsEnabled = try value(.subagentsEnabled, d.subagentsEnabled)
    subagentAutoApprove = try value(.subagentAutoApprove, d.subagentAutoApprove)
    subagentMaxDepth = try value(.subagentMaxDepth, d.subagentMaxDepth)
    subagentWorktreePolicy = tolerant(.subagentWorktreePolicy, d.subagentWorktreePolicy)
    subagentsSetupComplete = try value(.subagentsSetupComplete, d.subagentsSetupComplete)
    globalSubagentSkillEnabled = try c.decodeIfPresent(Bool.self, forKey: .globalSubagentSkillEnabled)
    planner = try value(.planner, d.planner)
    status = tolerant(.status, d.status)
    island = tolerant(.island, d.island)
    browserEnabled = try value(.browserEnabled, d.browserEnabled)
    browserAutoOpen = try value(.browserAutoOpen, d.browserAutoOpen)
    browserAllowExternal = try value(.browserAllowExternal, d.browserAllowExternal)
    externalEditor = tolerant(.externalEditor, d.externalEditor)
    editor = tolerant(.editor, d.editor)
    unifiedByDefault = tolerant(.unifiedByDefault, d.unifiedByDefault)
    unifiedWorktreeByDefault = tolerant(.unifiedWorktreeByDefault, d.unifiedWorktreeByDefault)
  }

  public func agent(_ id: String) -> AgentSpec? { agents.first { $0.id == id } }

  /// Agents to offer for new work: turned on in Settings and installed on this Mac.
  public func availableAgents(installed: (AgentSpec) -> Bool = \.isInstalled) -> [AgentSpec] {
    agents.filter { $0.enabled && installed($0) }
  }

  public static var url: URL {
    Paths.configDir.appendingPathComponent("config.json")
  }

  public static func load() -> WalrusConfig {
    guard let data = try? Data(contentsOf: url),
      let cfg = try? JSONDecoder().decode(WalrusConfig.self, from: data)
    else { return WalrusConfig() }
    return cfg
  }

  public func save() throws {
    try save(to: Self.url)
  }

  package func save(to file: URL) throws {
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    try PrivateFile.write(enc.encode(self), to: file)
  }
}

public enum Paths {
  public static var home: String { NSHomeDirectory() }

  public static var configDir: URL {
    URL(fileURLWithPath: home).appendingPathComponent(".config/walrus")
  }

  public static var supportDir: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return base.appendingPathComponent("walrus")
  }

  public static var adaptersDir: URL { supportDir.appendingPathComponent("adapters") }
  public static var threadsDir: URL { supportDir.appendingPathComponent("threads") }
  public static var stateFile: URL { supportDir.appendingPathComponent("state.json") }
  /// Unsent composer text (see `DraftStore`).
  public static var draftsFile: URL { supportDir.appendingPathComponent("drafts.json") }
  public static var agentCatalogURL: URL { supportDir.appendingPathComponent("agent-catalog.json") }
  /// Pasted / dropped images that had no file of their own (see `AttachmentStaging`).
  public static var attachmentsDir: URL { supportDir.appendingPathComponent("attachments") }
  public static var bridgeKeyFile: URL { supportDir.appendingPathComponent("bridge.key") }
  public static var bridgeSessionsDir: URL { supportDir.appendingPathComponent("bridge-sessions") }
  /// Isolate planners from project history and AGENTS.md or CLAUDE.md.
  public static var rambleDir: URL { supportDir.appendingPathComponent("ramble") }
  /// Working directory for Status runs: Walrus's own folder, for the same reasons as `rambleDir`.
  public static var statusDir: URL { supportDir.appendingPathComponent("status") }
  public static var defaultBridgeSocketPath: String { "/tmp/walrus-\(getuid()).sock" }

  public static func expand(_ s: String) -> String {
    var s = s.replacingOccurrences(of: "$ADAPTERS", with: adaptersDir.path)
    if s == "~" { s = home } else if s.hasPrefix("~/") { s = home + s.dropFirst(1) }
    return s
  }
}
