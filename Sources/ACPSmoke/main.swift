import AppKit
import Foundation
import WalrusBrowser
import WalrusCore

// Drives an ACP agent headlessly through ThreadSession:
//   swift run acp-smoke <agent> "<prompt>" [--cwd dir] [--allow] [--session id]
//                       [--model id] [--mode id] [--trace] [--timeout secs] [--cancel-after secs]
//                       [--attach path]... [--ramble] [--status] [--effort level] [--subagents]
//                       [--browser [--browser-external]]
// --ramble treats the prompt as a ramble: it is sent as the planner's first message
// (read-only mode) and the parsed plan is printed at the end.
// --status runs the Status agent: the prompt is "demo" (a built-in synthetic project with a
// known answer key) or a path to a digest text file; the parsed report is printed at the end.
// --browser attaches the walrus MCP with the built-in browser tools, backed by a headless
// page in this process; each browser call is printed. --browser-external lifts the
// local-addresses-only policy. Add --subagents to offer the subagent tools too.
// --options takes no prompt: it prints the settings a new chat would show for the agent, read the
// way the app reads them before a first message (`SubagentCoordinator.lookUpOptions`).
// Prints each session/update compactly, then the final transcript. Permission
// requests are auto-answered (allow_once with --allow, otherwise reject).

func arg(_ v: String?) -> String {
  guard let v else { usage() }
  return v
}

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(2)
}

func usage() -> Never {
  fail(
    """
    usage: acp-smoke <agent> "<prompt>" [--cwd dir] [--allow] [--session id] [--model id] [--mode id] [--trace] [--timeout secs] [--cancel-after secs] [--attach path]... [--ramble] [--status] [--effort level] [--subagents] [--browser [--browser-external]]
           acp-smoke <agent> --options
    """)
}

var positional: [String] = []
var cwd = FileManager.default.currentDirectoryPath
var allow = false
var trace = false
var resume: String?
var model: String?
var mode: String?
var timeout: Double = 300
var cancelAfter: Double?
var attachPaths: [String] = []
var enableSubagents = false
var rambleMode = false
var statusMode = false
/// Digest refs for parsing the reply. Declared up here: a global below `dispatchMain()` is never
/// initialised (top-level code stops there), which the compiler flags as unreachable.
nonisolated(unsafe) var currentStatusRefs: [String: StatusDigest.ThreadRef] = [:]
/// Private bridge socket and temp directory cleaned up on every `exit()`.
nonisolated(unsafe) var smokeBridgeToStop: SubagentBridgeServer?
nonisolated(unsafe) var smokeTempDirToRemove: IsolatedBridgeDir?
var effort: String?
var enableBrowser = false
var browserExternal = false
var optionsMode = false
var args = CommandLine.arguments.dropFirst().makeIterator()
while let a = args.next() {
  switch a {
  case "--cwd": cwd = arg(args.next())
  case "--allow": allow = true
  case "--trace": trace = true
  case "--session": resume = arg(args.next())
  case "--model": model = arg(args.next())
  case "--mode": mode = arg(args.next())
  case "--timeout": timeout = Double(arg(args.next())) ?? 300
  case "--cancel-after": cancelAfter = Double(arg(args.next()))
  case "--attach": attachPaths.append(arg(args.next()))
  case "--subagents": enableSubagents = true
  case "--ramble": rambleMode = true
  case "--status": statusMode = true
  case "--effort": effort = arg(args.next())
  case "--options": optionsMode = true
  case "--browser": enableBrowser = true
  case "--browser-external": browserExternal = true
  case "-h", "--help": usage()
  default: positional.append(a)
  }
}
guard positional.count == (optionsMode ? 1 : 2) else { usage() }
let agentID = positional[0]
let prompt = optionsMode ? "" : positional[1]
cwd = Paths.expand(cwd)
if !cwd.hasPrefix("/") { cwd = FileManager.default.currentDirectoryPath + "/" + cwd }
// "/repo/." or "/repo/sub/.." would otherwise name the project "." or "..".
cwd = URL(fileURLWithPath: cwd).standardizedFileURL.path

if rambleMode && (mode != nil || enableSubagents || enableBrowser) {
  fail("--ramble runs the planner read-only and without Walrus tools; drop --mode / --subagents / --browser.")
}
if statusMode && resume != nil {
  fail("--status can't resume a conversation (--session): the Status prompt would be sent into it.")
}
// --browser too: it would attach the walrus MCP, which the app never gives a Status agent.
if statusMode && (rambleMode || mode != nil || enableSubagents || enableBrowser) {
  fail("--status runs read-only and without Walrus tools; drop --ramble / --mode / --subagents / --browser.")
}
var config = WalrusConfig.load()
if enableBrowser {
  config.browserEnabled = true
  config.browserAllowExternal = browserExternal
  // Only the tools asked for: --browser alone offers just the browser.
  config.subagentsEnabled = enableSubagents
}
guard let spec = config.agent(agentID) ?? AgentSpec.defaults.first(where: { $0.id == agentID })
else {
  print("unknown agent \(agentID); known: \(config.agents.map(\.id).joined(separator: ", "))")
  exit(2)
}

func short(_ s: String, _ n: Int = 100) -> String {
  let one = s.replacingOccurrences(of: "\n", with: "⏎")
  return one.count > n ? String(one.prefix(n)) + "…" : one
}

func describe(_ u: JSON) -> String {
  let kind = u["sessionUpdate"]?.string ?? "?"
  switch kind {
  case "agent_message_chunk", "agent_thought_chunk", "user_message_chunk":
    return "\(kind): \(short(TranscriptReducer.text(of: u["content"])))"
  case "tool_call", "tool_call_update":
    var parts = [kind, u["toolCallId"]?.string ?? ""]
    if let s = u["status"]?.string { parts.append("[\(s)]") }
    if let k = u["kind"]?.string { parts.append(k) }
    if let t = u["title"]?.string { parts.append(short(t, 60)) }
    if let d = u["_meta"]?["terminal_output_delta"]?["data"]?.string {
      parts.append("out: \(short(d, 60))")
    }
    return parts.joined(separator: " ")
  case "available_commands_update":
    return "\(kind): \(u["availableCommands"]?.array?.count ?? 0) commands"
  case "config_option_update":
    return "\(kind): \(u["configOptions"]?.array?.count ?? 0) options"
  case "usage_update":
    var s = "\(kind): \(u["used"]?.int ?? 0)/\(u["size"]?.int ?? 0)"
    if u["_meta"]?["_claude/rateLimit"] != nil { s += " +rateLimit" }
    return s
  default:
    return "\(kind): \(short(u.compact, 120))"
  }
}

func shortID(_ thread: ThreadInfo) -> String { String(thread.id.uuidString.lowercased().prefix(8)) }

func dump(_ items: [ChatItem]) {
  print("\n=== transcript (\(items.count) items) ===")
  for it in items {
    switch it.kind {
    case .tool:
      let t = it.tool!
      print("[tool] \(t.title) (\(t.kind ?? "-"), \(t.status))")
      for c in t.content {
        switch c {
        case .text(let s): print("    text: \(short(s))")
        case .diff(let p, let o, let n):
          print("    diff: \(p) old=\(o.map { "\($0.count)b" } ?? "nil") new=\(short(n, 60))")
        case .terminal(let id): print("    terminal: \(id)")
        }
      }
      if let o = t.rawOutput { print("    output: \(short(o))") }
    case .plan:
      print("[plan] " + (it.plan ?? []).map { "\($0.status): \($0.content)" }.joined(separator: "; "))
    default:
      print("[\(it.kind.rawValue)] \(it.text)")
    }
  }
}

@MainActor
final class SmokeSubagentHost: SubagentHost {
  var config: WalrusConfig
  var threads: [ThreadInfo] = []
  var sessions: [UUID: ThreadSession] = [:]
  let coordinator: SubagentCoordinator

  init(config: WalrusConfig, coordinator: SubagentCoordinator) {
    self.config = config
    self.coordinator = coordinator
    coordinator.host = self
  }

  func threadInfo(for id: UUID) -> ThreadInfo? { threads.first { $0.id == id } }
  func childThreads(of parentID: UUID) -> [ThreadInfo] {
    threads.filter { $0.parentThreadID == parentID }.sorted { $0.created < $1.created }
  }
  func allThreads() -> [ThreadInfo] { threads }
  func projectPaths() -> [String] { [] }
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
      parentThreadID: parent.id, subagentDepth: (parent.subagentDepth ?? 0) + 1, subagentRole: role)
    t.model = model
    t.mode = mode
    t.settings = settings
    threads.append(t)
    print("  [subagent spawned] \(agent) id=\(shortID(t)) role=\(role ?? title)")
    return t
  }
  func sessionForSubagent(_ thread: ThreadInfo) -> ThreadSession {
    if let s = sessions[thread.id] { return s }
    let sSpec = config.agent(thread.agent) ?? AgentSpec.defaults.first { $0.id == thread.agent }!
    let s = ThreadSession(thread: thread, spec: sSpec)
    s.mcpServersProvider = { [weak self] in
      guard let self else { return [] }
      return self.coordinator.mcpServers(for: self.threadInfo(for: thread.id) ?? thread)
    }
    s.preferAutoMode = true
    s.autoApprovePermissions = true
    s.onOptionsChange = { [weak self] s in self?.coordinator.noteOptions(from: s) }
    s.onTurnEnd = { [weak self] info, reason in
      print("  [subagent finished] \(info.agent) id=\(shortID(info)) reason=\(reason ?? "-")")
      self?.coordinator.noteTurnFinished(info.id, stopReason: reason)
    }
    s.onError = { [weak self] info, msg in
      print("  [subagent error] \(info.agent) id=\(shortID(info)) err=\(msg)")
      self?.coordinator.noteTurnError(info.id, message: msg)
    }
    s.onNeedsInput = { [weak self] info in self?.coordinator.noteNeedsInput(info.id) }
    sessions[thread.id] = s
    return s
  }
  func existingSession(_ id: UUID) -> ThreadSession? { sessions[id] }
  func shutdownAll() {
    for s in sessions.values { s.terminateNow(grace: 0.5) }
    coordinator.bridge.stop()
  }
}

/// Print what `spec` offers, from a throwaway catalog, and exit.
@MainActor func printOptions(of spec: AgentSpec) async {
  guard let iso = try? IsolatedBridgeDir(prefix: "walrus-smoke") else { fail("no temporary directory") }
  let coordinator = SubagentCoordinator(
    bridge: SubagentBridgeServer(socketPath: iso.socketPath, secretKey: SubagentBridgeServer.randomKey()),
    catalogURL: iso.stagingDir.appendingPathComponent("catalog.json"), stagingBaseDir: iso.stagingDir)
  await coordinator.lookUpOptions(for: spec)
  coordinator.flushCatalog()
  let offer = coordinator.offer(for: spec)
  iso.cleanup()
  guard offer.knowsSettings else { fail("\(spec.name) didn't say what it offers") }
  print("\(spec.name): \(offer.models.count) models, starts on \(offer.startModel ?? "-")")
  print("  effort: \(offer.efforts(for: offer.startModel).joined(separator: ", "))")
  for s in offer.settings(for: String?.none) {
    print("  \(s.name) [\(s.id)] = \(s.current ?? "-") of \(s.choices.map(\.id).joined(separator: ", "))")
  }
  for m in offer.models {
    print("  \(m.id): \(offer.settingsByModel[m.id].map { $0.map(\.id).joined(separator: ", ") } ?? "not seen")")
  }
  exit(0)
}

if optionsMode {
  Task { @MainActor in await printOptions(of: spec) }
  RunLoop.main.run()
}

MainActor.assumeIsolated {
  // Like the app, a ramble planner runs outside the project (`--cwd` is the project).
  let isHelper = rambleMode || statusMode
  let helperDir = FileManager.default.temporaryDirectory
    .appendingPathComponent(statusMode ? "walrus-status-smoke" : "walrus-ramble-smoke")
  if isHelper { try? FileManager.default.createDirectory(at: helperDir, withIntermediateDirectories: true) }
  var thread = ThreadInfo(projectID: UUID(), agent: spec.id, cwd: isHelper ? helperDir.path : cwd)
  thread.isRamblePlanner = rambleMode ? true : nil
  thread.isStatusAgent = statusMode ? true : nil
  thread.settings = effort.map { ["effort": $0] }
  thread.acpSessionID = resume
  thread.model = model
  thread.mode = mode
  let session = ThreadSession(thread: thread, spec: spec)
  var smokeHost: SmokeSubagentHost?
  if enableSubagents || enableBrowser {
    let iso: IsolatedBridgeDir
    do {
      iso = try IsolatedBridgeDir(prefix: "walrus-smoke")
    } catch {
      print("!!! failed to create temporary bridge directory: \(error)")
      exit(1)
    }
    let bridge = SubagentBridgeServer(
      socketPath: iso.socketPath, secretKey: SubagentBridgeServer.randomKey())
    smokeBridgeToStop = bridge
    smokeTempDirToRemove = iso
    atexit {
      smokeBridgeToStop?.stop()
      smokeTempDirToRemove?.cleanup()
    }
    let coord = SubagentCoordinator(
      bridge: bridge, catalogURL: nil, stagingBaseDir: iso.stagingDir)
    if enableBrowser { coord.browser = SmokeBrowser() }
    let host = SmokeSubagentHost(config: config, coordinator: coord)
    host.threads.append(thread)
    host.sessions[thread.id] = session
    do {
      try coord.bridge.start()
      session.mcpServersProvider = { coord.mcpServers(for: thread) }
      session.onOptionsChange = { coord.noteOptions(from: $0) }
      session.autoApproveWalrusTools = true
      smokeHost = host
    } catch {
      print("!!! failed to start the walrus MCP bridge: \(error)")
      bridge.stop()
      iso.cleanup()
      smokeBridgeToStop = nil
      smokeTempDirToRemove = nil
      exit(1)
    }
  }
  if trace {
    session.onTrace = { fromAgent, line in
      FileHandle.standardError.write(Data("\(fromAgent ? "<-" : "->") \(short(line, 400))\n".utf8))
    }
  }
  session.onUpdate = { u in print("· " + describe(u)) }
  session.onThreadChange = { t in
    print("~ thread: title=\(t.title.debugDescription) session=\(t.acpSessionID ?? "-") model=\(t.model ?? "-") mode=\(t.mode ?? "-")")
  }
  session.onNeedsInput = { _ in
    guard let p = session.permission else { return }
    // A ramble planner may read (the project is outside its folder) and nothing else, like the app.
    let allowThis = isHelper ? ["read", "search"].contains(p.tool?.kind ?? "") : allow
    let pick =
      p.options.first { $0.kind == (allowThis ? "allow_once" : "reject_once") }
      ?? p.options.first { $0.kind.hasPrefix(allowThis ? "allow" : "reject") }
    print("? permission: \(p.tool?.title ?? "?") options=\(p.options.map { "\($0.id)(\($0.kind))" }) -> \(pick?.id ?? "none")")
    DispatchQueue.main.async {
      // Answer exactly the prompt we looked at (a later one may be visible by now).
      if let pick { session.respond(promptID: p.id, optionID: pick.id) } else { session.cancel() }
    }
  }
  @MainActor func finish(_ code: Int32) -> Never {
    smokeHost?.shutdownAll()
    session.shutdown()
    smokeBridgeToStop?.stop()
    smokeTempDirToRemove?.cleanup()
    smokeBridgeToStop = nil
    smokeTempDirToRemove = nil
    exit(code)
  }
  session.onTurnEnd = { _, reason in
    print("\n--- turn ended: \(reason ?? "-")")
    print("modes: \(session.modes.map(\.id)) current=\(session.currentMode ?? "-")")
    print("models: \(session.models.count) current=\(session.currentModel ?? "-")")
    print("settings: \(session.settings.map { "\($0.id)=\($0.current ?? "-")" })")
    print("commands: \(session.commands.count)  context: \(session.contextUsed ?? 0)/\(session.contextSize ?? 0)")
    if let live = UsageHub.shared.live[spec.id] {
      print("usage: \(live.gauges.map { "\($0.label) \(Int($0.percent))%" })")
    }
    dump(session.items)
    if rambleMode { printPlan(session.items) }
    if statusMode { printReport(session.items) }
    print("session id: \(session.thread.acpSessionID ?? "-")  agent: \(session.agentVersion ?? "-")")
    finish(reason == "end_turn" ? 0 : 3)
  }
  session.onError = { _, msg in
    print("\n!!! error: \(msg)")
    dump(session.items)
    finish(1)
  }
  DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
    print("\n!!! timeout after \(Int(timeout))s (status \(session.status))")
    dump(session.items)
    finish(4)
  }
  if let cancelAfter {
    DispatchQueue.main.asyncAfter(deadline: .now() + cancelAfter) {
      print("! cancelling (status \(session.status))")
      session.cancel()
    }
  }
  var prompt = prompt
  if rambleMode {
    session.preferReadOnlyMode = true
    session.extraReadRoots = [cwd]
    session.autoApproveWalrusTools = false  // like the app: never approve planner tools by title
    let brief = RambleProjectBrief(
      name: (cwd as NSString).lastPathComponent, path: cwd, files: FileIndex.list(cwd: cwd),
      instructionFiles: ["AGENTS.md", "CLAUDE.md"].filter {
        FileManager.default.fileExists(atPath: (cwd as NSString).appendingPathComponent($0))
      })
    prompt = RamblePlanner.initialMessage(
      ramble: prompt, project: brief,
      agents: config.agents.filter(\.enabled).map { AgentOffer(id: $0.id, name: $0.name) },
      defaultAgent: config.defaultAgent)
  }
  if statusMode {
    session.preferReadOnlyMode = true
    session.extraReadRoots = [cwd]
    session.autoApproveWalrusTools = false
    let digest: StatusDigest.Result
    // The built-in demo is a made-up "demo-app"; anything else is named after the --cwd folder.
    let projectName = prompt == "demo" ? "demo-app" : (cwd as NSString).lastPathComponent
    if prompt == "demo" {
      digest = StatusDigest.build(projectName: projectName, projectPath: cwd, inputs: StatusDemo.inputs())
    } else {
      let text = (try? String(contentsOfFile: prompt, encoding: .utf8)) ?? prompt
      digest = StatusDigest.Result(text: text, refs: [:], threadCount: 0, latestActivity: nil)
    }
    currentStatusRefs = digest.refs
    print("--- digest (\(digest.text.count) chars) ---\n\(digest.text)\n---")
    prompt = StatusPrompt.message(projectName: projectName, digest: digest.text)
  }
  print("> \(spec.id) in \(cwd): \(statusMode ? "(status prompt, \(prompt.count) chars)" : prompt)")
  let attachments = attachPaths.map { p -> Attachment in
    let abs = p.hasPrefix("/") ? p : FileManager.default.currentDirectoryPath + "/" + p
    return PromptBuilder.attachment(path: abs, name: (abs as NSString).lastPathComponent)
  }
  session.send(prompt, attachments: attachments)
}
// WebKit needs the main run loop (dispatchMain alone doesn't service it).
while true { _ = RunLoop.main.run(mode: .default, before: .distantFuture) }

/// The headless page host for `--browser`, logging each call and its reply.
@MainActor
final class SmokeBrowser: BrowserDriver {
  let pages = BrowserManager()

  func perform(_ request: BrowserRequest) async -> BrowserReply {
    print("  [browser] \(request.command.activity)")
    let reply = await pages.perform(request)
    let image = reply.image.map { " +png \($0.count) bytes" } ?? ""
    print("  [browser] \(reply.isError ? "error" : "ok")\(image): \(short(reply.text, 300))")
    return reply
  }
}
/// The assistant text after the last user message: the reply the plan or report is parsed from.
func lastReply(_ items: [ChatItem]) -> String {
  let start = (items.lastIndex { $0.kind == .user } ?? -1) + 1
  return items[start...].filter { $0.kind == .assistant }.map(\.text).joined(separator: "\n\n")
}

/// The plan parsed from the last reply (`--ramble`).
func printPlan(_ items: [ChatItem]) {
  guard let plan = RamblePlanner.parse(lastReply(items)) else {
    print("\n!!! no parseable walrus-plan block in the reply")
    return
  }
  print("\n=== plan: \(plan.title ?? "-")\n\(plan.summary ?? "")")
  for t in plan.tasks {
    print("\n[\(t.key)] \(t.title)  agent=\(t.agent) model=\(t.model ?? "-") effort=\(t.effort ?? "-") phase=\(t.phase ?? "-")")
    print("  why: \(t.rationale ?? "-")")
    print(t.prompt.split(separator: "\n").map { "  | " + $0 }.joined(separator: "\n"))
  }
}
func printReport(_ items: [ChatItem]) {
  let report = StatusParser.parse(lastReply(items), refs: currentStatusRefs, threadCount: currentStatusRefs.count)
  if let text = report.fallbackText { print("\n!!! no parseable walrus-status block; fallback text:\n\(text)") }
  print("\n=== status: \(report.summary ?? "-")")
  for item in report.items {
    let thread = item.threadTitle ?? "(no thread)"
    print("\n[\(item.category.rawValue)] \(item.title)  — \(thread)")
    if let d = item.detail { print("    \(d)") }
  }
}
