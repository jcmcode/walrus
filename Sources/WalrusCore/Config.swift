import Foundation

/// How to launch an agent. `command[0]` may contain `$ADAPTERS` (the managed
/// adapter install dir) and `~`.
public struct AgentSpec: Codable, Hashable, Sendable, Identifiable {
  public var id: String  // stable key, e.g. "claude"
  public var name: String  // display name
  public var command: [String]  // ACP stdio server command
  public var env: [String: String]
  /// Command to continue the same conversation in the agent's own TUI.
  /// `{id}` = ACP session id.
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

  /// Whether this agent is on this Mac, so built-ins only show up for people who have
  /// them. Cheap PATH lookups only, safe on the main thread. npm-adapter agents
  /// (Claude, Codex) count by their own CLI: Walrus pre-installs adapters for every
  /// enabled agent, so an adapter alone says nothing about the user having the agent.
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
    // No resume command: Cursor keeps ACP sessions apart from its CLI chats, so
    // `cursor-agent --resume <acp id>` opens an empty chat. Terminal UI starts a fresh one.
    AgentSpec(
      id: "cursor", name: "Cursor",
      command: ["cursor-agent", "acp"], tuiCommand: "cursor-agent"),
  ]

  /// Built-ins every config saved before `knownDefaultAgents` existed already had, so a user
  /// who deleted one of these isn't handed it back by the migration.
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
  /// Settings › Devices: agents may run on `devices`. Off hides the feature, and threads that
  /// are on a device don't connect.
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
  /// When true, new threads preselect the last agent used (per project, then globally) before
  /// falling back to `defaultAgent`. When false, new threads always start on `defaultAgent`
  /// (unless a project sets its own default).
  public var rememberLastAgent: Bool = true
  /// "sibling" → <repo>.worktrees/<branch>; otherwise an absolute directory.
  public var worktreeRoot: String
  /// Archiving a thread also removes its worktree (the branch and uncommitted work are kept,
  /// and the thread can recreate it). Off keeps the checkout on disk. Older configs omit it.
  public var archiveRemovesWorktree: Bool = true
  public var notifications: Bool
  /// Which thread events raise a system banner while `notifications` is on. The in-app feed
  /// records all of them regardless.
  public var notifyNeedsInput: Bool = true
  public var notifyFinished: Bool = true
  public var notifyErrors: Bool = true
  /// Play a sound with system notifications.
  public var notifySound: Bool = true
  /// Notify on GitHub PR CI / review changes.
  public var notifyGitHub: Bool = true
  /// Notify when a usage window gets close to its limit.
  public var notifyUsage: Bool = true
  /// Agent id → which window the compact usage chip shows ("5h", "7d"; absent or "auto" →
  /// the window closest to its limit, the original behaviour).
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
  /// Appearance: accent color (hex), "dark" | "system" mode, monospace font family
  /// (empty → the font-family from the user's Ghostty config if present, else SF Mono), UI density.
  public var accentHex: String
  public var componentFinish = "automatic"
  public var themeSurfaces: [String: ThemeSurfaceOptions] = [:]
  public var currentSurface: ThemeSurfaceOptions {
    get { themeSurfaces[appearance] ?? ThemeSurfaceOptions() }
    set { themeSurfaces[appearance] = newValue == ThemeSurfaceOptions() ? nil : newValue }
  }
  public var appearance: String
  /// The Walrus icon the Dock, Finder and menu bar show. Unknown glyph or palette ids fall back
  /// to the classic ones.
  public var appIcon = AppIconSettings()
  public var monoFont: String
  public var compact: Bool
  /// Embedded terminals: false → colors and font follow the Walrus theme (no Ghostty
  /// install needed); true → use the user's own Ghostty config instead.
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
  /// Agent, model and effort the Ramble planner runs on.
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
  /// Editor for "Open in Editor": an app name or bundle id, or a command template such as
  /// `zed {path}:{line}` (see `ExternalEditor`). Empty opens files in their default app.
  public var externalEditor: String = ""
  /// The built-in code editor (`externalEditor` is the app files open in from its menu).
  public var editor: EditorSettings = EditorSettings()
  /// Which kind of session New Thread (⌘N) makes: a unified chat (pick agent and model in the
  /// chat, the default) or, when false, an agent session (pick the agent first). The other
  /// kind is always one step away (⇧⌘N), and each thread keeps its own kind
  /// (`Project.unifiedThreads`).
  public var unifiedByDefault: Bool = true
  /// A new unified chat starts in a new worktree (named from its first message) unless the
  /// user picks Local. Projects that aren't git repositories always start Local.
  public var unifiedWorktreeByDefault: Bool = true
  /// Built-in agent ids this config has been offered, so new built-ins get added to saved
  /// agent lists once without resurrecting ones the user deleted.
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
    agents = try value(.agents, d.agents)
    remoteDevices = c.lossyArray(RemoteDevice.self, forKey: .remoteDevices, in: "config", decoder: decoder)
    remoteDevicesOn = (try? c.decodeIfPresent(Bool.self, forKey: .remoteDevicesOn)) ?? nil
    // Saved configs carry their own agent list, so append built-ins added since it was saved
    // (e.g. Grok). Ones the config has already seen stay deleted if the user removed them.
    // Ids compare ignoring case, as subagent dispatch does, so a custom "Cursor" isn't joined
    // by a built-in "cursor" it would shadow.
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
    archiveRemovesWorktree = (try? value(.archiveRemovesWorktree, d.archiveRemovesWorktree)) ?? d.archiveRemovesWorktree
    notifications = try value(.notifications, d.notifications)
    // Tolerant on their own: a garbled switch reads as on instead of failing the config.
    notifyNeedsInput = (try? value(.notifyNeedsInput, d.notifyNeedsInput)) ?? d.notifyNeedsInput
    notifyFinished = (try? value(.notifyFinished, d.notifyFinished)) ?? d.notifyFinished
    notifyErrors = (try? value(.notifyErrors, d.notifyErrors)) ?? d.notifyErrors
    notifySound = try value(.notifySound, d.notifySound)
    notifyGitHub = try value(.notifyGitHub, d.notifyGitHub)
    notifyUsage = try value(.notifyUsage, d.notifyUsage)
    usageCompactWindow =
      (try? c.decodeIfPresent([String: String].self, forKey: .usageCompactWindow)) ?? [:]
    chatFontSize = try value(.chatFontSize, d.chatFontSize)
    usageRefresh = try value(.usageRefresh, d.usageRefresh)
    accentHex = try value(.accentHex, d.accentHex)
    componentFinish = (try? c.decode(String.self, forKey: .componentFinish)) ?? "automatic"
    themeSurfaces = (try? c.decode([String: ThemeSurfaceOptions].self, forKey: .themeSurfaces)) ?? [:]
    appearance = try value(.appearance, d.appearance)
    // Tolerant: a non-string here must not fail the whole config.
    appIcon = (try? c.decodeIfPresent(AppIconSettings.self, forKey: .appIcon)) ?? d.appIcon
    monoFont = try value(.monoFont, d.monoFont)
    compact = try value(.compact, d.compact)
    terminalUsesGhosttyConfig = try value(.terminalUsesGhosttyConfig, d.terminalUsesGhosttyConfig)
    terminalFontSize = try value(.terminalFontSize, d.terminalFontSize)
    githubPolling = try value(.githubPolling, d.githubPolling)
    githubPollInterval = try value(.githubPollInterval, d.githubPollInterval)
    subagentsEnabled = try value(.subagentsEnabled, d.subagentsEnabled)
    subagentAutoApprove = try value(.subagentAutoApprove, d.subagentAutoApprove)
    subagentMaxDepth = try value(.subagentMaxDepth, d.subagentMaxDepth)
    // Tolerant: an unknown value (a typo, or a newer build's case after a downgrade)
    // must not fail the whole config, which would then be saved back as defaults.
    subagentWorktreePolicy =
      (try? c.decodeIfPresent(SubagentWorktreePolicy.self, forKey: .subagentWorktreePolicy))
      ?? d.subagentWorktreePolicy
    subagentsSetupComplete = try value(.subagentsSetupComplete, d.subagentsSetupComplete)
    globalSubagentSkillEnabled = try c.decodeIfPresent(Bool.self, forKey: .globalSubagentSkillEnabled)
    planner = try value(.planner, d.planner)
    status = (try? c.decodeIfPresent(StatusConfig.self, forKey: .status)) ?? d.status
    // Same tolerance as status: a bad island object must not fail the whole config,
    // which would then be saved back as defaults.
    island = (try? c.decodeIfPresent(IslandConfig.self, forKey: .island)) ?? d.island
    browserEnabled = try value(.browserEnabled, d.browserEnabled)
    browserAutoOpen = try value(.browserAutoOpen, d.browserAutoOpen)
    browserAllowExternal = try value(.browserAllowExternal, d.browserAllowExternal)
    // Tolerant: a non-string here must not fail the whole config.
    externalEditor = (try? c.decodeIfPresent(String.self, forKey: .externalEditor)) ?? d.externalEditor
    editor = (try? c.decodeIfPresent(EditorSettings.self, forKey: .editor)) ?? d.editor
    // Tolerant like the other switches: a garbled value reads as the default.
    unifiedByDefault = (try? c.decodeIfPresent(Bool.self, forKey: .unifiedByDefault)) ?? d.unifiedByDefault
    unifiedWorktreeByDefault =
      (try? c.decodeIfPresent(Bool.self, forKey: .unifiedWorktreeByDefault)) ?? d.unifiedWorktreeByDefault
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
    try FileManager.default.createDirectory(
      at: Paths.configDir, withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    try enc.encode(self).write(to: Self.url, options: .atomic)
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
  /// Working directory for Ramble planners: Walrus's own folder, so planner sessions stay out
  /// of the project's agent history and don't pick up its AGENTS.md / CLAUDE.md.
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
