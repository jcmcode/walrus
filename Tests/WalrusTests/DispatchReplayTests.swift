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
    for agent in ["claude", "codex"] {
      try Data(original.utf8).write(to: file)
      let (s, _) = rig.session(flags: ["--embedded", "--replay", "--" + agent])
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

      // Replay chunks from Claude 0.113.0 and Codex 2.12.1's actual adapter
      // conversions. Rebase the sanitized URI onto the attachment in this run.
      let template = fixturesDir.appendingPathComponent("acp/\(agent)/j_embedded_load.jsonl")
      let fixture = rig.dir.appendingPathComponent("load.jsonl")
      let relocated = try String(contentsOf: template, encoding: .utf8)
        .replacingOccurrences(of: "file:///example/sample%20notes.txt", with: file.absoluteString)
      try Data(relocated.utf8).write(to: fixture)
      let player = rig.dir.appendingPathComponent("player.py")
      try Data(fixturePlayer.utf8).write(to: player)
      var adapter = spec
      adapter.command = [rig.python, player.path, fixture.path]
      let recovered = ThreadSession(thread: thread, spec: adapter, cachedItems: crashRows)
      defer { recovered.terminateNow() }
      recovered.connect()
      t.expect(rig.wait { recovered.isConnected && recovered.status == .idle })
      t.eq(recovered.items.map(\.text), ["", ThreadSession.notSentHeader, "queued behind the file", "File received."])
      t.eq(recovered.items.first?.id, row.id)
      t.eq(recovered.items.first?.unsent, nil)
      t.eq(recovered.items.first?.dispatched, nil)
      t.eq(recovered.items.first?.promptDigests, row.promptDigests)
      t.eq(recovered.items.first { $0.text == "queued behind the file" }?.unsent, true)

      // The file's bare text could have been typed in the terminal.
      let bare = ThreadSession(thread: thread, spec: spec, cachedItems: crashRows)
      defer { bare.terminateNow() }
      bare.connect()
      t.expect(rig.wait { bare.isConnected && bare.status == .idle })
      t.eq(bare.items.first { $0.id == row.id }?.unsent, true)
      t.eq(bare.items.filter { $0.kind == .user }.count, 3)
      t.eq(bare.items.last?.text, "pong mode=auto")

      // The same link and wrapper with different embedded bytes is a separate turn.
      try Data(relocated.replacingOccurrences(of: "  second line", with: " second line").utf8).write(to: fixture)
      let changed = ThreadSession(thread: thread, spec: adapter, cachedItems: crashRows)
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
      guard let pending = s.submitNamed("pending", attachments: [], id: submission),
        let duplicate = s.submitNamed("pending", attachments: [], id: submission) else { return t.fail("submission refused") }
      t.expect(pending === duplicate)
      t.expect(rig.wait { waiting != nil })
      if acceptanceFirst { t.eq(s.acceptsSubmission(pending, transcriptSaved: false), false) }
      waiting?.resume()
      t.expect(rig.wait { s.status == (acceptanceFirst ? .idle : .error) })
      if !acceptanceFirst {
        t.eq(s.items.first { $0.id == submission }?.unsent, true)
        t.eq(s.acceptsSubmission(pending, transcriptSaved: false), false)
      }
      // A second outstanding action for the same id now finds no row to withdraw.
      t.eq(s.acceptsSubmission(pending, transcriptSaved: false), false)
      // A superseding write of the removal itself also cannot acknowledge the id.
      t.eq(s.acceptsSubmission(duplicate, transcriptSaved: true), false)
      t.eq(blocked.loadTranscript(s.thread.id), [])
      t.expect(!s.items.contains { $0.id == submission || $0.text == ThreadSession.notSentHeader })
      t.expect(!(try String(contentsOfFile: pidfile + ".log", encoding: .utf8)).contains("session/prompt"))
    }

    // The writer accepted this send. Going offline after delivery cannot restore a
    // second copy when an overlapping action's persistence wait fails.
    do {
      let (s, _) = rig.session()
      defer { s.terminateNow() }
      s.persistTranscript(in: store)
      let id = "delivered-submission"
      guard let pending = s.submitNamed("delivered", attachments: [], id: id),
        let duplicate = s.submitNamed("delivered", attachments: [], id: id) else { return t.fail("submission refused") }
      t.expect(rig.wait { s.status == .idle && s.items.last?.kind == .assistant })
      store.flush()
      let offline = rig.dir.appendingPathComponent("offline-transcripts")
      try FileManager.default.moveItem(at: store.threadsDir, to: offline)
      t.eq(s.acceptsSubmission(pending, transcriptSaved: false), true)
      t.eq(s.acceptsSubmission(duplicate, transcriptSaved: false), true)
      try FileManager.default.moveItem(at: offline, to: store.threadsDir)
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
      guard let pending = s.submitNamed("pending", attachments: [], id: id) else { return t.fail("submission refused") }
      t.expect(rig.wait { s.status == .error && s.retryItemID != nil })
      t.eq(s.acceptsSubmission(pending, transcriptSaved: false), false)
      t.eq(s.retryItemID, nil)
      t.expect(!s.items.contains { $0.id == id })
    }

    // A docked subagent keeps a cancelled bubble after its dispatch save fails.
    // The writer never accepted it. Restoring the outbox must also remove that bubble.
    do {
      let (s, log) = rig.session(flags: ["--log"], subagent: true)
      defer { s.terminateNow() }
      let blocked = Store(stateURL: store.stateURL, threadsDir: rig.script)
      s.persistTranscript(in: blocked)
      let id = "docked-submission"
      guard let pending = s.submitNamed("follow-up", attachments: [], id: id),
        let duplicate = s.submitNamed("follow-up", attachments: [], id: id) else { return t.fail("submission refused") }
      t.expect(rig.wait { s.status == .error })
      t.expect(s.items.contains { $0.kind == .user && $0.id == id })
      t.eq(s.acceptsSubmission(pending, transcriptSaved: false), false)
      t.eq(s.acceptsSubmission(duplicate, transcriptSaved: true), false)
      t.expect(!s.items.contains { $0.id == id })
      t.expect(!(try String(contentsOfFile: log + ".log", encoding: .utf8)).contains("session/prompt"))
    }

    // Already-saved rows remain the session's even when disk access fails on a repeat.
    do {
      let (seed, _) = rig.session()
      var rows = [ChatItem(id: "old-delivered", kind: .user, text: "delivered"),
        ChatItem(id: "old-queued", kind: .user, text: "never delivered")]
      rows[1].awaitingSend = true
      let s = ThreadSession(thread: seed.thread, spec: seed.spec, cachedItems: rows)
      defer { s.terminateNow() }
      let settled = s.items
      for row in rows {
        guard let claim = s.submitNamed(row.text, attachments: [], id: row.id) else { return t.fail("repeat refused") }
        t.eq(s.acceptsSubmission(claim, transcriptSaved: false), true)
      }
      t.eq(s.items, settled)
      t.expect(!s.hasPendingPrompts)
    }

    // Neither adapter replays a file link as the reducer's plain Markdown link.
    // Codex also preserves an image's data URI in its mention on replay.
    let fileURI = "file:///example/notes.txt"
    let resourceLink: JSON = ["type": "resource_link", "uri": .string(fileURI), "name": "notes.txt"]
    for agent in ["@agentclientprotocol/codex-acp", "@agentclientprotocol/claude-agent-acp"] {
      var row = ChatItem(kind: .user, text: "", attachments: [attachment])
      row.unsent = true
      row.dispatched = true
      row.promptDigests = PromptReplay.digests([resourceLink], agentName: agent)
      func matches(_ text: String) -> Set<String> {
        ThreadSession.replayAlignment(cache: [row], replay: [ChatItem(kind: .user, text: text)]).sent
      }
      t.eq(matches("[@notes.txt](\(fileURI))"), [row.id])
      t.eq(matches("[notes.txt](\(fileURI))"), [])
      if agent == "@agentclientprotocol/codex-acp" {
        row.promptDigests = PromptReplay.digests([["type": "image", "mimeType": "image/png", "data": "AQI="]], agentName: agent)
        t.eq(matches("[@image](data:image/png;base64,AQI=)"), [row.id])
        t.eq(matches("[image]"), [])
      }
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
      t.eq(confirmed("reviewonetwo"), [])
      t.eq(confirmed("review\none\ntwo"), [])
      t.eq(confirmed("review" + link + link2), [])
      t.eq(confirmed("review" + rendering + "!"), [])
    }
  }
}
