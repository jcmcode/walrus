import Darwin
import Foundation

extension SharedMCPServer {
  /// No shell interpretation. Ignore relative PATH entries so opening a checkout
  /// can't change which executable a bare name resolves to.
  private func launch() throws -> (String, [String: String]) {
    var environment = Shell.environment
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
    let (exe, environment) = try launch()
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
    let connection: RPCConnection?
    let http: MCPHTTP?
    if isHTTP {
      connection = nil
      http = MCPHTTP(self, timeout: timeout)
    } else {
      let (exe, environment) = try launch()
      let pipe = RPCConnection(executable: exe, arguments: arguments, environment: environment, cwd: cwd,
        deliveryQueue: .global())
      do { try pipe.start() } catch { throw MCPProblem("Couldn’t start the server. Check the executable and folder.") }
      connection = pipe
      http = nil
    }
    // A reply may arrive at the deadline before the timer actually runs. Serialize
    // the two exits and always wait for the child to be reaped before returning.
    let cleanup = DispatchQueue(label: "walrus.mcp.test")
    let stop = {
      connection?.terminateNow(grace: 0.2)
      http?.close()
    }
    let alarm = DispatchWorkItem(block: stop)
    cleanup.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow), execute: alarm)
    defer {
      alarm.cancel()
      cleanup.sync(execute: stop)
    }
    var step = "initialize"
    var id = 0
    func request(_ params: JSON) async throws -> JSON {
      if let connection { return try await connection.request(step, params) }
      id += 1
      let response = try await http?.post(["jsonrpc": "2.0", "id": .int(id), "method": .string(step), "params": params])
      if let code = response?["error"]?["code"]?.int { throw MCPProblem("\(step) failed (MCP \(code)).") }
      return response?["result"] ?? .null
    }
    do {
      let hello = try await request(["protocolVersion": "2025-06-18", "capabilities": [:],
        "clientInfo": ["name": "walrus", "version": "1"]])
      guard hello["protocolVersion"]?.string != nil else { throw MCPProblem("Invalid initialize response.") }
      step = "notifications/initialized"
      if let connection { connection.notify(step, [:]) }
      else { _ = try await http?.post(["jsonrpc": "2.0", "method": .string(step)]) }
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
      if Date() >= deadline || (error as? URLError)?.code == .timedOut { throw MCPProblem("Test timed out during \(step).") }
      if let problem = error as? MCPProblem { throw problem }
      if let rpc = error as? RPCError { throw MCPProblem("\(step) failed (MCP \(rpc.code)).") }
      throw MCPProblem("Connection failed during \(step). Check the server and its settings.")
    }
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
