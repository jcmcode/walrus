import Foundation
import WalrusCore

/// "Send now" on a queued follow-up: `_session/steering` into the running turn, and every
/// way the agent can decline it, against the scriptable fake agent (direct sessions).
func steeringTests(_ t: T) throws {
  MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }

    @MainActor func users(_ s: ThreadSession) -> [String] { s.items.filter { $0.kind == .user }.map(\.text) }
    @MainActor func replies(_ s: ThreadSession) -> [String] { s.items.filter { $0.kind == .assistant }.map(\.text) }
    @MainActor func waiting(_ s: ThreadSession) -> [String] {
      let hidden = s.hiddenQueuedIDs
      return s.items.filter { hidden.contains($0.id) }.map(\.text)
    }
    @MainActor func consistent(_ s: ThreadSession) -> Bool { s.rows.map(\.id) == s.items.map(\.id) }
    @MainActor func id(_ s: ThreadSession, _ text: String) -> String? {
      s.queuedIDs.flatMap { ids in s.queued.firstIndex(of: text).map { ids[$0] } }
    }

    // Injected: the agent reads it inside the running turn, and it never becomes a turn.
    do {
      let (s, _) = rig.session(flags: ["--steer"])
      s.send("hold")
      t.expect(rig.wait { s.isConnected && s.status == .working })
      t.expect(s.steeringSupported)
      s.send("go left")
      s.send("later")
      t.eq(s.queued, ["go left", "later"])
      t.eq(waiting(s), ["go left", "later"])
      t.eq(s.steerableIDs, s.queuedIDs ?? [])
      guard let steer = id(s, "go left") else { return t.fail("no queued id") }
      s.steerQueued(steer)
      t.eq(s.queued, ["later"])
      t.eq(s.steerableIDs, [])
      t.expect(s.hasPendingPrompts)
      t.expect(rig.wait { replies(s).first == "steered=go left" }, "the turn read the steer")
      t.expect(rig.wait { s.status == .idle && replies(s).last == "pong mode=auto" }, "the follow-up behind it runs next")
      t.eq(users(s), ["hold", "go left", "later"])
      let steered = s.items.firstIndex { $0.text == "go left" }
      let answer = s.items.firstIndex { $0.text == "steered=go left" }
      t.expect(steered != nil && answer != nil && steered! < answer!, "the steered bubble sits before what answered it")
      t.eq(s.items.first { $0.text == "go left" }?.awaitingSend, nil)
      t.expect(consistent(s))
      s.send("count")
      t.expect(rig.wait { replies(s).last == "prompts=3" }, "a steer is not a session/prompt")
      t.eq(s.steerableIDs, [])
      s.terminateNow()
    }

    // Refused: it stays first in the queue, says why, and goes once the turn ends.
    do {
      let (s, _) = rig.session(flags: ["--steer"])
      s.send("hold")
      t.expect(rig.wait { s.isConnected && s.status == .working })
      s.send("refuse")
      s.send("after")
      guard let steer = id(s, "refuse") else { return t.fail("no queued id") }
      s.steerQueued(steer)
      t.expect(rig.wait { s.status == .idle && replies(s).count == 3 })
      t.eq(replies(s), ["held", "pong mode=auto", "pong mode=auto"])
      t.eq(users(s), ["hold", "refuse", "after"])
      t.expect(s.items.contains { $0.kind == .info && $0.text.contains("not now") })
      t.expect(consistent(s))
      s.terminateNow()
    }

    // The turn ended before the steer was read: the agent hands it back and it runs as
    // the next turn, still ahead of what was queued after it.
    do {
      let (s, _) = rig.session(flags: ["--steer"])
      s.send("sleep")
      t.expect(rig.wait { s.isConnected && s.status == .working })
      _ = rig.wait(0.3) { false }
      s.send("first")
      s.send("second")
      guard let steer = id(s, "first") else { return t.fail("no queued id") }
      s.steerQueued(steer)
      t.expect(rig.wait { s.status == .idle && replies(s).count == 3 })
      t.eq(users(s), ["sleep", "first", "second"])
      t.eq(replies(s), ["woke", "pong mode=auto", "pong mode=auto"])
      t.eq(waiting(s), [])
      s.terminateNow()
    }

    // Stop while the steer waits for its answer: handed back, it returns to the composer
    // with the rest of the queue instead of starting a turn after the Stop.
    do {
      let (s, _) = rig.session(flags: ["--steer"])
      var back: [String] = []
      s.onPromptsReturned = { _, prompts in back += prompts.map(\.text) }
      s.send("sleep")
      t.expect(rig.wait { s.isConnected && s.status == .working })
      _ = rig.wait(0.3) { false }
      s.send("mine")
      s.send("queued")
      guard let steer = id(s, "mine") else { return t.fail("no queued id") }
      s.steerQueued(steer)
      t.expect(rig.wait { !s.items.filter { $0.text == "mine" && $0.dispatched == true }.isEmpty || !s.hasPendingPrompts })
      _ = rig.wait(0.2) { false }
      s.cancel()
      t.expect(rig.wait { s.status == .idle && !s.hasPendingPrompts })
      t.eq(Set(back), ["mine", "queued"])
      t.eq(users(s), ["sleep"])
      t.expect(consistent(s))
      s.terminateNow()
    }

    // Stop while the steer waits for its answer, then a new follow-up: only the steer comes
    // back, and the prompt sent after the Stop still runs.
    do {
      let (s, _) = rig.session(flags: ["--steer"])
      var back: [String] = []
      s.onPromptsReturned = { _, prompts in back += prompts.map(\.text) }
      s.send("sleep")
      t.expect(rig.wait { s.isConnected && s.status == .working && s.promptWritten })
      s.send("steered")
      guard let steer = id(s, "steered") else { return t.fail("no queued id") }
      s.steerQueued(steer)
      t.expect(rig.wait { s.items.contains { $0.text == "steered" && $0.dispatched == true } })
      _ = rig.wait(0.2) { false }
      s.cancel()
      s.send("after stop")
      t.expect(rig.wait { s.status == .idle && !s.hasPendingPrompts && replies(s).last == "pong mode=auto" })
      t.eq(back, ["steered"])
      t.eq(users(s), ["sleep", "after stop"])
      t.expect(consistent(s))
      s.terminateNow()
    }

    // A reply still streaming when a follow-up is queued stays one message, and the
    // follow-up's bubble lands below it.
    do {
      let (s, _) = rig.session(flags: ["--steer"])
      s.send("drip")
      t.expect(rig.wait { replies(s) == ["drip one "] })
      s.send("next")
      t.eq(waiting(s), ["next"])
      t.eq(s.rows.count, s.items.count)
      t.expect(rig.wait { s.status == .idle && replies(s).count == 2 })
      t.eq(replies(s), ["drip one drip two", "pong mode=auto"])
      t.eq(s.items.filter { $0.kind != .info }.map(\.text), ["drip", "drip one drip two", "next", "pong mode=auto"])
      t.eq(waiting(s), [])
      s.terminateNow()
    }

    // A prompt held for Retry after a crash isn't a queued follow-up: it stays on screen.
    do {
      let (s, _) = rig.session(flags: ["--steer"])
      s.send("crash")
      t.expect(rig.wait { s.status == .error && s.retryItemID != nil })
      t.eq(s.hiddenQueuedIDs, [])
      t.eq(users(s), ["crash"])
      s.terminateNow()
    }

    // An agent without the extension offers nothing to steer.
    do {
      let (s, _) = rig.session()
      s.send("sleep")
      t.expect(rig.wait { s.isConnected && s.status == .working })
      s.send("x")
      t.expect(!s.steeringSupported)
      t.eq(s.steerableIDs, [])
      if let x = id(s, "x") { s.steerQueued(x) }
      t.eq(s.queued, ["x"])
      s.terminateNow()
    }
  }
}

/// "Send now" against the real Claude and Codex adapters on this machine. Only with
/// WALRUS_LIVE=1 (it spends tokens):
///   WALRUS_LIVE=1 swift run walrus-tests sessions.steer.live
/// Each agent is asked for a slow shell command; once the tool call is running, a steer
/// tells it to answer with a code word instead. The code word has to arrive within the same
/// turn (the session never goes idle before it), and the steer never becomes a turn.
func steeringLiveTests(_ t: T) throws {
  guard ProcessInfo.processInfo.environment["WALRUS_LIVE"] == "1" else {
    print("  (skipped; set WALRUS_LIVE=1)")
    return
  }
  MainActor.assumeIsolated {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-steer-live-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    @MainActor func wait(_ timeout: TimeInterval, _ cond: () -> Bool) -> Bool {
      let deadline = Date().addingTimeInterval(timeout)
      while !cond() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
      return cond()
    }
    for (agent, mode) in [("claude", "bypassPermissions"), ("codex", "agent-full-access")] {
      guard let spec = AgentSpec.defaults.first(where: { $0.id == agent }) else { t.fail("no \(agent) spec"); continue }
      var info = ThreadInfo(projectID: UUID(), agent: agent, cwd: dir.path)
      info.mode = mode
      let s = ThreadSession(thread: info, spec: spec)
      defer { s.terminateNow() }
      s.send("Run the shell command `sleep 45 && echo finished` and wait for it. Then reply with just the word DONE.")
      guard wait(120, { s.isConnected && s.status == .working }) else { t.fail("\(agent): turn started"); continue }
      t.expect(s.steeringSupported, "\(agent) advertises steering")
      guard wait(120, { s.items.contains { $0.kind == .tool } }) else { t.fail("\(agent): the tool call started"); continue }
      s.send("Stop waiting for that command. Reply right now with only the word PINEAPPLE.")
      guard let id = s.steerableIDs.first else { t.fail("\(agent): nothing steerable mid-turn"); continue }
      let started = Date()
      s.steerQueued(id)
      var wentIdleEarly = false
      let answered = wait(90) {
        if s.status != .working && !s.items.contains(where: { $0.kind == .assistant && $0.text.contains("PINEAPPLE") }) {
          wentIdleEarly = true
        }
        return s.items.contains { $0.kind == .assistant && $0.text.contains("PINEAPPLE") }
      }
      t.expect(answered, "\(agent): the steer was answered")
      t.expect(!wentIdleEarly, "\(agent): answered inside the running turn")
      print("  \(agent): answered \(String(format: "%.1f", Date().timeIntervalSince(started)))s after the steer")
      t.expect(wait(120) { s.status == .idle }, "\(agent): turn ended")
      let users = s.items.filter { $0.kind == .user }
      t.eq(users.count, 2)
      t.expect(users.allSatisfy { $0.awaitingSend == nil && $0.dispatched == nil }, "\(agent): both prompts shown as sent")
      if let steer = s.items.firstIndex(where: { $0.kind == .user && $0.text.contains("PINEAPPLE") }),
        let answer = s.items.firstIndex(where: { $0.kind == .assistant && $0.text.contains("PINEAPPLE") }) {
        t.expect(steer < answer, "\(agent): the steer sits above its answer")
      }
      t.expect(!s.hasPendingPrompts, "\(agent): nothing left queued")
      print("  \(agent) transcript:", s.items.map { "\($0.kind):\($0.text.prefix(40))" })
    }
  }
}
