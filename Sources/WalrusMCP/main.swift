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

private func buildTools(_ meta: JSON?) -> [JSON] {
  let agents = formatAgentSummary(meta)
  let agentIDs: [JSON] = (meta?["enabledAgents"]?.array ?? []).compactMap { $0["id"] }
  var agentProp: [String: JSON] = [
    "type": "string",
    "description": .string("Target agent ID to launch. Enabled agents: \(agents)."),
  ]
  if !agentIDs.isEmpty {
    agentProp["enum"] = .array(agentIDs)
  }

  return [
    [
      "name": "list_agents",
      "description": "List enabled Walrus agents, their known models, effort levels, modes and default spawn mode, plus subagents already spawned from this thread.",
      "inputSchema": [
        "type": "object",
        "properties": [:],
      ],
    ],
    [
      "name": "spawn_agent",
      "description": .string(
        "Spawn a full interactive subagent session on any enabled Walrus agent (\(agents)). "
          + "Set wait=false to launch in the background and run multiple agents (including alongside your own native subagents) in parallel, then collect results with wait_agents."
      ),
      "inputSchema": [
        "type": "object",
        "required": ["agent", "prompt"],
        "properties": [
          "agent": .object(agentProp),
          "prompt": [
            "type": "string",
            "description": "Clear, actionable task instructions for the subagent.",
          ],
          "role": [
            "type": "string",
            "description": "Optional short label shown in Walrus's subagent bar (e.g. 'Codex code review', 'Antigravity UI pass').",
          ],
          "model": [
            "type": "string",
            "description": "Optional model for the subagent (e.g. 'opus', 'sonnet', 'gpt-6.2-sol'), matched to the agent's models by ID or name, ignoring case. list_agents shows the models each agent offers. If the agent doesn't offer it the task is not started and the error lists the models it offers. Omit to use the agent's default.",
          ],
          "effort": [
            "type": "string",
            "description": "Optional reasoning effort level for the subagent (e.g. 'low', 'medium', 'high'). Levels are agent- and model-specific; list_agents shows them. If the agent doesn't offer it the task is not started and the error lists the levels it offers. Omit to use the agent's default.",
          ],
          "mode": [
            "type": "string",
            "enum": ["auto", "full-access"],
            "description": .string(spawnModeDescription(meta)),
          ],
          "workspace": [
            "type": "string",
            "enum": ["inherit", "worktree"],
            "description": "Where the subagent runs: 'inherit' (default, shares your working directory; best for reviews, research, or sequential edits) or 'worktree' (creates a fresh linked git worktree starting from your current checkout's HEAD without uncommitted changes unless 'changes' is set; best for parallel writers or isolated experiments). Unknown values are rejected.",
          ],
          "base": [
            "type": "string",
            "description": "Worktree only. Optional git ref, branch, or commit SHA resolved in your checkout to branch the worktree from (default: your checkout's HEAD). Rejected when workspace is not 'worktree'.",
          ],
          "changes": [
            "type": "string",
            "enum": ["none", "tracked", "all"],
            "description": "Worktree only. Whether to carry uncommitted edits from your checkout into the new worktree as a clean baseline commit without touching your index or working files: 'none' (default, clean commit at base), 'tracked' (staged + unstaged edits to tracked files), or 'all' (tracked + untracked non-ignored files). Ignored files are always excluded. Rejected when workspace is not 'worktree'.",
          ],
          "wait": [
            "type": "boolean",
            "description": "If true (default), wait for the subagent's turn to finish and return its reply. If false, return immediately with subagent_id so you can run agents in parallel.",
          ],
          "timeout_seconds": [
            "type": "number",
            "description": "Maximum seconds to wait when wait=true (default 600, max 1800).",
          ],
        ],
      ],
    ],
    [
      "name": "send_to_agent",
      "description": "Send a follow-up message to an existing Walrus subagent session, continuing its conversation with full context.",
      "inputSchema": [
        "type": "object",
        "required": ["subagent_id", "message"],
        "properties": [
          "subagent_id": [
            "type": "string",
            "description": "The subagent_id returned by spawn_agent or list_agents.",
          ],
          "message": [
            "type": "string",
            "description": "Follow-up message or next instruction for the subagent.",
          ],
          "wait": [
            "type": "boolean",
            "description": "If true (default), wait for the reply; if false, send asynchronously and return immediately.",
          ],
          "timeout_seconds": [
            "type": "number",
            "description": "Maximum seconds to wait when wait=true (default 600).",
          ],
        ],
      ],
    ],
    [
      "name": "wait_agents",
      "description": "Wait for one or more running background Walrus subagents to finish their current turn and return their outputs. Also returns when a subagent is blocked on a permission prompt only the user can answer (status 'needs_input').",
      "inputSchema": [
        "type": "object",
        "properties": [
          "subagent_ids": [
            "type": "array",
            "items": ["type": "string"],
            "description": "Subagent IDs to wait for. Omit or pass empty array to wait for all currently running subagents.",
          ],
          "mode": [
            "type": "string",
            "enum": ["all", "any"],
            "description": "'all' (default) waits until every listed subagent finishes; 'any' returns as soon as the first finishes.",
          ],
          "timeout_seconds": [
            "type": "number",
            "description": "Maximum seconds to wait (default 600).",
          ],
        ],
      ],
    ],
    [
      "name": "agent_status",
      "description": "Check live status, recent tool calls, latest output preview, and current model/effort/mode of one subagent or all subagents spawned from this thread without blocking. For a single subagent, also lists the models, effort levels and modes it can switch to.",
      "inputSchema": [
        "type": "object",
        "properties": [
          "subagent_id": [
            "type": "string",
            "description": "Optional subagent_id. Omit to get status for all subagents of this thread.",
          ],
        ],
      ],
    ],
    [
      "name": "set_agent_options",
      "description": "Change an existing Walrus subagent's model, reasoning effort, and/or mode. The change applies to its next turn and persists for later turns. Values are validated against what the agent offers; on a mismatch nothing changes and the error lists the valid values. agent_status(subagent_id) shows the current and available values.",
      "inputSchema": [
        "type": "object",
        "required": ["subagent_id"],
        "properties": [
          "subagent_id": [
            "type": "string",
            "description": "The subagent_id returned by spawn_agent or list_agents.",
          ],
          "model": [
            "type": "string",
            "description": "New model, by ID or name.",
          ],
          "effort": [
            "type": "string",
            "description": "New reasoning effort level (e.g. 'low', 'high').",
          ],
          "mode": [
            "type": "string",
            "enum": ["auto", "full-access"],
            "description": "New permission mode: 'auto' (the agent's own auto mode) or 'full-access' (no permission prompts; not every agent has one).",
          ],
        ],
      ],
    ],
    [
      "name": "cancel_agent",
      "description": "Cancel a running Walrus subagent's current turn (and optionally shut down its process).",
      "inputSchema": [
        "type": "object",
        "required": ["subagent_id"],
        "properties": [
          "subagent_id": [
            "type": "string",
            "description": "The subagent_id to cancel.",
          ],
          "shutdown": [
            "type": "boolean",
            "description": "If true, also stop the subagent process (it can still be resumed later via send_to_agent).",
          ],
        ],
      ],
    ],
    [
      "name": "finish_agent_worktree",
      "description": "Inspect, merge, or clean up a subagent's git worktree created with workspace='worktree'. 'inspect' lists commits and changed files since baseline plus uncommitted edits. 'merge' merges the subagent's branch into your own checkout (requires the subagent to be idle with all changes committed and your checkout clean; on conflict, reports conflicting files and aborts cleanly so nothing is broken). 'remove' removes the worktree directory while keeping its branch (saves any uncommitted edits to a walrus-wt-delete branch; refuses if the subagent is busy or another live thread uses that checkout).",
      "inputSchema": [
        "type": "object",
        "required": ["subagent_id", "action"],
        "properties": [
          "subagent_id": [
            "type": "string",
            "description": "The subagent_id returned by spawn_agent or list_agents (must be a direct worktree subagent of this thread).",
          ],
          "action": [
            "type": "string",
            "enum": ["inspect", "merge", "remove"],
            "description": "Action to perform: 'inspect' (commits/files since baseline + uncommitted edits), 'merge' (merge subagent branch into your checkout), or 'remove' (remove checkout directory while keeping the branch).",
          ],
        ],
      ],
    ],
  ]
}

private let idempotentTools: Set<String> = ["list_agents", "agent_status", "wait_agents"]

// MARK: - Main loop

signal(SIGPIPE, SIG_IGN)

// Bundle creation and installation run before an agent session or its bridge exists.
do {
  let args = Array(CommandLine.arguments.dropFirst())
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
    try MainActor.assumeIsolated { try SessionHostClient.runHelper() }
    exit(0)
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
  writeLog(error.localizedDescription)
  exit(1)
}

let env = ProcessInfo.processInfo.environment
guard let sockPath = env["WALRUS_BRIDGE_SOCK"], !sockPath.isEmpty,
  let token = env["WALRUS_BRIDGE_TOKEN"], !token.isEmpty
else {
  writeLog("missing WALRUS_BRIDGE_SOCK or WALRUS_BRIDGE_TOKEN")
  exit(2)
}

let client = SubagentBridgeClient(socketPath: sockPath, token: token)
// Connect eagerly if available; requestSync also reconnects lazily if Walrus restarts.
try? client.connect()

let inFlight = DispatchGroup()
let workQueue = DispatchQueue(label: "walrus.mcp.work", attributes: .concurrent)

func fetchMeta() -> JSON? {
  try? client.requestSync("bridge/meta", retryOnDrop: true)
}

func handleRequest(id: RPCID, method: String, params: JSON) {
  switch method {
  case "initialize":
    let proto = params["protocolVersion"]?.string ?? "2025-11-25"
    let meta = fetchMeta()
    // Hosts from before the browser send neither flag and always offered the subagent tools.
    let instructions = SubagentSkill.instructions(
      enabledAgentsSummary: formatAgentSummary(meta),
      subagents: meta?["subagentTools"]?.bool != false,
      browser: meta?["browser"]?.bool == true)
    let result: JSON = [
      "protocolVersion": .string(proto),
      "capabilities": ["tools": [:], "prompts": [:]],
      "serverInfo": ["name": "walrus", "version": "0.1.0"],
      "instructions": .string(instructions),
    ]
    writeMessage(.response(id: id, result: result, error: nil))

  case "ping":
    writeMessage(.response(id: id, result: [:], error: nil))

  case "tools/list":
    let meta = fetchMeta()
    let tools = BridgeFeatures.tools(subagent: buildTools(meta), browser: BrowserTools.definitions, meta: meta)
    writeMessage(.response(id: id, result: ["tools": .array(tools)], error: nil))

  case "prompts/list":
    let prompts: [JSON] = [
      [
        "name": .string(SubagentSkill.skillName),
        "description": .string(SubagentSkill.skillDescription),
      ]
    ]
    writeMessage(.response(id: id, result: ["prompts": .array(prompts)], error: nil))

  case "prompts/get":
    let name = params["name"]?.string ?? ""
    guard name == SubagentSkill.skillName else {
      writeMessage(
        .response(
          id: id, result: nil,
          error: RPCError(code: RPCError.invalidParams, message: "Unknown prompt: \(name)")))
      return
    }
    let result: JSON = [
      "description": .string(SubagentSkill.skillDescription),
      "messages": [
        [
          "role": "user",
          "content": ["type": "text", "text": .string(SubagentSkill.skillMarkdown)],
        ]
      ],
    ]
    writeMessage(.response(id: id, result: result, error: nil))

  case "tools/call":
    guard let name = params["name"]?.string else {
      writeMessage(
        .response(
          id: id, result: nil,
          error: RPCError(code: RPCError.invalidParams, message: "Missing tool name")))
      return
    }
    let arguments = params["arguments"] ?? .object([:])
    let retry = BrowserTools.isBrowserTool(name)
      ? BrowserTools.isRetrySafe(name, arguments: arguments) : idempotentTools.contains(name)
    inFlight.enter()
    workQueue.async {
      defer { inFlight.leave() }
      // Only calls that depend on a newer host feature pay for the extra meta round trip.
      if name == "finish_agent_worktree" || name == "spawn_agent" || BrowserTools.isBrowserTool(name),
        let meta = fetchMeta(),
        let reason = BridgeFeatures.unsupported(
          tool: name, arguments: arguments, supported: BridgeFeatures.advertised(in: meta))
      {
        writeMessage(
          .response(
            id: id, result: ["content": [["type": "text", "text": .string("Error: \(reason)")]], "isError": true],
            error: nil))
        return
      }
      do {
        let res = try client.requestSync(
          "bridge/call", params: ["tool": .string(name), "arguments": arguments],
          retryOnDrop: retry)
        let isError = res["isError"]?.bool ?? false
        // Screenshots come back as an extra image block.
        let mcpResult: JSON = [
          "content": .array(BrowserReply.mcpContent(from: res)),
          "isError": .bool(isError),
        ]
        writeMessage(.response(id: id, result: mcpResult, error: nil))
      } catch {
        let mcpResult: JSON = [
          "content": [["type": "text", "text": .string("Bridge error: \(error.localizedDescription)")]],
          "isError": true,
        ]
        writeMessage(.response(id: id, result: mcpResult, error: nil))
      }
    }

  default:
    writeMessage(
      .response(
        id: id, result: nil,
        error: RPCError(code: RPCError.methodNotFound, message: "Unknown method \(method)")))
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
