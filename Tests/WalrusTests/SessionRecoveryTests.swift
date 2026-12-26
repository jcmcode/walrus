import Foundation
import WalrusCore

/// Lost sessions, agents that never answer a Stop, refused turns with a queue, and what counts as
/// work left, with direct sessions.
func sessionRecoveryTests(_ t: T) throws {
  withFakeAgent(t) { rig in
    func mark(_ path: String) { FileManager.default.createFile(atPath: path, contents: nil) }
    @MainActor func users(_ s: ThreadSession) -> [String] { s.items.filter { $0.kind == .user }.map(\.text) }
    @MainActor func replies(_ s: ThreadSession) -> Int { s.items.filter { $0.kind == .assistant }.count }
    @MainActor func notices(_ s: ThreadSession) -> [String] { s.items.filter { $0.kind == .info }.map(\.text) }
    /// The blocks of every prompt the agent got.
    func prompts(_ pidfile: String) -> [[String]] {
      ((try? String(contentsOfFile: pidfile + ".history", encoding: .utf8)) ?? "").split(separator: "\n")
        .compactMap { try? JSON.parse(String($0)) }.map { ($0.array ?? []).compactMap { $0["text"]?.string } }
    }
    @MainActor func hello(_ flags: [String]) -> (ThreadSession, String) {
      let (s, pidfile) = rig.session(flags: ["--replay"] + flags)
      s.send("remember blue")
      t.expect(rig.wait { s.status == .idle && replies(s) == 1 }, "first turn")
      s.shutdown()
      return (s, pidfile)
    }

    // The session is gone, or the agent can't load any: the next prompt carries the chat once.
    for flags in [[String](), ["--no-load"]] {
      let (s, pidfile) = hello(flags)
      defer { s.terminateNow() }
      if flags.isEmpty { mark(pidfile + ".gone") }
      s.connect()
      t.expect(rig.wait { s.isConnected && s.status == .idle }, "a new session")
      t.expect(s.thread.pendingAgentHandoff != nil)
      t.expect(notices(s).last?.contains("next message carries a text record") == true, notices(s).last ?? "none")
      // Reconnecting before anything is said adds no second notice.
      s.shutdown()
      s.connect()
      t.expect(rig.wait { s.isConnected && s.status == .idle })
      t.eq(notices(s).count, 1)
      s.send("which color?")
      t.expect(rig.wait { s.status == .idle && replies(s) == 2 }, "answers in the new session")
      let sent = prompts(pidfile)
      t.eq(sent.count, 2)
      t.eq(sent.last?.count, 2)
      t.expect(sent.last?.first?.contains("remember blue") == true && sent.last?.first?.contains("earlier session") == true)
      t.expect(sent.last?.first?.contains("another coding agent") == false, "it is the same agent")
      t.eq(sent.last?.last, "which color?")
      t.eq(s.thread.pendingAgentHandoff, nil)
      t.expect(notices(s).last?.contains("carried a text record of it (all 2 rows)") == true, notices(s).last ?? "none")
      t.eq(users(s), ["remember blue", "which color?"])
      s.send("and now?")
      t.expect(rig.wait { s.status == .idle && replies(s) == 3 })
      t.eq(prompts(pidfile).last, ["and now?"])
    }

    // A prompt sent while it reconnects, and a Retry of one only the lost session had, carry it too.
    do {
      let (s, pidfile) = hello([])
      defer { s.terminateNow() }
      mark(pidfile + ".gone")
      s.send("crashonce")
      t.expect(rig.wait { s.status == .error && s.retryItemID != nil })
      t.eq(prompts(pidfile).last?.count, 2)
      s.retry()
      t.expect(rig.wait { s.status == .idle && s.items.last?.text == "recovered" }, "Retry runs in a third session")
      t.eq(prompts(pidfile).last?.count, 2)
      t.expect(prompts(pidfile).last?.first?.contains("remember blue") == true)
      t.eq(prompts(pidfile).last?.last, "crashonce")
      t.eq(users(s), ["remember blue", "crashonce"])
    }

    // Nothing was said yet, so nothing was lost: no promise of a record.
    do {
      let (s, pidfile) = rig.session()
      defer { s.terminateNow() }
      s.connect()
      t.expect(rig.wait { s.isConnected })
      s.shutdown()
      mark(pidfile + ".gone")
      s.connect()
      t.expect(rig.wait { s.isConnected })
      t.eq(s.thread.pendingAgentHandoff, nil)
      t.expect(notices(s).last?.hasSuffix("Started a new one.") == true)
    }

    // An agent that doesn't answer Stop is ended by the next one, once it had time to.
    do {
      let (s, _) = rig.session()
      defer { s.terminateNow() }
      s.forceStopDelay = .milliseconds(400)
      var back: [String] = [], ends: [String?] = []
      s.onPromptsReturned = { _, prompts in back += prompts.map(\.text) }
      s.onTurnEnd = { _, reason in ends.append(reason) }
      s.send("hang")
      t.expect(rig.wait { s.promptWritten })
      let pid = s.agentPID
      s.cancel()
      s.cancel()  // too soon: only asks again
      t.expect(s.status == .working && s.isConnected && !s.canForceStop)
      s.send("typed after Stop")
      t.expect(rig.wait { s.canForceStop }, "the next Stop is a force stop")
      t.expect(s.isConnected, "nothing is ended without a second Stop")
      s.cancel()
      t.eq(s.status, .idle)
      t.expect(!s.canForceStop && !s.isConnected)
      t.eq(back, ["typed after Stop"])
      t.eq(ends, ["cancelled"])
      t.eq(s.items.last?.text, "Stopped the agent. Your next message reconnects.")
      t.expect(pid != nil && rig.wait { !FakeAgentRig.alive(pid) }, "the process is gone")
      s.send("hello")
      t.expect(rig.wait { s.status == .idle && replies(s) == 1 }, "the next message reconnects")
      // An answered Stop leaves nothing armed for the next turn.
      s.send("hold")
      t.expect(rig.wait { s.promptWritten })
      s.cancel()
      t.expect(rig.wait { s.status == .idle })
      s.send("hang")
      t.expect(rig.wait { s.promptWritten })
      _ = rig.wait(0.7) { false }
      t.expect(!s.canForceStop)
    }

    // While it starts, one Stop is enough, and the waiting prompts come back.
    do {
      let (s, pidfile) = rig.session()
      defer { s.terminateNow() }
      mark(pidfile + ".hang")
      var back: [String] = []
      var settled = 0
      s.onPromptsReturned = { _, prompts in back += prompts.map(\.text) }
      s.onSettled = { settled += 1 }
      s.send("one")
      s.send("two")
      t.expect(rig.wait { FakeAgentRig.alive(s.agentPID) && FileManager.default.fileExists(atPath: pidfile) })
      let pid = s.agentPID
      t.eq(settled, 0)
      s.cancel()
      t.eq(s.status, .idle)
      t.eq(back, ["one", "two"])
      t.eq(s.items, [])
      t.expect(rig.wait { settled == 1 && !FakeAgentRig.alive(pid) })
      try? FileManager.default.removeItem(atPath: pidfile + ".hang")
      s.send("one")
      t.expect(rig.wait { s.status == .idle && replies(s) == 1 }, "and it can start again")
    }

    // Settled is never reported between the queue emptying and its turn starting.
    do {
      let (s, _) = rig.session()
      defer { s.terminateNow() }
      var early = 0
      s.onSettled = { if replies(s) < 3, !s.items.isEmpty { early += 1 } }
      for text in ["a", "b", "c"] { s.send(text) }
      t.expect(rig.wait { replies(s) == 3 && s.status == .idle })
      t.eq(early, 0)
    }

    // A refused turn with a queue: one error, Retry for that prompt, the rest back in order.
    do {
      let (s, pidfile) = rig.session(flags: ["--replay"])
      defer { s.terminateNow() }
      var back: [String] = [], errors = 0
      s.onPromptsReturned = { _, prompts in back += prompts.map(\.text) }
      s.onError = { _, _ in errors += 1 }
      s.send("subfail")
      s.send("then this")
      s.send("and this")
      t.expect(rig.wait { s.status == .error })
      _ = rig.wait(0.3) { false }
      t.eq(errors, 1)
      t.eq(prompts(pidfile), [["subfail"]])
      t.eq(back, ["then this", "and this"])
      t.eq(users(s), ["subfail"])
      t.eq(s.retryItemID, s.items.last?.id)
      t.expect(s.isConnected)
      // The foreground subagent went with its turn.
      t.eq(s.subagents.map(\.info.status), [.stopped])
      t.expect(!s.hasWorkForUpdate)
    }

    // A background subagent outlives its turn, and is work the agent can't be stopped over.
    do {
      let (s, _) = rig.session()
      defer { s.terminateNow() }
      s.send("background")
      t.expect(rig.wait { s.status == .idle && s.subagents.count == 1 })
      t.expect(!s.isBusy && !s.hasPendingPrompts && s.hasWorkForUpdate)
      s.shutdown()
      t.expect(!s.hasWorkForUpdate)
      // One that never launched has nobody to report its end.
      s.send("bgdenied")
      t.expect(rig.wait { s.status == .idle && s.subagents.count == 2 })
      t.eq(s.subagents.last?.info.status, .failed)
      t.expect(!s.hasWorkForUpdate)
    }

    // A crash after the record went out but before that was saved: the session's own history says it
    // has a prompt, so the record isn't sent twice. An empty session still gets it.
    for delivered in [true, false] {
      let (s, pidfile) = hello([])
      mark(pidfile + ".gone")
      s.connect()
      t.expect(rig.wait { s.isConnected && s.status == .idle })
      let (thread, items) = (s.thread, s.items)
      t.expect(thread.pendingAgentHandoff != nil)
      try? FileManager.default.removeItem(atPath: pidfile + ".history")  // the lost session's
      var saved = items
      if delivered {
        s.send("which color?")
        t.expect(rig.wait { s.status == .idle && replies(s) == 2 })
        saved += s.items.suffix(2)
      }
      s.shutdown()
      try? FileManager.default.removeItem(atPath: pidfile + ".gone")
      let next = ThreadSession(thread: thread, spec: s.spec, cachedItems: saved)
      defer { next.terminateNow() }
      next.connect()
      t.expect(rig.wait { next.isConnected && next.status == .idle })
      t.eq(next.thread.pendingAgentHandoff == nil, delivered)
      t.expect(notices(next).last?.contains(delivered ? "(all 2 rows)" : "next message carries") == true, notices(next).last ?? "none")
      next.send("and now?")
      t.expect(rig.wait { next.status == .idle && next.items.last?.kind == .assistant && users(next).last == "and now?" })
      t.eq(prompts(pidfile).last?.count, delivered ? 1 : 2)
    }

    // The longer a save takes, the rarer it is while streaming, up to a limit.
    t.eq([0, 0.01, 0.2, 5].map { ThreadSession.saveDelay(cost: $0) }, [1, 1, 4, 15])
    let slow = Store(stateURL: rig.dir.appendingPathComponent("s.json"), threadsDir: rig.dir) { _, _ in usleep(120_000) }
    let (s, _) = rig.session()
    s.persistTranscript(in: slow)
    t.eq(s.saveCost?(), 0)
    slow.saveTranscript(s.thread.id, [])
    slow.flush()
    t.expect((s.saveCost?() ?? 0) >= 0.12)
  }
}

/// A parent's `wait` when its subagent is stopped before it starts, and results read after a
/// relaunch, through a real bridge.
func subagentRecoveryTests(_ t: T) throws {
  try withFakeAgent(t) { rig in
    let pidfile = rig.dir.appendingPathComponent("child.pid").path
    let spec = AgentSpec(id: "fake", name: "Fake", command: [rig.python, rig.script.path, pidfile])
    let bridge = SubagentBridgeServer(socketPath: "/tmp/walrus-recovery-\(UUID().uuidString.prefix(8)).sock",
      keyFileURL: rig.dir.appendingPathComponent("bridge.key"))
    let coordinator = SubagentCoordinator(bridge: bridge, helperPath: "/bin/echo", catalogURL: nil,
      stagingBaseDir: rig.dir.appendingPathComponent("bridge-sessions"))
    coordinator.installedCheck = { _ in true }
    let host = FakeSubagentHost(config: WalrusConfig(agents: [spec], subagentsEnabled: true), coordinator: coordinator)
    host.onNewSession = { s, thread in
      s.onTurnEnd = { info, reason in coordinator.noteTurnFinished(info.id, stopReason: reason) }
      s.onError = { info, message in coordinator.noteTurnError(info.id, message: message) }
      s.onCancel = { coordinator.noteSessionCancelled(thread.id) }
      s.onSettled = { coordinator.noteSettled(thread.id) }
    }
    defer { host.shutdownAll() }
    let parent = ThreadInfo(projectID: UUID(), agent: "fake", cwd: rig.dir.path)
    host.threads = [parent]
    try bridge.start()
    let client = SubagentBridgeClient(socketPath: bridge.socketPath, token: bridge.register(threadID: parent.id, depth: 0))
    try client.connect()
    defer { client.close() }

    final class Reply { var json: JSON? }
    @MainActor func start(_ tool: String, _ args: JSON) -> Reply {
      let reply = Reply()
      DispatchQueue.global().async {
        let answer = try? client.requestSync("bridge/call", params: ["tool": .string(tool), "arguments": args])
        DispatchQueue.main.async { reply.json = (answer?["text"]?.string).flatMap { try? JSON.parse($0) } ?? .null }
      }
      return reply
    }
    @MainActor func call(_ tool: String, _ args: JSON) -> JSON {
      let reply = start(tool, args)
      t.expect(rig.wait { reply.json != nil }, "\(tool) answered")
      return reply.json ?? .null
    }

    // Stopped by the user, or shut down for good, while `initialize` hangs.
    FileManager.default.createFile(atPath: pidfile + ".hang", contents: nil)
    for stop in ["stop", "shutdown"] {
      let spawned = start("spawn_agent", ["agent": "fake", "prompt": "hi", "wait": true])
      t.expect(rig.wait { host.sessions.values.contains { $0.status == .starting && $0.agentPID != nil } })
      let child = host.sessions.values.first { $0.status == .starting }
      _ = rig.wait(0.2) { false }
      t.expect(spawned.json == nil, "the parent waits")
      if stop == "stop" { child?.cancel() } else { child?.shutdown() }
      t.expect(rig.wait(5) { spawned.json != nil }, "the parent's wait returns: \(stop)")
      t.eq(spawned.json?["status"]?.string, "idle")
      t.eq(spawned.json?["timed_out"]?.bool, nil)
      if stop == "stop" { t.eq(spawned.json?["stop_reason"]?.string, "cancelled") }
    }
    try? FileManager.default.removeItem(atPath: pidfile + ".hang")

    // After a relaunch there is no session: the answer comes from the saved transcript.
    host.sessions = [:]
    @MainActor func child(_ title: String, _ rows: [ChatItem]) -> JSON {
      let info = ThreadInfo(projectID: parent.projectID, agent: "fake", title: title, cwd: rig.dir.path,
        parentThreadID: parent.id, subagentDepth: 1)
      host.threads.append(info)
      host.saved[info.id] = rows
      return .string(info.id.uuidString.lowercased())
    }
    let done = child("done", [ChatItem(kind: .user, text: "look"), ChatItem(kind: .assistant, text: "Found three bugs.")])
    let failed = child("failed", [ChatItem(kind: .user, text: "look"), ChatItem(kind: .error, text: "usage limit")])
    let waited = call("wait_agents", ["subagent_ids": [done, failed]])["subagents"]?.array ?? []
    t.eq(waited.map { $0["output"]?.string }, ["Found three bugs.", nil])
    t.eq(waited.map { $0["turns"]?.int }, [1, 1])
    t.eq(waited.map { $0["status"]?.string }, ["idle", "error"])
    t.eq(waited.last?["error"]?.string, "usage limit")
    t.eq(call("agent_status", ["subagent_id": done])["output"]?.string, "Found three bugs.")
    let cancelled = call("cancel_agent", ["subagent_id": failed])
    t.eq(cancelled["error"]?.string, "usage limit")
    t.eq(cancelled["turns"]?.int, 1)
    let all = call("agent_status", [:])["subagents"]?.array ?? []
    t.eq(all.first { $0["subagent_id"] == done }?["last_output_preview"]?.string, "Found three bugs.")
    t.expect(host.sessions.isEmpty, "reading starts nothing")
  }
}

/// The force stop through a real session host: the window learns when it is due.
func hostedForceStopTests(_ t: T) throws {
  try withFakeAgent(t) { rig in
    let spec = AgentSpec(id: "fake", name: "Fake",
      command: [rig.python, rig.script.path, rig.dir.appendingPathComponent("hosted.pid").path])
    let project = Project(name: "Test", path: rig.dir.path)
    let store = makeStore(in: rig.dir.appendingPathComponent("store"))
    let thread = ThreadInfo(projectID: project.id, agent: "fake", cwd: rig.dir.path)
    store.seed(project, [thread])
    let client = try SessionHostClient(helper: Bundle.main.executableURL!, store: store,
      handoffs: rig.dir.appendingPathComponent("handoffs"), bridgePath: "/tmp/walrus-force-\(UUID()).sock")
    let mirrors = Mirrors()
    mirrors.serve(client) { _ in spec }
    try client.start()
    defer { try? client.quit() }
    try client.configure(WalrusConfig(agents: [spec]), projects: [project])
    let s = client.sessionForDelivery!(thread)!
    s.send("hang")
    t.expect(rig.wait { s.status == .working && s.items.first?.awaitingSend != true && s.agentPID != nil })
    let pid = s.agentPID
    s.cancel()
    t.expect(!s.canForceStop)
    t.expect(rig.wait(12) { s.canForceStop }, "the host says the Stop went unanswered")
    t.eq(s.status, .working)
    s.cancel()
    t.expect(rig.wait { s.status == .idle && !s.canForceStop && !s.isConnected }, "force stopped")
    t.expect(rig.wait { !FakeAgentRig.alive(pid) })
    t.eq(s.items.last?.text, "Stopped the agent. Your next message reconnects.")
  }
}
