import Foundation
import Observation
import WalrusCore

// MARK: - JSON / JSON-RPC framing

func acpJSONTests(_ t: T) throws {
  let j = try JSON.parse(#"{"a":1,"b":"x","c":[true,null,1.5],"d":{"e":-2}}"#)
  t.eq(j["a"], .int(1))
  t.eq(j["a"]?.int, 1)
  t.eq(j["b"]?.string, "x")
  t.eq(j["c"]?[0]?.bool, true)
  t.expect(j["c"]?[1]?.isNull == true)
  t.eq(j["c"]?[2]?.double, 1.5)
  t.eq(j["d"]?["e"]?.int, -2)
  t.expect(j["missing"] == nil)
  // Round trip keeps ints as ints and stays on one line.
  let s = j.compact
  t.expect(!s.contains("\n"))
  t.expect(s.contains(#""a":1"#), s)
  t.eq(try JSON.parse(s), j)
  t.expect(JSON.object(["k": "a\nb"]).compact.contains(#"a\nb"#))
}

func acpRPCTests(_ t: T) throws {
  // ids: ints and strings, echoed with the same type
  guard case .request(let id, let method, let params)? = RPCMessage.parse(
    Data(#"{"jsonrpc":"2.0","method":"session/request_permission","params":{"x":1},"id":"1"}"#.utf8))
  else { return t.fail("not a request") }
  t.eq(id, .string("1"))
  t.eq(method, "session/request_permission")
  t.eq(params["x"]?.int, 1)
  let reply = String(decoding: RPCMessage.response(id: id, result: ["ok": true], error: nil).line, as: UTF8.self)
  t.expect(reply.contains(#""id":"1""#), reply)
  t.expect(reply.hasSuffix("}\n"))
  let intReply = String(decoding: RPCMessage.response(id: .int(0), result: nil, error: nil).line, as: UTF8.self)
  t.expect(intReply.contains(#""id":0"#), intReply)
  t.expect(intReply.contains(#""result":null"#), intReply)

  if case .notification(let m, _)? = RPCMessage.parse(Data(#"{"jsonrpc":"2.0","method":"auth/status_update","params":{}}"#.utf8)) {
    t.eq(m, "auth/status_update")
  } else { t.fail("not a notification") }

  if case .response(let rid, let result, let err)? = RPCMessage.parse(
    Data(#"{"jsonrpc":"2.0","error":{"code":-32000,"message":"boom","data":"why"},"id":7}"#.utf8))
  {
    t.eq(rid, .int(7))
    t.expect(result == nil || result?.isNull == true)
    t.eq(err?.code, -32000)
    t.eq(err?.description, "boom: why")
  } else { t.fail("not a response") }
  t.expect(RPCMessage.parse(Data("not json".utf8)) == nil)
  t.expect(RPCMessage.parse(Data("[1,2]".utf8)) == nil)

  // newline framing across partial reads, CRLF, blank lines
  var lb = LineBuffer()
  t.eq(lb.feed(Data(#"{"a":"#.utf8)).count, 0)
  let lines = lb.feed(Data("1}\n\n{\"b\":2}\r\n{\"c\"".utf8))
  t.eq(lines.map { String(decoding: $0, as: UTF8.self) }, [#"{"a":1}"#, #"{"b":2}"#])
  t.eq(lb.feed(Data(":3}\n".utf8)).map { String(decoding: $0, as: UTF8.self) }, [#"{"c":3}"#])
  t.expect(lb.flush() == nil)
  _ = lb.feed(Data("tail".utf8))
  t.eq(lb.flush().map { String(decoding: $0, as: UTF8.self) }, "tail")
  let part = Data("skipchunk".utf8).dropFirst(4)
  for _ in 0..<100 { _ = lb.feed(part) }
  t.expect(lb.feed(Data([13])).isEmpty)
  t.eq(lb.feed(Data("\n\r\nnext\ntail".utf8)), [Data(String(repeating: "chunk", count: 100).utf8), Data("next".utf8)])
  t.eq(lb.flush(), Data("tail".utf8))

  var ring = RingBuffer<Int>(capacity: 3)
  ring.append(-1)
  t.eq(ring.elements, [-1])
  for i in 0..<5 { ring.append(i) }
  t.eq(ring.elements, [2, 3, 4])
  ring.append(5)
  t.eq(ring.elements, [3, 4, 5])
  var empty = RingBuffer<Int>(capacity: 0)
  empty.append(1)
  t.expect(empty.elements.isEmpty)

  // Diagnostic lines are bounded; the buffer reports what an unended line holds.
  _ = lb.feed(Data("partial".utf8))
  t.eq(lb.pendingCount, 7)
  _ = lb.flush()
  let long = Data(repeating: 0x61, count: RPCConnection.maxDiagnosticLine + 10)
  t.eq(RPCConnection.diagnosticLine(long), String(repeating: "a", count: RPCConnection.maxDiagnosticLine) + " …")
  t.eq(RPCConnection.diagnosticLine(Data("short".utf8)), "short")

  // Agents read these messages: never "The operation couldn't be completed. (… error 1.)".
  t.eq(errorText(RPCError(code: -32001, message: "Unauthorized bridge token")), "Unauthorized bridge token")
  t.eq(errorText(SubagentBridgeServer.BridgeError.timedOut("bridge/meta")), "No reply to bridge/meta in time")
  t.eq(errorText(RPCConnection.Failure.notRunning), "agent process is not running")
  t.eq(errorText(CocoaError(.fileNoSuchFile)), CocoaError(.fileNoSuchFile).localizedDescription)
}

/// Real process round trip against a tiny Python stand-in agent.
func acpConnectionTests(_ t: T) throws {
  guard let py = Shell.which("python3") else { return print("  (skipped: no python3)") }
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-rpc-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let script = dir.appendingPathComponent("fake_agent.py")
  try #"""
  import sys, json, time
  def send(o):
      s = json.dumps(o)
      sys.stdout.write(s[:7]); sys.stdout.flush(); time.sleep(0.02)
      sys.stdout.write(s[7:] + "\n"); sys.stdout.flush()
  while True:
      line = sys.stdin.readline()
      if not line: break
      m = json.loads(line)
      meth = m.get("method")
      if meth == "initialize":
          send({"jsonrpc": "2.0", "method": "auth/status_update", "params": {}})
          send({"jsonrpc": "2.0", "id": "perm-1", "method": "session/request_permission", "params": {"n": 1}})
          reply = json.loads(sys.stdin.readline())
          sys.stderr.write("reply id type %s\n" % type(reply["id"]).__name__); sys.stderr.flush()
          send({"jsonrpc": "2.0", "result": {"echo": reply["id"], "outcome": reply["result"]}, "id": m["id"]})
      elif meth == "fail":
          send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32000, "message": "boom"}})
      elif meth == "exit":
          sys.stderr.write("dying now\n"); sys.stderr.flush()
          sys.exit(3)
  """#.write(to: script, atomically: true, encoding: .utf8)

  let q = DispatchQueue(label: "test.delivery")
  let conn = RPCConnection(
    executable: py, arguments: [script.path], environment: Shell.environment, cwd: dir.path,
    deliveryQueue: q)
  let lock = NSLock()
  var notifications: [String] = []
  var exitStatus: Int32?
  conn.onNotification = { m, _ in lock.withLock { notifications.append(m) } }
  conn.onRequest = { id, method, _ in
    if method == "session/request_permission" { conn.respond(id, result: ["picked": "allow"]) }
  }
  let exited = DispatchSemaphore(value: 0)
  conn.onExit = { status, _ in
    lock.withLock { exitStatus = status }
    exited.signal()
  }
  try conn.start()

  func await_<R>(_ body: @escaping () async throws -> R) -> Result<R, Error> {
    let sem = DispatchSemaphore(value: 0)
    var out: Result<R, Error>!
    Task.detached {
      do { out = .success(try await body()) } catch { out = .failure(error) }
      sem.signal()
    }
    if sem.wait(timeout: .now() + 10) == .timedOut { return .failure(RPCError(code: 0, message: "timeout")) }
    return out
  }

  switch await_({ try await conn.request("initialize", ["protocolVersion": 1]) }) {
  case .success(let r):
    t.eq(r["echo"], .string("perm-1"))  // string id echoed as a string
    t.eq(r["outcome"]?["picked"]?.string, "allow")
  case .failure(let e): t.fail("initialize failed: \(e)")
  }
  t.eq(lock.withLock { notifications }, ["auth/status_update"])

  switch await_({ try await conn.request("fail", [:]) }) {
  case .success: t.fail("expected error")
  case .failure(let e): t.eq((e as? RPCError)?.message, "boom")
  }

  switch await_({ try await conn.request("exit", [:]) }) {
  case .success: t.fail("expected exit")
  case .failure(let e):
    if case RPCConnection.Failure.exited(let status, let stderr) = e {
      t.eq(status, 3)
      t.expect(stderr.contains("dying now"), "\(stderr)")
      t.expect(stderr.contains("reply id type str"), "\(stderr)")
    } else { t.fail("unexpected error \(e)") }
  }
  t.expect(exited.wait(timeout: .now() + 5) == .success, "onExit called")
  t.eq(lock.withLock { exitStatus }, 3)
  // Requests after exit fail fast.
  if case .success = await_({ try await conn.request("initialize", [:]) }) { t.fail("should fail") }
  // A prepared request sent after the close is refused there and then, so a caller doesn't
  // count it as sent while its failure is on its way; the failure still reaches `done`.
  let late = DispatchSemaphore(value: 0)
  let accepted = conn.send(conn.prepare("session/prompt", [:])) { _ in late.signal() }
  t.expect(!accepted, "refused at once")
  t.expect(late.wait(timeout: .now() + 5) == .success, "and reported")

  // Stop with a write actually in progress. The child reads a byte, reports it, then
  // leaves the pipe full. A prepared follow-up must be refused as soon as Stop returns.
  let stalls = #"""
  import sys, time
  sys.stdin.buffer.read(1)
  print('{"jsonrpc":"2.0","method":"reading","params":{}}', flush=True)
  time.sleep(30)
  """#
  let stopping = RPCConnection(executable: py, arguments: ["-c", stalls], environment: Shell.environment,
    cwd: dir.path, deliveryQueue: q)
  let reading = DispatchSemaphore(value: 0), failed = DispatchSemaphore(value: 0)
  stopping.onNotification = { _, _ in reading.signal() }
  try stopping.start()
  defer { stopping.terminateNow() }
  let first = stopping.prepare("session/prompt", ["text": .string(String(repeating: "x", count: 1 << 20))])
  let followup = stopping.prepare("session/prompt", [:])
  t.expect(stopping.send(first) { if case .failure = $0 { failed.signal() } })
  t.expect(reading.wait(timeout: .now() + 5) == .success)
  stopping.terminate()
  t.expect(!stopping.send(followup) { if case .failure = $0 { failed.signal() } })
  t.eq(failed.wait(timeout: .now() + 5), .success)
  t.eq(failed.wait(timeout: .now() + 5), .success)
}

func acpClientFSTests(_ t: T) throws {
  t.eq(ClientFS.lineRange(line: nil, limit: nil, count: 0), 0..<0)
  t.eq(ClientFS.lineRange(line: .min, limit: 2, count: 4), 0..<2)
  t.eq(ClientFS.lineRange(line: nil, limit: 1, count: 4), 0..<1)
  t.eq(ClientFS.lineRange(line: 2, limit: .max, count: 4), 1..<4)
  t.eq(ClientFS.lineRange(line: 3, limit: .min, count: 4), 2..<2)
  t.eq(ClientFS.lineRange(line: .max, limit: nil, count: 4), 4..<4)
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-fs-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  try ClientFS.write(["path": .string(root.path + "/sub/a.txt"), "content": "l1\nl2\nl3\n"], root: root.path)
  t.eq(try ClientFS.read(["path": .string(root.path + "/sub/a.txt")], root: root.path), "l1\nl2\nl3\n")
  t.eq(try ClientFS.read(["path": .string(root.path + "/sub/a.txt"), "line": 2, "limit": 1], root: root.path), "l2")
  t.eq(try ClientFS.read(["path": "sub/a.txt", "line": 3], root: root.path), "l3\n")
  // A FIFO with no writer would block open(2) forever; it and folders are refused at once.
  t.eq(mkfifo(root.path + "/pipe", 0o600), 0)
  for special in ["pipe", "sub"] {
    do {
      _ = try ClientFS.read(["path": .string(special)], root: root.path)
      t.fail("read \(special)")
    } catch { t.expect("\(error)".contains("not a regular file"), "\(error)") }
  }
  // An attached FIFO must not hang prompt building either.
  t.expect(PromptBuilder.readText(URL(fileURLWithPath: root.path + "/pipe")) == nil)
  let fifoImage = PromptBuilder.blocks(
    text: "", attachments: [Attachment(kind: .image, path: root.path + "/pipe")],
    caps: PromptCapabilities(image: true, embeddedContext: true))
  t.expect(!fifoImage.contains { $0["type"]?.string == "image" })
  t.eq(PromptBuilder.readText(URL(fileURLWithPath: root.path + "/sub/a.txt")), "l1\nl2\nl3\n")
  for bad in ["/etc/hosts", root.path + "/../escape.txt", root.path + "x/a.txt"] {
    do {
      _ = try ClientFS.confine(bad, root: root.path)
      t.fail("allowed \(bad)")
    } catch { t.expect(true) }
  }
  // Symlink pointing outside the root is refused.
  try FileManager.default.createSymbolicLink(atPath: root.path + "/link", withDestinationPath: "/etc")
  do {
    _ = try ClientFS.read(["path": .string(root.path + "/link/hosts")], root: root.path)
    t.fail("followed symlink out of root")
  } catch { t.expect(true) }

  // A symlink as the final component is never followed: reads fail, writes
  // replace the link instead of writing through it.
  let outside = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-out-\(UUID().uuidString)")
  try "secret".write(to: outside, atomically: true, encoding: .utf8)
  defer { try? FileManager.default.removeItem(at: outside) }
  try FileManager.default.createSymbolicLink(atPath: root.path + "/flink", withDestinationPath: outside.path)
  do {
    _ = try ClientFS.read(["path": .string(root.path + "/flink")], root: root.path)
    t.fail("read through a final-component symlink")
  } catch { t.expect(true) }
  try ClientFS.write(["path": .string(root.path + "/flink"), "content": "mine"], root: root.path)
  t.eq(try String(contentsOf: outside, encoding: .utf8), "secret")
  t.eq(try String(contentsOfFile: root.path + "/flink", encoding: .utf8), "mine")
  let attrs = try FileManager.default.attributesOfItem(atPath: root.path + "/flink")
  t.eq(attrs[.type] as? FileAttributeType, .typeRegular)
  // Creating parent dirs through a symlinked dir that leaves the root is refused.
  do {
    try ClientFS.write(["path": .string(root.path + "/link/walrus-new/x.txt"), "content": "x"], root: root.path)
    t.fail("created dirs outside root")
  } catch { t.expect(!FileManager.default.fileExists(atPath: "/etc/walrus-new")) }
  // No temp files left behind.
  let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.contains(".walrus-") }
  t.eq(leftovers, [])
}

func acpIDTests(_ t: T) throws {
  t.eq(RPCID(.double(3.0)), .int(3))
  t.expect(RPCID(.double(1.5)) == nil)
  t.expect(RPCID(.double(1e300)) == nil)  // out of range: no trap
  t.expect(RPCID(.double(.nan)) == nil)
  t.expect(RPCID(.double(.infinity)) == nil)
  t.expect(RPCMessage.parse(Data(#"{"jsonrpc":"2.0","id":1e300,"result":{}}"#.utf8)) == nil)
  // Responses match our int ids exactly: string ids never match.
  t.eq(RPCConnection.pendingKey(.int(1)), 1)
  t.expect(RPCConnection.pendingKey(.string("1")) == nil)
  t.expect(RPCConnection.pendingKey(.string("01")) == nil)
}

func acpMergeReplayTests(_ t: T) throws {
  func u(_ s: String) -> ChatItem { ChatItem(kind: .user, text: s) }
  func a(_ s: String) -> ChatItem { ChatItem(kind: .assistant, text: s) }
  let tool = ChatItem(kind: .tool, tool: ToolInfo(id: "t", title: "Edit"))
  let cache = [u("one"), tool, a("r1")]
  // Same turns: keep the cache (it has the tool call).
  t.eq(TranscriptReducer.mergeReplay(cache: cache, replay: [u("one"), a("r1")]), cache)
  // Continued in the TUI: append only the new turns, keeping cached tools.
  let merged = TranscriptReducer.mergeReplay(
    cache: cache, replay: [u("one "), a("r1"), u("two"), a("r2"), u("three"), a("r3")])
  t.eq(merged.map(\.text), ["one", "", "r1", "two", "r2", "three", "r3"])
  t.eq(merged[1].kind, .tool)
  // Prefix mismatch: align on the last cached user text.
  let m2 = TranscriptReducer.mergeReplay(
    cache: [u("x"), a("1"), u("two"), a("2")], replay: [u("y"), u("two"), a("2"), u("next"), a("3")])
  t.eq(m2.map(\.text), ["x", "1", "two", "2", "next", "3"])
  // No alignment possible: keep the cache.
  t.eq(TranscriptReducer.mergeReplay(cache: [u("a")], replay: [u("b"), u("c")]).map(\.text), ["a"])
  // Empty cache: the replay.
  t.eq(TranscriptReducer.mergeReplay(cache: [], replay: [u("q")]).map(\.text), ["q"])
}

/// Re-arm on willSet so multiple mutations in one run loop count separately.
@MainActor
private final class ObservationCount {
  let read: () -> Void
  var count = 0

  init(_ read: @escaping () -> Void) {
    self.read = read
    observe()
  }

  private func observe() {
    withObservationTracking(read) { [weak self] in
      MainActor.assumeIsolated {
        self?.count += 1
        self?.observe()
      }
    }
  }
}

func acpStreamingTests(_ t: T) {
  MainActor.assumeIsolated {
    let info = ThreadInfo(projectID: UUID(), agent: "fake", cwd: "/tmp")
    var cached = (0..<1_000).map { ChatItem(kind: .assistant, text: "finished \($0)") }
    cached.insert(ChatItem(kind: .tool, tool: ToolInfo(id: "tool", title: "Run")), at: 1)
    cached.append(ChatItem(kind: .thought, text: "start"))
    let s = ThreadSession(thread: info, spec: AgentSpec.defaults[0], cachedItems: cached)
    let tool = s.rows[1], finished = s.rows[2], thought = s.rows.last!
    let transcript = ObservationCount { _ = s.items }
    let structure = ObservationCount { _ = s.rows }
    let toolChanges = ObservationCount { _ = tool.item }
    let thoughtChanges = ObservationCount { _ = thought.item }
    let unrelated = ObservationCount { _ = finished.item }
    var raw = 0
    s.onUpdate = { _ in raw += 1 }
    func chunk(_ kind: String, _ text: String) -> JSON {
      ["sessionUpdate": .string(kind), "content": ["type": "text", "text": .string(text)]]
    }

    for _ in 0..<500 {
      s.handleUpdate("", chunk("agent_thought_chunk", "🌊"))
      s.handleUpdate("", ["sessionUpdate": "tool_call_update", "toolCallId": "tool",
        "_meta": ["terminal_output_delta": ["data": "x"]]])
    }
    for _ in 0..<200 { s.handleUpdate("", chunk("agent_message_chunk", "a")) }
    t.eq(raw, 1_200)
    t.eq(transcript.count, 0)
    t.eq(s.items.count, cached.count)
    let deadline = Date().addingTimeInterval(2)
    while transcript.count == 0 && Date() < deadline {
      RunLoop.main.run(until: Date().addingTimeInterval(0.005))
    }
    t.eq(transcript.count, 1)
    t.eq(structure.count, 1)
    t.eq(toolChanges.count, 1)
    t.eq(thoughtChanges.count, 1)
    t.eq(unrelated.count, 0)
    t.expect(s.rows[1] === tool)
    t.eq(tool.item.tool?.rawOutput, String(repeating: "x", count: 500))
    t.eq(thought.item.text, "start" + String(repeating: "🌊", count: 500))
    t.eq(s.items.last?.text, String(repeating: "a", count: 200))
    t.eq(s.rows.last?.previousKind, .thought)

    // Metadata publishes immediately, and draining on shutdown preserves an
    // in-flight chunk in the final save without rebuilding the row collection.
    s.handleUpdate("", ["sessionUpdate": "usage_update", "used": 7])
    t.eq(s.contextUsed, 7)
    t.eq(transcript.count, 1)
    s.handleUpdate("", chunk("agent_message_chunk", "!"))
    var saved: [ChatItem] = []
    s.onItemsChange = { saved = $0 }
    s.shutdown()
    t.eq(saved.last?.text, String(repeating: "a", count: 200) + "!")
    t.eq(s.rows.map(\.item), saved)
    t.eq(structure.count, 1)
    t.eq(transcript.count, 2)
    RunLoop.main.run(until: Date().addingTimeInterval(0.06))
    t.eq(transcript.count, 2)
  }
}

// MARK: - Reducer (synthetic)

func acpReducerTests(_ t: T) throws {
  var r = TranscriptReducer()
  func u(_ s: String) -> JSON { try! JSON.parse(s) }
  r.apply(u(#"{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"hm"}}"#))
  r.apply(u(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hel"}}"#))
  r.apply(u(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"lo"}}"#))
  t.eq(r.items.map(\.kind), [.thought, .assistant])
  t.eq(r.items.last?.text, "Hello")

  // distinct messageIds don't merge
  r.apply(u(#"{"sessionUpdate":"user_message_chunk","messageId":"a","content":{"type":"text","text":"one"}}"#))
  r.apply(u(#"{"sessionUpdate":"user_message_chunk","messageId":"b","content":{"type":"text","text":"two"}}"#))
  t.eq(r.items.suffix(2).map(\.text), ["one", "two"])

  // tool lifecycle, updated in place
  r.apply(u(#"{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Edit","kind":"edit","status":"pending","rawInput":{}}"#))
  r.apply(u(#"{"sessionUpdate":"tool_call_update","toolCallId":"t1","rawInput":{"file_path":"/x/a.txt"},"locations":[{"path":"/x/a.txt","line":3}],"content":[{"type":"diff","path":"/x/a.txt","oldText":"a","newText":"b"}]}"#))
  r.apply(u(#"{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed","rawOutput":"done"}"#))
  let tools = r.items.filter { $0.kind == .tool }
  t.eq(tools.count, 1)
  let tool = tools[0].tool!
  t.eq(tool.status, "completed")
  t.eq(tool.title, "Edit")
  t.eq(tool.kind, "edit")
  t.eq(tool.locations, ["/x/a.txt:3"])
  t.eq(tool.content, [.diff(path: "/x/a.txt", oldText: "a", newText: "b")])
  t.expect(tool.rawInput?.contains("file_path") == true)
  t.eq(tool.rawOutput, "done")

  // text after a tool starts a new assistant item
  r.apply(u(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"after"}}"#))
  t.eq(r.items.last?.text, "after")
  t.eq(r.items.filter { $0.kind == .assistant }.count, 2)

  // plan: updated in place within a turn, new item in a later turn
  r.apply(u(#"{"sessionUpdate":"plan","entries":[{"content":"a","status":"pending","priority":"high"}]}"#))
  r.apply(u(#"{"sessionUpdate":"plan","entries":[{"content":"a","status":"completed","priority":"high"},{"content":"b","status":"pending","priority":"low"}]}"#))
  t.eq(r.items.filter { $0.kind == .plan }.count, 1)
  t.eq(r.items.last?.plan?.map(\.status), ["completed", "pending"])
  r.append(ChatItem(kind: .user, text: "next"))
  r.apply(u(#"{"sessionUpdate":"plan","entries":[]}"#))
  t.eq(r.items.filter { $0.kind == .plan }.count, 2)

  // breakMerge
  r.apply(u(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"x"}}"#))
  r.breakMerge()
  r.apply(u(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"y"}}"#))
  t.eq(r.items.suffix(2).map(\.text), ["x", "y"])

  // session-state effects
  t.eq(r.apply(u(#"{"sessionUpdate":"current_mode_update","currentModeId":"plan"}"#)), [.mode("plan")])
  t.eq(r.apply(u(#"{"sessionUpdate":"session_info_update","title":"Hi"}"#)), [.title("Hi")])
  t.eq(r.apply(u(#"{"sessionUpdate":"session_info_update","_meta":{}}"#)), [])
  t.eq(r.apply(u(#"{"sessionUpdate":"usage_update","used":5,"size":10}"#)), [.usage(used: 5, size: 10)])
  t.eq(r.apply(u(#"{"sessionUpdate":"something_new"}"#)), [])

  let gauges = TranscriptReducer.rateLimitGauges(
    u(#"{"unifiedWindows":{"five_hour":{"utilization":0.5,"resetsAt":100},"seven_day":{"utilization":0.25,"resetsAt":1767873600}}}"#))
  t.eq(gauges.map(\.label), ["5h", "7d"])
  t.eq(gauges.map { Int($0.percent.rounded()) }, [50, 25])
  t.eq(gauges.last?.resetsAt, Date(timeIntervalSince1970: 1767873600))
}

// MARK: - Fixture replay

struct FixtureReplay {
  var reducer = TranscriptReducer()
  var effects: [SessionEffect] = []
  var permissions: [JSON] = []
  var permissionIDs: [RPCID] = []
  var stopReasons: [String] = []
  var chunks: [String: String] = [:]  // sessionUpdate kind -> concatenated text
  var setups: [JSON] = []  // session/new + session/load results
  var items: [ChatItem] { reducer.items }
  var tools: [ToolInfo] { items.compactMap(\.tool) }
}

func replayFixture(_ agent: String, _ scenario: String) throws -> FixtureReplay {
  let url = fixturesDir.appendingPathComponent("acp/\(agent)/\(scenario).jsonl")
  let text = try String(contentsOf: url, encoding: .utf8)
  var r = FixtureReplay()
  var methodsByID: [RPCID: String] = [:]
  for line in text.split(separator: "\n") {
    let rec = try JSON.parse(String(line))
    guard let dir = rec["dir"]?.string, dir != "err", let msg = rec["msg"],
      let m = RPCMessage.parse(msg)
    else { continue }
    switch (dir, m) {
    case ("out", .request(let id, let method, let params)):
      methodsByID[id] = method
      if method == "session/prompt", let t = params["prompt"]?[0]?["text"]?.string {
        r.reducer.append(ChatItem(kind: .user, text: t))
      }
    case ("in", .notification("session/update", let params)):
      let u = params["update"]!
      if let k = u["sessionUpdate"]?.string, k.hasSuffix("_chunk") {
        r.chunks[k, default: ""] += TranscriptReducer.text(of: u["content"])
      }
      r.effects += r.reducer.apply(u)
    case ("in", .request(let id, "session/request_permission", let params)):
      r.permissions.append(params)
      r.permissionIDs.append(id)
    case ("in", .response(let id, let result, _)):
      switch methodsByID[id] {
      case "session/prompt": r.stopReasons.append(result?["stopReason"]?.string ?? "?")
      case "session/new", "session/load": if let result { r.setups.append(result) }
      default: break
      }
      r.reducer.breakMerge()
    default: break
    }
  }
  return r
}

func acpFixtureTests(_ t: T) throws {
  let agents = ["agy", "claude", "codex"]
  for agent in agents {
    for scenario in ["a_basic", "b_tools", "c_cancel", "d_load", "e_setters", "f_perm"] {
      let path = fixturesDir.appendingPathComponent("acp/\(agent)/\(scenario).jsonl").path
      guard FileManager.default.fileExists(atPath: path) else { continue }
      let r = try replayFixture(agent, scenario)
      let ctx = "\(agent)/\(scenario)"
      // Assistant items are exactly the streamed chunks, merged.
      t.eq(r.items.filter { $0.kind == .assistant }.map(\.text).joined(), r.chunks["agent_message_chunk"] ?? "")
      t.eq(r.items.filter { $0.kind == .thought }.map(\.text).joined(), r.chunks["agent_thought_chunk"] ?? "")
      // Each tool call is one item, whatever the number of updates.
      t.eq(Set(r.tools.map(\.id)).count, r.tools.count)
      // Session setup parses into pickers.
      for s in r.setups {
        let o = SessionOptions(modes: s["modes"], models: s["models"], configOptions: s["configOptions"])
        t.expect(!o.modes.isEmpty, "\(ctx) modes")
        t.expect(!o.models.isEmpty && o.currentModel != nil, "\(ctx) models")
        t.eq(o.modelConfigID, "model")
        t.expect(o.models.contains { $0.id == o.currentModel }, "\(ctx) current model listed")
        t.expect(!o.settings.contains { ["model", "mode"].contains($0.id) }, "\(ctx) no dup settings")
        t.expect(!o.settings.isEmpty, "\(ctx) settings")
      }

      switch scenario {
      case "a_basic":
        t.eq(r.stopReasons, ["end_turn"])
        t.eq(r.items.map(\.kind), [.user, .assistant])
        t.eq(r.items.last?.text.trimmingCharacters(in: .whitespacesAndNewlines), "OK")
      case "b_tools", "f_perm":
        t.eq(r.stopReasons, ["end_turn"])
        t.expect(r.tools.count >= 2, "\(ctx) tools")
        for tool in r.tools {
          t.expect(tool.status == "completed", "\(ctx) \(tool.title) status \(tool.status)")
          t.expect(!tool.title.isEmpty)
        }
        t.expect(r.items.last?.kind == .assistant, "\(ctx) ends with reply")
        if agent == "codex" {
          // command output streamed in _meta.terminal_output_delta
          t.expect(r.tools.contains { $0.rawOutput?.contains("hello") == true }, "\(ctx) terminal output")
          t.expect(r.tools.contains { $0.content.contains { if case .terminal = $0 { true } else { false } } })
        } else {
          let diffs = r.tools.flatMap(\.content).compactMap { c -> (String, String?, String)? in
            if case .diff(let p, let o, let n) = c { return (p, o, n) }
            return nil
          }
          t.expect(diffs.contains { $0.0.hasSuffix("NOTES.md") && $0.1 == nil && $0.2 == "hi\n" }, "\(ctx) diff")
          t.expect(r.tools.contains { $0.kind == "read" && $0.rawOutput != nil }, "\(ctx) read output")
        }
        if !r.permissions.isEmpty {
          let p = r.permissions[0]
          let tool = TranscriptReducer.tool(from: p["toolCall"]!)
          t.expect(tool != nil, "\(ctx) permission tool")
          let kinds = (p["options"]?.array ?? []).compactMap { $0["kind"]?.string }
          t.expect(kinds.contains("allow_once") && kinds.contains("reject_once"), "\(ctx) \(kinds)")
          t.expect(r.tools.contains { $0.id == tool?.id }, "\(ctx) permission tool is in transcript")
          switch agent {
          case "agy":
            t.eq(r.permissionIDs[0], .string("1"))
            t.expect(tool?.content.first.map { if case .diff = $0 { true } else { false } } == true)
          case "claude":
            t.eq(r.permissionIDs[0], .int(0))
            t.eq(kinds, ["allow_once", "allow_always", "reject_once"])
            t.eq(tool?.title.hasPrefix("Write"), true)
          default:
            t.eq(tool?.kind, "execute")
          }
        }
      case "c_cancel":
        t.eq(r.stopReasons.last, "cancelled")
      case "d_load":
        t.eq(r.items.first?.kind, .user)
        t.eq(r.items.first?.text, "Reply with just OK")
        t.eq(r.items.filter { $0.kind == .assistant }.last?.text, "OK")
      case "e_setters":
        // agy/claude announce mode changes with current_mode_update, codex via config_option_update
        t.expect(
          r.effects.contains {
            switch $0 {
            case .mode, .configOptions: true
            default: false
            }
          }, "\(ctx) mode update")
      default: break
      }

      // Expected permission coverage.
      if (agent == "agy" && scenario == "b_tools") || scenario == "f_perm" {
        t.expect(!r.permissions.isEmpty, "\(ctx) has a permission prompt")
      }
    }
  }

  // Claude reports rate limits in usage_update _meta.
  let perm = try replayFixture("claude", "f_perm")
  let gauges = perm.effects.compactMap { e -> [UsageGauge]? in
    if case .rateLimits(let g) = e { return g }
    return nil
  }.flatMap { $0 }
  t.expect(!gauges.isEmpty, "claude rate limit")
  t.eq(gauges.first?.label, "7d")
  t.eq(gauges.first.map { Int($0.percent.rounded()) }, 25)
  t.eq(gauges.first?.resetsAt, Date(timeIntervalSince1970: 1767873600))
  t.expect(perm.effects.contains(.title("Hello.py and NOTES.md setup")))
  t.expect(perm.effects.contains { if case .usage(let u, let s) = $0 { u != nil && s == 1_000_000 } else { false } })
  t.expect(perm.effects.contains { if case .commands(let c) = $0 { !c.isEmpty } else { false } })

  // claude's model only exists as a config option; surfaced as models.
  let setters = try replayFixture("claude", "e_setters")
  let o = SessionOptions(
    modes: setters.setups[0]["modes"], models: setters.setups[0]["models"],
    configOptions: setters.setups[0]["configOptions"])
  t.eq(o.currentModel, "opus")
  t.eq(o.currentMode, "auto")
  t.expect(o.models.contains { $0.id == "haiku" })
  t.expect(o.settings.contains { $0.id == "effort" && $0.current == "default" })
}

// MARK: - ThreadSession end to end against a fixture player

/// A stand-in agent that replays a captured fixture: it emits the agent's
/// messages in order, and whenever the fixture shows the client speaking it
/// reads one line from us (remapping request ids to the ones we actually used).
let fixturePlayer = #"""
import sys, json
recs = [json.loads(l) for l in open(sys.argv[1])]
idmap = {}
for r in recs:
    if r["dir"] == "err": continue
    m = r["msg"]
    if r["dir"] == "out":
        line = sys.stdin.readline()
        if not line: sys.exit(0)
        got = json.loads(line)
        if "method" in m and "id" in m:
            if got.get("method") != m["method"]:
                sys.stderr.write("expected %s got %s\n" % (m["method"], got.get("method"))); sys.stderr.flush()
                sys.exit(5)
            idmap[json.dumps(m["id"])] = got["id"]
        continue
    if "id" in m and "method" not in m:
        m = dict(m); m["id"] = idmap.get(json.dumps(m["id"]), m["id"])
    sys.stdout.write(json.dumps(m) + "\n"); sys.stdout.flush()
sys.stdin.readline()
"""#

func acpSessionTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    let spec = AgentSpec(id: "fake", name: "Fake", command: [])
    var saved = ThreadInfo(projectID: UUID(), agent: spec.id, cwd: "/tmp")
    @MainActor func restore() throws -> ThreadSession {
      let data = try JSONEncoder().encode(saved)
      let info = try JSONDecoder().decode(ThreadInfo.self, from: data)
      let session = ThreadSession(thread: info, spec: spec)
      session.onThreadChange = { saved = $0 }
      return session
    }
    let original = try restore()
    t.expect(!original.handedOff, "indexes without the handoff flag open in Walrus")
    original.handedOff = true
    original.terminateNow()
    let reopened = try restore()
    t.expect(reopened.handedOff, "terminal ownership survives quitting")
    reopened.connect()
    t.expect(reopened.status == .idle, "reopening a handed-off thread leaves ACP stopped")
    reopened.resumeHere()
    t.expect(try !restore().handedOff, "returning to chat persists ownership")
  }
  guard let py = Shell.which("python3") else { return print("  (skipped: no python3)") }
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-sess-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let player = dir.appendingPathComponent("player.py")
  try fixturePlayer.write(to: player, atomically: true, encoding: .utf8)

  func run(
    _ agent: String, _ scenario: String, prompt: String?, mode: String? = nil,
    sessionID: String? = nil, cached: [ChatItem] = [], allow: Bool = true
  ) -> (ThreadSession, [ThreadStatus], Int) {
    MainActor.assumeIsolated {
      let fixture = fixturesDir.appendingPathComponent("acp/\(agent)/\(scenario).jsonl").path
      let spec = AgentSpec(id: agent, name: agent, command: [py, player.path, fixture])
      var info = ThreadInfo(projectID: UUID(), agent: agent, cwd: dir.path)
      info.mode = mode
      info.acpSessionID = sessionID
      let s = ThreadSession(thread: info, spec: spec, cachedItems: cached)
      var statuses: [ThreadStatus] = []
      var saves = 0
      var done = false
      s.onItemsChange = { _ in saves += 1 }
      s.onNeedsInput = { _ in
        statuses.append(s.status)
        if let toolID = s.permission?.tool?.id {
          t.expect(s.items.contains { $0.tool?.id == toolID }, "pending tool is visible before permission callback")
        }
        let pick = s.permission?.options.first { $0.kind == (allow ? "allow_once" : "reject_once") }
        DispatchQueue.main.async { s.respond(optionID: pick!.id) }
      }
      s.onTurnEnd = { _, _ in
        if scenario == "a_basic" { t.eq(s.rows.last?.item.text, "OK") }
        done = true
      }
      s.onError = { _, _ in done = true }
      if let prompt { s.send(prompt) } else { s.connect() }
      statuses.append(s.status)
      let deadline = Date().addingTimeInterval(20)
      while !done && Date() < deadline {
        if prompt == nil && s.isConnected { done = true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
      }
      statuses.append(s.status)
      s.shutdown()
      return (s, statuses, saves)
    }
  }

  // Basic turn: starting -> idle, transcript reduced, session id persisted.
  do {
    let (s, statuses, saves) = run("claude", "a_basic", prompt: "Reply with just OK")
    MainActor.assumeIsolated {
      t.eq(statuses.first, .starting)
      t.eq(statuses.last, .idle)
      t.eq(s.lastError, nil)
      t.eq(s.items.map(\.kind), [.user, .assistant])
      t.eq(s.items.last?.text, "OK")
      t.expect(s.thread.acpSessionID != nil, "session id persisted")
      t.expect(saves >= 2, "items saved")
      t.eq(s.currentModel, "opus")
      t.expect(s.contextUsed != nil && s.contextSize == 1_000_000)
      t.expect(!s.commands.isEmpty)
      t.eq(s.thread.title, "Reply with OK")  // from session_info_update
    }
  }

  // Remembered mode is re-applied after connecting; permission flow with an int id.
  do {
    let (s, statuses, _) = run(
      "claude", "f_perm",
      prompt: "Read hello.py, then create a file NOTES.md containing one line 'hi'. Then run `ls`.",
      mode: "default")
    MainActor.assumeIsolated {
      t.expect(statuses.contains(.needsInput), "\(statuses)")
      t.eq(statuses.last, .idle)
      t.eq(s.currentMode, "default")
      t.eq(s.permission, nil)
      t.eq(s.items.filter { $0.kind == .tool }.count, 3)
      t.expect(s.items.compactMap(\.tool).allSatisfy { $0.status == "completed" })
      t.eq(s.lastError, nil)
    }
  }

  // agy: permission request with a string id.
  do {
    let (s, statuses, _) = run(
      "agy", "b_tools",
      prompt: "Read hello.py, then create a file NOTES.md containing one line 'hi'. Then run `ls`.")
    MainActor.assumeIsolated {
      t.expect(statuses.contains(.needsInput), "\(statuses)")
      t.eq(statuses.last, .idle)
      t.eq(s.lastError, nil)
      t.expect(s.items.last?.kind == .assistant)
    }
  }

  // Load keeps a non-empty cache (it has tool calls the replay lacks)...
  do {
    let cache = [ChatItem(kind: .user, text: "cached"), ChatItem(kind: .assistant, text: "kept")]
    let (s, _, _) = run(
      "claude", "d_load", prompt: nil, sessionID: "00000000-0000-4000-8000-000000000005",
      cached: cache)
    MainActor.assumeIsolated {
      t.eq(s.items.map(\.text), ["cached", "kept"])
    }
  }
  // ...and uses the agent's replay when there is no cache.
  do {
    let (s, _, _) = run(
      "claude", "d_load", prompt: nil, sessionID: "00000000-0000-4000-8000-000000000005",
      cached: [])
    MainActor.assumeIsolated {
      t.eq(s.items.map(\.text), ["Reply with just OK", "OK"])
      t.eq(s.thread.acpSessionID, "00000000-0000-4000-8000-000000000005")
    }
  }

  // A process that dies is reported as an error with its stderr.
  do {
    let (s, statuses, _) = MainActor.assumeIsolated {
      let spec = AgentSpec(id: "bad", name: "Bad", command: ["/bin/sh", "-c", "echo 'fatal: no auth' >&2; exit 7"])
      let s = ThreadSession(thread: ThreadInfo(projectID: UUID(), agent: "bad", cwd: dir.path), spec: spec)
      var done = false
      s.onError = { _, _ in done = true }
      s.send("hi")
      let deadline = Date().addingTimeInterval(10)
      while !done && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
      return (s, [s.status], 0)
    }
    MainActor.assumeIsolated {
      t.eq(statuses, [.error])
      t.expect(s.lastError?.contains("fatal: no auth") == true, s.lastError ?? "nil")
      t.eq(s.items.last?.kind, .error)
    }
  }
}

/// The coalesced (`pendingUpdates` → `flushStream`) path must stay correct when an
/// update edits a row other than the last one or folds into an existing card.
func acpStreamingSubagentTests(_ t: T) {
  MainActor.assumeIsolated {
    @MainActor func drain(_ s: ThreadSession, until done: () -> Bool) { spin(2, until: done) }
    @MainActor func session(_ cached: [ChatItem] = []) -> ThreadSession {
      ThreadSession(
        thread: ThreadInfo(projectID: UUID(), agent: "fake", cwd: "/tmp"), spec: AgentSpec.defaults[0],
        cachedItems: cached)
    }
    @MainActor func consistent(_ s: ThreadSession, _ label: String) {
      let items = s.items
      let rowItems = s.rows.map { $0.item }, rowIDs = s.rows.map { $0.id }, prev = s.rows.map { $0.previousKind }
      t.expect(rowIDs == items.map(\.id), "\(label): row ids")
      t.expect(rowItems == items, "\(label): row items")
      t.expect(prev == items.indices.map { $0 > 0 ? items[$0 - 1].kind : nil }, "\(label): previous kinds")
    }

    // Reducer reports the parent's top-level index for a nested child event.
    do {
      var r = TranscriptReducer()
      let meta: JSON = ["claudeCode": ["toolName": "Agent"]]
      t.eq(r.apply(.tool, ["toolCallId": "p", "title": "Task", "_meta": meta], now: Date()), .row(0))
      t.eq(r.apply(.assistant, ["content": ["type": "text", "text": "x"]], now: Date()), .row(1))
      t.eq(
        r.apply(.tool, ["toolCallId": "c", "title": "Read", "_meta": ["claudeCode": ["parentToolUseId": "p"]]], now: Date()),
        .row(0))
      t.eq(r.items.count, 2)
      t.eq(r.items[0].tool?.subagent?.children.count, 1)
      t.eq(r.apply(.assistant, ["content": ["type": "text", "text": ""]], now: Date()), .none)
    }

    // claude: child events through the coalesced path update the (non-last) parent row.
    do {
      let s = session([ChatItem(kind: .user, text: "go")])
      let meta: JSON = ["claudeCode": ["toolName": "Agent"]]
      s.handleUpdate("", [
        "sessionUpdate": "tool_call", "toolCallId": "p", "title": "Task", "status": "in_progress", "_meta": meta,
        "rawInput": ["description": "explore", "prompt": "look"],
      ])
      s.handleUpdate("", ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "waiting"]])
      drain(s) { s.rows.count == 3 }
      t.eq(s.rows.count, 3)
      let parent = s.rows[1], text = s.rows[2]
      let parentChanges = ObservationCount { _ = parent.item }
      let textChanges = ObservationCount { _ = text.item }
      let liveSubagents = ObservationCount { _ = s.subagents }
      for i in 0..<3 {
        s.handleUpdate("", [
          "sessionUpdate": "tool_call", "toolCallId": .string("c\(i)"), "title": .string("Read f\(i)"), "kind": "read",
          "status": "completed", "_meta": ["claudeCode": ["toolName": "Read", "parentToolUseId": "p"]],
        ])
      }
      drain(s) { parentChanges.count > 0 }
      t.eq(parentChanges.count, 1)
      t.eq(textChanges.count, 0)
      t.eq(liveSubagents.count, 1)
      t.expect(s.rows[1] === parent && s.rows.count == 3)
      t.eq(parent.item.tool?.subagent?.children.map { $0.tool?.id }, ["c0", "c1", "c2"])
      t.eq(s.subagents.first?.info.toolCount, 3)
      t.eq(s.subagentTool("c1")?.title, "Read f1")
      consistent(s, "claude nest")
      let recentChanges = ObservationCount { _ = s.recentSubagents }
      s.handleUpdate("", ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "!"]])
      drain(s) { text.item.text == "waiting!" }
      t.eq(text.item.text, "waiting!")
      t.expect(recentChanges.count == 0, "ordinary tokens leave the subagent strip alone")
      s.handleUpdate("", ["sessionUpdate": "tool_call_update", "toolCallId": "p", "status": "completed"])
      s.handleUpdate("", ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "next"]])
      drain(s) { s.rows.count == 4 }
      t.expect(s.recentSubagents.isEmpty, "a new prompt clears the completed card from the strip")
      t.eq(s.subagents.map(\.id), ["p"])
    }

    // A later update can identify an older tool as a subagent after another card already exists.
    do {
      let s = session()
      s.handleUpdate("", ["sessionUpdate": "tool_call", "toolCallId": "a", "title": "Pending"])
      s.handleUpdate("", ["sessionUpdate": "tool_call", "toolCallId": "b", "name": "Agent"])
      drain(s) { s.rows.count == 2 }
      s.handleUpdate("", ["sessionUpdate": "tool_call_update", "toolCallId": "a", "name": "Agent"])
      drain(s) { s.subagents.count == 2 }
      t.eq(s.subagents.map(\.id), ["a", "b"])
      s.items = [ChatItem(kind: .user, text: "reset")]
      t.eq(s.recentSubagents.count, 0)
    }

    // codex: "Complete subagent" folds into the "Start subagent" card in the same batch.
    do {
      let s = session()
      func activity(_ id: String, _ kind: String) -> JSON {
        [
          "sessionUpdate": "tool_call", "toolCallId": .string(id), "title": .string(kind == "started" ? "Start subagent a" : "Complete subagent a"),
          "status": "completed",
          "rawInput": ["agentThreadId": "thr", "agentPath": "/root/a", "activityKind": .string(kind)],
        ]
      }
      s.handleUpdate("", activity("start", "started"))
      s.handleUpdate("", ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "hi"]])
      s.handleUpdate("", activity("done", "completed"))
      s.handleUpdate("", ["sessionUpdate": "tool_call_update", "toolCallId": "done", "status": "completed"])
      drain(s) { s.rows.count >= 2 }
      t.eq(s.rows.count, 2)
      t.eq(s.rows[0].item.tool?.subagent?.status, .done)
      t.expect(!s.items.contains { $0.tool?.id == "done" })
      consistent(s, "codex fold (one batch)")
      // ...and across batches: the start card is no longer the last row.
      let s2 = session()
      s2.handleUpdate("", activity("start", "started"))
      s2.handleUpdate("", ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "hi"]])
      drain(s2) { s2.rows.count == 2 }
      let startRow = s2.rows[0]
      t.eq(startRow.item.tool?.subagent?.status, .running)
      s2.handleUpdate("", activity("done", "completed"))
      drain(s2) { startRow.item.tool?.subagent?.status == .done }
      t.eq(startRow.item.tool?.subagent?.status, .done)
      t.expect(s2.rows[0] === startRow && s2.rows.count == 2)
      consistent(s2, "codex fold (separate batch)")
    }

    // Permission: a queued tool update is published before the prompt shows.
    do {
      let s = session()
      var visibleAtPrompt = false
      s.onNeedsInput = { _ in visibleAtPrompt = s.rows.contains { $0.item.tool?.id == "perm" } }
      s.handleUpdate("", ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "about to"]])
      s.handlePermission(.int(7), [
        "toolCall": ["toolCallId": "perm", "title": "Write x", "kind": "edit", "status": "pending"],
        "options": [["optionId": "ok", "name": "Allow", "kind": "allow_once"]],
      ])
      t.expect(visibleAtPrompt, "tool row exists when the prompt shows")
      t.eq(s.permission?.tool?.id, "perm")
      t.eq(s.rows.map(\.item.kind), [.assistant, .tool])
      t.eq(s.rows.last?.item.tool?.title, "Write x")
      t.eq(s.rows.first?.item.text, "about to")
      consistent(s, "permission")
    }

    // Wholesale replacement (stopSubagents etc.) keeps unchanged rows' identity.
    do {
      let meta: JSON = ["claudeCode": ["toolName": "Agent"]]
      let s = session([ChatItem(kind: .user, text: "go")])
      s.handleUpdate("", [
        "sessionUpdate": "tool_call", "toolCallId": "p", "title": "Task", "status": "in_progress", "_meta": meta,
        "rawInput": ["description": "explore"],
      ])
      drain(s) { s.rows.count == 2 }
      let user = s.rows[0], card = s.rows[1]
      let userChanges = ObservationCount { _ = user.item }
      s.shutdown()  // stops running subagents through `items = …`
      t.expect(s.rows[0] === user && s.rows[1] === card)
      t.eq(userChanges.count, 0)
      t.eq(card.item.tool?.subagent?.status, .stopped)
      consistent(s, "reconcile")
    }

    // Real captures through the coalesced path match the plain reducer.
    for (agent, scenario) in [
      ("claude", "g_subagents"), ("claude", "h_subagent_sync"), ("claude", "i_subagent_async"),
      ("codex", "g_subagents"), ("claude", "b_tools"), ("codex", "b_tools"),
    ] {
      guard let r = try? replayFixture(agent, scenario) else {
        t.expect(false, "fixture \(agent)/\(scenario)")
        continue
      }
      let url = fixturesDir.appendingPathComponent("acp/\(agent)/\(scenario).jsonl")
      let s = session()
      var flushes = 0
      for line in ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n") {
        guard let rec = try? JSON.parse(String(line)), rec["dir"]?.string == "in", let msg = rec["msg"],
          case .notification("session/update", let params)? = RPCMessage.parse(msg)
        else { continue }
        s.handleUpdate("", params["update"]!)
        flushes += 1
        if flushes % 7 == 0 { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }  // mid-stream flushes
      }
      func strip(_ items: [ChatItem]) -> [ChatItem] {
        items.filter { $0.kind != .user }.map { var i = $0; i.id = ""; i.date = .distantPast; return strip(child: i) }
      }
      func strip(child i: ChatItem) -> ChatItem {
        var i = i
        if var sa = i.tool?.subagent {
          sa.children = sa.children.map { var c = strip(child: $0); c.id = ""; c.date = .distantPast; return c }
          sa.startedAt = .distantPast
          sa.endedAt = sa.endedAt.map { _ in .distantPast }
          i.tool?.subagent = sa
        }
        return i
      }
      // Wait for the trailing throttled flush; a fixed sleep is too short on slow CI runners.
      let expected = strip(r.items)
      let deadline = Date().addingTimeInterval(2)
      repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } while strip(s.items) != expected && Date() < deadline
      t.eq(strip(s.items), expected)
      consistent(s, "\(agent)/\(scenario)")
    }
  }
}

/// Cursor won't open a session in a folder it doesn't trust, which every new worktree is.
func cursorTrustTests(_ t: T) throws {
  func launched(_ command: [String]) -> [String] {
    ACPAgent.trustingWorkspace(
      AgentSpec(id: "x", name: "X", command: command), arguments: Array(command.dropFirst()))
  }
  t.eq(launched(["cursor-agent", "acp"]), ["--trust", "acp"])
  t.eq(launched(["/opt/bin/cursor-agent", "acp"]), ["--trust", "acp"])
  t.eq(launched(["env", "A=1", "cursor-agent", "acp"]), ["A=1", "cursor-agent", "--trust", "acp"])
  for flag in ["--trust", "--yolo", "--force", "-f"] {
    t.eq(launched(["cursor-agent", flag, "acp"]), [flag, "acp"])
  }
  // A wrapper's own option, or a word after `--`, doesn't make Cursor trust anything.
  t.eq(
    launched(["sandbox-exec", "-f", "a.sb", "cursor-agent", "acp"]), ["-f", "a.sb", "cursor-agent", "--trust", "acp"])
  t.eq(launched(["cursor-agent", "acp", "--", "-f"]), ["--trust", "acp", "--", "-f"])
  t.eq(launched(["agy", "acp"]), ["acp"])
  t.eq(launched([]), [])

  func tui(_ command: String) -> String { ACPAgent.trustingWorkspace(tuiCommand: command) }
  t.eq(tui("cursor-agent"), "cursor-agent --trust")
  t.eq(tui("cursor-agent -- 'fix it'"), "cursor-agent --trust -- 'fix it'")
  t.eq(tui("cursor-agent -- --trust"), "cursor-agent --trust -- --trust")
  t.eq(tui("'/opt/my bin/cursor-agent' --model x"), "'/opt/my bin/cursor-agent' --trust --model x")
  t.eq(tui("'/opt/cursor-agent/my bin/cursor-agent' -m x"), "'/opt/cursor-agent/my bin/cursor-agent' --trust -m x")
  t.eq(tui(#""/a/cursor-agent \" b/cursor-agent" -m x"#), #""/a/cursor-agent \" b/cursor-agent" --trust -m x"#)
  t.eq(tui(#"/a/cursor-agent\ b/cursor-agent -m x"#), #"/a/cursor-agent\ b/cursor-agent --trust -m x"#)
  t.eq(tui("cursor-agent\t-- 'fix it'"), "cursor-agent --trust\t-- 'fix it'")
  t.eq(tui(" cursor-agent -m x"), " cursor-agent --trust -m x")
  t.eq(tui("cursor-agent --yolo"), "cursor-agent --yolo")
  t.eq(tui("claude --resume cursor-agent"), "claude --resume cursor-agent")
}
