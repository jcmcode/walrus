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
  /// Only present when a previous host acknowledged a request before its state arrived.
  let pendingPermissions: Set<UUID>?
}

extension SessionHandoff {
  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    endpoint = try values.decode(SessionHostEndpoint.self, forKey: .endpoint)
    sequence = try values.decode(Int.self, forKey: .sequence)
    // An older or malformed optional field must never prevent a live reattach.
    pendingPermissions = try? values.decode(Set<UUID>.self, forKey: .pendingPermissions)
  }
}

/// What a host is configured with: other project changes aren't sent.
private struct HostSettings: Equatable {
  struct Place: Equatable {
    let path: String
    let remote: RemoteLocation?
    let copies: [RemoteCopy]?
    let setup: WorktreeSetup?
  }
  let config: WalrusConfig
  let places: [UUID: Place]

  init(_ config: WalrusConfig, _ projects: [Project]) {
    self.config = config
    places = Dictionary(
      projects.map { ($0.id, Place(path: $0.path, remote: $0.remote, copies: $0.copies, setup: $0.worktreeSetup)) },
      uniquingKeysWith: { first, _ in first })
  }
}

/// Whether a lost session host is reconnected without asking: once, so a host that keeps failing
/// isn't started over and over. After that the user decides.
public struct HostReconnects {
  /// A host that lasted this long after the last try had recovered.
  static let settled: TimeInterval = 10 * 60
  private var last: Date?

  public init() {}

  public mutating func allowsAutomatic(now: Date = Date()) -> Bool {
    if let last, now.timeIntervalSince(last) < Self.settled { return false }
    last = now
    return true
  }
}

/// What became of a host whose link was lost (`SessionHostClient.findHost`).
public enum LostHost {
  /// Running and answering: reattach.
  case answering
  /// Its process has ended: a new host can take over.
  case gone
  /// Running but not answering. Its agents may be working, so nothing may replace it.
  case silent
}

/// The foreground app is the only consumer. Everything goes through `HostControlChannel` in the
/// order issued, without holding the UI thread while the host is busy.
@MainActor
public final class SessionHostClient {
  private let endpoint: SessionHostEndpoint
  private let rpc: SubagentBridgeClient
  private let channel: HostControlChannel
  private let manifest: URL
  private let guiBuild: String?
  /// The host this client started, if it did.
  private var startingProcess: Process?
  private var sequence: Int
  /// Older hosts can send the notice one delivery before the prompt. Only keep
  /// the thread ID, so an answer or cancellation takes effect before we alert.
  private var pendingPermissions: Set<UUID> = []
  private var listening: Task<Void, Never>?
  private var browsing: Task<Void, Never>?
  public private(set) var closed = false
  /// The link dropped. Once serving the window, `onFailure` is called only once.
  public private(set) var isLost = false
  /// Set once attached. Nil: this client never had a host.
  package private(set) var hostPID: pid_t?
  private var hostExited = false
  private var hostWatch: DispatchSourceProcess?
  /// Took over a running host instead of starting one.
  public let reattached: Bool
  private var lastSettings: HostSettings?
  public private(set) var bridgePath = ""
  package private(set) var hostBuild: String?
  /// What the attached host listed. Empty for one from before the list, which can't decode the
  /// actions these gate.
  package private(set) var hostFeatures: Set<String> = []
  package func supports(_ feature: SessionHostFeature) -> Bool { hostFeatures.contains(feature.rawValue) }
  /// What this window tells the host it reads.
  private let listedFeatures: [String]
  public var isStale: Bool {
    guard let guiBuild, !guiBuild.isEmpty, guiBuild != "dev" else { return false }
    return hostBuild != guiBuild
  }
  public var sessionForDelivery: ((ThreadInfo) -> ThreadSession?)?
  /// Apply a delivery's mirrors together so the window can publish its thread index once.
  /// Returns and notices below must already see that index, including newly launched children.
  package var withSessionChanges: (_ apply: () -> Void) -> Void = { $0() }
  public var onTurnEnd: ((ThreadInfo, String?, String?) -> Void)?
  public var onWorktreeSetupNotice: ((WorktreeSetupNotice) -> Void)?
  /// A subagent's worktree removed by `finish_agent_worktree remove` (`worktreeControl` hosts).
  public var onWorktreeRemovedNotice: ((WorktreeRemovedNotice) -> Void)?
  public var onInstallRequested: (() -> Void)?
  public var onFailure: ((String) -> Void)?
  /// Hosts the browser pages; the host forwards each authenticated `browser_*` call.
  public var browser: (any BrowserDriver)?
  /// How long busy agents keep running after the window quits or dies.
  public static var agentGrace: TimeInterval { SessionHost.defaultGrace }
  /// The process the host watches as its window.
  private let ownerPID: pid_t

  /// A busy host answers late, not never, and queued controls don't hold the UI: wait this long
  /// before asking whether the host is still there. Only tests change it.
  package static var controlTimeout: TimeInterval = 30
  /// One that is gets this long in all: every chat's controls are waiting behind the request.
  nonisolated static let slowControlLimit: TimeInterval = 120
  /// Calls the main actor waits on. Long, since a host packing many transcripts or stopping agents
  /// is slow but healthy.
  static let launchTimeout: TimeInterval = 20
  static let shutdownTimeout: TimeInterval = 30
  /// How long to let a lost link finish failing its controls before replacing it.
  static let disconnectTimeout: TimeInterval = 1

  /// `grace`, `owner` (a stand-in window process to kill), `hostFeatures` and `windowFeatures` are
  /// for tests; the lists let either side play an older build. `reattaching` takes over the host
  /// that client lost, found running by `findHost`, and never starts one.
  public init(helper: URL, store: Store, handoffs: URL, bridgePath: String? = nil,
    guiBuild: String? = nil, recoverHandoff: Bool = true, grace: TimeInterval? = nil,
    owner: pid_t? = nil, hostFeatures: [String]? = nil, windowFeatures: [String]? = nil,
    reattaching lost: SessionHostClient? = nil) throws {
    self.guiBuild = guiBuild
    listedFeatures = windowFeatures ?? SessionHostFeature.all
    ownerPID = owner ?? getpid()
    try FileManager.default.createDirectory(at: handoffs, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    // Different installed copies and development builds can run together.
    let key = SHA256.hash(data: Data(helper.standardizedFileURL.path.utf8)).prefix(12)
      .map { String(format: "%02x", $0) }.joined()
    manifest = handoffs.appendingPathComponent(key + ".json")
    var recovered: SessionHandoff?
    if let lost {
      recovered = SessionHandoff(endpoint: lost.endpoint, sequence: lost.sequence, pendingPermissions: lost.pendingPermissions)
    } else if recoverHandoff, FileManager.default.fileExists(atPath: manifest.path) {
      let saved = try JSONDecoder().decode(SessionHandoff.self, from: Data(contentsOf: manifest))
      let probe = Self.connection(saved.endpoint)
      do {
        try probe.connect()
        // A host that just stopped still accepts connections for a moment but refuses every
        // request. Bounded, so a wedged host can't hold up launch.
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak probe] in probe?.close() }
        do {
          _ = try probe.requestSync("host/offers", timeout: 3)
        } catch let error as RPCError where error.code != RPCError.methodNotFound {
          throw error  // answered, and refused: it has stopped
        } catch {
          // Unknown method (a host from before host/offers) or no answer in time (busy): it's
          // running. Don't start a second host beside it.
        }
        recovered = saved
      } catch {
        // A reboot or a host exit removed the live endpoint.
        try FileManager.default.removeItem(at: manifest)
      }
      probe.close()
    }
    reattached = recovered != nil
    endpoint = recovered?.endpoint ?? SessionHostEndpoint()
    sequence = recovered?.sequence ?? 0
    pendingPermissions = recovered?.pendingPermissions ?? []
    let rpc = Self.connection(endpoint)
    self.rpc = rpc
    let endpoint = endpoint
    channel = HostControlChannel(sequence: sequence) { method, params, wait in
      let started = Date()
      let name = [method, params["kind"]?.string].compactMap { $0 }.joined(separator: " ")
      do {
        return try rpc.requestSync(method, params: params, timeout: wait.timeout, keepWaiting: !wait.extends ? nil : {
          let waited = Date().timeIntervalSince(started)
          guard waited < Self.slowControlLimit, Self.answers(endpoint, timeout: 10) else { return false }
          NSLog("walrus: session host is slow: no reply to %@ after %.0f s", name, waited)
          return true
        })
      } catch SubagentBridgeServer.BridgeError.timedOut {
        NSLog("walrus: session host did not reply to %@ in %.0f s", name, Date().timeIntervalSince(started))
        throw SubagentBridgeServer.BridgeError.timedOut(name)
      }
    }
    // Otherwise every later control stays queued behind a host that stopped answering. The delivery
    // loop's wait then fails and reports it.
    channel.onStall = { [weak rpc] in rpc?.dropCurrentConnection() }
    // Every later control fails from here on, so report it once.
    channel.onConnectionLost = { [weak self] error in
      self?.connectionLost(error.localizedDescription)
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

  private nonisolated static func connection(_ endpoint: SessionHostEndpoint) -> SubagentBridgeClient {
    SubagentBridgeClient(socketPath: endpoint.socket, token: endpoint.server().token(for: endpoint.id))
  }

  private var attachParams: [String: JSON] {
    ["version": 1, "pid": .int(Int(ownerPID)), "features": .array(listedFeatures.map { .string($0) })]
  }
  private var claimParams: [String: JSON] { ["pid": .int(Int(ownerPID))] }

  private func attached(_ batch: SessionDelivery) {
    hostBuild = batch.hostBuild
    hostFeatures = Set(batch.features ?? [])
    apply(batch, restoring: true)
  }

  /// Launch waits: the first frame needs to know whether the host is ours. The snapshot, which can
  /// be large, is decoded on the control queue and only applied here.
  private func attachAndClaim() throws {
    let batch = try channel.call("host/attach", params: attachParams, acknowledge: true,
      timeout: Self.launchTimeout) { try $0.unpack(SessionDelivery.self) }
    _ = try channel.call("host/claim", params: claimParams, timeout: Self.launchTimeout)
    // Not before the host is ours: nothing may be left on a client that is given up.
    attached(batch)
  }

  public func start() throws {
    do { try attachAndClaim() } catch {
      // A failed replacement can be retried in this GUI. Reap only a helper we just spawned.
      if let startingProcess, startingProcess.isRunning { startingProcess.terminate() }
      throw error
    }
    watchHost()
    startServing()
  }

  /// What `startAndConfigure` got, until `activate` applies it.
  private var attachReply: SessionDelivery?

  /// `start` and `configure` without holding the main thread, for a window in use. Changes nothing
  /// in the window: the caller then either `activate`s this client or `discard`s it, and a host
  /// still running repeats its reply to the next one.
  public func startAndConfigure(_ config: WalrusConfig, projects: [Project]) async throws {
    attachReply = try await withCheckedThrowingContinuation { done in
      channel.submitDelivery("host/attach", params: attachParams, timeout: Self.launchTimeout) { done.resume(with: $0) }
    }
    _ = try await withCheckedThrowingContinuation { (done: CheckedContinuation<JSON, Error>) in
      channel.submit("host/claim", params: claimParams, timeout: Self.launchTimeout, decode: { $0 }) { done.resume(with: $0) }
    }
    watchHost()
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
      configureAsync(config, projects: projects) { error in
        if let error { done.resume(throwing: error) } else { done.resume() }
      }
    }
    if isLost || hostExited { throw SubagentBridgeServer.BridgeError.closed }
  }

  /// The window has taken this client on: bring its chats up to date, and start listening.
  public func activate() {
    guard let batch = attachReply, !closed, !isLost else { return }
    attachReply = nil
    attached(batch)
    startServing()
  }

  /// The host is this window's.
  private func startServing() {
    // Kept on disk while this window owns the host: after a crash or force quit the next launch
    // reattaches through it. It holds the control socket's key, in a 0700 directory, and goes
    // away on an explicit stop or a retired host. A stale sequence only repeats the last notices.
    do { try writeHandoff() } catch {
      NSLog("Walrus could not save the session recovery record: %@", error.localizedDescription)
    }
    let file = InstallerEndpoint.file(for: getpid())
    do {
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let installer = InstallerEndpoint(socket: endpoint.socket,
        token: endpoint.server().token(for: SessionHostEndpoint.installer))
      try PrivateFile.write(JSONEncoder().encode(installer), to: file)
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
          self.channel.connectionLost(error)
          return
        }
      }
    }
  }

  /// The one proof that a lost host is gone: a refused connection or silence isn't.
  private func watchHost() {
    guard let pid = rpc.peerPID ?? startingProcess?.processIdentifier else { return }
    hostPID = pid
    let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
    source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.hostExited = true } }
    hostWatch = source
    source.resume()
    if kill(pid, 0) == -1 && errno == ESRCH { hostExited = true }
  }

  /// Its process hasn't ended, whether or not it answers.
  public var isHostRunning: Bool { hostPID != nil && !hostExited }

  /// Look for the host this client lost, off the main thread, for up to `timeout`.
  public func findHost(timeout: TimeInterval = 10) async -> LostHost {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
      if hostPID == nil || hostExited { return .gone }
      let endpoint = endpoint
      let left = max(0.5, deadline.timeIntervalSinceNow)
      let answered = await Task.detached(priority: .userInitiated) { Self.answers(endpoint, timeout: left) }.value
      if answered { return .answering }
      if Date() >= deadline { return hostExited ? .gone : .silent }
      try? await Task.sleep(for: .milliseconds(200))
    }
  }

  /// Give up this lost link so a new client can take the same host over: what was still on its way
  /// has failed and been applied, and nothing more arrives.
  public func letGo() {
    guard !closed else { return }
    // First, so a request still waiting for its answer fails now rather than after the new client
    // has brought the chats up to date.
    rpc.close()
    channel.settle(timeout: Self.disconnectTimeout)
    disconnect()
  }

  /// This client won't be used. A host it started goes with it, or the next try would leave two;
  /// one it reattached to keeps running, told nothing.
  public func discard() {
    if let startingProcess {
      if startingProcess.isRunning { startingProcess.terminate() }
      if hostPID != nil { try? FileManager.default.removeItem(at: manifest) }
    }
    startingProcess = nil
    if !closed { disconnect() }
  }

  private nonisolated static func answers(_ endpoint: SessionHostEndpoint, timeout: TimeInterval) -> Bool {
    do {
      try ask(endpoint, "host/offers", timeout: timeout)
      return true
    } catch let error as RPCError {
      return error.code == RPCError.methodNotFound  // a host from before host/offers
    } catch { return false }
  }

  /// One request on a connection of its own, dialled once. Over within `timeout`, redials included.
  private nonisolated static func ask(_ endpoint: SessionHostEndpoint, _ method: String, timeout: TimeInterval) throws {
    let probe = connection(endpoint)
    defer { probe.close() }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak probe] in probe?.close() }
    try probe.connect()
    _ = try probe.requestSync(method, timeout: timeout)
  }

  /// "Stop Agents and Quit" with the link lost. One dial and a short wait: a host that is gone or
  /// silent doesn't hold up quitting. It sees this window exit either way.
  public func stopLostHost() {
    guard isHostRunning else { return }
    do {
      try Self.ask(endpoint, "host/quit", timeout: 3)
      try? FileManager.default.removeItem(at: manifest)
    } catch {
      NSLog("walrus: could not stop the lost session host: %@", error.localizedDescription)
    }
  }

  /// Report it once and stop the polling loops; only a new client reattaches.
  private func connectionLost(_ message: String) {
    guard !closed, !isLost else { return }
    isLost = true
    // The synchronous attach drains replies before throwing. Its caller already
    // handles startup failure, as does a reconnect that hasn't reached activate().
    // Starting another reconnect here would race that same recovery.
    guard listening != nil else { return }
    stopPolling()
    onFailure?(message)
  }

  private func stopPolling() {
    listening?.cancel()
    listening = nil
    stopBrowsing()
  }

  private func stopBrowsing() {
    browsing?.cancel()
    browsing = nil
  }

  private func drain() async throws {
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
      startDrain { done.resume(with: $0) }
    }
  }

  /// Queued behind every control issued so far. `resync` asks for every row of those threads.
  package func startDrain(resync: [UUID] = [], _ completion: ((Result<Void, Error>) -> Void)? = nil) {
    guard !closed else { completion?(.success(())); return }
    let params = resync.isEmpty ? [:] : (try? ["resync": JSON.packet(resync)]) ?? [:]
    channel.submitDelivery("host/drain", params: params, timeout: Self.controlTimeout) { [weak self] result in
      if case .success(let batch) = result { self?.apply(batch) }
      completion?(result.map { _ in () })
    }
  }

  /// Long-poll the host for browser calls and answer from `browser`. Calls run concurrently; each
  /// page serializes its own. A host from before the browser rejects the poll, which ends the loop.
  private func startBrowsing() {
    // A failed handoff can report a lost connection before its catch block runs.
    guard browser != nil, !closed, !isLost else { return }
    browsing = Task { [weak self, rpc] in
      while !Task.isCancelled {
        let packet: JSON
        do {
          packet = try await rpc.request("host/browserNext", params: ["wait": 25])
        } catch {
          // The delivery loop reports a dropped connection.
          return
        }
        let envelope = packet.isNull ? nil : try? packet.unpack(BrowserEnvelope.self)
        guard let self, !self.closed, !Task.isCancelled else {
          // Handed over just as polling stopped for an update: answer it, or the agent waits out
          // the whole timeout.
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

  static let restartingReply = BrowserReply.error("Walrus is restarting. Try again in a moment.")

  /// The answer to a request this build can't decode; dropped, the agent would wait for the
  /// timeout. Nil for a poll that simply ended.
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

  private static func configParams(_ config: WalrusConfig, _ projects: [Project]) throws -> [String: JSON] {
    ["config": try .packet(config), "projects": try .packet(projects)]
  }

  /// Launch needs the bridge path, so this one waits (bounded).
  public func configure(_ config: WalrusConfig, projects: [Project]) throws {
    let settings = HostSettings(config, projects)
    guard lastSettings != settings else { return }
    bridgePath = try channel.call("host/config", params: Self.configParams(config, projects),
      timeout: Self.launchTimeout).string ?? ""
    lastSettings = settings
  }

  /// `completion` runs on the main actor once the host applied the change (at once when nothing
  /// changed).
  public func configureAsync(_ config: WalrusConfig, projects: [Project],
    completion: @escaping @MainActor (Error?) -> Void) {
    let settings = HostSettings(config, projects)
    guard lastSettings != settings else { return completion(nil) }
    let params: [String: JSON]
    do { params = try Self.configParams(config, projects) }
    catch { return completion(error) }
    // Assume it lands so an identical change isn't queued twice; a failure sends it again.
    lastSettings = settings
    channel.submit("host/config", params: params, timeout: Self.controlTimeout, decode: { $0 }) { [weak self] result in
      switch result {
      case .success(let path):
        self?.bridgePath = path.string ?? ""
        completion(nil)
      case .failure(let error):
        self?.lastSettings = nil
        completion(error)
      }
    }
  }

  /// Fire-and-forget, behind earlier controls.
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

  /// For work that can take minutes, such as deleting a large checkout. The host answers "pending"
  /// after a moment and is asked again under the same ticket, so other chats' controls go out in
  /// between. An older host ignores the ticket and answers when done.
  private func submitLong(_ method: String, params: [String: JSON],
    completion: @escaping @MainActor (Result<JSON, Error>) -> Void) {
    guard !closed else {
      return completion(.failure(HostControlChannel.NotSent(SubagentBridgeServer.BridgeError.closed)))
    }
    var params = params
    if params["ticket"] == nil { params["ticket"] = .string(UUID().uuidString) }
    channel.submit(method, params: params, timeout: Self.controlTimeout, decode: { $0 }) { result in
      guard case .success(let reply) = result, reply["pending"]?.bool == true else { return completion(result) }
      // Strong: whoever waits for the answer must get one.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
        MainActor.assumeIsolated { self.submitLong(method, params: params, completion: completion) }
      }
    }
  }

  public func index(_ threads: [ThreadInfo]) {
    guard !threads.isEmpty else { return }
    send("host/index") { ["threads": try .packet(threads)] }
  }

  public func cancelSubagentSpawns(_ id: UUID) {
    send("host/cancelSpawns") { ["id": try .packet(id)] }
  }

  /// The task finishes with the host's reply, failed or not, once the agent has exited (older
  /// hosts: once told to stop). Worktree cleanup awaits it, so Git never races an agent still
  /// writing.
  @discardableResult
  public func forget(_ id: UUID) -> Task<Void, Never> {
    pendingPermissions.remove(id)
    let (stopped, finish) = AsyncStream<Void>.makeStream()
    do {
      submitLong("host/delete", params: ["id": try .packet(id)]) { result in
        if case .failure(let error) = result {
          NSLog("walrus: session host host/delete failed: %@", error.localizedDescription)
        }
        finish.finish()
      }
    } catch {
      NSLog("walrus: could not encode session host host/delete: %@", error.localizedDescription)
      finish.finish()
    }
    return Task { for await _ in stopped {} }
  }

  /// Before the window removes a checkout whose threads stay: the host stops `ids`' agents (waiting
  /// for exit), their worktree setups and any running `finish_agent_worktree remove`. With
  /// `requireIdle`, a thread mid-turn is named instead and nothing is stopped. On `.unsupported`
  /// the caller stops the agents itself and must still wait for `CheckoutProcesses`.
  public func prepareWorktreeRemoval(ids: Set<UUID>, requireIdle: Bool) async -> WorktreeRemovalPrep {
    guard !closed, supports(.worktreeControl) else { return .unsupported }
    guard !ids.isEmpty else { return .ready }
    let params: [String: JSON]
    do {
      params = ["ids": try .packet(ids.sorted { $0.uuidString < $1.uuidString }), "requireIdle": .bool(requireIdle)]
    } catch { return .unsupported }
    return await withCheckedContinuation { done in
      submitLong("host/prepareWorktreeRemoval", params: params) { result in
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

  /// Queued, so it sees the index and deletions issued before it.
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

  /// On its own connection, so timing out can't interrupt session controls.
  public func fetchOffers() async throws -> [AgentOffer] {
    let client = Self.connection(endpoint)
    defer { client.close() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak client] in client?.close() }
    return try await client.request("host/offers").unpack([AgentOffer].self)
  }

  /// Have the host learn what `agent` offers if unknown, then return every agent's offers. On its
  /// own connection: starting an agent takes seconds. Nil from an older host.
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

  /// Marks running chats as stopped until `reconnect` settles them.
  public func linkLost(_ mirrors: [ThreadSession], message: String) {
    for case let mirror as HostedThreadSession in mirrors where mirror.isBusy || mirror.isConnected {
      mirror.linkLost(message)
    }
  }

  public func reconnect(_ mirrors: [ThreadSession]) {
    for case let mirror as HostedThreadSession in mirrors { mirror.reconnect(to: self) }
  }

  /// `prepare` runs on the main actor just before the reply's delivery is applied (or `failed` is
  /// called), so a mirror can settle optimistic state; `applied` runs after. The fingerprint of
  /// `shown`, computed on the control queue, lets the host skip identical rows. `params` go beside
  /// the action. Older hosts ignore both.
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
      // `kind` is for this side's log, should the host not answer.
      params = ["thread": try .packet(thread), "action": try .packet(action), "kind": .string(action.name)]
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

  package func settle() { channel.settle(timeout: Self.controlTimeout) }

  /// A delivery not newer than the last applied is a repeat. Only a reattach snapshot resets the
  /// count.
  private func apply(_ batch: SessionDelivery, restoring: Bool = false) {
    // After a lost link the next client asks from `sequence` on, so it gets this one again.
    guard !(closed && isLost) else { return }
    guard restoring || batch.sequence > sequence else { return }
    sequence = batch.sequence
    let waiting = pendingPermissions
    var incomplete: [UUID] = []
    withSessionChanges {
      for change in batch.changes {
        guard let mirror = sessionForDelivery?(change.state.thread) as? HostedThreadSession else { continue }
        if !closed { mirror.move(to: self) }
        patchedRows += change.patches?.count ?? 0
        if !mirror.apply(change, sequence: batch.sequence) { incomplete.append(change.state.thread.id) }
      }
    }
    // An older host doesn't know `resync`.
    if !incomplete.isEmpty, supports(.subagentPatches) { startDrain(resync: incomplete) }
    defer { if batch.installRequested == true { onInstallRequested?() } }
    takeBack(batch.returned ?? [])
    lazy var changed = Set(batch.changes.lazy.map { $0.state.thread.id })
    var checked = Set<UUID>()
    func permission(_ info: ThreadInfo) {
      guard checked.insert(info.id).inserted, !restoring || changed.contains(info.id),
        let mirror = sessionForDelivery?(info) else { return }
      if mirror.permission != nil {
        pendingPermissions.remove(info.id)
        mirror.onNeedsInput?(mirror.thread)
      } else if !changed.contains(info.id) {
        pendingPermissions.insert(info.id)
      }
    }
    // A thread's next state settles the notice, even when no prompt remains.
    // Reattach supplies every live session and may repeat the notice as well.
    if !pendingPermissions.isEmpty {
      for change in batch.changes where pendingPermissions.remove(change.state.thread.id) != nil {
        permission(change.state.thread)
      }
      if restoring { pendingPermissions.removeAll() }
    }
    for event in batch.notices {
      switch event {
      case .permission(let info): permission(info)
      case .error(let info, let message): sessionForDelivery?(info)?.onError?(info, message)
      case .ended(let info, let reason, let reply): onTurnEnd?(info, reason, reply)
      }
    }
    for notice in batch.setupNotices ?? [] { onWorktreeSetupNotice?(notice) }
    for notice in batch.worktreeRemovedNotices ?? [] { onWorktreeRemovedNotice?(notice) }
    // After a crash the host repeats the last batch's notices if the recorded sequence is behind.
    // Save an older host's split notice with its sequence so even a relaunch between deliveries
    // can alert once the prompt arrives. Ordinary token updates don't write the record.
    if (!batch.notices.isEmpty || !(batch.setupNotices ?? []).isEmpty
      || !(batch.worktreeRemovedNotices ?? []).isEmpty || pendingPermissions != waiting), !closed,
      FileManager.default.fileExists(atPath: manifest.path)
    {
      try? writeHandoff()
    }
  }

  /// Nothing is acknowledged here: `ThreadSession.returnsSaved` answers with the ids on disk. Until
  /// then the host keeps the text and offers it again.
  private func takeBack(_ returned: [PromptReturn]) {
    for back in returned {
      sessionForDelivery?(back.thread)?.onPromptsReturned?(back.thread, back.prompts)
    }
  }

  /// Tell the host these are saved in a draft, so it drops its copy. `confirmed` never runs if the
  /// host didn't answer: the next host still has them on file and asks again.
  func acknowledgeReturns(_ ids: [String], confirmed: @escaping @MainActor () -> Void) {
    guard !closed, !ids.isEmpty, supports(.returnReceipts) else { return }
    channel.submit("host/returned", params: ["ids": .array(ids.map { .string($0) })],
      timeout: Self.controlTimeout, decode: { $0 }) { result in
      if case .success = result { confirmed() }
    }
  }

  /// An idle host can still have stopped answering. Probe on a separate connection so
  /// the periodic update check doesn't start a synchronous shutdown against a stuck host.
  /// A negative result delays an update and never revokes ownership of any agent.
  package func readyForIdleCheck(waitForControls: Duration = .zero) async -> Bool {
    // A user-requested restart can give a short drain time to finish. The
    // periodic check skips immediately, and neither blocks delivery or input.
    let deadline = ContinuousClock.now + waitForControls
    func settled() async -> Bool {
      while channel.hasOutstanding {
        guard !closed, !isLost, !Task.isCancelled, .now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(20))
      }
      return !closed && !isLost && !Task.isCancelled
    }
    guard await settled() else { return false }
    let endpoint = endpoint
    let answered = await Task.detached(priority: .utility) { Self.answers(endpoint, timeout: 0.5) }.value
    guard answered else { return false }
    return await settled()
  }

  /// A legacy handoff releases ownership even when it refuses to exit. Publish the recovery record
  /// for that gap and reclaim the same host before resuming controls.
  public func retireIfIdle(mirrorsIdle: @autoclosure () -> Bool) throws -> Bool {
    // This runs on a timer while the user types. Never wait for controls (even a single
    // slow drain), or ask the host synchronously while a mirror already knows it's busy.
    // The next tick can try again. Only the host can confirm it's safe to retire.
    guard !channel.hasOutstanding, mirrorsIdle() else { return false }
    if hostBuild == nil {
      try writeHandoff()
      let preserved = try channel.call("host/handoff", acknowledge: true, timeout: Self.shutdownTimeout)
      if preserved.bool != false {
        try attachAndClaim()
        return false  // still owned: keep the recovery record
      }
    } else {
      guard try channel.call("host/retireIfIdle", acknowledge: true, timeout: Self.shutdownTimeout).bool == true
      else { return false }
    }
    try? FileManager.default.removeItem(at: manifest)
    disconnect()
    return true
  }

  private func writeHandoff() throws {
    let record = SessionHandoff(endpoint: endpoint, sequence: sequence,
      pendingPermissions: pendingPermissions.isEmpty ? nil : pendingPermissions)
    try PrivateFile.write(JSONEncoder().encode(record), to: manifest)
  }

  /// Let this window exit while busy agents keep running (update relaunch or Quit). The host stops
  /// at once if nothing would be lost, otherwise after its grace period. The capability is written
  /// first; on failure the connection stays usable, so AppKit can cancel the termination.
  public func handOff() throws {
    // Controls already issued reach the host before it is released.
    channel.settle(timeout: Self.shutdownTimeout)
    try writeHandoff()
    // First: a poll sent after the host detached would claim calls meant for the relaunched window.
    stopBrowsing()
    do {
      let preserved = try channel.call("host/handoff", acknowledge: true, timeout: Self.shutdownTimeout)
      if preserved.bool == false { try? FileManager.default.removeItem(at: manifest) }
    } catch {
      // Still this window's host: keep a current record in case it crashes later.
      try? writeHandoff()
      startBrowsing()  // the update was called off
      throw error
    }
    disconnect()
  }

  private func disconnect() {
    closed = true
    try? FileManager.default.removeItem(at: InstallerEndpoint.file(for: getpid()))
    stopPolling()
    rpc.close()
  }

  /// A host killed outright never unlinks it, so such a test removes this exact path; a sweep by
  /// name would hit a running Walrus's host.
  package var hostSocketPath: String { endpoint.socket }

  /// Subagent rows that arrived as patches. Tests only.
  package private(set) var patchedRows = 0

  /// Reproduce an older host's split deliveries without racing its observation task. Tests only.
  package func applyPermissionBatch(_ states: [ThreadSession], notices: [ThreadInfo], restoring: Bool = false) {
    apply(SessionDelivery(sequence: sequence + 1, changes: states.map { SessionChange($0, changedRows: nil) },
      notices: notices.map(SessionNotice.permission)), restoring: restoring)
  }

  /// Drop the connection without telling the host, as a crash does. Tests only.
  package func abandon() { disconnect() }

  /// Tests keep a real, sometimes deliberately suspended, host running. Simulate
  /// both a failed transport for later controls and a loss already seen by the UI.
  package func simulateLostConnection() {
    let message = "Simulated disconnect"
    channel.connectionLost(SubagentBridgeServer.BridgeError.connectFailed(message))
    connectionLost(message)
  }

  public func quit() throws {
    guard !closed else { return }
    // Only a host that lists it reads `returns`.
    let returns = supports(.returnReceipts)
    let reply = try channel.call("host/quit", params: returns ? ["returns": true] : [:],
      timeout: Self.shutdownTimeout) {
      // The bare list is also what a window without returns gets.
      if returns, let wide = try? $0.unpack(SessionQuitReply.self) { return wide }
      return SessionQuitReply(threads: try $0.unpack([ThreadInfo].self), returned: nil)
    }
    disconnect()
    // The stopped queues go back to their composers. The host can take no receipt; the next one
    // settles its file.
    takeBack(reply.returned ?? [])
    for info in reply.threads {
      if let s = sessionForDelivery?(info), s.thread != info {
        s.thread = info
        s.onThreadChange?(info)
      }
    }
    // Failing here would report a quit that happened as failed. The next launch drops a leftover
    // record.
    try? FileManager.default.removeItem(at: manifest)
  }

  /// Entry point of the bundled helper. Standard input is used only at bootstrap, so the GUI
  /// disappearing can't close an agent's ACP transport.
  public static func runHelper() throws {
    let parent = getppid()
    guard parent > 1 else { return }
    let boot = try JSONDecoder().decode(SessionHostBootstrap.self, from: FileHandle.standardInput.readDataToEndOfFile())
    Git.configureRemovalRecovery(beside: boot.stateURL)
    let host = try SessionHost(boot, owner: boot.owner ?? parent)
    while !host.finished {
      _ = RunLoop.main.run(mode: .default, before: .distantFuture)
    }
    // Let the bridge writer finish the quit acknowledgement before socket teardown.
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    host.control.stop()
  }
}
