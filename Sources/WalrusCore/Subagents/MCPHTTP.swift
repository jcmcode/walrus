import Foundation

/// Limit the whole exchange, including comments, unrelated events and partial
/// lines. JSON bodies arrive in URLSession chunks, never one byte at a time.
package struct MCPBody {
  package static let limit = 16 * 1024 * 1024
  private let id: RPCID
  private var received = 0
  private var buffer = Data()
  private var event = Data()
  private var afterCR = false
  private let invalid = MCPProblem("Invalid MCP response.")

  package init(id: RPCID) { self.id = id }

  package mutating func append(_ data: Data, sse: Bool, emit: (JSON) -> Void) throws -> JSON? {
    guard data.count <= Self.limit - received else { throw MCPProblem("MCP response exceeds 16 MB.") }
    received += data.count
    guard sse else { buffer.append(data); return nil }
    var start = data.startIndex
    while start < data.endIndex {
      if afterCR {
        afterCR = false
        if data[start] == 10 { start += 1; continue }
      }
      guard let end = data[start...].firstIndex(where: { $0 == 10 || $0 == 13 }) else {
        buffer.append(data[start...])
        break
      }
      buffer.append(data[start..<end])
      afterCR = data[end] == 13
      start = end + 1
      if buffer.isEmpty {
        if !event.isEmpty, let json = try? JSON.parse(event) {
          if matches(json) { return json }
          emit(json)
        }
        event.removeAll(keepingCapacity: true)
      } else if buffer.starts(with: "data:".utf8) || buffer == Data("data".utf8) {
        let value = buffer.dropFirst(5)
        if !event.isEmpty { event.append(10) }
        event.append(value.first == 32 ? value.dropFirst() : value)
      }
      buffer.removeAll(keepingCapacity: true)
    }
    return nil
  }

  private func matches(_ json: JSON) -> Bool {
    json["method"] == nil && RPCID(json["id"]) == id
  }

  func finish() throws -> JSON {
    guard let json = try? JSON.parse(buffer), matches(json) else { throw invalid }
    return json
  }
}

/// One serial delegate queue parses all replies. Removing a pending exchange
/// before cancellation guarantees exactly one resume, even on an open SSE stream.
private final class MCPResponses: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  typealias Reply = (HTTPURLResponse, JSON?)
  private final class Pending {
    var body: MCPBody?
    let emit: (JSON) -> Void
    let done: CheckedContinuation<Reply, Error>

    init(id: RPCID?, emit: @escaping (JSON) -> Void, done: CheckedContinuation<Reply, Error>) {
      body = id.map(MCPBody.init)
      self.emit = emit
      self.done = done
    }
  }

  private let lock = NSLock()
  private var requests: [Int: Pending] = [:]
  private var closed = false

  func send(_ request: URLRequest, session: URLSession, id: RPCID?, emit: @escaping (JSON) -> Void) async throws -> Reply {
    try await withCheckedThrowingContinuation { done in
      lock.withLock {
        guard !closed else { done.resume(throwing: CancellationError()); return }
        let task = session.dataTask(with: request)
        requests[task.taskIdentifier] = Pending(id: id, emit: emit, done: done)
        task.resume()
      }
    }
  }

  func close(_ session: URLSession) {
    lock.withLock { closed = true }
    session.invalidateAndCancel()
  }

  private func finish(_ task: URLSessionTask, _ result: Result<Reply, Error>) {
    let pending = lock.withLock { requests.removeValue(forKey: task.taskIdentifier) }
    pending?.done.resume(with: result)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
    if let http = response as? HTTPURLResponse,
      !(200..<300).contains(http.statusCode) || lock.withLock({ requests[dataTask.taskIdentifier]?.body == nil }) {
      finish(dataTask, .success((http, nil)))
      completionHandler(.cancel)
    } else { completionHandler(.allow) }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard let pending = lock.withLock({ requests[dataTask.taskIdentifier] }),
      let http = dataTask.response as? HTTPURLResponse else { return }
    do {
      guard let reply = try pending.body?.append(data, sse: http.mimeType == "text/event-stream", emit: pending.emit)
      else { return }
      finish(dataTask, .success((http, reply)))
    } catch { finish(dataTask, .failure(error)) }
    dataTask.cancel()
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let pending = lock.withLock({ requests[task.taskIdentifier] }) else { return }
    finish(task, Result {
      if let error { throw error }
      guard let http = task.response as? HTTPURLResponse, http.mimeType != "text/event-stream"
      else { throw MCPProblem("Invalid MCP response.") }
      return (http, try pending.body?.finish())
    })
  }
}

/// Streamable HTTP for Test and the stdio helper. Never forward custom headers
/// on redirects, or store responses in the user's URL cache or cookie jar.
package actor MCPHTTP {
  private let responses = MCPResponses()
  private let session: URLSession
  private let server: SharedMCPServer
  private var sessionID: String?
  private var version: String?
  private var hello: JSON?
  private var generation = 0
  private var restarting: Task<Void, Error>?

  package init(_ server: SharedMCPServer, timeout: TimeInterval = 600) {
    self.server = server
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForResource = timeout
    config.urlCache = nil
    config.urlCredentialStorage = nil
    config.httpCookieStorage = nil
    session = URLSession(configuration: config, delegate: responses, delegateQueue: nil)
  }

  package nonisolated func close() { responses.close(session) }

  package func endSession() async {
    guard sessionID != nil, var request = try? request() else { return }
    request.httpMethod = "DELETE"
    request.timeoutInterval = 1
    _ = try? await responses.send(request, session: session, id: nil) { _ in }
  }

  private func request() throws -> URLRequest {
    guard let url = URL(string: server.url) else { throw MCPProblem("Invalid MCP URL.") }
    var request = URLRequest(url: url)
    for field in server.fields { request.setValue(field.value, forHTTPHeaderField: field.key) }
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
    request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version")
    return request
  }

  package func post(_ message: JSON, emit: @escaping (JSON) -> Void = { _ in }) async throws -> JSON? {
    try await restarting?.value
    return try await send(message, retry: true, emit: emit)
  }

  private func send(_ message: JSON, retry: Bool, emit: @escaping (JSON) -> Void) async throws -> JSON? {
    let sent = generation
    let hadSession = sessionID != nil
    var request = try request()
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = message.data()
    let id = message["method"] != nil ? RPCID(message["id"]) : nil
    let (http, reply) = try await responses.send(request, session: session, id: id, emit: emit)
    if http.statusCode == 404, hadSession, retry, let hello, message["method"] != "initialize" {
      // Concurrent calls that saw the same expired session share one handshake.
      if let restarting { try await restarting.value }
      else if generation == sent {
        let restart = Task {
          sessionID = nil
          version = nil
          let welcome = try await send(hello, retry: false, emit: emit)
          guard welcome?["result"]?["protocolVersion"]?.string != nil else { throw MCPProblem("MCP restart failed.") }
          _ = try await send(["jsonrpc": "2.0", "method": "notifications/initialized"], retry: false, emit: emit)
          generation += 1
        }
        restarting = restart
        defer { restarting = nil }
        try await restart.value
      }
      if message["method"] == "notifications/initialized" { return nil }
      return try await send(message, retry: false, emit: emit)
    }
    guard (200..<300).contains(http.statusCode) else { throw MCPProblem("Server returned HTTP \(http.statusCode).") }
    if message["method"] == "initialize" {
      sessionID = http.value(forHTTPHeaderField: "Mcp-Session-Id")
      version = reply?["result"]?["protocolVersion"]?.string
      hello = message
    }
    return reply
  }
}
