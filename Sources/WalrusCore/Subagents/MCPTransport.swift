import Darwin
import Foundation

extension SharedMCPServer {
  /// No shell interpretation. Ignore relative PATH entries so opening a checkout
  /// can't change which executable a bare name resolves to.
  private func launch(inheriting inherited: [String: String]? = nil) throws -> (String, [String: String]) {
    var environment = inherited.map(Shell.repositoryNeutral) ?? Shell.environment
    environment.removeValue(forKey: "CLAUDECODE")
    // Agents normally inherit the login PATH Walrus already resolved. Rebuild
    // it only if an adapter passed the minimal Finder/system environment.
    let system = ["/bin", "/usr/bin", "/sbin", "/usr/sbin"]
    let dirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
    if inherited != nil && !dirs.contains(where: { $0.hasPrefix("/") && !system.contains($0) }) {
      environment["PATH"] = Shell.environment["PATH"]
    }
    for field in fields { environment[field.key] = field.value }
    let path = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.joined(separator: ":")
    environment["PATH"] = path
    guard let executable = Shell.which(Paths.expand(command), path: path) else {
      throw MCPProblem("Command not found. Check its name or use an absolute path.")
    }
    return (executable, environment)
  }

  /// Replace the helper so the agent owns the real process and can stop it.
  /// A server may print its environment to stderr. Keep it out of agent crash reports.
  package func execute() throws -> Never {
    guard !isHTTP else { throw MCPProblem("Expected a command.") }
    let (exe, environment) = try launch(inheriting: ProcessInfo.processInfo.environment)
    let argv = ([exe] + arguments).map { strdup($0) } + [nil]
    let env = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { (argv + env).forEach { free($0) } }
    guard freopen("/dev/null", "w", stderr) != nil else { exit(1) }
    execve(exe, argv, env)
    exit(1)
  }

  /// Both transports use the same handshake. Return only local diagnostics and
  /// numeric error codes: a remote error may echo the authorization header.
  package func test(cwd: String, timeout: TimeInterval = 10) async throws -> Int {
    try validate()
    let deadline = Date().addingTimeInterval(timeout)
    try Task.checkCancellation()
    if isHTTP {
      let http = MCPHTTP(self, timeout: timeout)
      let alarm = DispatchWorkItem { http.close() }
      DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: alarm)
      defer { alarm.cancel(); http.close() }
      return try await withTaskCancellationHandler {
        try await handshake(deadline: deadline) { try await http.post($0) }
      } onCancel: { http.close() }
    }
    let (exe, environment) = try launch()
    let probe = try CommandProbe(exe, arguments, environment, cwd: cwd, deadline: deadline)
    defer { probe.stop() }
    return try await withTaskCancellationHandler {
      try await handshake(deadline: deadline) { try await probe.post($0) }
    } onCancel: { probe.cancel() }
  }

  private func handshake(deadline: Date, post: (JSON) async throws -> JSON?) async throws -> Int {
    var step = "initialize"
    var id = 0
    func request(_ params: JSON) async throws -> JSON {
      id += 1
      let response = try await post(["jsonrpc": "2.0", "id": .int(id), "method": .string(step), "params": params])
      if let code = response?["error"]?["code"]?.int { throw MCPProblem("\(step) failed (MCP \(code)).") }
      return response?["result"] ?? .null
    }
    do {
      let hello = try await request(["protocolVersion": "2025-06-18", "capabilities": [:],
        "clientInfo": ["name": "walrus", "version": "1"]])
      guard hello["protocolVersion"]?.string != nil else { throw MCPProblem("Invalid initialize response.") }
      step = "notifications/initialized"
      _ = try await post(["jsonrpc": "2.0", "method": .string(step)])
      step = "tools/list"
      var count = 0
      var params: JSON = [:]
      var seen = Set<String>()
      while Date() < deadline {
        let page = try await request(params)
        guard let tools = page["tools"]?.array else { throw MCPProblem("Invalid tools/list response.") }
        count += tools.count
        guard let cursor = page["nextCursor"]?.string, !cursor.isEmpty else { return count }
        guard seen.insert(cursor).inserted else { throw MCPProblem("Repeated tools/list cursor.") }
        params = ["cursor": .string(cursor)]
      }
      throw MCPProblem("Test timed out.")
    } catch {
      try Task.checkCancellation()
      if Date() >= deadline || (error as? URLError)?.code == .timedOut { throw MCPProblem("Test timed out during \(step).") }
      if let problem = error as? MCPProblem { throw problem }
      throw MCPProblem("Connection failed during \(step). Check the server and its settings.")
    }
  }
}

/// A probe has just one outstanding request. Poll on a worker queue so even a
/// wrapper whose descendants keep stdout open cannot delay cancel or timeout.
private final class CommandProbe: @unchecked Sendable {
  private let input = Pipe()
  private let output: FileHandle
  private let pid: pid_t
  private let deadline: Date
  private let lock = NSLock()
  private var cancelled = false
  private var lines = LineBuffer()

  init(_ exe: String, _ args: [String], _ env: [String: String], cwd: String, deadline: Date) throws {
    self.deadline = deadline
    signal(SIGPIPE, SIG_IGN)
    guard let child = ChildProcessGroup.spawn(executable: exe, arguments: [exe] + args, environment: env,
      cwd: cwd, captureStderr: false, stdinFD: input.fileHandleForReading.fileDescriptor)
    else { throw MCPProblem("Couldn’t start the server. Check the executable and folder.") }
    pid = child.pid
    output = FileHandle(fileDescriptor: child.readFD, closeOnDealloc: true)
    try? input.fileHandleForReading.close()
    _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETFL, O_NONBLOCK)
  }

  func cancel() { lock.withLock { cancelled = true } }

  func stop() {
    try? input.fileHandleForWriting.close()
    try? output.close()
    _ = ChildProcessGroup.stop(pid, wasAsked: true, termElapsed: false)
  }

  func post(_ request: JSON) async throws -> JSON? {
    try Task.checkCancellation()
    return try await withCheckedThrowingContinuation { done in
      DispatchQueue.global().async {
        done.resume(with: Result { try self.exchange(request) })
      }
    }
  }

  private func exchange(_ request: JSON) throws -> JSON? {
    var data = request.data()
    data.append(10)
    try input.fileHandleForWriting.write(contentsOf: data)
    guard let id = request["id"] else { return nil }
    var fd = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
    while Date() < deadline && !lock.withLock({ cancelled }) {
      let ready = poll(&fd, 1, 100)
      if ready == 0 || (ready < 0 && errno == EINTR) { continue }
      guard ready > 0 else { break }
      let chunk = output.availableData
      guard !chunk.isEmpty else { break }
      for line in lines.feed(chunk) {
        if let reply = try? JSON.parse(line), reply["method"] == nil, reply["id"] == id { return reply }
      }
      if lines.pendingCount > 16 * 1024 * 1024 { break }
    }
    throw CocoaError(.fileReadUnknown)
  }
}

/// Streamable HTTP for Test and the stdio helper. Never forward custom headers
/// on redirects, or store responses in the user's URL cache or cookie jar.
package actor MCPHTTP {
  private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
      completionHandler(nil)
    }
  }

  private let session: URLSession
  private let server: SharedMCPServer
  private var sessionID: String?
  private var version: String?

  package init(_ server: SharedMCPServer, timeout: TimeInterval = 600) {
    self.server = server
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForResource = timeout
    config.urlCache = nil
    config.urlCredentialStorage = nil
    session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
  }

  package nonisolated func close() { session.invalidateAndCancel() }

  package func post(_ message: JSON, emit: (JSON) -> Void = { _ in }) async throws -> JSON? {
    let invalid = MCPProblem("Invalid MCP response.")
    guard let url = URL(string: server.url) else { throw invalid }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    for field in server.fields { request.setValue(field.value, forHTTPHeaderField: field.key) }
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
    if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
    request.httpBody = message.data()
    let (bytes, response) = try await session.bytes(for: request)
    guard let http = response as? HTTPURLResponse else { throw invalid }
    guard (200..<300).contains(http.statusCode) else { throw MCPProblem("Server returned HTTP \(http.statusCode).") }
    if let id = http.value(forHTTPHeaderField: "Mcp-Session-Id") { sessionID = id }
    guard let id = message["id"], message["method"] != nil else { return nil }
    let reply: JSON
    if http.mimeType == "text/event-stream" {
      var result: JSON?
      for try await line in bytes.lines where line.hasPrefix("data:") {
        guard let event = try? JSON.parse(String(line.dropFirst(5))) else { continue }
        if event["id"] == id && event["method"] == nil { result = event; break }
        emit(event)
      }
      guard let result else { throw invalid }
      reply = result
    } else {
      var data = Data()
      for try await byte in bytes {
        guard data.count < 16 * 1024 * 1024 else { throw invalid }
        data.append(byte)
      }
      guard let json = try? JSON.parse(data), json["id"] == id else { throw invalid }
      reply = json
    }
    if message["method"] == "initialize" { version = reply["result"]?["protocolVersion"]?.string }
    return reply
  }
}
