import CryptoKit
import Foundation

private struct InstallerEndpoint: Codable {
  let socket: String
  let token: String

  static func file(for pid: pid_t) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("walrus-installers/\(pid).json")
  }
}

private struct SessionHandoff: Codable {
  let endpoint: SessionHostEndpoint
  let sequence: Int
}

/// The foreground app is the only consumer. Controls and delivery acknowledgements go out
/// one at a time, in the order the main actor issued them, through `HostControlChannel`;
/// neither they nor the idle wait hold the UI thread while the host is busy.
@MainActor
public final class SessionHostClient {
  private let endpoint: SessionHostEndpoint
  private let rpc: SubagentBridgeClient
  private let channel: HostControlChannel
  private let manifest: URL
  private let guiBuild: String?
  private var startingProcess: Process?
  /// The newest delivery applied on the main actor.
  private var sequence: Int
  private var listening: Task<Void, Never>?
  private var browsing: Task<Void, Never>?
  public private(set) var closed = false
  /// The host was reported disconnected; `onFailure` is called only once.
  private var reportedFailure = false
  private var lastConfig: WalrusConfig?
  private var projectPaths: [UUID: ProjectPlace] = [:]
  /// What the host needs a project for: its folder, and the device that is on.
  private struct ProjectPlace: Equatable {
    var path: String
    var remote: RemoteLocation?
    var copies: [RemoteCopy]?
    init(_ project: Project) {
      path = project.path
      remote = project.remote
      copies = project.copies
    }
  }
  /// Sent with the paths: the host runs a project's worktree setup for subagent worktrees.
  private var projectSetups: [UUID: WorktreeSetup] = [:]
  public private(set) var bridgePath = ""
  package private(set) var hostBuild: String?
  /// What the attached host listed. Empty for a host from before the list, which also
  /// can't decode the actions these gate.
  package private(set) var hostFeatures: Set<String> = []
  package func supports(_ feature: SessionHostFeature) -> Bool { hostFeatures.contains(feature.rawValue) }
  /// What this window tells the host it reads.
  private let listedFeatures: [String]
  public var isStale: Bool {
    guard let guiBuild, !guiBuild.isEmpty, guiBuild != "dev" else { return false }
    return hostBuild != guiBuild
  }
  public var sessionForDelivery: ((ThreadInfo) -> ThreadSession?)?
  public var onTurnEnd: ((ThreadInfo, String?, String?) -> Void)?
  public var onWorktreeSetupNotice: ((WorktreeSetupNotice) -> Void)?
  /// A subagent's worktree removed by `finish_agent_worktree remove` (`worktreeControl` hosts).
  public var onWorktreeRemovedNotice: ((WorktreeRemovedNotice) -> Void)?
  public var onInstallRequested: (() -> Void)?
  public var onFailure: ((String) -> Void)?
  /// Hosts the browser pages. The host forwards each `browser_*` call it has authenticated.
  public var browser: (any BrowserDriver)?
  /// How long busy agents keep running after the window quits or dies.
  public static var agentGrace: TimeInterval { SessionHost.defaultGrace }
  /// The process the host watches as its window.
  private let ownerPID: pid_t

  /// A busy host answers controls late, not never: queued controls don't hold the UI, so
  /// they can wait this long before the host counts as wedged and the connection is dropped.
  static let controlTimeout: TimeInterval = 30
  /// Calls the main actor waits on. Launch and shutdown get long bounds, since a host that
  /// is packing many reattached transcripts or stopping agents is slow but healthy.
  static let launchTimeout: TimeInterval = 20
  static let shutdownTimeout: TimeInterval = 30
  /// How long the periodic idle check waits for queued controls before it gives up for now.
  static let idleSettleTimeout: TimeInterval = 1

  /// Only tests pass `grace` (how long a host keeps busy agents running with no window,
  /// `SessionHost.defaultGrace` otherwise) and `owner` (a stand-in process to kill, playing
  /// a crashed window, instead of this one).
  /// `hostFeatures` and `windowFeatures` are also tests only: what a host this starts
  /// advertises, and what this window lists on attach, so either can play an older build.
  public init(helper: URL, store: Store, handoffs: URL, bridgePath: String? = nil,
    guiBuild: String? = nil, recoverHandoff: Bool = true, grace: TimeInterval? = nil,
    owner: pid_t? = nil, hostFeatures: [String]? = nil, windowFeatures: [String]? = nil) throws {
    self.guiBuild = guiBuild
    listedFeatures = windowFeatures ?? SessionHostFeature.all
    ownerPID = owner ?? getpid()
    try FileManager.default.createDirectory(at: handoffs, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    // Different installed copies and development builds can legitimately be running together.
    let key = SHA256.hash(data: Data(helper.standardizedFileURL.path.utf8)).prefix(12)
      .map { String(format: "%02x", $0) }.joined()
    manifest = handoffs.appendingPathComponent(key + ".json")
    var recovered: SessionHandoff?
    if recoverHandoff, FileManager.default.fileExists(atPath: manifest.path) {
      let saved = try JSONDecoder().decode(SessionHandoff.self, from: Data(contentsOf: manifest))
      let probe = Self.connection(saved.endpoint)
      do {
        try probe.connect()
        // A host that just stopped (its grace period ran out) still accepts connections
        // for a moment but refuses every request. Bounded, so a wedged host can't hold up
        // launch for more than a few seconds.
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak probe] in probe?.close() }
        do {
          _ = try probe.requestSync("host/offers", timeout: 3)
        } catch let error as RPCError where error.code != RPCError.methodNotFound {
          throw error  // answered, and refused: it has stopped
        } catch {
          // Unknown method (a host from before host/offers can still be mid-update) or no
          // answer in time (alive but busy): it's running. Don't start a second host beside it.
        }
        recovered = saved
      } catch {
        // A reboot or a host exit removes the live endpoint. Use cached transcripts on launch.
        try FileManager.default.removeItem(at: manifest)
      }
      probe.close()
    }
    endpoint = recovered?.endpoint ?? SessionHostEndpoint()
    sequence = recovered?.sequence ?? 0
    let rpc = Self.connection(endpoint)
    self.rpc = rpc
    channel = HostControlChannel(sequence: sequence) { method, params, timeout in
      try rpc.requestSync(method, params: params, timeout: timeout)
    }
    // A host that stops answering would otherwise leave every later control queued behind
    // it. Dropping the connection fails the delivery loop's wait, which reports it.
    channel.onStall = { [weak rpc] in rpc?.dropCurrentConnection() }
    // Every later control fails from here on (see `HostControlChannel`), so say so at once,
    // the same way a failed delivery poll does, rather than as each one fails.
    channel.onConnectionLost = { [weak self] error in
      let message = error.localizedDescription
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.connectionLost(message) } }
    }
    if recovered == nil {
      let input = Pipe()
      let child = Process()
      child.executableURL = helper
      child.arguments = ["--session-host"]
      child.standardInput = input
      child.standardOutput = FileHandle.nullDevice
      child.standardError = FileHandle.standardError
      let boot = SessionHostBootstrap(endpoint: endpoint, stateURL: store.stateURL, threadsDir: store.threadsDir,
        bridgePath: bridgePath, hostBuild: guiBuild, grace: grace, owner: owner, features: hostFeatures)
      let data = try JSONEncoder().encode(boot)
      try child.run()
      do {
        try input.fileHandleForWriting.write(contentsOf: data)
        try input.fileHandleForWriting.close()
        startingProcess = child
      } catch {
        if child.isRunning { child.terminate() }
        throw error
      }
    }
  }

  private static func connection(_ endpoint: SessionHostEndpoint) -> SubagentBridgeClient {
    SubagentBridgeClient(socketPath: endpoint.socket, token: endpoint.server().token(for: endpoint.id))
  }

  /// Launch waits for this: the first frame needs to know whether the host is ours. The
  /// reattach snapshot is decoded on the control queue and only applied here.
  private func attachAndClaim() throws {
    // An older host ignores `features`; a newer one learns what this window reads.
    let batch = try channel.call("host/attach", params: ["version": 1, "pid": .int(Int(ownerPID)),
      "features": .array(listedFeatures.map { .string($0) })],
      acknowledge: true, timeout: Self.launchTimeout) { try $0.unpack(SessionDelivery.self) }
    hostBuild = batch.hostBuild
    hostFeatures = Set(batch.features ?? [])
    apply(batch, restoring: true)
    _ = try channel.call("host/claim", params: ["pid": .int(Int(ownerPID))], timeout: Self.launchTimeout)
  }

  public func start() throws {
    do {
      try attachAndClaim()
      startingProcess = nil
      // Kept on disk while this window owns the host, not just during an update: if the
      // window crashes or is force quit, the host keeps busy agents running for a while
      // and the next launch reattaches through this record. It holds the control socket's
      // key, in a 0700 directory, and goes away on an explicit stop or a retired host.
      // Its sequence goes stale, which only means a reattach repeats the last notices.
      do { try writeHandoff() } catch {
        NSLog("Walrus could not save the session recovery record: %@", error.localizedDescription)
      }
    } catch {
      // A failed replacement can be retried in this GUI. Reap only a helper we just spawned.
      if let startingProcess, startingProcess.isRunning { startingProcess.terminate() }
      throw error
    }
    let file = InstallerEndpoint.file(for: getpid())
    do {
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let installer = InstallerEndpoint(socket: endpoint.socket,
        token: endpoint.server().token(for: SessionHostEndpoint.installer))
      try JSONEncoder().encode(installer).write(to: file, options: .atomic)
    } catch {
      NSLog("Walrus could not register the command-line installer: %@", error.localizedDescription)
    }
    startBrowsing()
    listening = Task { [weak self, rpc] in
      while !Task.isCancelled {
        do {
          let ready = try await rpc.request("host/wake")
          guard let self, !self.closed, !Task.isCancelled else { return }
          if ready.bool == true {
            // Coalesce token bursts without polling idle sessions.
            try await Task.sleep(for: .milliseconds(32))
            guard !self.closed else { return }
            try await self.drain()
          }
        } catch {
          guard let self, !self.closed, !Task.isCancelled else { return }
          self.connectionLost(error.localizedDescription)
          return
        }
      }
    }
  }

  /// The link to the host is gone, with controls lost on it. Report it once and stop the
  /// polling loops; only a new client (relaunch, update, host restart) reattaches.
  private func connectionLost(_ message: String) {
    guard !closed, !reportedFailure else { return }
    reportedFailure = true
    channel.connectionLost(SubagentBridgeServer.BridgeError.connectFailed(message))
    listening?.cancel()
    listening = nil
    browsing?.cancel()
    browsing = nil
    onFailure?(message)
  }

  private func drain() async throws {
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
      startDrain { done.resume(with: $0) }
    }
  }

  /// Ask for the next delivery, behind every control issued so far.
  package func startDrain(_ completion: ((Result<Void, Error>) -> Void)? = nil) {
    guard !closed else { completion?(.success(())); return }
    channel.submitDelivery("host/drain", timeout: Self.controlTimeout) { [weak self] result in
      if case .success(let batch) = result { self?.apply(batch) }
      completion?(result.map { _ in () })
    }
  }

  /// Long-poll the host for browser calls and answer each one from `browser`. Calls run
  /// concurrently (a slow `browser_wait_for` doesn't hold up another thread's click); each page
  /// serializes its own. A host from before the browser rejects the poll, which ends the loop.
  private func startBrowsing() {
    guard browser != nil else { return }
    browsing = Task { [weak self, rpc] in
      while !Task.isCancelled {
        let packet: JSON
        do {
          packet = try await rpc.request("host/browserNext", params: ["wait": 25])
        } catch {
          // A dropped connection is reported by the delivery loop; just stop.
          return
        }
        let envelope = packet.isNull ? nil : try? packet.unpack(BrowserEnvelope.self)
        guard let self, !self.closed, !Task.isCancelled else {
          // The host handed this call over just as polling stopped for an update: answer it, or
          // the agent waits out the whole timeout for a reply nobody will send.
          if let envelope, let params = try? Self.browserReplyParams(envelope.id, Self.restartingReply) {
            _ = try? await rpc.request("host/browserReply", params: params)
          }
          return
        }
        if envelope == nil, let params = Self.unreadableReply(to: packet) {
          _ = try? await rpc.request("host/browserReply", params: params)
        }
        guard let envelope, let browser = self.browser else { continue }
        Task { @MainActor in
          let reply = await browser.perform(envelope.request)
          guard let params = try? Self.browserReplyParams(envelope.id, reply) else { return }
          _ = try? await rpc.request("host/browserReply", params: params)
        }
      }
    }
  }

  /// The same words the host uses when it detaches the relay for an update.
  static let restartingReply = BrowserReply.error("Walrus is restarting. Try again in a moment.")

  /// The answer to a request this build can't decode (a command from a newer host): dropping it
  /// would leave the agent waiting for the timeout. Nil for a poll that simply ended.
  package nonisolated static func unreadableReply(to packet: JSON) -> [String: JSON]? {
    struct Header: Decodable { let id: UUID }
    guard !packet.isNull, let header = try? packet.unpack(Header.self) else { return nil }
    return try? browserReplyParams(header.id, .error("This Walrus window is from before this browser tool. Ask the user to restart Walrus."))
  }

  private nonisolated static func browserReplyParams(_ id: UUID, _ reply: BrowserReply) throws -> [String: JSON] {
    ["id": try JSON.packet(id), "reply": try JSON.packet(reply)]
  }

  /// The installer gets no session credentials and never has to send Apple events or SIGTERM.
  public nonisolated static func requestUpdate(for pid: pid_t) throws {
    let file = InstallerEndpoint.file(for: pid)
    let installer = try JSONDecoder().decode(InstallerEndpoint.self, from: Data(contentsOf: file))
    let client = SubagentBridgeClient(socketPath: installer.socket, token: installer.token)
    defer { client.close() }
    _ = try client.requestSync("installer/update", params: ["pid": .int(Int(pid))])
  }

  /// Launch needs the bridge path before it continues, so this one waits (bounded).
  public func configure(_ config: WalrusConfig, projects: [Project]) throws {
    let paths = Dictionary(projects.map { ($0.id, ProjectPlace($0)) }, uniquingKeysWith: { first, _ in first })
    let setups = Self.setups(projects)
    guard lastConfig != config || projectPaths != paths || projectSetups != setups else { return }
    bridgePath = try channel.call("host/config", params: ["config": try .packet(config),
      "projects": try .packet(projects)], timeout: Self.launchTimeout).string ?? ""
    lastConfig = config
    projectPaths = paths
    projectSetups = setups
  }

  private static func setups(_ projects: [Project]) -> [UUID: WorktreeSetup] {
    Dictionary(projects.compactMap { p in p.worktreeSetup.map { (p.id, $0) } }, uniquingKeysWith: { first, _ in first })
  }

  /// Settings changes don't wait for the host. `completion` runs on the main actor once the
  /// host has applied the change (at once, with no error, when nothing changed).
  public func configureAsync(_ config: WalrusConfig, projects: [Project],
    completion: @escaping @MainActor (Error?) -> Void) {
    let paths = Dictionary(projects.map { ($0.id, ProjectPlace($0)) }, uniquingKeysWith: { first, _ in first })
    let setups = Self.setups(projects)
    guard lastConfig != config || projectPaths != paths || projectSetups != setups else { return completion(nil) }
    let params: [String: JSON]
    do { params = ["config": try .packet(config), "projects": try .packet(projects)] }
    catch { return completion(error) }
    // Assume it lands so an identical change isn't queued twice; a failure sends it again next time.
    lastConfig = config
    projectPaths = paths
    projectSetups = setups
    channel.submit("host/config", params: params, timeout: Self.controlTimeout, decode: { $0 }) { [weak self] result in
      switch result {
      case .success(let path):
        self?.bridgePath = path.string ?? ""
        completion(nil)
      case .failure(let error):
        self?.lastConfig = nil
        completion(error)
      }
    }
  }

  /// Fire-and-forget, but queued behind earlier controls, so it still reaches the host after them.
  private func send(_ method: String, _ params: () throws -> [String: JSON]) {
    guard !closed else { return }
    do {
      channel.submit(method, params: try params(), timeout: Self.controlTimeout, decode: { $0 }) { result in
        if case .failure(let error) = result {
          NSLog("walrus: session host %@ failed: %@", method, error.localizedDescription)
        }
      }
    } catch {
      NSLog("walrus: could not encode session host %@: %@", method, error.localizedDescription)
    }
  }

  public func index(_ threads: [ThreadInfo]) {
    guard !threads.isEmpty else { return }
    send("host/index") { ["threads": try .packet(threads)] }
  }

  public func cancelSubagentSpawns(_ id: UUID) {
    send("host/cancelSpawns") { ["id": try .packet(id)] }
  }

  /// Queued like any control, so the main actor never waits. The host replies once the agent
  /// has exited (hosts from before that reply once it is told to stop), and the returned task
  /// finishes with that reply, failed or not: worktree cleanup awaits it, so Git never races
  /// an agent still writing to the checkout.
  @discardableResult
  public func forget(_ id: UUID) -> Task<Void, Never> {
    let (stopped, finish) = AsyncStream<Void>.makeStream()
    let done = Task { for await _ in stopped {} }
    guard !closed else { finish.finish(); return done }
    do {
      channel.submit("host/delete", params: ["id": try .packet(id)], timeout: Self.controlTimeout,
        decode: { $0 }) { result in
        if case .failure(let error) = result {
          NSLog("walrus: session host host/delete failed: %@", error.localizedDescription)
        }
        finish.finish()
      }
    } catch {
      finish.finish()
    }
    return done
  }

  /// Before the window removes a checkout whose threads stay: the host stops `ids`' agents
  /// (and waits for them to exit), their worktree setups and any `finish_agent_worktree
  /// remove` of theirs still under way. With `requireIdle`, a thread mid-turn is named
  /// instead and nothing is stopped. Queued like a control, so it follows earlier ones.
  /// `.unsupported` from a host without `worktreeControl` (never sent: it can't decode
  /// it), or one that couldn't be asked; the caller then stops the agents its own way and
  /// still waits for `CheckoutProcesses` before removing anything.
  public func prepareWorktreeRemoval(ids: Set<UUID>, requireIdle: Bool) async -> WorktreeRemovalPrep {
    guard !closed, supports(.worktreeControl) else { return .unsupported }
    guard !ids.isEmpty else { return .ready }
    let params: [String: JSON]
    do {
      params = ["ids": try .packet(ids.sorted { $0.uuidString < $1.uuidString }), "requireIdle": .bool(requireIdle)]
    } catch { return .unsupported }
    return await withCheckedContinuation { done in
      channel.submit("host/prepareWorktreeRemoval", params: params, timeout: Self.controlTimeout,
        decode: { $0 }) { result in
        switch result {
        case .success(let reply):
          if let busy = reply.string.flatMap(UUID.init(uuidString:)) { done.resume(returning: .busy(busy)) }
          else { done.resume(returning: .ready) }
        case .failure(let error):
          NSLog("walrus: session host host/prepareWorktreeRemoval failed: %@", error.localizedDescription)
          done.resume(returning: .unsupported)
        }
      }
    }
  }

  /// Queued like a control, so it sees the index and deletions issued before it.
  public func tui(_ command: String, thread: ThreadInfo, report: (MCPLaunch) -> Void = { _ in }) async throws -> String {
    let params: [String: JSON] = ["command": .string(command), "thread": try .packet(thread),
      "requireExisting": true, "reportMCP": true]
    let reply: JSON = try await withCheckedThrowingContinuation { done in
      channel.submit("host/tui", params: params, timeout: Self.controlTimeout, decode: { $0 }) { result in
        done.resume(with: result)
      }
    }
    if let launch = try? reply["mcp"]?.unpack(MCPLaunch.self) { report(launch) }
    return reply["command"]?.string ?? reply.string ?? command
  }

  /// Synchronous for computed properties. It reads nothing a control could change, so it uses
  /// its own short-lived connection and a short wait rather than queueing behind controls.
  public func offers() throws -> [AgentOffer] {
    let client = Self.connection(endpoint)
    defer { client.close() }
    return try client.requestSync("host/offers", timeout: 1).unpack([AgentOffer].self)
  }

  /// Give the sheet a bounded wait on its own connection so timing out can't interrupt session controls.
  public func fetchOffers() async throws -> [AgentOffer] {
    let client = Self.connection(endpoint)
    defer { client.close() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak client] in client?.close() }
    return try await client.request("host/offers").unpack([AgentOffer].self)
  }

  /// Have the host learn what `agent` offers if it doesn't know yet (`lookUpOptions`), then
  /// every agent's offers. On its own connection: starting an agent takes seconds. Nil when
  /// the host is from before this.
  public func lookUpOptions(agent: String) async throws -> [AgentOffer]? {
    guard supports(.optionsLookup) else { return nil }
    let client = Self.connection(endpoint)
    defer { client.close() }
    DispatchQueue.global().asyncAfter(deadline: .now() + SubagentCoordinator.lookupTimeout + 10) { [weak client] in
      client?.close()
    }
    return try await client.request("host/lookUpOptions", params: ["agent": .string(agent)]).unpack([AgentOffer].self)
  }

  public func session(_ thread: ThreadInfo, spec: AgentSpec, cached: [ChatItem]) -> ThreadSession {
    HostedThreadSession(thread: thread, spec: spec, cached: cached, client: self)
  }

  public func reconnect(_ mirrors: [ThreadSession]) {
    for case let mirror as HostedThreadSession in mirrors { mirror.reconnect(to: self) }
  }

  /// Queue an action behind every earlier control. `prepare` runs on the main actor just
  /// before the reply's delivery is applied (or `failed` is called), so a mirror can settle
  /// its optimistic state first. `shown` is the transcript the mirror already shows: its
  /// fingerprint, computed on the control queue, lets the host skip resending identical rows.
  /// Hosts that predate it ignore the field and send every row.
  /// `params` go beside the action (a host that predates one ignores it); `applied` runs
  /// after a successful reply's delivery is applied.
  func perform(_ action: SessionAction, thread: ThreadInfo, shown: [ChatItem]? = nil,
    params extra: [String: JSON] = [:], prepare: @escaping @MainActor () -> Void = {},
    applied: @escaping @MainActor (SessionDelivery) -> Void = { _ in },
    failed: @escaping @MainActor (Error) -> Void) {
    guard !closed else {
      prepare()
      return failed(HostControlChannel.NotSent(SubagentBridgeServer.BridgeError.closed))
    }
    if thread.isRemote, !supports(.remoteDevices) {
      switch action {
      case .connect, .send, .retry, .switchAgent:
        prepare()
        return failed(HostControlChannel.NotSent(RemoteError(message:
          "Walrus was updated while agents were running. Quit and reopen it once they finish to use other devices.")))
      default: break
      }
    }
    var params: [String: JSON]
    do {
      params = ["thread": try .packet(thread), "action": try .packet(action)]
      params.merge(extra) { current, _ in current }
    } catch {
      prepare()
      return failed(HostControlChannel.NotSent(error))
    }
    var extra: (@Sendable () -> [String: JSON])?
    if let items = shown {
      extra = { @Sendable in (try? JSON.packet(TranscriptFingerprint(items))).map { ["cache": $0] } ?? [:] }
    }
    channel.submitDelivery("host/action", params: params, timeout: Self.controlTimeout, extra: extra) { [weak self] result in
      prepare()
      switch result {
      case .success(let batch):
        self?.apply(batch)
        applied(batch)
      case .failure(let error): failed(error)
      }
    }
  }

  /// Wait (bounded) for every queued control to reach the host and its reply to be applied.
  package func settle() { channel.settle(timeout: Self.controlTimeout) }

  /// Deliveries reach the main actor in sequence (see `HostControlChannel`), so one that isn't
  /// newer than the last applied repeats it. Only a reattach snapshot resets the count.
  private func apply(_ batch: SessionDelivery, restoring: Bool = false) {
    guard restoring || batch.sequence > sequence else { return }
    sequence = batch.sequence
    // After a crash the next launch reattaches with the recorded sequence, and the host
    // repeats the last batch's notices if that is behind. Keep it current when there are
    // notices to repeat (rare: turn ends, permissions, errors) rather than on every token.
    if (!batch.notices.isEmpty || !(batch.setupNotices ?? []).isEmpty
      || !(batch.worktreeRemovedNotices ?? []).isEmpty), !closed,
      FileManager.default.fileExists(atPath: manifest.path)
    {
      try? writeHandoff()
    }
    for change in batch.changes {
      (sessionForDelivery?(change.state.thread) as? HostedThreadSession)?.apply(change)
    }
    defer { if batch.installRequested == true { onInstallRequested?() } }
    takeBack(batch.returned ?? [])
    for event in batch.notices {
      switch event {
      case .permission(let info): sessionForDelivery?(info)?.onNeedsInput?(info)
      case .error(let info, let message): sessionForDelivery?(info)?.onError?(info, message)
      case .ended(let info, let reason, let reply): onTurnEnd?(info, reason, reply)
      }
    }
    for notice in batch.setupNotices ?? [] { onWorktreeSetupNotice?(notice) }
    for notice in batch.worktreeRemovedNotices ?? [] { onWorktreeRemovedNotice?(notice) }
  }

  /// Hand returned prompts to their threads. Nothing is acknowledged here: whatever takes
  /// them answers through `ThreadSession.returnsSaved` with the ids it has on disk, and
  /// only those. A thread with nothing to take its prompts, or a save that failed, sends
  /// no receipt, and the host keeps the text and offers it again.
  private func takeBack(_ returned: [PromptReturn]) {
    for back in returned {
      sessionForDelivery?(back.thread)?.onPromptsReturned?(back.thread, back.prompts)
    }
  }

  /// Tell the host these returned prompts are saved in a draft; it then drops its copy.
  /// `confirmed` runs once the host has answered, never if it didn't (or is gone, as
  /// after Quit: the next host still has them on file and asks again).
  func acknowledgeReturns(_ ids: [String], confirmed: @escaping @MainActor () -> Void) {
    guard !closed, !ids.isEmpty, supports(.returnReceipts) else { return }
    channel.submit("host/returned", params: ["ids": .array(ids.map { .string($0) })],
      timeout: Self.controlTimeout, decode: { $0 }) { result in
      if case .success = result { confirmed() }
    }
  }

  /// A legacy handoff releases ownership even when it refuses to exit. Publish the
  /// recovery record for that gap and reclaim the same host before resuming GUI controls.
  public func retireIfIdle(mirrorsIdle: @autoclosure () -> Bool) throws -> Bool {
    // A control still on its way could start work the host can't see yet. This runs on a
    // timer while an update waits, so it gives queued controls only a moment and tries
    // again later rather than holding the main thread behind a busy host.
    channel.settle(timeout: Self.idleSettleTimeout)
    guard !channel.hasOutstanding else { return false }
    if hostBuild == nil {
      guard mirrorsIdle() else { return false }
      try writeHandoff()
      let preserved = try channel.call("host/handoff", acknowledge: true, timeout: Self.shutdownTimeout)
      if preserved.bool != false {
        try attachAndClaim()
        return false  // still owned: keep the recovery record written above
      }
      try? FileManager.default.removeItem(at: manifest)
    } else {
      guard try channel.call("host/retireIfIdle", acknowledge: true, timeout: Self.shutdownTimeout).bool == true
      else { return false }
      try? FileManager.default.removeItem(at: manifest)
    }
    disconnect()
    return true
  }

  private func writeHandoff() throws {
    let record = SessionHandoff(endpoint: endpoint, sequence: sequence)
    try JSONEncoder().encode(record).write(to: manifest, options: .atomic)
  }

  /// Let this window exit while busy agents keep running: for an update relaunch, and for a
  /// plain Quit. The host stops at once if nothing would be lost, otherwise it waits up to its
  /// grace period for the next window. Write the capability before allowing the old GUI to
  /// exit. Failure leaves its connection usable so AppKit can cancel the termination and the
  /// turn continues.
  public func handOff() throws {
    // Controls already issued (a last send, a rename) reach the host before it is released.
    channel.settle(timeout: Self.shutdownTimeout)
    try writeHandoff()
    // Stop polling for browser calls first: this window is about to exit, and a poll sent
    // after the host detached it would claim calls meant for the relaunched window.
    browsing?.cancel()
    browsing = nil
    do {
      let preserved = try channel.call("host/handoff", acknowledge: true, timeout: Self.shutdownTimeout)
      if preserved.bool == false { try? FileManager.default.removeItem(at: manifest) }
    } catch {
      // Still this window's host: keep a current record in case it crashes later.
      try? writeHandoff()
      startBrowsing()  // the update was called off; keep serving the pages
      throw error
    }
    disconnect()
  }

  private func disconnect() {
    closed = true
    try? FileManager.default.removeItem(at: InstallerEndpoint.file(for: getpid()))
    listening?.cancel()
    listening = nil
    browsing?.cancel()
    browsing = nil
    rpc.close()
  }

  /// The host's control socket. A host killed outright never unlinks it, so a test that does
  /// that removes this exact path itself; a sweep by name would hit a running Walrus's host.
  package var hostSocketPath: String { endpoint.socket }

  /// Drop the connection without telling the host, as a crash does. Tests only.
  package func abandon() { disconnect() }

  /// Treat the link as lost, as a failed delivery poll does. Tests only.
  package func simulateLostConnection() { connectionLost("Simulated disconnect") }

  /// Stop every agent now (Quit's "Stop Agents" choice, or retiring a host).
  public func quit() throws {
    guard !closed else { return }
    // Only a host that lists it reads `returns` and answers in the wider shape.
    let returns = supports(.returnReceipts)
    let reply = try channel.call("host/quit", params: returns ? ["returns": true] : [:],
      timeout: Self.shutdownTimeout) {
      // The bare list is also what a host sends a window it doesn't return prompts to.
      if returns, let wide = try? $0.unpack(SessionQuitReply.self) { return wide }
      return SessionQuitReply(threads: try $0.unpack([ThreadInfo].self), returned: nil)
    }
    disconnect()
    // The queues this stopped go back to their composers. The host is gone and can take
    // no receipt; it left them on file, and the next host settles that.
    takeBack(reply.returned ?? [])
    let threads = reply.threads
    for info in threads {
      if let s = sessionForDelivery?(info), s.thread != info {
        s.thread = info
        s.onThreadChange?(info)
      }
    }
    // The host has stopped: failing here would report a quit that happened as failed. A
    // record left behind is dropped by the next launch, whose probe finds no host.
    try? FileManager.default.removeItem(at: manifest)
  }

  /// Entry point of the bundled helper. Its standard input is used only at bootstrap,
  /// so the GUI disappearing cannot close an agent's ACP transport.
  public static func runHelper() throws {
    let parent = getppid()
    guard parent > 1 else { return }
    let boot = try JSONDecoder().decode(SessionHostBootstrap.self, from: FileHandle.standardInput.readDataToEndOfFile())
    Git.configureRemovalRecovery(beside: boot.stateURL)
    let host = try SessionHost(boot, owner: boot.owner ?? parent)
    while !host.finished {
      _ = RunLoop.main.run(mode: .default, before: .distantFuture)
    }
    // Let the bridge writer finish the explicit quit acknowledgement before socket teardown.
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    host.control.stop()
  }
}
