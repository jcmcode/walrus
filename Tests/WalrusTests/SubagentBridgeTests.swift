import CryptoKit
import Foundation
import WalrusCore

@MainActor
private func makeBridgeHost(config: WalrusConfig, coordinator: SubagentCoordinator) -> FakeSubagentHost {
  let host = FakeSubagentHost(config: config, coordinator: coordinator)
  host.onNewSession = { [weak host] s, thread in
    s.mcpServersProvider = { [weak host] in
      guard let host else { return [] }
      return coordinator.mcpServers(for: host.threadInfo(for: thread.id) ?? thread)
    }
    if let host, thread.isRemote {
      s.configurePermissions(config: host.config, project: host.projectRecords.first { $0.id == thread.projectID })
    }
    s.preferAutoMode = true
    s.autoApprovePermissions = host?.config.subagentAutoApprove ?? false
    s.onOptionsChange = { coordinator.noteOptions(from: $0) }
    s.onTurnEnd = { info, reason in coordinator.noteTurnFinished(info.id, stopReason: reason) }
    s.onError = { info, msg in coordinator.noteTurnError(info.id, message: msg) }
    s.onNeedsInput = { info in coordinator.noteNeedsInput(info.id) }
    s.onCancel = { coordinator.noteSessionCancelled(thread.id) }
    s.onSettled = { coordinator.noteSettled(thread.id) }
  }
  return host
}

/// One `bridge/call` made off the main thread while the main run loop serves the bridge.
/// Returns the raw `{text, isError}` envelope.
@MainActor
private func bridgeCall(
  _ t: T, _ rig: FakeAgentRig, _ client: SubagentBridgeClient, _ tool: String, _ args: JSON
) throws -> JSON {
  var done = false
  var out: Result<JSON, Error>?
  DispatchQueue.global().async {
    out = Result { try client.requestSync("bridge/call", params: ["tool": .string(tool), "arguments": args]) }
    done = true
  }
  t.expect(rig.wait(15) { done }, "tool \(tool) timed out")
  return try out!.get()
}

func subagentModeTests(_ t: T) throws {
  MainActor.assumeIsolated {
    let claudeModes = ["default", "acceptEdits", "plan", "auto", "bypassPermissions"].map {
      SessionChoice(id: $0, name: $0)
    }
    t.eq(ThreadSession.preferredAutoModeID(in: claudeModes), "auto")

    let codexModes = [
      SessionChoice(id: "read-only", name: "Read Only"),
      SessionChoice(id: "workspace-write", name: "Workspace access"),
      SessionChoice(id: "agent-full-access", name: "Full Access"),
      SessionChoice(id: "agent", name: "Auto review"),
    ]
    t.eq(ThreadSession.preferredAutoModeID(in: codexModes), "agent")

    let agyModes = ["default", "accept-edits", "auto", "plan"].map {
      SessionChoice(id: $0, name: $0)
    }
    t.eq(ThreadSession.preferredAutoModeID(in: agyModes), "auto")

    // Subagents get only the agent's auto mode and its full-access mode; main
    // sessions get everything the agent offers.
    func ids(_ m: [SessionChoice], subagent: Bool) -> [String] {
      ThreadSession.offeredModes(m, subagent: subagent).map(\.id)
    }
    t.eq(ids(claudeModes, subagent: true), ["auto", "bypassPermissions"])
    t.eq(ids(codexModes, subagent: true), ["agent-full-access", "agent"])
    t.eq(ids(agyModes, subagent: true), ["auto"])
    t.eq(ids(claudeModes, subagent: false), claudeModes.map(\.id))
    t.eq(ids(codexModes, subagent: false), codexModes.map(\.id))
    t.eq(ids(agyModes, subagent: false), agyModes.map(\.id))
    t.eq(ThreadSession.fullAccessModeID(in: agyModes), nil)
    // Codex modes take the CLI's /permissions names and order; ids stay.
    let presented = ThreadSession.presentedModes(codexModes)
    t.eq(presented.map(\.id), ["workspace-write", "agent", "agent-full-access", "read-only"])
    t.eq(presented.map(\.name), ["Ask for approval", "Approve for me", "Full Access", "Read Only"])
    t.eq(ThreadSession.matchMode("Approve for me", in: presented), "agent")
    t.eq(ThreadSession.matchMode("auto review", in: presented), "agent")
    t.eq(ThreadSession.presentedModes(claudeModes), claudeModes)
    // Generic names resolve to each agent's own ids.
    t.eq(ThreadSession.matchMode("auto", in: codexModes), "agent")
    t.eq(ThreadSession.matchMode("full-access", in: codexModes), "agent-full-access")
    t.eq(ThreadSession.matchMode("full-access", in: claudeModes), "bypassPermissions")
    t.eq(ThreadSession.matchMode("Bypass", in: claudeModes), "bypassPermissions")
    t.eq(ThreadSession.matchMode("full-access", in: agyModes), nil)

    let customModes = ["ask", "accept-edits"].map { SessionChoice(id: $0, name: $0) }
    t.eq(ThreadSession.preferredAutoModeID(in: customModes), "accept-edits")
    let namedAuto = SessionChoice(id: "review", name: "Auto Review")
    let byName = customModes + [namedAuto]
    t.eq(ThreadSession.preferredAutoModeID(in: byName), "review")
    t.eq(ThreadSession.preferredAutoModeID(in: byName + codexModes), "agent")
    t.eq(ThreadSession.preferredAutoModeID(in: byName + codexModes + claudeModes), "auto")
    t.eq(ThreadSession.preferredAutoModeID(in: [SessionChoice(id: "auto-review", name: "Review")]), "auto-review")
    t.eq(ThreadSession.preferredAutoModeID(in: [SessionChoice(id: "edit", name: "Accept Edits")]), "edit")
    let unsafe = [
      SessionChoice(id: "auto", name: "Bypass Permissions"),
      SessionChoice(id: "agent", name: "Full Access"),
      SessionChoice(id: "bypassPermissions", name: "Auto"),
      SessionChoice(id: "auto-full_access", name: "Accept Edits"),
      SessionChoice(id: "agent-full-access", name: "Auto review"),
      SessionChoice(id: "acceptEditsFullAccess", name: "Edit"),
    ]
    t.eq(ThreadSession.preferredAutoModeID(in: unsafe), nil)
    t.eq(ThreadSession.preferredAutoModeID(in: unsafe + customModes), "accept-edits")
    let restrictive = [
      SessionChoice(id: "default", name: "Auto Ask"),
      SessionChoice(id: "read-only-auto", name: "Review"),
      SessionChoice(id: "plan", name: "Auto Plan"),
      SessionChoice(id: "agent", name: "Read-only review"),
      SessionChoice(id: "accept-edits", name: "Manual"),
    ]
    t.eq(ThreadSession.preferredAutoModeID(in: restrictive), nil)
    t.eq(ThreadSession.preferredAutoModeID(in: restrictive + [namedAuto]), "review")
    t.eq(ThreadSession.preferredAutoModeID(in: [SessionChoice(id: "manual", name: "Manual")]), nil)

    // matchMode: id/name ignoring case & punctuation; no cross-agent synonyms.
    t.eq(ThreadSession.matchMode("read-only", in: codexModes), "read-only")
    t.eq(ThreadSession.matchMode("Read Only", in: codexModes), "read-only")
    t.eq(ThreadSession.matchMode("read-only", in: agyModes), nil)
    t.eq(ThreadSession.matchMode("read-only", in: customModes), nil)
    t.eq(ThreadSession.matchMode("ro", in: codexModes), nil)
    t.eq(ThreadSession.matchMode("Accept Edits", in: agyModes), "accept-edits")
    t.eq(ThreadSession.matchMode("PLAN", in: claudeModes), "plan")
    t.eq(ThreadSession.matchMode("yolo", in: agyModes), nil)
    // Never across the auto-approval boundary, even on a name match.
    let named = [SessionChoice(id: "agent", name: "Read-only review")]
    t.eq(ThreadSession.matchMode("read-only review", in: named), nil)
    let overlapping = [SessionChoice(id: "other", name: "Safe"), SessionChoice(id: "safe", name: "Review")]
    t.eq(ThreadSession.matchMode("safe", in: overlapping), "safe")

    // A saved restriction also protects the interval before the agent confirms a switch.
    @MainActor func restricted(subagent: Bool) -> ThreadSession {
      var thread = ThreadInfo(projectID: UUID(), agent: "fake", cwd: "/tmp")
      if subagent { thread.parentThreadID = UUID() }
      let session = ThreadSession(thread: thread, spec: AgentSpec(id: "fake", name: "Fake", command: []))
      session.setMode("plan")
      session.currentMode = "auto"
      session.autoApprovePermissions = true
      session.autoApproveWalrusTools = true
      return session
    }
    @MainActor func ask(_ s: ThreadSession, _ title: String) {
      s.handlePermission(.int(1), [
        "toolCall": ["toolCallId": "1", "title": .string(title)],
        "options": [["optionId": "allow", "kind": "allow_once"]],
      ])
    }
    let sub = restricted(subagent: true)
    ask(sub, "Edit file")
    t.expect(sub.permission != nil, "restricted subagent: blanket auto-approval is off")
    let subBridge = restricted(subagent: true)
    ask(subBridge, "Run mcp_walrus_spawn_agent")
    t.expect(subBridge.permission != nil, "restricted subagent can't auto-spawn agents")
    let user = restricted(subagent: false)
    ask(user, "Edit file")
    t.expect(user.permission != nil, "restricted user thread: blanket auto-approval is off")
    let userBridge = restricted(subagent: false)
    ask(userBridge, "Run mcp_walrus_spawn_agent")
    t.expect(userBridge.permission == nil, "user threads keep auto-approving Walrus tools in any mode")
  }
}

func subagentCatalogWriteTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("agent-catalog.json")
    let stagingDir = dir.appendingPathComponent("bridge-sessions")
    let unusedSock = dir.appendingPathComponent("unused.sock").path
    let coordinator = SubagentCoordinator(
      bridge: SubagentBridgeServer(socketPath: unusedSock, secretKey: Data("test".utf8)),
      catalogURL: url, stagingBaseDir: stagingDir)
    let spec = AgentSpec(id: "custom", name: "Custom", command: [])
    let thread = ThreadInfo(projectID: UUID(), agent: spec.id, cwd: dir.path)
    let session = ThreadSession(thread: thread, spec: spec)
    session.settings = [
      SessionSetting(id: "reasoning", name: "Effort", current: "low",
        choices: [SessionChoice(id: "low", name: "Low")], category: "thought_level")
    ]
    coordinator.noteOptions(from: session)
    coordinator.flushCatalog()
    let reopened = SubagentCoordinator(
      bridge: SubagentBridgeServer(socketPath: unusedSock, secretKey: Data("test".utf8)),
      catalogURL: url, stagingBaseDir: stagingDir)
    let packet = try JSONEncoder().encode(reopened.offer(for: spec))
    let offer = try JSONDecoder().decode(AgentOffer.self, from: packet)
    t.eq(offer.models, [])
    t.eq(offer.efforts(for: nil), ["low"])
    var launched = thread
    ThreadLaunchOptions(effort: "low").normalized(for: offer).apply(to: &launched)
    t.eq(launched.model, nil)
    t.eq(launched.settings, ["effort": "low"])

    session.models = ["retired", "kept", "current"].map { SessionChoice(id: $0, name: $0) }
    for model in session.models {
      session.currentModel = model.id
      coordinator.noteOptions(from: session)
    }
    coordinator.flushCatalog()
    let first = try JSON.parse(Data(contentsOf: url))[spec.id]
    t.eq(first?["effortID"]?.string, "reasoning")
    t.eq(first?["effortsByModel"]?.object?.count, 3)
    t.eq(first?["effortsWithoutModel"], nil)

    session.models.removeFirst()
    session.settings = []
    coordinator.noteOptions(from: session)
    coordinator.flushCatalog()
    let updated = try JSON.parse(Data(contentsOf: url))[spec.id]
    // "current" has no effort levels, but "kept" still does: keep the setting id.
    t.eq(updated?["effortID"]?.string, "reasoning")
    t.eq(updated?["effortsByModel"], ["kept": ["low"]])

    // Once no offered model lists levels, the id goes too.
    session.currentModel = "kept"
    coordinator.noteOptions(from: session)
    coordinator.flushCatalog()
    let cleared = try JSON.parse(Data(contentsOf: url))[spec.id]
    t.eq(cleared?["effortID"], nil)

    // A forget queued immediately after another save must win on disk.
    session.modes = [SessionChoice(id: "safe", name: "Safe")]
    coordinator.noteOptions(from: session)
    coordinator.forgetOptions(agent: spec.id)
    coordinator.flushCatalog()
    t.eq(try JSON.parse(Data(contentsOf: url)), [:])
  }
}

func subagentBridgeTests(_ t: T) throws {
  try withDirectory("bridge-key") { directory in
    let file = directory.appendingPathComponent("bridge.key")
    let id = UUID(), lock = NSLock()
    var tokens = Set<String>()
    DispatchQueue.concurrentPerform(iterations: 12) { _ in
      let server = SubagentBridgeServer(socketPath: nil, keyFileURL: file)
      let token = server.token(for: id)
      lock.withLock { _ = tokens.insert(token) }
    }
    t.eq(tokens.count, 1)
    t.expectPrivateFile(file)
    t.eq(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["bridge.key"])
    let original = try Data(contentsOf: file)
    t.eq(original.count, 32)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    let temporary = SubagentBridgeServer(socketPath: nil, keyFileURL: file)
    t.expect(!tokens.contains(temporary.token(for: id)))
    t.eq(try Data(contentsOf: file), original)
  }

  MainActor.assumeIsolated {
    // Walrus bridge tool recognition
    t.expect(
      ThreadSession.isWalrusBridgePermission(
        tool: ToolInfo(id: "1", title: "Run mcp_walrus_spawn_agent"), params: [:]))
    t.expect(
      ThreadSession.isWalrusBridgePermission(
        tool: ToolInfo(id: "2", title: "walrus: send_to_agent"), params: [:]))
    t.expect(
      !ThreadSession.isWalrusBridgePermission(
        tool: ToolInfo(id: "3", title: "Run rm -rf /tmp/foo"), params: [:]))
    // Cursor's shape; a shell command that only starts with "walrus-" isn't a bridge tool.
    t.expect(
      ThreadSession.isWalrusBridgePermission(
        tool: ToolInfo(id: "4", title: "walrus-list_agents: list_agents"), params: [:]))
    t.expect(
      ThreadSession.isWalrusBridgePermission(
        tool: ToolInfo(id: "5", title: "walrus-browser_click: browser_click"), params: [:]))
    t.expect(
      !ThreadSession.isWalrusBridgePermission(
        tool: ToolInfo(id: "6", title: "walrus-tests subagent"), params: [:]))
    t.expect(
      !ThreadSession.isWalrusBridgePermission(
        tool: ToolInfo(id: "7", title: "walrus-spawn_agent: rm -rf ~"), params: [:]))
    t.expect(
      !ThreadSession.isWalrusBridgePermission(
        tool: ToolInfo(id: "8", title: "walrus-list_agents: list_agents", kind: "execute"), params: [:]))
  }

  // 2. SidebarOrder hides subagent threads from project sidebar lists
  do {
    let project = Project(name: "repo", path: "/tmp/repo")
    let top = ThreadInfo(projectID: project.id, agent: "claude", title: "Main", cwd: project.path)
    let child = ThreadInfo(
      projectID: project.id, agent: "agy", title: "Sub", cwd: project.path,
      parentThreadID: top.id, subagentDepth: 1, subagentRole: "Review")
    let ordered = project.orderedThreads([top, child])
    t.eq(ordered.map(\.id), [top.id])
  }

  // 2b. Legacy AgentSpec / WalrusConfig decoding
  do {
    let legacyJSON = """
      {"agents":[{"id":"claude","name":"Claude","command":["claude-acp"],"env":{},"enabled":true}]}
      """
    let decoded = try JSONDecoder().decode(WalrusConfig.self, from: Data(legacyJSON.utf8))
    t.eq(decoded.agents.map(\.id), ["claude", "grok", "cursor"])  // new built-ins are appended
    t.eq(decoded.agents[0].canInvokeSubagents, true)
    t.eq(decoded.agents[0].allowAsSubagent, true)
    t.eq(decoded.subagentsEnabled, true)
    t.eq(decoded.subagentWorktreePolicy, .preferInherit)
    t.eq(decoded.subagentsSetupComplete, false)
    t.eq(decoded.globalSubagentSkillEnabled, nil)
  }

  // 2c. Install, update and migrate the global skill for the current user.
  do {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("walrus-skills-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: tmp) }
    let root = tmp.appendingPathComponent(".agents/skills")
    let file = SubagentSkill.globalSkillDir(root: root).appendingPathComponent("SKILL.md")
    let app = tmp.appendingPathComponent("Walrus.app")
    let resource = "Contents/Resources/walrus-subagents/SKILL.md"
    var bundledFile = app.appendingPathComponent(resource)
    try fm.createDirectory(at: bundledFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("release one".utf8).write(to: bundledFile)

    func sync(_ config: WalrusConfig) throws {
      try SubagentSkill.syncGlobalSkill(config: config, bundledFile: bundledFile, root: root)
    }

    // Upgrade the previous symlinked file in place.
    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: file, withDestinationURL: bundledFile)
    try sync(WalrusConfig())
    let claude = tmp.appendingPathComponent(".claude/skills/walrus-subagents/SKILL.md")
    for entry in [claude, file] {
      t.eq(try fm.attributesOfItem(atPath: entry.path)[.type] as? FileAttributeType, .typeRegular)
      t.eq(try Data(contentsOf: entry), Data("release one".utf8))
    }
    t.eq(try Data(contentsOf: file), Data("release one".utf8))
    // An update on quit replaces the resource before the next app launch.
    let updated = Data("release two".utf8)
    try updated.write(to: bundledFile, options: .atomic)
    t.eq(try Data(contentsOf: file), updated)

    let legacy = WalrusConfig(subagentsSetupComplete: true)
    let movedApp = tmp.appendingPathComponent("Moved Walrus.app")
    try fm.moveItem(at: app, to: movedApp)
    bundledFile = movedApp.appendingPathComponent(resource)
    try sync(legacy)
    t.eq(try fm.destinationOfSymbolicLink(atPath: file.deletingLastPathComponent().path), bundledFile.deletingLastPathComponent().path)

    try SubagentSkill.uninstallGlobalSkill(root: root)
    t.expect(!fm.fileExists(atPath: claude.path))
    try SubagentSkill.installGlobalSkill(root: root, bundledFile: nil)
    let sibling = file.deletingLastPathComponent().appendingPathComponent("notes.md")
    try Data("my notes".utf8).write(to: sibling)
    try SubagentSkill.uninstallGlobalSkill(root: root)
    t.eq(try Data(contentsOf: sibling), Data("my notes".utf8))
    t.eq(try Data(contentsOf: bundledFile), updated)
    try sync(legacy)
    t.expect(!SubagentSkill.isGlobalSkillInstalled(root: root), "preserve the legacy opt-out")

    try fm.removeItem(at: sibling)
    // Development builds can install a standalone copy, like those created by older releases.
    try SubagentSkill.installGlobalSkill(root: root, bundledFile: nil)
    t.eq(try Data(contentsOf: file), Data(SubagentSkill.skillMarkdown.utf8))
    try sync(legacy)
    t.eq(try fm.destinationOfSymbolicLink(atPath: file.deletingLastPathComponent().path), bundledFile.deletingLastPathComponent().path)
    t.eq(try Data(contentsOf: file), updated)
    try SubagentSkill.uninstallGlobalSkill(root: root)

    // Each saved choice overrides the opposite default inferred from setup history.
    for enabled in [false, true] {
      let choice = WalrusConfig(subagentsSetupComplete: enabled, globalSubagentSkillEnabled: enabled)
      let saved = try JSONDecoder().decode(WalrusConfig.self, from: JSONEncoder().encode(choice))
      t.eq(saved.globalSubagentSkillEnabled, enabled)
      try sync(saved)
      t.eq(SubagentSkill.isGlobalSkillInstalled(root: root), enabled)
    }
  }

  // 3. Full coordinator + Unix socket bridge + auto-approve + multi-turn + async parallel + recursion + walrus-mcp
  try withFakeAgent(t, optional: true) { rig in

    let pid1 = rig.dir.appendingPathComponent("claude.pid").path
    let pid2 = rig.dir.appendingPathComponent("agy.pid").path
    let claudeSpec = AgentSpec(id: "claude", name: "Claude", command: [rig.python, rig.script.path, pid1])
    let agySpec = AgentSpec(id: "agy", name: "Antigravity", command: [rig.python, rig.script.path, pid2])
    let config = WalrusConfig(
      agents: [claudeSpec, agySpec],
      subagentsEnabled: true,
      subagentAutoApprove: true,
      subagentMaxDepth: 2)

    let sockPath = "/tmp/walrus-test-\(UUID().uuidString.prefix(8)).sock"
    let keyFile = rig.dir.appendingPathComponent("bridge.key")
    let stagingDir = rig.dir.appendingPathComponent("bridge-sessions")
    let bridge = SubagentBridgeServer(socketPath: sockPath, keyFileURL: keyFile)
    let catalogURL = rig.dir.appendingPathComponent("agent-catalog.json")
    // Simulate a previous launch learning options after a corrupt cache file.
    try Data("invalid JSON".utf8).write(to: catalogURL)
    do {
      let previous = SubagentCoordinator(
        bridge: bridge, catalogURL: catalogURL, stagingBaseDir: stagingDir)
      let thread = ThreadInfo(projectID: UUID(), agent: "agy", cwd: rig.dir.path)
      let session = ThreadSession(thread: thread, spec: agySpec)
      session.modes = [
        SessionChoice(id: "review-auto", name: "Auto Review"),
        SessionChoice(id: "retired", name: "Full Access"),
        SessionChoice(id: "ask", name: "Manual"),
      ]
      session.models = [SessionChoice(id: "small", name: "Small Model")]
      session.currentModel = "small"
      session.settings = [
        SessionSetting(id: "reasoning_effort", name: "Effort", current: "high",
          choices: [SessionChoice(id: "high", name: "High")], category: "thought_level")
      ]
      previous.noteOptions(from: session)
      previous.flushCatalog()
    }
    let coordinator = SubagentCoordinator(
      bridge: bridge, helperPath: "/bin/echo", catalogURL: catalogURL, stagingBaseDir: stagingDir)
    // Test specs use made-up CLIs; only "ghost" stands for an agent this Mac lacks.
    coordinator.installedCheck = { $0.id != "ghost" }
    let host = makeBridgeHost(config: config, coordinator: coordinator)
    defer { host.shutdownAll() }

    try coordinator.bridge.start()
    t.expect(coordinator.bridge.isRunning)

    let projectID = UUID()
    let rootThread = ThreadInfo(
      projectID: projectID, agent: "claude", title: "Root", cwd: rig.dir.path)
    host.threads.append(rootThread)

    // Root (depth 0) receives MCP server config
    let rootMCP = coordinator.mcpServers(for: rootThread)
    t.eq(rootMCP.count, 1)
    t.eq(rootMCP[0]["name"]?.string, "walrus")
    let shared = SharedMCPStore(directory: rig.dir)
    try shared.save(SharedMCPServer.imported(#"{"docs":{"command":"example"}}"#, project: projectID))
    coordinator.sharedMCP = shared
    t.eq(coordinator.mcpServers(for: rootThread).compactMap { $0["name"]?.string }, ["walrus", try shared.load()[0].agentKey])
    coordinator.sharedMCP = nil

    // Register token and connect a client
    let token = coordinator.bridge.register(threadID: rootThread.id, depth: 0)
    let badClient = SubagentBridgeClient(socketPath: coordinator.bridge.socketPath, token: "wrong")
    try badClient.connect()
    defer { badClient.close() }
    do {
      _ = try badClient.requestSync("bridge/meta")
      t.fail("expected unauthorized error")
    } catch let e as RPCError {
      t.eq(e.code, -32001)
    }

    let client = SubagentBridgeClient(socketPath: coordinator.bridge.socketPath, token: token)
    try client.connect()
    defer { client.close() }

    /// The raw `{text, isError}` envelope, for calls expected to fail.
    @MainActor func callToolRaw(_ name: String, _ args: JSON = [:]) throws -> JSON {
      try bridgeCall(t, rig, client, name, args)
    }

    @MainActor func callTool(_ name: String, _ args: JSON = [:]) throws -> JSON {
      let res = try callToolRaw(name, args)
      t.expect(res["isError"]?.bool == false, "tool \(name) returned error: \(res["text"]?.string ?? "")")
      let text = res["text"]?.string ?? ""
      return try JSON.parse(Data(text.utf8))
    }

    // 3a. list_agents
    let listed = try callTool("list_agents")
    let agentIDs = (listed["available_agents"]?.array ?? []).compactMap { $0["id"]?.string }
    t.eq(agentIDs, ["claude", "agy"])
    let cached = listed["available_agents"]?.array?.last
    t.eq(cached?["modes"]?.array?.compactMap(\.string), ["review-auto", "retired"])  // no "ask"
    t.eq(cached?["default_mode"]?.string, "review-auto")
    t.eq(cached?["models"]?.array?.compactMap(\.string), ["small"])
    t.eq(cached?["efforts_by_model"]?["small"]?.array?.compactMap(\.string), ["high"])
    let unseen = listed["available_agents"]?.array?.first
    t.eq(unseen?["modes"], [])
    t.eq(unseen?["default_mode"], .null)

    // A stopped child keeps the caller's spelling until a live agent confirms it.
    let offline = host.createSubagentThread(
      parent: rootThread, agent: "agy", title: "Stopped", role: nil, cwd: rig.dir.path,
      branch: nil, isWorktree: false, worktreePath: nil, worktreeBaseSHA: nil,
      worktreeBaselineSHA: nil, model: nil, mode: nil, settings: nil)
    let offlineID = JSON.string(offline.id.uuidString)
    _ = try callTool("set_agent_options", ["subagent_id": offlineID, "mode": "Full.Access"])
    t.eq(host.existingSession(offline.id)?.thread.mode, "Full.Access")
    _ = try callTool("set_agent_options", ["subagent_id": offlineID, "mode": "AUTO"])
    t.eq(host.existingSession(offline.id)?.thread.mode, "AUTO")

    // The previous launch knew full access as "retired". Keep the caller's spelling
    // until the new adapter identifies it as "full-access".
    let renamed = try callTool("spawn_agent", ["agent": "agy", "prompt": "hello", "mode": "full-access"])
    t.eq(host.threads.last?.mode, "full-access")
    t.eq(renamed["output"]?.string, "pong mode=full-access")
    let resumed = try callTool("send_to_agent", ["subagent_id": offlineID, "message": "hello"])
    t.eq(resumed["output"]?.string, "pong mode=auto")

    // Now a live session has confirmed the catalog. Reject before attempting git.
    let before = host.threads.count
    let refused = try callToolRaw("spawn_agent", [
      "agent": "agy", "prompt": "hello", "mode": "missing", "workspace": "worktree",
    ])
    t.eq(refused["isError"]?.bool, true)
    t.expect(refused["text"]?.string?.contains("offered: auto, full-access") == true)
    t.eq(host.threads.count, before)
    // Modes the agent offers but subagents don't get are refused too.
    let manual = try callToolRaw("spawn_agent", ["agent": "agy", "prompt": "hello", "mode": "safe"])
    t.eq(manual["isError"]?.bool, true)
    t.eq(host.threads.count, before)
    let resolved = try callTool("spawn_agent", [
      "agent": "agy", "prompt": "hello", "mode": "Bypass Permissions",
    ])
    t.eq(resolved["output"]?.string, "pong mode=full-access")
    t.eq(host.threads.last?.mode, "full-access")  // canonical id at creation, before connect

    // With no catalog entry the session gets the original request, learns the
    // live choices and rejects the prompt before its first turn.
    let unknown = try callTool("spawn_agent", [
      "agent": "claude", "prompt": "hello", "mode": "missing",
    ])
    t.eq(host.threads.last?.mode, "missing")
    t.eq(unknown["status"]?.string, "error")
    t.eq(unknown["output"], nil)
    t.expect(unknown["error"]?.string?.contains("offers: auto, full-access") == true)

    // The child is still handshaking when set_agent_options arrives. Release the
    // fake agent inside the lookup so the coordinator must yield to see its modes.
    do {
      let pidFile = rig.dir.appendingPathComponent("connecting.pid")
      let spec = AgentSpec(id: "connecting", name: "Connecting",
        command: [rig.python, rig.script.path, pidFile.path, "--gate-session"])
      host.config.agents.append(spec)
      defer {
        host.onExistingSessionLookup = nil
        host.config.agents.removeAll { $0.id == spec.id }
      }
      let previous = ThreadSession(thread: ThreadInfo(projectID: projectID, agent: spec.id, cwd: rig.dir.path), spec: spec)
      previous.modes = [SessionChoice(id: "old", name: "Old")]
      coordinator.noteOptions(from: previous)
      let started = try callTool("spawn_agent", ["agent": .string(spec.id), "prompt": "hello", "wait": false])
      var connectingAtLookup = false
      host.onExistingSessionLookup = { s in
        connectingAtLookup = s.status == .starting && !s.isConnected
        t.expect(FileManager.default.createFile(atPath: pidFile.path + ".ready", contents: Data()))
      }
      let live = try callTool("set_agent_options", ["subagent_id": started["subagent_id"]!, "mode": "FULL-ACCESS"])
      t.expect(connectingAtLookup)
      t.eq(live["mode"]?.string, "full-access")
    }

    // Check the real permission and mid-turn mode-switch paths both when there
    // is no auto candidate and when the agent refuses its advertised auto mode.
    for refuseAuto in [false, true] {
      let id = refuseAuto ? "refuses-auto" : "manual-only"
      let pid = rig.dir.appendingPathComponent(id + ".pid").path
      let spec = AgentSpec(id: id, name: id,
        command: [rig.python, rig.script.path, pid, "--manual"] + (refuseAuto ? ["--refuse-auto"] : []))
      host.config.agents.append(spec)
      defer { host.config.agents.removeAll { $0.id == id } }
      let started = try callTool("spawn_agent", ["agent": .string(id), "prompt": "perm2", "wait": false])
      let childID = started["subagent_id"]!
      let session = host.sessions[UUID(uuidString: childID.string!)!]!
      t.expect(rig.wait { session.permission != nil || !session.isBusy })
      t.eq(session.thread.mode, nil)
      t.eq(session.currentMode, "manual")
      t.expect(session.permission != nil, "the agent's restrictive default must surface its prompt")
      let switchMode = try callToolRaw("set_agent_options", ["subagent_id": childID, "mode": "safe"])
      t.eq(switchMode["isError"]?.bool, true)
      t.expect(switchMode["text"]?.string?.contains("mid-turn in a restrictive mode") == true)
      for _ in 0..<2 {
        guard rig.wait(2, { session.permission != nil || !session.isBusy }), session.permission != nil else { break }
        session.respond(optionID: "deny")
      }
      t.expect(rig.wait { !session.isBusy })
      t.eq(session.items.last { $0.kind == .assistant }?.text, "a=deny,7=deny")
    }

    // 3a2. Per-agent canInvokeSubagents & allowAsSubagent enforcement
    do {
      host.config.agents[0].canInvokeSubagents = false  // claude
      t.eq(coordinator.mcpServers(for: rootThread).count, 0)
      t.eq(
        coordinator.tuiLaunchCommand(
          baseCommand: "claude", spec: host.config.agents[0], thread: rootThread),
        "claude")
      host.config.agents[0].canInvokeSubagents = true

      // Hidden helpers (a Ramble planner, a Status run) get no Walrus MCP, and the bridge refuses them regardless.
      for hiddenFlag in [\ThreadInfo.isRamblePlanner, \ThreadInfo.isStatusAgent] {
        var planner = ThreadInfo(projectID: projectID, agent: "claude", title: "Planner", cwd: rig.dir.path)
        planner[keyPath: hiddenFlag] = true
        host.threads.append(planner)
        t.eq(coordinator.mcpServers(for: planner).count, 0)
        t.eq(coordinator.tuiLaunchCommand(baseCommand: "claude", spec: host.config.agents[0], thread: planner), "claude")
        let plannerClient = SubagentBridgeClient(
          socketPath: coordinator.bridge.socketPath,
          token: coordinator.bridge.register(threadID: planner.id, depth: 0))
        try plannerClient.connect()
        var refused: JSON?
        DispatchQueue.global().async {
          refused = try? plannerClient.requestSync(
            "bridge/call", params: ["tool": "list_agents", "arguments": [:]])
        }
        t.expect(rig.wait(15) { refused != nil }, "planner call timed out")
        t.eq(refused?["isError"]?.bool, true)
        t.expect(refused?["text"]?.string?.contains("planners can't use Walrus agent tools") == true)
        plannerClient.close()
        host.threads.removeAll { $0.id == planner.id }
      }

      host.config.agents[1].allowAsSubagent = false  // agy disallowed as target
      let restrictedList = try callTool("list_agents")
      let restrictedIDs = (restrictedList["available_agents"]?.array ?? []).compactMap {
        $0["id"]?.string
      }
      t.eq(restrictedIDs, ["claude"])
      host.config.agents[1].allowAsSubagent = true
    }

    // 3b. spawn_agent sync with permissions ("perm2") — auto-approves without hanging!
    let spawned = try callTool("spawn_agent", [
      "agent": "agy",
      "role": "Permission test",
      "prompt": "perm2",
      "wait": true,
    ])
    let subID = spawned["subagent_id"]?.string ?? ""
    t.expect(!subID.isEmpty)
    t.eq(spawned["agent"]?.string, "agy")
    t.eq(spawned["status"]?.string, "idle")
    t.eq(spawned["output"]?.string, "a=allow,7=allow")

    // 3b2. Without auto-approval a waiting spawn returns as soon as the subagent is stuck on
    // a permission prompt (nobody else will answer it), reported as needs_input, not running.
    do {
      host.config.subagentAutoApprove = false
      defer { host.config.subagentAutoApprove = true }
      let blocked = try callTool("spawn_agent", [
        "agent": "agy", "prompt": "perm2", "wait": true, "timeout_seconds": 10,
      ])
      t.eq(blocked["status"]?.string, "needs_input")
      t.eq(blocked["timed_out"]?.bool, nil)
      t.expect(blocked["note"]?.string?.contains("“Do a”") == true, blocked["note"]?.string ?? "nil")
      let blockedID = blocked["subagent_id"]?.string ?? ""
      let waited = try callTool("wait_agents", ["subagent_ids": [.string(blockedID)], "timeout_seconds": 10])
      t.eq(waited["timed_out"]?.bool, false)
      _ = try callTool("cancel_agent", ["subagent_id": .string(blockedID)])
    }

    // Verify child (depth 1) STILL gets MCP server config (recursive sessions enabled!)
    let childUUID = UUID(uuidString: subID)!
    let childThread = host.threadInfo(for: childUUID)!
    t.eq(childThread.subagentDepth, 1)
    t.eq(coordinator.mcpServers(for: childThread).count, 1)

    // 3c. send_to_agent continues the same persistent session ("count" → prompts=2)
    let followup = try callTool("send_to_agent", [
      "subagent_id": .string(subID),
      "message": "count",
      "wait": true,
    ])
    t.eq(followup["output"]?.string, "prompts=2")
    t.eq(followup["turns"]?.int, 2)

    // A wait spanning a refused prompt completes with the queued follow-up's result.
    let childSession = host.sessionForSubagent(childThread)
    childSession.send("reject")
    childSession.send("count")
    let followupWait = try callTool("wait_agents", ["subagent_ids": [.string(subID)], "timeout_seconds": 3])
    t.eq(followupWait["timed_out"]?.bool, false)
    let result = followupWait["subagents"]?.array?.first
    t.eq(result?["status"]?.string, "idle")
    t.eq(result?["output"]?.string, "prompts=4")
    t.eq(result?["error"], nil)

    // 3d. Recursive spawn from child (depth 1 → depth 2), and depth 2 hits maxDepth=2
    let childToken = coordinator.bridge.register(threadID: childThread.id, depth: 1)
    let childClient = SubagentBridgeClient(socketPath: coordinator.bridge.socketPath, token: childToken)
    try childClient.connect()
    defer { childClient.close() }
    var grandDone = false
    var grandRes: Result<JSON, Error>?
    DispatchQueue.global().async {
      grandRes = Result {
        try childClient.requestSync(
          "bridge/call",
          params: [
            "tool": "spawn_agent",
            "arguments": ["agent": "claude", "prompt": "hello from depth 1", "wait": true],
          ])
      }
      grandDone = true
    }
    t.expect(rig.wait(15) { grandDone }, "grandchild spawn timed out")
    let grandEnvelope = try grandRes!.get()
    t.eq(grandEnvelope["isError"]?.bool, false)
    let grandJSON = try JSON.parse(Data((grandEnvelope["text"]?.string ?? "").utf8))
    let grandUUID = UUID(uuidString: grandJSON["subagent_id"]?.string ?? "")!
    let grandThread = host.threadInfo(for: grandUUID)!
    t.eq(grandThread.subagentDepth, 2)
    // Depth 2 == maxDepth(2), so grandchild does NOT receive MCP server (fork-bomb guard)
    t.eq(coordinator.mcpServers(for: grandThread).count, 0)

    childSession.send("crash")
    childSession.send("count")
    let disconnected = try callTool("wait_agents", ["subagent_ids": [.string(subID)], "timeout_seconds": 3])
    t.eq(disconnected["timed_out"]?.bool, false)
    t.eq(disconnected["subagents"]?.array?.first?["status"]?.string, "error")

    // 3e. Parallel async spawn + wait_agents
    let bg1 = try callTool("spawn_agent", ["agent": "agy", "prompt": "hi 1", "wait": false])
    let bg2 = try callTool("spawn_agent", ["agent": "claude", "prompt": "hi 2", "wait": false])
    let bgID1 = bg1["subagent_id"]!.string!
    let bgID2 = bg2["subagent_id"]!.string!
    let waited = try callTool("wait_agents", ["subagent_ids": [.string(bgID1), .string(bgID2)], "mode": "all"])
    t.eq(waited["timed_out"]?.bool, false)
    let subArr = waited["subagents"]?.array ?? []
    t.eq(subArr.count, 2)
    t.expect(subArr.allSatisfy { $0["output"]?.string?.contains("pong") == true })

    // 3e2. Explicit full-access override is respected instead of auto
    let fullSub = try callTool("spawn_agent", [
      "agent": "agy",
      "prompt": "hello",
      "mode": "full-access",
      "wait": true,
    ])
    t.eq(fullSub["output"]?.string, "pong mode=full-access")
    t.eq(fullSub["mode"]?.string, "full-access")

    // 3e2b. Model and effort chosen at spawn, by name / alias. The effort ("max")
    // only exists on the requested model, so the model must be applied first.
    let tuned = try callTool("spawn_agent", [
      "agent": "agy", "prompt": "opts", "model": "Big Model", "effort": "MAX", "wait": true,
    ])
    t.eq(tuned["output"]?.string, "model=big effort=max")
    t.eq(tuned["model"]?.string, "big")
    t.eq(tuned["effort"]?.string, "max")
    let tunedID = tuned["subagent_id"]?.string ?? ""
    let tunedThread = host.sessions[UUID(uuidString: tunedID)!]!.thread
    t.eq(tunedThread.settings, ["reasoning_effort": "max"])  // "effort" resolved to the real id

    // list_agents now reports what agy offers.
    let listedOpts = try callTool("list_agents")
    let agyEntry = listedOpts["available_agents"]?.array?.first { $0["id"]?.string == "agy" }
    t.eq(agyEntry?["modes"]?.array?.compactMap(\.string), ["auto", "full-access"])
    t.eq(agyEntry?["default_mode"]?.string, "auto")
    t.eq(agyEntry?["models"]?.array?.compactMap(\.string), ["small", "big"])
    t.eq(agyEntry?["efforts_by_model"]?["big"]?.array?.compactMap(\.string), ["low", "high", "max"])

    // set_agent_options changes both for the next turn.
    let changed = try callTool("set_agent_options", [
      "subagent_id": .string(tunedID), "model": "small", "effort": "low",
    ])
    t.eq(changed["model"]?.string, "small")
    t.eq(changed["effort"]?.string, "low")
    let afterChange = try callTool("send_to_agent", ["subagent_id": .string(tunedID), "message": "opts"])
    t.eq(afterChange["output"]?.string, "model=small effort=low")

    // agent_status lists what it can switch to (the small model has no "max").
    let tunedStatus = try callTool("agent_status", ["subagent_id": .string(tunedID)])
    t.eq(tunedStatus["available"]?["efforts"]?.array?.compactMap(\.string), ["low", "high"])
    t.eq(tunedStatus["available"]?["models"]?.array?.compactMap(\.string), ["small", "big"])

    // An unavailable effort is refused with the valid levels, and nothing changes.
    let badSet = try callToolRaw("set_agent_options", ["subagent_id": .string(tunedID), "effort": "max"])
    t.eq(badSet["isError"]?.bool, true)
    t.expect(badSet["text"]?.string?.contains("offered: low, high") == true, badSet["text"]?.string ?? "")
    let missing = try callToolRaw("set_agent_options", ["subagent_id": .string(tunedID)])
    t.eq(missing["isError"]?.bool, true)
    let stillLow = try callTool("send_to_agent", ["subagent_id": .string(tunedID), "message": "opts"])
    t.eq(stillLow["output"]?.string, "model=small effort=low")

    // A subagent whose mode couldn't be applied can be recovered with
    // set_agent_options, even when the mode picked is the one it's already in.
    let refusesFull = AgentSpec(id: "refuses-full", name: "Refuses Full",
      command: [rig.python, rig.script.path, rig.dir.appendingPathComponent("refuses-full.pid").path, "--refuse-full"])
    host.config.agents.append(refusesFull)
    defer { host.config.agents.removeAll { $0.id == refusesFull.id } }
    let badMode = try callTool("spawn_agent", [
      "agent": "refuses-full", "prompt": "hello", "mode": "full-access", "wait": true,
    ])
    t.eq(badMode["status"]?.string, "error")
    let badModeID = badMode["subagent_id"]?.string ?? ""
    let recovered = try callTool("set_agent_options", ["subagent_id": .string(badModeID), "mode": "auto"])
    t.eq(recovered["mode"]?.string, "auto")
    let afterRecover = try callTool("send_to_agent", ["subagent_id": .string(badModeID), "message": "hello"])
    t.eq(afterRecover["output"]?.string, "pong mode=auto")

    let stopped = host.sessions[UUID(uuidString: badModeID)!]!
    stopped.shutdown()
    let invalidMode = try callToolRaw("set_agent_options", [
      "subagent_id": .string(badModeID), "model": "big", "mode": "missing",
    ])
    t.eq(invalidMode["isError"]?.bool, true)
    t.expect(invalidMode["text"]?.string?.contains("offered: auto, full-access") == true)
    t.eq(stopped.thread.model, nil)
    t.eq(stopped.thread.mode, "auto")
    _ = try callTool("set_agent_options", ["subagent_id": .string(badModeID), "mode": "F.U-L_L access"])
    t.eq(stopped.thread.mode, "full-access")

    // Spawning with an effort the agent doesn't offer fails the task rather than
    // silently running on the default.
    let badSpawn = try callTool("spawn_agent", [
      "agent": "agy", "prompt": "opts", "effort": "ultra", "wait": true,
    ])
    t.eq(badSpawn["status"]?.string, "error")
    t.expect(badSpawn["error"]?.string?.contains("“ultra” isn't available") == true, badSpawn["error"]?.string ?? "")
    t.eq(badSpawn["output"]?.string, nil)

    // 3e3. Terminal UI launch command injection + staging + cleanup
    do {
      let codexSpec = AgentSpec(
        id: "codex", name: "Codex", command: ["codex-acp"],
        resumeCommand: "codex resume {id}", tuiCommand: "codex")
      let customSpec = AgentSpec(id: "custom", name: "Custom", command: ["my-cli"], tuiCommand: "my-cli")

      let claudeCmd = coordinator.tuiLaunchCommand(
        baseCommand: "claude --session-id 'abc' 'fix bug'", spec: claudeSpec, thread: rootThread)
      t.expect(claudeCmd.hasPrefix("claude --plugin-dir "))
      t.expect(claudeCmd.hasSuffix(" --session-id 'abc' 'fix bug'"))
      // An executable whose quoted path has a space keeps its options outside the quotes.
      let spaced = coordinator.tuiLaunchCommand(
        baseCommand: "'/Apps/My Tools/claude' --resume", spec: claudeSpec, thread: rootThread)
      t.expect(spaced.hasPrefix("'/Apps/My Tools/claude' --plugin-dir ") && spaced.hasSuffix(" --resume"), spaced)
      let claudePlugin = stagingDir
        .appendingPathComponent(rootThread.id.uuidString.lowercased())
        .appendingPathComponent("claude-plugin")
      t.expect(FileManager.default.fileExists(atPath: claudePlugin.appendingPathComponent(".claude-plugin/plugin.json").path))
      t.expect(FileManager.default.fileExists(atPath: claudePlugin.appendingPathComponent(".mcp.json").path))
      t.expect(FileManager.default.fileExists(atPath: claudePlugin.appendingPathComponent("skills/walrus-subagents/SKILL.md").path))

      let codexCmd = coordinator.tuiLaunchCommand(
        baseCommand: "codex resume 'abc'", spec: codexSpec, thread: rootThread)
      t.expect(codexCmd.hasPrefix("codex -c "))
      t.expect(codexCmd.contains("mcp_servers.walrus_\(rootThread.id.uuidString.prefix(8).lowercased()).command="))
      t.expect(codexCmd.hasSuffix(" resume 'abc'"))

      let agyCmd = coordinator.tuiLaunchCommand(
        baseCommand: "agy --conversation 'abc'", spec: agySpec, thread: rootThread)
      t.expect(agyCmd.hasPrefix("agy --add-dir "))
      t.expect(agyCmd.hasSuffix(" --conversation 'abc'"))
      let agyPlugin = stagingDir
        .appendingPathComponent(rootThread.id.uuidString.lowercased())
        .appendingPathComponent("agy-workspace/.agents/plugins/walrus")
      t.expect(FileManager.default.fileExists(atPath: agyPlugin.appendingPathComponent("plugin.json").path))
      t.expect(FileManager.default.fileExists(atPath: agyPlugin.appendingPathComponent("mcp_config.json").path))
      t.expect(FileManager.default.fileExists(atPath: agyPlugin.appendingPathComponent("skills/walrus-subagents/SKILL.md").path))

      let customCmd = coordinator.tuiLaunchCommand(
        baseCommand: "my-cli --flag", spec: customSpec, thread: rootThread)
      t.eq(customCmd, "my-cli --flag")

      // Cleanup removes staged files
      let ephemeral = ThreadInfo(projectID: projectID, agent: "claude", cwd: rig.dir.path)
      _ = coordinator.tuiLaunchCommand(baseCommand: "claude", spec: claudeSpec, thread: ephemeral)
      let ephDir = stagingDir.appendingPathComponent(ephemeral.id.uuidString.lowercased())
      t.expect(FileManager.default.fileExists(atPath: ephDir.path))
      coordinator.noteThreadDeleted(ephemeral.id)
      t.expect(!FileManager.default.fileExists(atPath: ephDir.path))
    }

    // 3e4. Restart resilience: stop bridge, start fresh server on same socket+key, existing client reconnects!
    do {
      let restartSock = "/tmp/walrus-restart-\(UUID().uuidString.prefix(8)).sock"
      let s1 = SubagentBridgeServer(socketPath: restartSock, keyFileURL: keyFile)
      s1.handler = { caller, method, _ in
        ["server": "s1", "method": .string(method), "thread": .string(caller.threadID.uuidString)]
      }
      try s1.start()
      let tok1 = s1.register(threadID: rootThread.id, depth: 0)

      let rc = SubagentBridgeClient(socketPath: restartSock, token: tok1)
      defer { rc.close() }
      try rc.connect()
      let r1 = try rc.requestSync("bridge/meta", retryOnDrop: true)
      t.eq(r1["server"]?.string, "s1")

      // Simulate Walrus quitting and relaunching
      s1.stop()
      let s2 = SubagentBridgeServer(socketPath: restartSock, keyFileURL: keyFile)
      defer { s2.stop() }
      s2.handler = { caller, method, _ in
        ["server": "s2", "method": .string(method), "thread": .string(caller.threadID.uuidString)]
      }
      try s2.start()
      let tok2 = s2.register(threadID: rootThread.id, depth: 0)
      t.eq(tok1, tok2)  // deterministic HMAC token survives restart!
      // Helpers started by an older build keep the token it gave them.
      for id in (0..<50).map({ _ in UUID() }) {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(id.uuidString.lowercased().utf8), using: SymmetricKey(data: try Data(contentsOf: keyFile)))
        t.eq(s2.token(for: id), mac.map { String(format: "%02x", $0) }.joined())
      }

      let r2 = try rc.requestSync("bridge/meta", retryOnDrop: true)
      t.eq(r2["server"]?.string, "s2")
    }

    // 3f. End-to-end walrus-mcp stdio binary test (if compiled beside test binary)
    if let mcpBin = SubagentCoordinator.resolveHelperExecutable() {
      coordinator.forgetOptions(agent: "claude")
      coordinator.flushCatalog()
      t.eq(try JSON.parse(Data(contentsOf: catalogURL))["claude"], nil)
      let custom = AgentSpec(id: "custom", name: "Custom", command: [])
      host.config.agents.append(custom)
      host.config.agents.append(AgentSpec(id: "ghost", name: "Ghost", command: ["ghost-cli"]))
      let thread = ThreadInfo(projectID: projectID, agent: custom.id, cwd: rig.dir.path)
      let manual = ThreadSession(thread: thread, spec: custom)
      manual.modes = [SessionChoice(id: "manual", name: "Manual"), SessionChoice(id: "yolo", name: "YOLO")]
      coordinator.noteOptions(from: manual)
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: mcpBin)
      var env = ProcessInfo.processInfo.environment
      env["WALRUS_BRIDGE_SOCK"] = coordinator.bridge.socketPath
      env["WALRUS_BRIDGE_TOKEN"] = token
      proc.environment = env
      let inp = Pipe(), out = Pipe()
      proc.standardInput = inp
      proc.standardOutput = out
      proc.standardError = FileHandle.nullDevice
      try proc.run()

      let reqs = [
        RPCMessage.request(id: .int(1), method: "initialize", params: ["protocolVersion": "2025-11-25"]),
        RPCMessage.notification(method: "notifications/initialized", params: [:]),
        RPCMessage.request(id: .int(2), method: "tools/list", params: [:]),
        RPCMessage.request(
          id: .int(3), method: "tools/call",
          params: ["name": "list_agents", "arguments": [:]]),
        RPCMessage.request(id: .int(4), method: "prompts/list", params: [:]),
        RPCMessage.request(
          id: .int(5), method: "prompts/get",
          params: ["name": .string(SubagentSkill.skillName)]),
      ]
      for r in reqs {
        inp.fileHandleForWriting.write(r.line)
      }
      try? inp.fileHandleForWriting.close()

      var mcpDone = false
      var mcpData = Data()
      DispatchQueue.global().async {
        mcpData = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        mcpDone = true
      }
      t.expect(rig.wait(10) { mcpDone }, "walrus-mcp did not exit")
      var lb = LineBuffer()
      let replies = lb.feed(mcpData).compactMap(RPCMessage.parse)
      t.eq(replies.count, 5)
      var byID: [RPCID: (JSON?, RPCError?)] = [:]
      for r in replies {
        if case .response(let id, let res, let err) = r { byID[id] = (res, err) }
      }
      if let (initRes, err) = byID[.int(1)], err == nil {
        t.eq(initRes?["serverInfo"]?["name"]?.string, "walrus")
        t.expect(initRes?["instructions"]?.string?.contains("Antigravity") == true)
        t.expect(initRes?["capabilities"]?["prompts"] != nil)
      } else {
        t.fail("unexpected initialize reply")
      }
      if let (listRes, err) = byID[.int(2)], err == nil {
        let tools = listRes?["tools"]?.array ?? []
        let toolNames = tools.compactMap { $0["name"]?.string }
        for part in ["spawn_agent", "send_to_agent", "wait_agents", "set_agent_options"] {
          t.expect(toolNames.contains(part), part)
        }
        let spawn = listRes?["tools"]?.array?.first { $0["name"]?.string == "spawn_agent" }
        let description = spawn?["inputSchema"]?["properties"]?["mode"]?["description"]?.string ?? ""
        t.expect(description.contains("agy: auto = auto, full-access = full-access"), description)
        t.expect(!description.contains("claude:"))  // not connected yet
        t.expect(description.contains("custom: no auto, full-access = yolo"), description)
        t.eq(spawn?["inputSchema"]?["properties"]?["mode"]?["enum"], ["auto", "full-access"])
        t.expect(toolNames.contains("finish_agent_worktree"))
        let spawnProps = tools.first { $0["name"]?.string == "spawn_agent" }?["inputSchema"]?["properties"]
        t.expect(spawnProps?["base"] != nil)
        t.expect(spawnProps?["changes"] != nil)
        t.expect(spawnProps?["device"] == nil)
      } else {
        t.fail("unexpected tools/list reply")
      }
      if let (callRes, err) = byID[.int(3)], err == nil {
        t.eq(callRes?["isError"]?.bool, false)
        let txt = callRes?["content"]?.array?.first?["text"]?.string ?? ""
        t.expect(txt.contains("\"agy\""))
        t.expect(!txt.contains("ghost"), "not-installed agents aren't offered")
      } else {
        t.fail("unexpected tools/call reply")
      }
      if let (plist, err) = byID[.int(4)], err == nil {
        let names = (plist?["prompts"]?.array ?? []).compactMap { $0["name"]?.string }
        t.eq(names, [SubagentSkill.skillName])
      } else {
        t.fail("unexpected prompts/list reply")
      }
      if let (pget, err) = byID[.int(5)], err == nil {
        let txt = pget?["messages"]?.array?.first?["content"]?["text"]?.string ?? ""
        t.expect(txt.contains("Walrus Cross-Agent Subagents"))
        t.expect(txt.contains("finish_agent_worktree"))
      } else {
        t.fail("unexpected prompts/get reply")
      }
    }

    try worktreeSpawnTests(t, host: host, rig: rig)
  }
}

@MainActor
private func worktreeSpawnTests(_ t: T, host: FakeSubagentHost, rig: FakeAgentRig) throws {
  let dir = makeRepo()
  let root = try git(dir, ["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .newlines) + "-configured"
  let fm = FileManager.default
  defer { for p in [dir, dir + ".worktrees", root] { try? fm.removeItem(atPath: p) } }
  try git(dir, ["commit", "--allow-empty", "-qm", "main"])
  let caller = try Git.addWorktree(repo: dir, branch: "caller", root: "sibling").get()
  try "caller only".write(toFile: caller + "/feature", atomically: true, encoding: .utf8)
  try git(caller, ["add", "feature"])
  try git(caller, ["commit", "-qm", "caller only"])
  let parent = ThreadInfo(projectID: UUID(), agent: "claude", cwd: caller, branch: "stale-metadata")
  host.threads.append(parent)
  host.config.worktreeRoot = root
  let coordinator = host.coordinator!
  coordinator.maxConcurrentPerParent = 1
  let handle = coordinator.bridge.handler!

  // Start a real bridge request on the main actor. Its result can be collected after the
  // test has changed the parent's lifecycle or issued a competing request.
  func spawn(_ from: ThreadInfo, workspace: String = "worktree") -> () throws -> JSON {
    var response: Result<JSON, Error>?
    Task { @MainActor in
      do {
        let caller = SubagentCaller(threadID: from.id, depth: from.subagentDepth ?? 0)
        let args: JSON = ["agent": "agy", "prompt": "hello", "workspace": .string(workspace), "wait": true]
        response = .success(try await handle(caller, "bridge/call", ["tool": "spawn_agent", "arguments": args]))
      } catch { response = .failure(error) }
    }
    return {
      guard rig.wait(10, { response != nil }), let response else { throw GitError("Spawn timed out") }
      return try response.get()
    }
  }

  func spawnedChild(_ response: JSON) throws -> ThreadInfo {
    let text = response["text"]?.string ?? ""
    guard response["isError"]?.bool == false,
      let id = try JSON.parse(Data(text.utf8))["subagent_id"]?.string.flatMap(UUID.init(uuidString:)),
      let child = host.threadInfo(for: id)
    else { throw GitError("Spawn failed: \(text)") }
    return child
  }

  let child = try spawnedChild(spawn(parent)())
  let destination = root + "/" + URL(fileURLWithPath: dir).lastPathComponent
  t.eq(URL(fileURLWithPath: child.cwd).deletingLastPathComponent().path, destination)
  t.eq(try git(child.cwd, ["rev-parse", "HEAD"]), try git(caller, ["rev-parse", "HEAD"]))
  try "child edit".write(toFile: child.cwd + "/feature", atomically: true, encoding: .utf8)
  try git(child.cwd, ["commit", "-qam", "child only"])
  let grandchild = try spawnedChild(spawn(child)())
  t.eq(URL(fileURLWithPath: grandchild.cwd).deletingLastPathComponent().path, destination)
  t.eq(try git(grandchild.cwd, ["rev-parse", "HEAD"]), try git(child.cwd, ["rev-parse", "HEAD"]))
  t.eq(try String(contentsOfFile: grandchild.cwd + "/feature", encoding: .utf8), "child edit")

  let pause = dir + "/.git/pause-checkout"
  let entered = dir + "/.git/checkout-path"
  let hooks = dir + "/.git/hooks"
  try git(dir, ["config", "core.hooksPath", hooks])
  let hook = hooks + "/post-checkout"
  let script = """
    #!/bin/sh
    pwd -P > \(Shell.quote(entered + ".tmp"))
    mv \(Shell.quote(entered + ".tmp")) \(Shell.quote(entered))
    while test -f \(Shell.quote(pause)); do sleep 0.05; done
    """
  try writeScript(hook, script)

  let independent = ThreadInfo(projectID: parent.projectID, agent: "claude", cwd: dir)
  host.threads.append(independent)
  for archive in [true, false] {
    try Data().write(to: URL(fileURLWithPath: pause))
    defer { try? fm.removeItem(atPath: pause) }
    let finishSpawn = spawn(parent)
    guard rig.wait(5, { fm.fileExists(atPath: entered) }) else { throw GitError("Checkout hook did not start") }
    let path = try String(contentsOfFile: entered, encoding: .utf8).trimmingCharacters(in: .newlines)
    let ref = try git(path, ["symbolic-ref", "HEAD"]).trimmingCharacters(in: .newlines)
    let before = host.childThreads(of: parent.id).map(\.id)
    if archive {
      for workspace in ["inherit", "worktree"] {
        let excess = try spawn(parent, workspace: workspace)()
        t.eq(excess["isError"]?.bool, true)
        t.expect(excess["text"]?.string?.contains("concurrent") == true)
      }
      // Another parent has its own capacity while the first parent's checkout is pending.
      _ = try spawnedChild(spawn(independent, workspace: "inherit")())
      host.threads[host.threads.firstIndex { $0.id == parent.id }!].archived = true
    } else {
      coordinator.noteThreadDeleted(parent.id)
      host.threads.removeAll { $0.id == parent.id }
      try Git.removeWorktree(repo: dir, path: caller).get()
    }
    try fm.removeItem(atPath: pause)
    let abandoned = try finishSpawn()
    t.eq(abandoned["isError"]?.bool, true)
    t.expect(abandoned["text"]?.string?.contains(archive ? "archived" : "no longer exists") == true)
    t.eq(host.childThreads(of: parent.id).map(\.id), before)
    t.expect(!fm.fileExists(atPath: path))
    t.expect(!Shell.run(["git", "-C", dir, "show-ref", "--verify", "--quiet", ref]).ok)
    if archive {
      t.eq(try spawn(parent, workspace: "inherit")()["isError"]?.bool, true)
      t.eq(try spawn(child, workspace: "inherit")()["isError"]?.bool, true)
      host.threads[host.threads.firstIndex { $0.id == parent.id }!].archived = false
      try fm.removeItem(atPath: entered)
    }
  }
  // Preserve and identify a checkout that was edited before its caller cancelled.
  try fm.removeItem(atPath: entered)
  try Data().write(to: URL(fileURLWithPath: pause))
  defer { try? fm.removeItem(atPath: pause) }
  let cancelled = spawn(independent)
  guard rig.wait(5, { fm.fileExists(atPath: entered) }) else { throw GitError("Checkout hook did not start") }
  let edited = try String(contentsOfFile: entered, encoding: .utf8).trimmingCharacters(in: .newlines)
  try "keep".write(toFile: edited + "/wip", atomically: true, encoding: .utf8)
  let children = host.childThreads(of: independent.id).map(\.id)
  coordinator.noteSessionCancelled(independent.id)
  try fm.removeItem(atPath: pause)
  let refusal = try cancelled()
  t.eq(refusal["isError"]?.bool, true)
  t.expect(refusal["text"]?.string?.contains(edited) == true, refusal["text"]?.string ?? "")
  t.eq(host.childThreads(of: independent.id).map(\.id), children)
  t.eq(try String(contentsOfFile: edited + "/wip", encoding: .utf8), "keep")
  // A hook failure happens after Git registers the worktree. The branch, checkout and
  // reservation must all be released before the same caller retries.
  let before = Git.worktrees(dir).map(\.path)
  let refs = try git(dir, ["for-each-ref", "--format=%(refname)", "refs/heads"])
  try "#!/bin/sh\nexit 1\n".write(toFile: hook, atomically: false, encoding: .utf8)
  t.eq(try spawn(independent)()["isError"]?.bool, true)
  t.eq(Git.worktrees(dir).map(\.path), before)
  t.eq(try git(dir, ["for-each-ref", "--format=%(refname)", "refs/heads"]), refs)
  try fm.removeItem(atPath: hook)
  _ = try spawnedChild(spawn(independent)())
}

func subagentWorktreeBridgeTests(_ t: T) throws {
  try withFakeAgent(t, optional: true) { rig in

    let fm = FileManager.default
    func git(_ cwd: String, _ args: [String]) {
      let r = Shell.run(["git", "-C", cwd] + args)
      t.expect(r.ok, "git \(args.joined(separator: " ")) failed: \(r.stderr)")
    }
    func writeFile(_ dir: String, _ rel: String, _ content: String) {
      let full = (dir as NSString).appendingPathComponent(rel)
      try? fm.createDirectory(
        atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
      try? content.write(toFile: full, atomically: true, encoding: .utf8)
    }

    // Set up a real temporary git repo with a linked parent worktree on a divergent branch + subdir.
    let mainRepo = fm.temporaryDirectory
      .appendingPathComponent("walrus-bridge-wt-\(UUID().uuidString)")
      .resolvingSymlinksInPath().path
    let wtRoot = mainRepo + "-wts"
    let nonRepoDir = fm.temporaryDirectory
      .appendingPathComponent("walrus-bridge-nonrepo-\(UUID().uuidString)")
      .resolvingSymlinksInPath().path
    defer {
      for p in [mainRepo, mainRepo + ".worktrees", wtRoot, nonRepoDir, nonRepoDir + ".worktrees"] {
        try? fm.removeItem(atPath: p)
      }
    }
    try fm.createDirectory(atPath: mainRepo, withIntermediateDirectories: true)
    try fm.createDirectory(atPath: nonRepoDir, withIntermediateDirectories: true)
    git(mainRepo, ["init", "-q", "-b", "main"])
    git(mainRepo, ["config", "user.email", "t@example.com"])
    git(mainRepo, ["config", "user.name", "T"])
    git(mainRepo, ["config", "commit.gpgsign", "false"])
    writeFile(mainRepo, ".gitignore", "ignored.tmp\n")
    writeFile(mainRepo, "shared.txt", "base-line\n")
    writeFile(mainRepo, "packages/core/mod.txt", "v1\n")
    git(mainRepo, ["add", "."])
    git(mainRepo, ["commit", "-q", "-m", "initial"])

    guard case .success(let parentWT) = Git.addWorktree(repo: mainRepo, branch: "feat/parent", root: wtRoot)
    else {
      t.fail("addWorktree feat/parent"); return
    }
    writeFile(parentWT, "parent-commit.txt", "only on feat/parent\n")
    git(parentWT, ["add", "."])
    git(parentWT, ["commit", "-q", "-m", "parent commit"])
    let parentHead = Git.resolveCommit(parentWT, ref: "HEAD")!

    writeFile(mainRepo, "main-only.txt", "only on main\n")
    git(mainRepo, ["add", "."])
    git(mainRepo, ["commit", "-q", "-m", "main commit"])
    let mainHead = Git.resolveCommit(mainRepo, ref: "HEAD")!

    let pid1 = rig.dir.appendingPathComponent("claude-wt.pid").path
    let pid2 = rig.dir.appendingPathComponent("agy-wt.pid").path
    let claudeSpec = AgentSpec(id: "claude", name: "Claude", command: [rig.python, rig.script.path, pid1])
    let agySpec = AgentSpec(id: "agy", name: "Antigravity", command: [rig.python, rig.script.path, pid2])
    let config = WalrusConfig(
      agents: [claudeSpec, agySpec],
      worktreeRoot: wtRoot,
      subagentsEnabled: true,
      subagentAutoApprove: true,
      subagentMaxDepth: 3)

    let sockPath = "/tmp/walrus-wt-test-\(UUID().uuidString.prefix(8)).sock"
    let keyFile = rig.dir.appendingPathComponent("bridge-wt.key")
    let bridge = SubagentBridgeServer(socketPath: sockPath, keyFileURL: keyFile)
    let coordinator = SubagentCoordinator(
      bridge: bridge, helperPath: "/bin/echo", catalogURL: nil,
      stagingBaseDir: rig.dir.appendingPathComponent("bridge-sessions-wt"))
    let host = makeBridgeHost(config: config, coordinator: coordinator)
    defer { host.shutdownAll() }
    try coordinator.bridge.start()

    let projectID = UUID()
    let parentSubdir = parentWT + "/packages/core"
    let parentThread = ThreadInfo(
      projectID: projectID, agent: "claude", title: "Parent WT",
      cwd: parentSubdir, branch: "feat/parent", isWorktree: true, worktreePath: parentWT)
    let siblingThread = ThreadInfo(
      projectID: projectID, agent: "claude", title: "Unrelated Thread", cwd: mainRepo)
    let nonRepoThread = ThreadInfo(
      projectID: projectID, agent: "claude", title: "NonRepo Thread", cwd: nonRepoDir)
    host.threads.append(contentsOf: [parentThread, siblingThread, nonRepoThread])

    @MainActor func connectClient(for thread: ThreadInfo) throws -> SubagentBridgeClient {
      let tok = coordinator.bridge.register(threadID: thread.id, depth: thread.subagentDepth ?? 0)
      let c = SubagentBridgeClient(socketPath: coordinator.bridge.socketPath, token: tok)
      try c.connect()
      return c
    }

    let parentClient = try connectClient(for: parentThread)
    defer { parentClient.close() }
    let siblingClient = try connectClient(for: siblingThread)
    defer { siblingClient.close() }
    let nonRepoClient = try connectClient(for: nonRepoThread)
    defer { nonRepoClient.close() }

    @MainActor func callRaw(
      _ client: SubagentBridgeClient, _ tool: String, _ args: JSON = [:]
    ) throws -> JSON {
      try bridgeCall(t, rig, client, tool, args)
    }

    @MainActor func callOK(
      _ client: SubagentBridgeClient, _ tool: String, _ args: JSON = [:]
    ) throws -> JSON {
      let res = try callRaw(client, tool, args)
      t.expect(res["isError"]?.bool == false, "tool \(tool) failed: \(res["text"]?.string ?? "")")
      return try JSON.parse(Data((res["text"]?.string ?? "").utf8))
    }

    // 1. Validation: unknown workspace, base/changes without worktree, invalid changes, non-repo.
    let badWS = try callRaw(parentClient, "spawn_agent", [
      "agent": "agy", "prompt": "hi", "workspace": "worktrees",
    ])
    t.eq(badWS["isError"]?.bool, true)
    t.expect(badWS["text"]?.string?.contains("Invalid workspace") == true)

    let baseOnInherit = try callRaw(parentClient, "spawn_agent", [
      "agent": "agy", "prompt": "hi", "workspace": "inherit", "base": "main",
    ])
    t.eq(baseOnInherit["isError"]?.bool, true)
    t.expect(baseOnInherit["text"]?.string?.contains("'base'") == true)

    let changesOnDefault = try callRaw(parentClient, "spawn_agent", [
      "agent": "agy", "prompt": "hi", "changes": "tracked",
    ])
    t.eq(changesOnDefault["isError"]?.bool, true)
    t.expect(changesOnDefault["text"]?.string?.contains("'changes'") == true)

    let badChanges = try callRaw(parentClient, "spawn_agent", [
      "agent": "agy", "prompt": "hi", "workspace": "worktree", "changes": "everything",
    ])
    t.eq(badChanges["isError"]?.bool, true)
    t.expect(badChanges["text"]?.string?.contains("Invalid changes") == true)

    let nonRepoErr = try callRaw(nonRepoClient, "spawn_agent", [
      "agent": "agy", "prompt": "hi", "workspace": "worktree",
    ])
    t.eq(nonRepoErr["isError"]?.bool, true)
    t.expect(!fm.fileExists(atPath: nonRepoDir + ".worktrees"), "no .worktrees created for non-repo")
    t.expect(
      !fm.fileExists(atPath: wtRoot + "/" + URL(fileURLWithPath: nonRepoDir).lastPathComponent),
      "no custom worktree root subdir created for non-repo")

    // 2. Spawn in worktree from linked parent subdir: gets parent's commit (not main) & subdir cwd.
    let child1 = try callOK(parentClient, "spawn_agent", [
      "agent": "agy", "role": "Subdir WT", "prompt": "hi", "workspace": "worktree", "wait": true,
    ])
    let child1ID = child1["subagent_id"]!.string!
    let child1WT = child1["worktree_path"]!.string!
    let child1CWD = child1["cwd"]!.string!
    let child1Branch = child1["branch"]!.string!
    t.eq(child1["is_worktree"]?.bool, true)
    t.eq(child1["base_sha"]?.string, parentHead)
    t.eq(child1["baseline_sha"]?.string, parentHead)
    t.eq(Git.canonicalPath(child1CWD), Git.canonicalPath(child1WT + "/packages/core"))
    t.expect(fm.fileExists(atPath: child1WT + "/parent-commit.txt"))
    t.expect(!fm.fileExists(atPath: child1WT + "/main-only.txt"))

    // Ownership enforcement: unrelated thread cannot call finish_agent_worktree on child1.
    let unauthorized = try callRaw(siblingClient, "finish_agent_worktree", [
      "subagent_id": .string(child1ID), "action": "inspect",
    ])
    t.eq(unauthorized["isError"]?.bool, true)

    // Non-worktree child cannot be passed to finish_agent_worktree.
    let inheritChild = try callOK(parentClient, "spawn_agent", [
      "agent": "agy", "prompt": "hi", "workspace": "inherit", "wait": true,
    ])
    let inheritFinish = try callRaw(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(inheritChild["subagent_id"]!.string!), "action": "inspect",
    ])
    t.eq(inheritFinish["isError"]?.bool, true)

    // 3. Spawn with changes: "all" carries parent's tracked + untracked (not ignored) without touching parent.
    writeFile(parentWT, "packages/core/mod.txt", "v1+parent-wip\n")
    writeFile(parentWT, "extra-untracked.txt", "from parent\n")
    writeFile(parentWT, "ignored.tmp", "secret\n")
    let parentStatusSnapshot = Git.statusRaw(parentWT)

    let child2 = try callOK(parentClient, "spawn_agent", [
      "agent": "agy", "role": "Carry All", "prompt": "hi",
      "workspace": "worktree", "changes": "all", "wait": true,
    ])
    let child2ID = child2["subagent_id"]!.string!
    let child2WT = child2["worktree_path"]!.string!
    t.eq(Git.statusRaw(parentWT), parentStatusSnapshot)
    t.eq(child2["base_sha"]?.string, parentHead)
    t.expect(child2["baseline_sha"]?.string != parentHead)
    t.eq(child2["changes_carried"]?.bool, true)
    t.eq(
      try String(contentsOfFile: child2WT + "/packages/core/mod.txt", encoding: .utf8),
      "v1+parent-wip\n")
    t.eq(
      try String(contentsOfFile: child2WT + "/extra-untracked.txt", encoding: .utf8),
      "from parent\n")
    t.expect(!fm.fileExists(atPath: child2WT + "/ignored.tmp"))

    // Child2 makes a commit and an uncommitted edit; inspect shows ONLY child2's contribution.
    writeFile(child2WT, "child2-added.txt", "hello\n")
    git(child2WT, ["add", "child2-added.txt"])
    git(child2WT, ["commit", "-q", "-m", "child2 work"])
    writeFile(child2WT, "child2-wip.txt", "not committed\n")

    let insp2 = try callOK(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(child2ID), "action": "inspect",
    ])
    t.eq(insp2["commit_count"]?.int, 1)
    t.eq(insp2["commits"]?.array?.first?["subject"]?.string, "child2 work")
    t.eq(insp2["changed_files"]?.array?.compactMap { $0["path"]?.string }, ["child2-added.txt"])
    t.eq(insp2["is_dirty"]?.bool, true)
    t.expect(
      (insp2["uncommitted"]?.array ?? []).contains { $0["path"]?.string == "child2-wip.txt" })

    // Clean parentWT so we can exercise merge on child1.
    git(parentWT, ["reset", "--hard", "-q", parentHead])
    try? fm.removeItem(atPath: parentWT + "/extra-untracked.txt")
    try? fm.removeItem(atPath: parentWT + "/ignored.tmp")

    // 4. Merge refusals: busy child, dirty child, dirty parent; then clean merge into parentWT!
    // 4a. Busy child refuses merge and remove.
    _ = try callOK(parentClient, "send_to_agent", [
      "subagent_id": .string(child1ID), "message": "sleep", "wait": false,
    ])
    t.expect(
      rig.wait(5) { host.existingSession(UUID(uuidString: child1ID)!)?.isBusy == true },
      "child1 did not become busy")
    let busyMerge = try callRaw(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(child1ID), "action": "merge",
    ])
    t.eq(busyMerge["isError"]?.bool, true)
    t.expect(busyMerge["text"]?.string?.contains("still running") == true)
    let busyRemove = try callRaw(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(child1ID), "action": "remove",
    ])
    t.eq(busyRemove["isError"]?.bool, true)
    _ = try callOK(parentClient, "cancel_agent", ["subagent_id": .string(child1ID), "shutdown": true])
    t.expect(
      rig.wait(5) { host.existingSession(UUID(uuidString: child1ID)!)?.isBusy != true },
      "child1 did not settle after cancel")

    // 4b. Dirty child refuses merge and mentions send_to_agent.
    writeFile(child1WT, "child1-feature.txt", "feature\n")
    let dirtyChildMerge = try callRaw(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(child1ID), "action": "merge",
    ])
    t.eq(dirtyChildMerge["isError"]?.bool, true)
    t.expect(dirtyChildMerge["text"]?.string?.contains("send_to_agent") == true)

    git(child1WT, ["add", "child1-feature.txt"])
    git(child1WT, ["commit", "-q", "-m", "feat: child1"])

    // 4c. Dirty parent refuses merge.
    writeFile(parentWT, "parent-wip.txt", "wip\n")
    let dirtyParentMerge = try callRaw(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(child1ID), "action": "merge",
    ])
    t.eq(dirtyParentMerge["isError"]?.bool, true)
    t.expect(dirtyParentMerge["text"]?.string?.contains("Parent checkout") == true)
    try? fm.removeItem(atPath: parentWT + "/parent-wip.txt")

    // 4d. Clean merge lands in parentWT (feat/parent), NOT mainRepo!
    let merged = try callOK(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(child1ID), "action": "merge",
    ])
    t.eq(merged["merged"]?.bool, true)
    t.eq(merged["parent_branch"]?.string, "feat/parent")
    t.eq(merged["child_branch"]?.string, child1Branch)
    t.eq(merged["commits_merged"]?.int, 1)
    t.expect(fm.fileExists(atPath: parentWT + "/child1-feature.txt"))
    t.expect(!fm.fileExists(atPath: mainRepo + "/child1-feature.txt"))
    t.eq(Git.resolveCommit(mainRepo, ref: "HEAD"), mainHead)

    // 5. Merge conflict reports conflicting files and aborts cleanly so parent remains clean.
    let conflictChild = try callOK(parentClient, "spawn_agent", [
      "agent": "agy", "role": "Conflict", "prompt": "hi", "workspace": "worktree", "wait": true,
    ])
    let conflictID = conflictChild["subagent_id"]!.string!
    let conflictWT = conflictChild["worktree_path"]!.string!
    writeFile(parentWT, "shared.txt", "parent-change\n")
    git(parentWT, ["add", "shared.txt"])
    git(parentWT, ["commit", "-q", "-m", "parent edits shared"])
    writeFile(conflictWT, "shared.txt", "child-change\n")
    git(conflictWT, ["add", "shared.txt"])
    git(conflictWT, ["commit", "-q", "-m", "child edits shared"])

    let conflictRes = try callRaw(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(conflictID), "action": "merge",
    ])
    t.eq(conflictRes["isError"]?.bool, true)
    let conflictMsg = conflictRes["text"]?.string ?? ""
    t.expect(conflictMsg.contains("shared.txt"), conflictMsg)
    t.expect(conflictMsg.contains("aborted"), conflictMsg)
    t.eq(Git.changedFiles(parentWT).count, 0)

    // 6. Remove: refuses if another live thread uses the checkout; otherwise removes keeping branch.
    let child1Thread = host.threadInfo(for: UUID(uuidString: child1ID)!)!
    let grandchildInChild1 = ThreadInfo(
      projectID: projectID, agent: "claude", title: "Grandchild in child1",
      cwd: child1CWD, branch: child1Branch, isWorktree: false,
      parentThreadID: child1Thread.id, subagentDepth: 2)
    host.threads.append(grandchildInChild1)

    let sharedRemove = try callRaw(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(child1ID), "action": "remove",
    ])
    t.eq(sharedRemove["isError"]?.bool, true)
    t.expect(sharedRemove["text"]?.string?.contains("another thread") == true)
    t.expect(fm.fileExists(atPath: child1WT))

    // Archiving doesn't release the checkout: the thread comes back with that cwd.
    host.threads[host.threads.firstIndex { $0.id == grandchildInChild1.id }!].archived = true
    let archivedRemove = try callRaw(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(child1ID), "action": "remove",
    ])
    t.eq(archivedRemove["isError"]?.bool, true)
    t.expect(archivedRemove["text"]?.string?.contains("an archived thread") == true)
    t.expect(fm.fileExists(atPath: child1WT))

    // Nor does a project opened on (a folder inside) the checkout.
    host.threads.removeAll { $0.id == grandchildInChild1.id }
    host.projects = [child1CWD]
    let projectRemove = try callRaw(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(child1ID), "action": "remove",
    ])
    t.eq(projectRemove["isError"]?.bool, true)
    t.expect(projectRemove["text"]?.string?.contains("open as the project") == true)
    t.expect(fm.fileExists(atPath: child1WT))

    // Once nothing else uses it, remove succeeds and keeps the branch.
    host.projects = []
    // Git ignores a skill copy, so an edit in one must reach Skills instead of a branch.
    let skillSupport = URL(fileURLWithPath: Git.canonicalPath(mainRepo) + "-skills")
    defer { try? fm.removeItem(at: skillSupport) }
    let skills = SkillStore(directory: skillSupport)
    var skillProject = Project(name: "Main", path: mainRepo)
    skillProject.id = projectID
    try skills.prepare()
    let skillFile = skillSupport.appendingPathComponent("name.md")
    try skillWrite(skillFile, skillMarkdown("demo"))
    try skills.add(SkillImport(url: skillFile), to: projectID)
    _ = try skills.refresh(projects: [skillProject], threads: [child1Thread])
    try skillWrite(URL(fileURLWithPath: child1WT + "/.agents/skills/demo/SKILL.md"), skillMarkdown("demo", "Child edit"))
    Git.configureRemovalRecovery(beside: skillSupport.appendingPathComponent("state.json"))
    defer { forgetRemovalRecovery() }
    let removedClean = try callOK(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(child1ID), "action": "remove",
    ])
    t.eq(removedClean["removed"]?.bool, true)
    t.eq(removedClean["branch_kept"]?.bool, true)
    let savedSkill = try skills.refresh(projects: [skillProject], threads: [child1Thread])[projectID]?
      .first { $0.name == "demo" }?.issues.first { $0.output }
    t.eq(savedSkill.flatMap { try? String(contentsOfFile: $0.path + "/SKILL.md", encoding: .utf8) }, skillMarkdown("demo", "Child edit"))
    t.expect(!fm.fileExists(atPath: child1WT))
    t.expect(
      Shell.run(["git", "-C", mainRepo, "rev-parse", "--verify", "--quiet", "refs/heads/\(child1Branch)"])
        .ok, "branch kept after remove")

    // Its thread now points into a deleted checkout: follow-ups are refused with a way on.
    let afterRemove = try callRaw(parentClient, "send_to_agent", [
      "subagent_id": .string(child1ID), "message": "continue",
    ])
    t.eq(afterRemove["isError"]?.bool, true)
    let afterRemoveText = afterRemove["text"]?.string ?? ""
    t.expect(afterRemoveText.contains("was removed"), afterRemoveText)
    t.expect(afterRemoveText.contains("base: \"\(child1Branch)\""), afterRemoveText)
    let removedStatus = try callOK(parentClient, "agent_status", ["subagent_id": .string(child1ID)])
    t.eq(removedStatus["worktree_removed"]?.bool, true)

    // Dirty child2 remove saves uncommitted edits to walrus-wt-delete-<n> and keeps its branch.
    let removedDirty = try callOK(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(child2ID), "action": "remove",
    ])
    t.eq(removedDirty["removed"]?.bool, true)
    t.eq(removedDirty["branch_kept"]?.bool, true)
    t.expect(removedDirty["saved_uncommitted_branch"]?.string?.hasPrefix("walrus-wt-delete-") == true)
    t.expect(!fm.fileExists(atPath: child2WT))

    // Removing again reports already_removed, and inspect still reads branch commits after removal.
    let removedAgain = try callOK(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(child2ID), "action": "remove",
    ])
    t.eq(removedAgain["removed"]?.bool, false)
    t.eq(removedAgain["already_removed"]?.bool, true)
    let inspAfterRemove = try callOK(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(child2ID), "action": "inspect",
    ])
    t.eq(inspAfterRemove["worktree_exists"]?.bool, false)
    t.eq(inspAfterRemove["commit_count"]?.int, 1)

    // 7. User worktree policy enforcement & list_agents reporting.
    do {
      defer { host.config.subagentWorktreePolicy = .preferInherit }

      // preferWorktree: default workspace becomes worktree in a repo, inherit outside a repo.
      host.config.subagentWorktreePolicy = .preferWorktree
      let listPref = try callOK(parentClient, "list_agents")
      t.eq(listPref["worktree_policy"]?.string, "prefer_worktree")
      let autoWT = try callOK(parentClient, "spawn_agent", [
        "agent": "agy", "prompt": "hi", "wait": true,
      ])
      t.eq(autoWT["is_worktree"]?.bool, true)
      let nonRepoFallback = try callOK(nonRepoClient, "spawn_agent", [
        "agent": "agy", "prompt": "hi", "wait": true,
      ])
      t.eq(nonRepoFallback["is_worktree"]?.bool, nil)

      // require: rejects explicit inherit, defaults to worktree, fails outside git repo.
      host.config.subagentWorktreePolicy = .require
      let listReq = try callOK(parentClient, "list_agents")
      t.eq(listReq["worktree_policy"]?.string, "require")
      let reqRejectInherit = try callRaw(parentClient, "spawn_agent", [
        "agent": "agy", "prompt": "hi", "workspace": "inherit",
      ])
      t.eq(reqRejectInherit["isError"]?.bool, true)
      let reqNonRepo = try callRaw(nonRepoClient, "spawn_agent", [
        "agent": "agy", "prompt": "hi",
      ])
      t.eq(reqNonRepo["isError"]?.bool, true)

      // forbid: rejects explicit worktree, allows inherit.
      host.config.subagentWorktreePolicy = .forbid
      let listForbid = try callOK(parentClient, "list_agents")
      t.eq(listForbid["worktree_policy"]?.string, "forbid")
      let forbidRejectWT = try callRaw(parentClient, "spawn_agent", [
        "agent": "agy", "prompt": "hi", "workspace": "worktree",
      ])
      t.eq(forbidRejectWT["isError"]?.bool, true)
      let forbidInherit = try callOK(parentClient, "spawn_agent", [
        "agent": "agy", "prompt": "hi", "wait": true,
      ])
      t.eq(forbidInherit["is_worktree"]?.bool, nil)
    }
  }
}

/// A newer `walrus-mcp` talking to a host from before an update must not offer, or forward,
/// what that host would reject or silently ignore.
func bridgeFeatureTests(_ t: T) throws {
  let tools: [JSON] = [
    ["name": "spawn_agent", "inputSchema": ["type": "object", "properties": ["agent": [:], "base": [:], "changes": [:], "device": [:]]]],
    ["name": "finish_agent_worktree"],
    ["name": "list_agents"],
  ]
  let old = BridgeFeatures.advertised(in: ["enabledAgents": []])
  t.eq(old, [])
  let filtered = BridgeFeatures.filter(tools: tools, supported: old)
  t.eq(filtered.compactMap { $0["name"]?.string }, ["spawn_agent", "list_agents"])
  let props = filtered[0]["inputSchema"]?["properties"]
  t.expect(props?["agent"] != nil && props?["base"] == nil && props?["changes"] == nil)

  t.expect(props?["device"] == nil)
  t.expect(BridgeFeatures.unsupported(tool: "spawn_agent", arguments: ["device": "box"], supported: old) != nil)
  let current = BridgeFeatures.advertised(in: ["features": .array(BridgeFeatures.all.map { .string($0) })])
  t.eq(BridgeFeatures.filter(tools: tools, supported: current), tools)

  t.expect(BridgeFeatures.unsupported(tool: "finish_agent_worktree", arguments: [:], supported: old) != nil)
  t.expect(BridgeFeatures.unsupported(tool: "spawn_agent", arguments: ["changes": "all"], supported: old) != nil)
  t.eq(BridgeFeatures.unsupported(tool: "spawn_agent", arguments: ["changes": .null], supported: old), nil)
  t.eq(BridgeFeatures.unsupported(tool: "spawn_agent", arguments: ["agent": "agy"], supported: old), nil)
  t.eq(BridgeFeatures.unsupported(tool: "finish_agent_worktree", arguments: [:], supported: current), nil)

  // No meta (timeout or dropped bridge) takes the most restrictive listing, never the subagent one.
  let unknown = BridgeFeatures.grants(nil)
  t.expect(!unknown.subagents && !unknown.browser)
  t.eq(BridgeFeatures.tools(subagent: tools, browser: [["name": "browser_click"]], meta: nil), [])
  let older = BridgeFeatures.grants(["enabledAgents": []])
  t.expect(older.subagents && !older.browser)
  let browserOnly = BridgeFeatures.grants(["subagentTools": false, "browser": true])
  t.expect(!browserOnly.subagents && browserOnly.browser)
  t.expect(BridgeFeatures.metaTimeout > 0 && BridgeFeatures.metaTimeout <= 10)

  // A recovered meta notifies only when the client was served the no-meta listing.
  t.expect(BridgeFeatures.shouldNotifyListChanged(servedWithoutMeta: true, recovered: tools))
  t.expect(!BridgeFeatures.shouldNotifyListChanged(servedWithoutMeta: false, recovered: tools))
  t.expect(!BridgeFeatures.shouldNotifyListChanged(servedWithoutMeta: true, recovered: []))
  t.expect(!BridgeFeatures.metaRetryDelays.isEmpty && BridgeFeatures.metaRetryDelays.reduce(0, +) < 600)
  t.expect(BridgeFeatures.metaTimeout + BridgeFeatures.listMetaTimeout < 10)
}

func subagentIsolatedBridgeTests(_ t: T) throws {
  let iso = try IsolatedBridgeDir(prefix: "walrus-smoke")
  var cleaned = false
  defer { if !cleaned { iso.cleanup() } }
  let fm = FileManager.default

  // Private 0700 dir outside the user's Walrus support directory.
  let attrs = try fm.attributesOfItem(atPath: iso.directory.path)
  let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
  t.eq(perms, 0o700)
  t.expect(!iso.directory.path.hasPrefix(Paths.supportDir.path))
  t.expect(!iso.stagingDir.path.hasPrefix(Paths.bridgeSessionsDir.path))
  t.expect(iso.stagingDir.path.hasPrefix(iso.directory.path + "/"))
  t.expect(iso.socketPath != Paths.defaultBridgeSocketPath)
  t.expect(iso.socketPath.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path))

  // Ephemeral random keys are 256-bit and distinct.
  let k1 = SubagentBridgeServer.randomKey()
  let k2 = SubagentBridgeServer.randomKey()
  t.eq(k1.count, 32)
  t.eq(k2.count, 32)
  t.expect(k1 != k2)

  // Bridge binds the temp socket, staging writes inside temp dir, and cleanup removes everything.
  let bridge = SubagentBridgeServer(socketPath: iso.socketPath, secretKey: k1)
  try bridge.start()
  t.eq(bridge.socketPath, iso.socketPath)
  t.expect(fm.fileExists(atPath: iso.socketPath))

  let threadID = UUID()
  let pluginDir = try SubagentSkill.stageClaudePlugin(
    threadID: threadID, socketPath: iso.socketPath, token: bridge.token(for: threadID),
    helperExecutable: "/bin/echo", baseDir: iso.stagingDir)
  t.expect(pluginDir.path.hasPrefix(iso.stagingDir.path + "/"))
  t.expect(fm.fileExists(atPath: pluginDir.appendingPathComponent(".mcp.json").path))

  bridge.stop()
  t.expect(!fm.fileExists(atPath: iso.socketPath))
  iso.cleanup()
  cleaned = true
  t.expect(!fm.fileExists(atPath: iso.directory.path))
}

/// An orchestrator hands work to a subagent that runs subagents of its own in the background.
func subagentOrchestratorTests(_ t: T) throws {
  // Agents are told whether the ones they spawn can nest further.
  func told(_ depth: Int, _ limit: Int, _ agents: [String: Bool?]) -> String {
    let listed: [JSON] = agents.sorted { $0.key < $1.key }.map { id, can in
      can.map { ["id": .string(id), "canSpawnSubagents": .bool($0)] } ?? ["id": .string(id)]
    }
    return SubagentSkill.instructions(
      enabledAgentsSummary: "x", meta: ["depth": .int(depth), "maxDepth": .int(limit), "enabledAgents": .array(listed)])
  }
  let top = told(0, 3, ["claude": true])
  t.expect(top.contains("Each subagent can also spawn") && !top.contains("You are a subagent yourself"))
  t.expect(told(1, 3, ["claude": true]).contains("You are a subagent yourself"))
  t.expect(told(2, 3, ["claude": false]).contains("can't spawn Walrus subagents of their own"))
  t.expect(told(0, 3, ["claude": false]).contains("can't spawn Walrus subagents of their own"))
  t.expect(told(0, 3, ["claude": true, "worker": false]).contains("Only these agents can spawn Walrus subagents of their own: claude."))
  // A host from before the per-agent flag: the depth alone decides.
  t.expect(told(0, 3, ["claude": nil]).contains("Each subagent can also spawn"))
  t.expect(told(0, 1, ["claude": nil]).contains("can't spawn Walrus subagents of their own"))

  try withFakeAgent(t, optional: true) { rig in
    let iso = try IsolatedBridgeDir(prefix: "walrus-orch")
    defer { iso.cleanup() }
    let spec = AgentSpec(
      id: "claude", name: "Claude", command: [rig.python, rig.script.path, rig.dir.appendingPathComponent("a.pid").path])
    var worker = AgentSpec(id: "worker", name: "Worker", command: spec.command)
    worker.canInvokeSubagents = false
    let bridge = SubagentBridgeServer(socketPath: iso.socketPath, secretKey: SubagentBridgeServer.randomKey())
    let coordinator = SubagentCoordinator(
      bridge: bridge, helperPath: "/bin/echo", catalogURL: nil, stagingBaseDir: iso.stagingDir)
    coordinator.installedCheck = { _ in true }
    let host = makeBridgeHost(config: WalrusConfig(agents: [spec, worker], subagentMaxDepth: 3), coordinator: coordinator)
    defer { host.shutdownAll() }
    try bridge.start()

    let root = ThreadInfo(projectID: UUID(), agent: "claude", title: "Root", cwd: rig.dir.path)
    host.threads.append(root)

    @MainActor func call(_ thread: ThreadInfo, _ tool: String, _ args: JSON = [:]) throws -> JSON {
      let client = SubagentBridgeClient(
        socketPath: iso.socketPath, token: bridge.register(threadID: thread.id, depth: thread.subagentDepth ?? 0))
      try client.connect()
      defer { client.close() }
      let res = try bridgeCall(t, rig, client, tool, args)
      t.eq(res["isError"]?.bool, false)
      return try JSON.parse(Data((res["text"]?.string ?? "").utf8))
    }
    @MainActor func spawn(_ parent: ThreadInfo, _ prompt: String, wait: Bool) throws -> ThreadInfo {
      let out = try call(parent, "spawn_agent", ["agent": "claude", "prompt": .string(prompt), "wait": .bool(wait)])
      return host.threadInfo(for: UUID(uuidString: out["subagent_id"]?.string ?? "")!)!
    }
    @MainActor func canNest(_ thread: ThreadInfo) throws -> [Bool?] {
      (try call(thread, "list_agents")["available_agents"]?.array ?? []).map { $0["can_spawn_subagents"]?.bool }
    }
    @MainActor func busy(_ thread: ThreadInfo) -> Bool { host.existingSession(thread.id)?.isBusy == true }

    for stop: JSON in [[:], ["shutdown": true]] {
      // The orchestrator ends its turn; the agents it started are still at work, two levels deep.
      let orchestrator = try spawn(root, "hello", wait: true)
      let lead = try spawn(orchestrator, "hello", wait: true)
      let leaf = try spawn(lead, "hold", wait: false)
      t.eq(leaf.subagentDepth, 3)
      t.expect(rig.wait { host.existingSession(leaf.id)?.status == .working }, "leaf runs")
      t.eq(try canNest(root), [true, false])
      t.eq(try canNest(lead), [false, false])
      t.eq(coordinator.mcpServers(for: lead).count, 1)
      t.eq(coordinator.mcpServers(for: leaf).count, 0)

      let id = JSON.string(orchestrator.id.uuidString)
      let status = try call(root, "agent_status", ["subagent_id": id])
      t.eq(status["status"]?.string, "idle")
      t.eq(status["running_subagents"]?.int, 1)
      t.expect(status["note"]?.string?.contains("wait_agents") == true)

      // Stopping it reaches the leaf through agents that are themselves idle.
      t.expect(!busy(orchestrator) && !busy(lead) && busy(leaf))
      guard case .object(var args) = stop else { continue }
      args["subagent_id"] = id
      // A blank id names nobody, not the only subagent there is.
      let client = SubagentBridgeClient(socketPath: iso.socketPath, token: bridge.register(threadID: root.id, depth: 0))
      defer { client.close() }
      for (tool, args) in [
        ("cancel_agent", ["subagent_id": " "]), ("agent_status", ["subagent_id": " "]),
        ("wait_agents", ["subagent_ids": [""]]),
      ] as [(String, JSON)] {
        t.expect(try bridgeCall(t, rig, client, tool, args)["isError"]?.bool == true, tool)
      }
      let unknown = try bridgeCall(t, rig, client, "cancel_agent", ["subagent_id": " bogus "])
      t.expect(unknown["text"]?.string?.contains("matching ' bogus '") == true, "quoted as it was given")
      t.expect(busy(leaf))
      t.eq(try call(root, "cancel_agent", .object(args))["note"], nil)
      t.expect(rig.wait { !busy(leaf) }, "leaf stops with its orchestrator")
      let after = try call(root, "agent_status", ["subagent_id": id])
      t.eq(after["running_subagents"], nil)
      t.eq(after["note"], nil)
    }

    // Removing a worktree stops only the threads in it, not their subagents elsewhere.
    let lead = try spawn(root, "hello", wait: true)
    let leaf = try spawn(lead, "hold", wait: false)
    t.expect(rig.wait { host.existingSession(leaf.id)?.status == .working }, "leaf runs")
    var ready = false
    Task { @MainActor in
      _ = await coordinator.prepareWorktreeRemoval(ids: [root.id], requireIdle: true)
      ready = true
    }
    t.expect(rig.wait { ready }, "removal prepared")
    rig.wait(0.3) { false }
    t.expect(busy(leaf), "a subagent in another checkout keeps working")

    // A prompt held back by a mode change goes with the stop, though its session is idle.
    let held = host.sessionForSubagent(lead)
    held.setMode("slow")
    held.send("count")
    t.expect(!held.isBusy && held.hasPendingPrompts, "the prompt waits for the mode")
    coordinator.noteSessionCancelled(root.id)
    t.expect(!held.hasPendingPrompts)
    t.expect(rig.wait { !busy(leaf) }, "leaf stops too")
    rig.wait(1) { false }
    t.expect(!held.items.contains { $0.text.hasPrefix("prompts=") }, "the held prompt never ran")

    // A thread loop in saved state ends instead of recursing forever.
    let a = UUID(), b = UUID()
    host.threads.append(ThreadInfo(id: a, projectID: root.projectID, agent: "claude", cwd: rig.dir.path, parentThreadID: b))
    host.threads.append(ThreadInfo(id: b, projectID: root.projectID, agent: "claude", cwd: rig.dir.path, parentThreadID: a))
    coordinator.noteSessionCancelled(a)
  }
}

func subagentDeviceTests(_ t: T) throws {
  try withFakeAgent(t) { rig in
    try withGitDevice(rig.dir) { box, _, local in
      var device = box
      device.agents = ["builder"]
      let copy = try RemoteGit.createCopy(of: local.path, on: device, folder: "~/project").get()
      let data = try JSONSerialization.data(withJSONObject: [
        "id": UUID().uuidString, "name": "Project", "path": local.path,
        "copies": [try JSONSerialization.jsonObject(with: JSONEncoder().encode(copy))],
      ])
      let project = try JSONDecoder().decode(Project.self, from: data)
      let pid = rig.dir.appendingPathComponent("device.pid").path
      let fake = fakeAgentScript.replacingOccurrences(of: "        prompts += 1", with: """
                prompts += 1
                import subprocess
                if prompts == 1:
                    assert open("file").read() == "carried" and not os.path.exists(".env")
                    open("task", "w").write("device work")
                else:
                    subprocess.check_call(["git", "add", "task"])
                    subprocess.check_call(["git", "-c", "user.name=T", "-c", "user.email=t@example.com",
                                           "commit", "-qm", "device commit"])
        """).replacingOccurrences(of: "        if \"--gate-session\"", with: """
                assert not p.get("mcpServers") and os.path.samefile(p["cwd"], ".")
                if "--gate-session"
        """)
      try fake.write(to: rig.script, atomically: true, encoding: .utf8)
      let builder = AgentSpec(id: "builder", name: "Builder", command: [rig.python, rig.script.path, pid])
      let mac = AgentSpec(id: "mac", name: "Mac", command: ["/bin/false"])
      var config = WalrusConfig(agents: [builder, mac], subagentsEnabled: true, subagentMaxDepth: 3)
      config.devices = [device]
      config.remoteDevicesEnabled = false
      let bridge = SubagentBridgeServer(socketPath: "/tmp/walrus-device-\(UUID()).sock",
        keyFileURL: rig.dir.appendingPathComponent("key"))
      let coordinator = SubagentCoordinator(bridge: bridge, helperPath: "/bin/echo", catalogURL: nil,
        stagingBaseDir: rig.dir.appendingPathComponent("bridge-sessions"))
      coordinator.installedCheck = { $0.id == "mac" }
      let host = makeBridgeHost(config: config, coordinator: coordinator)
      defer { host.shutdownAll() }
      let parent = ThreadInfo(projectID: project.id, agent: mac.id, cwd: local.path)
      host.threads = [parent]
      host.projectRecords = [project]
      try bridge.start()
      let token = bridge.register(threadID: parent.id, depth: 0)
      let client = SubagentBridgeClient(socketPath: bridge.socketPath, token: token)
      defer { client.close() }
      try client.connect()
      @MainActor func call(_ tool: String, _ args: JSON = [:]) throws -> JSON {
        let response = try bridgeCall(t, rig, client, tool, args)
        let text = response["text"]?.string ?? ""
        t.expect(response["isError"]?.bool == false, text)
        return try JSON.parse(Data(text.utf8))
      }
      let spawn: JSON = ["agent": "builder", "device": "Build box", "prompt": "edit", "changes": "tracked"]
      t.expect(try call("list_agents")["devices"] == nil)
      t.eq(try bridgeCall(t, rig, client, "spawn_agent", spawn)["isError"], true)
      host.config.remoteDevicesEnabled = true
      host.projectRecords = []
      t.expect(try call("list_agents")["devices"] == nil)
      host.projectRecords = [project]
      // The shim's enum must include a device-only agent, otherwise a schema-validating
      // client can never send the request that the bridge accepts.
      if let bin = SubagentCoordinator.resolveHelperExecutable() {
        var env = Shell.environment
        env["WALRUS_BRIDGE_SOCK"] = bridge.socketPath
        env["WALRUS_BRIDGE_TOKEN"] = token
        let request = RPCMessage.request(id: .int(1), method: "tools/list", params: [:])
        var reply: Shell.Result?
        DispatchQueue.global().async {
          reply = Shell.runWithInput(bin, [], input: String(decoding: request.line, as: UTF8.self),
            cwd: nil, timeout: 10, env: env)
        }
        guard rig.wait(12, { reply != nil }), let reply else { return t.fail("tools/list timed out") }
        let tools = try JSON.parse(Data(reply.stdout.utf8))["result"]?["tools"]?.array
        let props = tools?.first { $0["name"] == "spawn_agent" }?["inputSchema"]?["properties"]
        t.eq(props?["device"]?["type"], "string")
        t.eq(props?["agent"]?["enum"], ["mac", "builder"])
      }
      let agents = try call("list_agents")
      t.eq(agents["devices"]?.array?.first?["agents"], ["builder"])
      t.eq(agents["available_agents"]?.array?.compactMap { $0["id"]?.string }, ["mac"])
      t.eq(try bridgeCall(t, rig, client, "spawn_agent",
        ["agent": "mac", "device": "Build box", "prompt": "edit"])["isError"], true)
      t.eq(try bridgeCall(t, rig, client, "spawn_agent",
        ["agent": "builder", "prompt": "edit"])["isError"], true)
      try Data("carried".utf8).write(to: local.appendingPathComponent("file"))
      try Data("ignored".utf8).write(to: local.appendingPathComponent(".env"))
      let result = try call("spawn_agent", spawn)
      t.eq(result["output"], "pong mode=auto")
      guard let child = host.childThreads(of: parent.id).first, let path = child.remotePath,
        let branch = child.branch, let id = result["subagent_id"] else { return t.fail(result.pretty) }
      t.expect(!child.isWorktree && child.isRemote && child.worktreePath == nil)
      t.eq(child.cwd, RemoteAnchor.path(for: copy.id, in: rig.dir))
      t.eq(result["worktree_path"], .string(path))
      t.eq(child.worktreeBaseSHA, Git.resolveCommit(local.path))
      t.expect(child.worktreeBaselineSHA != child.worktreeBaseSHA)
      t.eq(coordinator.mcpServers(for: child), [])
      t.expect(!coordinator.offersSubagentTools(to: child, config: host.config))
      t.eq(host.existingSession(child.id)?.route, .remote(device, path: path))
      let inspect: JSON = ["subagent_id": id, "action": "inspect"]
      let merge: JSON = ["subagent_id": id, "action": "merge"]
      let dirty = try call("finish_agent_worktree", inspect)
      t.eq(dirty["commit_count"], 0)
      t.eq(dirty["is_dirty"], true)
      t.expect(try bridgeCall(t, rig, client, "finish_agent_worktree", merge)["text"]?.string?.contains("uncommitted") == true)
      t.eq(Git.resolveCommit(local.path, ref: branch), nil)
      t.eq(try call("send_to_agent", ["subagent_id": id, "message": "commit"])["output"], "pong mode=auto")
      t.eq(try call("finish_agent_worktree", inspect)["commit_count"], 1)
      t.eq(try bridgeCall(t, rig, client, "finish_agent_worktree", merge)["isError"], true)
      t.eq(try String(contentsOf: local.appendingPathComponent("file"), encoding: .utf8), "carried")
      try git(local, "restore", "file")
      t.eq(try call("finish_agent_worktree", merge)["merged"], true)
      t.eq(try String(contentsOf: local.appendingPathComponent("task"), encoding: .utf8), "device work")
      t.eq(Git.resolveCommit(local.path, ref: branch), Git.resolveCommit(path))
      t.eq(try call("finish_agent_worktree", ["subagent_id": id, "action": "remove"])["removed"], true)
      t.expect(!FileManager.default.fileExists(atPath: path))
      t.expect(Git.resolveCommit(copy.location.path, ref: branch) != nil)
      t.eq(try bridgeCall(t, rig, client, "send_to_agent", ["subagent_id": id, "message": "again"])["isError"], true)

      // The device check is stale. A launch that never made a session leaves no branch or folder.
      host.config.agents = [mac, AgentSpec(id: "builder", name: "Builder", command: ["/bin/false"])]
      let failed = try call("spawn_agent", [
        "device": .string(device.id.uuidString), "agent": "builder", "prompt": "edit",
      ])
      t.eq(failed["status"], "error")
      t.eq(failed["worktree_removed"], true)
      t.eq(Git.worktrees(copy.location.path).count, 1)
      t.eq(Git.resolveCommit(copy.location.path, ref: failed["branch"]?.string ?? "HEAD"), nil)
    }
  }
}
