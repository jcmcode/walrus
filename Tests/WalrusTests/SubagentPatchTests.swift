import Foundation
import WalrusCore

/// Starts a subagent with five finished calls, waits for the file named by its argument, streams
/// more of its calls (one a nested subagent's), then ends the turn. If the file says "second",
/// another subagent runs first and the rest waits for a `.more` file.
private let subagentScript = #"""
import sys, json, time, os
def send(o): sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def tool(i, status, parent="p", name="Read", text=None):
    u = {"sessionUpdate": "tool_call" if status == "pending" else "tool_call_update", "toolCallId": i, "status": status,
         "title": "%s %s" % (i, status), "_meta": {"claudeCode": {"toolName": name}}}
    if parent: u["_meta"]["claudeCode"]["parentToolUseId"] = parent
    if text: u["content"] = [{"type": "content", "content": {"type": "text", "text": text}}]
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s1", "update": u}})
for line in sys.stdin:
    m = json.loads(line); meth = m.get("method")
    if meth == "initialize": send({"jsonrpc": "2.0", "id": m["id"], "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif meth == "session/new": send({"jsonrpc": "2.0", "id": m["id"], "result": {"sessionId": "s1"}})
    elif meth == "session/prompt":
        tool("p", "pending", None, "Agent")
        for i in range(5):
            tool("a%d" % i, "pending"); tool("a%d" % i, "completed", text="output \u00e9 %d\n" % i * 50)
        while not os.path.exists(sys.argv[1]): time.sleep(0.01)
        if open(sys.argv[1]).read() == "second":
            tool("q", "pending", None, "Agent")
            for i in range(4): time.sleep(0.08); tool("q%d" % i, "pending", "q")
            while not os.path.exists(sys.argv[1] + ".more"): time.sleep(0.01)
        tool("n", "pending", "p", "Agent")
        for i in range(12):
            tool("b%d" % i, "pending"); time.sleep(0.04)
            tool("n%d" % i, "pending", "n"); time.sleep(0.04)
            tool("b%d" % i, "completed", text="more %d\n" % i * 50)
        tool("p", "completed", None, "Agent", "report")
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
    elif "id" in m: send({"jsonrpc": "2.0", "id": m["id"], "result": {}})
"""#

/// Rows as the transcript file keeps them (whole seconds).
private func saved(_ items: [ChatItem]) throws -> String {
  let encoder = JSONEncoder()
  encoder.outputFormatting = .sortedKeys
  encoder.dateEncodingStrategy = .iso8601
  return String(decoding: try encoder.encode(items), as: UTF8.self)
}

/// A running subagent's row crosses the host socket as a patch. Whatever is lost or whichever side
/// is the older build, the window ends up with exactly the host's rows.
func subagentPatchTests(_ t: T) throws {
  try withFakeAgent(t) { rig in
    let script = rig.dir.appendingPathComponent("subagents.py")
    try subagentScript.write(to: script, atomically: true, encoding: .utf8)
    let project = Project(name: "Test", path: rig.dir.path)
    let older = SessionHostFeature.all.filter { $0 != SessionHostFeature.subagentPatches.rawValue }
    var round = 0
    // A host that retires with its window gone leaves its bridge socket in /tmp.
    var bridges: [String] = []
    defer { for path in bridges { try? FileManager.default.removeItem(atPath: path) } }

    @MainActor final class Round {
      let mirrors = Mirrors()
      let client: SessionHostClient
      let store: Store
      let thread: ThreadInfo
      let go: String
      let bridge: String
      let reopen: () throws -> SessionHostClient
      var mirror: ThreadSession { client.sessionForDelivery!(thread)! }

      init(_ rig: FakeAgentRig, _ script: URL, _ project: Project, _ n: Int, host: [String]?, window: [String]?) throws {
        let dir = rig.dir.appendingPathComponent("patch-\(n)")
        let store = makeStore(in: dir)
        let go = dir.appendingPathComponent("go").path
        let spec = AgentSpec(id: "fake", name: "Fake", command: [rig.python, script.path, go])
        let thread = ThreadInfo(projectID: project.id, agent: "fake", cwd: rig.dir.path)
        store.seed(project, [thread])
        let mirrors = mirrors
        let bridge = "/tmp/walrus-patch-test-\(UUID()).sock"
        self.bridge = bridge
        reopen = {
          let client = try SessionHostClient(helper: Bundle.main.executableURL!, store: store,
            handoffs: dir.appendingPathComponent("handoffs"), bridgePath: bridge, hostFeatures: host, windowFeatures: window)
          mirrors.serve(client, spec: { _ in spec })
          try client.start()
          try client.configure(WalrusConfig(agents: [spec]), projects: [project])
          return client
        }
        (self.store, self.thread, self.go) = (store, thread, go)
        client = try reopen()
      }
    }
    @MainActor func children(_ s: ThreadSession, of id: String = "p") -> [ChatItem] {
      s.items.first { $0.tool?.id == id }?.tool?.subagent?.children ?? []
    }
    @MainActor func start(host: [String]? = nil, window: [String]? = nil) throws -> Round {
      round += 1
      let r = try Round(rig, script, project, round, host: host, window: window)
      bridges.append(r.bridge)
      r.mirror.send("go")
      t.expect(rig.wait { children(r.mirror).count == 5 && children(r.mirror).last?.tool?.status == "completed" })
      return r
    }
    /// The turn ends with the window showing what the host saved.
    @MainActor func finish(_ r: Round, _ client: SessionHostClient, _ label: String) throws {
      t.expect(rig.wait { r.mirror.status == .idle && children(r.mirror).count == 18 }, "\(label): every child arrived")
      client.settle()
      let shown = r.mirror.items
      try client.quit()
      let kept = r.store.loadTranscript(r.thread.id)
      t.expect(try saved(shown) == saved(kept), "\(label): the window shows what the host saved")
      t.eq(shown.first { $0.tool?.id == "p" }?.tool?.subagent?.children.first { $0.tool?.id == "n" }?.tool?.subagent?.children.count, 12)
    }

    // Both current, then either side from before patches or from before the feature list.
    for (label, host, window) in [("current", nil, nil), ("older host", older, nil), ("older window", nil, older),
      ("host without a list", [], nil), ("window without a list", nil, [])] as [(String, [String]?, [String]?)] {
      let r = try start(host: host, window: window)
      try Data().write(to: URL(fileURLWithPath: r.go))
      try finish(r, r.client, label)
      t.expect((r.client.patchedRows > 0) == (label == "current"), "\(label): patches only between current builds")
    }

    // The window loses its mirror mid-stream: the next patch doesn't fit the new one, which asks
    // for every row.
    do {
      let r = try start()
      try Data().write(to: URL(fileURLWithPath: r.go))
      t.expect(rig.wait { children(r.mirror).count >= 9 })
      r.mirrors.sessions.removeAll()
      // Before the turn ends, which sends every row anyway.
      t.expect(rig.wait { children(r.mirror).count >= 10 } && r.mirror.status == .working, "the new mirror caught up mid-turn")
      try finish(r, r.client, "lost mirror")
    }

    // The first thing a new mirror gets is a later row, whole. It has nowhere to go yet, so the
    // patches after it must not count as applied either.
    do {
      let r = try start()
      r.client.settle()
      r.mirrors.sessions.removeAll()
      try Data("second".utf8).write(to: URL(fileURLWithPath: r.go), options: .atomic)
      t.expect(rig.wait { children(r.mirror, of: "q").count == 4 }, "the later subagent's row shows")
      t.eq(r.mirror.items.count, 3)
      t.eq(children(r.mirror).count, 5)
      try Data().write(to: URL(fileURLWithPath: r.go + ".more"))
      try finish(r, r.client, "new mirror before a whole row")
    }

    // A new window attaches mid-stream, keeping the old window's mirrors.
    do {
      let r = try start()
      try Data().write(to: URL(fileURLWithPath: r.go))
      t.expect(rig.wait { children(r.mirror).count >= 9 })
      try r.client.handOff()
      let next = try r.reopen()
      try finish(r, next, "reattached")
      t.expect(next.patchedRows > 0, "patches resume after a reattach")
    }

    round += 1
    let r = try Round(rig, script, project, round, host: nil, window: nil)
    bridges.append(r.bridge)
    defer { try? r.client.quit() }
    let info = ThreadInfo(projectID: project.id, agent: "fake", cwd: rig.dir.path)
    @MainActor func newMirror() -> ThreadSession { r.client.session(info, spec: AgentSpec.defaults[0], cached: []) }
    func update(_ id: String, parent: String?, agent: Bool = false, text: String? = nil) -> JSON {
      var claude: [String: JSON] = ["toolName": agent ? "Agent" : "Read"]
      claude["parentToolUseId"] = parent.map(JSON.string)
      var u: [String: JSON] = ["sessionUpdate": "tool_call_update", "toolCallId": .string(id), "title": .string("call \(id)"),
        "_meta": .object(["claudeCode": .object(claude)])]
      if let text { u["content"] = [["type": "content", "content": ["type": "text", "text": .string(text)]]] }
      return .object(u)
    }
    func say(_ text: String) -> JSON { ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(text)]] }
    /// Every byte: `==` takes "\u{E9}" and "e\u{301}" for the same text.
    func bytes(_ items: [ChatItem]) throws -> Data {
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      return try encoder.encode(items)
    }
    /// `updates` go through a session the way an agent's do, and are flushed.
    @MainActor func feed(_ s: ThreadSession, _ updates: [JSON]) {
      for u in updates { s.handleUpdate("", u) }
      s.flushStream()
    }

    // The same, step by step.
    do {
      let source = ThreadSession(thread: info, spec: AgentSpec.defaults[0])
      let host = SessionWire.PatchingHost(source)
      feed(source, [say("first")])
      _ = try host.delivery()
      let mirror = newMirror()
      feed(source, [update("p", parent: nil, agent: true), update("a", parent: "p")])
      let whole = try host.delivery()
      t.eq(try SessionWire.patchedRows(whole), 0)
      t.expect(try !SessionWire.replay(whole, to: mirror), "a row past the end asks for the rest")
      t.eq(mirror.items, [])
      feed(source, [update("b", parent: "p")])
      let patch = try host.delivery()
      t.eq(try SessionWire.patchedRows(patch), 1)
      t.expect(try !SessionWire.replay(patch, to: mirror), "a patch to a row never shown doesn't fit")
      feed(source, [say("more")])
      t.expect(try !SessionWire.replay(host.delivery(), to: mirror), "nor is an ordinary later row enough")
      t.expect(try SessionWire.replay(host.delivery(full: true), to: mirror))
      t.eq(try bytes(mirror.items), try bytes(source.items))

      // One lost patch: the next for that row doesn't fit, and leaves the row whole.
      feed(source, [update("c", parent: "p")])
      _ = try host.delivery()
      let before = try bytes(mirror.items)
      feed(source, [update("d", parent: "p")])
      t.expect(try !SessionWire.replay(host.delivery(), to: mirror))
      t.eq(try bytes(mirror.items), before)
      t.expect(try SessionWire.replay(host.delivery(full: true), to: mirror))
      t.eq(try bytes(mirror.items), try bytes(source.items))
    }

    // Text that changes only in how its accents are encoded still crosses.
    do {
      let source = ThreadSession(thread: info, spec: AgentSpec.defaults[0])
      let host = SessionWire.PatchingHost(source)
      let mirror = newMirror()
      func texts(_ accent: String) -> [JSON] {
        [update("p", parent: nil, agent: true, text: "report \(accent)"), update("a", parent: "p", text: "caf\(accent)"),
          update("n", parent: "p", agent: true, text: "nested \(accent)"), update("d", parent: "n", text: "deep \(accent)")]
      }
      t.eq("\u{E9}", "e\u{301}")
      feed(source, texts("\u{E9}"))
      t.expect(try SessionWire.replay(host.delivery(), to: mirror))
      feed(source, texts("e\u{301}"))
      let delivery = try host.delivery()
      t.eq(try SessionWire.patchedRows(delivery), 1)
      t.expect(try SessionWire.replay(delivery, to: mirror))
      guard case .text(let shown)? = mirror.items.first?.tool?.subagent?.children.first?.tool?.content.first else { return t.fail("no text") }
      t.eq(Array(shown.utf8), Array("cafe\u{301}".utf8))
      t.eq(try bytes(mirror.items), try bytes(source.items))
      t.eq(try bytes(mirror.rows.map(\.item)), try bytes(source.items))
    }

    // Random edits, several to a delivery, with the mirror replaced now and then and deliveries
    // repeated late. It either has the host's exact bytes or says it doesn't.
    do {
      let source = ThreadSession(thread: info, spec: AgentSpec.defaults[0])
      let host = SessionWire.PatchingHost(source)
      var mirror = newMirror()
      var random = SplitMix(seed: 7)
      let big = String(repeating: "a line of output\n", count: 2_000)
      var last: Data?
      var patched = 0, gaps = 0
      for step in 0..<1_000 {
        for _ in 0..<(1 + random.next() % 3) {
          let parent = ["p", "q"][Int(random.next() % 2)]
          let accent = ["\u{E9}", "e\u{301}"][Int(random.next() % 2)]
          switch random.next() % 12 {
          case 0: feed(source, [update(parent, parent: nil, agent: true, text: "report \(accent)")])
          case 1: feed(source, [update("nested-\(parent)", parent: parent, agent: true)])
          case 2: feed(source, [update("inner-\(random.next() % 9)", parent: "nested-\(parent)", text: accent)])
          case 3: feed(source, [say("x"), update("top-\(step)", parent: nil)])
          case 4 where step % 7 == 0: source.items = source.items  // a full resend
          case 5 where step % 9 == 0: source.items = Array(source.items.dropLast())
          default:
            feed(source, [update("\(parent)-\(random.next() % 40)", parent: parent, text: step % 50 == 1 ? big : accent),
              update("\(parent)-\(random.next() % 40)", parent: parent)])
          }
        }
        if random.next() % 12 == 0 { mirror = newMirror() }
        if random.next() % 12 == 0, let last { try SessionWire.replay(last, to: mirror) }
        let delivery = try host.delivery()
        patched += try SessionWire.patchedRows(delivery)
        last = delivery
        if try !SessionWire.replay(delivery, to: mirror) {
          gaps += 1
          last = try host.delivery(full: true)
          t.expect(try SessionWire.replay(last!, to: mirror), "full rows always fit")
        }
        guard try bytes(mirror.items) == bytes(source.items) else { return t.fail("step \(step): the mirror differs from the host") }
      }
      t.expect(patched > 300 && gaps > 30, "\(patched) patches, \(gaps) gaps")

      // The point of it: one event costs its own size, not the subagent's.
      feed(source, (0..<20).map { update("big-\($0)", parent: "p", text: big) })
      _ = try host.delivery()
      feed(source, [update("tiny", parent: "p")])
      let one = try host.delivery().count
      let whole = try host.delivery(full: true).count
      t.expect(one < 10_000 && whole > 500_000, "\(one) bytes instead of \(whole)")
    }
  }
}

private struct SplitMix: RandomNumberGenerator {
  var seed: UInt64
  mutating func next() -> UInt64 {
    seed &+= 0x9E37_79B9_7F4A_7C15
    var z = seed
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}
