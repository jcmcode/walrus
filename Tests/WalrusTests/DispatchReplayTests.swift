import Foundation
import WalrusCore

func dispatchReplayTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    let file = rig.dir.appendingPathComponent("sample notes.txt")
    let attachment = Attachment(kind: .file, path: file.path)
    let original = "first line\n  second line\n"
    let store = Store(stateURL: rig.dir.appendingPathComponent("state.json"),
      threadsDir: rig.dir.appendingPathComponent("threads"))

    // Take the crash snapshot at the actual wire boundary. The fake records the blocks
    // it receives and replays them on session/load, after the attachment is gone.
    do {
      try Data(original.utf8).write(to: file)
      let (s, _) = rig.session(flags: ["--embedded", "--replay", "--claude"])
      defer { s.terminateNow() }
      let id = s.thread.id
      var superseded = false
      s.persistTranscript(in: store) { [unowned s] in
        if !superseded, s.items.contains(where: { $0.dispatched == true }) {
          superseded = true
          s.send("queued behind the file")
        }
      }
      var crashRows: [ChatItem] = []
      s.onTrace = { incoming, line in
        if !incoming, crashRows.isEmpty, line.contains("\"session/prompt\"") {
          crashRows = store.loadTranscript(id)
        }
      }
      // Keep the agent's history at the first delivery, as it was at the crash point.
      s.onTurnEnd = { [unowned s] _, _ in s.cancel() }
      s.send("", attachments: [attachment])
      t.expect(rig.wait { s.status == .idle && s.items.last?.kind == .assistant })
      t.expect(superseded)
      guard let row = crashRows.first else { return t.fail("no saved transcript before the prompt write") }
      t.eq(row.dispatched, true)
      t.eq(row.awaitingSend, true)
      t.eq(row.attachments, [attachment])
      t.expect(row.promptDigests?.first?.count == 32)
      t.expect(!String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("second line"))
      t.eq(crashRows.last?.text, "queued behind the file")
      t.eq(crashRows.last?.awaitingSend, true)
      let thread = s.thread, spec = s.spec
      s.terminateNow()
      try FileManager.default.removeItem(at: file)

      // Claude 0.113.0's prompt-to-claude and sdk-to-acp produced the fixture's two
      // user text chunks from this captionless file. Rebase its synthetic URI onto
      // the file we just sent so the actual dispatch evidence must match on load.
      let template = fixturesDir.appendingPathComponent("acp/claude/j_embedded_load.jsonl")
      let fixture = rig.dir.appendingPathComponent("load.jsonl")
      let relocated = try String(contentsOf: template, encoding: .utf8)
        .replacingOccurrences(of: "file:///example/sample%20notes.txt", with: file.absoluteString)
      try Data(relocated.utf8).write(to: fixture)
      let player = rig.dir.appendingPathComponent("player.py")
      try Data(fixturePlayer.utf8).write(to: player)
      var claude = spec
      claude.command = [rig.python, player.path, fixture.path]
      for (source, reply) in [(spec, "pong mode=auto"), (claude, "File received.")] {
        let recovered = ThreadSession(thread: thread, spec: source, cachedItems: crashRows)
        defer { recovered.terminateNow() }
        recovered.connect()
        t.expect(rig.wait { recovered.isConnected && recovered.status == .idle })
        t.eq(recovered.items.map(\.text), ["", ThreadSession.notSentHeader, "queued behind the file", reply])
        t.eq(recovered.items.first?.id, row.id)
        t.eq(recovered.items.first?.unsent, nil)
        t.eq(recovered.items.first?.dispatched, nil)
        t.eq(recovered.items.first?.promptDigests, row.promptDigests)
        t.eq(recovered.items.first { $0.text == "queued behind the file" }?.unsent, true)
      }

      // The same link and wrapper with different embedded bytes is a separate turn.
      try Data(relocated.replacingOccurrences(of: "  second line", with: " second line").utf8).write(to: fixture)
      let changed = ThreadSession(thread: thread, spec: claude, cachedItems: crashRows)
      defer { changed.terminateNow() }
      changed.connect()
      t.expect(rig.wait { changed.isConnected && changed.status == .idle })
      t.eq(changed.items.first { $0.id == row.id }?.unsent, true)
      t.eq(changed.items.filter { $0.kind == .user }.count, 3)
      t.eq(changed.items.last?.text, "File received.")
    }

    // The volume disappears after the marked save. Keep the prepared bytes as evidence,
    // but neither the caption nor a later Terminal UI turn beginning with it proves a send.
    do {
      try Data(original.utf8).write(to: file)
      let (s, pidfile) = rig.session(flags: ["--embedded", "--log"])
      defer { s.terminateNow() }
      var returned: [ReturnedPrompt] = []
      s.onPromptsReturned = { _, back in returned += back }
      s.persistTranscript(in: store)
      let waitForSave = s.itemsSaved!
      var cache: [ChatItem] = []
      s.itemsSaved = { [unowned s] in
        let landed = await waitForSave()
        cache = ThreadSession.settleOrphanedQueue(store.loadTranscript(s.thread.id)) ?? []
        try? FileManager.default.removeItem(at: file)
        return landed
      }
      s.send("review", attachments: [attachment])
      s.send("after review")
      t.expect(rig.wait { s.status == .error })
      t.eq(returned.map(\.text), ["review", "after review"])
      t.eq(returned.first?.attachments, [attachment])
      t.expect(!(try String(contentsOfFile: pidfile + ".log", encoding: .utf8)).contains("session/prompt"))
      guard let row = cache.first(where: { $0.text == "review" }) else { return t.fail("missing dispatch mark") }
      t.eq(row.dispatched, true)
      t.expect(row.promptDigests != nil)

      func replay(_ text: String) -> [ChatItem] {
        [ChatItem(kind: .user, text: text), ChatItem(kind: .assistant, text: "reply")]
      }
      for other in ["review the tests", "review", "review" + original + "extra", "review" + original.replacingOccurrences(of: "  ", with: " ")] {
        let later = replay(other)
        let result = ThreadSession.replayAlignment(cache: cache, replay: later)
        t.eq(result.sent, [])
        t.eq(result.tail, later)
      }
      t.eq(ThreadSession.replayAlignment(cache: cache, replay: replay("review" + original)).sent, [row.id])
      t.eq(ThreadSession.replayAlignment(cache: cache, replay: replay("review\n" + original)).sent, [row.id])
      var legacy = row
      legacy.promptDigests = nil
      let later = replay("review the tests")
      let result = ThreadSession.replayAlignment(cache: [legacy], replay: later)
      t.eq(result.sent, [])
      t.eq(result.tail, later)
      let sameReply = ThreadSession.replayAlignment(cache: [legacy, later[1]], replay: later)
      t.eq(sameReply.sent, [])
      t.eq(sameReply.tail, later)
    }

    // A failed versioned save cannot dispatch either the active message or its queued
    // successor. Stop during that wait also wins over the failure and returns each once.
    for stop in [false, true] {
      let (s, pidfile) = rig.session(flags: ["--log"])
      defer { s.terminateNow() }
      let blocked = Store(stateURL: store.stateURL, threadsDir: rig.script)
      s.persistTranscript(in: blocked)
      let waitForSave = s.itemsSaved!
      var waiting: CheckedContinuation<Void, Never>?
      s.itemsSaved = {
        await withCheckedContinuation { waiting = $0 }
        return await waitForSave()
      }
      var back: [ReturnedPrompt] = []
      s.onPromptsReturned = { _, prompts in back += prompts }
      s.send("first", attachments: [Attachment(kind: .file, path: rig.script.path)])
      t.expect(rig.wait { waiting != nil })
      s.send("second")
      if stop { s.cancel() }
      waiting?.resume()
      t.expect(rig.wait { s.status == (stop ? .idle : .error) })
      t.eq(back.map(\.text), ["first", "second"])
      t.eq(back.first?.attachments.first?.path, rig.script.path)
      t.eq(s.items.filter { $0.kind == .user }, [])
      t.expect(!(try String(contentsOfFile: pidfile + ".log", encoding: .utf8)).contains("session/prompt"))
      if stop { t.eq(s.lastError, nil) } else { t.expect(s.lastError?.contains("transcript couldn't be saved") == true) }
    }

    @MainActor func accepts(_ s: ThreadSession, _ id: String, saved: Bool, in store: Store) -> Bool? {
      var accepted: Bool?
      Task { accepted = await s.acceptsSubmission(id, transcriptSaved: saved, in: store) }
      t.expect(rig.wait { accepted != nil })
      return accepted
    }

    // Both host waits can fail. If acceptance resumes first it withdraws the active send.
    // If dispatch resumes first and the return journal fails, only putBack's in-memory
    // fallback exists. In either order the outbox owns it and the agent saw nothing.
    for acceptanceFirst in [true, false] {
      let (s, pidfile) = rig.session(flags: ["--log"])
      defer { s.terminateNow() }
      let blocked = Store(stateURL: store.stateURL, threadsDir: rig.script)
      s.persistTranscript(in: blocked)
      let waitForSave = s.itemsSaved!
      var waiting: CheckedContinuation<Void, Never>?
      s.itemsSaved = {
        await withCheckedContinuation { waiting = $0 }
        return await waitForSave()
      }
      s.onPromptsReturned = { [unowned s] _, prompts in s.putBack(prompts) }
      let submission = "pending-submission"
      t.expect(s.submit("pending", attachments: [], id: submission))
      t.expect(rig.wait { waiting != nil })
      if acceptanceFirst { t.eq(accepts(s, submission, saved: false, in: blocked), false) }
      waiting?.resume()
      t.expect(rig.wait { s.status == (acceptanceFirst ? .idle : .error) })
      if !acceptanceFirst {
        t.eq(s.items.first { $0.id == submission }?.unsent, true)
        t.eq(accepts(s, submission, saved: false, in: blocked), false)
      }
      // A second outstanding action for the same id now finds no row to withdraw.
      t.eq(accepts(s, submission, saved: false, in: blocked), false)
      // A superseding write of the removal itself also cannot acknowledge the id.
      t.eq(accepts(s, submission, saved: true, in: blocked), false)
      t.eq(blocked.loadTranscript(s.thread.id), [])
      t.expect(!s.items.contains { $0.id == submission || $0.text == ThreadSession.notSentHeader })
      t.expect(!(try String(contentsOfFile: pidfile + ".log", encoding: .utf8)).contains("session/prompt"))
    }

    // A send that finished while the host was waiting has left its durable row. Even
    // if the wait observed a failed save, that row can acknowledge the same id.
    do {
      let (s, _) = rig.session()
      defer { s.terminateNow() }
      s.persistTranscript(in: store)
      let id = "delivered-submission"
      t.expect(s.submit("delivered", attachments: [], id: id))
      t.expect(rig.wait { s.status == .idle && s.items.last?.kind == .assistant })
      t.eq(accepts(s, id, saved: false, in: store), true)
    }

    // A connection failure can move an unwritten submission from the queue to Retry
    // before the acceptance wait resumes. Returning it must also withdraw that Retry.
    do {
      let (s, _) = rig.session()
      defer { s.terminateNow() }
      var missing = s.spec
      missing.command = [rig.dir.appendingPathComponent("missing-agent").path]
      s.updateSpec(missing)
      let id = "unwritten-submission"
      t.expect(s.submit("pending", attachments: [], id: id))
      t.expect(rig.wait { s.status == .error && s.retryItemID != nil })
      t.eq(accepts(s, id, saved: false, in: store), false)
      t.eq(s.retryItemID, nil)
      t.expect(!s.items.contains { $0.id == id })
    }

    // Claude moves all embedded contexts after their links. Codex keeps each context
    // with its link. Interleaved files distinguish these full renderings.
    let uri = "file:///tmp/notes.txt", uri2 = "file:///tmp/second.txt"
    let blocks: [JSON] = [
      ["type": "text", "text": "review"],
      ["type": "resource", "resource": ["uri": .string(uri), "text": "one"]],
      ["type": "resource", "resource": ["uri": .string(uri2), "text": "two"]],
    ]
    let link = "[@notes.txt](\(uri))", link2 = "[@second.txt](\(uri2))"
    let ctx = "\n<context ref=\"\(uri)\">\none\n</context>", ctx2 = "\n<context ref=\"\(uri2)\">\ntwo\n</context>"
    for (agent, rendering) in [("claude-agent", link + link2 + ctx + ctx2), ("codex", link + ctx + link2 + ctx2)] {
      var row = ChatItem(kind: .user, text: "review", attachments: [attachment])
      row.unsent = true
      row.dispatched = true
      row.promptDigests = PromptReplay.digests(blocks, agentName: "@agentclientprotocol/\(agent)-acp")
      func confirmed(_ text: String) -> Set<String> {
        ThreadSession.replayAlignment(cache: [row], replay: [ChatItem(kind: .user, text: text)]).sent
      }
      t.eq(confirmed("review" + rendering), [row.id])
      t.eq(confirmed("reviewonetwo"), [row.id])
      t.eq(confirmed("review" + link + link2), [])
      t.eq(confirmed("review" + rendering + "!"), [])
    }
  }
}
