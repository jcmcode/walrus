import CryptoKit
import Darwin
import Foundation

/// Resolved from `WALRUS_BRIDGE_TOKEN`.
public struct SubagentCaller: Hashable, Sendable {
  public let threadID: UUID
  public let depth: Int

  public init(threadID: UUID, depth: Int) {
    self.threadID = threadID
    self.depth = depth
  }
}

/// The connection owns the descriptor until its last I/O returns: shutdown wakes a blocked reader
/// or writer, and only deinit closes.
private final class BridgeConnection: @unchecked Sendable {
  private let fd: Int32
  private let writeLock = NSLock()

  init(_ fd: Int32) {
    self.fd = fd
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
  }

  deinit { Darwin.close(fd) }

  func shutdown() { Darwin.shutdown(fd, SHUT_RDWR) }

  /// The process listening at the other end.
  var peerPID: pid_t? {
    var pid: pid_t = 0
    var size = socklen_t(MemoryLayout<pid_t>.size)
    return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 && pid > 0 ? pid : nil
  }

  func write(_ data: Data) -> Bool {
    withExtendedLifetime(self) {
      writeLock.withLock { writeAll(data) }
    }
  }

  private func writeAll(_ data: Data) -> Bool {
    data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return true }
      var written = 0
      while written < raw.count {
        let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
        if n < 0 {
          if errno == EINTR { continue }
          return false
        }
        if n == 0 { return false }
        written += n
      }
      return true
    }
  }

  func readLines(_ receive: (Data) -> Void) {
    var buffer = LineBuffer()
    var chunk = [UInt8](repeating: 0, count: 16384)
    while true {
      let n = Darwin.read(fd, &chunk, chunk.count)
      if n < 0 && errno == EINTR { continue }
      guard n > 0 else { return }
      for line in buffer.feed(Data(chunk[..<n])) { receive(line) }
    }
  }
}

/// A connection's `read()` parks for its whole life; on the shared global pool, ~90 of them starve
/// it. So one thread per connection.
private func runBlocking(_ name: String, _ body: @escaping @Sendable () -> Void) {
  let thread = Thread(block: body)
  thread.name = name
  thread.qualityOfService = .userInitiated
  thread.start()
}

/// Nil when `path` doesn't fit (`sun_path` must keep its NUL).
private func unixAddress(_ path: String) -> sockaddr_un? {
  var addr = sockaddr_un()
  addr.sun_family = sa_family_t(AF_UNIX)
  let bytes = Array(path.utf8)
  guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
  withUnsafeMutableBytes(of: &addr.sun_path) { raw in
    raw.initializeMemory(as: UInt8.self, repeating: 0)
    for i in 0..<bytes.count { raw[i] = bytes[i] }
  }
  return addr
}

private func withSockaddr(_ addr: sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
  var addr = addr
  return withUnsafePointer(to: &addr) { ptr in
    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
  }
}

/// Local Unix-domain JSON-RPC server through which the `walrus-mcp` stdio shim invokes
/// `SubagentCoordinator`.
///
/// The stable per-user socket path (`/tmp/walrus-<uid>.sock`) and deterministic HMAC-SHA256
/// per-thread tokens, from a `0600` key in `bridge.key`, let live Terminal UI (tmux) sessions
/// reconnect across Walrus restarts.
public final class SubagentBridgeServer: @unchecked Sendable {
  public enum BridgeError: LocalizedError, CustomStringConvertible {
    case pathTooLong(String)
    case socketFailed(String)
    case bindFailed(String)
    case listenFailed(String)
    case connectFailed(String)
    case closed
    /// No answer in time. The caller decides whether the connection is lost.
    case timedOut(String)

    public var description: String {
      switch self {
      case .pathTooLong(let p): return "Bridge socket path too long: \(p)"
      case .socketFailed(let m): return "Bridge socket failed: \(m)"
      case .bindFailed(let m): return "Bridge bind failed: \(m)"
      case .listenFailed(let m): return "Bridge listen failed: \(m)"
      case .connectFailed(let m): return "Bridge connect failed: \(m)"
      case .closed: return "Bridge connection closed"
      case .timedOut(let m): return "No reply to \(m) in time"
      }
    }

    /// Otherwise `localizedDescription` is only "(… BridgeError error 5.)", which names neither the
    /// failure nor the request.
    public var errorDescription: String? { description }
  }

  public var socketPath: String { lock.withLock { boundPath } }
  public var handler: (@Sendable (SubagentCaller, String, JSON) async throws -> JSON)? {
    get { lock.withLock { requestHandler } }
    set { lock.withLock { requestHandler = newValue } }
  }

  private let preferredSocketPath: String
  private let allowPIDFallback: Bool
  private let secretKey: Data
  private let lock = NSLock()
  private var boundPath: String
  private var listener: DispatchSourceRead?
  private var clients: [ObjectIdentifier: BridgeConnection] = [:]
  private var requestHandler: (@Sendable (SubagentCaller, String, JSON) async throws -> JSON)?
  private var tokensBySecret: [String: SubagentCaller] = [:]
  private var secretByThread: [UUID: String] = [:]

  /// `socketPath: nil` uses `Paths.defaultBridgeSocketPath`, with a PID fallback when busy. No
  /// defaults, so callers can't accidentally bind the user's real socket or read
  /// `Paths.bridgeKeyFile`.
  public init(socketPath: String?, secretKey: Data) {
    preferredSocketPath = socketPath ?? Paths.defaultBridgeSocketPath
    boundPath = preferredSocketPath
    allowPIDFallback = socketPath == nil
    self.secretKey = secretKey
  }

  public convenience init(socketPath: String?, keyFileURL: URL) {
    self.init(socketPath: socketPath, secretKey: Self.loadOrCreateKey(at: keyFileURL))
  }

  /// For isolated runs that must not read or create `bridge.key`.
  public static func randomKey() -> Data {
    var rng = SystemRandomNumberGenerator()
    return Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &rng) })
  }

  deinit { stop() }

  public var isRunning: Bool { lock.withLock { listener != nil } }

  /// Per-thread token derived from `secretKey`, so it survives a restart only with the same key.
  public func token(for threadID: UUID) -> String {
    let mac = HMAC<SHA256>.authenticationCode(
      for: Data(threadID.uuidString.lowercased().utf8), using: SymmetricKey(data: secretKey))
    // Not `String(format:)`: a host makes one of these for every thread as Walrus launches.
    return mac.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
  }

  @discardableResult
  public func register(threadID: UUID, depth: Int) -> String {
    lock.withLock {
      let secret = secretByThread[threadID] ?? token(for: threadID)
      secretByThread[threadID] = secret
      tokensBySecret[secret] = SubagentCaller(threadID: threadID, depth: depth)
      return secret
    }
  }

  public func unregister(threadID: UUID) {
    lock.withLock {
      if let secret = secretByThread.removeValue(forKey: threadID) { tokensBySecret.removeValue(forKey: secret) }
    }
  }

  /// The ACP `McpServerStdio` entry for `session/new` / `session/load`.
  public func mcpServerConfig(for threadID: UUID, depth: Int, helperExecutable: String) -> JSON {
    let tok = register(threadID: threadID, depth: depth)
    return [
      "name": "walrus",
      "command": .string(helperExecutable),
      "args": [],
      "env": [
        ["name": "WALRUS_BRIDGE_SOCK", "value": .string(socketPath)],
        ["name": "WALRUS_BRIDGE_TOKEN", "value": .string(tok)],
      ],
    ]
  }

  public func start() throws {
    lock.lock()
    defer { lock.unlock() }
    guard listener == nil else { return }

    var targetPath = preferredSocketPath
    if allowPIDFallback && Self.isSocketActivelyListening(targetPath) {
      let tag = String(UUID().uuidString.prefix(6)).lowercased()
      targetPath = "/tmp/walrus-\(getuid())-\(getpid())-\(tag).sock"
    }

    guard let addr = unixAddress(targetPath) else { throw BridgeError.pathTooLong(targetPath) }

    unlink(targetPath)
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw BridgeError.socketFailed(Self.errnoString()) }
    // Read the reason before `close` can change errno.
    func failed(_ error: BridgeError) -> BridgeError {
      Darwin.close(fd)
      return error
    }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw failed(.socketFailed(Self.errnoString())) }
    guard withSockaddr(addr, { Darwin.bind(fd, $0, $1) }) == 0 else { throw failed(.bindFailed(Self.errnoString())) }
    chmod(targetPath, 0o600)
    // The system maximum: a Unix socket refuses `connect` once the backlog is full, and every
    // walrus-mcp reconnects at once when a session host starts. 32 was too few on a slow runner
    // (`subagents.bridge.connections`).
    guard Darwin.listen(fd, SOMAXCONN) == 0 else {
      let error = failed(.listenFailed(Self.errnoString()))
      unlink(targetPath)
      throw error
    }

    // A cancelled source finishes its accept callback before closing this listener, so the fd
    // identifies this run even across an immediate stop and start.
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
    source.setEventHandler { [weak self] in self?.acceptClients(on: fd) }
    source.setCancelHandler { Darwin.close(fd) }
    boundPath = targetPath
    listener = source
    source.resume()
  }

  public func stop() {
    lock.withLock {
      guard let source = listener else { return }
      listener = nil
      source.cancel()
      unlink(boundPath)
      for client in clients.values { client.shutdown() }
      clients.removeAll()
    }
  }

  private func acceptClients(on fd: Int32) {
    while true {
      let accepted = Darwin.accept(fd, nil, nil)
      if accepted < 0 && errno == EINTR { continue }
      guard accepted >= 0 else { return }
      let client = BridgeConnection(accepted)
      // Darwin can inherit O_NONBLOCK from the listening socket, but each client has a blocking
      // reader.
      guard fcntl(accepted, F_SETFL, 0) == 0 else { continue }
      let registered = lock.withLock {
        guard listener?.handle == UInt(fd) else { return false }
        clients[ObjectIdentifier(client)] = client
        return true
      }
      guard registered else { return }

      runBlocking("walrus.bridge.server-conn") { [weak self] in
        client.readLines { line in self?.handleLine(line, from: client) }
        client.shutdown()
        guard let self else { return }
        _ = self.lock.withLock { self.clients.removeValue(forKey: ObjectIdentifier(client)) }
      }
    }
  }

  private func handleLine(_ data: Data, from client: BridgeConnection) {
    let send: @Sendable (RPCMessage) -> Void = { [weak client] message in
      _ = client?.write(message.line)
    }
    guard let msg = RPCMessage.parse(data) else {
      return send(.response(id: .int(0), result: nil, error: RPCError(code: -32700, message: "Invalid JSON-RPC")))
    }
    let id: RPCID?
    let method: String
    let params: JSON
    switch msg {
    case .request(let rid, let m, let p): (id, method, params) = (rid, m, p)
    case .notification(let m, let p): (id, method, params) = (nil, m, p)
    case .response: return
    }
    // Notifications get no reply, not even an error.
    let fail: @Sendable (RPCError) -> Void = { error in
      if let id { send(.response(id: id, result: nil, error: error)) }
    }
    let (active, caller, handler) = lock.withLock {
      (clients[ObjectIdentifier(client)] != nil,
       params["token"]?.string.flatMap { tokensBySecret[$0] }, requestHandler)
    }
    guard active else { return }
    guard let caller else { return fail(RPCError(code: -32001, message: "Unauthorized bridge token")) }
    guard let handler else {
      return fail(RPCError.failed("Bridge handler not ready"))
    }
    Task {
      do {
        let result = try await handler(caller, method, params)
        if let id { send(.response(id: id, result: result, error: nil)) }
      } catch let err as RPCError {
        fail(err)
      } catch {
        fail(RPCError.failed(errorText(error)))
      }
    }
  }

  private static func isSocketActivelyListening(_ path: String) -> Bool {
    guard FileManager.default.fileExists(atPath: path), let addr = unixAddress(path) else { return false }
    let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard sock >= 0 else { return false }
    defer { Darwin.close(sock) }
    return withSockaddr(addr) { Darwin.connect(sock, $0, $1) } == 0
  }

  private static func loadOrCreateKey(at url: URL) -> Data {
    do {
      if let existing = try PrivateFile.read(url) {
        guard existing.count >= 32 else { throw CocoaError(.fileReadCorruptFile) }
        return Data(existing.prefix(32))
      }
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let bytes = randomKey()
      try PrivateFile.write(bytes, to: url, replacing: false)
      return bytes
    } catch POSIXError.EEXIST {
      // Another process may have published the first key. Both must use the same one.
      if let existing = try? PrivateFile.read(url), existing.count >= 32 { return Data(existing.prefix(32)) }
    } catch {
      // Leave unreadable or non-private files untouched.
    }
    NSLog("walrus: could not use private bridge.key, using a temporary key for this run")
    return randomKey()
  }

  fileprivate static func errnoString() -> String { String(cString: strerror(errno)) }
}

/// Private (`0700`) temp directory for an isolated bridge socket and staged files. Under `/tmp` so
/// the socket path stays below `sun_path`'s 104-byte limit.
public struct IsolatedBridgeDir: Sendable {
  public let directory: URL
  public var socketPath: String { directory.appendingPathComponent("bridge.sock").path }
  public var stagingDir: URL { directory.appendingPathComponent("sessions") }

  public init(prefix: String = "walrus-iso") throws {
    let tag = String(UUID().uuidString.prefix(8)).lowercased()
    let dir = URL(fileURLWithPath: "/tmp/\(prefix)-\(getpid())-\(tag)")
    try FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    directory = dir
  }

  public func cleanup() {
    try? FileManager.default.removeItem(at: directory)
  }
}

/// Thread-safe client of `SubagentBridgeServer`, for `walrus-mcp` and tests. Supports concurrent
/// requests on one socket and reconnects if Walrus restarts while a tmux TUI is open.
public final class SubagentBridgeClient: @unchecked Sendable {
  private let socketPath: String
  private let token: String
  private let lock = NSLock()
  /// A single caller dials. Closing a connection never waits for the dial lock.
  private let connectLock = NSLock()
  private var connection: BridgeConnection?
  private var nextID: Int = 1
  private var pending: [RPCID: (Result<JSON, Error>) -> Void] = [:]
  private var permanentlyClosed = false

  public init(socketPath: String, token: String) {
    self.socketPath = socketPath
    self.token = token
  }

  deinit { close() }

  public func connect() throws { _ = try connectOnce() }

  /// The process last connected to, kept after the connection drops.
  var peerPID: pid_t? { lock.withLock { lastPeer } }
  private var lastPeer: pid_t?

  private func connectOnce() throws -> BridgeConnection {
    connectLock.lock()
    defer { connectLock.unlock() }
    let current = try lock.withLock {
      guard !permanentlyClosed else { throw SubagentBridgeServer.BridgeError.closed }
      return connection
    }
    if let current { return current }

    guard let addr = unixAddress(socketPath) else { throw SubagentBridgeServer.BridgeError.pathTooLong(socketPath) }

    let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard sock >= 0 else {
      throw SubagentBridgeServer.BridgeError.socketFailed(SubagentBridgeServer.errnoString())
    }
    let client = BridgeConnection(sock)
    guard withSockaddr(addr, { Darwin.connect(sock, $0, $1) }) == 0 else {
      throw SubagentBridgeServer.BridgeError.connectFailed(SubagentBridgeServer.errnoString())
    }

    try lock.withLock {
      guard !permanentlyClosed else { throw SubagentBridgeServer.BridgeError.closed }
      connection = client
      lastPeer = client.peerPID ?? lastPeer
    }
    runBlocking("walrus.bridge.client-conn") { [weak self] in
      client.readLines { line in self?.receive(line, from: client) }
      self?.dropConnection(client)
    }
    return client
  }

  /// A restarting server gets a short reconnection window. Explicit close is permanent.
  private func ensureConnected() throws -> BridgeConnection {
    let deadline = Date().addingTimeInterval(5)
    // Launch waits here for a host it just started, which takes a few dozen milliseconds.
    var pause: UInt32 = 5_000
    while true {
      do {
        return try connectOnce()
      } catch SubagentBridgeServer.BridgeError.closed {
        throw SubagentBridgeServer.BridgeError.closed
      } catch {
        if Date() >= deadline { throw error }
        usleep(pause)
        pause = min(pause * 2, 150_000)
      }
    }
  }

  private func dropConnection(_ client: BridgeConnection) {
    lock.lock()
    guard connection === client else { lock.unlock(); return }
    client.shutdown()
    connection = nil
    let waiters = pending
    pending.removeAll()
    lock.unlock()

    for cb in waiters.values { cb(.failure(SubagentBridgeServer.BridgeError.closed)) }
  }

  public func close() {
    let client = lock.withLock {
      permanentlyClosed = true
      return connection
    }
    if let client { dropConnection(client) }
  }

  /// Every pending request (long polls included) fails with `.closed`, and the next one dials
  /// again. For a peer that stopped answering, so its waiters learn the link is gone.
  public func dropCurrentConnection() {
    if let client = lock.withLock({ connection }) { dropConnection(client) }
  }

  /// Safe to call concurrently. Reconnects if the socket dropped before writing. `timeout` bounds
  /// the wait for the reply (nil: as long as the connection lasts); a timed-out request is
  /// forgotten and its late reply dropped, but the connection stays. `keepWaiting` is asked each
  /// time `timeout` passes; true waits as long again for the same reply.
  public func requestSync(
    _ method: String, params: [String: JSON] = [:], retryOnDrop: Bool = false,
    timeout: TimeInterval? = nil, keepWaiting: (() -> Bool)? = nil
  ) throws -> JSON {
    for attempt in 0..<2 {
      let client = try ensureConnected()
      let sem = DispatchSemaphore(value: 0)
      var outcome: Result<JSON, Error> = .failure(SubagentBridgeServer.BridgeError.closed)
      var fullParams = params
      fullParams["token"] = .string(token)

      lock.lock()
      guard !permanentlyClosed, connection === client else {
        lock.unlock()
        if attempt == 0 { continue }
        throw SubagentBridgeServer.BridgeError.closed
      }
      let id = RPCID.int(nextID)
      nextID += 1
      pending[id] = { res in
        outcome = res
        sem.signal()
      }
      lock.unlock()

      let data = RPCMessage.request(id: id, method: method, params: .object(fullParams)).line
      if !client.write(data) {
        dropConnection(client)
        if attempt == 0 { continue }
        throw SubagentBridgeServer.BridgeError.closed
      }

      if let timeout {
        var late = sem.wait(timeout: .now() + timeout) == .timedOut
        while late, let keepWaiting, keepWaiting() { late = sem.wait(timeout: .now() + timeout) == .timedOut }
        if late {
          // Unless the reply raced in, nobody will signal now.
          let forgotten = lock.withLock { pending.removeValue(forKey: id) != nil }
          if forgotten { throw SubagentBridgeServer.BridgeError.timedOut(method) }
          sem.wait()
        }
      } else {
        sem.wait()
      }
      switch outcome {
      case .success(let val): return val
      case .failure(SubagentBridgeServer.BridgeError.closed) where retryOnDrop && attempt == 0: continue
      case .failure(let err): throw err
      }
    }
    throw SubagentBridgeServer.BridgeError.closed
  }

  public func request(_ method: String, params: [String: JSON] = [:]) async throws -> JSON {
    try await withCheckedThrowingContinuation { cont in
      // requestSync parks until the reply (a long poll can take 25 s), so it gets its own thread.
      runBlocking("walrus.bridge.request") { [self] in
        cont.resume(with: Result { try self.requestSync(method, params: params) })
      }
    }
  }

  private func receive(_ line: Data, from client: BridgeConnection) {
    guard case .response(let id, let result, let error) = RPCMessage.parse(line) else { return }
    let cb = lock.withLock { connection === client ? pending.removeValue(forKey: id) : nil }
    cb?(error.map { .failure($0) } ?? .success(result ?? .null))
  }
}
