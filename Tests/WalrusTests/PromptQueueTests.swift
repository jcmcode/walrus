import Foundation
import WalrusCore

/// Queued follow-ups that survive Stop and a crash, retry of an interrupted prompt, and the
/// turn timer, against the scriptable fake agent (direct sessions).
func promptQueueTests(_ t: T) throws {
  MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }

    @MainActor final class Inbox {
      var prompts: [ReturnedPrompt] = []
      var texts: [String] { prompts.map(\.text) }
    }
    @MainActor func watch(_ s: ThreadSession) -> Inbox {
      let inbox = Inbox()
      s.onPromptsReturned = { _, back in inbox.prompts += back }
      return inbox
    }
    @MainActor func users(_ s: ThreadSession) -> [String] { s.items.filter { $0.kind == .user }.map(\.text) }
    @MainActor func replies(_ s: ThreadSession) -> [String] { s.items.filter { $0.kind == .assistant }.map(\.text) }
    /// Rows and items must describe the same transcript after rows are removed.
    @MainActor func consistent(_ s: ThreadSession) -> Bool { s.rows.map(\.id) == s.items.map(\.id) }
    /// The agent has the prompt: the turn task ran and wrote it.
    @MainActor func busy(_ s: ThreadSession) {
      t.expect(rig.wait { s.status == .working })
      _ = rig.wait(0.3) { false }
    }

    // Stop mid-turn: the waiting follow-ups go back, in order, and their bubbles leave.
    do {
      let (s, _) = rig.session()
      let inbox = watch(s)
      s.send("sleep")
      t.expect(rig.wait { s.isConnected })
      busy(s)
      t.expect(s.turnStarted != nil, "a running turn has a start time")
      let file = Attachment(kind: .file, path: rig.script.path)
      s.send("second")
      s.send("third", attachments: [file])
      t.eq(s.queued, ["second", "third"])
      t.eq(s.queuedIDs?.count, 2)
      t.eq(users(s), ["sleep", "second", "third"])
      s.cancel()
      t.eq(inbox.texts, ["second", "third"])
      t.eq(inbox.prompts.last?.attachments, [file])
      t.eq(s.queued, [])
      t.eq(users(s), ["sleep"])  // sent, so it stays
      t.expect(consistent(s))
      // The fake ignores session/cancel and finishes its turn.
      t.expect(rig.wait { s.status == .idle })
      t.eq(s.turnStarted, nil)
      let woke = s.items.first { $0.text == "woke" }
      t.expect((woke?.worked ?? 0) >= 2, "the reply carries the turn's duration")
      t.eq(s.rows.first { $0.item.text == "woke" }?.item.worked, woke?.worked)
      s.send("count")
      t.expect(rig.wait { replies(s).last == "prompts=2" }, "the returned prompts were never sent")
      t.expect(s.items.last?.worked == nil, "a turn under a second shows no duration")

      // Stop before the prompt is written: the agent never got it either.
      s.send("never sent")
      s.cancel()
      s.cancel()  // a second Stop returns nothing twice
      t.eq(inbox.texts, ["second", "third", "never sent"])
      t.expect(!users(s).contains("never sent"))
      t.expect(rig.wait { s.status == .idle })
      s.send("count")
      t.expect(rig.wait { replies(s).last == "prompts=3" })

      // Remove one waiting follow-up and edit another.
      s.send("sleep")
      busy(s)
      s.send("a")
      s.send("b")
      s.send("c")
      let ids = s.queuedIDs ?? []
      t.eq(ids.count, 3)
      inbox.prompts = []
      s.removeQueued(ids[1], edit: false)
      t.eq(s.queued, ["a", "c"])
      t.eq(inbox.texts, [])
      s.removeQueued(ids[0], edit: true)
      t.eq(s.queued, ["c"])
      t.eq(inbox.texts, ["a"])
      t.expect(!users(s).contains("a") && !users(s).contains("b") && users(s).contains("c"))
      t.expect(consistent(s))
      s.removeQueued("no such prompt", edit: true)
      t.eq(inbox.texts, ["a"])
      // The reply to "sleep" came after the queued bubble and still gets its duration.
      t.expect(rig.wait { replies(s).last == "pong mode=auto" && s.status == .idle }, "the kept follow-up runs")
      t.expect((s.items.last { $0.text == "woke" }?.worked ?? 0) >= 2)
      s.removeQueued(ids[2], edit: true)  // already ran: stays in the transcript
      t.eq(inbox.texts, ["a"])
      t.expect(users(s).contains("c"))
      s.terminateNow()
    }

    // A crash with a queue: the interrupted prompt keeps its bubble and can be retried,
    // the ones behind it go back to the composer.
    do {
      let (s, pidfile) = rig.session()
      let inbox = watch(s)
      s.send("hello")
      t.expect(rig.wait { s.status == .idle && replies(s) == ["pong mode=auto"] })
      t.eq(s.retryItemID, nil)
      let file = Attachment(kind: .file, path: rig.script.path)
      s.send("crashonce", attachments: [file])
      s.send("after one")
      s.send("after two")
      t.expect(rig.wait { s.status == .error })
      t.eq(inbox.texts, ["after one", "after two"])
      t.eq(users(s), ["hello", "crashonce"])
      t.eq(s.items.last?.kind, .error)
      t.eq(s.retryItemID, s.items.last?.id)
      t.eq(s.turnStarted, nil)
      t.expect(consistent(s))
      @MainActor func agentPID() -> String? { try? String(contentsOfFile: pidfile, encoding: .utf8) }
      let firstPID = agentPID()
      s.retry()
      t.eq(s.retryItemID, nil)
      t.expect(rig.wait { s.status == .idle && replies(s).last == "recovered" }, "retry reconnects and resends")
      t.eq(users(s), ["hello", "crashonce"])  // no second bubble
      t.eq(s.items.last { $0.kind == .user }?.attachments, [file])
      t.expect(firstPID != nil && agentPID() != firstPID, "a new agent process ran the retry")
      s.retry()  // nothing left to retry
      t.eq(s.status, .idle)
      t.eq(s.queued, [])

      // A refused prompt leaves the agent running. Retry resends it on the same connection.
      s.send("reject")
      t.expect(rig.wait { s.status == .error })
      t.eq(s.retryItemID, s.items.last?.id)
      s.retry()
      t.expect(rig.wait { s.status == .error && s.items.filter { $0.kind == .error }.count == 3 })
      t.eq(users(s).filter { $0 == "reject" }.count, 1)
      // A new message supersedes the failed one.
      s.send("count")
      t.eq(s.retryItemID, nil)
      t.expect(rig.wait { s.status == .idle && replies(s).last?.hasPrefix("prompts=") == true })
      s.retry()
      t.eq(s.status, .idle)

      // Shutting the session down gives the queue back as well.
      s.send("sleep")
      busy(s)
      s.send("held")
      inbox.prompts = []
      s.shutdown()
      t.eq(inbox.texts, ["held"])
      t.expect(!users(s).contains("held"))
    }

    // The agent never starts: the first prompt stays as the one to retry, the rest return.
    do {
      let spec = AgentSpec(id: "missing", name: "Missing", command: [rig.dir.appendingPathComponent("no-such-agent").path])
      let s = ThreadSession(thread: ThreadInfo(projectID: UUID(), agent: "missing", cwd: rig.dir.path), spec: spec)
      let inbox = watch(s)
      s.send("first")
      s.send("second")
      t.expect(rig.wait { s.status == .error })
      t.eq(inbox.texts, ["second"])
      t.eq(users(s), ["first"])
      t.eq(s.retryItemID, s.items.last?.id)
      s.retry()
      t.expect(rig.wait { s.status == .error && s.items.filter { $0.kind == .error }.count == 2 })
      t.eq(users(s), ["first"])
      t.eq(s.retryItemID, s.items.last?.id)
      // Terminal UI threads don't retry here.
      s.handedOff = true
      t.eq(s.retryItemID, nil)
      s.retry()
      t.eq(s.items.filter { $0.kind == .error }.count, 2)
    }

    // A mode that can't be restored holds the queue for a mode pick: nothing to retry.
    do {
      let (s, _) = rig.session(mode: "bad")
      let inbox = watch(s)
      s.send("hello")
      t.expect(rig.wait { s.status == .error && s.modeRestoreFailed })
      t.eq(s.retryItemID, nil)
      t.eq(s.queued, ["hello"])
      t.eq(inbox.texts, [])
      s.terminateNow()
    }

    // Nobody reads a subagent's composer, and an older window can't take prompts back:
    // both keep the old behaviour (queue dropped, bubbles kept, "Cancelled.").
    for subagent in [true, false] {
      let (s, _) = rig.session(subagent: subagent)
      s.returnsUnsentPrompts = subagent
      let inbox = watch(s)
      s.send("sleep")
      busy(s)
      s.send("follow-up")
      s.cancel()
      t.eq(inbox.texts, [])
      t.eq(s.queued, [])
      t.eq(users(s), ["sleep", "follow-up"])
      s.terminateNow()
    }

    t.eq(ReturnedPrompt.mergedDraft("typing", returning: [.init(text: "one"), .init(text: ""), .init(text: "two")]),
      "one\n\ntwo\n\ntyping")
    t.eq(ReturnedPrompt.mergedDraft(nil, returning: [.init(text: "one")]), "one")
    t.eq(ReturnedPrompt.mergedDraft("  ", returning: []), "")
    t.eq(TurnDuration.label(0.4), "0s")
    t.eq(TurnDuration.label(59.9), "59s")
    t.eq(TurnDuration.label(192), "3m 12s")
    t.eq(TurnDuration.label(3 * 3600 + 4 * 60 + 5), "3h 04m")
  }
}

/// Messages between a host and a window of different builds, in both directions.
func sessionWireTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    let thread = ThreadInfo(projectID: UUID(), agent: "claude", cwd: "/tmp")
    let s = ThreadSession(thread: thread, spec: AgentSpec.defaults[0], cachedItems: [
      ChatItem(id: "u1", kind: .user, text: "hi"), ChatItem(id: "a1", kind: .assistant, text: "done", worked: 192),
    ])
    s.stageForSnapshot(queued: ["next"], failed: ("again", "boom"))
    s.turnStarted = Date(timeIntervalSince1970: 1_700_000_000)
    let current = try SessionWire.delivery(s, returned: [ReturnedPrompt(text: "back")])

    // Newer host, this window.
    let now = try SessionWire.decode(current)
    t.eq(now.queued, ["next"])
    t.eq(now.queuedIDs, s.queuedIDs)
    t.eq(now.retryItemID, s.retryItemID)
    t.expect(now.retryItemID != nil)
    t.eq(now.turnStarted, s.turnStarted)
    t.eq(now.worked.first { $0 != nil } ?? nil, 192)
    t.eq(now.features.map(Set.init), Set(SessionHostFeature.all))
    t.eq(now.returned, [["back"]])

    // Older host, this window: every addition reads as absent, nothing fails.
    let old = try SessionWire.decode(try SessionWire.legacyDelivery(current))
    t.eq(old.queued, ["next"])
    t.eq(old.queuedIDs, nil)
    t.eq(old.retryItemID, nil)
    t.eq(old.turnStarted, nil)
    t.expect(old.worked.allSatisfy { $0 == nil })
    t.eq(old.features, nil)
    t.eq(old.returned, [])

    // Newer host, older window: the extra fields are ignored.
    t.eq(try SessionWire.legacyQueue(current), ["next"])

    // Older window, this host: every v1 action still decodes.
    let legacy = try SessionWire.legacyActions(thread: thread)
    t.eq(legacy.count, 9)
    t.expect(legacy.allSatisfy(SessionWire.decodes))
    // This window, older host: the new actions don't decode there, so they are gated.
    for action in [try SessionWire.retryAction(), try SessionWire.unqueueAction()] {
      t.expect(SessionWire.decodes(action))
      t.expect(!SessionWire.legacyDecodes(action))
    }

    // An old transcript has no duration; a new one keeps it.
    let saved = #"[{"id":"a","kind":"assistant","text":"x","date":0}]"#
    t.eq(try JSONDecoder().decode([ChatItem].self, from: Data(saved.utf8)).first?.worked, nil)
    let item = ChatItem(kind: .assistant, text: "x", worked: 12.5)
    t.eq(try JSONDecoder().decode(ChatItem.self, from: try JSONEncoder().encode(item)).worked, 12.5)
  }
}

/// The same features through a real session host, then against a host and a window that
/// each play the older build.
func sessionHostQueueTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    let helper = Bundle.main.executableURL!
    let pidfile = rig.dir.appendingPathComponent("hosted.pid").path
    let spec = AgentSpec(id: "fake", name: "Fake", command: [rig.python, rig.script.path, pidfile])
    let project = Project(name: "Test", path: rig.dir.path)
    var config = WalrusConfig()
    config.agents = [spec]

    @MainActor final class Window {
      var mirrors: [UUID: ThreadSession] = [:]
      var returned: [String] = []
    }
    var round = 0
    /// A host with its own store, and a window attached to it.
    @MainActor func open(host: [String]? = nil, window: [String]? = nil) throws -> (SessionHostClient, ThreadSession, Window) {
      round += 1
      let dir = rig.dir.appendingPathComponent("round-\(round)")
      let store = Store(stateURL: dir.appendingPathComponent("state.json"), threadsDir: dir.appendingPathComponent("threads"))
      let thread = ThreadInfo(projectID: project.id, agent: "fake", cwd: rig.dir.path)
      var index = AppState()
      index.projects = [project]
      index.threads = [thread]
      store.save(index)
      store.flush()
      let client = try SessionHostClient(helper: helper, store: store, handoffs: dir.appendingPathComponent("handoffs"),
        bridgePath: "/tmp/walrus-queue-test-\(UUID()).sock", hostFeatures: host, windowFeatures: window)
      let state = Window()
      client.sessionForDelivery = { [weak client] info in
        if let s = state.mirrors[info.id] { return s }
        guard let client else { return nil }
        let s = client.session(info, spec: spec, cached: [])
        s.onPromptsReturned = { _, back in state.returned += back.map(\.text) }
        state.mirrors[info.id] = s
        return s
      }
      try client.start()
      try client.configure(config, projects: [project])
      return (client, client.sessionForDelivery!(thread)!, state)
    }
    @MainActor func users(_ s: ThreadSession) -> [String] { s.items.filter { $0.kind == .user }.map(\.text) }

    // Current host and window.
    do {
      let (client, s, window) = try open()
      defer { try? client.quit() }
      t.eq(client.hostFeatures, Set(SessionHostFeature.all))
      s.send("sleep")
      t.expect(rig.wait { s.status == .working && s.turnStarted != nil }, "the mirror sees the turn's start")
      _ = rig.wait(0.3) { false }
      s.send("a")
      s.send("b")
      t.expect(rig.wait { s.queued == ["a", "b"] && s.queuedIDs?.count == 2 })
      t.eq(users(s), ["sleep", "a", "b"])
      s.removeQueued(s.queuedIDs![0], edit: true)
      t.expect(rig.wait { window.returned == ["a"] && s.queued == ["b"] }, "an edit comes back in a delivery")
      t.eq(users(s), ["sleep", "b"])  // the mirror took the rebuilt transcript
      s.cancel()
      t.expect(rig.wait { window.returned == ["a", "b"] && s.queued.isEmpty })
      t.eq(users(s), ["sleep"])
      t.expect(rig.wait { s.status == .idle && s.turnStarted == nil })
      t.expect((s.items.first { $0.text == "woke" }?.worked ?? 0) >= 2, "the duration reaches the mirror")

      s.send("crashonce")
      s.send("tail")
      t.expect(rig.wait { s.status == .error && s.retryItemID != nil })
      t.eq(s.retryItemID, s.items.last?.id)
      t.expect(rig.wait { window.returned == ["a", "b", "tail"] })
      t.eq(users(s), ["sleep", "crashonce"])
      s.retry()
      t.eq(s.retryItemID, nil)  // hidden at once, so a second click can't resend
      s.retry()
      t.expect(rig.wait { s.status == .idle && s.items.last { $0.kind == .assistant }?.text == "recovered" })
      t.eq(users(s), ["sleep", "crashonce"])
      t.eq(s.retryItemID, nil)
    }

    // A host from before the feature list: the controls are hidden and the new actions
    // are never sent, so nothing can fail to decode there.
    try? FileManager.default.removeItem(atPath: pidfile + ".crashed")
    do {
      let (client, s, _) = try open(host: [])
      defer { try? client.quit() }
      t.eq(client.hostFeatures, [])
      s.send("sleep")
      t.expect(rig.wait { s.status == .working })
      _ = rig.wait(0.3) { false }
      s.send("a")
      t.expect(rig.wait { s.queued == ["a"] })
      t.eq(s.queuedIDs, nil)  // shown, not editable
      s.removeQueued("anything", edit: true)
      client.settle()
      t.eq(s.queued, ["a"])
      t.expect(s.status != .error, "no action the host can't decode went out")
      t.expect(rig.wait(15) { s.status == .idle && s.queued.isEmpty })
      s.send("crashonce")
      t.expect(rig.wait { s.status == .error })
      client.settle()
      t.eq(s.retryItemID, nil)
      let errors = s.items.filter { $0.kind == .error }.count
      s.retry()
      client.settle()
      t.eq(s.items.filter { $0.kind == .error }.count, errors)
      // The thread still works the old way: send again.
      s.send("count")
      t.expect(rig.wait { s.status == .idle && s.items.last { $0.kind == .assistant }?.text.hasPrefix("prompts=") == true })
    }

    // A window from before the list: the host keeps the bubbles and sends nothing back.
    do {
      let (client, s, window) = try open(window: [])
      defer { try? client.quit() }
      s.send("sleep")
      t.expect(rig.wait { s.status == .working })
      _ = rig.wait(0.3) { false }
      s.send("a")
      t.expect(rig.wait { s.queued == ["a"] })
      s.cancel()
      t.expect(rig.wait { s.queued.isEmpty })
      t.expect(rig.wait(15) { s.status == .idle })
      client.settle()
      t.eq(window.returned, [])
      t.eq(users(s), ["sleep", "a"])
    }
  }
}
