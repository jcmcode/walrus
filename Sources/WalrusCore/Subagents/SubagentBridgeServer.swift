import CryptoKit
import Darwin
import Foundation

/// Authenticated caller identity resolved from `WALRUS_BRIDGE_TOKEN`.
public struct SubagentCaller: Hashable, Sendable {
  public let threadID: UUID
  public let depth: Int

  public init(threadID: UUID, depth: Int) {
    self.threadID = threadID
    self.depth = depth
  }
}

/// The descriptor stays owned by this connection until its last I/O operation returns.
/// Shutdown wakes a blocked reader or writer. Only deinit closes the descriptor.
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

/// Local Unix-domain JSON-RPC server hosted by Walrus so the `walrus-mcp` stdio
/// shim (spawned by ACP sessions and Terminal UI sessions) can invoke `SubagentCoordinator`.
///
/// Uses a stable per-user socket path (`/tmp/walrus-<uid>.sock`) and deterministic
/// HMAC-SHA256 per-thread tokens derived from a `0600` key in `bridge.key` so live
/// Terminal UI (tmux) sessions automatically reconnect across Walrus app restarts.
public final class SubagentBridgeServer: @unchecked Sendable {
  public enum BridgeError: Error, CustomStringConvertible {
    case pathTooLong(String)
    case socketFailed(String)
    case bindFailed(String)
    case listenFailed(String)
    case connectFailed(String)
    case closed
    /// A request got no answer in time. The caller decides whether the connection is lost.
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

  public init(
    socketPath: String? = nil,
    secretKey: Data? = nil,
    keyFileURL: URL? = nil
  ) {
    if let socketPath {
      self.preferredSocketPath = socketPath
      self.boundPath = socketPath
      self.allowPIDFallback = false
    } else {
      let path = Paths.defaultBridgeSocketPath
      self.preferredSocketPath = path
      self.boundPath = path
      self.allowPIDFallback = true
    }
    if let secretKey {
      self.secretKey = secretKey
    } else {
      self.secretKey = Self.loadOrCreateKey(at: keyFileURL ?? Paths.bridgeKeyFile)
    }
  }

  deinit {
    stop()
  }

  public var isRunning: Bool {
    lock.withLock { listener != nil }
  }

  /// Deterministic per-thread token derived from `secretKey`. Survives app restarts.
  public func token(for threadID: UUID) -> String {
    let key = SymmetricKey(data: secretKey)
    let mac = HMAC<SHA256>.authenticationCode(
      for: Data(threadID.uuidString.lowercased().utf8), using: key)
    return mac.map { String(format: "%02x", $0) }.joined()
  }

  /// Register (or update) a thread's session token for MCP bridge auth.
  @discardableResult
  public func register(threadID: UUID, depth: Int) -> String {
    lock.lock()
    defer { lock.unlock() }
    let caller = SubagentCaller(threadID: threadID, depth: depth)
    let secret = secretByThread[threadID] ?? token(for: threadID)
    secretByThread[threadID] = secret
    tokensBySecret[secret] = caller
    return secret
  }

  public func unregister(threadID: UUID) {
    lock.lock()
    defer { lock.unlock() }
    if let secret = secretByThread.removeValue(forKey: threadID) {
      tokensBySecret.removeValue(forKey: secret)
    }
  }

  /// Build the ACP `McpServerStdio` entry passed in `session/new` / `session/load`.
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

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(targetPath.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    guard pathBytes.count < maxLen else { throw BridgeError.pathTooLong(targetPath) }

    unlink(targetPath)
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw BridgeError.socketFailed(Self.errnoString()) }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
      let err = Self.errnoString()
      Darwin.close(fd)
      throw BridgeError.socketFailed(err)
    }

    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
      raw.initializeMemory(as: UInt8.self, repeating: 0)
      for i in 0..<pathBytes.count { raw[i] = pathBytes[i] }
    }
    let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
    let bound = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd, $0, addrLen)
      }
    }
    guard bound == 0 else {
      let err = Self.errnoString()
      Darwin.close(fd)
      throw BridgeError.bindFailed(err)
    }
    chmod(targetPath, 0o600)
    guard Darwin.listen(fd, 32) == 0 else {
      let err = Self.errnoString()
      Darwin.close(fd)
      unlink(targetPath)
      throw BridgeError.listenFailed(err)
    }

    // A cancelled source finishes its accept callback before closing this listener.
    // Its fd therefore identifies this run even during a stop followed immediately by start.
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
      // Darwin can inherit O_NONBLOCK from the listening socket. Each client has a blocking reader.
      guard fcntl(accepted, F_SETFL, 0) == 0 else { continue }
      let registered = lock.withLock {
        guard listener?.handle == UInt(fd) else { return false }
        clients[ObjectIdentifier(client)] = client
        return true
      }
      guard registered else { return }

      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        client.readLines { line in self?.handleLine(line, from: client) }
        client.shutdown()
        self?.removeClient(client)
      }
    }
  }

  private func removeClient(_ client: BridgeConnection) {
    _ = lock.withLock { clients.removeValue(forKey: ObjectIdentifier(client)) }
  }

  private func handleLine(_ data: Data, from client: BridgeConnection) {
    let send: @Sendable (RPCMessage) -> Void = { [weak client] message in
      _ = client?.write(message.line)
    }
    guard let msg = RPCMessage.parse(data) else {
      send(
        .response(
          id: .int(0), result: nil,
          error: RPCError(code: -32700, message: "Invalid JSON-RPC")))
      return
    }
    let id: RPCID?
    let method: String
    let params: JSON
    switch msg {
    case .request(let rid, let m, let p):
      id = rid
      method = m
      params = p
    case .notification(let m, let p):
      id = nil
      method = m
      params = p
    case .response:
      return
    }
    let (active, caller, handler) = lock.withLock {
      (clients[ObjectIdentifier(client)] != nil,
       params["token"]?.string.flatMap { tokensBySecret[$0] }, requestHandler)
    }
    guard active else { return }
    guard let caller else {
      if let id {
        send(
          .response(
            id: id, result: nil,
            error: RPCError(code: -32001, message: "Unauthorized bridge token")))
      }
      return
    }
    guard let handler else {
      if let id {
        send(
          .response(
            id: id, result: nil,
            error: RPCError(code: RPCError.internalError, message: "Bridge handler not ready")))
      }
      return
    }
    Task {
      do {
        let result = try await handler(caller, method, params)
        if let id { send(.response(id: id, result: result, error: nil)) }
      } catch let err as RPCError {
        if let id { send(.response(id: id, result: nil, error: err)) }
      } catch {
        if let id {
          send(
            .response(
              id: id, result: nil,
              error: RPCError(code: RPCError.internalError, message: error.localizedDescription)))
        }
      }
    }
  }

  private static func isSocketActivelyListening(_ path: String) -> Bool {
    guard FileManager.default.fileExists(atPath: path) else { return false }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
    let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard sock >= 0 else { return false }
    defer { Darwin.close(sock) }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
      raw.initializeMemory(as: UInt8.self, repeating: 0)
      for i in 0..<pathBytes.count { raw[i] = pathBytes[i] }
    }
    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    let rc = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(sock, $0, len)
      }
    }
    return rc == 0
  }

  private static func loadOrCreateKey(at url: URL) -> Data {
    if let existing = try? Data(contentsOf: url), existing.count >= 32 {
      return Data(existing.prefix(32))
    }
    var rng = SystemRandomNumberGenerator()
    let bytes = Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &rng) })
    try? FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? bytes.write(to: url, options: .atomic)
    chmod(url.path, 0o600)
    return bytes
  }

  fileprivate static func errnoString() -> String {
    String(cString: strerror(errno))
  }
}

/// Thread-safe Unix-domain JSON-RPC client used by `walrus-mcp` (and tests) to talk
/// to `SubagentBridgeServer`. Supports concurrent in-flight requests on one socket and
/// transparent reconnection if Walrus restarts while a tmux TUI is still open.
public final class SubagentBridgeClient: @unchecked Sendable {
  private let socketPath: String
  private let token: String
  private let lock = NSLock()
  /// A single caller dials. Closing a connection never needs to wait for the dial lock.
  private let connectLock = NSLock()
  private var connection: BridgeConnection?
  private var nextID: Int = 1
  private var pending: [RPCID: (Result<JSON, Error>) -> Void] = [:]
  private var permanentlyClosed = false

  public init(socketPath: String, token: String) {
    self.socketPath = socketPath
    self.token = token
  }

  deinit {
    close()
  }

  public func connect() throws {
    _ = try connectOnce()
  }

  private func connectOnce() throws -> BridgeConnection {
    connectLock.lock()
    defer { connectLock.unlock() }
    let current = try lock.withLock {
      guard !permanentlyClosed else { throw SubagentBridgeServer.BridgeError.closed }
      return connection
    }
    if let current { return current }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    guard pathBytes.count < maxLen else {
      throw SubagentBridgeServer.BridgeError.pathTooLong(socketPath)
    }

    let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard sock >= 0 else {
      throw SubagentBridgeServer.BridgeError.socketFailed(SubagentBridgeServer.errnoString())
    }
    let client = BridgeConnection(sock)

    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
      raw.initializeMemory(as: UInt8.self, repeating: 0)
      for i in 0..<pathBytes.count { raw[i] = pathBytes[i] }
    }
    let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
    let rc = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(sock, $0, addrLen)
      }
    }
    guard rc == 0 else {
      throw SubagentBridgeServer.BridgeError.connectFailed(SubagentBridgeServer.errnoString())
    }

    try lock.withLock {
      guard !permanentlyClosed else { throw SubagentBridgeServer.BridgeError.closed }
      connection = client
    }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      client.readLines { line in self?.receive(line, from: client) }
      self?.dropConnection(client)
    }
    return client
  }

  /// A restarting server gets a short reconnection window. Explicit close is permanent.
  private func ensureConnected(maxWait: TimeInterval = 5.0) throws -> BridgeConnection {
    let deadline = Date().addingTimeInterval(maxWait)
    while true {
      do {
        return try connectOnce()
      } catch SubagentBridgeServer.BridgeError.closed {
        throw SubagentBridgeServer.BridgeError.closed
      } catch {
        if Date() >= deadline { throw error }
        usleep(150_000)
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

  /// Drop the current connection without closing the client: every pending request (a
  /// long poll included) fails with `.closed`, and the next request dials again. Used when
  /// a peer stops answering, so callers waiting on it learn the link is gone.
  public func dropCurrentConnection() {
    if let client = lock.withLock({ connection }) { dropConnection(client) }
  }

  /// Synchronous JSON-RPC request; safe to invoke concurrently from multiple threads.
  /// Automatically reconnects if the socket dropped before writing (e.g. after Walrus restarted).
  /// `timeout` bounds the wait for the reply (nil waits as long as the connection lasts).
  /// A request that times out is forgotten, so a late reply is dropped; the connection stays.
  public func requestSync(
    _ method: String, params: [String: JSON] = [:], retryOnDrop: Bool = false,
    timeout: TimeInterval? = nil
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
        if sem.wait(timeout: .now() + timeout) == .timedOut {
          // Unless the reply raced in, nobody will signal now: forget the request.
          let forgotten = lock.withLock { pending.removeValue(forKey: id) != nil }
          if forgotten { throw SubagentBridgeServer.BridgeError.timedOut(method) }
          sem.wait()
        }
      } else {
        sem.wait()
      }
      switch outcome {
      case .success(let val):
        return val
      case .failure(SubagentBridgeServer.BridgeError.closed) where retryOnDrop && attempt == 0:
        continue
      case .failure(let err):
        throw err
      }
    }
    throw SubagentBridgeServer.BridgeError.closed
  }

  public func request(_ method: String, params: [String: JSON] = [:]) async throws -> JSON {
    try await withCheckedThrowingContinuation { cont in
      DispatchQueue.global(qos: .userInitiated).async { [self] in
        do {
          cont.resume(returning: try self.requestSync(method, params: params))
        } catch {
          cont.resume(throwing: error)
        }
      }
    }
  }

  private func receive(_ line: Data, from client: BridgeConnection) {
    guard case .response(let id, let result, let error) = RPCMessage.parse(line) else { return }
    let cb = lock.withLock { connection === client ? pending.removeValue(forKey: id) : nil }
    if let error {
      cb?(.failure(error))
    } else {
      cb?(.success(result ?? .null))
    }
  }
}
