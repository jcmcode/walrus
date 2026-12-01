import Foundation
@testable import WalrusCore

@MainActor
private final class TestSubagentHost: SubagentHost {
  var config: WalrusConfig
  var threads: [ThreadInfo] = []
  var sessions: [UUID: ThreadSession] = [:]
  let coordinator: SubagentCoordinator

  init(config: WalrusConfig, coordinator: SubagentCoordinator) {
    self.config = config
    self.coordinator = coordinator
    coordinator.host = self
  }

  func threadInfo(for id: UUID) -> ThreadInfo? {
    threads.first { $0.id == id }
  }

  func childThreads(of parentID: UUID) -> [ThreadInfo] {
    threads.filter { $0.parentThreadID == parentID }.sorted { $0.created < $1.created }
  }

  func allThreads() -> [ThreadInfo] { threads }

  func createSubagentThread(
    parent: ThreadInfo, agent: String, title: String, role: String?, cwd: String,
    branch: String?, isWorktree: Bool, worktreePath: String?, worktreeBaseSHA: String?,
    worktreeBaselineSHA: String?, model: String?, mode: String?,
    settings: [String: String]?
  ) -> ThreadInfo {
    var t = ThreadInfo(
      projectID: parent.projectID, agent: agent, title: title, cwd: cwd,
      branch: branch, isWorktree: isWorktree,
      worktreePath: worktreePath, worktreeBaseSHA: worktreeBaseSHA,
      worktreeBaselineSHA: worktreeBaselineSHA,
      parentThreadID: parent.id, subagentDepth: (parent.subagentDepth ?? 0) + 1,
      subagentRole: role)
    t.model = model
    t.mode = mode
    t.settings = settings
    threads.append(t)
    return t
  }

  func sessionForSubagent(_ thread: ThreadInfo) -> ThreadSession {
    if let s = sessions[thread.id] { return s }
    let spec = config.agent(thread.agent)!
    let s = ThreadSession(thread: thread, spec: spec)
    s.mcpServersProvider = { [weak self] in
      guard let self else { return [] }
      return self.coordinator.mcpServers(for: self.threadInfo(for: thread.id) ?? thread)
    }
    s.preferAutoMode = true
    s.autoApprovePermissions = config.subagentAutoApprove
    s.onOptionsChange = { [weak self] s in self?.coordinator.noteOptions(from: s) }
    s.onTurnEnd = { [weak self] info, reason in
      self?.coordinator.noteTurnFinished(info.id, stopReason: reason)
    }
    s.onError = { [weak self] info, msg in
      self?.coordinator.noteTurnError(info.id, message: msg)
    }
    sessions[thread.id] = s
    return s
  }

  func existingSession(_ id: UUID) -> ThreadSession? {
    sessions[id]
  }

  func shutdownAll() {
    for s in sessions.values { s.terminateNow(grace: 0.5) }
    coordinator.bridge.stop()
  }
}

func subagentBridgeTests(_ t: T) throws {
  // 1. preferredAutoModeID across all harness mode shapes
  MainActor.assumeIsolated {
    let claudeModes = ["default", "acceptEdits", "plan", "auto", "bypassPermissions"].map {
      SessionChoice(id: $0, name: $0)
    }
    t.eq(ThreadSession.preferredAutoModeID(in: claudeModes), "bypassPermissions")

    let codexModes = ["read-only", "workspace-write", "agent", "agent-full-access"].map {
      SessionChoice(id: $0, name: $0)
    }
    t.eq(ThreadSession.preferredAutoModeID(in: codexModes), "agent-full-access")

    let agyModes = ["default", "accept-edits", "auto", "plan"].map {
      SessionChoice(id: $0, name: $0)
    }
    t.eq(ThreadSession.preferredAutoModeID(in: agyModes), "auto")

    let customModes = ["ask", "accept-edits"].map { SessionChoice(id: $0, name: $0) }
    t.eq(ThreadSession.preferredAutoModeID(in: customModes), "accept-edits")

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

  // 2b. Legacy AgentSpec / WalrusConfig decoding & global skill install/uninstall
  do {
    let legacyJSON = """
      {"agents":[{"id":"claude","name":"Claude","command":["claude-acp"],"env":{},"enabled":true}]}
      """
    let decoded = try JSONDecoder().decode(WalrusConfig.self, from: Data(legacyJSON.utf8))
    t.eq(decoded.agents.count, 1)
    t.eq(decoded.agents[0].canInvokeSubagents, true)
    t.eq(decoded.agents[0].allowAsSubagent, true)
    t.eq(decoded.subagentsEnabled, true)
    t.eq(decoded.subagentWorktreePolicy, .preferInherit)
    t.eq(decoded.subagentsSetupComplete, false)

    let tmpSkills = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-skills-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmpSkills) }
    t.expect(!SubagentSkill.isGlobalSkillInstalled(root: tmpSkills))
    try SubagentSkill.installGlobalSkill(root: tmpSkills)
    t.expect(SubagentSkill.isGlobalSkillInstalled(root: tmpSkills))
    try SubagentSkill.uninstallGlobalSkill(root: tmpSkills)
    t.expect(!SubagentSkill.isGlobalSkillInstalled(root: tmpSkills))
  }

  // 3. Full coordinator + Unix socket bridge + auto-approve + multi-turn + async parallel + recursion + walrus-mcp
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return print("  (skipped: no python3)") }
    defer { rig.cleanup() }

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
    let coordinator = SubagentCoordinator(bridge: bridge, helperPath: "/bin/echo")
    coordinator.stagingBaseDir = stagingDir
    let host = TestSubagentHost(config: config, coordinator: coordinator)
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

    @MainActor func callTool(_ name: String, _ args: JSON = [:]) throws -> JSON {
      var done = false
      var out: Result<JSON, Error>?
      DispatchQueue.global().async {
        out = Result { try client.requestSync("bridge/call", params: ["tool": .string(name), "arguments": args]) }
        done = true
      }
      t.expect(rig.wait(15) { done }, "tool \(name) timed out")
      let res = try out!.get()
      t.expect(res["isError"]?.bool == false, "tool \(name) returned error: \(res["text"]?.string ?? "")")
      let text = res["text"]?.string ?? ""
      return try JSON.parse(Data(text.utf8))
    }

    /// The raw `{text, isError}` envelope, for calls expected to fail.
    @MainActor func callToolRaw(_ name: String, _ args: JSON = [:]) throws -> JSON {
      var done = false
      var out: Result<JSON, Error>?
      DispatchQueue.global().async {
        out = Result { try client.requestSync("bridge/call", params: ["tool": .string(name), "arguments": args]) }
        done = true
      }
      t.expect(rig.wait(15) { done }, "tool \(name) timed out")
      return try out!.get()
    }

    // 3a. list_agents
    let listed = try callTool("list_agents")
    let agentIDs = (listed["available_agents"]?.array ?? []).compactMap { $0["id"]?.string }
    t.eq(agentIDs, ["claude", "agy"])

    // 3a2. Per-agent canInvokeSubagents & allowAsSubagent enforcement
    do {
      host.config.agents[0].canInvokeSubagents = false  // claude
      t.eq(coordinator.mcpServers(for: rootThread).count, 0)
      t.eq(
        coordinator.tuiLaunchCommand(
          baseCommand: "claude", spec: host.config.agents[0], thread: rootThread),
        "claude")
      host.config.agents[0].canInvokeSubagents = true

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

    // 3e2. Explicit mode override ("safe") is respected instead of auto
    let safeSub = try callTool("spawn_agent", [
      "agent": "agy",
      "prompt": "hello",
      "mode": "safe",
      "wait": true,
    ])
    t.eq(safeSub["output"]?.string, "pong mode=safe")
    t.eq(safeSub["mode"]?.string, "safe")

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
    t.eq(agyEntry?["models"]?.array?.compactMap(\.string), ["small", "big"])
    t.expect(agyEntry?["efforts"]?.array?.isEmpty == false)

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
      let claudePlugin = stagingDir
        .appendingPathComponent(rootThread.id.uuidString.lowercased())
        .appendingPathComponent("claude-plugin")
      t.expect(FileManager.default.fileExists(atPath: claudePlugin.appendingPathComponent(".claude-plugin/plugin.json").path))
      t.expect(FileManager.default.fileExists(atPath: claudePlugin.appendingPathComponent(".mcp.json").path))
      t.expect(FileManager.default.fileExists(atPath: claudePlugin.appendingPathComponent("skills/walrus-subagents/SKILL.md").path))

      let codexCmd = coordinator.tuiLaunchCommand(
        baseCommand: "codex resume 'abc'", spec: codexSpec, thread: rootThread)
      t.expect(codexCmd.hasPrefix("codex -c "))
      t.expect(codexCmd.contains("mcp_servers.walrus.command="))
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

      let r2 = try rc.requestSync("bridge/meta", retryOnDrop: true)
      t.eq(r2["server"]?.string, "s2")
    }

    // 3f. End-to-end walrus-mcp stdio binary test (if compiled beside test binary)
    if let mcpBin = SubagentCoordinator.resolveHelperExecutable() {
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
        t.expect(toolNames.contains("spawn_agent"))
        t.expect(toolNames.contains("send_to_agent"))
        t.expect(toolNames.contains("wait_agents"))
        t.expect(toolNames.contains("set_agent_options"))
        t.expect(toolNames.contains("finish_agent_worktree"))
        let spawnProps = tools.first { $0["name"]?.string == "spawn_agent" }?["inputSchema"]?["properties"]
        t.expect(spawnProps?["base"] != nil)
        t.expect(spawnProps?["changes"] != nil)
      } else {
        t.fail("unexpected tools/list reply")
      }
      if let (callRes, err) = byID[.int(3)], err == nil {
        t.eq(callRes?["isError"]?.bool, false)
        let txt = callRes?["content"]?.array?.first?["text"]?.string ?? ""
        t.expect(txt.contains("\"agy\""))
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
  }
}

func subagentWorktreeBridgeTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return print("  (skipped: no python3)") }
    defer { rig.cleanup() }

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
    let coordinator = SubagentCoordinator(bridge: bridge, helperPath: "/bin/echo")
    let host = TestSubagentHost(config: config, coordinator: coordinator)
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
      var done = false
      var out: Result<JSON, Error>?
      DispatchQueue.global().async {
        out = Result {
          try client.requestSync("bridge/call", params: ["tool": .string(tool), "arguments": args])
        }
        done = true
      }
      t.expect(rig.wait(15) { done }, "tool \(tool) timed out")
      return try out!.get()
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
    t.expect(sharedRemove["text"]?.string?.contains("another live thread") == true)
    t.expect(fm.fileExists(atPath: child1WT))

    // Once grandchild is gone (or archived), remove succeeds and keeps the branch.
    host.threads.removeAll { $0.id == grandchildInChild1.id }
    let removedClean = try callOK(parentClient, "finish_agent_worktree", [
      "subagent_id": .string(child1ID), "action": "remove",
    ])
    t.eq(removedClean["removed"]?.bool, true)
    t.eq(removedClean["branch_kept"]?.bool, true)
    t.expect(!fm.fileExists(atPath: child1WT))
    t.expect(
      Shell.run(["git", "-C", mainRepo, "rev-parse", "--verify", "--quiet", "refs/heads/\(child1Branch)"])
        .ok, "branch kept after remove")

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
