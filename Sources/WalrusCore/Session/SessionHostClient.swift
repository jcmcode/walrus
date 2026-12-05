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

/// The stream and an overlapping control must acknowledge the same delivery. Queue
/// the read immediately so either caller can consume it without asking the host twice.
private final class PendingSessionDrain {
  private let queue: DispatchQueue
  /// Assigned by the first block on the serial queue, before any reader can enter it.
  private var result: Result<SessionDelivery, Error>!

  init(on queue: DispatchQueue, rpc: SubagentBridgeClient, after sequence: Int) {
    self.queue = queue
    queue.async {
      self.result = Result {
        try rpc.requestSync("host/drain", params: ["after": .int(sequence)]).unpack(SessionDelivery.self)
      }
    }
  }

  func wait() async {
    await withCheckedContinuation { continuation in
      queue.async { continuation.resume() }
    }
  }

  func delivery() throws -> SessionDelivery {
    try queue.sync { try result.get() }
  }
}

/// The foreground app is the only consumer. Controls and delivery acknowledgements are
/// ordered on the main actor, while the idle wait holds no UI thread or store lock.
@MainActor
public final class SessionHostClient {
  private let endpoint: SessionHostEndpoint
  private let rpc: SubagentBridgeClient
  private let manifest: URL
  private let guiBuild: String?
  private var startingProcess: Process?
  private var sequence: Int
  private var listening: Task<Void, Never>?
  private let drainQueue = DispatchQueue(label: "walrus.host.delivery", qos: .userInitiated)
  private var pendingDrain: PendingSessionDrain?
  private var browsing: Task<Void, Never>?
  public private(set) var closed = false
  private var lastConfig: WalrusConfig?
  private var projectPaths: [UUID: String] = [:]
  public private(set) var bridgePath = ""
  package private(set) var hostBuild: String?
  public var isStale: Bool {
    guard let guiBuild, !guiBuild.isEmpty, guiBuild != "dev" else { return false }
    return hostBuild != guiBuild
  }
  public var sessionForDelivery: ((ThreadInfo) -> ThreadSession?)?
  public var onTurnEnd: ((ThreadInfo, String?, String?) -> Void)?
  public var onInstallRequested: (() -> Void)?
  public var onFailure: ((String) -> Void)?
  /// Hosts the browser pages. The host forwards each `browser_*` call it has authenticated.
  public var browser: (any BrowserDriver)?
  /// How long busy agents keep running after the window quits or dies.
  public static var agentGrace: TimeInterval { SessionHost.defaultGrace }
  /// The process the host watches as its window.
  private let ownerPID: pid_t

  /// Only tests pass `grace` (how long a host keeps busy agents running with no window,
  /// `SessionHost.defaultGrace` otherwise) and `owner` (a stand-in process to kill, playing
  /// a crashed window, instead of this one).
  public init(helper: URL, store: Store, handoffs: URL, bridgePath: String? = nil,
    guiBuild: String? = nil, recoverHandoff: Bool = true, grace: TimeInterval? = nil,
    owner: pid_t? = nil) throws {
    self.guiBuild = guiBuild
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
          _ = try probe.requestSync("host/offers")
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
    rpc = Self.connection(endpoint)
    if recovered == nil {
      let input = Pipe()
      let child = Process()
      child.executableURL = helper
      child.arguments = ["--session-host"]
      child.standardInput = input
      child.standardOutput = FileHandle.nullDevice
      child.standardError = FileHandle.standardError
      let boot = SessionHostBootstrap(endpoint: endpoint, stateURL: store.stateURL, threadsDir: store.threadsDir,
        bridgePath: bridgePath, hostBuild: guiBuild, grace: grace, owner: owner)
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

  private func attachAndClaim() throws {
    let batch = try rpc.requestSync("host/attach", params: [
      "version": 1, "pid": .int(Int(ownerPID)), "after": .int(sequence)]).unpack(SessionDelivery.self)
    hostBuild = batch.hostBuild
    apply(batch)
    _ = try rpc.requestSync("host/claim", params: ["pid": .int(Int(ownerPID))])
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
            self.startDrain()
            await self.pendingDrain?.wait()
            guard !self.closed, !Task.isCancelled else { return }
            try self.consumePendingDrain()
          }
        } catch {
          guard let self, !self.closed, !Task.isCancelled else { return }
          self.pendingDrain = nil
          self.onFailure?(error.localizedDescription)
          return
        }
      }
    }
  }

  package func startDrain() {
    guard !closed, pendingDrain == nil else { return }
    pendingDrain = PendingSessionDrain(on: drainQueue, rpc: rpc, after: sequence)
  }

  private func consumePendingDrain() throws {
    guard let drain = pendingDrain else { return }
    let batch = try drain.delivery()
    pendingDrain = nil
    if batch.sequence > sequence { apply(batch) }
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

  public func configure(_ config: WalrusConfig, projects: [Project]) throws {
    let paths = Dictionary(projects.map { ($0.id, $0.path) }, uniquingKeysWith: { first, _ in first })
    guard lastConfig != config || projectPaths != paths else { return }
    bridgePath = try rpc.requestSync("host/config", params: ["config": try .packet(config),
      "projects": try .packet(projects)]).string ?? ""
    lastConfig = config
    projectPaths = paths
  }

  public func index(_ threads: [ThreadInfo]) throws {
    guard !closed, !threads.isEmpty else { return }
    _ = try rpc.requestSync("host/index", params: ["threads": try .packet(threads)])
  }

  public func cancelSubagentSpawns(_ id: UUID) throws {
    _ = try rpc.requestSync("host/cancelSpawns", params: ["id": try .packet(id)])
  }

  public func forget(_ id: UUID) throws {
    _ = try rpc.requestSync("host/delete", params: ["id": try .packet(id)])
  }

  public func tui(_ command: String, thread: ThreadInfo) throws -> String {
    try rpc.requestSync("host/tui", params: ["command": .string(command), "thread": try .packet(thread)]).string ?? command
  }

  public func tui(_ command: String, thread: ThreadInfo) async throws -> String {
    try await rpc.request("host/tui", params: ["command": .string(command), "thread": try .packet(thread),
      "requireExisting": true]).string ?? command
  }

  public func offers() throws -> [AgentOffer] { try rpc.requestSync("host/offers").unpack([AgentOffer].self) }
  /// The same without blocking the main actor: the request waits on a background queue, so a
  /// stalled host leaves the caller's cached offers in place instead of freezing the UI.
  public func offersAsync() async throws -> [AgentOffer] {
    try await rpc.request("host/offers").unpack([AgentOffer].self)
  }

  /// Give the sheet a bounded wait on its own connection so timing out can't interrupt session controls.
  public func fetchOffers() async throws -> [AgentOffer] {
    let client = Self.connection(endpoint)
    defer { client.close() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak client] in client?.close() }
    return try await client.request("host/offers").unpack([AgentOffer].self)
  }

  public func session(_ thread: ThreadInfo, spec: AgentSpec, cached: [ChatItem]) -> ThreadSession {
    HostedThreadSession(thread: thread, spec: spec, cached: cached, client: self)
  }

  public func reconnect(_ mirrors: [ThreadSession]) {
    for case let mirror as HostedThreadSession in mirrors { mirror.reconnect(to: self) }
  }

  func perform(_ action: SessionAction, thread: ThreadInfo) throws {
    try consumePendingDrain()
    apply(try rpc.requestSync("host/action", params: ["thread": try .packet(thread),
      "action": try .packet(action), "after": .int(sequence)]).unpack(SessionDelivery.self))
  }

  private func apply(_ batch: SessionDelivery) {
    sequence = batch.sequence
    // After a crash the next launch reattaches with the recorded sequence, and the host
    // repeats the last batch's notices if that is behind. Keep it current when there are
    // notices to repeat (rare: turn ends, permissions, errors) rather than on every token.
    if !batch.notices.isEmpty, !closed, FileManager.default.fileExists(atPath: manifest.path) {
      try? writeHandoff()
    }
    for change in batch.changes {
      (sessionForDelivery?(change.state.thread) as? HostedThreadSession)?.apply(change)
    }
    defer { if batch.installRequested == true { onInstallRequested?() } }
    for event in batch.notices {
      switch event {
      case .permission(let info): sessionForDelivery?(info)?.onNeedsInput?(info)
      case .error(let info, let message): sessionForDelivery?(info)?.onError?(info, message)
      case .ended(let info, let reason, let reply): onTurnEnd?(info, reason, reply)
      }
    }
  }

  /// A legacy handoff releases ownership even when it refuses to exit. Publish the
  /// recovery record for that gap and reclaim the same host before resuming GUI controls.
  public func retireIfIdle(mirrorsIdle: @autoclosure () -> Bool) throws -> Bool {
    let after = ["after": JSON.int(sequence)]
    if hostBuild == nil {
      guard mirrorsIdle() else { return false }
      try writeHandoff()
      let preserved = try rpc.requestSync("host/handoff", params: after)
      if preserved.bool != false {
        try attachAndClaim()
        return false  // still owned: keep the recovery record written above
      }
      try? FileManager.default.removeItem(at: manifest)
    } else {
      guard try rpc.requestSync("host/retireIfIdle", params: after).bool == true else { return false }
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
    try writeHandoff()
    // Stop polling for browser calls first: this window is about to exit, and a poll sent
    // after the host detached it would claim calls meant for the relaunched window.
    browsing?.cancel()
    browsing = nil
    do {
      let preserved = try rpc.requestSync("host/handoff", params: ["after": .int(sequence)])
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
    pendingDrain = nil
    browsing?.cancel()
    browsing = nil
    rpc.close()
  }

  /// Drop the connection without telling the host, as a crash does. Tests only.
  package func abandon() { disconnect() }

  /// Stop every agent now (Quit's "Stop Agents" choice, or retiring a host).
  public func quit() throws {
    guard !closed else { return }
    let threads = try rpc.requestSync("host/quit").unpack([ThreadInfo].self)
    disconnect()
    for info in threads {
      if let s = sessionForDelivery?(info), s.thread != info {
        s.thread = info
        s.onThreadChange?(info)
      }
    }
    if FileManager.default.fileExists(atPath: manifest.path) { try FileManager.default.removeItem(at: manifest) }
  }

  /// Entry point of the bundled helper. Its standard input is used only at bootstrap,
  /// so the GUI disappearing cannot close an agent's ACP transport.
  public static func runHelper() throws {
    let parent = getppid()
    guard parent > 1 else { return }
    let boot = try JSONDecoder().decode(SessionHostBootstrap.self, from: FileHandle.standardInput.readDataToEndOfFile())
    let host = try SessionHost(boot, owner: boot.owner ?? parent)
    while !host.finished {
      _ = RunLoop.main.run(mode: .default, before: .distantFuture)
    }
    // Let the bridge writer finish the explicit quit acknowledgement before socket teardown.
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    host.control.stop()
  }
}
