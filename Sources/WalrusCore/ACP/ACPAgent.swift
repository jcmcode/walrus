import Foundation

/// What `session/new` / `session/load` hand back: the advertised modes, models
/// and config options. Shapes differ per agent, so keep them as JSON.
public struct ACPSessionSetup: Sendable {
  public var sessionID: String
  public var modes: JSON?
  public var models: JSON?
  public var configOptions: JSON?
  /// The agent, on a device, was found in the middle of a turn started by an earlier Walrus.
  /// Its output so far follows as ordinary updates (`RemoteRelay`).
  public struct RunningTurn: Sendable {
    /// The prompt's `ChatItem.id`.
    public var item: String?
    /// Those of messages steered into it since.
    public var steers: [String]
    public var started: Date?
  }
  public var runningTurn: RunningTurn?

  public init(sessionID: String, result: JSON) {
    self.sessionID = result["sessionId"]?.string ?? sessionID
    modes = result["modes"]
    models = result["models"]
    configOptions = result["configOptions"]
    runningTurn = result["_meta"]?["walrus"]?["turn"].map {
      RunningTurn(item: $0["item"]?.string, steers: $0["steers"]?.array?.compactMap(\.string) ?? [], started: $0["started"]?.double.map { Date(timeIntervalSince1970: $0 / 1000) })
    }
  }
}

/// The reply to `_session/steering`.
public enum SteerOutcome: Sendable, Equatable {
  /// It joined the running turn, whose `session/prompt` reply now also covers it.
  case injected
  /// No turn was running: the prompt is still the client's to send as a `session/prompt`.
  case promptRequired
  /// Anything else (`failed`, or an agent that started a detached turn): not known to be
  /// in the running turn.
  case other(String)

  init(_ result: JSON) {
    switch result["outcome"]?.string {
    case "injected": self = .injected
    case "promptRequired": self = .promptRequired
    case let o: self = .other(o ?? "")
    }
  }
}

public struct ACPPromptResult: Sendable {
  public var stopReason: String
  public var usage: JSON?

  public init(_ result: JSON) {
    stopReason = result["stopReason"]?.string ?? "end_turn"
    usage = result["usage"]
  }
}

/// An ACP client talking to one agent process. Lives on the main actor (it is
/// driven by UI state); the process I/O itself runs on background queues.
@MainActor
public final class ACPAgent {
  public let spec: AgentSpec
  public let cwd: String
  public let route: SessionRoute
  /// Names the conversation on its device (`RemoteCommand.launch`).
  var slot = UUID().uuidString
  /// The connection to the device dropped (true) or is back (false). The agent runs on.
  var onOffline: ((Bool) -> Void)?
  /// A turn found running at connect (`ACPSessionSetup.runningTurn`) ended.
  /// The device has the prompt or steer whose bubble this is.
  var onReceived: ((String) -> Void)?
  /// A prompt asked back with `withdraw` never left this Mac.
  var onWithdrawn: ((String) -> Void)?
  var onAdoptedTurnEnd: ((Result<ACPPromptResult, Error>) -> Void)?
  /// The device is installing the agent's adapter (true), or is done and answered (false).
  var onInstalling: ((Bool) -> Void)?
  /// `initialize` is unanswered. stderr can lag behind the answer, so a mark after it is old.
  private var launching = false
  public private(set) var agentInfo: JSON?
  public private(set) var capabilities: JSON?
  /// The agent takes `_session/steering`: a follow-up injected into the running turn
  /// instead of waiting for it to end. Claude's and Codex's ACP adapters advertise it in
  /// `initialize`'s top-level `_meta.steering.supported`.
  public private(set) var supportsSteering = false

  /// `session/update` notifications: (sessionId, update).
  public var onUpdate: ((String, JSON) -> Void)?
  /// `session/request_permission`: answer with `respondPermission`.
  public var onPermission: ((RPCID, JSON) -> Void)?
  /// The process went away (status, last stderr lines).
  public var onExit: ((Int32, [String]) -> Void)?
  /// Raw wire trace, for debugging (`true` = from agent).
  public var onTrace: ((Bool, String) -> Void)? {
    didSet { connection?.onTrace = onTrace }
  }
  /// MCP servers forwarded to the agent in `session/new` and `session/load`.
  public var mcpServers: [JSON] = []

  private var connection: RPCConnection?
  /// `_meta` for `session/new` and `session/load` (`claudeStdinDelivery`), set at launch.
  private var sessionMeta: JSON?
  private let launchQueue = DispatchQueue(label: "walrus.agent-launch")
  private var stopped = false

  /// False for read-only sessions: `writeTextFile` is neither advertised nor served.
  public var allowWrites = true
  /// Extra trees `fs/read_text_file` may read besides `cwd`.
  public var extraReadRoots: [String] = []

  public init(spec: AgentSpec, cwd: String, route: SessionRoute = .local) {
    self.spec = spec
    self.cwd = cwd
    self.route = route
  }

  /// The device this agent runs on, or nil here.
  private var device: RemoteDevice? {
    if case .remote(let device, _) = route { return device }
    return nil
  }
  /// The session's folder as the agent knows it.
  private var sessionCwd: String {
    if case .remote(_, let path) = route { return path }
    return cwd
  }

  public var supportsLoad: Bool {
    capabilities?["loadSession"]?.bool == true || capabilities?["load_session"]?.bool == true
  }

  /// Whether the agent can copy a session, history included, into a new one.
  public var supportsFork: Bool {
    guard let fork = capabilities?["sessionCapabilities"]?["fork"] else { return false }
    return !fork.isNull && fork.bool != false
  }

  public var stderrTail: [String] { connection?.stderrTail ?? [] }
  public var isRunning: Bool { connection?.isRunning ?? false }

  public enum LaunchError: Error, CustomStringConvertible {
    case noCommand
    case notFound(String)

    public var description: String {
      switch self {
      case .noCommand: return "No command configured for this agent."
      case .notFound(let c): return "Agent command not found: \(c)"
      }
    }
  }

  /// Resolve the launch command (`$ADAPTERS`, `~`, PATH lookup).
  nonisolated public static func resolve(_ spec: AgentSpec) -> (exe: String, args: [String])? {
    guard let first = spec.command.first else { return nil }
    guard let exe = Shell.which(Paths.expand(first), path: spec.env["PATH"].map(Paths.expand)) else { return nil }
    return (exe, spec.command.dropFirst().map { Paths.expand($0) })
  }

  /// The managed adapters otherwise use their npm-bundled CLI, whose catalog lags behind the
  /// installed CLI: it omits models (Claude's picker missed Opus 5.6 and Sonnet 5.6 with
  /// claude-agent-acp 0.113's bundled Claude Code 2.1.331) or their reasoning efforts. Each
  /// adapter reads its CLI from an env var; a value the user set in the spec or environment
  /// wins (an empty `CLAUDE_CODE_EXECUTABLE` keeps Claude's bundled CLI).
  nonisolated static let installedCLIOverrides: [(agent: String, variable: String, cli: String)] = [
    ("codex", "CODEX_PATH", "codex"),
    ("claude", "CLAUDE_CODE_EXECUTABLE", "claude"),
  ]

  /// The adapter's environment, and whether Walrus pointed Claude's adapter at the installed
  /// CLI, whose sessions then ask for `claudeStdinDelivery`. The CLI is looked up on the
  /// spec's PATH, then the base PATH, as `AgentSpec.isInstalled` does, and must pass
  /// `accepts` (`InstalledCLI.accepts`: no Claude CLI older than the bundled one).
  nonisolated package static func launchSetup(
    for spec: AgentSpec, executable: String, base: [String: String] = Shell.environment,
    accepts: (_ agent: String, _ cli: String, _ adapter: String, _ path: String?) -> Bool = InstalledCLI.accepts
  ) -> (env: [String: String], installedClaude: Bool) {
    var env = base
    for (key, value) in spec.env { env[key] = Paths.expand(value) }
    var installedClaude = false
    for o in installedCLIOverrides where env[o.variable] == nil {
      guard executable == Paths.expand(AgentSpec.defaults.first { $0.id == o.agent }?.command.first ?? ""),
        let cli = Shell.which(o.cli, path: env["PATH"] ?? "") ?? Shell.which(o.cli, path: base["PATH"] ?? ""),
        accepts(o.agent, cli, executable, env["PATH"])
      else { continue }
      env[o.variable] = cli
      if o.agent == "claude" { installedClaude = true }
    }
    return (env, installedClaude)
  }

  /// `launchSetup`'s environment alone.
  nonisolated package static func launchEnvironment(
    for spec: AgentSpec, executable: String, base: [String: String] = Shell.environment,
    accepts: (_ agent: String, _ cli: String, _ adapter: String, _ path: String?) -> Bool = InstalledCLI.accepts
  ) -> [String: String] {
    launchSetup(for: spec, executable: executable, base: base, accepts: accepts).env
  }

  /// With `CLAUDE_CODE_EXECUTABLE` set, claude-agent-acp can't know the CLI's version and
  /// passes MCP servers and settings in `--mcp-config` / `--settings`, putting the walrus
  /// MCP's bridge token (`WALRUS_BRIDGE_TOKEN`) on the CLI's command line, where any process
  /// can list it. Walrus only picks a CLI at least as new as the bundled one, which reads
  /// them over stdin, so it asks for that; a client's options override the adapter's choice.
  nonisolated static let claudeStdinDelivery: JSON = [
    "claudeCode": ["options": ["mcpServersDelivery": "initialize", "settingsDelivery": "initialize"]]
  ]

  /// What Walrus says it can do. Cursor folds a model's settings into its id
  /// (`grok-4.7[effort=high,fast=true]`) unless the client asks for them apart; asked, it
  /// advertises Fast, Context, Thinking and effort like any other agent's settings.
  nonisolated package static func clientCapabilities(for spec: AgentSpec, allowWrites: Bool, servesFiles: Bool = true) -> JSON {
    var caps: [String: JSON] = [
      "fs": ["readTextFile": .bool(servesFiles), "writeTextFile": .bool(servesFiles && allowWrites)],
      "terminal": false,
    ]
    if isCursor(spec) {
      caps["_meta"] = ["parameterizedModelPicker": true]
    }
    return .object(caps)
  }

  nonisolated static func isCursor(_ spec: AgentSpec) -> Bool {
    spec.command.contains { ($0 as NSString).lastPathComponent == "cursor-agent" }
  }

  /// Cursor refuses `session/new` in a folder it doesn't trust ("Workspace Trust Required"),
  /// and every new worktree is such a folder. Its own prompt can't be answered over ACP, so
  /// starting Cursor somewhere counts as trusting it. Cursor remembers the folder for good.
  /// `arguments` are the spec's, without the executable. Only for a real launch in the
  /// thread's folder: `resolve` also serves checks that run elsewhere.
  nonisolated package static func trustingWorkspace(_ spec: AgentSpec, arguments: [String]) -> [String] {
    guard let cli = spec.command.firstIndex(where: { ($0 as NSString).lastPathComponent == "cursor-agent" }),
      cli <= arguments.count, !trustsWorkspace(arguments[cli...])
    else { return arguments }
    var out = arguments
    // `arguments` starts one past the executable, so this is right after `cursor-agent`,
    // also when it runs through a wrapper such as `env`.
    out.insert("--trust", at: cli)
    return out
  }

  /// The same for Terminal UI's command line, whose executable is its first word.
  nonisolated package static func trustingWorkspace(tuiCommand: String) -> String {
    let words = CommandLine.split(tuiCommand)
    guard let exe = words.first, (exe as NSString).lastPathComponent == "cursor-agent",
      !trustsWorkspace(words.dropFirst())
    else { return tuiCommand }
    let end = CommandLine.firstWordEnd(tuiCommand)
    return tuiCommand[..<end] + " --trust" + tuiCommand[end...]
  }

  /// Whether Cursor's own arguments already make it trust the folder. Words after `--` are
  /// the prompt, and a wrapper's options come before `cursor-agent`, so neither counts.
  private nonisolated static func trustsWorkspace(_ arguments: ArraySlice<String>) -> Bool {
    arguments.prefix { $0 != "--" }.contains { ["--trust", "--yolo", "--force", "-f"].contains($0) }
  }

  /// What each of Cursor's models has, by model id, without selecting any (Cursor saves a
  /// selected model as the user's default). Its own extension: nil when it isn't there.
  func cursorModelSettings() async -> [String: [SessionSetting]]? {
    guard Self.isCursor(spec), let r = try? await call("cursor/list_available_models", [:]),
      let models = r["models"]?.array
    else { return nil }
    var out: [String: [SessionSetting]] = [:]
    for m in models {
      guard let id = m["value"]?.string, let list = m["configOptions"], list.array != nil else { continue }
      out[id] = SessionOptions(modes: nil, models: nil, configOptions: list).settings
    }
    return out
  }

  /// Spawn the process and run `initialize`.
  public func start() async throws {
    stopped = false
    let (c, installed) = try await Task.detached(priority: .userInitiated) { [spec, cwd, route, slot, link = device == nil ? nil : RemoteLink.helper()] in
      switch route {
      case .local: break
      case .unavailable(let reason): throw RemoteError(message: reason)
      case .remote(let device, let path):
        if let refused = RemoteConnection.refused { throw RemoteError(message: refused) }
        let script = try RemoteCommand.launch(spec, path: path, device: device.displayName, slot: slot)
        guard let link else {
          throw RemoteError(message: "Walrus’s helper program is missing. Reinstall Walrus.")
        }
        let env = try RemoteLink.environment(.init(executable: RemoteCommand.executable(),
          arguments: RemoteCommand.arguments(device, script: script), device: device.displayName, agent: spec.id,
          offSwitch: RemoteLink.offSwitch(beside: cwd)))
        return (RPCConnection(executable: link, arguments: [RemoteLink.argument], environment: env, cwd: nil), false)
      }
      try AdapterInstaller.validateNodeRuntime(for: spec)
      guard let first = spec.command.first else { throw LaunchError.noCommand }
      guard let (exe, args) = Self.resolve(spec) else { throw LaunchError.notFound(Paths.expand(first)) }
      var (env, installedClaude) = Self.launchSetup(for: spec, executable: exe)
      // Whatever the agent `open`s from its commands stays in the background.
      AgentShims.apply(to: &env)
      let arguments = Self.trustingWorkspace(spec, arguments: args)
      return (RPCConnection(executable: exe, arguments: arguments, environment: env, cwd: cwd), installedClaude)
    }.value
    sessionMeta = installed ? Self.claudeStdinDelivery : nil
    guard !stopped, !Task.isCancelled else { throw CancellationError() }
    c.onTrace = onTrace
    c.onNotification = { [weak self] method, params in
      MainActor.assumeIsolated { self?.handleNotification(method, params) }
    }
    c.onRequest = { [weak self] id, method, params in
      MainActor.assumeIsolated { self?.handleRequest(id, method, params) }
    }
    c.onExit = { [weak self] status, tail in
      MainActor.assumeIsolated { self?.onExit?(status, tail) }
    }
    if device != nil {
      c.waitsForStderr = true
      c.onStderrLine = { [weak self] line in
        MainActor.assumeIsolated {
          guard let self else { return }
          switch line {
          case RemoteCommand.installingMark: if self.launching { self.onInstalling?(true) }
          case RemoteLink.offlineMark: self.onOffline?(true)
          case RemoteLink.onlineMark: self.onOffline?(false)
          case let l where l.hasPrefix(RemoteLink.withdrawnMark):
            self.onWithdrawn?(String(l.dropFirst(RemoteLink.withdrawnMark.count)))
          default: break
          }
        }
      }
    }
    connection = c
    launching = true
    try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
      launchQueue.async { result.resume(with: Result { try c.start() }) }
    }
    guard !stopped, !Task.isCancelled else { throw CancellationError() }
    // A device's agent uses its own files: offering this Mac's would let it read and write here.
    let servesFiles = device == nil
    let result: JSON
    defer {
      launching = false
      if device != nil { onInstalling?(false) }
    }
    do { result = try await c.request(
      "initialize",
      [
        "protocolVersion": 1,
        "clientCapabilities": Self.clientCapabilities(for: spec, allowWrites: allowWrites, servesFiles: servesFiles),
        "clientInfo": ["name": "walrus", "title": "Walrus", "version": "0.1.0"],
      ]) } catch RPCConnection.Failure.exited(let status, let stderr) where device != nil {
      throw RemoteError.explain(status: status, stderr: stderr, device: device!)
    } catch RPCConnection.Failure.notRunning where device != nil && !stopped {
      // Its input closed a moment before it was seen to exit.
      throw RemoteError.explain(status: 255, stderr: c.stderrTail, device: device!)
    }
    agentInfo = result["agentInfo"]
    capabilities = result["agentCapabilities"]
    supportsSteering = result["_meta"]?["steering"]?["supported"]?.bool == true
  }

  /// An agent on a device outlives its connection, so stopping it has to be said. Without
  /// this, ending the process only disconnects, which is what quitting Walrus means to do.
  private func lastWord(deferred: Bool = true) -> String? {
    device == nil ? nil : deferred ? RemoteLink.end : RemoteLink.endOrLeave
  }

  /// Stop the process without blocking (SIGTERM, SIGKILL after a grace period).
  /// `deferred`: an agent on a device that can't be reached now is ended when it can be.
  public func stop(deferred: Bool = true) {
    stopped = true
    let last = lastWord(deferred: deferred)
    if let c = connection { launchQueue.async { c.terminate(saying: last) } }
  }

  /// Stop the process synchronously: SIGTERM, wait up to `grace`, SIGKILL.
  /// For app termination, where nothing async will run afterwards. An agent on a device keeps
  /// working.
  public func terminateNow(grace: TimeInterval = 1.5) {
    stopped = true
    if let c = connection { launchQueue.sync { c.terminateNow(grace: grace) } }
  }

  /// The same, awaited instead of blocking: returns once the process has exited (or was
  /// killed after `grace`).
  ///
  /// False when an agent on a device may still be running: nothing there confirmed its end.
  @discardableResult
  public func terminate(grace: TimeInterval = 1.5) async -> Bool {
    stopped = true
    let last = lastWord(), remote = device != nil
    guard let c = connection else { return true }
    return await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
      launchQueue.async {
        let status = c.terminateNow(grace: remote ? max(grace, 3) : grace, saying: last)
        done.resume(returning: !remote || (status != nil && status != RemoteLink.unconfirmed))
      }
    }
  }

  public var pid: Int32? { connection?.pid }

  // MARK: Session methods

  public func newSession() async throws -> ACPSessionSetup {
    let r = try await call("session/new", sessionParams(["cwd": .string(sessionCwd), "mcpServers": .array(mcpServers)]))
    guard r["sessionId"]?.string != nil else {
      throw RPCError(code: RPCError.internalError, message: "session/new returned no sessionId")
    }
    return ACPSessionSetup(sessionID: "", result: r)
  }

  public func loadSession(_ id: String) async throws -> ACPSessionSetup {
    let r = try await call(
      "session/load",
      sessionParams(["sessionId": .string(id), "cwd": .string(sessionCwd), "mcpServers": .array(mcpServers)]))
    return ACPSessionSetup(sessionID: id, result: r)
  }

  /// Copy a session into a new one with the same history. It only reads the original, so it
  /// works while another client has that open.
  public func forkSession(_ id: String) async throws -> ACPSessionSetup {
    let r = try await call(
      "session/fork",
      sessionParams(["sessionId": .string(id), "cwd": .string(sessionCwd), "mcpServers": .array(mcpServers)]))
    guard let copy = r["sessionId"]?.string, copy != id else {
      throw RPCError(code: RPCError.internalError, message: "session/fork returned no new sessionId")
    }
    return ACPSessionSetup(sessionID: copy, result: r)
  }

  /// Codex lets one process at a time write to a session. The refusal means the session is
  /// intact but open somewhere else, unlike one that is gone.
  nonisolated static func isSessionInUse(_ error: Error) -> Bool {
    guard let e = error as? RPCError else { return false }
    return e.data?["reason"]?.string == "thread_active_writer"
      || e.description.contains("already has an active writer")
  }

  private func sessionParams(_ params: [String: JSON]) -> JSON {
    var params = params
    if let sessionMeta { params["_meta"] = sessionMeta }
    return .object(params)
  }

  /// Asks the device for the running turn's output so far, and everything after it.
  /// Takes a prompt back from a link that has no connection to send it on. Answered with
  /// `onWithdrawn` if it could be; the device may have it otherwise.
  func withdraw(_ item: String) {
    connection?.sendControl(#"{"walrus":"withdraw","item":"# + JSON.string(item).compact + "}")
  }

  func resumeRunningTurn() { connection?.notify("_walrus/ready", [:]) }

  /// Encodes `session/prompt` requests off the main thread for `send(_:)`. Nil when no
  /// agent process is connected.
  public var promptEncoder: PromptEncoder? {
    connection.map { PromptEncoder(connection: $0, namesItems: device != nil) }
  }

  public struct PromptEncoder: Sendable {
    fileprivate let connection: RPCConnection
    fileprivate let namesItems: Bool
    /// `item` is the prompt's bubble. A device's relay keeps it for whoever finds the turn
    /// running, and doesn't pass it on; agents here never see it.
    public func encode(_ sessionID: String, blocks: [JSON], item: String? = nil) -> RPCConnection.PreparedRequest {
      var params: [String: JSON] = ["sessionId": .string(sessionID), "prompt": .array(blocks)]
      if namesItems, let item { params["_meta"] = ["walrus": ["item": .string(item)]] }
      return connection.prepare("session/prompt", .object(params))
    }

    /// `_session/steering` for the turn in flight. `promptRequired` makes an agent with no
    /// running turn hand the prompt back (`SteerOutcome.promptRequired`) instead of
    /// starting a turn of its own that no `session/prompt` reply would ever end.
    public func encodeSteer(_ sessionID: String, blocks: [JSON], item: String? = nil) -> RPCConnection.PreparedRequest {
      var meta: [String: JSON] = ["steering": ["idleBehavior": "promptRequired"]]
      if namesItems, let item { meta["walrus"] = ["item": .string(item)] }
      return connection.prepare(
        "_session/steering",
        ["sessionId": .string(sessionID), "prompt": .array(blocks), "_meta": .object(meta)])
    }
  }

  /// Write a prompt encoded by `promptEncoder`. Its place on the wire is taken before this
  /// returns, so a `cancel` issued after it always follows the prompt; `reply` waits for
  /// the turn's end.
  public func send(_ prompt: RPCConnection.PreparedRequest) -> SentPrompt {
    let sent = SentPrompt()
    if let c = connection {
      sent.accepted = c.send(prompt) { sent.resolve($0) }
    } else {
      sent.resolve(.failure(RPCConnection.Failure.notRunning))
    }
    return sent
  }

  /// A prompt on its way: `reply()` waits for the agent's answer.
  public final class SentPrompt: @unchecked Sendable {
    /// Whether the prompt is on the writer. False: it was refused before anything was
    /// written (the connection had closed), and `reply()` fails with the reason.
    public fileprivate(set) var accepted = false
    private let lock = NSLock()
    private var result: Result<JSON, Error>?
    private var waiter: CheckedContinuation<JSON, Error>?

    fileprivate func resolve(_ r: Result<JSON, Error>) {
      let w: CheckedContinuation<JSON, Error>? = lock.withLock {
        guard result == nil else { return nil }
        result = r
        defer { waiter = nil }
        return waiter
      }
      w?.resume(with: r)
    }

    public func reply() async throws -> ACPPromptResult { ACPPromptResult(try await result()) }

    /// What a steer's reply says happened to it.
    public func steerOutcome() async throws -> SteerOutcome { SteerOutcome(try await result()) }

    private func result() async throws -> JSON {
      try await withCheckedThrowingContinuation { (c: CheckedContinuation<JSON, Error>) in
        let ready: Result<JSON, Error>? = lock.withLock {
          if let result { return result }
          waiter = c
          return nil
        }
        if let ready { c.resume(with: ready) }
      }
    }
  }

  /// What content types the agent accepts in prompts.
  public var promptCapabilities: PromptCapabilities { PromptCapabilities(agentCapabilities: capabilities) }

  public func cancel(_ sessionID: String) {
    connection?.notify("session/cancel", ["sessionId": .string(sessionID)])
  }

  @discardableResult
  public func setMode(_ sessionID: String, _ modeID: String) async throws -> JSON {
    try await call("session/set_mode", ["sessionId": .string(sessionID), "modeId": .string(modeID)])
  }

  @discardableResult
  public func setModel(_ sessionID: String, _ modelID: String) async throws -> JSON {
    try await call("session/set_model", ["sessionId": .string(sessionID), "modelId": .string(modelID)])
  }

  /// Returns the result, which carries the full `configOptions` list.
  @discardableResult
  public func setConfigOption(_ sessionID: String, _ configID: String, _ value: String) async throws -> JSON {
    try await call(
      "session/set_config_option",
      ["sessionId": .string(sessionID), "configId": .string(configID), "value": .string(value)])
  }

  /// Answer a permission request; `optionID == nil` means cancelled.
  public func respondPermission(_ id: RPCID, optionID: String?) {
    let outcome: JSON =
      optionID.map { ["outcome": "selected", "optionId": .string($0)] } ?? ["outcome": "cancelled"]
    connection?.respond(id, result: ["outcome": outcome])
  }

  private func call(_ method: String, _ params: JSON) async throws -> JSON {
    guard let c = connection else { throw RPCConnection.Failure.notRunning }
    return try await c.request(method, params)
  }

  // MARK: Incoming

  private func handleNotification(_ method: String, _ params: JSON) {
    if method == "_walrus/received", device != nil {
      if let item = params["item"]?.string { onReceived?(item) }
      return
    }
    if method == "_walrus/turn_ended", device != nil {
      if let error = params["error"], error != .null {
        onAdoptedTurnEnd?(.failure(RPCError(code: error["code"]?.int ?? RPCError.internalError,
          message: error["message"]?.string ?? "The turn failed.")))
      } else {
        onAdoptedTurnEnd?(.success(ACPPromptResult(params["result"] ?? .null)))
      }
      return
    }
    // auth/status_update and other extensions: ignore
    guard method == "session/update", let update = params["update"] else { return }
    onUpdate?(params["sessionId"]?.string ?? "", update)
  }

  private func handleRequest(_ id: RPCID, _ method: String, _ params: JSON) {
    guard let c = connection else { return }
    if route != .local, method.hasPrefix("fs/") {
      return c.respond(id, error: RPCError(code: RPCError.methodNotFound, message: "Files on this Mac aren't offered to other devices."))
    }
    switch method {
    case "session/request_permission":
      if let onPermission { onPermission(id, params) } else { respondPermission(id, optionID: nil) }
    case "fs/read_text_file":
      let roots = [cwd] + extraReadRoots
      DispatchQueue.global().async {
        var lastError: Error = ClientFS.FSError.outsideRoot(params["path"]?.string ?? "")
        for root in roots {
          do {
            let content = try ClientFS.read(params, root: root)
            c.respond(id, result: ["content": .string(content)])
            return
          } catch {
            lastError = error
            if case ClientFS.FSError.outsideRoot = error { continue }
            break
          }
        }
        c.respond(id, error: ClientFS.rpcError(lastError))
      }
    case "fs/write_text_file":
      guard allowWrites else {
        c.respond(id, error: RPCError(code: RPCError.methodNotFound, message: "This session is read-only; writeTextFile is not offered."))
        return
      }
      let root = cwd
      DispatchQueue.global().async {
        do {
          try ClientFS.write(params, root: root)
          c.respond(id, result: .null)
        } catch {
          c.respond(id, error: ClientFS.rpcError(error))
        }
      }
    default:
      c.respond(id, error: RPCError(code: RPCError.methodNotFound, message: "Method not found: \(method)"))
    }
  }
}

/// Client-side file access served to agents, restricted to the session cwd tree.
public enum ClientFS {
  public enum FSError: Error, CustomStringConvertible {
    case badParams
    case outsideRoot(String)
    case io(String)

    public var description: String {
      switch self {
      case .badParams: return "missing path"
      case .outsideRoot(let p): return "access outside the session directory denied: \(p)"
      case .io(let s): return s
      }
    }
  }

  /// Resolve `path` to (real parent dir, final component), verifying the parent
  /// (symlinks resolved) lies inside `root`. With `create`, missing parent dirs
  /// inside the root are created first. Callers must open the final component
  /// with O_NOFOLLOW so a symlink swapped in can't redirect the access.
  public static func resolveParent(_ path: String, root: String, create: Bool = false) throws
    -> (dir: String, name: String)
  {
    let rootReal = canonical(root)
    let abs = (path.hasPrefix("/") ? path : (root as NSString).appendingPathComponent(path))
    let std = (abs as NSString).standardizingPath
    let name = (std as NSString).lastPathComponent
    guard !name.isEmpty, name != "/", name != ".", name != ".." else { throw FSError.badParams }
    let parent = (std as NSString).deletingLastPathComponent
    // Check before creating anything, then again on the real path afterwards.
    guard isInside(canonical(parent), rootReal) else { throw FSError.outsideRoot(path) }
    if create && !FileManager.default.fileExists(atPath: parent) {
      do {
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
      } catch { throw FSError.io("cannot create \(parent): \(error.localizedDescription)") }
    }
    guard let r = realpath(parent, nil) else { throw FSError.io("no such directory: \(parent)") }
    let real = String(cString: r)
    free(r)
    guard isInside(real, rootReal) else { throw FSError.outsideRoot(path) }
    return (real, name)
  }

  /// Path the file would be accessed at, if allowed (see `resolveParent`).
  public static func confine(_ path: String, root: String) throws -> String {
    let (dir, name) = try resolveParent(path, root: root)
    return (dir as NSString).appendingPathComponent(name)
  }

  static func isInside(_ p: String, _ root: String) -> Bool {
    p == root || p.hasPrefix(root.hasSuffix("/") ? root : root + "/")
  }

  /// realpath(3) of the deepest existing ancestor, plus the remaining components
  /// (the target may not exist yet). `..` is normalized first.
  static func canonical(_ path: String) -> String {
    var probe = (path as NSString).standardizingPath
    var suffix: [String] = []
    while !FileManager.default.fileExists(atPath: probe) && probe != "/" && !probe.isEmpty {
      suffix.insert((probe as NSString).lastPathComponent, at: 0)
      probe = (probe as NSString).deletingLastPathComponent
    }
    var base = probe
    if let r = realpath(probe, nil) {
      base = String(cString: r)
      free(r)
    }
    return suffix.reduce(base) { ($0 as NSString).appendingPathComponent($1) }
  }

  /// Opens `path` for reading and returns it only if it is a regular file. O_NONBLOCK so a
  /// FIFO can't park the thread in open(2) until a writer shows up; the check on the opened
  /// descriptor then refuses a FIFO or device before anything reads it.
  package static func openRegularFile(_ path: String, followLinks: Bool) throws -> FileHandle {
    let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | (followLinks ? 0 : O_NOFOLLOW))
    guard fd >= 0 else { throw FSError.io("cannot read \(path): \(String(cString: strerror(errno)))") }
    var st = stat()
    guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
      close(fd)
      throw FSError.io("cannot read \(path): not a regular file")
    }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  public static func read(_ params: JSON, root: String) throws -> String {
    guard let path = params["path"]?.string else { throw FSError.badParams }
    let (dir, name) = try resolveParent(path, root: root)
    let full = (dir as NSString).appendingPathComponent(name)
    let h = try openRegularFile(full, followLinks: false)
    let data: Data
    do { data = try h.readToEnd() ?? Data() } catch {
      throw FSError.io("cannot read \(path): \(error.localizedDescription)")
    }
    let text = String(decoding: data, as: UTF8.self)
    let line = params["line"]?.int
    let limit = params["limit"]?.int
    if line == nil && limit == nil { return text }
    let lines = text.components(separatedBy: "\n")
    return lines[lineRange(line: line, limit: limit, count: lines.count)].joined(separator: "\n")
  }

  /// Clamp the one-based line and requested length before doing index arithmetic.
  package static func lineRange(line: Int?, limit: Int?, count: Int) -> Range<Int> {
    let start = min(max(1, line ?? 1) - 1, count)
    let remaining = count - start
    let length = min(max(0, limit ?? remaining), remaining)
    return start..<(start + length)
  }

  /// Writes via a temp file created (O_EXCL|O_NOFOLLOW) in the verified parent
  /// dir, then rename(2): an existing symlink at the target is replaced, never
  /// followed.
  public static func write(_ params: JSON, root: String) throws {
    guard let path = params["path"]?.string, let content = params["content"]?.string else {
      throw FSError.badParams
    }
    let (dir, name) = try resolveParent(path, root: root, create: true)
    let target = (dir as NSString).appendingPathComponent(name)
    let tmp = (dir as NSString).appendingPathComponent(".\(name).walrus-\(UUID().uuidString.prefix(8))")
    var mode: mode_t = 0o644
    var st = stat()
    if lstat(target, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG { mode = st.st_mode & 0o7777 }
    let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
    guard fd >= 0 else { throw FSError.io("cannot write \(path): \(String(cString: strerror(errno)))") }
    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
      try h.write(contentsOf: Data(content.utf8))
      try h.close()
    } catch {
      unlink(tmp)
      throw FSError.io("cannot write \(path): \(error.localizedDescription)")
    }
    guard rename(tmp, target) == 0 else {
      let e = String(cString: strerror(errno))
      unlink(tmp)
      throw FSError.io("cannot write \(path): \(e)")
    }
  }

  static func rpcError(_ e: Error) -> RPCError {
    if case FSError.badParams = e { return RPCError(code: RPCError.invalidParams, message: "\(e)") }
    return RPCError(code: RPCError.internalError, message: "\(e)")
  }
}
