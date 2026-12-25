import Foundation
import WalrusCore

/// Starts a subagent with five finished calls, waits for the file named by its argument, streams
/// more of its calls (one a nested subagent's), then ends the turn.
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
    @MainActor func children(_ s: ThreadSession) -> [ChatItem] { s.items.last?.tool?.subagent?.children ?? [] }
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
      t.eq(shown.last?.tool?.subagent?.children.first { $0.tool?.id == "n" }?.tool?.subagent?.children.count, 12)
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

    // Random edits, with deliveries lost and repeated. A mirror that missed one never shows a mix:
    // it reports the gap, and the full rows settle it.
    do {
      round += 1
      let r = try Round(rig, script, project, round, host: nil, window: nil)
      bridges.append(r.bridge)
      defer { try? r.client.quit() }
      let info = ThreadInfo(projectID: project.id, agent: "fake", cwd: rig.dir.path)
      let source = ThreadSession(thread: info, spec: AgentSpec.defaults[0])
      let mirror = r.client.session(info, spec: AgentSpec.defaults[0], cached: [])
      let host = SessionWire.PatchingHost()
      var random = SplitMix(seed: 7)
      func update(_ id: String, parent: String?, agent: Bool = false, text: String? = nil) -> JSON {
        var claude: [String: JSON] = ["toolName": agent ? "Agent" : "Read"]
        claude["parentToolUseId"] = parent.map(JSON.string)
        var u: [String: JSON] = ["sessionUpdate": "tool_call_update", "toolCallId": .string(id), "title": .string("call \(id)"),
          "_meta": .object(["claudeCode": .object(claude)])]
        if let text { u["content"] = [["type": "content", "content": ["type": "text", "text": .string(text)]]] }
        return .object(u)
      }
      let big = String(repeating: "a line of output\n", count: 20_000)
      for parent in ["p", "q"] { source.handleUpdate("", update(parent, parent: nil, agent: true)) }
      rig.wait { source.items.count == 2 }
      var last: Data?
      var patched = 0, gaps = 0
      for step in 0..<300 {
        let parent = ["p", "q"][Int(random.next() % 2)]
        switch random.next() % 10 {
        case 0: source.handleUpdate("", update(parent, parent: nil, agent: true, text: "report \(step)"))
        case 1: source.handleUpdate("", update("nested-\(parent)", parent: parent, agent: true))
        case 2: source.handleUpdate("", update("inner-\(step)", parent: "nested-\(parent)"))
        case 3: source.handleUpdate("", ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "x"]])
        case 4: source.items = source.items  // a full resend
        default:
          source.handleUpdate("", update("\(parent)-\(random.next() % 40)", parent: parent, text: step % 50 == 1 ? big : "out \(step)"))
        }
        let before = source.items
        rig.wait(0.02) { source.items != before }
        // Every row here counts as edited: patches have to cope with unchanged ones.
        let delivery = try host.delivery(source, changedRows: step == 0 ? nil : IndexSet(source.items.indices))
        let patches = try SessionWire.patchedRows(delivery)
        patched += patches
        if random.next() % 8 == 0 { continue }  // lost
        if random.next() % 8 == 0, let last { try SessionWire.replay(last, to: mirror) }  // late
        last = delivery
        if try !SessionWire.replay(delivery, to: mirror) {
          gaps += 1
          t.expect(patches > 0, "only a patch can fail to fit")
          t.expect(try SessionWire.replay(host.delivery(source, changedRows: nil), to: mirror), "full rows always fit")
        }
        guard mirror.items == source.items else { return t.fail("step \(step): the mirror differs from the host") }
      }
      t.expect(patched > 100 && gaps > 5, "\(patched) patches, \(gaps) gaps")

      // The point of it: one event costs its own size, not the subagent's.
      source.handleUpdate("", update("tiny", parent: "p"))
      rig.wait { source.items.contains { $0.tool?.subagent?.children.contains { $0.tool?.id == "tiny" } == true } }
      let whole = try SessionWire.delivery(source, returned: []).count
      let one = try host.delivery(source, changedRows: IndexSet(source.items.indices)).count
      t.expect(one < 10_000 && whole > 300_000, "\(one) bytes instead of \(whole)")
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
