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

    public var description: String {
      switch self {
      case .pathTooLong(let p): return "Bridge socket path too long: \(p)"
      case .socketFailed(let m): return "Bridge socket failed: \(m)"
      case .bindFailed(let m): return "Bridge bind failed: \(m)"
      case .listenFailed(let m): return "Bridge listen failed: \(m)"
      case .connectFailed(let m): return "Bridge connect failed: \(m)"
      case .closed: return "Bridge connection closed"
      }
    }
  }

  public private(set) var socketPath: String
  public var handler: (@Sendable (SubagentCaller, String, JSON) async throws -> JSON)?

  private let preferredSocketPath: String
  private let allowPIDFallback: Bool
  private let secretKey: Data
  private let lock = NSLock()
  private var listenFD: Int32 = -1
  private var stopped = false
  private var clientFDs: Set<Int32> = []
  private var tokensBySecret: [String: SubagentCaller] = [:]
  private var secretByThread: [UUID: String] = [:]

  public init(
    socketPath: String? = nil,
    secretKey: Data? = nil,
    keyFileURL: URL? = nil
  ) {
    if let socketPath {
      self.preferredSocketPath = socketPath
      self.socketPath = socketPath
      self.allowPIDFallback = false
    } else {
      let path = Paths.defaultBridgeSocketPath
      self.preferredSocketPath = path
      self.socketPath = path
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
    lock.lock()
    defer { lock.unlock() }
    return listenFD >= 0 && !stopped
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
    if listenFD >= 0 && !stopped {
      lock.unlock()
      return
    }
    stopped = false
    lock.unlock()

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
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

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

    lock.lock()
    socketPath = targetPath
    listenFD = fd
    lock.unlock()

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      self?.acceptLoop(listenFD: fd)
    }
  }

  public func stop() {
    lock.lock()
    if stopped && listenFD < 0 {
      lock.unlock()
      return
    }
    stopped = true
    let lfd = listenFD
    listenFD = -1
    let pathToUnlink = socketPath
    let clients = clientFDs
    clientFDs.removeAll()
    lock.unlock()

    if lfd >= 0 {
      Darwin.shutdown(lfd, SHUT_RDWR)
      Darwin.close(lfd)
      unlink(pathToUnlink)
    }
    for cfd in clients {
      Darwin.shutdown(cfd, SHUT_RDWR)
      Darwin.close(cfd)
    }
  }

  private func acceptLoop(listenFD fd: Int32) {
    while true {
      let client = Darwin.accept(fd, nil, nil)
      if client < 0 {
        if errno == EINTR { continue }
        break
      }
      var one: Int32 = 1
      _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

      lock.lock()
      let isStopped = stopped
      if !isStopped { clientFDs.insert(client) }
      lock.unlock()
      if isStopped {
        Darwin.close(client)
        break
      }

      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        self?.serveClient(client)
      }
    }
  }

  private func serveClient(_ fd: Int32) {
    let writeLock = NSLock()
    defer {
      lock.lock()
      clientFDs.remove(fd)
      lock.unlock()
      Darwin.close(fd)
    }

    let sendMessage: @Sendable (RPCMessage) -> Void = { msg in
      let data = msg.line
      writeLock.lock()
      defer { writeLock.unlock() }
      _ = Self.writeAll(fd: fd, data: data)
    }

    var lineBuf = LineBuffer()
    var chunk = [UInt8](repeating: 0, count: 16384)
    while true {
      let n = Darwin.read(fd, &chunk, chunk.count)
      if n < 0 {
        if errno == EINTR { continue }
        break
      }
      if n == 0 { break }
      for lineData in lineBuf.feed(Data(chunk[0..<n])) {
        handleLine(lineData, send: sendMessage)
      }
    }
  }

  private func handleLine(_ data: Data, send: @escaping @Sendable (RPCMessage) -> Void) {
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
    guard let token = params["token"]?.string, let caller = lookupCaller(token) else {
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

  private func lookupCaller(_ token: String) -> SubagentCaller? {
    lock.lock()
    defer { lock.unlock() }
    return tokensBySecret[token]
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

  fileprivate static func writeAll(fd: Int32, data: Data) -> Bool {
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
  private let writeLock = NSLock()
  private var fd: Int32 = -1
  private var generation: Int = 0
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
    try connectOnce()
  }

  private func connectOnce() throws {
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
    var one: Int32 = 1
    _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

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
      let err = SubagentBridgeServer.errnoString()
      Darwin.close(sock)
      throw SubagentBridgeServer.BridgeError.connectFailed(err)
    }

    lock.lock()
    if permanentlyClosed {
      lock.unlock()
      Darwin.close(sock)
      throw SubagentBridgeServer.BridgeError.closed
    }
    let old = fd
    fd = sock
    generation += 1
    let gen = generation
    lock.unlock()

    if old >= 0 {
      Darwin.shutdown(old, SHUT_RDWR)
      Darwin.close(old)
    }

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      self?.readLoop(fd: sock, gen: gen)
    }
  }

  /// Ensure a live socket connection, retrying briefly while Walrus may be restarting.
  private func ensureConnected(maxWait: TimeInterval = 5.0) throws {
    lock.lock()
    if permanentlyClosed {
      lock.unlock()
      throw SubagentBridgeServer.BridgeError.closed
    }
    if fd >= 0 {
      lock.unlock()
      return
    }
    lock.unlock()

    let deadline = Date().addingTimeInterval(maxWait)
    var lastError: Error = SubagentBridgeServer.BridgeError.closed
    while true {
      do {
        try connectOnce()
        return
      } catch {
        lastError = error
        if Date() >= deadline { throw lastError }
        usleep(150_000)
      }
    }
  }

  private func dropConnection(gen: Int? = nil) {
    lock.lock()
    if let gen, gen != generation {
      lock.unlock()
      return
    }
    let sock = fd
    fd = -1
    let waiters = pending
    pending.removeAll()
    lock.unlock()

    if sock >= 0 {
      Darwin.shutdown(sock, SHUT_RDWR)
      Darwin.close(sock)
    }
    for (_, cb) in waiters {
      cb(.failure(SubagentBridgeServer.BridgeError.closed))
    }
  }

  public func close() {
    lock.lock()
    if permanentlyClosed {
      lock.unlock()
      return
    }
    permanentlyClosed = true
    let sock = fd
    fd = -1
    let waiters = pending
    pending.removeAll()
    lock.unlock()

    if sock >= 0 {
      Darwin.shutdown(sock, SHUT_RDWR)
      Darwin.close(sock)
    }
    for (_, cb) in waiters {
      cb(.failure(SubagentBridgeServer.BridgeError.closed))
    }
  }

  /// Synchronous JSON-RPC request; safe to invoke concurrently from multiple threads.
  /// Automatically reconnects if the socket dropped before writing (e.g. after Walrus restarted).
  public func requestSync(
    _ method: String, params: [String: JSON] = [:], retryOnDrop: Bool = false
  ) throws -> JSON {
    for attempt in 0..<2 {
      try ensureConnected()
      let sem = DispatchSemaphore(value: 0)
      var outcome: Result<JSON, Error> = .failure(SubagentBridgeServer.BridgeError.closed)
      var fullParams = params
      fullParams["token"] = .string(token)

      lock.lock()
      guard !permanentlyClosed, fd >= 0 else {
        lock.unlock()
        if attempt == 0 { continue }
        throw SubagentBridgeServer.BridgeError.closed
      }
      let id = RPCID.int(nextID)
      nextID += 1
      let sock = fd
      let gen = generation
      pending[id] = { res in
        outcome = res
        sem.signal()
      }
      lock.unlock()

      let data = RPCMessage.request(id: id, method: method, params: .object(fullParams)).line
      writeLock.lock()
      let ok = SubagentBridgeServer.writeAll(fd: sock, data: data)
      writeLock.unlock()
      if !ok {
        lock.lock()
        pending.removeValue(forKey: id)
        lock.unlock()
        dropConnection(gen: gen)
        if attempt == 0 { continue }
        throw SubagentBridgeServer.BridgeError.closed
      }

      sem.wait()
      switch outcome {
      case .success(let val):
        return val
      case .failure(SubagentBridgeServer.BridgeError.closed) where retryOnDrop && attempt == 0:
        dropConnection(gen: gen)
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

  private func readLoop(fd sock: Int32, gen: Int) {
    var lineBuf = LineBuffer()
    var chunk = [UInt8](repeating: 0, count: 16384)
    while true {
      let n = Darwin.read(sock, &chunk, chunk.count)
      if n < 0 {
        if errno == EINTR { continue }
        break
      }
      if n == 0 { break }
      for lineData in lineBuf.feed(Data(chunk[0..<n])) {
        guard case .response(let id, let result, let error) = RPCMessage.parse(lineData) else {
          continue
        }
        lock.lock()
        let cb = pending.removeValue(forKey: id)
        lock.unlock()
        if let error {
          cb?(.failure(error))
        } else {
          cb?(.success(result ?? .null))
        }
      }
    }
    dropConnection(gen: gen)
  }
}
