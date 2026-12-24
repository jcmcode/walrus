import Foundation

/// JSON-RPC 2.0 over a child process's stdio: newline-delimited for agents, with
/// `Content-Length` headers for language servers.
///
/// Reading happens on background queues. Everything coming out of the agent
/// (notifications, requests, and resolution of our own requests) is delivered
/// in wire order on `deliveryQueue` (main by default), so a prompt's response is
/// never observed before the updates that preceded it.
public final class RPCConnection: @unchecked Sendable {
  public enum Failure: Error, CustomStringConvertible {
    case notRunning
    case exited(status: Int32, stderr: [String])

    public var description: String {
      switch self {
      case .notRunning: return "agent process is not running"
      case .exited(let status, let stderr):
        var s = "agent process exited (status \(status))"
        if !stderr.isEmpty { s += "\n" + stderr.suffix(8).joined(separator: "\n") }
        return s
      }
    }
  }

  /// How messages are told apart on the pipe.
  package enum Framing: Sendable { case lines, headers }

  private let framing: Framing
  public let executable: String
  public let arguments: [String]
  public let environment: [String: String]
  public let cwd: String?
  public let deliveryQueue: DispatchQueue

  /// Called on `deliveryQueue`. Reply with `respond(_:result:)` / `respond(_:error:)`.
  public var onRequest: ((RPCID, String, JSON) -> Void)?
  public var onNotification: ((String, JSON) -> Void)?
  /// Called once on `deliveryQueue` after the process exits and stdout drained.
  public var onExit: ((Int32, [String]) -> Void)?
  /// Each stderr line as it arrives, on `deliveryQueue`.
  var onStderrLine: ((String) -> Void)?
  /// Every raw message line in either direction (`true` = from agent), for logging.
  public var onTrace: ((Bool, String) -> Void)?

  private let lock = NSLock()
  private var process: Process?
  private var stdin: FileHandle?
  private var nextID = 0
  /// Our requests awaiting a response, resolved on `deliveryQueue`.
  private var pending: [Int: (Result<JSON, Error>) -> Void] = [:]
  private var stderrRing = RingBuffer<String>(capacity: 200)
  private var closed = false
  private let writeQueue = DispatchQueue(label: "walrus.rpc.write")
  private var stdoutBuffer = LineBuffer()
  private var headerBuffer = HeaderBuffer()
  private var stderrBuffer = LineBuffer()
  private var stderrClosed = false
  /// Wait a moment for the last of stderr at exit. For `ssh`, whose reason is all there; a
  /// local agent's child can hold stderr open, and its exit shouldn't be reported later for it.
  var waitsForStderr = false
  /// Our read ends, kept so `finish()` can drop their handlers: a grandchild that inherited
  /// the pipe would otherwise keep them installed (and the descriptors open) until it exits.
  private var readHandles: [FileHandle] = []

  public convenience init(
    executable: String, arguments: [String], environment: [String: String], cwd: String?,
    deliveryQueue: DispatchQueue = .main
  ) {
    self.init(
      executable: executable, arguments: arguments, environment: environment, cwd: cwd,
      deliveryQueue: deliveryQueue, framing: .lines)
  }

  package init(
    executable: String, arguments: [String], environment: [String: String], cwd: String?,
    deliveryQueue: DispatchQueue = .main, framing: Framing
  ) {
    self.framing = framing
    self.executable = executable
    self.arguments = arguments
    self.environment = environment
    self.cwd = cwd
    self.deliveryQueue = deliveryQueue
  }

  public var stderrTail: [String] { lock.withLock { stderrRing.elements } }
  public var isRunning: Bool { lock.withLock { process?.isRunning == true && !closed } }
  /// True while a stdout/stderr handler is still installed on our read ends (kept after
  /// `finish()` so a test can see the handlers really were cleared).
  package var hasReadHandlers: Bool { lock.withLock { readHandles.contains { $0.readabilityHandler != nil } } }
  public var pid: Int32? { lock.withLock { process?.processIdentifier } }

  public func start() throws {
    // A write to a pipe whose reader died must not kill the app.
    signal(SIGPIPE, SIG_IGN)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = arguments
    p.environment = environment
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
    p.standardInput = inPipe
    p.standardOutput = outPipe
    p.standardError = errPipe

    outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
      let data = h.availableData
      guard let self else { return }
      if data.isEmpty {
        h.readabilityHandler = nil
        self.stdoutEOF()
      } else {
        self.receive(data)
      }
    }
    errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
      let data = h.availableData
      guard let self else { return }
      if data.isEmpty {
        h.readabilityHandler = nil
        self.lock.withLock { self.stderrClosed = true }
      } else {
        self.receiveStderr(data)
      }
    }
    p.terminationHandler = { [weak self] _ in
      // If something else still holds stdout open, don't wait forever for EOF.
      DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { self?.finish() }
    }
    do {
      try p.run()
    } catch {
      // An installed handler keeps its pipe's descriptors alive; nothing will ever hit EOF.
      outPipe.fileHandleForReading.readabilityHandler = nil
      errPipe.fileHandleForReading.readabilityHandler = nil
      throw error
    }
    lock.withLock {
      process = p
      stdin = inPipe.fileHandleForWriting
      readHandles = [outPipe.fileHandleForReading, errPipe.fileHandleForReading]
    }
  }

  // MARK: Outgoing

  public func request(_ method: String, _ params: JSON) async throws -> JSON {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<JSON, Error>) in
      send(prepare(method, params)) { cont.resume(with: $0) }
    }
  }

  /// A request already encoded, waiting to be written. Encoding a large prompt (an image
  /// as base64) takes long enough that it has to happen off the main thread, but the write
  /// must be queued in the same step the caller notes the request as sent: anything
  /// written after that (a `session/cancel`) then follows it on the wire.
  public struct PreparedRequest: @unchecked Sendable {
    fileprivate let id: Int
    fileprivate let line: Data
    fileprivate weak var connection: RPCConnection?
  }

  /// Encode a request without writing it. Safe from any thread; only the id is reserved.
  public func prepare(_ method: String, _ params: JSON) -> PreparedRequest {
    let id = lock.withLock {
      defer { nextID += 1 }
      return nextID
    }
    return PreparedRequest(id: id, line: RPCMessage.request(id: .int(id), method: method, params: params).line,
      connection: self)
  }

  /// Queue a prepared request on the writer before returning; `done` gets its response on
  /// `deliveryQueue`. A request prepared by another connection, or one sent to a closed
  /// one, fails without being written: the result says so at once (false), so a caller
  /// never counts it as sent while its failure is still on its way. True only says it is
  /// on the writer; a write that fails later still reports through `done`.
  @discardableResult
  public func send(_ request: PreparedRequest, done: @escaping (Result<JSON, Error>) -> Void) -> Bool {
    let accepted = lock.withLock {
      if closed || stdin == nil || request.connection !== self || pending[request.id] != nil { return false }
      pending[request.id] = done
      return true
    }
    guard accepted else {
      let error = closedError()
      deliveryQueue.async { done(.failure(error)) }
      return false
    }
    let id = request.id
    write(line: request.line) { [weak self] ok in
      guard !ok, let self else { return }
      if let c = self.lock.withLock({ self.pending.removeValue(forKey: id) }) {
        self.deliveryQueue.async { c(.failure(self.closedError())) }
      }
    }
    return true
  }

  public func notify(_ method: String, _ params: JSON) {
    write(line: RPCMessage.notification(method: method, params: params).line)
  }

  public func respond(_ id: RPCID, result: JSON) {
    write(line: RPCMessage.response(id: id, result: result, error: nil).line)
  }

  public func respond(_ id: RPCID, error: RPCError) {
    write(line: RPCMessage.response(id: id, result: nil, error: error).line)
  }

  /// A line that isn't JSON-RPC, for `RemoteLink`.
  func sendControl(_ line: String) { write(line: Data((line + "\n").utf8)) }

  /// Stop the process (SIGTERM, then SIGKILL after a grace period).
  public func terminate() { terminate(saying: nil) }

  /// `last` is a final line for `RemoteLink`. It is written in the same step that closes the
  /// pipe: queued on its own it would find the pipe already given up.
  func terminate(saying last: String?) {
    guard let p = stopWriting(saying: last), p.isRunning else { return }
    DispatchQueue.global().async { Self.stop(p, grace: last == nil ? 2 : 3) }
  }

  /// Refuse new requests immediately. Close on the writer so a shutdown during a pipe
  /// write cannot invalidate the FileHandle under Foundation. Stopping the child also
  /// unblocks a write to a full pipe, without making the session actor wait for it.
  private func stopWriting(saying last: String? = nil) -> Process? {
    lock.withLock {
      if let handle = stdin {
        stdin = nil
        writeQueue.async {
          if let last { try? handle.write(contentsOf: Data((last + "\n").utf8)) }
          try? handle.close()
        }
      }
      return process
    }
  }

  /// Queued in call order: the serial writer is what orders messages on the wire.
  private func write(line: Data, done: ((Bool) -> Void)? = nil) {
    onTrace?(false, String(decoding: line.dropLast(), as: UTF8.self))
    writeQueue.async { [weak self] in
      guard let self, let h = self.lock.withLock({ self.stdin }) else {
        done?(false)
        return
      }
      do {
        if self.framing == .headers {
          let body = line.dropLast()  // the newline that ends a line-framed message
          try h.write(contentsOf: Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body)
        } else {
          try h.write(contentsOf: line)
        }
        done?(true)
      } catch {
        done?(false)
      }
    }
  }

  // MARK: Incoming

  private func receive(_ data: Data) {
    let lines = lock.withLock { framing == .headers ? headerBuffer.feed(data) : stdoutBuffer.feed(data) }
    for line in lines { handle(line) }
  }

  private func handle(_ line: Data) {
    onTrace?(true, String(decoding: line, as: UTF8.self))
    guard let msg = RPCMessage.parse(line) else {
      // Not JSON-RPC (stray log output on stdout): keep it with stderr for diagnostics.
      let s = Self.diagnosticLine(line)
      lock.withLock { stderrRing.append(s) }
      return
    }
    switch msg {
    case .response(let id, let result, let error):
      guard let key = Self.pendingKey(id), let done = lock.withLock({ pending.removeValue(forKey: key) }) else { return }
      deliveryQueue.async {
        if let error { done(.failure(error)) } else { done(.success(result ?? .null)) }
      }
    case .request(let id, let method, let params):
      deliveryQueue.async { [weak self] in
        guard let self else { return }
        if let h = self.onRequest {
          h(id, method, params)
        } else {
          self.respond(id, error: RPCError(code: RPCError.methodNotFound, message: "Method not found"))
        }
      }
    case .notification(let method, let params):
      deliveryQueue.async { [weak self] in self?.onNotification?(method, params) }
    }
  }

  /// Our request ids are always ints; a response matches only on the exact
  /// type and value ("1" or "01" never match 1).
  package static func pendingKey(_ id: RPCID) -> Int? {
    if case .int(let i) = id { return i }
    return nil
  }

  /// Longest diagnostic line kept. The start of a line is enough to diagnose with, and a
  /// progress bar redrawn with `\r` never ends its line: unbounded, it would grow forever.
  package static let maxDiagnosticLine = 4096

  package static func diagnosticLine(_ line: Data) -> String {
    let s = String(decoding: line.prefix(maxDiagnosticLine), as: UTF8.self)
    return line.count > maxDiagnosticLine ? s + " …" : s
  }

  private func receiveStderr(_ data: Data) {
    lock.withLock {
      for l in stderrBuffer.feed(data) {
        let line = Self.diagnosticLine(l)
        stderrRing.append(line)
        if let onStderrLine { deliveryQueue.async { onStderrLine(line) } }
      }
      if stderrBuffer.pendingCount > Self.maxDiagnosticLine * 4, let partial = stderrBuffer.flush() {
        stderrRing.append(Self.diagnosticLine(partial))
      }
    }
  }

  private func stdoutEOF() {
    if let rest = lock.withLock({ stdoutBuffer.flush() }) { handle(rest) }
    // stdout closed. If the process is still alive the transport is broken
    // anyway: stop it, and report only once it has actually exited.
    DispatchQueue.global().async { [weak self] in
      guard let self, let p = self.lock.withLock({ self.process }) else { return }
      if !Self.waitForExit(p, timeout: 1) { Self.stop(p, grace: 1.5) }
      // Why it exited is usually its last line on stderr, which may still be on its way.
      let deadline = Date().addingTimeInterval(0.3)
      while self.waitsForStderr, !self.lock.withLock({ self.stderrClosed }), Date() < deadline { usleep(5_000) }
      self.lock.withLock {
        if let rest = self.stderrBuffer.flush() { self.stderrRing.append(Self.diagnosticLine(rest)) }
      }
      self.finish()
    }
  }

  /// Poll until `p` exits (reaped). Returns whether it did within `timeout`.
  static func waitForExit(_ p: Process, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while p.isRunning && Date() < deadline { usleep(10_000) }
    return !p.isRunning
  }

  /// SIGTERM, wait up to `grace`, then SIGKILL and wait for the reap.
  static func stop(_ p: Process, grace: TimeInterval) {
    guard p.isRunning else { return }
    p.terminate()
    if waitForExit(p, timeout: grace) { return }
    kill(p.processIdentifier, SIGKILL)
    _ = waitForExit(p, timeout: 2)
  }

  /// Synchronously stop the process: close stdin, SIGTERM, wait up to `grace`
  /// seconds, then SIGKILL. Blocks the caller (meant for app termination).
  public func terminateNow(grace: TimeInterval = 1.5) { terminateNow(grace: grace, saying: nil) }

  /// The process's exit status, or nil if it had to be killed.
  @discardableResult
  func terminateNow(grace: TimeInterval, saying last: String?) -> Int32? {
    guard let p = stopWriting(saying: last) else { return nil }
    Self.stop(p, grace: grace)
    return !p.isRunning && p.terminationReason == .exit ? p.terminationStatus : nil
  }

  private func closedError() -> Failure {
    let (p, tail) = lock.withLock { (process, stderrRing.elements) }
    if let p, !p.isRunning { return .exited(status: p.terminationStatus, stderr: tail) }
    return .notRunning
  }

  private func finish() {
    let (conts, p, tail): ([(Result<JSON, Error>) -> Void], Process?, [String]) = lock.withLock {
      if closed { return ([], nil, []) }
      closed = true
      let c = Array(pending.values)
      pending.removeAll()
      return (c, process, stderrRing.elements)
    }
    guard let p else { return }
    // `closed` makes this run once, so the handles are released exactly once. Clearing a
    // handler cancels its read source, which closes the descriptor when the Pipe goes.
    let handles = lock.withLock { readHandles }
    for h in handles { h.readabilityHandler = nil }
    // The process is gone: release its stdin now rather than whenever this connection is.
    _ = stopWriting()
    let status = p.isRunning ? -1 : p.terminationStatus
    let err = Failure.exited(status: status, stderr: tail)
    deliveryQueue.async { [weak self] in
      for c in conts { c(.failure(err)) }
      self?.onExit?(status, tail)
    }
  }
}
