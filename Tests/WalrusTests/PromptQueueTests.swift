import Foundation
import WalrusCore

/// Queued follow-ups that survive Stop and a crash, retry of an interrupted prompt, and the
/// turn timer, against the scriptable fake agent (direct sessions).
func promptQueueTests(_ t: T) throws {
  withFakeAgent(t) { rig in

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
      t.expect(rig.wait { s.status == .working && s.promptWritten })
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

    // A large image takes a while to encode. Stop meanwhile either withdraws the prompt or is
    // written after it: never a cancel the idle agent ignores, followed by the prompt.
    do {
      let (s, pidfile) = rig.session(flags: ["--image", "--log"])
      let inbox = watch(s)
      s.send("hello")
      t.expect(rig.wait { s.status == .idle && replies(s).count == 1 })
      let big = rig.dir.appendingPathComponent("big.png")
      var bytes = Data(count: 24 << 20)
      bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
      try? bytes.write(to: big)
      let image = Attachment(kind: .image, path: big.path, mimeType: "image/png")
      @MainActor func methods() -> [String] {
        ((try? String(contentsOfFile: pidfile + ".log", encoding: .utf8)) ?? "")
          .split(separator: "\n").map(String.init).filter { $0.hasPrefix("session/prompt") || $0 == "session/cancel" }
      }
      // Stopped while it is still being prepared: withdrawn and returned, never written.
      s.send("withdrawn", attachments: [image])
      s.cancel()
      t.eq(inbox.texts, ["withdrawn"])
      t.eq(inbox.prompts.first?.attachments, [image])
      t.expect(rig.wait { s.status == .idle })
      // Stopped the moment it counts as sent: the cancel follows it on the wire.
      s.send("count", attachments: [image])
      t.expect(rig.wait(20) { s.promptWritten })
      s.cancel()
      t.expect(rig.wait(20) { s.status == .idle })
      t.expect(rig.wait(5) { methods().count == 3 })
      t.eq(methods(), ["session/prompt", "session/prompt", "session/cancel"])
      t.eq(inbox.texts, ["withdrawn"])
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
      // The host stopping with no window: the queue and a prompt never written stay, but
      // under a line saying so, and marked so a replay is not lined up against them.
      let (m, _) = rig.session()
      m.send("hello")
      t.expect(rig.wait { m.status == .idle && replies(m).count == 1 })
      m.send("preparing", attachments: [Attachment(kind: .file, path: rig.script.path)])
      m.send("waiting")
      m.returnsUnsentPrompts = false
      m.marksUnsentPrompts = true
      m.terminateNow()
      t.eq(m.items.suffix(3).map(\.text), ["Not sent to the agent:", "preparing", "waiting"])
      t.eq(m.items.suffix(2).map(\.unsent), [true, true])
      t.eq(m.items.first { $0.text == "hello" }?.unsent, nil)
      t.eq(m.items.last { $0.text == "preparing" }?.attachments?.count, 1)
      t.expect(consistent(m))
      // Prompts a window never came back for return to the transcript, marked unsent.
      s.putBack([ReturnedPrompt(id: "r1", text: "lost"), ReturnedPrompt(text: "", attachments: [
        Attachment(kind: .file, path: rig.script.path)])])
      t.eq(users(s), ["hello", "one", "two", "lost", ""])
      t.eq(s.items.first { $0.kind == .info }?.text, "Not sent to the agent:")
      t.eq(s.items.last?.attachments?.count, 1)
      t.eq(s.items.suffix(2).map(\.unsent), [true, true])
      t.expect(consistent(s))
      // Put back by row id at most once: again (a host retrying after a crash), or a prompt
      // whose original bubble is still in the transcript, adds nothing.
      let count = s.items.count
      s.putBack([ReturnedPrompt(id: "r1", text: "lost")])
      let original = s.items.first { $0.text == "one" }?.id ?? ""
      s.putBack([ReturnedPrompt(id: original, text: "one")])
      t.eq(s.items.count, count)
      s.putBack([ReturnedPrompt(id: "r1", text: "lost"), ReturnedPrompt(id: "r9", text: "new")])
      t.eq(s.items.suffix(2).map(\.text), ["Not sent to the agent:", "new"])
      t.eq(s.items.filter { $0.id == "r1" }.count, 1)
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
      // The button under an error that is no longer the current one does nothing.
      s.retry(errorID: "an earlier error")
      t.eq(s.retryItemID, s.items.last?.id)
      t.expect(!s.hasPendingPrompts)
      // Stop while the attempt waits to connect drops the attempt, never its bubble.
      s.retry(errorID: s.retryItemID ?? "")
      // Not listed as a follow-up, but it is work the session still owes.
      t.expect(s.queued.isEmpty && s.hasPendingPrompts && s.hasWorkForUpdate)
      s.cancel()
      t.expect(!s.hasPendingPrompts)
      t.eq(inbox.texts, ["second"])
      t.eq(users(s), ["first"])
      t.eq(s.queued, [])
      t.eq(s.status, .idle)  // at once: the start it waited for may never end
      t.eq(s.retryItemID, nil)
      s.send("again")
      t.expect(rig.wait { s.status == .error && s.items.filter { $0.kind == .error }.count == 3 })
      t.eq(s.retryItemID, s.items.last?.id)
      // Terminal UI threads don't retry here.
      s.handedOff = true
      t.eq(s.retryItemID, nil)
      s.retry()
      t.eq(s.items.filter { $0.kind == .error }.count, 3)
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

    // A queued prompt's row says it waits until the prompt is written, so a transcript
    // saved meanwhile (and left by a crash) doesn't show it as sent.
    do {
      let (s, _) = rig.session()
      var saved: [ChatItem] = []
      s.onItemsChange = { saved = $0 }
      s.send("sleep")
      busy(s)
      t.eq(s.items.first { $0.text == "sleep" }?.awaitingSend, nil)
      s.send("waits")
      t.eq(s.items.last?.awaitingSend, true)
      t.eq(saved.last?.awaitingSend, true)  // on disk as waiting
      // The process holding that queue dies: the next one to run the thread shows it as
      // never sent, in place, under the line. A window mirroring a host leaves it alone.
      let reopened = ThreadSession(thread: s.thread, spec: s.spec, cachedItems: saved)
      t.eq(reopened.items.suffix(2).map(\.text), [ThreadSession.notSentHeader, "waits"])
      t.eq(reopened.items.last?.unsent, true)
      t.eq(reopened.items.last?.awaitingSend, nil)
      t.eq(ThreadSession(thread: s.thread, spec: s.spec, cachedItems: saved, holdsQueue: false).items, saved)
      t.eq(ThreadSession.settleOrphanedQueue(reopened.items), nil)  // nothing left to settle
      t.eq(ThreadSession.settleOrphanedQueue(saved), ThreadSession.settleOrphanedQueue(saved))  // the same every read
      // Written once its turn comes, and saved that way.
      t.expect(rig.wait { s.items.first { $0.text == "waits" }?.awaitingSend == nil })
      t.expect(rig.wait { saved.first { $0.text == "waits" }?.awaitingSend == nil })
      t.expect(rig.wait { s.status == .idle })
      // Dropped the old way (an older window), the bubble stays as cancelled, not waiting.
      s.returnsUnsentPrompts = false
      s.send("sleep")
      busy(s)
      s.send("dropped")
      s.cancel()
      t.eq(s.items.first { $0.text == "dropped" }?.awaitingSend, nil)
      t.eq(saved.first { $0.text == "dropped" }?.awaitingSend, nil)
      s.terminateNow()
      // Consecutive waiting rows share one line; a row between them that isn't a prompt
      // stays where it was.
      func waiting(_ text: String) -> ChatItem {
        var item = ChatItem(kind: .user, text: text)
        item.awaitingSend = true
        return item
      }
      let settled = ThreadSession.settleOrphanedQueue([ChatItem(kind: .user, text: "a"), waiting("b"), waiting("c"),
        ChatItem(kind: .assistant, text: "late output"), waiting("d")]) ?? []
      t.eq(settled.map(\.text), ["a", ThreadSession.notSentHeader, "b", "c", "late output", ThreadSession.notSentHeader, "d"])
      t.eq(settled.filter { $0.unsent == true }.map(\.text), ["b", "c", "d"])
      let decoded = try? JSONDecoder().decode(ChatItem.self, from: JSONEncoder().encode(waiting("x")))
      t.eq(decoded?.awaitingSend, true)
    }

    // Before a waiting prompt is written it is saved as dispatched, and the write waits for
    // that save to be on disk; once written, both marks go.
    do {
      let (s, _) = rig.session()
      var saves: [[ChatItem]] = []
      var waits = 0
      s.onItemsChange = { saves.append($0) }
      s.itemsSaved = { waits += 1; return true }
      s.send("sleep")
      t.expect(rig.wait { s.status == .idle && s.items.contains { $0.text == "woke" } })
      let row = s.items.first { $0.text == "sleep" }
      t.expect(saves.contains { $0.contains { $0.id == row?.id && $0.dispatched == true && $0.awaitingSend == true } },
        "saved as dispatched first")
      t.expect(waits >= 1)
      t.eq(row?.dispatched, nil)
      t.eq(saves.last?.first { $0.id == row?.id }?.dispatched, nil)
      s.terminateNow()
    }

    // A prompt the agent hasn't been sent can be taken back (the host does when it couldn't
    // save the bubble); one already written can't.
    do {
      let (s, _) = rig.session()
      s.send("sleep")
      busy(s)
      s.send("taken back")
      let id = s.items.last?.id ?? ""
      t.expect(s.withdraw(id))
      t.eq(s.queued, [])
      t.eq(users(s), ["sleep"])
      t.expect(!s.withdraw(s.items.first { $0.text == "sleep" }?.id ?? ""), "already written")
      s.terminateNow()
    }

    // A queued prompt whose file went away while it waited (a volume ejected) is not sent
    // as a dead link: it comes back with its tray, and the error says why.
    do {
      let (s, _) = rig.session()
      let inbox = watch(s)
      let gone = rig.dir.appendingPathComponent("ejected.txt")
      try? Data("x".utf8).write(to: gone)
      let file = Attachment(kind: .file, path: gone.path)
      s.send("sleep")
      busy(s)
      s.send("with file", attachments: [file])
      s.send("after it")
      try? FileManager.default.removeItem(at: gone)
      t.expect(rig.wait { s.status == .error })
      t.eq(inbox.texts, ["with file", "after it"])
      t.eq(inbox.prompts.first?.attachments, [file])
      t.expect(s.lastError?.contains("can't be found") == true, s.lastError ?? "no error")
      t.eq(users(s), ["sleep"])
      s.send("count")
      t.expect(rig.wait { replies(s).last == "prompts=2" }, "it never reached the agent")
      s.terminateNow()
    }

    // A session/load replay after a Retry: the agent's history can hold the prompt twice
    // under the one bubble shown here, or only once. Either way no real turn is dropped or
    // shown twice.
    do {
      func user(_ text: String, resent: Int? = nil, unsent: Bool? = nil) -> ChatItem {
        var item = ChatItem(kind: .user, text: text)
        item.resent = resent
        item.unsent = unsent
        return item
      }
      func said(_ text: String) -> ChatItem { ChatItem(kind: .assistant, text: text) }
      func tail(_ cache: [ChatItem], _ replay: [ChatItem]) -> [String] {
        ThreadSession.replayTail(cache: cache, replay: replay).map(\.text)
      }
      let cache = [user("A", resent: 1), said("half"), ChatItem(kind: .error, text: "boom"), said("done")]
      let twice = [user("A"), said("half"), user("A"), said("done")]
      t.eq(tail([user("A"), said("half")], twice), ["A", "done"])  // uncounted, it reads as a new turn
      t.eq(tail(cache, twice), [])
      t.eq(tail(cache, [user("A"), said("done")]), [])  // the agent kept one of them
      // Turns continued in the agent's own TUI follow, whichever the agent kept.
      let b = [user("B"), said("b")]
      t.eq(tail(cache, twice + b), ["B", "b"])
      t.eq(tail(cache, [user("A"), said("done")] + b), ["B", "b"])
      // Many retries, all recorded: none comes back as a turn. Each attempt's output is
      // under the one bubble here.
      let often = [user("A", resent: 17)] + (0..<18).flatMap { i in [said("x\(i)"), ChatItem(kind: .error, text: "boom")] }
      let all = (0..<18).flatMap { i in [user("A"), said("x\(i)")] }
      t.eq(tail(often, all), [])
      t.eq(tail(often, all + b), ["B", "b"])
      t.eq(tail([user("A", resent: .max), said("half"), said("done")], twice), [])  // a damaged count can't trap
      // A retried turn in the middle, and the same text sent on purpose after it.
      t.eq(tail([user("A", resent: 1), user("C")], [user("A"), user("A"), user("C")] + b), ["B", "b"])
      t.eq(tail([user("A", resent: 1), user("C")], [user("A"), user("C")] + b), ["B", "b"])
      let again = [user("A", resent: 1), said("1"), ChatItem(kind: .error, text: "boom"), said("2"), user("A"), said("3")]
      t.eq(tail(again, [user("A"), said("1"), user("A"), said("2"), user("A"), said("3")] + b), ["B", "b"])
      t.eq(tail(again, [user("A"), said("2"), user("A"), said("3")] + b), ["B", "b"])
      // With no reply to tell them apart, a copy is not assumed: a prompt shown twice is
      // better than a real turn hidden.
      t.eq(tail([user("A", resent: 1), user("A")], [user("A"), user("A"), user("A")] + b), ["A", "B", "b"])

      // The whole cache is lined up before a retried turn takes a copy. Two intentional
      // "continue" turns, the first retried once and kept once by the agent; then the
      // Terminal UI added "inspect the diff" and another "continue". Taking the second
      // "continue" as the retry's copy would push the cache off the replay and drop them.
      let continued = [user("continue", resent: 1), said("first try"), ChatItem(kind: .error, text: "boom"),
        said("one"), user("continue"), said("two")]
      let tui = [user("continue"), said("one"), user("continue"), said("two"), user("inspect the diff"),
        said("diff"), user("continue"), said("three")]
      t.eq(tail(continued, tui), ["inspect the diff", "diff", "continue", "three"])
      // Kept twice: the copy is taken, and the same tail follows.
      let both = [user("continue"), said("first try"), user("continue"), said("one")] + tui.dropFirst(2)
      t.eq(tail(continued, Array(both)), ["inspect the diff", "diff", "continue", "three"])
      // Replies decide between copies: a later "continue" whose reply is not the retried
      // turn's is a real turn, not a copy.
      t.eq(tail([user("continue", resent: 1), said("one")], [user("continue"), said("one"), user("continue"), said("new")]),
        ["continue", "new"])
      // The cached reply is the second copy's: it is the retry, whatever the first said.
      t.eq(tail([user("continue", resent: 1), said("one")], [user("continue"), said("first try"), user("continue"), said("one")]), [])
      // Not yet written when the cache was saved: never a turn.
      var waiting = user("Q")
      waiting.awaitingSend = true
      t.eq(tail([user("A"), said("a"), waiting], [user("A"), said("a")] + b), ["B", "b"])

      // One cached reply is evidence for one attempt only. A retried "continue" the agent
      // kept once, answered "Checks complete. Done.", then a Terminal UI "continue"
      // answered "Done.": the second is a real turn, not the retry's copy.
      let checked = [user("continue", resent: 1), said("Checks complete. Done.")]
      t.eq(tail(checked, [user("continue"), said("Checks complete. Done."), user("continue"), said("Done.")]),
        ["continue", "Done."])
      // Two attempts, each with its own reply in order, are both the retry's.
      let split = [user("continue", resent: 1), said("Checks"), ChatItem(kind: .error, text: "boom"), said("Done.")]
      t.eq(tail(split, [user("continue"), said("Checks"), user("continue"), said("Done.")]), [])

      // A row its process was handing to the agent when it died (settled as unsent, but
      // dispatched) is a turn exactly when the replay has it there: not shown twice.
      func dispatched(_ text: String) -> ChatItem {
        var item = user(text, unsent: true)
        item.dispatched = true
        return item
      }
      let header = ChatItem(kind: .info, text: ThreadSession.notSentHeader)
      let q = dispatched("Q")
      let gotIt = ThreadSession.replayAlignment(cache: [user("A"), said("a"), header, q],
        replay: [user("A"), said("a"), user("Q"), said("q")] + b)
      t.eq(gotIt.tail.map(\.text), ["q", "B", "b"])  // its reply follows, then the rest
      t.eq(gotIt.sent.count, 1)
      t.eq(gotIt.sent, [q.id])
      let confirmed = ThreadSession.confirmingSent(gotIt.sent, in: [user("A"), said("a"), header, q])
      t.eq(confirmed.map(\.text), ["A", "a", "Q"])  // the line goes with its only row
      t.eq(confirmed.last?.unsent, nil)
      t.eq(confirmed.last?.dispatched, nil)
      // Never reached the agent: stays unsent, and the replay's turns follow as before.
      let missed = ThreadSession.replayAlignment(cache: [user("A"), said("a"), header, dispatched("Q")],
        replay: [user("A"), said("a")] + b)
      t.eq(missed.tail.map(\.text), ["B", "b"])
      t.eq(missed.sent, [])
      // A plain unsent row is never a turn, whatever the replay says.
      t.eq(ThreadSession.replayAlignment(cache: [user("A"), said("a"), user("Q", unsent: true)],
        replay: [user("A"), said("a"), user("Q"), said("q")]).sent, [])
      // A prompt with attachments is replayed the way the reducer renders its blocks: an
      // image as `[image]`, a file as its link. Matched so, an attachment-only dispatched
      // row is confirmed, and a turn with an image lines up like any other.
      let shot = Attachment(kind: .image, path: "/tmp/shot.png", mimeType: "image/png")
      var pic = ChatItem(kind: .user, text: "")
      pic.attachments = [shot]
      pic.unsent = true
      pic.dispatched = true
      let picked = ThreadSession.replayAlignment(cache: [user("A"), said("a"), header, pic],
        replay: [user("A"), said("a"), user("[image]"), said("seen")])
      t.eq(picked.sent, [pic.id])
      t.eq(picked.tail.map(\.text), ["seen"])
      var look = ChatItem(kind: .user, text: "look")
      look.attachments = [shot, Attachment(kind: .file, path: "/tmp/notes.txt")]
      t.eq(tail([look, said("ok")], [user("look[image][notes.txt](file:///tmp/notes.txt)"), said("ok")] + b), ["B", "b"])
      // An already delivered legacy turn lacks the embedded bytes. Its cached reply and
      // the leading image identify the turn in place. Later turns still belong to the TUI.
      let embedded = [user("look[image]\nnotes text"), said("ok")] + b
      t.eq(tail([look, said("ok")], embedded), ["B", "b"])
      var retried = look
      retried.resent = 1
      let similar = [user("look[image]\nother notes"), said("ok")]
      t.eq(tail([retried, said("ok")], Array(embedded.prefix(2)) + similar), similar.map(\.text))
      t.eq(tail([look, said("ok")], [user("look elsewhere"), said("ok")] + b),
        ["look elsewhere", "ok", "B", "b"])
      let notes = Attachment(kind: .file, path: "/tmp/notes.txt")
      let review = ChatItem(kind: .user, text: "review", attachments: [notes])
      let terminal = [user("review the tests"), said("ok")]
      t.eq(tail([review, said("ok")], [user("review\nnotes text"), said("ok")] + terminal),
        terminal.map(\.text))
      t.eq(tail([review, said("ok")], terminal + b), (terminal + b).map(\.text))
      let onlyFile = ChatItem(kind: .user, text: "", attachments: [notes])
      t.eq(tail([onlyFile, said("ok")], [user("notes text"), said("ok")] + b), ["B", "b"])
      t.eq(tail([look, said("ok")], [user("looked elsewhere"), said("no")] + b).count, 0)  // not the same history
      // A prompt put back as unsent was never a turn: it doesn't stand in for B.
      let put = [user("A"), said("a"), ChatItem(kind: .info, text: "Not sent to the agent:"), user("Q", unsent: true)]
      t.eq(tail(put, [user("A"), said("a")] + b), ["B", "b"])
      t.eq(tail(put, [user("A"), said("a")]), [])
      t.eq(tail([user("Q", unsent: true)], b), ["B", "b"])
      // Unchanged otherwise: nothing new, a different history, an empty cache.
      t.eq(tail([user("A"), user("B")], [user("A"), user("B")]), [])
      t.eq(tail([user("A"), user("B")], [user("X"), user("B"), user("C")]), ["C"])
      t.eq(tail([user("A"), user("B")], [user("X"), user("Y"), user("Z")]), [])
      t.eq(tail([], twice).count, 4)
      // The disposition survives the transcript cache, and old rows have none.
      let saved = try? JSONDecoder().decode(ChatItem.self, from: JSONEncoder().encode(user("Q", unsent: true)))
      t.eq(saved?.unsent, true)
      t.eq((try? JSONDecoder().decode(ChatItem.self, from: Data(#"{"id":"u","kind":"user","text":"x","date":0}"#.utf8)))?.unsent, nil)
    }

    // Permission prompts get their own ids, not the adapter's request ids: those start
    // over after a reconnect, where an answer held for an old prompt would match a new one.
    do {
      let (s, _) = rig.session()
      t.expect(s.hasUniquePromptIDs)
      s.send("perm2")
      t.expect(rig.wait { s.permission != nil })
      let first = s.permission?.id ?? ""
      t.expect(UUID(uuidString: first) != nil, "not the adapter's id: \(first)")
      s.respond(promptID: "a", optionID: "allow")  // the adapter's id answers nothing
      t.eq(s.permission?.id, first)
      s.respond(promptID: first, optionID: "allow")
      t.expect(rig.wait { s.permission != nil && s.permission?.id != first })
      let second = s.permission?.id ?? ""
      s.respond(promptID: first, optionID: "allow")  // a stale answer
      t.eq(s.permission?.id, second)
      s.respond(promptID: second, optionID: "deny")
      t.expect(rig.wait { s.status == .idle })
      // The same requests again after a reconnect: new ids, and the old ones match nothing.
      s.shutdown()
      s.send("perm2")
      t.expect(rig.wait { s.permission != nil })
      t.expect(s.permission?.id != first && s.permission?.id != second)
      s.respond(promptID: first, optionID: "allow")
      t.expect(s.permission != nil && s.status == .needsInput)
      s.terminateNow()
    }

    // "Approve all for this session": one press answers what is waiting and what comes later.
    do {
      let (s, _) = rig.session()
      @MainActor func replies() -> Int { s.items.filter { $0.text.contains("a=allow,7=allow") }.count }
      var asked = 0
      s.onNeedsInput = { _ in asked += 1 }
      s.send("perm2")
      t.expect(rig.wait { s.permission != nil })
      s.setApprovesAll(true)
      t.eq(s.permission, nil)
      t.expect(rig.wait { s.status == .idle && replies() == 1 })
      let before = asked
      s.send("perm2")
      t.expect(rig.wait { replies() == 2 && s.status == .idle })
      t.expect(asked == before, "later requests don't ask")
      // A plan, and a request with only a lasting yes, still wait.
      let once: JSON = ["optionId": "y", "name": "Yes", "kind": "allow_once"]
      s.handlePermission(.int(90), ["toolCall": ["toolCallId": "plan", "title": "Plan", "kind": "switch_mode"], "options": [once]])
      t.eq(s.permission?.tool?.id, "plan")
      s.handlePermission(.int(91), ["toolCall": ["toolCallId": "ok", "title": "Run", "kind": "execute"], "options": [once]])
      s.respond(optionID: "y")
      t.expect(s.permission == nil, "the request behind the plan was approved, not queued")
      s.handlePermission(.int(92), ["toolCall": ["toolCallId": "lasting", "title": "Run", "kind": "execute"],
        "options": [["optionId": "z", "name": "Always", "kind": "allow_always"]]])
      t.eq(s.permission?.tool?.id, "lasting")
      s.respond(optionID: "z")
      // Off: asks again. Turning it on behind a plan keeps the plan on show.
      s.setApprovesAll(false)
      s.handlePermission(.int(93), ["toolCall": ["toolCallId": "plan2", "title": "Plan", "kind": "switch_mode"], "options": [once]])
      s.handlePermission(.int(94), ["toolCall": ["toolCallId": "ok2", "title": "Run", "kind": "execute"], "options": [once]])
      let plan = s.permission
      s.setApprovesAll(true)
      t.eq(s.permission, plan)
      s.respond(optionID: "y")
      t.eq(s.permission, nil)
      // Choosing read-only takes it back; another mode doesn't.
      s.modes = [SessionChoice(id: "auto", name: "Auto"), SessionChoice(id: "plan", name: "Plan")]
      s.setMode("auto")
      t.expect(s.approvesAll)
      s.setMode("plan")
      t.expect(!s.approvesAll)
      s.terminateNow()
    }

    // Returned prompts are saved with their ids in one write, and taken at most once.
    do {
      let url = rig.dir.appendingPathComponent("drafts.json")
      let a = UUID(), b = UUID()
      let store = DraftStore(url: url, delay: 60)  // only a synchronous write can land
      t.expect(!store.hasTakenReturn("r1"))
      t.expect(store.takeReturns(["r1", "r2"], thread: a, into: [a: "back\n\ntyping"]))
      let onDisk = try? Data(contentsOf: url)
      t.eq(onDisk.map { DraftStore.decode($0) }, [a: "back\n\ntyping"])
      t.eq(onDisk.map(DraftStore.decodeReturns), ["r1", "r2"])
      t.expect(store.hasTakenReturn("r1") && !store.hasTakenReturn("r3"))
      t.eq(store.savedReturns(among: ["r2", "r3", "r1"]), ["r2", "r1"])
      // A relaunch still knows them, and a later ordinary save keeps them.
      let reopened = DraftStore(url: url, delay: 0)
      t.expect(reopened.hasTakenReturn("r2"))
      reopened.save([a: "typing on"])
      reopened.flush()
      t.eq((try? Data(contentsOf: url)).map(DraftStore.decodeReturns), ["r1", "r2"])
      t.eq(DraftStore(url: url).load(keeping: [a]), [a: "typing on"])
      // Receipts are kept until the host confirms them, however many: a batch larger than
      // any cap must still be skipped when it is sent again.
      let many = (0..<600).map { "n\($0)" }
      t.expect(reopened.takeReturns(many, thread: a, into: [a: "typing on"]))
      let again = DraftStore(url: url)
      t.expect(again.hasTakenReturn("r1") && again.hasTakenReturn("n0") && again.hasTakenReturn("n599"))
      again.confirmReturns(many + ["r1"])
      t.expect(!again.hasTakenReturn("n0") && !again.hasTakenReturn("r1") && again.hasTakenReturn("r2"))
      again.save([a: "typing on"])
      again.flush()
      t.eq((try? Data(contentsOf: url)).map(DraftStore.decodeReturns), ["r2"])

      // Two long prompts come back into one draft: together they pass the per-draft cap,
      // and none of their text may be cut. It stays whole through later saves and a reload.
      let long = String(repeating: "x", count: 200 * 1024)
      let both = long + "\n\n" + long
      let pasted = String(repeating: "p", count: DraftStore.maxDraftBytes + 10)
      t.expect(again.takeReturns(["big1", "big2"], thread: a, into: [a: both, b: pasted]))
      t.eq(again.savedReturns(among: ["big1", "big2"]), ["big1", "big2"])
      t.eq(DraftStore(url: url).load(keeping: nil)[a]?.utf8.count, both.utf8.count)
      t.eq(DraftStore(url: url).load(keeping: nil)[b]?.utf8.count, DraftStore.maxDraftBytes)  // an ordinary paste is still cut
      again.save([a: both + " more", b: pasted])
      again.flush()
      t.eq(DraftStore(url: url).load(keeping: nil)[a], both + " more")
      again.save([a: "short"])
      again.flush()
      // Kept whole while its receipts are outstanding, an ordinary draft once they are not.
      t.eq(DraftStore.decodeUncapped((try? Data(contentsOf: url)) ?? Data()), [a])
      again.confirmReturns(["big1", "big2", "r2"])
      again.save([a: "short"])
      again.flush()
      t.eq(DraftStore.decodeUncapped((try? Data(contentsOf: url)) ?? Data()), [])

      // A write that fails is reported: the ids are remembered for this run (a repeat is
      // still skipped) but are not saved, so they are not acknowledged.
      let blocked = rig.dir.appendingPathComponent("not-a-folder")
      try? Data("x".utf8).write(to: blocked)
      let failing = DraftStore(url: blocked.appendingPathComponent("drafts.json"), delay: 60)
      t.expect(!failing.takeReturns(["f1"], thread: a, into: [a: "text"]))
      t.expect(failing.hasTakenReturn("f1"))
      t.eq(failing.savedReturns(among: ["f1"]), [])
      // More drafts than the file keeps: the one holding returned text is never the one dropped.
      var crowd: [UUID: String] = [:]
      for _ in 0..<(DraftStore.maxDrafts + 50) { crowd[UUID()] = "x" }
      let z = UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!
      crowd[z] = "returned"
      t.expect(again.takeReturns(["crowd"], thread: z, into: crowd))
      t.eq(DraftStore(url: url).load(keeping: nil)[z], "returned")

      t.eq(DraftStore.decodeReturns(Data(#"{"returned":[1,"x",null]}"#.utf8)), ["x"])
      t.eq(DraftStore.decodeReturns(Data("garbage".utf8)), [])
      let memory = DraftStore(url: nil)
      t.expect(memory.takeReturns(["m"], thread: a, into: [a: "x"]))
      t.expect(memory.hasTakenReturn("m"))
      t.eq(memory.savedReturns(among: ["m"]), ["m"])
      t.eq(memory.latest, [a: "x"])
    }

    // In-process: the draft is written before the transcript that dropped the bubbles. A
    // crash in between leaves both, and the next load of the cached transcript drops the
    // bubbles the saved receipts name. The receipts are let go only after that transcript
    // is handed over.
    do {
      let (s, _) = rig.session()
      let url = rig.dir.appendingPathComponent("crash-drafts.json")
      let drafts = DraftStore(url: url, delay: 60)
      var cached: [ChatItem] = []
      var saves: [[ChatItem]] = []
      var savedBeforeConfirm: [ChatItem]?
      s.onItemsChange = { saves.append($0) }
      s.onPromptsReturned = { info, back in
        let ids = back.compactMap(\.id)
        drafts.takeReturns(ids, thread: info.id, into: [info.id: ReturnedPrompt.mergedDraft(nil, returning: back)])
        cached = saves.last ?? []  // what a crash right now leaves in the transcript cache
        s.returnsSaved(ids) { savedBeforeConfirm = saves.last }
      }
      s.send("sleep")
      busy(s)
      s.send("queued one")
      s.send("queued two")
      t.expect(rig.wait { saves.last?.contains { $0.text == "queued two" } == true })
      s.cancel()
      t.eq(users(s), ["sleep"])
      t.eq(cached.filter { $0.kind == .user }.map(\.text), ["sleep", "queued one", "queued two"])
      t.eq(savedBeforeConfirm?.filter { $0.kind == .user }.map(\.text), ["sleep"])
      let receipts = DraftStore(url: url).returnReceipts
      t.eq(receipts.count, 2)
      let reconciled = ReturnedPrompt.withoutReturned(cached, receipts: receipts)
      t.eq(reconciled?.filter { $0.kind == .user }.map(\.text), ["sleep"])
      t.eq(reconciled?.count, cached.count - 2)
      t.expect(ReturnedPrompt.withoutReturned(s.items, receipts: receipts) == nil, "nothing to drop")
      t.expect(ReturnedPrompt.withoutReturned(cached, receipts: []) == nil)
      s.terminateNow()
    }

    // In-process, a draft that could not be saved: the prompts go back into the transcript,
    // marked unsent, so the cleaned transcript is never the only thing on disk.
    do {
      let (s, _) = rig.session()
      let blocked = rig.dir.appendingPathComponent("blocked-drafts")
      try? Data("x".utf8).write(to: blocked)
      let drafts = DraftStore(url: blocked.appendingPathComponent("drafts.json"), delay: 60)
      var saves: [[ChatItem]] = []
      s.onItemsChange = { saves.append($0) }
      s.onPromptsReturned = { info, back in
        let ids = back.compactMap(\.id)
        drafts.takeReturns(ids, thread: info.id, into: [info.id: ReturnedPrompt.mergedDraft(nil, returning: back)])
        let saved = drafts.savedReturns(among: ids)
        t.eq(saved, [])
        s.returnsNotSaved(back.filter { $0.id.map { !saved.contains($0) } ?? false })
      }
      s.send("sleep")
      busy(s)
      s.send("not lost")
      s.cancel()
      t.eq(users(s), ["sleep", "not lost"])
      t.eq(s.items.last?.unsent, true)
      t.expect(saves.last?.contains { $0.text == "not lost" } == true, "the transcript on disk keeps it")
      // A relaunch that finds the draft saved after all drops the unsent row against its receipt.
      let ids = Set([s.items.last?.id ?? ""])
      t.eq(ReturnedPrompt.withoutReturned(s.items, receipts: ids)?.filter { $0.kind == .user }.map(\.text), ["sleep"])
      s.terminateNow()
    }

    // Whether a transcript write reached the disk, for whatever waits on it.
    do {
      let dir = rig.dir.appendingPathComponent("transcripts")
      let ok = makeStore(in: dir)
      let id = UUID()
      t.eq(ok.transcriptSaved(id), nil)
      ok.saveTranscript(id, [ChatItem(kind: .user, text: "x")])
      ok.flush()
      t.eq(ok.transcriptSaved(id), true)
      let wall = rig.dir.appendingPathComponent("wall")
      try? Data("x".utf8).write(to: wall)
      let failing = makeStore(in: wall)
      failing.saveTranscript(id, [])
      failing.flush()
      t.eq(failing.transcriptSaved(id), false)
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
    let current = try SessionWire.delivery(s, returned: [ReturnedPrompt(id: "r1", text: "back")],
      submissionRefusal: ThreadSession.transcriptSaveRefusal)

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
    t.eq(now.submissionRefusal, ThreadSession.transcriptSaveRefusal)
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
    t.eq(old.submissionRefusal, nil)

    // Newer host, older window: the extra fields are ignored.
    t.eq(try SessionWire.legacyQueue(current), ["next"])

    // Older window, this host: every v1 action still decodes.
    let legacy = try SessionWire.legacyActions(thread: thread)
    t.eq(legacy.count, 9)
    t.expect(legacy.allSatisfy(SessionWire.decodes))
    // This window, older host: the new actions don't decode there, so they are gated.
    for action in [try SessionWire.retryAction(), try SessionWire.unqueueAction(), try SessionWire.steerAction(),
      try SessionWire.switchAgentAction()] {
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

// File scope: two classes local to one `withFakeAgent` closure get the same Objective-C name.
@MainActor private final class HostWindow {
  let mirrors = Mirrors()
  var returned: [String] = []
}

@MainActor private final class ReceiptWindow {
  var mirror: ThreadSession?
  var returned: [ReturnedPrompt] = []
  var confirmed: [String] = []
}

/// The same features through a real session host, then against a host and a window that
/// each play the older build.
func sessionHostQueueTests(_ t: T) throws {
  try withFakeAgent(t) { rig in
    let helper = Bundle.main.executableURL!
    let pidfile = rig.dir.appendingPathComponent("hosted.pid").path
    let spec = AgentSpec(id: "fake", name: "Fake", command: [rig.python, rig.script.path, pidfile])
    let project = Project(name: "Test", path: rig.dir.path)
    let config = WalrusConfig(agents: [spec])

    var round = 0
    // A host killed to play a crash can't remove its bridge socket from /tmp.
    var bridges: [String] = []
    defer { for path in bridges { try? FileManager.default.removeItem(atPath: path) } }
    /// A host with its own store, and a window attached to it.
    @MainActor func open(host: [String]? = nil, window: [String]? = nil) throws -> (SessionHostClient, ThreadSession, HostWindow) {
      round += 1
      let dir = rig.dir.appendingPathComponent("round-\(round)")
      let store = makeStore(in: dir)
      let thread = ThreadInfo(projectID: project.id, agent: "fake", cwd: rig.dir.path)
      store.seed(project, [thread])
      let bridge = "/tmp/walrus-queue-test-\(UUID()).sock"
      bridges.append(bridge)
      let client = try SessionHostClient(helper: helper, store: store, handoffs: dir.appendingPathComponent("handoffs"),
        bridgePath: bridge, hostFeatures: host, windowFeatures: window)
      let state = HostWindow()
      state.mirrors.serve(client, spec: { _ in spec }) { s in
        s.onPromptsReturned = { [weak s] _, back in
          state.returned += back.map(\.text)
          s?.returnsSaved(back.compactMap(\.id)) {}  // as a window that saved them
        }
      }
      try client.start()
      try client.configure(config, projects: [project])
      return (client, client.sessionForDelivery!(thread)!, state)
    }
    /// The mirror shows the running turn's prompt as written to the agent. `.working` alone
    /// can arrive before that, when a Stop would still take the prompt back.
    @MainActor func running(_ s: ThreadSession) -> Bool {
      s.status == .working && s.items.last { $0.kind == .user }.map { $0.awaitingSend != true } == true
    }
    @MainActor func users(_ s: ThreadSession) -> [String] { s.items.filter { $0.kind == .user }.map(\.text) }

    // The parent's mirror orders Stop before these sends. The host sees the child's
    // cancellation before them, while the mirror still holds the earlier presentation.
    do {
      let (client, parent, _) = try open()
      defer { try? client.quit() }
      let info = ThreadInfo(projectID: project.id, agent: spec.id, cwd: rig.dir.path,
        parentThreadID: parent.thread.id, subagentDepth: 1)
      let child = client.sessionForDelivery!(info)!
      let file = Attachment(kind: .file, path: rig.script.path)
      var back: [ReturnedPrompt] = [], accepted: [String] = [], explained: [Bool] = []
      child.onPromptsReturned = { [unowned child] _, prompts in
        back += prompts
        explained.append(child.submissionNotice != nil)
        child.submissionNotice = nil
      }
      child.onSubmissionAccepted = { _, id in accepted.append(id) }
      child.send("sleep", attachments: [file], submission: "running")
      t.expect(rig.wait { accepted == ["running"] && child.status == .working && child.items.first?.awaitingSend != true })
      let before = try SessionWire.delivery(child, returned: [], changedRows: [])
      parent.cancel()
      t.eq(parent.stopCount, 1)
      t.eq(child.stopCount, 0)
      child.send("also late", attachments: [file])
      child.send("late", attachments: [file], submission: "late")
      child.send("sleep", attachments: [file], submission: "running")  // repeat of the accepted send
      client.settle()
      t.eq(back, [ReturnedPrompt(text: "also late", attachments: [file]),
        ReturnedPrompt(id: "late", text: "late", attachments: [file])])
      t.eq(explained, [true, false])  // a named prompt is back before its notice shows
      t.expect(child.submissionNotice != nil)
      t.eq(accepted, ["running", "running"])
      t.expect(rig.wait { child.stopCount == 1 })
      t.eq(parent.stopCount, 1)  // its own Stop's reply did not count twice
      t.eq(users(child), ["sleep"])
      t.expect(rig.wait { child.status == .idle })

      // A repeated, late or pre-counter presentation cannot cancel a fresh file check or
      // roll back the count it will send to the host. A local Stop also survives all three.
      let stopped = try SessionWire.delivery(child, returned: [], changedRows: [])
      child.cancel()
      client.settle()
      for snapshot in [stopped, before, try SessionWire.legacyDelivery(before)] {
        try SessionWire.replay(snapshot, to: child)
        t.eq(child.stopCount, 2)
      }
      child.send("fresh", attachments: [file], submission: "fresh")
      t.expect(rig.wait { accepted == ["running", "running", "fresh"] && child.status == .idle })
      child.send("count")
      t.expect(rig.wait { child.items.contains { $0.text == "prompts=3" } },
        "the fake agent received sleep, the fresh attachment and count")
      t.eq(users(child), ["sleep", "fresh", "count"])
      t.eq(back.count, 2)

      // A retained mirror invalidates checks from the retired host. The replacement
      // starts its own count at zero and can take a new submission immediately.
      try client.quit()
      let (replacement, _, nextWindow) = try open()
      defer { try? replacement.quit() }
      nextWindow.mirrors.sessions[info.id] = child
      let prior = child.stopCount
      replacement.reconnect([child])
      t.expect(child.stopCount != prior)
      child.send("new host", attachments: [file], submission: "new-host")
      t.expect(rig.wait { accepted.last == "new-host" })
    }

    // Current host and window.
    do {
      let (client, s, window) = try open()
      defer { try? client.quit() }
      t.eq(client.hostFeatures, Set(SessionHostFeature.all))
      t.expect(s.hasUniquePromptIDs)
      s.send("sleep")
      t.expect(rig.wait { running(s) && s.turnStarted != nil }, "the mirror sees the turn's start")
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
      t.expect(rig.wait { running(s) })
      s.send("at quit")
      t.expect(rig.wait { s.queued == ["at quit"] })
      try client.quit()
      t.eq(window.returned, ["a", "b", "tail", "at quit"])

      // A send the host never gets goes back to the composer, attachments and all,
      // rather than vanishing with the cleared composer.
      var back: [ReturnedPrompt] = []
      s.onPromptsReturned = { _, prompts in back += prompts }
      let file = Attachment(kind: .file, path: rig.script.path)
      s.send("after quit", attachments: [file])
      t.eq(back, [ReturnedPrompt(text: "after quit", attachments: [file])])
      t.eq(s.status, .error)
      t.expect(s.lastError?.hasPrefix("Not sent: ") == true, s.lastError ?? "no error")
      s.send("  ", attachments: [])
      t.eq(back.count, 1)
      // One that may have arrived goes back too, but says so.
      let unsure = HostControlChannel.unsentNotice(SubagentBridgeServer.BridgeError.closed, reached: nil)
      t.expect(unsure.contains("may have received") && unsure.contains("check the transcript"))
    }

    // A send the window keeps in its outbox: the host names the bubble after it, says in
    // the reply that it queued it, and any later return carries the same id. A repeat of
    // an id is queued once. Without the feature (an older host) it is a plain send.
    do {
      let (client, s, _) = try open()
      t.expect(s.namesSubmissions)
      var accepted: [String] = []
      var back: [ReturnedPrompt] = []
      s.onSubmissionAccepted = { _, id in accepted.append(id) }
      s.onPromptsReturned = { _, prompts in back += prompts }
      s.send("sleep", attachments: [], submission: "sub-1")
      t.expect(rig.wait { accepted == ["sub-1"] }, "the reply lists it")
      t.eq(s.items.first { $0.kind == .user }?.id, "sub-1")
      t.expect(rig.wait { running(s) })
      s.send("waiting", attachments: [], submission: "sub-2")
      s.send("again", attachments: [], submission: "sub-2")  // the same submission twice
      t.expect(rig.wait { accepted == ["sub-1", "sub-2", "sub-2"] })
      t.eq(s.queued, ["waiting"])
      s.cancel()
      t.expect(rig.wait { back.map(\.id) == ["sub-2"] }, "returned under its submission id")
      t.eq(back.map(\.text), ["waiting"])
      t.expect(rig.wait(15) { s.status == .idle })
      try client.quit()
      // The host is gone: the prompt comes back under its id, and is not taken as queued.
      back = []
      s.send("after quit", attachments: [], submission: "sub-3")
      t.eq(back.map(\.id), ["sub-3"])
      t.eq(accepted.count, 3)
    }

    // A transcript failure withdraws just the follow-up. Its composer gets the reason,
    // text and tray while the preceding turn remains available to answer.
    do {
      let (client, s, _) = try open()
      defer { try? client.quit() }
      let threads = rig.dir.appendingPathComponent("round-\(round)/threads")
      var accepted: [String] = []
      var back: [ReturnedPrompt] = []
      s.onSubmissionAccepted = { _, id in accepted.append(id) }
      s.onPromptsReturned = { _, prompts in back += prompts }
      s.send("perm2", attachments: [], submission: "turn")
      t.expect(rig.wait { s.permission != nil && accepted == ["turn"] })
      let permission = s.permission?.id
      let tray = [Attachment(kind: .file, path: rig.script.path)]
      let prompt = ReturnedPrompt(id: "follow-up", text: "count", attachments: tray)
      try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: threads.path)
      defer { chmod(threads.path, 0o755) }
      s.send(prompt.text, attachments: tray, submission: "follow-up")
      t.expect(rig.wait { back == [prompt] && s.queued.isEmpty && !s.items.contains { $0.id == "follow-up" } })
      t.expect(s.submissionNotice?.contains("transcript") == true, "composer explains the refused send")
      t.eq(s.permission?.id, permission)
      t.eq(s.status, .needsInput)
      t.eq(accepted, ["turn"])

      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: threads.path)
      s.respond(optionID: "allow")
      t.expect(rig.wait { s.permission != nil && s.permission?.id != permission })
      s.respond(optionID: "deny")
      t.expect(rig.wait { s.status == .idle })
      t.expect(s.submissionNotice != nil, "later turn updates preserve the explanation")
      s.send(prompt.text, attachments: tray, submission: "explicit-resend")
      t.eq(s.submissionNotice, nil)
      t.expect(rig.wait { s.items.last?.text == "prompts=2" && accepted == ["turn", "explicit-resend"] })
      t.eq(users(s), ["perm2", "count"])
      t.eq(back, [prompt])
    }
    try? FileManager.default.removeItem(atPath: pidfile + ".crashed")
    do {
      let (client, s, _) = try open(host: [])
      defer { try? client.quit() }
      t.expect(!s.namesSubmissions)
      var accepted: [String] = []
      s.onSubmissionAccepted = { _, id in accepted.append(id) }
      let legacy = try SessionWire.legacyDelivery(SessionWire.delivery(s, returned: []))
      s.cancel()
      try SessionWire.replay(legacy, to: s)
      t.expect(s.stopCount == 1, "a legacy snapshot preserves a Stop made in this window")
      s.send("count", attachments: [Attachment(kind: .file, path: rig.script.path)], submission: "sub-old")
      t.expect(rig.wait { s.status == .idle && s.items.contains { $0.kind == .assistant } })
      t.eq(accepted, [])
      t.expect(s.items.first { $0.kind == .user }?.id != "sub-old", "an older host names its own bubbles")
      // Refused before it reaches the host: the window's own id still comes back with it.
      var back: [ReturnedPrompt] = []
      s.onPromptsReturned = { _, prompts in back += prompts }
      s.checkoutChanging = { _ in true }
      s.send("held", attachments: [], submission: "sub-held")
      t.eq(back, [ReturnedPrompt(id: "sub-held", text: "held")])
      s.checkoutChanging = { _ in false }
    }

    // The host dies (a crash) with a follow-up waiting behind a permission prompt. Its
    // queue was only in memory, but the saved row says the prompt was waiting: the next
    // host shows it as never sent instead of as a bubble that looks sent.
    do {
      let (client, s, _) = try open()
      let dir = rig.dir.appendingPathComponent("round-\(round)")
      let store = makeStore(in: dir)
      s.send("perm2")
      t.expect(rig.wait { s.permission != nil && s.agentPID != nil })
      s.send("behind")
      t.expect(rig.wait { s.queued == ["behind"] })
      let ps = Process()
      ps.executableURL = URL(fileURLWithPath: "/bin/ps")
      ps.arguments = ["-o", "ppid=", "-p", String(s.agentPID ?? 0)]
      let out = Pipe()
      ps.standardOutput = out
      try ps.run()
      ps.waitUntilExit()
      let host = Int32(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
      t.expect(host > 1 && host != getpid(), "found the host process")
      if host > 1 && host != getpid() { kill(host, SIGKILL) }
      if let agent = s.agentPID { kill(agent, SIGKILL) }
      client.abandon()
      // A killed host can't unlink its control socket.
      unlink(client.hostSocketPath)
      t.expect(rig.wait { store.loadTranscript(s.thread.id).contains { $0.text == "behind" && $0.awaitingSend == true } })
      // A fresh host, as the window starts when the recorded one can't be reached.
      let next = try SessionHostClient(helper: helper, store: store, handoffs: dir.appendingPathComponent("handoffs"),
        bridgePath: "/tmp/walrus-queue-test-\(UUID()).sock", recoverHandoff: false)
      defer { try? next.quit() }
      Mirrors().serve(next, cached: { store.loadTranscript($0.id) }) { _ in spec }
      try next.start()
      try next.configure(config, projects: [project])
      let m = next.sessionForDelivery!(s.thread)!
      t.eq(m.items.last?.awaitingSend, true)  // the window alone does not decide
      m.connect()
      t.expect(rig.wait { m.items.last?.unsent == true }, "the new host settled it")
      t.eq(m.items.suffix(2).map(\.text), [ThreadSession.notSentHeader, "behind"])
      t.eq(m.queued, [])
    }

    // A host that died between writing a return's journal entry and the transcript that
    // drops its bubble left both. The next host removes the bubble before anything sees it,
    // so the prompt goes to the composer only, not also into the transcript as unsent.
    do {
      let dir = rig.dir.appendingPathComponent("journal-first")
      let store = makeStore(in: dir)
      let thread = ThreadInfo(projectID: project.id, agent: "fake", cwd: rig.dir.path)
      store.seed(project, [thread])
      var bubble = ChatItem(id: "edited", kind: .user, text: "edit me")
      bubble.awaitingSend = true
      store.saveTranscript(thread.id, [ChatItem(kind: .user, text: "first"), ChatItem(kind: .assistant, text: "ok"), bubble])
      store.flush()
      let info = String(decoding: try JSONEncoder().encode(thread), as: UTF8.self)
      try Data(#"[{"thread":\#(info),"prompts":[{"id":"edited","text":"edit me","attachments":[]}]}]"#.utf8)
        .write(to: dir.appendingPathComponent("session-returns.json"))
      let client = try SessionHostClient(helper: helper, store: store, handoffs: dir.appendingPathComponent("handoffs"),
        bridgePath: "/tmp/walrus-queue-test-\(UUID()).sock")
      defer { try? client.quit() }
      var back: [ReturnedPrompt] = []
      Mirrors().serve(client, spec: { _ in spec }) { $0.onPromptsReturned = { _, prompts in back += prompts } }
      t.eq(store.loadTranscript(thread.id).count, 3)
      try client.start()
      try client.configure(config, projects: [project])
      let m = client.sessionForDelivery!(thread)!
      m.connect()
      t.expect(rig.wait { back.map(\.id) == ["edited"] }, "offered to the composer")
      t.expect(rig.wait { m.items.contains { $0.text == "ok" } })
      t.expect(!m.items.contains { $0.id == "edited" || $0.text == ThreadSession.notSentHeader }, "and only there")
      t.expect(!store.loadTranscript(thread.id).contains { $0.id == "edited" })
    }

    // Without either host file, a named send must come back under its outbox id. The
    // window can then move the last durable copy, including its tray, into the draft.
    do {
      let (client, s, _) = try open()
      defer { try? client.quit() }
      let dir = rig.dir.appendingPathComponent("round-\(round)")
      try Data().write(to: dir.appendingPathComponent("threads"))
      try FileManager.default.createDirectory(at: dir.appendingPathComponent("session-returns.json/blocked"),
        withIntermediateDirectories: true)
      s.connect()
      t.expect(rig.wait { s.isConnected && s.status == .idle })
      let url = dir.appendingPathComponent("drafts.json")
      let drafts = DraftStore(url: url)
      let thread = s.thread.id
      let files = [Attachment(kind: .file, path: rig.script.path)]
      let entry = DraftStore.Submission(id: "outbox-file", thread: thread, text: "", attachments: files)
      t.expect(drafts.addSubmission(entry, clearing: [:]))
      var accepted: [String] = [], back: [ReturnedPrompt] = []
      s.onSubmissionAccepted = { _, id in accepted.append(id); drafts.confirmSubmissions([id]) }
      s.onPromptsReturned = { _, prompts in
        back += prompts
        t.eq(DraftStore(url: url).submissions, [entry])
        t.expect(drafts.takeReturns(prompts.compactMap(\.id), thread: thread, into: [:], tray: files))
      }
      s.send("", attachments: files, submission: entry.id)
      t.expect(rig.wait { !accepted.isEmpty || !back.isEmpty })
      client.settle()
      t.eq(accepted, [])
      t.eq(back, [ReturnedPrompt(id: entry.id, text: "", attachments: files)])
      t.expect(!s.items.contains { $0.id == entry.id })
      let reopened = DraftStore(url: url)
      t.eq(reopened.submissions, [])
      t.eq(reopened.loadAttachments(keeping: [thread])[thread], files)
    }

    // A host that can't write its journal keeps returned prompts in the transcript, marked
    // unsent, instead of in memory only. One that can't remove a journal entry refuses the
    // receipt, so the window keeps its own and skips the prompt when it is offered again.
    do {
      let (client, s, window) = try open()
      defer { try? client.quit() }
      let dir = rig.dir.appendingPathComponent("round-\(round)")
      let journal = dir.appendingPathComponent("session-returns.json")
      try FileManager.default.createDirectory(at: journal.appendingPathComponent("in the way"), withIntermediateDirectories: true)
      s.send("sleep")
      t.expect(rig.wait { running(s) })
      s.send("kept")
      t.expect(rig.wait { s.queued == ["kept"] })
      s.cancel()
      t.expect(rig.wait { s.items.last?.text == "kept" && s.items.last?.unsent == true }, "put back, marked unsent")
      t.eq(window.returned, [])
      try FileManager.default.removeItem(at: journal)
      t.expect(rig.wait { s.status == .idle })

      var back: [ReturnedPrompt] = []
      s.onPromptsReturned = { _, prompts in back += prompts }
      s.send("sleep")
      t.expect(rig.wait { running(s) })
      s.send("journaled")
      t.expect(rig.wait { s.queued == ["journaled"] })
      s.cancel()
      t.expect(rig.wait { back.map(\.text) == ["journaled"] })
      t.expectPrivateFile(journal)
      t.expect(FileManager.default.fileExists(atPath: journal.path))
      chmod(dir.path, 0o555)
      var confirmed = false
      s.returnsSaved(back.compactMap(\.id)) { confirmed = true }
      client.settle()
      _ = rig.wait(0.3) { false }
      t.expect(!confirmed, "a receipt the host could not record is refused")
      t.expect(FileManager.default.fileExists(atPath: journal.path))
      chmod(dir.path, 0o755)
      s.returnsSaved(back.compactMap(\.id)) { confirmed = true }
      t.expect(rig.wait { confirmed })
      t.expect(!FileManager.default.fileExists(atPath: journal.path))
    }

    // A returned prompt stays with the host until the window says it saved it. A window
    // that dies first is sent it again, under the same id, so it can skip a repeat; one
    // that did answer is not. A window that can't take prompts gets the bubbles back.
    for receipts in [false, true] {
      try? FileManager.default.removeItem(atPath: pidfile + ".crashed")
      let dir = rig.dir.appendingPathComponent("receipts-\(receipts)")
      let store = makeStore(in: dir)
      let thread = ThreadInfo(projectID: project.id, agent: "fake", cwd: rig.dir.path)
      store.seed(project, [thread])
      let bridge = "/tmp/walrus-queue-test-\(UUID()).sock"
      /// A window whose process is `owner`, so killing that plays a crash. Without
      /// `receipts` it takes prompts back but never says it saved them, as a window does
      /// whose draft write failed, or that died just before it could.
      @MainActor func attach(window: [String]? = nil, grace: TimeInterval = 60) throws -> (SessionHostClient, ReceiptWindow, Process) {
        let owner = Process()
        owner.executableURL = URL(fileURLWithPath: "/bin/sleep")
        owner.arguments = ["120"]
        try owner.run()
        let client = try SessionHostClient(helper: helper, store: store, handoffs: dir.appendingPathComponent("handoffs"),
          bridgePath: bridge, grace: grace, owner: owner.processIdentifier, windowFeatures: window)
        let seen = ReceiptWindow()
        Mirrors().serve(client, spec: { _ in spec }) { s in
          s.onPromptsReturned = { [weak s] _, back in
            seen.returned += back
            let ids = back.compactMap(\.id)
            if receipts { s?.returnsSaved(ids) { seen.confirmed += ids } }
          }
          seen.mirror = s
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
      t.expect(rig.wait { running(s) })
      s.send("a")
      s.send("b")
      t.expect(rig.wait { s.queuedIDs?.count == 2 })
      s.removeQueued(s.queuedIDs![0], edit: true)
      t.expect(rig.wait { one.returned.map(\.text) == ["a"] })
      t.expect(one.returned.first?.id != nil, "a return crosses the socket with its id")
      first.settle()  // a receipt, when one was sent, has arrived
      t.eq(one.confirmed, receipts ? one.returned.compactMap(\.id) : [])
      let onFile = dir.appendingPathComponent("session-returns.json")
      t.expect(FileManager.default.fileExists(atPath: onFile.path) == !receipts, "kept on disk until a receipt")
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
        t.expect(rows.filter { $0.kind == .user && $0.text != "sleep" }.allSatisfy { $0.unsent == true })
        t.expect(!FileManager.default.fileExists(atPath: onFile.path), "the transcript is their copy now")
        try third.quit()
        thirdOwner.terminate()
      } else {
        // Stop Agents and Quit with a queue, and the reply is all the window gets: the
        // host leaves the prompts on file. The next host offers them again under the same
        // ids (a window that saved them skips those) and forgets them on its receipt.
        t.expect(rig.wait { two.mirror?.status == .idle })
        let s2 = two.mirror!
        s2.send("sleep")
        t.expect(rig.wait { running(s2) })
        s2.send("at quit")
        t.expect(rig.wait { s2.queued == ["at quit"] })
        two.returned = []
        try second.quit()
        secondOwner.terminate()
        t.eq(two.returned.map(\.text), ["at quit"])
        t.expect(two.confirmed.count == 1, "nobody is left to confirm the returns of the quit")
        t.expect(FileManager.default.fileExists(atPath: onFile.path))
        let (next, four, nextOwner) = try attach(grace: 1)
        next.settle()
        t.expect(four.returned == two.returned, "offered again by the next host, same id")
        t.expect(rig.wait { next.settle(); return four.confirmed == two.returned.compactMap(\.id) })
        t.expect(!FileManager.default.fileExists(atPath: onFile.path))

        // The window dies and nobody comes back in time: the host stops its agents. The
        // follow-up that was waiting is not left as a bubble that looks sent; it is on
        // file for the next window's composer.
        let s3 = next.sessionForDelivery!(thread)!
        s3.send("sleep")
        t.expect(rig.wait { running(s3) && s3.agentPID != nil })
        s3.send("late")
        t.expect(rig.wait { s3.queued == ["late"] })
        let pid = s3.agentPID
        crash(next, nextOwner)
        t.expect(rig.wait { !FakeAgentRig.alive(pid) }, "stopped when the grace period ends")
        t.expect(rig.wait { FileManager.default.fileExists(atPath: onFile.path) })
        _ = rig.wait(0.5) { false }
        store.flush()
        t.expect(!store.loadTranscript(thread.id).contains { $0.text == "late" })
        let (last, five, lastOwner) = try attach()
        last.settle()
        t.eq(five.returned.map(\.text), ["late"])
        try last.quit()
        lastOwner.terminate()
      }
    }

    // Send now through the host: the mirror offers it only mid-turn, and only on a host
    // that lists `steering`.
    FileManager.default.createFile(atPath: pidfile + ".steer", contents: nil)
    do {
      let (client, s, _) = try open()
      defer { try? client.quit() }
      s.send("hold")
      t.expect(rig.wait { s.status == .working && s.turnStarted != nil })
      s.send("go left")
      s.send("later")
      t.expect(rig.wait { s.queued == ["go left", "later"] && s.steerableIDs.count == 2 })
      s.steerQueued(s.steerableIDs[0])
      t.eq(s.steerableIDs, [])  // hidden at once, so a second click can't send it twice
      t.expect(rig.wait {
        s.status == .idle && s.items.filter { $0.kind == .assistant }.map(\.text) == ["steered=go left", "pong mode=auto"]
      })
      t.eq(users(s), ["hold", "go left", "later"])
    }
    // Stop from the window while a steer waits for its answer: the host applies it with
    // `cancelTurn`, and the steer the agent hands back goes to the composer, not into a turn.
    do {
      let (client, s, window) = try open()
      defer { try? client.quit() }
      s.send("sleep")
      t.expect(rig.wait { s.status == .working && s.turnStarted != nil })
      s.send("steered")
      t.expect(rig.wait { s.steerableIDs.count == 1 })
      s.steerQueued(s.steerableIDs[0])
      t.expect(rig.wait { s.items.contains { $0.text == "steered" && $0.dispatched == true } })
      s.cancel()
      t.expect(rig.wait(15) { window.returned == ["steered"] && s.status == .idle && !s.hasPendingPrompts })
      t.eq(users(s), ["sleep"])
    }
    do {
      let (client, s, _) = try open(host: SessionHostFeature.all.filter { $0 != SessionHostFeature.steering.rawValue })
      defer { try? client.quit() }
      s.send("hold")
      t.expect(rig.wait { running(s) })
      s.send("x")
      t.expect(rig.wait { s.queued == ["x"] && s.queuedIDs?.count == 1 })
      t.eq(s.steerableIDs, [])
      s.steerQueued(s.queuedIDs![0])
      client.settle()
      t.eq(s.queued, ["x"])
      t.expect(s.status != .error, "no steer went to a host that can't decode it")
      s.cancel()
      t.expect(rig.wait { s.status == .idle })
    }
    try? FileManager.default.removeItem(atPath: pidfile + ".steer")

    // "Approve all" through the host: the card goes at once, later requests never reach the
    // window, and turning it off asks again.
    do {
      let (client, s, _) = try open()
      defer { try? client.quit() }
      @MainActor func replies() -> Int { s.items.filter { $0.text.contains("a=allow,7=allow") }.count }
      s.send("perm2")
      t.expect(rig.wait { s.permission != nil })
      t.expect(s.canApproveAll)
      s.setApprovesAll(true)
      t.expect(s.approvesAll && s.permission == nil)
      t.expect(rig.wait { replies() == 1 && s.status == .idle })
      var asked = 0
      s.onNeedsInput = { _ in asked += 1 }
      s.send("perm2")
      t.expect(rig.wait { replies() == 2 && s.status == .idle })
      t.expect(s.approvesAll && asked == 0)
      s.setApprovesAll(false)
      client.settle()
      t.expect(!s.approvesAll)
      s.send("perm2")
      t.expect(rig.wait { s.permission != nil })
      s.cancel()
    }
    do {
      let (client, s, _) = try open(host: SessionHostFeature.all.filter { $0 != SessionHostFeature.approveAll.rawValue })
      defer { try? client.quit() }
      s.send("perm2")
      t.expect(rig.wait { s.permission != nil })
      t.expect(!s.canApproveAll)
      s.setApprovesAll(true)
      client.settle()
      t.expect(!s.approvesAll && s.permission != nil && s.status != .error, "nothing went to a host that can't decode it")
      s.cancel()
    }

    // A host from before the feature list: the controls are hidden and the new actions
    // are never sent, so nothing can fail to decode there.
    try? FileManager.default.removeItem(atPath: pidfile + ".crashed")
    do {
      let (client, s, _) = try open(host: [])
      defer { try? client.quit() }
      t.eq(client.hostFeatures, [])
      t.expect(!s.hasUniquePromptIDs, "no deferred answers on an older host")
      s.send("sleep")
      t.expect(rig.wait { running(s) })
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
      t.expect(rig.wait { running(s) })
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
