import Darwin
import Foundation
import WalrusCore

// Stdio MCP server injected into every Walrus ACP and Terminal UI session.
// Forwards tool calls over a local Unix socket to Walrus's SubagentCoordinator:
// the cross-agent subagent tools and the built-in browser's `browser_*` tools.

private let stdoutLock = NSLock()

private func writeMessage(_ msg: RPCMessage) {
  let data = msg.line
  stdoutLock.lock()
  defer { stdoutLock.unlock() }
  data.withUnsafeBytes { raw in
    guard let base = raw.baseAddress else { return }
    var offset = 0
    while offset < raw.count {
      let n = Darwin.write(STDOUT_FILENO, base.advanced(by: offset), raw.count - offset)
      if n < 0 {
        if errno == EINTR { continue }
        return
      }
      if n == 0 { return }
      offset += n
    }
  }
}

private func writeLog(_ s: String) {
  let line = "[walrus-mcp] \(s)\n"
  _ = line.withCString { Darwin.write(STDERR_FILENO, $0, strlen($0)) }
}

private func formatAgentSummary(_ meta: JSON?) -> String {
  // No metadata at all (an older app) → name the built-ins; an empty list is authoritative.
  guard let agents = meta?["enabledAgents"]?.array else { return "claude, codex, agy, grok, cursor" }
  let parts: [String] = agents.compactMap { a in
    guard let id = a["id"]?.string else { return nil }
    let name = a["name"]?.string ?? id
    let suffix = a["isSelf"]?.bool == true ? " (your harness)" : ""
    return "\(id) (\(name)\(suffix))"
  }
  if let devices = meta?["devices"]?.array, !devices.isEmpty {
    let local = parts.isEmpty ? "none" : parts.joined(separator: ", ")
    let boxes = devices.map { device in
      let ids = device["agents"]?.array?.compactMap(\.string) ?? []
      return "\(device["name"]?.string ?? "device") (\(ids.isEmpty ? "no agents found" : ids.joined(separator: ", ")))"
    }
    return "on this Mac, \(local). On devices, " + boxes.joined(separator: ", ")
  }
  return parts.isEmpty ? "none (no agents are available as subagents)" : parts.joined(separator: ", ")
}

private func spawnModeDescription(_ meta: JSON?) -> String {
  let description = "Optional permission mode, one of two: 'auto' (default; the agent's own auto mode, e.g. Claude/agy auto, Codex Approve for me) or 'full-access' (no permission prompts at all, e.g. Claude bypassPermissions, Codex Full access; not every agent has one). There is no read-only mode: for a review, say \"don't edit files\" in the prompt."
  // bridgeMeta lists each agent's subagent modes: its auto mode (the default) and full access.
  let agents = (meta?["enabledAgents"]?.array ?? []).compactMap { agent -> String? in
    guard let id = agent["id"]?.string else { return nil }
    let modes = agent["modes"]?.array?.compactMap(\.string) ?? []
    guard !modes.isEmpty else { return nil }  // not connected yet
    let auto = agent["defaultMode"]?.string
    let full = modes.first { $0 != auto }
    return "\(id): " + (auto.map { "auto = \($0)" } ?? "no auto") + ", "
      + (full.map { "full-access = \($0)" } ?? "no full-access")
  }
  return agents.isEmpty ? description : description + " Known: " + agents.joined(separator: "; ") + "."
}

/// A schema property. Almost every tool argument is a described string, so the type defaults to that.
private func prop(_ description: String, type: JSON = "string", oneOf values: [JSON]? = nil) -> JSON {
  var p: [String: JSON] = ["type": type, "description": .string(description)]
  if let values { p["enum"] = .array(values) }
  return .object(p)
}

private func tool(_ name: String, _ description: String, required: [JSON] = [], _ properties: [String: JSON]) -> JSON {
  var schema: [String: JSON] = ["type": "object", "properties": .object(properties)]
  if !required.isEmpty { schema["required"] = .array(required) }
  return ["name": .string(name), "description": .string(description), "inputSchema": .object(schema)]
}

private func buildTools(_ meta: JSON?) -> [JSON] {
  let agents = formatAgentSummary(meta)
  var agentIDs: [JSON] = (meta?["enabledAgents"]?.array ?? []).compactMap { $0["id"] }
  let devices = meta?["devices"]?.array ?? []
  var deviceProps: [String: JSON] = [:]
  let deviceHelp = devices.isEmpty ? "" :
    " Choose a device for its tools or extra compute. It gets an isolated worktree without local services or ignored files such as .env. Ask it to commit, then use finish_agent_worktree merge to fetch and merge its work."
  if !devices.isEmpty {
    for id in devices.flatMap({ $0["agents"]?.array ?? [] }) where !agentIDs.contains(id) { agentIDs.append(id) }
    deviceProps["device"] = prop(
      "Optional device ID or name from list_agents. Pick an agent listed there. Always uses a new worktree. Device agents can’t spawn subagents.")
  }
  let subagentID = prop("The subagent_id returned by spawn_agent or list_agents.")

  return [
    tool(
      "list_agents",
      "List enabled Walrus agents, their known models, effort levels, modes and default spawn mode, plus subagents already spawned from this thread."
        + (devices.isEmpty ? "" : " Includes devices and the agent IDs available on each."),
      [:]),
    tool(
      "spawn_agent",
      "Spawn a full interactive subagent session on any enabled Walrus agent (\(agents)). "
        // Here too: some agents show the model tools but not the server's instructions.
        + SubagentSkill.nestingSummary(meta) + " "
        + "Set wait=false to launch in the background and run multiple agents (including alongside your own native subagents) in parallel, then collect results with wait_agents." + deviceHelp,
      required: ["agent", "prompt"],
      [
        "agent": prop(
          "Target agent ID to launch. Enabled agents: \(agents).", oneOf: agentIDs.isEmpty ? nil : agentIDs),
        "prompt": prop("Clear, actionable task instructions for the subagent."),
        "role": prop("Optional short label shown in Walrus's subagent bar (e.g. 'Codex code review', 'Antigravity UI pass')."),
        "model": prop("Optional model for the subagent (e.g. 'opus', 'sonnet', 'gpt-6.2-sol'), matched to the agent's models by ID or name, ignoring case. list_agents shows the models each agent offers. If the agent doesn't offer it the task is not started and the error lists the models it offers. Omit to use the agent's default."),
        "effort": prop("Optional reasoning effort level for the subagent (e.g. 'low', 'medium', 'high'). Levels are agent- and model-specific; list_agents shows them. If the agent doesn't offer it the task is not started and the error lists the levels it offers. Omit to use the agent's default."),
        "mode": prop(spawnModeDescription(meta), oneOf: ["auto", "full-access"]),
        "workspace": prop(
          "Where the subagent runs: 'inherit' (default, shares your working directory; best for reviews, research, or sequential edits) or 'worktree' (creates a fresh linked git worktree starting from your current checkout's HEAD without uncommitted changes unless 'changes' is set; best for parallel writers or isolated experiments). Unknown values are rejected.",
          oneOf: ["inherit", "worktree"]),
        "base": prop("Worktree only. Optional git ref, branch, or commit SHA resolved in your checkout to branch the worktree from (default: your checkout's HEAD). Rejected when workspace is not 'worktree'."),
        "changes": prop(
          "Worktree only. Whether to carry uncommitted edits from your checkout into the new worktree as a clean baseline commit without touching your index or working files: 'none' (default, clean commit at base), 'tracked' (staged + unstaged edits to tracked files), or 'all' (tracked + untracked non-ignored files). Ignored files are always excluded. Rejected when workspace is not 'worktree'.",
          oneOf: ["none", "tracked", "all"]),
        "wait": prop("If true (default), wait for the subagent's turn to finish and return its reply. If false, return immediately with subagent_id so you can run agents in parallel.", type: "boolean"),
        "timeout_seconds": prop("Maximum seconds to wait when wait=true (default 600, max 1800).", type: "number"),
      ].merging(deviceProps) { value, _ in value }),
    tool(
      "send_to_agent",
      "Send a follow-up message to an existing Walrus subagent session, continuing its conversation with full context.",
      required: ["subagent_id", "message"],
      [
        "subagent_id": subagentID,
        "message": prop("Follow-up message or next instruction for the subagent."),
        "wait": prop("If true (default), wait for the reply; if false, send asynchronously and return immediately.", type: "boolean"),
        "timeout_seconds": prop("Maximum seconds to wait when wait=true (default 600).", type: "number"),
      ]),
    tool(
      "wait_agents",
      "Wait for one or more running background Walrus subagents to finish their current turn and return their outputs. Also returns when a subagent is blocked on a permission prompt only the user can answer (status 'needs_input').",
      [
        "subagent_ids": [
          "type": "array",
          "items": ["type": "string"],
          "description": "Subagent IDs to wait for. Omit or pass empty array to wait for all currently running subagents.",
        ],
        "mode": prop(
          "'all' (default) waits until every listed subagent finishes; 'any' returns as soon as the first finishes.",
          oneOf: ["all", "any"]),
        "timeout_seconds": prop("Maximum seconds to wait (default 600).", type: "number"),
      ]),
    tool(
      "agent_status",
      "Check live status, recent tool calls, latest output preview, and current model/effort/mode of one subagent or all subagents spawned from this thread without blocking. For a single subagent, also lists the models, effort levels and modes it can switch to.",
      ["subagent_id": prop("Optional subagent_id. Omit to get status for all subagents of this thread.")]),
    tool(
      "set_agent_options",
      "Change an existing Walrus subagent's model, reasoning effort, and/or mode. The change applies to its next turn and persists for later turns. Values are validated against what the agent offers; on a mismatch nothing changes and the error lists the valid values. agent_status(subagent_id) shows the current and available values.",
      required: ["subagent_id"],
      [
        "subagent_id": subagentID,
        "model": prop("New model, by ID or name."),
        "effort": prop("New reasoning effort level (e.g. 'low', 'high')."),
        "mode": prop(
          "New permission mode: 'auto' (the agent's own auto mode) or 'full-access' (no permission prompts; not every agent has one).",
          oneOf: ["auto", "full-access"]),
      ]),
    tool(
      "cancel_agent",
      "Cancel a running Walrus subagent's current turn"
        + (BridgeFeatures.advertised(in: meta).contains(BridgeFeatures.cancelDescendants)
          ? " and everything its own subagents are running" : "")
        + " (and optionally shut down its process).",
      required: ["subagent_id"],
      [
        "subagent_id": prop("The subagent_id to cancel."),
        "shutdown": prop("If true, also stop the subagent process (it can still be resumed later via send_to_agent).", type: "boolean"),
      ]),
    tool(
      "finish_agent_worktree",
      "Inspect, merge, or clean up a subagent's git worktree created with workspace='worktree'\(devices.isEmpty ? "" : " or a device"). 'inspect' lists commits and changed files since baseline plus uncommitted edits. 'merge' merges the subagent's branch into your own checkout (requires the subagent to be idle with all changes committed and your checkout clean; on conflict, reports conflicting files and aborts cleanly so nothing is broken). 'remove' removes the worktree directory while keeping its branch (saves any uncommitted edits to a walrus-wt-delete branch; refuses if the subagent is busy or another live thread uses that checkout).",
      required: ["subagent_id", "action"],
      [
        "subagent_id": prop("The subagent_id returned by spawn_agent or list_agents (must be a direct worktree subagent of this thread)."),
        "action": prop(
          "Action to perform: 'inspect' (commits/files since baseline + uncommitted edits), 'merge' (merge subagent branch into your checkout), or 'remove' (remove checkout directory while keeping the branch).",
          oneOf: ["inspect", "merge", "remove"]),
      ]),
  ]
}

private let idempotentTools: Set<String> = ["list_agents", "agent_status", "wait_agents"]

// MARK: - Main loop

signal(SIGPIPE, SIG_IGN)
private var bridgeEnvironment = ProcessInfo.processInfo.environment

// Bundle creation and installation run before an agent session or its bridge exists.
do {
  let args = Array(CommandLine.arguments.dropFirst())
  if args.first == "--shared-mcp" {
    let directory: URL
    if args.count == 2 {
      // A helper inherits the agent's environment. Never let a redirected
      // HOME or CFFIXED_USER_HOME select a different set of commands.
      guard let home = getpwuid(getuid())?.pointee.pw_dir else { exit(1) }
      directory = Paths.supportDir
      let trusted = URL(fileURLWithPath: String(cString: home)).appendingPathComponent("Library/Application Support/walrus")
      guard directory.standardizedFileURL.path == trusted.standardizedFileURL.path else { exit(1) }
    } else {
      #if DEBUG
      guard args.count == 4, args[2] == "--test-support-dir", args[3].hasPrefix("/") else { exit(1) }
      directory = URL(fileURLWithPath: args[3], isDirectory: true)
      #else
      exit(1)
      #endif
    }
    guard let id = UUID(uuidString: args[1]),
      let servers = try? SharedMCPStore(directory: directory).read().servers,
      let server = servers.first(where: { $0.id == id }) else { exit(1) }
    if !server.isHTTP { try server.execute() }
    runHTTPServer(server)
  }
  if args.first == "--codex-bridge" {
    guard args.count == 2, args[1].hasPrefix("/"), let data = try? PrivateMCPFile.read(URL(fileURLWithPath: args[1])),
      let env = try? JSON.parse(data), let socket = env["WALRUS_BRIDGE_SOCK"]?.string,
      let token = env["WALRUS_BRIDGE_TOKEN"]?.string else { exit(1) }
    bridgeEnvironment = ["WALRUS_BRIDGE_SOCK": socket, "WALRUS_BRIDGE_TOKEN": token]
  }
  if args.count == 2, args[0] == "--prepare-update" {
    try prepareInstalledAppForUpdate(at: args[1])
    exit(0)
  }
  if args.count == 3, args[0] == "--replace-app" {
    try replaceInstalledApp(from: args[1], at: args[2])
    exit(0)
  }
  switch args {
  case ["--session-host"]:
    Shell.dropInheritedRepositoryVariables()
    try MainActor.assumeIsolated { try SessionHostClient.runHelper() }
    exit(0)
  case ["--device-link"]:
    RemoteLink.run()
  case ["--print-global-skill"]:
    try FileHandle.standardOutput.write(contentsOf: Data(SubagentSkill.skillMarkdown.utf8))
    exit(0)
  case ["--sync-global-skill"]:
    guard let file = SubagentSkill.bundledSkillFile else {
      writeLog("could not find the bundled walrus-subagents/SKILL.md")
      exit(1)
    }
    try SubagentSkill.syncGlobalSkill(config: WalrusConfig.load(), bundledFile: file)
    exit(0)
  default:
    break
  }
} catch {
  writeLog(errorText(error))
  exit(1)
}

guard let sockPath = bridgeEnvironment["WALRUS_BRIDGE_SOCK"], !sockPath.isEmpty,
  let token = bridgeEnvironment["WALRUS_BRIDGE_TOKEN"], !token.isEmpty
else {
  writeLog("missing WALRUS_BRIDGE_SOCK or WALRUS_BRIDGE_TOKEN")
  exit(2)
}

let client = SubagentBridgeClient(socketPath: sockPath, token: token)
// Connect eagerly if available; requestSync also reconnects lazily if Walrus restarts.
try? client.connect()

let inFlight = DispatchGroup()
let workQueue = DispatchQueue(label: "walrus.mcp.work", attributes: .concurrent)

/// Bounded so a stuck host can't block the MCP stdin loop; nil falls back to the most restrictive
/// listing (`BridgeFeatures.grants`), and the next `tools/list` asks again.
func fetchMeta(timeout: TimeInterval = BridgeFeatures.metaTimeout, quiet: Bool = false) -> JSON? {
  do {
    return try client.requestSync("bridge/meta", retryOnDrop: true, timeout: timeout)
  } catch {
    if !quiet { writeLog("bridge/meta unavailable (\(errorText(error)))") }
    return nil
  }
}

/// Agents list tools once at startup, so a listing served without meta (empty, for safety) must be
/// corrected by notification when the host answers. Guarded by `recoveryLock`.
private let recoveryLock = NSLock()
private var servedEmptyListing = false
private var recoveryRunning = false

private func startMetaRecovery() {
  let start = recoveryLock.withLock { () -> Bool in
    guard !recoveryRunning else { return false }
    recoveryRunning = true
    return true
  }
  guard start else { return }
  let thread = Thread {
    defer { recoveryLock.withLock { recoveryRunning = false } }
    for delay in BridgeFeatures.metaRetryDelays {
      Thread.sleep(forTimeInterval: delay)
      guard let meta = fetchMeta(quiet: true) else { continue }
      let tools = BridgeFeatures.tools(subagent: buildTools(meta), browser: BrowserTools.definitions, meta: meta)
      let notify = recoveryLock.withLock { () -> Bool in
        let served = servedEmptyListing
        servedEmptyListing = false
        return BridgeFeatures.shouldNotifyListChanged(servedWithoutMeta: served, recovered: tools)
      }
      if notify { writeMessage(.notification(method: "notifications/tools/list_changed", params: .object([:]))) }
      return
    }
    writeLog("bridge/meta still unavailable; giving up on refreshing the tool list")
  }
  thread.name = "walrus.mcp.meta-recovery"
  thread.start()
}

func handleRequest(id: RPCID, method: String, params: JSON) {
  func reply(_ result: JSON) { writeMessage(.response(id: id, result: result, error: nil)) }
  func fail(_ code: Int, _ message: String) {
    writeMessage(.response(id: id, result: nil, error: RPCError(code: code, message: message)))
  }
  /// A failed tool call is still a successful MCP response, so the agent sees the reason.
  func toolError(_ text: String) { reply(["content": [["type": "text", "text": .string(text)]], "isError": true]) }

  switch method {
  case "initialize":
    let proto = params["protocolVersion"]?.string ?? "2025-11-25"
    let meta = fetchMeta()
    if meta == nil { startMetaRecovery() }
    let grants = BridgeFeatures.grants(meta)
    let instructions = SubagentSkill.instructions(
      enabledAgentsSummary: formatAgentSummary(meta), subagents: grants.subagents, browser: grants.browser, meta: meta)
    reply([
      "protocolVersion": .string(proto),
      "capabilities": ["tools": ["listChanged": true], "prompts": [:]],
      "serverInfo": ["name": "walrus", "version": "0.1.0"],
      "instructions": .string(instructions),
    ])

  case "ping":
    reply([:])

  case "tools/list":
    let meta = fetchMeta(timeout: BridgeFeatures.listMetaTimeout)
    recoveryLock.withLock { servedEmptyListing = meta == nil }
    if meta == nil { startMetaRecovery() }
    let tools = BridgeFeatures.tools(subagent: buildTools(meta), browser: BrowserTools.definitions, meta: meta)
    reply(["tools": .array(tools)])

  case "prompts/list":
    let prompt = SubagentSkill.prompt(fetchMeta())
    reply(["prompts": .array(prompt.map {
      [["name": .string(SubagentSkill.skillName), "description": .string($0.description)]]
    } ?? [])])

  case "prompts/get":
    let name = params["name"]?.string ?? ""
    guard name == SubagentSkill.skillName, let prompt = SubagentSkill.prompt(fetchMeta()) else { return fail(RPCError.invalidParams, "Unknown prompt: \(name)") }
    reply([
      "description": .string(prompt.description),
      "messages": [["role": "user", "content": ["type": "text", "text": .string(prompt.text)]]],
    ])

  case "tools/call":
    guard let name = params["name"]?.string else { return fail(RPCError.invalidParams, "Missing tool name") }
    let arguments = params["arguments"] ?? .object([:])
    let retry = BrowserTools.isBrowserTool(name)
      ? BrowserTools.isRetrySafe(name, arguments: arguments) : idempotentTools.contains(name)
    inFlight.enter()
    workQueue.async {
      defer { inFlight.leave() }
      // Only calls that depend on a newer host feature pay for the extra meta round trip.
      if name == "finish_agent_worktree" || name == "spawn_agent" || BrowserTools.isBrowserTool(name) {
        let meta = fetchMeta()
        if meta != nil || (name == "spawn_agent" && arguments["device"] != nil && arguments["device"] != .null),
          let reason = BridgeFeatures.unsupported(
            tool: name, arguments: arguments, supported: BridgeFeatures.advertised(in: meta)) {
          return toolError("Error: \(reason)")
        }
      }
      do {
        let res = try client.requestSync(
          "bridge/call", params: ["tool": .string(name), "arguments": arguments],
          retryOnDrop: retry)
        // Screenshots come back as an extra image block.
        reply(["content": .array(BrowserReply.mcpContent(from: res)), "isError": .bool(res["isError"]?.bool ?? false)])
      } catch {
        toolError("Bridge error: \(errorText(error))")
      }
    }

  default:
    fail(RPCError.methodNotFound, "Unknown method \(method)")
  }
}

var lineBuf = LineBuffer()
var chunk = [UInt8](repeating: 0, count: 16384)
while true {
  let n = Darwin.read(STDIN_FILENO, &chunk, chunk.count)
  if n < 0 {
    if errno == EINTR { continue }
    break
  }
  if n == 0 { break }
  for lineData in lineBuf.feed(Data(chunk[0..<n])) {
    guard let msg = RPCMessage.parse(lineData) else { continue }
    switch msg {
    case .request(let id, let method, let params):
      handleRequest(id: id, method: method, params: params)
    case .notification, .response:
      break
    }
  }
}

_ = inFlight.wait(timeout: .now() + 2)
client.close()

/// Keep private headers inside this process even for adapters that put their
/// entire MCP configuration in argv. EOF from the agent ends outstanding calls.
private func runHTTPServer(_ server: SharedMCPServer) -> Never {
  let http = MCPHTTP(server)
  DispatchQueue.global().async {
    // Allow pipelined stdin without letting later requests overtake either
    // handshake step. Afterwards a cancellation must be able to pass a slow call.
    var ready: Task<Void, Never>?
    let active = DispatchGroup()
    while let line = readLine() {
      guard let message = try? JSON.parse(line) else { continue }
      active.enter()
      let work = Task { [ready] in
        defer { active.leave() }
        await ready?.value
        do {
          let response = try await http.post(message) { event in
            if let parsed = RPCMessage.parse(event) { writeMessage(parsed) }
          }
          if let response, let parsed = RPCMessage.parse(response) { writeMessage(parsed) }
        } catch {
          if message["method"] != nil, let id = RPCID(message["id"]) {
            writeMessage(.response(id: id, result: nil, error: RPCError(code: -32603, message: "MCP HTTP request failed.")))
          }
        }
      }
      if message["method"] == "initialize" || message["method"] == "notifications/initialized" { ready = work }
    }
    // Drain replies already on the wire and best-effort DELETE the session.
    // A server that never finishes a tool call cannot keep the helper alive.
    _ = active.wait(timeout: .now() + 2)
    let ended = DispatchSemaphore(value: 0)
    Task { await http.endSession(); ended.signal() }
    _ = ended.wait(timeout: .now() + 1)
    http.close()
    exit(0)
  }
  dispatchMain()
}
