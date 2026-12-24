import Foundation

/// Host interface connecting `SubagentCoordinator` to `AppModel` (or a test harness).
@MainActor
public protocol SubagentHost: AnyObject {
  var config: WalrusConfig { get }
  func threadInfo(for id: UUID) -> ThreadInfo?
  func childThreads(of parentID: UUID) -> [ThreadInfo]
  func allThreads() -> [ThreadInfo]
  /// Project folders: like a thread's cwd, a checkout opened as a project must survive.
  func projectPaths() -> [String]
  func unsavedWorktreeMessage(_ path: String) -> String?
  func subagentProjects() -> [Project]
  /// Publish the anchor and the device path together so a session can never start in the copy.
  func storeRemoteSubagent(_ thread: ThreadInfo) throws
  func createSubagentThread(
    parent: ThreadInfo, agent: String, title: String, role: String?, cwd: String,
    branch: String?, isWorktree: Bool, worktreePath: String?, worktreeBaseSHA: String?,
    worktreeBaselineSHA: String?, model: String?, mode: String?,
    settings: [String: String]?
  ) -> ThreadInfo
  func sessionForSubagent(_ thread: ThreadInfo) -> ThreadSession
  func existingSession(_ id: UUID) -> ThreadSession?
  /// The project's new-worktree setup and the checkout it copies from, when it has one.
  func worktreeSetup(forProject id: UUID) -> (setup: WorktreeSetup, source: String)?
  /// Surface a subagent's worktree setup failure or fork-PR skip to the user.
  func reportWorktreeSetup(_ notice: WorktreeSetupNotice)
  /// `finish_agent_worktree remove` took a subagent's checkout away; the thread stays.
  func noteWorktreeRemoved(_ notice: WorktreeRemovedNotice)
}

extension SubagentHost {
  public func unsavedWorktreeMessage(_ path: String) -> String? { nil }
  public func subagentProjects() -> [Project] { [] }
  public func storeRemoteSubagent(_ thread: ThreadInfo) throws {
    throw RemoteError(message: "This host doesn’t support device subagents.")
  }
  public func worktreeSetup(forProject id: UUID) -> (setup: WorktreeSetup, source: String)? { nil }
  public func reportWorktreeSetup(_ notice: WorktreeSetupNotice) {}
  public func noteWorktreeRemoved(_ notice: WorktreeRemovedNotice) {}
}

/// Orchestrates cross-agent subagent sessions inside Walrus.
///
/// Each child is a persistent `ThreadSession` and can spawn its own subagents
/// up to `config.subagentMaxDepth`.
@MainActor
public final class SubagentCoordinator {
  public weak var host: (any SubagentHost)?
  public let bridge: SubagentBridgeServer
  /// Maximum simultaneously active child subagents per parent thread.
  public var maxConcurrentPerParent = 8
  /// Default wait timeout in seconds when omitted by the caller.
  public var defaultTimeoutSeconds: Double = 600
  /// Where per-thread Terminal UI plugin/MCP files are staged.
  public var stagingBaseDir: URL
  /// Whether an agent is on this Mac; not-installed agents aren't offered as subagents.
  package var installedCheck: (AgentSpec) -> Bool = { $0.isInstalled } {
    didSet { installedCache = [:] }
  }
  private var installedCache: [AgentSpec: (ok: Bool, at: Date)] = [:]

  private struct Waiter {
    let threadIDs: Set<UUID>
    let onReady: () -> Void
  }

  private enum WaitMode { case all, any }

  private var activeCalls = 0
  var hasActiveCalls: Bool { activeCalls > 0 }

  private var waiters: [UUID: Waiter] = [:]
  private let catalogURL: URL?
  private let catalogWrites = DispatchQueue(label: "walrus.agent-catalog")
  /// Disk entries are useful for discovery, but only a live advertisement can validate a request.
  private var verifiedAgents = Set<String>()
  /// What each agent offered the last time one of its sessions connected, so
  /// callers can pick a model, mode and effort before spawning. Agents only advertise
  /// these once a session exists, so an agent no thread has run yet is absent.
  private var catalog: [String: AgentOptions]
  /// Sessions started only to read what an agent offers (`lookUpOptions`), by agent.
  private var lookups: [String: Lookup] = [:]
  /// Agents already looked up by this process, so one that fails isn't started again at
  /// every glance. A chat with it records its options like any other.
  private var lookedUp = Set<String>()

  private struct Lookup {
    let session: ThreadSession
    let task: Task<Void, Never>
  }

  private struct AgentOptions: Codable, Equatable, Sendable {
    var models: [SessionChoice] = []
    var modes: [SessionChoice] = []
    /// Older hosts could cache only the modes their last subagent was allowed to use.
    var modesAreComplete: Bool?
    /// Effort levels differ per model, so they're kept for each model seen.
    var effortsByModel: [String: [String]] = [:]
    var effortsWithoutModel: [String]?
    var effortID: String?
    /// Every other setting, per model like efforts (see `AgentOffer.settingsByModel`).
    /// Optional: catalogs written by older builds don't have them.
    var settingsByModel: [String: [SessionSetting]]?
    var settingsWithoutModel: [SessionSetting]?
    /// The model a new session last started on when none was asked for.
    var startModel: String?
  }

  /// A checkout occupies a child slot before its ThreadSession exists. Tickets let a
  /// cancellation invalidate an old checkout without releasing a later spawn's slot.
  private var pendingSpawns: [UUID: Set<UUID>] = [:]
  /// `finish_agent_worktree remove`s under way, by the checkout's canonical path, with the
  /// threads each one stops. The removal awaits several times (setup, processes, git), so
  /// another removal, a `send_to_agent` or a delete of the thread could otherwise start
  /// in between and act on a checkout that is half gone.
  private var worktreeRemovals: [String: Set<UUID>] = [:]
  private var removedRemoteWorktrees = Set<UUID>()
  private var removalWaiters: [CheckedContinuation<Void, Never>] = []
  /// Threads whose subagents `noteSessionCancelled` is stopping right now.
  private var cancelling: Set<UUID> = []
  private var lastStopReason: [UUID: String] = [:]
  private var lastErrorMessage: [UUID: String] = [:]
  /// Callers can supply a walrus-mcp executable when automatic discovery is unavailable.
  private let helperPath: String?
  /// Hosts the `browser_*` tools' pages: the GUI's pages, the session host's relay to them,
  /// or `acp-smoke`'s headless pages. Nil means no browser tools.
  public var browser: (any BrowserDriver)?

  /// `bridge`, `catalogURL` and `stagingBaseDir` have no defaults on purpose: a caller that
  /// left them out could touch the user's real socket, `bridge.key`, model catalog or staged
  /// session files. Pass temporary paths (or nil for `catalogURL`) and an ephemeral key to isolate.
  public init(
    bridge: SubagentBridgeServer, helperPath: String? = nil,
    catalogURL: URL?, stagingBaseDir: URL
  ) {
    self.bridge = bridge
    self.helperPath = helperPath
    self.catalogURL = catalogURL
    self.stagingBaseDir = stagingBaseDir
    catalog = catalogURL.flatMap { url in
      guard let data = try? Data(contentsOf: url) else { return nil }
      return try? JSONDecoder().decode([String: AgentOptions].self, from: data)
    } ?? [:]
    bridge.handler = { [weak self] caller, method, params in
      try await self?.handleBridgeRequest(caller: caller, method: method, params: params) ?? .null
    }
  }

  public var resolvedHelperPath: String? { helperPath ?? Self.resolveHelperExecutable() }

  /// Snapshot of how ready each configured agent is for Chat (ACP) and Terminal UI.
  public struct AgentReadiness: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let enabled: Bool
    /// Chat can launch the ACP command or install its managed adapter on demand.
    public let acpReady: Bool
    public let acpInstalled: Bool
    /// True when an npm-distributed adapter is used (requires Node 22+).
    public let usesNpmAdapter: Bool
    /// True when the required Node.js 22+ runtime is present (always true for non-npm agents).
    public let nodeReady: Bool
    public let tuiInstalled: Bool
    public let tuiMCPSupported: Bool

    /// Prefer agents with an installed ACP command or a local Terminal UI CLI and an installable
    /// adapter. Bare Node.js and npm alone do not identify an installed agent.
    public var isInstalled: Bool {
      acpReady && (acpInstalled || tuiInstalled)
    }
  }

  /// Inspect agent binaries off the main actor for Settings / Setup UI and smart defaults.
  public nonisolated static func probeReadiness(for agents: [AgentSpec]) -> [AgentReadiness] {
    probeReadiness(
      for: agents, resolveACP: { ACPAgent.resolve($0) != nil },
      which: Shell.which(_:path:), hasSupportedNode: AdapterInstaller.hasSupportedNode(path:))
  }

  package nonisolated static func probeReadiness(
    for agents: [AgentSpec],
    resolveACP: (AgentSpec) -> Bool,
    which: (String, String?) -> String?,
    hasSupportedNode: (String?) -> Bool
  ) -> [AgentReadiness] {
    var nodeByPath: [String?: Bool] = [:]
    return agents.map { spec in
      let usesNpm = spec.npmPackage != nil
      let path = spec.env["PATH"].map(Paths.expand)
      var nodeReady = true
      if usesNpm {
        nodeReady = nodeByPath[path] ?? hasSupportedNode(path)
        nodeByPath[path] = nodeReady
      }
      let adapterPresent = resolveACP(spec)
      let acpReady = nodeReady && (adapterPresent || (usesNpm && which("npm", path) != nil))
      let tuiCmd = spec.tuiCommand ?? spec.id
      let tuiExe = CommandLine.split(tuiCmd).first.map { Paths.expand($0) } ?? ""
      let tuiInstalled = !tuiExe.isEmpty && which(tuiExe, nil) != nil
      let tuiMCPSupported = !tuiExe.isEmpty && detectCLIKind(baseCommand: tuiCmd, spec: spec) != nil
      return AgentReadiness(
        id: spec.id, name: spec.name, enabled: spec.enabled,
        acpReady: acpReady, acpInstalled: adapterPresent, usesNpmAdapter: usesNpm, nodeReady: nodeReady,
        tuiInstalled: tuiInstalled, tuiMCPSupported: tuiMCPSupported)
    }
  }

  /// Resolve the `walrus-mcp` helper executable shipped beside Walrus (or in SwiftPM build output).
  public static func resolveHelperExecutable(bundleURL: URL? = Bundle.main.executableURL) -> String? {
    var candidates: [String] = []
    if let env = ProcessInfo.processInfo.environment["WALRUS_MCP_BIN"], !env.isEmpty {
      candidates.append(env)
    }
    if let exe = bundleURL {
      candidates.append(exe.deletingLastPathComponent().appendingPathComponent("walrus-mcp").path)
    }
    if let arg0 = CommandLine.arguments.first {
      let url = URL(fileURLWithPath: arg0).standardizedFileURL
      candidates.append(url.deletingLastPathComponent().appendingPathComponent("walrus-mcp").path)
    }
    return candidates.first(where: FileManager.default.isExecutableFile(atPath:)) ?? Shell.which("walrus-mcp")
  }

  /// Explicitly opt in only the app and a compatible session host. Smoke tests,
  /// catalog lookups and isolated runs have no access to the user's servers.
  package var skillStore: SkillStore?
  package var sharedMCP: SharedMCPStore?

  package func attachMCP(to session: ThreadSession) {
    session.mcpServersProvider = { [weak self, weak session] in
      guard let self, let session else { return [] }
      return self.mcpServers(for: session.thread, capabilities: session.mcpCapabilities) {
        session.mcpLaunch = $0
      }
    }
  }

  /// Walrus tools are optional, including when the bridge failed to start.
  public func mcpServers(for thread: ThreadInfo) -> [JSON] {
    mcpServers(for: thread, capabilities: nil) { _ in }
  }

  package func mcpServers(for thread: ThreadInfo, capabilities: JSON?, report: (MCPLaunch) -> Void) -> [JSON] {
    guard !thread.isHidden else { return [] }
    let list = try? sharedMCP?.read()
    let helper = resolvedHelperPath
    var result: [JSON] = []
    if let host, bridge.isRunning, offersTools(to: thread, config: host.config), let helper {
      result.append(bridge.mcpServerConfig(for: thread.id, depth: thread.subagentDepth ?? 0, helperExecutable: helper))
    }
    var launch = MCPLaunch(ids: [], unavailable: sharedMCP != nil && list == nil)
    for server in list?.servers ?? [] where server.applies(to: thread) {
      launch.ids.append(server.id)
      if let helper {
        result.append(server.entry(helper: helper, acp: true, http: capabilities?["http"]?.bool == true, store: sharedMCP))
      } else {
        launch.unavailable = true
      }
    }
    report(launch)
    return result
  }

  /// The subagent tools: on in Settings, allowed for this agent, and below the nesting limit.
  public func offersSubagentTools(to thread: ThreadInfo, config: WalrusConfig) -> Bool {
    guard !thread.isHidden, !thread.isRemote, config.subagentsEnabled else { return false }
    if let spec = config.agent(thread.agent), !spec.canInvokeSubagents { return false }
    return (thread.subagentDepth ?? 0) < max(0, config.subagentMaxDepth)
  }

  /// The browser tools: on in Settings and something hosts the pages. Subagents at any depth get them.
  public func offersBrowser(to thread: ThreadInfo, config: WalrusConfig) -> Bool {
    !thread.isHidden && !thread.isRemote && config.browserEnabled && browser != nil
  }

  /// A Ramble planner only proposes tasks: agent tools would let it start them itself, and it
  /// has no business browsing. Everyone else gets the server when any walrus tool applies.
  func offersTools(to thread: ThreadInfo, config: WalrusConfig) -> Bool {
    offersSubagentTools(to: thread, config: config) || offersBrowser(to: thread, config: config)
  }

  /// Pre-register persisted threads on app launch so live tmux Terminal UI sessions
  /// transparently reconnect and re-authenticate after a Walrus restart.
  public func registerExistingThreads(_ threads: [ThreadInfo]) {
    for t in threads where !t.archived && !t.isHidden && !t.isRemote {
      bridge.register(threadID: t.id, depth: t.subagentDepth ?? 0)
    }
  }

  /// Augment a Terminal UI launch command (`claude`, `codex`, `agy`) with per-session
  /// Walrus MCP + `walrus-subagents` skill injection without touching global agent configs.
  public func tuiLaunchCommand(baseCommand: String, spec: AgentSpec, thread: ThreadInfo,
    report: (MCPLaunch) -> Void = { _ in }) -> String {
    guard !thread.isHidden, let cliKind = Self.detectCLIKind(baseCommand: baseCommand, spec: spec) else { return baseCommand }
    let list = try? sharedMCP?.read()
    let servers = list?.servers.filter { $0.applies(to: thread) } ?? []
    var launch = MCPLaunch(ids: servers.map(\.id), unavailable: sharedMCP != nil && list == nil)
    defer { report(launch) }
    guard let helper = resolvedHelperPath else {
      launch.unavailable = launch.unavailable || !servers.isEmpty
      return baseCommand
    }
    let tools = bridge.isRunning && host.map { offersTools(to: thread, config: $0.config) } == true
    guard tools || !servers.isEmpty else { return baseCommand }
    let token = tools ? bridge.register(threadID: thread.id, depth: thread.subagentDepth ?? 0) : nil
    var entries: [String: JSON] = [:]
    for server in servers {
      // Claude already namespaces plugin entries as plugin:walrus:<name>.
      entries[cliKind == .claude ? server.name : server.agentKey] = server.entry(helper: helper, acp: false, store: sharedMCP)
    }
    func failed() -> String {
      if !servers.isEmpty { launch.unavailable = true }
      return baseCommand
    }
    switch cliKind {
    case .claude:
      guard
        let pluginDir = try? SubagentSkill.stageClaudePlugin(
          threadID: thread.id, socketPath: bridge.socketPath, token: token,
          helperExecutable: helper, baseDir: stagingBaseDir, entries: entries)
      else { return failed() }
      return Self.insertAfterFirstToken("--plugin-dir " + Shell.quote(pluginDir.path), in: baseCommand)

    case .codex:
      guard let flags = try? SubagentSkill.codexConfigFlags(
        threadID: thread.id, socketPath: bridge.socketPath, token: token, helperExecutable: helper,
        baseDir: stagingBaseDir, servers: servers, store: sharedMCP) else { return failed() }
      return Self.insertAfterFirstToken(flags.map(Shell.quote).joined(separator: " "), in: baseCommand)

    case .agy:
      guard
        let rootDir = try? SubagentSkill.stageAgyPlugin(
          threadID: thread.id, socketPath: bridge.socketPath, token: token,
          helperExecutable: helper, baseDir: stagingBaseDir, entries: entries)
      else { return failed() }
      return Self.insertAfterFirstToken("--add-dir " + Shell.quote(rootDir.path), in: baseCommand)
    }
  }

  package nonisolated static func supportsTerminalMCP(_ spec: AgentSpec) -> Bool {
    detectCLIKind(baseCommand: spec.tuiCommand ?? spec.id, spec: spec) != nil
  }

  private enum CLIKind: String { case claude, codex, agy }

  /// The command's executable name decides; the agent id is the fallback for wrappers.
  private nonisolated static func detectCLIKind(baseCommand: String, spec: AgentSpec) -> CLIKind? {
    let firstToken = CommandLine.split(baseCommand).first.map {
      ($0 as NSString).lastPathComponent.lowercased()
    }
    return firstToken.flatMap(CLIKind.init(rawValue:)) ?? CLIKind(rawValue: spec.id.lowercased())
  }

  private static func insertAfterFirstToken(_ insertion: String, in command: String) -> String {
    let trimmed = command.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return command }
    guard let space = trimmed.firstIndex(where: \.isWhitespace) else { return "\(trimmed) \(insertion)" }
    return "\(trimmed[..<space]) \(insertion)\(trimmed[space...])"
  }

  // MARK: - Session lifecycle notifications (forwarded from AppModel / host)

  /// Record what `session`'s agent advertises (wire to `ThreadSession.onOptionsChange`).
  public func noteOptions(from session: ThreadSession) {
    // The catalog says what subagents get on this Mac; another device's CLI can differ.
    guard !session.thread.isRemote else { return }
    let agent = session.thread.agent
    guard !session.models.isEmpty || !session.modes.isEmpty || !session.advertisedModes.isEmpty || !session.settings.isEmpty else {
      dropOptions(agent: agent)
      return
    }
    verifiedAgents.insert(agent)
    var o = catalog[agent] ?? AgentOptions()
    o.models = session.models
    // The full list (not the narrowed one a subagent sees): user threads offer every mode.
    o.modes = session.advertisedModes.isEmpty ? session.modes : session.advertisedModes
    o.modesAreComplete = true
    let effort = session.effortSetting
    let levels = effort?.choices.map(\.id)
    let offeredModels = Set(o.models.map(\.id))
    o.effortsWithoutModel = offeredModels.isEmpty ? levels : nil
    o.effortsByModel = o.effortsByModel.filter { offeredModels.contains($0.key) }
    if let model = session.currentModel, offeredModels.contains(model) {
      o.effortsByModel[model] = levels
    }
    // A model without effort choices doesn't mean the agent has none: keep the
    // setting id while another offered model still lists levels.
    if let id = effort?.id {
      o.effortID = id
    } else if !o.effortsByModel.values.contains(where: { !$0.isEmpty }) {
      o.effortID = nil
    }
    // Kept with the value a new session starts with, not this thread's pick: turning
    // ultracode on in one chat must not make it look on in the next new one.
    // A restored thread can't say what that is, so this model's own entry stands; another
    // model's may be out of date.
    let known = o.settingsByModel ?? [:]
    let own = session.currentModel.flatMap { known[$0] } ?? []
    let earlier = own + (o.settingsWithoutModel ?? [])
      + known.sorted { $0.key < $1.key }.flatMap(\.value)
    let others = session.settings.filter { $0.id != effort?.id }.map { s in
      var s = s
      func value(in list: [SessionSetting]) -> String? { list.first { $0.id == s.id }?.current }
      if session.currentModel == session.newSessionModel, let start = session.newSessionSettings[s.id] {
        s.current = start
      } else if let recorded = value(in: own) {
        s.current = recorded
      } else if session.newSessionModel != nil, session.thread.settings?[s.id] == nil {
        // A new session moved to this model, and nobody picked a value: it is the model's own.
      } else {
        s.current = earlier.first { $0.id == s.id && $0.current != nil }?.current
      }
      return s
    }
    o.settingsWithoutModel = offeredModels.isEmpty ? others : nil
    var byModel = (o.settingsByModel ?? [:]).filter { offeredModels.contains($0.key) }
    if let model = session.currentModel, offeredModels.contains(model) { byModel[model] = others }
    o.settingsByModel = byModel
    if let start = session.newSessionModel { o.startModel = start }
    if let start = o.startModel, !offeredModels.contains(start) { o.startModel = nil }
    guard catalog[agent] != o else { return }
    catalog[agent] = o
    saveCatalog()
  }

  /// Record what an agent said about its models all at once (`listModelSettings`).
  private func noteModelSettings(_ listed: [String: [SessionSetting]], agent: String) {
    guard var o = catalog[agent] else { return }
    for m in o.models {
      guard let settings = listed[m.id] else { continue }
      // The session itself said what its start model is set to; that beats the listing.
      if m.id == o.startModel, o.settingsByModel?[m.id] != nil { continue }
      let effort = ThreadSession.matchSetting("effort", in: settings)
      o.effortsByModel[m.id] = effort?.choices.map(\.id)
      o.settingsByModel = (o.settingsByModel ?? [:]).merging([m.id: settings.filter { $0.id != effort?.id }]) { $1 }
    }
    guard catalog[agent] != o else { return }
    catalog[agent] = o
    saveCatalog()
  }

  /// What `spec`'s sessions last advertised (empty lists when no session has connected yet).
  public func offer(for spec: AgentSpec) -> AgentOffer {
    let known = catalog[spec.id]
    return AgentOffer(
      id: spec.id, name: spec.name, models: known?.models ?? [],
      effortsByModel: known?.effortsByModel.filter { !$0.value.isEmpty } ?? [:],
      effortsWithoutModel: known?.effortsWithoutModel, modes: knownModes(agent: spec.id) ?? [],
      settingsByModel: known?.settingsByModel ?? [:], settingsWithoutModel: known?.settingsWithoutModel,
      startModel: known?.startModel)
  }

  /// A legacy subagent-only list cannot establish that the agent lacks a read-only mode.
  public func knownModes(agent: String) -> [SessionChoice]? {
    guard let entry = catalog[agent], !entry.modes.isEmpty else { return nil }
    if entry.modesAreComplete != true, ThreadSession.offeredModes(entry.modes, subagent: true) == entry.modes {
      return nil
    }
    return entry.modes
  }

  /// Drop what an agent advertised (its command or package changed).
  public func forgetOptions(agent: String) {
    lookedUp.remove(agent)
    if let old = lookups.removeValue(forKey: agent) { old.session.shutdown() }
    dropOptions(agent: agent)
  }

  /// How long an agent may take to say what it offers.
  public nonisolated static let lookupTimeout: TimeInterval = 30

  /// Learn what `spec` offers before any chat has used it, so a new chat can show its
  /// settings as soon as it is picked: start it once in Walrus' own empty folder, read what
  /// the new session advertises, and stop it. No prompt is sent. Where that is harmless
  /// (`canVisitModels`) it also selects each model, since they differ in what they have;
  /// Cursor lists that itself.
  /// Returns at once when the settings are known, were already asked for, or the adapter
  /// would have to be installed first.
  public func lookUpOptions(for spec: AgentSpec, timeout: TimeInterval = lookupTimeout) async {
    if let running = lookups[spec.id] { return await running.task.value }
    guard let catalogURL, spec.enabled, Self.needsLookup(offer(for: spec), of: spec), lookedUp.insert(spec.id).inserted else { return }
    let dir = catalogURL.deletingLastPathComponent().appendingPathComponent("probe", isDirectory: true)
    let session = ThreadSession(
      thread: ThreadInfo(projectID: UUID(), agent: spec.id, title: "Agent options", cwd: dir.path), spec: spec)
    session.onOptionsChange = { [weak self] s in
      // Not after `forgetOptions`: the command it ran is no longer this agent's.
      guard let self, self.lookups[spec.id]?.session === s else { return }
      self.noteOptions(from: s)
    }
    let task = Task { [weak self] in
      let ready = await Task.detached(priority: .userInitiated) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return !AdapterInstaller.needsInstall(spec)
      }.value
      if ready, self?.lookups[spec.id]?.session === session {
        session.connect()
        let deadline = Task {
          try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
          session.shutdown()
        }
        await session.waitForConnection()
        if Self.canVisitModels(spec) { await session.visitModels() }
        else if let listed = await session.listModelSettings(), self?.lookups[spec.id]?.session === session {
          self?.noteModelSettings(listed, agent: spec.id)
        }
        deadline.cancel()
        await session.terminate()
      } else if !ready {
        // Its adapter is still being installed: ask again the next time it is picked.
        self?.lookedUp.remove(spec.id)
      }
      if let self, self.lookups[spec.id]?.session === session { self.lookups[spec.id] = nil }
    }
    lookups[spec.id] = Lookup(session: session, task: task)
    await task.value
  }

  /// Whether selecting a model in a throwaway session leaves nothing behind. Checked for
  /// these adapters; Cursor instead saves a model set over ACP as the user's own default.
  package nonisolated static func canVisitModels(_ spec: AgentSpec) -> Bool {
    spec.command.contains { ["claude-agent-acp", "codex-acp"].contains(($0 as NSString).lastPathComponent) }
  }

  /// Whether a lookup could add to what `offer` says about `spec`.
  public nonisolated static func needsLookup(_ offer: AgentOffer, of spec: AgentSpec) -> Bool {
    !((canVisitModels(spec) || ACPAgent.isCursor(spec)) && !offer.models.isEmpty ? offer.knowsEveryModel : offer.knowsSettings)
  }

  /// Stop lookups still running (quitting).
  public func stopLookups() {
    let running = lookups.values.map(\.session)
    lookups = [:]
    for s in running { s.terminateNow(grace: 0.1) }
  }

  private func dropOptions(agent: String) {
    verifiedAgents.remove(agent)
    if catalog.removeValue(forKey: agent) != nil { saveCatalog() }
  }

  private func saveCatalog() {
    guard let catalogURL else { return }
    catalogWrites.async { [catalog] in
      try? FileManager.default.createDirectory(
        at: catalogURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? JSONEncoder().encode(catalog).write(to: catalogURL, options: .atomic)
    }
  }

  /// Finish queued snapshots before quitting or reopening the catalog in a test.
  public func flushCatalog() { catalogWrites.sync {} }

  public func noteTurnFinished(_ threadID: UUID, stopReason: String?) {
    lastStopReason[threadID] = stopReason ?? "end_turn"
    lastErrorMessage.removeValue(forKey: threadID)
    checkWaiters(changedThread: threadID)
  }

  /// A permission prompt is waiting for the user. A subagent can't get past it on its own,
  /// so a parent's wait returns and reports `needs_input` rather than hanging until timeout.
  public func noteNeedsInput(_ threadID: UUID) {
    checkWaiters(changedThread: threadID)
  }

  public func noteTurnError(_ threadID: UUID, message: String) {
    lastErrorMessage[threadID] = message
    checkWaiters(changedThread: threadID)
  }

  /// Forget the spawns `threadID` has under way without stopping the subagents it already
  /// has: its worktree is going, and those in another checkout can carry on.
  public func dropPendingSpawns(of threadID: UUID) {
    pendingSpawns.removeValue(forKey: threadID)
    checkWaiters(changedThread: threadID)
  }

  public func noteSessionCancelled(_ threadID: UUID) {
    // Saved threads whose parents form a loop must not recurse forever.
    guard cancelling.insert(threadID).inserted else { return }
    defer { cancelling.remove(threadID) }
    // Also cancel active children when a parent thread is cancelled.
    pendingSpawns.removeValue(forKey: threadID)
    guard let host else { return }
    for child in host.childThreads(of: threadID) {
      // A busy child's `onCancel` comes back here for its own children. One that ended its
      // turn may still have started agents that run (or are being checked out) in the background.
      // A prompt held back by a mode change leaves a session idle, and would run after the stop.
      if let s = host.existingSession(child.id), s.isBusy || s.hasPendingPrompts {
        s.cancel()
      } else {
        noteSessionCancelled(child.id)
      }
    }
    checkWaiters(changedThread: threadID)
  }

  /// Return once no `finish_agent_worktree remove` touching `ids` is under way. A delete of
  /// the thread (`host/delete`) and the window's own removal (`host/prepareWorktreeRemoval`)
  /// wait here, so neither runs git on a checkout the coordinator is still removing.
  public func waitForWorktreeRemovals(for ids: Set<UUID>) async {
    while worktreeRemovals.values.contains(where: { !$0.isDisjoint(with: ids) }) {
      await withCheckedContinuation { removalWaiters.append($0) }
    }
  }

  /// Whether `thread` works in a checkout a `finish_agent_worktree remove` is taking away.
  package func isRemovingWorktree(of thread: ThreadInfo) -> Bool {
    worktreeRemovals.contains { path, ids in
      ids.contains(thread.id) || (!thread.isRemote && path.hasPrefix("/") && WorktreeRelease.uses(thread, root: path))
    }
  }

  private func endWorktreeRemoval(_ path: String) {
    worktreeRemovals[path] = nil
    // Each waiter checks again for its own threads.
    let waiting = removalWaiters
    removalWaiters.removeAll()
    for waiter in waiting { waiter.resume() }
  }

  /// Get `ids`' threads out of their checkout before the window removes it while they
  /// stay (Remove Worktree, archiving). With `requireIdle`, a thread mid-turn (or with a
  /// prompt or spawn on its way) is named and nothing is stopped. Otherwise every agent is
  /// stopped and has exited, every setup has ended and no `finish_agent_worktree remove` of
  /// theirs is still running when this returns.
  package func prepareWorktreeRemoval(ids: [UUID], requireIdle: Bool) async -> WorktreeRemovalPrep {
    let sessions = ids.compactMap { id in host?.existingSession(id).map { (id, $0) } }
    if requireIdle {
      let busy = ids.first { id in
        pendingSpawns[id]?.isEmpty == false
          || sessions.contains { $0.0 == id && ($0.1.isBusy || $0.1.hasPendingPrompts) }
      }
      if let busy { return .busy(busy) }
    }
    // Each stops at once; the group returns once every agent process has exited.
    await withTaskGroup(of: Void.self) { group in
      for (_, session) in sessions { group.addTask { @MainActor in await session.shutdownAndWait() } }
      for id in ids { dropPendingSpawns(of: id) }
    }
    await WorktreeSetupRuns.cancelAndWait(ids)
    await waitForWorktreeRemovals(for: Set(ids))
    return .ready
  }

  public func noteThreadDeleted(_ threadID: UUID) {
    removedRemoteWorktrees.remove(threadID)
    WorktreeSetupRuns.cancel([threadID])
    pendingSpawns.removeValue(forKey: threadID)
    bridge.unregister(threadID: threadID)
    SubagentSkill.cleanupStagedSession(threadID: threadID, baseDir: stagingBaseDir)
    lastStopReason.removeValue(forKey: threadID)
    lastErrorMessage.removeValue(forKey: threadID)
    checkWaiters(changedThread: threadID)
  }

  // MARK: - Bridge RPC dispatch

  private func handleBridgeRequest(caller: SubagentCaller, method: String, params: JSON) async throws -> JSON {
    switch method {
    case "bridge/meta":
      return bridgeMeta(for: caller)
    case "bridge/call":
      guard let tool = params["tool"]?.string else {
        throw RPCError(code: RPCError.invalidParams, message: "Missing tool name")
      }
      return await dispatchTool(caller: caller, tool: tool, args: params["arguments"] ?? .object([:]))
    default:
      throw RPCError(code: RPCError.methodNotFound, message: "Unknown bridge method: \(method)")
    }
  }

  /// Whether `spec`, spawned by `caller`, would get the subagent tools (`offersSubagentTools`).
  private func canNest(_ spec: AgentSpec, below caller: SubagentCaller, config: WalrusConfig) -> Bool {
    spec.canInvokeSubagents && caller.depth + 1 < config.subagentMaxDepth
  }

  private struct Target: Equatable {
    let device: RemoteDevice
    let copy: RemoteCopy
  }

  private func targets(_ parent: ThreadInfo, host: any SubagentHost) -> [Target] {
    guard host.config.remoteDevicesEnabled, !parent.isRemote,
      let project = host.subagentProjects().first(where: { $0.id == parent.projectID }) else { return [] }
    var copies = project.copies ?? []
    if let location = project.remote { copies.append(RemoteCopy(id: project.id, location: location)) }
    return copies.compactMap { copy in
      host.config.devices.first { $0.id == copy.location.deviceID }.map { Target(device: $0, copy: copy) }
    }
  }

  private func devices(_ parent: ThreadInfo, host: any SubagentHost) -> [JSON] {
    guard host.config.subagentWorktreePolicy != .forbid else { return [] }
    return targets(parent, host: host).map { target in
      let agents = subagentChoices(host.config, on: target.device)
      return ["id": .string(target.device.id.uuidString.lowercased()), "name": .string(target.device.displayName),
        "agents": .array(agents.map { .string($0.id) })]
    }
  }

  private func bridgeMeta(for caller: SubagentCaller) -> JSON {
    guard let host else { return ["enabledAgents": [], "canSpawn": false] }
    let thread = host.threadInfo(for: caller.threadID)
    let agents: [JSON] = subagentChoices(host.config).map { spec in
      let modes = spawnModes(for: spec.id)
      return [
        "id": .string(spec.id),
        "name": .string(spec.name),
        "isSelf": .bool(spec.id == thread?.agent),
        "canSpawnSubagents": .bool(canNest(spec, below: caller, config: host.config)),
        "modes": modes.ids,
        "defaultMode": modes.defaultMode,
      ]
    }
    let devices = thread.map { self.devices($0, host: host) } ?? []
    let subagentTools = thread.map { offersSubagentTools(to: $0, config: host.config) } ?? false
    var meta: [String: JSON] = [
      "enabledAgents": .array(agents),
      "depth": .int(caller.depth),
      "maxDepth": .int(host.config.subagentMaxDepth),
      "canSpawn": .bool(subagentTools && (!agents.isEmpty || devices.contains { $0["agents"]?.array?.isEmpty == false })),
      "worktreePolicy": .string(host.config.subagentWorktreePolicy.rawValue),
      "features": .array(BridgeFeatures.offered(pageTools: browser?.supportsPageTools ?? true).map { .string($0) }),
      // Which tool families `walrus-mcp` lists for this caller (an unknown thread gets neither).
      "subagentTools": .bool(subagentTools),
      "browser": .bool(thread.map { offersBrowser(to: $0, config: host.config) } ?? false),
    ]
    // Left out rather than empty, so nothing about devices shows where there are none.
    if !devices.isEmpty { meta["devices"] = .array(devices) }
    return .object(meta)
  }

  private func dispatchTool(caller: SubagentCaller, tool: String, args: JSON) async -> JSON {
    activeCalls += 1
    defer { activeCalls -= 1 }
    if BrowserTools.isBrowserTool(tool) { return await handleBrowserTool(caller: caller, tool: tool, args: args) }
    do {
      // A token can exist for the browser alone (subagents off, "Can invoke" off, or the nesting
      // limit reached). Hiding the tools in tools/list isn't enough: refuse them here too.
      try requireSubagentTools(caller)
      let payload: JSON
      switch tool {
      case "list_agents": payload = try handleListAgents(caller: caller)
      case "spawn_agent": payload = try await handleSpawnAgent(caller: caller, args: args)
      case "send_to_agent": payload = try await handleSendToAgent(caller: caller, args: args)
      case "wait_agents": payload = try await handleWaitAgents(caller: caller, args: args)
      case "agent_status": payload = try handleAgentStatus(caller: caller, args: args)
      case "cancel_agent": payload = try handleCancelAgent(caller: caller, args: args)
      case "set_agent_options": payload = try await handleSetAgentOptions(caller: caller, args: args)
      case "finish_agent_worktree": payload = try await handleFinishAgentWorktree(caller: caller, args: args)
      default: return toolError("Unknown Walrus subagent tool: \(tool)")
      }
      return ["text": .string(payload.pretty), "isError": false]
    } catch {
      return toolError(errorText(error))
    }
  }

  private func toolError(_ message: String) -> JSON {
    ["text": .string("Error: \(message)"), "isError": true]
  }

  // MARK: - Tool implementations

  /// `browser_*`: the same caller checks as the subagent tools (a known thread, never a
  /// Ramble planner), then the page host does the work.
  private func handleBrowserTool(caller: SubagentCaller, tool: String, args: JSON) async -> JSON {
    do {
      let (host, thread) = try requireParent(caller)
      // An archived thread (or one under an archived parent) can't reopen a pane.
      try requireActiveLineage(thread, host: host)
      guard host.config.browserEnabled else { throw CoordinatorError("The Walrus browser is turned off in Walrus Settings.") }
      guard let browser else { throw CoordinatorError("The Walrus browser isn't available in this session.") }
      let command = try BrowserCommand(tool: tool, arguments: args)
      let request = BrowserRequest(
        thread: thread, command: command, allowExternal: host.config.browserAllowExternal,
        dialog: try BrowserDialogPolicy.parse(tool: tool, arguments: args))
      return await browser.perform(request).bridgeResult
    } catch {
      return toolError(errorText(error))
    }
  }

  private func handleListAgents(caller: SubagentCaller) throws -> JSON {
    let (host, parent) = try requireParent(caller)
    let available: [JSON] = subagentChoices(host.config)
      .map { spec in
        let modes = spawnModes(for: spec.id)
        var o: [String: JSON] = [
          "id": .string(spec.id),
          "name": .string(spec.name),
          "is_self": .bool(spec.id == parent.agent),
          // Whether it could orchestrate subagents of its own when spawned from here.
          "can_spawn_subagents": .bool(canNest(spec, below: caller, config: host.config)),
          "modes": modes.ids,
          "default_mode": modes.defaultMode,
        ]
        if let known = catalog[spec.id] {
          if !known.models.isEmpty { o["models"] = .array(known.models.map { .string($0.id) }) }
          let efforts = known.effortsByModel.filter { !$0.value.isEmpty }
          if !efforts.isEmpty {
            o["efforts_by_model"] = .object(efforts.mapValues { .array($0.map { .string($0) }) })
            o["options_note"] =
              "Effort levels are listed for the models a session has used; other models may offer different ones."
          }
        } else {
          o["options_note"] =
            "Models, modes and effort levels are learned when this agent connects. You can pass a name to spawn_agent for validation on connect."
        }
        return .object(o)
      }
    let devices = devices(parent, host: host)
    let children = host.childThreads(of: parent.id).map { summarizeChild($0, host: host) }
    var out: [String: JSON] = [
      "available_agents": .array(available),
      "can_spawn": .bool(
        host.config.subagentsEnabled && caller.depth < host.config.subagentMaxDepth
          && (!available.isEmpty || devices.contains { $0["agents"]?.array?.isEmpty == false })),
      "depth": .int(caller.depth),
      "max_depth": .int(host.config.subagentMaxDepth),
      "worktree_policy": .string(host.config.subagentWorktreePolicy.rawValue),
      "subagents": .array(children),
    ]
    if !devices.isEmpty { out["devices"] = .array(devices) }
    return .object(out)
  }

  private func handleSpawnAgent(caller: SubagentCaller, args: JSON) async throws -> JSON {
    let rawAgent = try Self.requiredString(args, "agent")
    let prompt = try Self.requiredString(args, "prompt")

    let device = try Self.optionalArgument(args["device"], { $0.isEmpty ? nil : $0 },
      invalid: { _ in "Expected a device ID or name." })
    var (host, parent, spec, target) = try spawnContext(caller, agent: rawAgent, device: device)

    let cleanRole = Self.optionalString(args["role"])
    let title = cleanRole ?? ThreadSession.title(from: prompt)
    let model = Self.optionalString(args["model"])
    let requestedMode = Self.optionalString(args["mode"])
    let mode = target == nil ? try resolveCatalogMode(requestedMode, agent: spec.id) : requestedMode
    let effort = Self.optionalString(args["effort"])
    let policy = host.config.subagentWorktreePolicy
    let requestedWorkspace = try Self.optionalArgument(
      args["workspace"], { name in ["inherit", "worktree"].first { $0 == name.lowercased() } },
      invalid: { "Invalid workspace '\($0)'. Expected 'inherit' or 'worktree'." })

    let workspace: String
    if target != nil {
      guard requestedWorkspace != "inherit" else { throw CoordinatorError("Device tasks always use a new worktree.") }
      workspace = "worktree"
    } else if let explicit = requestedWorkspace {
      if (explicit == "inherit" && policy == .require) || (explicit == "worktree" && policy == .forbid) {
        throw CoordinatorError(
          "Walrus Settings › Subagents › Where subagents work is set to “\(policy == .require ? "Always a new worktree" : "Never a new worktree")”; workspace '\(explicit)' is not allowed."
        )
      }
      workspace = explicit
    } else {
      switch policy {
      case .preferInherit, .forbid: workspace = "inherit"
      case .require: workspace = "worktree"
      case .preferWorktree:
        let parentCWD = parent.cwd
        let inRepo = await Task.detached { Git.isRepo(parentCWD) }.value
        // The parent, its settings or the request may have changed while git ran.
        (host, parent, spec, _) = try spawnContext(caller, agent: spec.id)
        guard !Task.isCancelled else { throw CoordinatorError("Subagent creation was cancelled.") }
        workspace = inRepo ? "worktree" : "inherit"
      }
    }

    let requestedBase = try Self.optionalArgument(
      args["base"], { $0.isEmpty ? nil : $0 },
      invalid: { _ in "Invalid 'base' parameter: expected a non-empty git ref, branch, or SHA." })
    let requestedChanges = try Self.optionalArgument(
      args["changes"], { WorktreeChangesMode(rawValue: $0.lowercased()) },
      invalid: { "Invalid changes value '\($0)'. Expected 'none', 'tracked', or 'all'." })

    if workspace != "worktree" {
      if requestedBase != nil {
        throw CoordinatorError("Parameter 'base' can only be used with workspace: \"worktree\".")
      }
      if requestedChanges != nil {
        throw CoordinatorError("Parameter 'changes' can only be used with workspace: \"worktree\".")
      }
    }

    let changesMode = requestedChanges ?? .none
    let wait = args["wait"]?.bool ?? true
    let timeout = clampedTimeout(args["timeout_seconds"])

    var worktree: SubagentWorktreeResult?
    if workspace == "worktree" {
      let worktreeRoot = host.config.worktreeRoot
      let slug = Self.branchSlug(agent: spec.id, role: cleanRole ?? title)
      let parentCWD = parent.cwd
      let ticket = UUID()
      pendingSpawns[parent.id, default: []].insert(ticket)
      if let target {
        let support = stagingBaseDir.deletingLastPathComponent()
        let created = await Task.detached {
          Result {
            let anchor = try RemoteAnchor.prepare(target.copy, in: support)
            let wt = try RemoteGit.createWorktree(repo: parentCWD, copy: target.copy, device: target.device,
              branch: slug, commit: requestedBase ?? "HEAD", changes: changesMode).get()
            return (anchor, wt)
          }
        }.value
        let reserved = pendingSpawns[parent.id]?.remove(ticket) != nil
        if pendingSpawns[parent.id]?.isEmpty == true { pendingSpawns[parent.id] = nil }
        let (anchor, wt) = try created.get()
        let child: ThreadInfo
        do {
          let (current, source, agent, place) = try spawnContext(caller, agent: spec.id, device: device)
          guard reserved, !Task.isCancelled, current === host, source.cwd == parentCWD,
            source.projectID == parent.projectID, place == target else {
            throw CoordinatorError("Subagent creation was cancelled or the device changed.")
          }
          var thread = ThreadInfo(projectID: source.projectID, agent: agent.id, title: title, cwd: anchor,
            branch: wt.branch, isWorktree: false, worktreeBaseSHA: wt.baseSHA, worktreeBaselineSHA: wt.baselineSHA,
            parentThreadID: source.id, subagentDepth: (source.subagentDepth ?? 0) + 1, subagentRole: cleanRole)
          thread.remotePath = wt.path
          thread.model = model
          thread.mode = mode
          thread.settings = effort.map { ["effort": $0] }
          try host.storeRemoteSubagent(thread)
          child = thread
        } catch {
          let cleanup = await Task.detached { RemoteGit.remove(wt, target.device, discardUnused: true) }.value
          if case .failure(let e) = cleanup { throw CoordinatorError("\(errorText(error)) \(e.message)") }
          throw error
        }
        let session = host.sessionForSubagent(child)
        session.send(prompt)
        // A stale device check can advertise a CLI that's gone. Cover background starts
        // too, but never discard a checkout after the agent has received a session.
        let startup = Task {
          await session.waitForConnection()
          guard session.status == .error, session.thread.acpSessionID == nil,
            host.existingSession(child.id) === session else { return }
          _ = try await removeDeviceWorktree(wt, device: target.device, child: child, host: host, unused: true)
        }
        guard wait else { return summarizeChild(child, host: host, includeOutput: false) }
        let summary = await waitAndSummarize(child, host: host, timeout: timeout)
        if session.status == .error, session.thread.acpSessionID == nil {
          try await startup.value
          return summarizeChild(child, host: host)
        }
        return summary
      }
      let created: Result<SubagentWorktreeResult, GitError> = await Task.detached {
        Git.createSubagentWorktree(
          parentCWD: parentCWD, branch: slug, root: worktreeRoot,
          base: requestedBase, changes: changesMode)
      }.value
      // Creation always returns a Result. Release this ticket on both paths, before
      // publishing the child or waiting for its turn.
      let reserved = pendingSpawns[parent.id]?.remove(ticket) != nil
      if pendingSpawns[parent.id]?.isEmpty == true { pendingSpawns.removeValue(forKey: parent.id) }
      switch created {
      case .success(let wt):
        do {
          (host, parent, spec, _) = try spawnContext(caller, agent: spec.id)
          guard reserved, !Task.isCancelled else { throw CoordinatorError("Subagent creation was cancelled.") }
        } catch {
          let handle = wt.newWorktree, skills = skillStore
          if case .failure(let cleanup) = await Task.detached(operation: { Git.discardUnusedWorktree(handle, skills: skills) }).value {
            throw CoordinatorError("\(errorText(error)) \(cleanup.message)")
          }
          throw error
        }
        worktree = wt
      case .failure(let err):
        throw CoordinatorError("Failed to create git worktree: \(err.message)")
      }
    }

    let child = host.createSubagentThread(
      parent: parent, agent: spec.id, title: title, role: cleanRole,
      cwd: worktree?.cwd ?? parent.cwd, branch: worktree?.branch ?? parent.branch, isWorktree: worktree != nil,
      worktreePath: worktree?.worktreePath, worktreeBaseSHA: worktree?.baseSHA,
      worktreeBaselineSHA: worktree?.baselineSHA, model: model, mode: mode,
      settings: effort.map { ["effort": $0] })
    // Past the last point this spawn can be abandoned, so the checkout may now gain files.
    if let worktree, let folder = FreshWorktrees.claimedFolder(worktree.freshToken, at: child.effectiveWorktreePath),
      let plan = host.worktreeSetup(forProject: child.projectID) {
      let (path, name) = (child.effectiveWorktreePath, Tmux.threadSessionName(child.id))
      if plan.setup.isWithheld(for: child, lookup: { host.threadInfo(for: $0) }) {
        // Cut from a fork pull request's thread, however many spawns ago: still the fork's code.
        NSLog("walrus: worktree setup skipped for subagent %@: it descends from a fork pull request's thread", name)
        host.reportWorktreeSetup(WorktreeSetupNotice(thread: child))
      } else {
        // Tracked, so deleting the child stops it; its result is read, so no status file is left.
        WorktreeSetupRuns.start(thread: child.id, setup: plan.setup, from: plan.source, to: path, folder: folder, session: name,
          skillDirectory: skillStore?.directory) { [weak self] update in
          NSLog("walrus: worktree setup for subagent %@: %@", name, update.lines.joined(separator: " | "))
          await self?.reportWorktreeSetup(child, update)
        }
      }
    }
    let session = host.sessionForSubagent(child)
    session.send(prompt)

    guard wait else { return summarizeChild(child, host: host, includeOutput: false) }
    return await waitAndSummarize(child, host: host, timeout: timeout)
  }

  private func reportWorktreeSetup(_ child: ThreadInfo, _ update: WorktreeSetupRuns.Update) {
    host?.reportWorktreeSetup(WorktreeSetupNotice(thread: child, lines: update.lines, isFailure: update.isFailure))
  }

  private func handleSendToAgent(caller: SubagentCaller, args: JSON) async throws -> JSON {
    let (host, parent) = try requireParent(caller)
    let idRaw = try requireChildID(args)
    let message = try Self.requiredString(args, "message")
    let child = try resolveOwnedChild(idRaw, parentID: parent.id, host: host)
    let wait = args["wait"]?.bool ?? true
    let timeout = clampedTimeout(args["timeout_seconds"])
    let childIDStr = child.id.uuidString.lowercased()
    // A message now would start the agent in a checkout on its way out.
    if isRemovingWorktree(of: child) {
      throw CoordinatorError(
        "Subagent '\(childIDStr)' can't continue: its worktree is being removed (finish_agent_worktree remove).")
    }
    // After finish_agent_worktree remove the thread still points into the deleted
    // checkout; the agent would fail to start there with a less useful error.
    if child.isRemote {
      guard !removedRemoteWorktrees.contains(child.id) else { throw CoordinatorError("The device worktree was removed.") }
      _ = try deviceWorktree(child, host: host)
    } else if child.isWorktree, !FileManager.default.fileExists(atPath: child.effectiveWorktreePath) {
      throw CoordinatorError(
        "Subagent '\(childIDStr)' can't continue: its worktree at '\(child.effectiveWorktreePath)' was removed. "
          + (child.branch.map { "Its branch '\($0)' still exists; spawn a new subagent with base: \"\($0)\" to continue that work" }
            ?? "Spawn a new subagent to continue")
          + ", or ask the user to recreate the worktree from the subagent's menu in Walrus.")
    }
    // A subagent that inherited its parent's folder loses it when the parent's worktree is
    // removed (or that subdirectory is deleted). Queued, the message would wait on a start
    // that can only fail.
    if !child.isRemote, let missing = child.missingFolderMessage {
      throw CoordinatorError(
        "Subagent '\(childIDStr)' can't continue: \(missing) "
          + (child.isWorktree
            ? "Spawn a new subagent to continue."
            : "It shared its parent's folder; recreate that worktree in Walrus, or spawn a new subagent to continue."))
    }

    let session = host.sessionForSubagent(child)
    // Its requested mode couldn't be applied: a follow-up would just sit in the
    // held queue (and hang this wait), so report the mode error instead.
    if session.modeRestoreFailed {
      throw CoordinatorError(session.lastError ?? "Subagent is waiting for a valid mode.")
    }
    session.send(message)

    guard wait else {
      return summarizeChild(host.threadInfo(for: child.id) ?? child, host: host, includeOutput: false)
    }
    return await waitAndSummarize(child, host: host, timeout: timeout)
  }

  /// Waits for `child`'s turn, then reports it, noting a timeout so the caller checks back.
  private func waitAndSummarize(_ child: ThreadInfo, host: any SubagentHost, timeout: Double) async -> JSON {
    let timedOut = await waitUntilDone(threadIDs: [child.id], mode: .all, timeout: timeout)
    var out = summarizeChild(host.threadInfo(for: child.id) ?? child, host: host, includeOutput: true)
    if timedOut, case .object(var o) = out {
      o["timed_out"] = true
      o["note"] = "Subagent is still running. Call wait_agents or agent_status to check back."
      out = .object(o)
    }
    return out
  }

  private func handleWaitAgents(caller: SubagentCaller, args: JSON) async throws -> JSON {
    let (host, parent) = try requireParent(caller)
    let rawIDs = (args["subagent_ids"]?.array ?? []).compactMap(\.string)
    let targets: [ThreadInfo]
    if rawIDs.isEmpty {
      let running = host.childThreads(of: parent.id).filter {
        host.existingSession($0.id)?.isBusy == true
      }
      targets = running.isEmpty ? host.childThreads(of: parent.id) : running
    } else {
      targets = try rawIDs.map { try resolveOwnedChild($0, parentID: parent.id, host: host) }
    }
    guard !targets.isEmpty else { return ["subagents": [], "timed_out": false] }
    let mode: WaitMode = (args["mode"]?.string?.lowercased() == "any") ? .any : .all
    let timedOut = await waitUntilDone(
      threadIDs: Set(targets.map(\.id)), mode: mode, timeout: clampedTimeout(args["timeout_seconds"]))
    let results = targets.map { t in
      summarizeChild(host.threadInfo(for: t.id) ?? t, host: host, includeOutput: true)
    }
    return ["subagents": .array(results), "timed_out": .bool(timedOut)]
  }

  private func handleAgentStatus(caller: SubagentCaller, args: JSON) throws -> JSON {
    let (host, parent) = try requireParent(caller)
    if let idRaw = args["subagent_id"]?.string, !idRaw.isEmpty {
      let child = try resolveOwnedChild(idRaw, parentID: parent.id, host: host)
      var out = summarizeChild(child, host: host, includeOutput: true)
      if let s = host.existingSession(child.id), s.isConnected, case .object(var o) = out {
        var avail: [String: JSON] = [:]
        Self.describeOptions(into: &avail, models: s.models, modes: s.modes, effort: s.effortSetting)
        if !avail.isEmpty { o["available"] = .object(avail) }
        out = .object(o)
      }
      return out
    }
    let all = host.childThreads(of: parent.id).map { summarizeChild($0, host: host, includeOutput: false) }
    return ["subagents": .array(all)]
  }

  private func handleCancelAgent(caller: SubagentCaller, args: JSON) throws -> JSON {
    let (host, parent) = try requireParent(caller)
    let idRaw = try requireChildID(args)
    let child = try resolveOwnedChild(idRaw, parentID: parent.id, host: host)
    let session = host.existingSession(child.id)
    if let session, args["shutdown"]?.bool != true {
      session.cancel()
      checkWaiters(changedThread: child.id)
    } else {
      // Only `cancel` reports itself (`onCancel`), so stop the child's own subagents here.
      session?.shutdown()
      noteSessionCancelled(child.id)
    }
    var out = summarizeChild(host.threadInfo(for: child.id) ?? child, host: host, includeOutput: false)
    // Agents below may take a moment to stop; don't advise waiting for what was just cancelled.
    if case .object(var o) = out {
      o["note"] = nil
      out = .object(o)
    }
    return out
  }

  private func handleSetAgentOptions(caller: SubagentCaller, args: JSON) async throws -> JSON {
    let (host, parent) = try requireParent(caller)
    let idRaw = try requireChildID(args)
    let child = try resolveOwnedChild(idRaw, parentID: parent.id, host: host)
    let model = Self.optionalString(args["model"])
    let effort = Self.optionalString(args["effort"])
    let requestedMode = Self.optionalString(args["mode"])
    guard model != nil || effort != nil || requestedMode != nil else {
      throw CoordinatorError("Pass at least one of 'model', 'effort' or 'mode'.")
    }
    let session = host.sessionForSubagent(child)
    await session.waitForConnection()
    // Connected sessions validate against their own live options in applyRequestedOptions.
    let mode = session.isConnected || child.isRemote
      ? requestedMode : try resolveCatalogMode(requestedMode, agent: child.agent)
    if let mode {
      // A turn running in a restrictive mode would get its remaining permission
      // prompts auto-approved the moment the mode turns permissive.
      if session.isBusy, session.hasRestrictiveMode, !ThreadSession.isRestrictiveMode(mode) {
        throw CoordinatorError(
          "The subagent is mid-turn in a restrictive mode. Wait for it (wait_agents) or cancel it before switching to a less restrictive mode.")
      }
      // Never auto-approve while switching into a restrictive mode; re-enable
      // only once the agent confirms a permissive one.
      if ThreadSession.isRestrictiveMode(mode) { session.autoApprovePermissions = false }
    }
    // Auto-approval follows the mode only, so a call that leaves the mode alone
    // must not touch it (another call may be mid-switch into a restrictive one).
    defer {
      if mode != nil {
        session.autoApprovePermissions = self.host?.config.subagentAutoApprove == true && !session.hasRestrictiveMode
      }
    }
    try await session.applyRequestedOptions(
      model: model, mode: mode, settings: effort.map { ["effort": $0] } ?? [:])
    var out = summarizeChild(host.threadInfo(for: child.id) ?? child, host: host, includeOutput: false)
    let note = session.isBusy ? "Applied; the turn already running may keep its previous settings."
      : session.isConnected ? nil : "Saved; applied and validated when the subagent next runs."
    if let note, case .object(var o) = out {
      o["note"] = .string(note)
      out = .object(o)
    }
    return out
  }

  private func deviceWorktree(_ child: ThreadInfo, host: any SubagentHost) throws
    -> (RemoteGit.Worktree, RemoteDevice) {
    let project = host.subagentProjects().first { $0.id == child.projectID }
    let route = SessionRoute.resolve(child, project: project, config: host.config)
    if case .unavailable(let problem) = route { throw CoordinatorError(problem) }
    guard case .remote(let device, let path) = route, path == child.remotePath,
      let copy = project?.copies?.first(where: { $0.id == RemoteAnchor.id(of: child.cwd) }),
      let branch = child.branch, let base = child.worktreeBaseSHA, let start = child.worktreeBaselineSHA
    else { throw CoordinatorError("Walrus can’t identify this subagent’s device worktree.") }
    return (RemoteGit.Worktree(copy: copy, path: path, branch: branch, baseSHA: base, baselineSHA: start), device)
  }

  /// A turn on the device that nobody has asked to end. Cleanup there makes sure of the agent
  /// itself (`RemoteGit.removeWorktree`).
  private func isWorkingThere(_ child: ThreadInfo) -> Bool {
    child.remoteTurn == true && host?.existingSession(child.id)?.endRequested != true
  }

  private func removeDeviceWorktree(_ wt: RemoteGit.Worktree, device: RemoteDevice, child: ThreadInfo,
    host: any SubagentHost, unused: Bool = false) async throws -> JSON {
    let key = "remote/\(device.id)/\(wt.path)"
    guard worktreeRemovals[key] == nil, isSettled(child.id), !isWorkingThere(child) else {
      throw CoordinatorError("The device worktree is busy. Wait for the subagent before removing it.")
    }
    worktreeRemovals[key] = [child.id]
    defer { endWorktreeRemoval(key) }
    // Whether it really ended is for the device to say, below.
    await host.existingSession(child.id)?.shutdownAndWait()
    guard let current = host.threadInfo(for: child.id), current.cwd == child.cwd, current.remotePath == wt.path,
      current.branch == wt.branch, isSettled(child.id), !isWorkingThere(current),
      host.existingSession(child.id)?.isConnected != true,
      try deviceWorktree(current, host: host).1 == device else {
      throw CoordinatorError("The device or subagent changed while stopping. The worktree was kept.")
    }
    // Two entries in Settings can be one machine.
    let same = Set(host.config.devices.filter { $0.isSameMachine(as: device) }.map(\.id) + [device.id])
    func uses(_ path: String) -> Bool { path == wt.path || path.hasPrefix(wt.path + "/") }
    let projects = host.subagentProjects()
    for project in projects {
      let places = (project.copies ?? []).map(\.location) + [project.remote].compactMap { $0 }
      if places.contains(where: { same.contains($0.deviceID) && uses($0.path) }) {
        throw CoordinatorError("Another project uses this device worktree.")
      }
    }
    for other in host.allThreads() where other.id != child.id && other.isRemote {
      let project = projects.first { $0.id == other.projectID }
      if let place = project?.location(ofAnchor: other.cwd), same.contains(place.deviceID),
        uses(other.remotePath ?? place.path) { throw CoordinatorError("Another thread uses this device worktree.") }
    }
    let saved = try await Task.detached { RemoteGit.remove(wt, device, discardUnused: unused, endingAgentsOf: [child.id]) }.value.get()
    removedRemoteWorktrees.insert(child.id)
    if unused { return .null }
    var out: [String: JSON] = [
      "subagent_id": .string(child.id.uuidString.lowercased()), "action": "remove", "removed": true,
      "branch_kept": true, "branch": .string(wt.branch), "worktree_path": .string(wt.path),
    ]
    if let saved { out["saved_uncommitted_branch"] = .string(saved) }
    return .object(out)
  }

  private func handleFinishAgentWorktree(caller: SubagentCaller, args: JSON) async throws -> JSON {
    let (host, parent) = try requireParent(caller)
    let idRaw = try requireChildID(args)
    guard let rawAction = args["action"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
      !rawAction.isEmpty
    else {
      throw CoordinatorError("Missing required parameter 'action'. Expected 'inspect', 'merge', or 'remove'.")
    }
    guard let action = WorktreeAction(rawValue: rawAction) else {
      throw CoordinatorError("Invalid action '\(rawAction)'. Expected 'inspect', 'merge', or 'remove'.")
    }

    let child = try resolveOwnedChild(idRaw, parentID: parent.id, host: host)
    let childIDStr = child.id.uuidString.lowercased()
    let remote = child.isRemote ? try deviceWorktree(child, host: host) : nil
    guard remote != nil || child.isWorktree else {
      throw CoordinatorError(
        "Subagent '\(childIDStr)' was not spawned in its own git worktree (workspace was 'inherit').")
    }

    let wtRoot = child.isRemote ? nil : child.effectiveWorktreePath
    if let wtRoot, Git.removalPending(wtRoot) {
      throw CoordinatorError("Worktree removal in progress or interrupted at \(wtRoot).")
    }
    let parentCWD = parent.cwd

    switch action {
    case .inspect:
      let result: Result<WorktreeInspection, GitError> = await Task.detached {
        if let (wt, device) = remote {
          return RemoteGit.status(of: wt, on: device).mapError { GitError($0.message) }
        }
        return Git.inspectWorktree(
          worktreePath: child.effectiveWorktreePath, branch: child.branch, baseSHA: child.worktreeBaseSHA,
          baselineSHA: child.worktreeBaselineSHA, parentCWD: parentCWD)
      }.value
      switch result {
      case .failure(let err):
        throw CoordinatorError("Failed to inspect subagent worktree: \(err.message)")
      case .success(let info):
        var out: [String: JSON] = [
          "subagent_id": .string(childIDStr),
          "action": "inspect",
          "status": .string(Self.stateName(host.existingSession(child.id))),
          "worktree_path": .string(info.worktreePath),
          "worktree_exists": .bool(info.worktreeExists),
          "commit_count": .int(info.commits.count),
          "commits": .array(
            info.commits.map { c in
              ["sha": .string(c.sha), "full_sha": .string(c.fullSHA), "subject": .string(c.subject)]
            }),
          "changed_files": .array(
            info.changedFiles.map { f in
              var o: [String: JSON] = ["status": .string(f.status), "path": .string(f.path)]
              if let orig = f.origPath { o["orig_path"] = .string(orig) }
              return .object(o)
            }),
          "uncommitted": .array(
            info.uncommitted.map { u in
              var o: [String: JSON] = [
                "path": .string(u.path), "area": .string(u.area.rawValue), "status": .string(String(u.status)),
              ]
              if let orig = u.origPath { o["orig_path"] = .string(orig) }
              return .object(o)
            }),
          "is_dirty": .bool(info.isDirty),
          "has_changes": .bool(info.hasChanges),
        ]
        if let branch = info.branch { out["branch"] = .string(branch) }
        if let baseSHA = info.baseSHA { out["base_sha"] = .string(baseSHA) }
        if let baselineSHA = info.baselineSHA { out["baseline_sha"] = .string(baselineSHA) }
        if let headSHA = info.headSHA { out["head_sha"] = .string(headSHA) }
        if !info.diffStat.isEmpty { out["diff_stat"] = .string(info.diffStat) }
        return .object(out)
      }

    case .merge:
      guard isSettled(child.id) else {
        throw CoordinatorError(
          "Subagent '\(childIDStr)' is still running. Wait for it with wait_agents or cancel it before merging."
        )
      }
      var fetched: String?
      if let (wt, device) = remote {
        guard !isRemovingWorktree(of: child), !isWorkingThere(child) else {
          throw CoordinatorError("The device worktree is busy.")
        }
        fetched = try await Task.detached {
          RemoteGit.fetch(branch: wt.branch, from: device, copy: wt.copy, into: parentCWD, requiringClean: wt)
        }.value.get()
        guard isSettled(child.id), !isRemovingWorktree(of: child), !removedRemoteWorktrees.contains(child.id),
          host.threadInfo(for: parent.id)?.cwd == parentCWD, let current = host.threadInfo(for: child.id),
          !isWorkingThere(current), current.remotePath == wt.path, current.branch == wt.branch,
          try deviceWorktree(current, host: host).1 == device else {
          throw CoordinatorError("The caller or device subagent changed during fetch. Inspect again before merging.")
        }
      }
      let branch = child.branch ?? wtRoot.flatMap(Git.currentBranch)
      guard let branch, !branch.isEmpty else {
        throw CoordinatorError(
          "Subagent '\(childIDStr)' has no branch to merge (worktree may be on a detached HEAD).")
      }
      let result = await Task.detached { [fetched] in
        Git.mergeWorktreeBranch(
          intoParentCWD: parentCWD, branch: branch,
          childWorktreePath: wtRoot, subagentID: childIDStr, expectedHead: fetched)
      }.value
      switch result {
      case .failure(let err):
        throw CoordinatorError(err.message)
      case .success(.alreadyUpToDate(let parentPath, let parentBranch, let childBranch)):
        return [
          "subagent_id": .string(childIDStr),
          "action": "merge",
          "merged": false,
          "already_up_to_date": true,
          "parent_path": .string(parentPath),
          "parent_branch": .string(parentBranch),
          "child_branch": .string(childBranch),
          "commits_merged": 0,
        ]
      case .success(
        .merged(let parentPath, let parentBranch, let childBranch, let mergeSHA, let commitsMerged, let summary)):
        var out: [String: JSON] = [
          "subagent_id": .string(childIDStr),
          "action": "merge",
          "merged": true,
          "parent_path": .string(parentPath),
          "parent_branch": .string(parentBranch),
          "child_branch": .string(childBranch),
          "merge_sha": .string(mergeSHA),
          "commits_merged": .int(commitsMerged),
        ]
        if !summary.isEmpty { out["summary"] = .string(summary) }
        return .object(out)
      case .success(.conflict(_, let parentBranch, let childBranch, let conflictedFiles, _, let aborted)):
        let fileList =
          conflictedFiles.isEmpty ? "(see git merge output)" : conflictedFiles.joined(separator: ", ")
        let stateNote =
          aborted
          ? "The merge was aborted so '\(parentBranch)' remains clean and recoverable."
          : "Warning: automatic merge abort failed; inspect git status in the parent checkout."
        throw CoordinatorError(
          "Merge conflict merging '\(childBranch)' into '\(parentBranch)'. "
            + "Conflicting files: \(fileList). \(stateNote) "
            + "Ask the subagent to rebase onto '\(parentBranch)' via send_to_agent(subagent_id: \"\(childIDStr)\", ...), "
            + "or run 'git merge \(childBranch)' manually to resolve conflicts.")
      }

    case .remove:
      if let (wt, device) = remote {
        return try await removeDeviceWorktree(wt, device: device, child: child, host: host)
      }
      guard let wtRoot else { throw CoordinatorError("Missing local worktree path.") }
      let canonicalWT = Git.canonicalPath(wtRoot)
      // One removal per checkout. Its thread is also refused `send_to_agent` meanwhile, and a
      // delete of it waits (`waitForWorktreeRemovals`).
      guard worktreeRemovals[canonicalWT] == nil else {
        throw CoordinatorError("Worktree '\(wtRoot)' is already being removed.")
      }
      // Same owners `ThreadDeletion` protects: archived threads come back with their
      // cwd, and a project opened on this checkout would point at a missing folder.
      @MainActor func refusal(_ child: ThreadInfo) -> String? {
        if let reason = host.unsavedWorktreeMessage(wtRoot) { return reason }
        guard isSettled(child.id) else {
          return "Subagent '\(childIDStr)' is still running. Wait for it with wait_agents or cancel it before removing its worktree."
        }
        if let other = host.allThreads().first(where: { !$0.isRemote && $0.id != child.id && WorktreeRelease.uses($0, root: wtRoot) }) {
          let state = other.archived ? "an archived thread" : "another thread"
          return "Cannot remove worktree '\(wtRoot)': \(state) ('\(other.title)', id \(other.id.uuidString.lowercased())) uses this checkout."
        }
        if let project = host.projectPaths().first(where: { Git.path($0, isInside: wtRoot) }) {
          return "Cannot remove worktree '\(wtRoot)': it is open as the project at '\(project)'."
        }
        return nil
      }
      if let refused = refusal(child) { throw CoordinatorError(refused) }
      worktreeRemovals[canonicalWT] = [child.id]
      defer { endWorktreeRemoval(canonicalWT) }
      if FileManager.default.fileExists(atPath: wtRoot) {
        let preview = await Task.detached(priority: .utility) { Git.previewWorktreeRemoval(wtRoot) }.value
        if case .failure(let error) = preview { throw CoordinatorError(error.message) }
        guard let current = host.threadInfo(for: child.id), current.isWorktree,
          Git.checkoutKey(current.effectiveWorktreePath) == Git.checkoutKey(wtRoot) else {
          throw CoordinatorError("Worktree '\(wtRoot)' was kept because the subagent was deleted or moved.")
        }
        if let refused = refusal(current) { throw CoordinatorError("\(refused) The worktree was kept.") }
      }
      // Stop any idle agent process sitting inside the worktree before removing the
      // directory, and any spawn of its own that hasn't made a session yet.
      pendingSpawns.removeValue(forKey: child.id)
      host.existingSession(child.id)?.shutdown()
      var out: [String: JSON] = [
        "subagent_id": .string(childIDStr),
        "action": "remove",
        "worktree_path": .string(wtRoot),
        "branch_kept": true,
      ]
      if let branch = child.branch { out["branch"] = .string(branch) }
      guard FileManager.default.fileExists(atPath: wtRoot) else {
        out["removed"] = false
        out["already_removed"] = true
        return .object(out)
      }
      // The agent was only told to stop, and its worktree setup may still be running. Nothing
      // is removed while anything runs in the folder.
      await WorktreeSetupRuns.cancelAndWait([child.id])
      if let running = await CheckoutProcesses.waitUntilEmpty(wtRoot) {
        throw CoordinatorError("Worktree '\(wtRoot)' was kept. \(running) Stop it and call finish_agent_worktree remove again.")
      }
      // Everything above may have changed while this waited: the thread deleted or moved,
      // another thread or project opened in the checkout, the user restarting the agent, or
      // the folder already gone.
      guard let current = self.host?.threadInfo(for: child.id), current.isWorktree,
        Git.canonicalPath(current.effectiveWorktreePath) == canonicalWT
      else {
        throw CoordinatorError("Worktree '\(wtRoot)' was kept: subagent '\(childIDStr)' was deleted or moved meanwhile.")
      }
      if let refused = refusal(current) { throw CoordinatorError("\(refused) The worktree was kept.") }
      if let s = host.existingSession(child.id), s.isConnected || s.isBusy || s.hasPendingPrompts {
        throw CoordinatorError(
          "Worktree '\(wtRoot)' was kept: subagent '\(childIDStr)' was started again while it was stopping.")
      }
      guard !Git.removalPending(wtRoot) else { throw CoordinatorError("Worktree removal pending at \(wtRoot).") }
      guard FileManager.default.fileExists(atPath: wtRoot) else {
        out["removed"] = false
        out["already_removed"] = true
        return .object(out)
      }
      // The subagent stays, so note what recreating its worktree needs (`Git.recreateWorktree`).
      switch await Task.detached(operation: { () -> Result<String?, GitError> in
        // A worktree the user has put at the same path since isn't the subagent's to remove.
        guard current.branch?.hasPrefix(Git.subagentBranchPrefix) != true
          || Git.isSubagentCheckout(repo: parentCWD, thread: current)
        else { return .failure(GitError("It isn't the worktree Walrus made for this subagent any more.")) }
        return Git.removeWorktreeKeepingThreads(path: wtRoot)
      }).value {
      case .failure(let err):
        throw CoordinatorError("Failed to remove worktree '\(wtRoot)': \(err.message)")
      case .success(let savedBranch):
        // The window shows the thread without its checkout now, not at its next scan.
        self.host?.noteWorktreeRemoved(WorktreeRemovedNotice(
          thread: self.host?.threadInfo(for: child.id) ?? current, path: wtRoot, savedBranch: savedBranch))
        out["removed"] = true
        if let savedBranch {
          out["saved_uncommitted_branch"] = .string(savedBranch)
          out["note"] = .string(
            "Worktree had uncommitted changes; saved to branch '\(savedBranch)' before removing the checkout. "
              + "They return if the user recreates the worktree in Walrus."
          )
        }
        return .object(out)
      }
    }
  }

  private enum WorktreeAction: String { case inspect, merge, remove }

  // MARK: - Waiting

  private func isSettled(_ threadID: UUID) -> Bool {
    guard let host, let s = host.existingSession(threadID) else { return true }
    return !s.isBusy && s.queued.isEmpty
  }

  /// Waits also end on a subagent blocked on the user (see `noteNeedsInput`). Merging,
  /// removing and the concurrency limit keep `isSettled`: answering the prompt resumes it.
  private func isWaitOver(_ threadID: UUID) -> Bool {
    isSettled(threadID) || host?.existingSession(threadID)?.status == .needsInput
  }

  /// Returns `true` if timed out before the wait condition was met.
  private func waitUntilDone(threadIDs: Set<UUID>, mode: WaitMode, timeout: Double) async -> Bool {
    func satisfied() -> Bool {
      switch mode {
      case .all: return threadIDs.allSatisfy(isWaitOver)
      case .any: return threadIDs.contains(where: isWaitOver)
      }
    }
    if satisfied() { return false }

    let waiterID = UUID()
    return await withCheckedContinuation { cont in
      var resumed = false
      var timeoutTask: Task<Void, Never>?

      @MainActor func finish(timedOut: Bool) {
        guard !resumed else { return }
        resumed = true
        self.waiters.removeValue(forKey: waiterID)
        timeoutTask?.cancel()
        cont.resume(returning: timedOut)
      }

      waiters[waiterID] = Waiter(threadIDs: threadIDs) {
        if satisfied() { finish(timedOut: false) }
      }

      timeoutTask = Task { @MainActor in
        try? await Task.sleep(nanoseconds: UInt64(max(0.1, timeout) * 1_000_000_000))
        guard !Task.isCancelled else { return }
        finish(timedOut: true)
      }

      // Re-check immediately in case state changed while registering.
      if satisfied() { finish(timedOut: false) }
    }
  }

  private func checkWaiters(changedThread id: UUID) {
    for w in waiters.values.filter({ $0.threadIDs.contains(id) }) { w.onReady() }
  }

  // MARK: - Helpers

  private struct CoordinatorError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
  }

  /// The main actor can serve other bridge calls and lifecycle changes during checkout.
  /// Validate this context both at admission and immediately before registering the child.
  private func spawnContext(_ caller: SubagentCaller, agent rawAgent: String, device: String? = nil) throws
    -> (any SubagentHost, ThreadInfo, AgentSpec, Target?)
  {
    let (host, parent) = try requireParent(caller)
    try requireActiveLineage(parent, host: host)
    guard host.config.subagentsEnabled else {
      throw CoordinatorError("Cross-agent subagents are disabled in Walrus Settings.")
    }
    let maxDepth = host.config.subagentMaxDepth
    guard caller.depth < maxDepth else {
      throw CoordinatorError("Maximum subagent nesting depth (\(maxDepth)) reached.")
    }
    if let spec = host.config.agent(parent.agent), !spec.canInvokeSubagents {
      throw CoordinatorError("\(spec.name) isn't allowed to launch subagents (Walrus Settings → Subagents).")
    }
    var target: Target?
    if let device {
      let matches = targets(parent, host: host).filter {
        if let id = UUID(uuidString: device) { return $0.device.id == id }
        return $0.device.displayName.caseInsensitiveCompare(device) == .orderedSame
      }
      guard matches.count == 1 else {
        throw CoordinatorError("Device '\(device)' is unavailable or ambiguous. Use a device ID from list_agents.")
      }
      guard host.config.subagentWorktreePolicy != .forbid else {
        throw CoordinatorError("Device tasks need a new worktree, which Walrus Settings forbids.")
      }
      target = matches[0]
    }
    let choices = subagentChoices(host.config, on: target?.device)
    guard let spec = resolveAgentSpec(rawAgent, in: choices) else {
      let known = choices.map(\.id).joined(separator: ", ")
      if let target {
        throw CoordinatorError("Agent '\(rawAgent)' isn’t available on \(target.device.displayName). Check the device and use list_agents.")
      }
      throw CoordinatorError(
        known.isEmpty
          ? "No agents are currently allowed as subagents in Walrus Settings."
          : "Agent '\(rawAgent)' is unavailable as a subagent. Allowed agents: \(known)."
      )
    }
    let busy = host.childThreads(of: parent.id).filter { !isSettled($0.id) }.count
    let count = busy + (pendingSpawns[parent.id]?.count ?? 0)
    guard count < maxConcurrentPerParent else {
      throw CoordinatorError(
        "Too many concurrent subagents (\(count)/\(maxConcurrentPerParent)). Wait for or cancel one first.")
    }
    return (host, parent, spec, target)
  }

  /// Neither the thread nor any ancestor is archived (or gone).
  private func requireActiveLineage(_ thread: ThreadInfo, host: any SubagentHost) throws {
    var ancestor = thread
    var visited: Set<UUID> = []
    while true {
      guard !ancestor.archived else { throw CoordinatorError("The calling thread or its parent is archived.") }
      guard let id = ancestor.parentThreadID else { return }
      guard visited.insert(id).inserted, let next = host.threadInfo(for: id) else {
        throw CoordinatorError("The calling thread no longer has an active parent.")
      }
      ancestor = next
    }
  }

  /// The subagent tools apply to this caller; the specific reason when they don't.
  private func requireSubagentTools(_ caller: SubagentCaller) throws {
    let (host, thread) = try requireParent(caller)
    guard !offersSubagentTools(to: thread, config: host.config) else { return }
    if !host.config.subagentsEnabled { throw CoordinatorError("Cross-agent subagents are disabled in Walrus Settings.") }
    if let spec = host.config.agent(thread.agent), !spec.canInvokeSubagents {
      throw CoordinatorError("\(spec.name) isn't allowed to use subagent tools (Walrus Settings → Subagents).")
    }
    throw CoordinatorError("Maximum subagent nesting depth (\(host.config.subagentMaxDepth)) reached.")
  }

  private func requireParent(_ caller: SubagentCaller) throws -> (any SubagentHost, ThreadInfo) {
    guard let host else { throw CoordinatorError("Walrus subagent coordinator is unavailable.") }
    guard let parent = host.threadInfo(for: caller.threadID) else {
      throw CoordinatorError("Calling thread no longer exists.")
    }
    guard !parent.isRemote else { throw CoordinatorError("Device sessions can’t use Walrus tools.") }
    // Planners never get the MCP server; refuse them too in case a token outlived that.
    guard !parent.isHidden else {
      throw CoordinatorError("Ramble planners can't use Walrus agent tools; propose tasks in your plan instead.")
    }
    return (host, parent)
  }

  /// Agents other agents may launch: on, allowed as subagents, and installed, so
  /// built-ins the user doesn't have are never offered.
  private func subagentChoices(_ config: WalrusConfig, on device: RemoteDevice? = nil) -> [AgentSpec] {
    config.availableAgents { spec in
      if let device { return device.agents?.contains(spec.id) == true }
      return installedNow(spec)
    }.filter(\.allowAsSubagent)
  }

  /// PATH lookups are cheap but tool calls can come in bursts; reuse answers briefly.
  private func installedNow(_ spec: AgentSpec) -> Bool {
    let now = Date()
    if let hit = installedCache[spec], now.timeIntervalSince(hit.at) < 30 { return hit.ok }
    let ok = installedCheck(spec)
    installedCache[spec] = (ok, now)
    return ok
  }

  private func resolveAgentSpec(_ raw: String, in allowed: [AgentSpec]) -> AgentSpec? {
    let q = raw.lowercased()
    if let exact = allowed.first(where: { $0.id.lowercased() == q }) { return exact }
    if let byName = allowed.first(where: { $0.name.lowercased() == q }) { return byName }
    return q == "antigravity" || q == "gemini" ? allowed.first { $0.id.lowercased() == "agy" } : nil
  }

  private func resolveOwnedChild(_ idRaw: String, parentID: UUID, host: any SubagentHost) throws -> ThreadInfo {
    let children = host.childThreads(of: parentID)
    let needle = idRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if let uuid = UUID(uuidString: needle), let hit = children.first(where: { $0.id == uuid }) { return hit }
    let prefixHits = children.filter { $0.id.uuidString.lowercased().hasPrefix(needle) }
    if prefixHits.count == 1 { return prefixHits[0] }
    throw CoordinatorError("No subagent found matching '\(idRaw)' for this thread.")
  }

  private func requireChildID(_ args: JSON) throws -> String {
    guard let idRaw = args["subagent_id"]?.string, !idRaw.isEmpty else {
      throw CoordinatorError("Missing required parameter 'subagent_id'.")
    }
    return idRaw
  }

  private static func optionalString(_ j: JSON?) -> String? {
    let v = j?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
    return (v?.isEmpty == false) ? v : nil
  }

  private static func requiredString(_ args: JSON, _ key: String) throws -> String {
    guard let value = optionalString(args[key]) else {
      throw CoordinatorError("Missing required parameter '\(key)'.")
    }
    return value
  }

  /// An argument that may be left out: nil when absent or null, else its trimmed string as
  /// `parse` reads it. `invalid` words the error, given the value as the caller wrote it.
  private static func optionalArgument<T>(
    _ raw: JSON?, _ parse: (String) -> T?, invalid: (String) -> String
  ) throws -> T? {
    guard let raw, raw != .null else { return nil }
    guard let value = raw.string.flatMap({ parse($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else {
      throw CoordinatorError(invalid(raw.string ?? raw.pretty))
    }
    return value
  }

  /// A null default lets callers distinguish an agent-selected default from an offered mode ID.
  /// Subagents only run in the agent's auto mode or its full-access mode.
  private func subagentModes(for agent: String) -> [SessionChoice] {
    ThreadSession.offeredModes(catalog[agent]?.modes ?? [], subagent: true)
  }

  private func spawnModes(for agent: String) -> (ids: JSON, defaultMode: JSON) {
    let modes = subagentModes(for: agent)
    let preferred = ThreadSession.preferredAutoModeID(in: modes)
    return (.array(modes.map { .string($0.id) }), preferred.map(JSON.string) ?? .null)
  }

  private func resolveCatalogMode(_ requested: String?, agent: String) throws -> String? {
    guard let requested, verifiedAgents.contains(agent) else { return requested }
    let modes = subagentModes(for: agent)
    guard !modes.isEmpty else { return requested }
    guard let id = ThreadSession.matchMode(requested, in: modes) else {
      throw CoordinatorError(ThreadSession.unavailable("mode", requested, offered: modes))
    }
    return id
  }

  /// Offered models / modes / effort levels, as ids (the values the tools accept).
  private static func describeOptions(
    into o: inout [String: JSON], models: [SessionChoice], modes: [SessionChoice],
    effort: SessionSetting?
  ) {
    if !models.isEmpty { o["models"] = .array(models.map { .string($0.id) }) }
    if !modes.isEmpty { o["modes"] = .array(modes.map { .string($0.id) }) }
    if let effort, !effort.choices.isEmpty { o["efforts"] = .array(effort.choices.map { .string($0.id) }) }
  }

  private func clampedTimeout(_ j: JSON?) -> Double {
    let raw = j?.double ?? j?.int.map(Double.init) ?? defaultTimeoutSeconds
    return min(max(raw, 1), 1800)
  }

  /// `needs_input` is its own state: such a subagent isn't making progress, and nobody
  /// answers its prompt unless the user does (its mode doesn't auto-approve).
  private static func stateName(_ session: ThreadSession?) -> String {
    switch session?.status ?? .idle {
    case .needsInput: return "needs_input"
    case _ where session?.queued.isEmpty == false: return "running"
    case .starting, .working: return "running"
    case .idle: return "idle"
    case .error: return "error"
    }
  }

  /// Agents that haven't finished (working, or waiting for the user) anywhere below `threadID`.
  private func runningDescendants(of threadID: UUID, host: any SubagentHost) -> Int {
    ThreadInfo.subtree(rootedAt: threadID, in: host.allThreads())
      .filter { $0.id != threadID && !isSettled($0.id) }.count
  }

  private func summarizeChild(_ thread: ThreadInfo, host: any SubagentHost, includeOutput: Bool = true) -> JSON {
    let session = host.existingSession(thread.id)
    let state = Self.stateName(session)

    let items = session?.items ?? []
    let lastTurnItems = Self.itemsSinceLastUser(items)
    let recentTools = lastTurnItems.compactMap { $0.kind == .tool ? $0.tool?.title : nil }.suffix(8)
    let nestedCount = host.childThreads(of: thread.id).count

    var obj: [String: JSON] = [
      "subagent_id": .string(thread.id.uuidString.lowercased()),
      "agent": .string(thread.agent),
      "title": .string(thread.title),
      "status": .string(state),
      "cwd": thread.isRemote ? thread.remotePath.map(JSON.string) ?? .null : .string(thread.cwd),
      "turns": .int(items.filter { $0.kind == .user }.count),
      "tool_calls": .int(lastTurnItems.filter { $0.kind == .tool }.count),
      "recent_tools": .array(recentTools.map { .string($0) }),
    ]
    if let role = thread.subagentRole { obj["role"] = .string(role) }
    if let branch = thread.branch { obj["branch"] = .string(branch) }
    if thread.isRemote {
      if let place = host.subagentProjects().first(where: { $0.id == thread.projectID })?.location(ofAnchor: thread.cwd) {
        obj["device"] = .string(place.deviceID.uuidString.lowercased())
      }
      if removedRemoteWorktrees.contains(thread.id) { obj["worktree_removed"] = true }
    }
    if thread.isWorktree || thread.isRemote {
      obj["is_worktree"] = true
      obj["worktree_path"] = thread.isRemote ? obj["cwd"] : .string(thread.effectiveWorktreePath)
      if let baseSHA = thread.worktreeBaseSHA { obj["base_sha"] = .string(baseSHA) }
      if let baselineSHA = thread.worktreeBaselineSHA { obj["baseline_sha"] = .string(baselineSHA) }
      if let baseSHA = thread.worktreeBaseSHA, let baselineSHA = thread.worktreeBaselineSHA, baseSHA != baselineSHA {
        obj["changes_carried"] = true
      }
      if !thread.isRemote && !FileManager.default.fileExists(atPath: thread.effectiveWorktreePath) { obj["worktree_removed"] = true }
    } else if thread.missingFolderMessage != nil {
      // An inherited folder goes with its parent's worktree: it can't run until that comes back.
      obj["worktree_removed"] = true
    }
    if state == "needs_input" {
      let what = session?.permission?.tool.map { "“\($0.title)”" } ?? "a permission prompt"
      obj["note"] = .string(
        "Waiting for the user to answer \(what) in Walrus; its mode doesn't auto-approve it. "
          + "Ask the user, or cancel_agent and spawn it again in an auto mode.")
    }
    if let model = session?.currentModel ?? thread.model { obj["model"] = .string(model) }
    if let mode = session?.currentMode ?? thread.mode { obj["mode"] = .string(mode) }
    // Live value when connected; otherwise the saved request, stored under
    // "effort" until the agent's own option id is known.
    let live = session?.isConnected == true ? session?.effortSetting : nil
    let effortID = session?.effortSetting?.id ?? (thread.isRemote ? nil : catalog[thread.agent]?.effortID)
    if let effort = live?.current ?? thread.settings?["effort"] ?? effortID.flatMap({ thread.settings?[$0] }) {
      obj["effort"] = .string(effort)
    }
    if nestedCount > 0 { obj["nested_subagents"] = .int(nestedCount) }
    let running = runningDescendants(of: thread.id, host: host)
    if running > 0 {
      obj["running_subagents"] = .int(running)
      // Nothing wakes an orchestrator when its background subagents finish, so "idle" alone
      // would read as all of the delegated work being done.
      if state == "idle" {
        obj["note"] = .string(
          "It ended its turn before its own subagents finished (\(running) unfinished), so this output may be incomplete. "
            + "Use send_to_agent to have it call wait_agents and report the results.")
      }
    }
    if let reason = lastStopReason[thread.id] { obj["stop_reason"] = .string(reason) }
    // The live session is authoritative: it clears its error on recovery (e.g. a
    // mode picked after a failed one), which never reaches the cached copy.
    if let err = session.map({ $0.lastError }) ?? lastErrorMessage[thread.id], !err.isEmpty {
      obj["error"] = .string(err)
    }
    let reply = Self.latestAssistantOutput(in: items)
    if !reply.isEmpty, includeOutput {
      obj["output"] = .string(reply)
    } else if !reply.isEmpty {
      obj["last_output_preview"] = .string(reply.count > 240 ? String(reply.prefix(237)) + "..." : reply)
    }
    return .object(obj)
  }

  /// Items emitted during the latest turn (after the most recent user message).
  public static func itemsSinceLastUser(_ items: [ChatItem]) -> [ChatItem] {
    guard let idx = items.lastIndex(where: { $0.kind == .user }) else { return items }
    let next = items.index(after: idx)
    return next < items.endIndex ? Array(items[next...]) : []
  }

  /// Concatenated assistant reply text from the latest turn, capped to protect parent context.
  public static func latestAssistantOutput(in items: [ChatItem], maxChars: Int = 32_000) -> String {
    let text = itemsSinceLastUser(items).filter { $0.kind == .assistant }.map(\.text)
      .joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    if text.count <= maxChars { return text }
    return String(text.prefix(maxChars)) + "\n\n[output truncated; full transcript available in Walrus]"
  }

  private static func branchSlug(agent: String, role: String) -> String {
    let cleaned = role.lowercased().map { ch -> Character in
      (ch.isASCII && (ch.isLetter || ch.isNumber)) ? ch : "-"
    }
    let collapsed = String(cleaned).split(separator: "-").prefix(4).joined(separator: "-")
    let suffix = String(UUID().uuidString.prefix(6)).lowercased()
    let base = collapsed.isEmpty ? "task" : collapsed
    return "\(Git.subagentBranchPrefix)\(agent)-\(base)-\(suffix)"
  }
}
