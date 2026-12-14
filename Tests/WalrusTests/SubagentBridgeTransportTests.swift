import Foundation
import WalrusCore

/// A deadline makes a lost RPC callback fail the test instead of hanging the suite.
private final class BridgeRequest: @unchecked Sendable {
  private let done = DispatchGroup()
  private var result: Result<JSON, Error>?

  init(_ request: @escaping @Sendable () throws -> JSON) {
    done.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      self.result = Result { try request() }
      self.done.leave()
    }
  }

  func get() throws -> JSON {
    guard done.wait(timeout: .now() + 6) == .success, let result else { throw TestTimeout.request }
    return try result.get()
  }

  func endedByClose() throws -> Bool {
    do { _ = try get(); return false }
    catch SubagentBridgeServer.BridgeError.closed { return true }
  }
}

private enum TestTimeout: Error { case request, handler }

/// Hold an ordinary reply until the test has closed or restarted its connection.
private struct DelayedReply: Sendable {
  private let entered = DispatchSemaphore(value: 0)
  private let gate = AsyncStream<Void>.makeStream()

  func pause() async {
    entered.signal()
    var iterator = gate.stream.makeAsyncIterator()
    _ = await iterator.next()
  }

  func waitForRequest() throws {
    guard entered.wait(timeout: .now() + 5) == .success else { throw TestTimeout.handler }
  }

  func release() { gate.continuation.finish() }
}

func subagentBridgeTransportTests(_ t: T) throws {
  let path = "/tmp/walrus-transport-\(UUID().uuidString).sock"
  let server = SubagentBridgeServer(socketPath: path, secretKey: Data(repeating: 7, count: 32))
  let token = server.register(threadID: UUID(), depth: 0)
  let client = SubagentBridgeClient(socketPath: path, token: token)
  defer { client.close(); server.stop() }
  server.handler = { _, _, params in params["value"] ?? .null }
  try server.start()

  // First-use connections and writes overlap. Each multi-buffer request gets its own reply.
  let start = DispatchGroup()
  start.enter()
  let values: [JSON] = (0..<12).map { i in ["i": .int(i), "body": .string(String(repeating: "hello", count: 6500))] }
  let requests = values.map { value in
    BridgeRequest {
      start.wait()
      return try client.requestSync("echo", params: ["value": value])
    }
  }
  start.leave()
  for (request, value) in zip(requests, values) {
    let reply = try request.get()
    t.expect(reply == value, "mismatched concurrent response")
  }

  let pending = DelayedReply()
  defer { pending.release() }
  server.handler = { _, _, _ in await pending.pause(); return "ready" }
  let outstanding = BridgeRequest { try client.requestSync("wait") }
  try pending.waitForRequest()
  try client.connect()
  pending.release()
  t.eq(try outstanding.get(), "ready")

  // Close with several writers and waiters sharing the same connection.
  let closing = SubagentBridgeClient(socketPath: path, token: token)
  let held = values.map { _ in DelayedReply() }
  let received = DispatchSemaphore(value: 0)
  defer { for reply in held { reply.release() }; closing.close() }
  server.handler = { _, _, params in
    guard let i = params["value"]?["i"]?.int else { return .null }
    received.signal()
    await held[i].pause()
    return .int(i)
  }
  let writes = values.map { value in
    BridgeRequest { try closing.requestSync("hold", params: ["value": value]) }
  }
  guard received.wait(timeout: .now() + 5) == .success else { throw TestTimeout.handler }
  closing.close()
  for write in writes { t.expect(try write.endedByClose()) }
  for reply in held { reply.release() }

  // A late reply crosses a disconnect while another client has its first RPC in flight.
  for stopServer in [false, true] {
    let old = SubagentBridgeClient(socketPath: path, token: token)
    let fresh = SubagentBridgeClient(socketPath: path, token: token)
    let oldReply = DelayedReply(), freshReply = DelayedReply()
    let returned = DispatchSemaphore(value: 0)
    defer { oldReply.release(); freshReply.release(); old.close(); fresh.close() }
    server.handler = { _, method, _ in
      switch method {
      case "old":
        await oldReply.pause()
        returned.signal()
        return "old reply"
      case "fresh": await freshReply.pause(); return "fresh reply"
      default: return "pong"
      }
    }
    let first = BridgeRequest { try old.requestSync("old") }
    try oldReply.waitForRequest()
    if stopServer {
      server.stop()
      server.stop()
      try server.start()
      t.eq(server.socketPath, path)
    } else {
      old.close()
      old.close()
      let afterClose = BridgeRequest { try old.requestSync("ping", retryOnDrop: true) }
      t.expect(try afterClose.endedByClose())
    }
    t.expect(try first.endedByClose(), "in-flight call should finish on disconnect")
    let second = BridgeRequest { try fresh.requestSync("fresh") }
    try freshReply.waitForRequest()
    oldReply.release()
    guard returned.wait(timeout: .now() + 5) == .success else { throw TestTimeout.handler }
    t.eq(try BridgeRequest { try fresh.requestSync("ping") }.get(), "pong")
    freshReply.release()
    t.eq(try second.get(), "fresh reply")
  }

  // Opted-in requests can retry across restart while the original handler is still suspended.
  let retryClient = SubagentBridgeClient(socketPath: path, token: token)
  let retryReply = DelayedReply()
  defer { retryReply.release(); retryClient.close() }
  server.handler = { _, _, _ in await retryReply.pause(); return "old run" }
  let retry = BridgeRequest { try retryClient.requestSync("read", retryOnDrop: true) }
  try retryReply.waitForRequest()
  server.stop()
  server.handler = { _, _, _ in "new run" }
  try server.start()
  t.eq(try retry.get(), "new run")
}

/// Every live connection used to park a global-queue worker for its whole life, so ~90 of them
/// starved the pool. They now read on their own threads.
func subagentBridgeManyConnectionsTests(_ t: T) throws {
  var limit = rlimit()
  getrlimit(RLIMIT_NOFILE, &limit)
  limit.rlim_cur = min(limit.rlim_max, 4096)
  setrlimit(RLIMIT_NOFILE, &limit)

  let path = "/tmp/walrus-many-\(UUID().uuidString).sock"
  let server = SubagentBridgeServer(socketPath: path, secretKey: Data(repeating: 9, count: 32))
  let token = server.register(threadID: UUID(), depth: 0)
  server.handler = { _, _, params in params["value"] ?? .null }
  try server.start()
  let clients = (0..<130).map { _ in SubagentBridgeClient(socketPath: path, token: token) }
  defer { clients.forEach { $0.close() }; server.stop() }
  for client in clients { try client.connect() }

  // Unrelated global-queue work still runs, and a late client is still accepted and answered.
  let ran = DispatchSemaphore(value: 0)
  DispatchQueue.global().async { ran.signal() }
  t.expect(ran.wait(timeout: .now() + 3) == .success)
  let late = SubagentBridgeClient(socketPath: path, token: token)
  defer { late.close() }
  let reply = try late.requestSync("echo", params: ["value": 7], timeout: 5)
  t.eq(reply, 7)
  t.eq(try clients[5].requestSync("echo", params: ["value": "x"], timeout: 5), "x")
}
