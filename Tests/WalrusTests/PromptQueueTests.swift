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
      // Not with its agent switched off in Settings.
      let enabled = s.spec
      var off = enabled
      off.enabled = false
      s.updateSpec(off)
      s.retry()
      t.expect(s.retryItemID != nil && s.status == .error, "a disabled agent is not retried")
      s.updateSpec(enabled)
      let crashed = s.items.last { $0.kind == .user }?.id ?? ""
      s.retry()
      t.eq(s.retryItemID, nil)
      // The attempt waits for the reconnect, but it is not a follow-up: it owns a bubble
      // with history under it, so it is not listed and can't be removed or edited.
      t.eq(s.queued, [])
      t.eq(s.queuedIDs, [])
      inbox.prompts = []
      s.removeQueued(crashed, edit: true)
      t.eq(inbox.texts, [])
      t.eq(users(s), ["hello", "crashonce"])
      t.expect(rig.wait { s.status == .idle && replies(s).last == "recovered" }, "retry reconnects and resends")
      t.eq(users(s), ["hello", "crashonce"])  // no second bubble
      t.eq(s.items.first { $0.id == crashed }?.resent, 1)  // the agent had it once already
      t.eq(s.rows.first { $0.id == crashed }?.item.resent, 1)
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

    // Output still in the stream buffer survives a queued row being removed or edited.
    do {
      let (s, _) = rig.session()
      let inbox = watch(s)
      s.send("sleep")
      busy(s)
      s.send("a")
      s.send("b")
      let ids = s.queuedIDs ?? []
      func chunk(_ text: String) -> JSON {
        ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(text)]]
      }
      s.handleUpdate("", chunk("buffered one"))
      s.removeQueued(ids[0], edit: false)
      t.expect(replies(s).contains("buffered one"), "a removal keeps the reply that was being buffered")
      var saved: [ChatItem] = []
      s.onItemsChange = { saved = $0 }
      s.handleUpdate("", chunk(" and two"))
      s.cancel()
      t.expect(replies(s).contains("buffered one and two"), "Stop keeps it too")
      t.eq(inbox.texts, ["b"])
      t.expect(consistent(s))
      // Saved at once, not when the stopped turn eventually ends.
      t.eq(saved.filter { $0.kind == .user }.map(\.text), ["sleep"])
      t.expect(saved.contains { $0.text == "buffered one and two" })
      s.terminateNow()
    }

    // Shut down, switched to the terminal or quit while a prompt is still being prepared:
    // the agent never got it, so it goes back too instead of staying as a sent-looking bubble.
    for stop in ["shutdown", "terminal", "quit"] {
      let (s, _) = rig.session()
      let inbox = watch(s)
      s.send("hello")
      t.expect(rig.wait { s.status == .idle && replies(s).count == 1 })
      let file = Attachment(kind: .file, path: rig.script.path)
      s.send("preparing", attachments: [file])  // the turn starts; nothing is written yet
      s.send("behind")
      t.eq(s.status, .working)
      switch stop {
      case "shutdown": s.shutdown()
      case "terminal": s.handedOff = true
      default: s.terminateNow()
      }
      t.expect(inbox.texts == ["preparing", "behind"], stop)
      t.eq(inbox.prompts.first?.attachments, [file])
      t.expect(Set(inbox.prompts.compactMap(\.id)).count == 2, "each return has its own id")
      t.expect(users(s) == ["hello"], stop)
      t.expect(consistent(s))
      _ = rig.wait(0.2) { false }
      t.eq(users(s), ["hello"])
      if stop != "quit" { s.terminateNow() }
    }

    // With nothing to take prompts back, a quit keeps the bubbles rather than lose the text.
    do {
      let (s, _) = rig.session()
      s.send("hello")
      t.expect(rig.wait { s.status == .idle && replies(s).count == 1 })
      s.send("one")
      s.send("two")
      s.returnsUnsentPrompts = false
      s.terminateNow()
      t.eq(users(s), ["hello", "one", "two"])
      // Prompts a window never came back for return to the transcript, marked unsent.
      s.putBack([ReturnedPrompt(id: "r1", text: "lost"), ReturnedPrompt(text: "", attachments: [
        Attachment(kind: .file, path: rig.script.path)])])
      t.eq(users(s), ["hello", "one", "two", "lost", ""])
      t.eq(s.items.first { $0.kind == .info }?.text, "Not sent to the agent:")
      t.eq(s.items.last?.attachments?.count, 1)
      t.expect(consistent(s))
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
      t.eq(s.items.first?.resent, nil)  // it never reached an agent
      // Stop while the attempt waits to connect drops the attempt, never its bubble.
      s.retry()
      s.cancel()
      t.eq(inbox.texts, ["second"])
      t.eq(users(s), ["first"])
      t.eq(s.queued, [])
      t.expect(rig.wait { s.status == .error && s.items.filter { $0.kind == .error }.count == 3 })
      t.eq(s.retryItemID, nil)
      s.send("again")
      t.expect(rig.wait { s.status == .error && s.items.filter { $0.kind == .error }.count == 4 })
      t.eq(s.retryItemID, s.items.last?.id)
      // Terminal UI threads don't retry here.
      s.handedOff = true
      t.eq(s.retryItemID, nil)
      s.retry()
      t.eq(s.items.filter { $0.kind == .error }.count, 4)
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
      if subagent {
        // A parent may be waiting on this very prompt: shown, with nothing to remove it by.
        t.eq(s.queued, ["follow-up"])
        t.eq(s.queuedIDs, nil)
        s.removeQueued(s.items.last?.id ?? "", edit: true)
        t.eq(s.queued, ["follow-up"])
      }
      s.cancel()
      t.eq(inbox.texts, [])
      t.eq(s.queued, [])
      t.eq(users(s), ["sleep", "follow-up"])
      s.terminateNow()
    }

    // A subagent's failure is its parent's to handle: no Retry, and the queue is dropped
    // the old way.
    do {
      let (s, _) = rig.session(subagent: true)
      let inbox = watch(s)
      s.send("crash")
      s.send("after")
      t.expect(rig.wait { s.status == .error })
      t.eq(s.retryItemID, nil)
      s.retry()
      t.eq(s.status, .error)
      t.eq(inbox.texts, [])
      t.eq(users(s), ["crash", "after"])
    }

    // A session/load replay after a Retry: the agent's history can hold the prompt twice
    // under the one bubble shown here, and must not be appended as a new turn.
    do {
      var again = ChatItem(id: "u", kind: .user, text: "A")
      let cache = [again, ChatItem(kind: .assistant, text: "half"), ChatItem(kind: .error, text: "boom"),
        ChatItem(kind: .assistant, text: "done")]
      let replay = [ChatItem(kind: .user, text: "A"), ChatItem(kind: .assistant, text: "half"),
        ChatItem(kind: .user, text: "A"), ChatItem(kind: .assistant, text: "done")]
      t.eq(ThreadSession.replayTail(cache: cache, replay: replay).map(\.text), ["A", "done"])  // uncounted
      again.resent = 1
      let counted = [again] + cache.dropFirst()
      t.eq(ThreadSession.replayTail(cache: counted, replay: replay), [])
      // The agent only kept one of them: still nothing to add.
      t.eq(ThreadSession.replayTail(cache: counted, replay: Array(replay.suffix(2))), [])
      // Turns continued elsewhere are still appended after it.
      let more = replay + [ChatItem(kind: .user, text: "B"), ChatItem(kind: .assistant, text: "b")]
      t.eq(ThreadSession.replayTail(cache: counted, replay: more).map(\.text), ["B", "b"])
      t.eq(ThreadSession.replayTail(cache: [], replay: replay).count, 4)
      again.resent = .max  // a damaged count is bounded
      t.eq(ThreadSession.replayTail(cache: [again], replay: replay), [])
    }

    // Returned prompts are saved with their ids in one write, and taken at most once.
    do {
      let url = rig.dir.appendingPathComponent("drafts.json")
      let a = UUID()
      let store = DraftStore(url: url, delay: 60)  // only a synchronous write can land
      t.expect(!store.hasTakenReturn("r1"))
      store.takeReturns(["r1", "r2"], into: [a: "back\n\ntyping"])
      let onDisk = try? Data(contentsOf: url)
      t.eq(onDisk.map(DraftStore.decode), [a: "back\n\ntyping"])
      t.eq(onDisk.map(DraftStore.decodeReturns), ["r1", "r2"])
      t.expect(store.hasTakenReturn("r1") && !store.hasTakenReturn("r3"))
      // A relaunch still knows them, and a later ordinary save keeps them.
      let reopened = DraftStore(url: url, delay: 0)
      t.expect(reopened.hasTakenReturn("r2"))
      reopened.save([a: "typing on"])
      reopened.flush()
      t.eq((try? Data(contentsOf: url)).map(DraftStore.decodeReturns), ["r1", "r2"])
      t.eq(DraftStore(url: url).load(keeping: [a]), [a: "typing on"])
      reopened.takeReturns((0..<DraftStore.maxReturnReceipts).map { "n\($0)" }, into: [:])
      t.expect(!reopened.hasTakenReturn("r1") && reopened.hasTakenReturn("n0"))
      t.eq(DraftStore.decodeReturns(Data(#"{"returned":[1,"x",null]}"#.utf8)), ["x"])
      t.eq(DraftStore.decodeReturns(Data("garbage".utf8)), [])
      let memory = DraftStore(url: nil)
      memory.takeReturns(["m"], into: [a: "x"])
      t.expect(memory.hasTakenReturn("m"))
      t.eq(memory.latest, [a: "x"])
    }

    t.eq(ReturnedPrompt.mergedDraft("typing", returning: [.init(text: "one"), .init(text: ""), .init(text: "two")]),
      "one\n\ntwo\n\ntyping")
    t.eq(ReturnedPrompt.mergedDraft(nil, returning: [.init(text: "one")]), "one")
    t.eq(ReturnedPrompt.mergedDraft("  ", returning: []), "")
    t.eq(TurnDuration.label(0.4), "0s")
    t.eq(TurnDuration.label(59.9), "59s")
    t.eq(TurnDuration.label(192), "3m 12s")
    t.eq(TurnDuration.label(3 * 3600 + 4 * 60 + 5), "3h 04m")
    // A damaged saved duration is left out instead of trapping the conversion.
    for bad in [1e20, -1, .infinity, -.infinity, .nan, TurnDuration.longest + 1] {
      t.eq(TurnDuration.label(bad), nil)
    }
    let damaged = #"[{"id":"a","kind":"assistant","text":"x","date":0,"worked":1e20}]"#
    t.eq((try? JSONDecoder().decode([ChatItem].self, from: Data(damaged.utf8)))?.first?.worked.flatMap(TurnDuration.label), nil)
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
    let current = try SessionWire.delivery(s, returned: [ReturnedPrompt(id: "r1", text: "back")])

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
    t.eq(now.returnedIDs, ["r1"])
    // A return from a host that predates receipts has no id and still decodes.
    let bare = try SessionWire.decode(try SessionWire.delivery(s, returned: [ReturnedPrompt(text: "back")]))
    t.eq(bare.returned, [["back"]])
    t.eq(bare.returnedIDs, [nil])
    t.eq(try JSONDecoder().decode(ReturnedPrompt.self, from: Data(#"{"text":"t","attachments":[]}"#.utf8)),
      ReturnedPrompt(text: "t"))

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

    // Retry names the error it was shown under; one sent without (a window from before
    // that) still decodes, and reads as naming none.
    t.eq(try SessionWire.retryErrorID(try SessionWire.retryAction("e7")), "e7")
    t.eq(try SessionWire.retryErrorID(try SessionWire.retryAction(nil)), nil)
    t.eq(try SessionWire.retryErrorID(Data(#"{"retry":{}}"#.utf8)), nil)
    var resent = ChatItem(kind: .user, text: "x")
    resent.resent = 2
    t.eq(try JSONDecoder().decode(ChatItem.self, from: try JSONEncoder().encode(resent)).resent, 2)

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
      // A click for an error that is no longer the host's current one resends nothing.
      let shown = s.retryItemID
      SessionWire.retry(client, thread: s.thread, errorID: "an earlier error")
      client.settle()
      _ = rig.wait(0.3) { false }
      t.eq(s.status, .error)
      t.eq(s.retryItemID, shown)
      t.eq(s.items.filter { $0.kind == .error }.count, 1)
      s.retry()
      t.eq(s.retryItemID, nil)  // hidden at once, so a second click can't resend
      s.retry()
      t.expect(rig.wait { s.status == .idle && s.items.last { $0.kind == .assistant }?.text == "recovered" })
      t.eq(users(s), ["sleep", "crashonce"])
      t.eq(s.retryItemID, nil)
      t.eq(s.items.first { $0.text == "crashonce" }?.resent, 1)

      // A replacement host has no failed prompt to resend: the mirror stops offering one.
      s.send("crash")
      t.expect(rig.wait { s.status == .error && s.retryItemID != nil })
      client.reconnect([s])
      t.eq(s.retryItemID, nil)

      // Stop Agents and Quit with a queue: it comes back in the quit reply.
      s.send("sleep")
      t.expect(rig.wait { s.status == .working })
      _ = rig.wait(0.3) { false }
      s.send("at quit")
      t.expect(rig.wait { s.queued == ["at quit"] })
      try client.quit()
      t.eq(window.returned, ["a", "b", "tail", "at quit"])
    }

    // A returned prompt stays with the host until the window says it saved it. A window
    // that dies first is sent it again, under the same id, so it can skip a repeat; one
    // that did answer is not. A window that can't take prompts gets the bubbles back.
    for receipts in [false, true] {
      try? FileManager.default.removeItem(atPath: pidfile + ".crashed")
      let dir = rig.dir.appendingPathComponent("receipts-\(receipts)")
      let store = Store(stateURL: dir.appendingPathComponent("state.json"), threadsDir: dir.appendingPathComponent("threads"))
      let thread = ThreadInfo(projectID: project.id, agent: "fake", cwd: rig.dir.path)
      var index = AppState()
      index.projects = [project]
      index.threads = [thread]
      store.save(index)
      store.flush()
      let bridge = "/tmp/walrus-queue-test-\(UUID()).sock"
      @MainActor final class Seen {
        var mirror: ThreadSession?
        var returned: [ReturnedPrompt] = []
      }
      /// A window whose process is `owner`, so killing that plays a crash. The first one
      /// starts the host; without `receipts` that host doesn't list them, so no window
      /// ever acknowledges a return, as if each died just before it could.
      @MainActor func attach(window: [String]? = nil) throws -> (SessionHostClient, Seen, Process) {
        let owner = Process()
        owner.executableURL = URL(fileURLWithPath: "/bin/sleep")
        owner.arguments = ["120"]
        try owner.run()
        let client = try SessionHostClient(helper: helper, store: store, handoffs: dir.appendingPathComponent("handoffs"),
          bridgePath: bridge, grace: 60, owner: owner.processIdentifier,
          hostFeatures: receipts ? nil : SessionHostFeature.all.filter { $0 != SessionHostFeature.returnReceipts.rawValue },
          windowFeatures: window)
        let seen = Seen()
        client.sessionForDelivery = { [weak client] info in
          if let s = seen.mirror { return s }
          guard let client else { return nil }
          let s = client.session(info, spec: spec, cached: [])
          s.onPromptsReturned = { _, back in seen.returned += back }
          seen.mirror = s
          return s
        }
        try client.start()
        try client.configure(config, projects: [project])
        return (client, seen, owner)
      }
      @MainActor func crash(_ client: SessionHostClient, _ owner: Process) {
        client.abandon()
        owner.terminate()
        owner.waitUntilExit()
        _ = rig.wait(0.3) { false }
      }

      let (first, one, firstOwner) = try attach()
      let s = first.sessionForDelivery!(thread)!
      s.send("sleep")
      t.expect(rig.wait { s.status == .working })
      _ = rig.wait(0.3) { false }
      s.send("a")
      s.send("b")
      t.expect(rig.wait { s.queuedIDs?.count == 2 })
      s.removeQueued(s.queuedIDs![0], edit: true)
      t.expect(rig.wait { one.returned.map(\.text) == ["a"] })
      t.expect(one.returned.first?.id != nil, "a return crosses the socket with its id")
      first.settle()  // a receipt, when this host takes them, has arrived
      crash(first, firstOwner)  // the turn is still running, so the host waits for a window

      let (second, two, secondOwner) = try attach()
      t.expect(rig.wait { two.mirror != nil })
      second.settle()
      if receipts {
        t.expect(two.returned.isEmpty, "acknowledged: not sent again")
      } else {
        t.expect(two.returned == one.returned, "unacknowledged: sent again, same id")
      }
      // While no window is attached, a Stop's returns are kept for the next one.
      two.mirror?.cancel()
      t.expect(rig.wait { two.returned.map(\.text).last == "b" })
      let held = two.returned
      if !receipts {
        crash(second, secondOwner)
        // A window from before returns can't take them: their bubbles go back instead.
        let (third, three, thirdOwner) = try attach(window: [])
        t.expect(rig.wait { three.mirror != nil })
        third.settle()
        t.eq(three.returned, [])
        let rows = three.mirror?.items ?? []
        t.eq(rows.filter { $0.kind == .user }.map(\.text), ["sleep", "a", "b"])
        t.expect(rows.contains { $0.kind == .info && $0.text == "Not sent to the agent:" })
        t.eq(Set(rows.filter { $0.kind == .user }.map(\.id)).isSuperset(of: Set(held.compactMap(\.id))), true)
        try third.quit()
        thirdOwner.terminate()
      } else {
        try second.quit()
        secondOwner.terminate()
      }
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
