import Foundation
import WalrusCore

private func draftsURL() -> URL {
  FileManager.default.temporaryDirectory
    .appendingPathComponent("walrus-drafts-\(UUID().uuidString)")
    .appendingPathComponent("drafts.json")
}

func draftStoreTests(_ t: T) throws {
  let url = draftsURL()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let a = UUID(), b = UUID(), gone = UUID()

  // Round trip, through the debounce: only the newest of a burst is written.
  let store = DraftStore(url: url, delay: 0.02)
  t.eq(store.load(keeping: [a, b]), [:])
  store.save([a: "first"])
  store.save([a: "half a prompt\nsecond line", b: "héllo 🦭", gone: "orphan"])
  t.eq(store.latest?[a], "half a prompt\nsecond line")
  store.flush()
  t.expectPrivateFile(url)
  let reopened = DraftStore(url: url)
  t.eq(reopened.load(keeping: [a, b, gone]).count, 3)

  // Prune: a draft whose thread no longer exists is not handed back.
  t.eq(reopened.load(keeping: [a, b]), [a: "half a prompt\nsecond line", b: "héllo 🦭"])
  t.eq(reopened.load(keeping: []), [:])

  // The debounced write lands by itself, without a flush.
  store.save([a: "later"])
  // Block the main thread while waiting so a write wrongly scheduled on the main queue still fails.
  let deadline = Date().addingTimeInterval(3)
  while Date() < deadline, DraftStore(url: url).load(keeping: [a]) != [a: "later"] { usleep(10_000) }
  t.eq(DraftStore(url: url).load(keeping: [a]), [a: "later"])

  // Clearing the last draft empties the file too.
  store.save([:])
  store.flush()
  t.eq(reopened.load(keeping: [a, b]), [:])

  // Garbled files are an empty store, and the next save repairs them.
  for junk in ["", "not json", "[1,2]", "{\"drafts\": 7}", "{\"drafts\": [\"x\"]}"] {
    try Data(junk.utf8).write(to: url)
    t.eq(reopened.load(keeping: [a]), [:])
  }
  // Wrong-shaped entries are skipped one by one.
  let mixed = "{\"drafts\": {\"\(a.uuidString)\": \"kept\", \"nope\": \"x\", \"\(b.uuidString)\": 4, \"\(gone.uuidString)\": \"\"}}"
  try Data(mixed.utf8).write(to: url)
  t.eq(reopened.load(keeping: [a, b, gone]), [a: "kept"])
  store.save([b: "repaired"])
  store.flush()
  t.eq(reopened.load(keeping: [a, b]), [b: "repaired"])

  // Caps: an absurd draft is truncated on a character boundary, and the count is bounded.
  let huge = String(repeating: "é🦭", count: DraftStore.maxDraftBytes)
  let cut = DraftStore.decode(DraftStore.encode([a: huge]))[a] ?? ""
  t.expect(!cut.isEmpty && cut.utf8.count <= DraftStore.maxDraftBytes)
  t.expect(huge.hasPrefix(cut))
  var many: [UUID: String] = [:]
  for _ in 0..<(DraftStore.maxDrafts + 20) { many[UUID()] = "x" }
  t.eq(DraftStore.bounded(many).count, DraftStore.maxDrafts)
  // Over the limit it keeps a returned-prompt draft first, then the lowest ids, so every save
  // keeps the same drafts.
  let returned = UUID(uuidString: "FFFFFFFF-0000-0000-0000-000000000000")!
  many[returned] = "returned"
  let kept = DraftStore.bounded(many, uncapped: [returned])
  t.eq(kept.count, DraftStore.maxDrafts)
  t.eq(kept[returned], "returned")
  let expectedIDs = Set(many.keys.filter { $0 != returned }.sorted { $0.uuidString < $1.uuidString }
    .prefix(DraftStore.maxDrafts - 1)).union([returned])
  t.eq(Set(kept.keys), expectedIDs)
  try Data(count: DraftStore.maxFileBytes + 1).write(to: url)
  t.eq(reopened.load(keeping: [a]), [:])

  // No URL: nothing is written anywhere, but the latest value is still visible.
  let memory = DraftStore(url: nil)
  memory.save([a: "x"])
  memory.flush()
  t.eq(memory.latest, [a: "x"])
  t.eq(memory.load(keeping: [a]), [:])
  t.eq(memory.keepBadCopy(), nil)

  // The thread index could not be read (nil): every draft is kept, so the next save
  // can't write an empty file over them, and a copy goes beside the index's own.
  store.save([a: "kept", gone: "also kept"])
  store.flush()
  t.eq(reopened.load(keeping: nil), [a: "kept", gone: "also kept"])
  try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
  let copy = reopened.keepBadCopy(stamp: 42)
  if let copy { t.expectPrivateFile(copy) }
  t.eq(copy?.lastPathComponent, url.lastPathComponent + ".bad-42")
  t.eq(copy.flatMap { try? Data(contentsOf: $0) }.map(DraftStore.decode), [a: "kept", gone: "also kept"])
  // The launch sequence with a garbled index: `Store.load()` hands back no threads.
  let dir = url.deletingLastPathComponent()
  let index = makeStore(in: dir)
  try Data("{ not an index".utf8).write(to: index.stateURL)
  let read = index.loadReportingLoss()
  t.expect(!read.isComplete)
  t.eq(index.load().threads.count, 0)
  let launched = DraftStore(url: url, delay: 0.01)
  let drafts = launched.load(keeping: read.isComplete ? Set(read.state.threads.map(\.id)) : nil)
  launched.save(drafts.merging([b: "typed after launch"]) { $1 })
  launched.flush()
  t.expectPrivateFile(url)
  t.eq(reopened.keepBadCopy(stamp: 42), nil)
  t.eq(copy.flatMap { try? Data(contentsOf: $0) }.map(DraftStore.decode), [a: "kept", gone: "also kept"])
  t.expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).allSatisfy { !$0.hasPrefix(".walrus-") })
  t.eq(DraftStore(url: url).load(keeping: nil), [a: "kept", gone: "also kept", b: "typed after launch"])
  // A missing drafts file has nothing to copy.
  try FileManager.default.removeItem(at: url)
  t.eq(reopened.keepBadCopy(stamp: 43), nil)

  try draftTrayTests(t, dir: dir)
  try draftLimitTests(t, dir: dir)
  try draftOutboxTests(t, dir: dir)
  try draftOutboxRecoveryTests(t, dir: dir)
  try draftSubmissionSpaceTests(t, dir: dir)
  draftProbeLifetimeTests(t)
}

/// The extra outbox metadata can push an otherwise valid file over the limit. A send
/// cannot make room for itself by discarding a different composer's work.
private func draftSubmissionSpaceTests(_ t: T, dir: URL) throws {
  let a = UUID(), b = UUID()
  let large = String(repeating: "d", count: 1024)
  let staged = Attachment(kind: .file, path: "/tmp/staged.txt", name: large)
  let send = DraftStore.Submission(id: "submit", thread: a, text: "send", attachments: [])
  let reply = DraftStore.Submission(id: "island", thread: a, text: "reply", attachments: [])
  for kind in ["text", "tray", "project"] {
    let url = dir.appendingPathComponent("submission-space-\(kind).json")
    let unrelated = kind == "text" ? [b: large] : [:]
    let trays = kind == "tray" ? [b: [staged]] : [:]
    let chats = kind == "project" ? [b: DraftStore.NewChat(text: large)] : [:]
    var drafts = unrelated
    drafts[a] = send.text
    let original = DraftStore.encode(drafts, trays: trays, newChats: chats)
    try original.write(to: url)
    let store = DraftStore(url: url, delay: 60, maxFileBytes: original.count + 1)
    store.save(drafts)
    t.expect(!store.addSubmission(send, clearing: unrelated), "chat send evicted \(kind)")
    t.eq(try Data(contentsOf: url), original)
    t.expect(!store.addSubmission(reply, preserving: drafts), "island reply evicted \(kind)")
    t.eq(try Data(contentsOf: url), original)
    t.eq(store.latest, drafts)
    t.eq(store.submissions, [])
    store.flush()
    t.eq(try Data(contentsOf: url), original)
    store.saveAttachments([:])
    store.saveNewChats([:])
    t.expect(store.addSubmission(send, clearing: [:]), "a later send with room was blocked")
  }

  // An acknowledged return must keep its whole draft and receipt as well.
  let url = dir.appendingPathComponent("submission-receipt.json")
  let returned = [b: large]
  let previous = DraftStore.encode(returned, returned: ["kept"], uncapped: [b], returnedThreads: ["kept": b])
  let store = DraftStore(url: url, delay: 60, maxFileBytes: previous.count + 1)
  t.expect(store.takeReturns(["kept"], thread: b, into: returned))
  t.expect(!store.addSubmission(send, clearing: returned))
  t.eq(try Data(contentsOf: url), previous)
  t.eq(store.savedReturns(among: ["kept"]), ["kept"])

  let crowded = Dictionary(uniqueKeysWithValues: (0...DraftStore.maxDrafts).map { _ in (UUID(), "draft") })
  let counted = DraftStore(url: dir.appendingPathComponent("submission-count.json"))
  t.expect(!counted.addSubmission(send, clearing: crowded))
  t.eq(counted.submissions, [])

  // A long paste in the chat shouldn't prevent a short, independent island reply.
  let longURL = dir.appendingPathComponent("island-long-draft.json")
  let island = DraftStore(url: longURL, delay: 60)
  let long = [a: String(repeating: "x", count: DraftStore.maxDraftBytes) + "🦭"]
  island.save(long)
  t.expect(island.addSubmission(reply, preserving: long))
  t.eq(DraftStore(url: longURL).submissions, [reply])
  t.eq(DraftStore(url: longURL).load(keeping: nil), long)
  island.confirmSubmissions([reply.id])
  island.flush()
  t.eq(DraftStore(url: longURL).load(keeping: nil), long)
  t.eq(DraftStore(url: longURL).submissions, [])
}

/// A filesystem call on a disconnected mount can outlive every tray and send attempt.
/// Leave the single call running while releasing callers as soon as they give up.
private func draftProbeLifetimeTests(_ t: T) {
  final class Mount: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var calls = 0
    func check() -> Bool {
      lock.withLock { calls += 1 }
      started.signal()
      return resume.wait(timeout: .now() + 10) == .success
    }
  }
  final class Answers: @unchecked Sendable {
    var cancelled: [Bool]?, final: [Bool]?, timedOut = 0
  }
  let mount = Mount(), answers = Answers()
  let check = DraftStore.PathProbes { _ in mount.check() }
  let file = Attachment(kind: .file, path: "/tmp/offline")
  let cancelled = DispatchSemaphore(value: 0), timed = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
  let task = Task.detached {
    answers.cancelled = await check.available([file], timeout: .seconds(30))
    cancelled.signal()
  }
  t.expect(mount.started.wait(timeout: .now() + 2) == .success)
  task.cancel()
  t.expect(cancelled.wait(timeout: .now() + 2) == .success)
  t.eq(answers.cancelled, nil)
  t.eq(check.waiterCount, 0)
  Task.detached {
    for _ in 0..<8 {
      if await check.available([file], timeout: .milliseconds(2)) == nil { answers.timedOut += 1 }
    }
    timed.signal()
  }
  t.expect(timed.wait(timeout: .now() + 2) == .success)
  t.eq(answers.timedOut, 8)
  t.eq(check.waiterCount, 0)
  Task.detached {
    answers.final = await check.available([file, file], timeout: .seconds(5))
    done.signal()
  }
  let deadline = Date().addingTimeInterval(2)
  while check.waiterCount == 0 && Date() < deadline { usleep(1000) }
  t.eq(check.waiterCount, 1)
  // A peer timing out must not remove the live registration.
  Task.detached {
    _ = await check.available([file], timeout: .milliseconds(2))
    timed.signal()
  }
  t.expect(timed.wait(timeout: .now() + 2) == .success)
  t.eq(check.waiterCount, 1)
  mount.resume.signal()
  t.expect(done.wait(timeout: .now() + 2) == .success)
  t.eq(answers.final, [true, true])
  t.eq(check.waiterCount, 0)
  t.eq(mount.lock.withLock { mount.calls }, 1)
}

/// A returned submission may have no copy at the host. The file must hold either its
/// original entry or the whole merged draft, even after unrelated edits or a crash.
private func draftOutboxRecoveryTests(_ t: T, dir: URL) throws {
  let url = dir.appendingPathComponent("outbox-recovery.json")
  let a = UUID(), b = UUID(), c = UUID()
  let image = Attachment(kind: .image, path: "/tmp/recovered.png")
  let first = DraftStore.Submission(id: "first", thread: a, text: "first", attachments: [image])
  let other = DraftStore.Submission(id: "other", thread: b, text: "other", attachments: [])
  let last = DraftStore.Submission(id: "last", thread: a, text: "last", attachments: [])
  let waiting = [first, other, last]
  let limit = 2048
  func reopen() -> DraftStore { DraftStore(url: url, delay: 60, maxFileBytes: limit) }
  let store = reopen()
  for entry in waiting { t.expect(store.addSubmission(entry, clearing: [:])) }
  let staged = Attachment(kind: .file, path: "/tmp/typed.txt")
  store.save([a: "already typed"])
  store.saveAttachments([a: [staged]])
  let merged = [a: "first\nlast\n" + String(repeating: "x", count: limit) + "\nalready typed"]
  let own = [first.id, last.id]
  let returned = own + ["from-host"]
  t.expect(!store.takeReturns(returned, thread: a, into: merged, tray: [image, staged]))
  t.expect(own.allSatisfy(store.hasTakenReturn), "skip a duplicate while the merged draft is visible")
  t.eq(store.savedReturns(among: returned), [])
  let crash = reopen()
  t.eq(crash.submissions, waiting)
  t.eq(crash.load(keeping: nil), [a: "already typed"])
  t.eq(crash.loadAttachments(keeping: nil), [a: [staged]])
  t.expect(!returned.contains(where: crash.hasTakenReturn), "recover both sources after a crash")

  // An ordinary save and another successful restore must not certify this failed one.
  var newer = merged
  newer[c] = "newer"
  store.confirmSubmissions([first.id])  // late acceptance cannot split a pending merge
  store.save(newer)
  store.flush()
  t.eq(store.savedReturns(among: returned), [])
  t.eq(reopen().submissions, waiting)
  t.eq(reopen().load(keeping: nil)[c], "newer")
  let independent = DraftStore.Submission(id: "independent", thread: UUID(), text: "small", attachments: [])
  t.expect(store.addSubmission(independent, clearing: newer), "the pending restore blocked an independent send")
  t.eq(reopen().submissions, waiting + [independent])
  store.confirmSubmissions([independent.id])
  newer[b] = other.text
  t.expect(store.takeReturns([other.id], thread: b, into: newer))
  t.eq(store.savedReturns(among: returned + [other.id]), [other.id])
  t.eq(reopen().submissions, [first, last])

  // A later edit that fits replaces the fallback with the latest text and tray together.
  newer[a] = "first\nlast\nnewer text"
  store.save(newer)
  store.flush()
  t.eq(store.savedReturns(among: returned), returned)
  let recovered = reopen()
  t.eq(recovered.load(keeping: nil), newer)
  t.eq(recovered.loadAttachments(keeping: nil), [a: [image, staged]])
  t.eq(recovered.submissions, [])
  t.expect(returned.allSatisfy(recovered.hasTakenReturn))
  t.eq(recovered.returnReceipts, ["from-host"])

  // A large tray with no text must yield to a smaller, independent merge. A tray edit
  // alone can then complete this restore without a keystroke.
  let traysURL = dir.appendingPathComponent("outbox-tray-recovery.json")
  func reopenTrays() -> DraftStore { DraftStore(url: traysURL, delay: 60, maxFileBytes: limit) }
  let trays = reopenTrays()
  let trayOnly = DraftStore.Submission(id: "image", thread: a, text: "", attachments: [image])
  t.expect(trays.addSubmission(trayOnly, clearing: [:]))
  t.expect(trays.addSubmission(other, clearing: [:]))
  let large = Attachment(kind: .file, path: "/tmp/long-name", name: String(repeating: "y", count: limit))
  t.expect(!trays.takeReturns([trayOnly.id], thread: a, into: [:], tray: [image, large]))
  t.expect(trays.takeReturns([other.id], thread: b, into: [b: other.text]))
  t.eq(reopenTrays().submissions, [trayOnly])
  t.eq(trays.savedReturns(among: [trayOnly.id, other.id]), [other.id])
  trays.saveAttachments([a: [image]])
  trays.flush()
  t.eq(reopenTrays().loadAttachments(keeping: nil), [a: [image]])
  t.eq(reopenTrays().load(keeping: nil), [b: other.text])
  t.eq(reopenTrays().submissions, [])

  // A debounce already waiting when the next entry is refused keeps the draft and
  // older sends. No unchecked, oversized candidate may reach the file.
  let raceURL = dir.appendingPathComponent("outbox-oversize.json")
  let racing = DraftStore(url: raceURL, delay: 0, maxFileBytes: limit)
  t.expect(racing.addSubmission(other, clearing: [c: "kept"]))
  t.expect(!racing.addSubmission(.init(id: other.id, thread: a, text: "duplicate", attachments: []), clearing: [:]))
  let big = DraftStore.Submission(id: "oversize", thread: a, text: String(repeating: "x", count: limit), attachments: [])
  for i in 0..<8 {
    let typed = [a: "waiting \(i)", c: "kept"]
    racing.save(typed)
    t.expect(!racing.addSubmission(big, clearing: [c: "kept"]))
    racing.flush()
    let saved = DraftStore(url: raceURL, maxFileBytes: limit)
    t.eq(saved.load(keeping: nil), typed)
    t.eq(saved.submissions, [other])
    t.expect(try Data(contentsOf: raceURL).count <= limit)
  }

  let memory = DraftStore(url: nil)
  t.expect(memory.addSubmission(first, clearing: [:]))
  t.expect(memory.takeReturns([first.id], thread: a, into: [a: first.text], tray: [image]))
  t.eq(memory.savedReturns(among: [first.id]), [first.id])
  t.eq(memory.submissions, [])

  // The island has its own text field. Its pending reply must survive a crash without
  // borrowing or clearing the main composer, even if a draft save is already scheduled.
  let islandURL = dir.appendingPathComponent("island-outbox.json")
  func reopenIsland() -> DraftStore { DraftStore(url: islandURL, delay: 60, maxFileBytes: limit) }
  let island = reopenIsland(), main = [a: "chat draft"]
  let reply = DraftStore.Submission(id: "reply", thread: a, text: "island message", attachments: [])
  island.save(main)
  island.saveAttachments([a: [staged]])
  t.expect(island.addSubmission(reply, preserving: main))
  let sent = reopenIsland()
  t.eq(sent.load(keeping: nil), main)
  t.eq(sent.loadAttachments(keeping: nil), [a: [staged]])
  t.eq(sent.submissions, [reply])
  island.flush()
  t.eq(reopenIsland().loadAttachments(keeping: nil), [a: [staged]])

  // If the reply alone fits but would evict the chat tray, refuse the outbox write.
  var largeReply = reply
  largeReply.id = "another"
  largeReply.text = String(repeating: "x", count: limit - 400)
  t.expect(DraftStore.encode(main, outbox: [reply, largeReply]).count <= limit)
  t.expect(!island.addSubmission(largeReply, preserving: main))
  t.eq(reopenIsland().submissions, [reply])
  t.eq(reopenIsland().loadAttachments(keeping: nil), [a: [staged]])

  // A reply the host never received rejoins the chat draft exactly once.
  let combined = [a: "island message\n\nchat draft"]
  t.expect(sent.takeReturns([reply.id], thread: a, into: combined, tray: [staged]))
  let reopened = reopenIsland()
  t.eq(reopened.load(keeping: nil), combined)
  t.eq(reopened.loadAttachments(keeping: nil), [a: [staged]])
  t.eq(reopened.submissions, [])
  t.expect(reopened.hasTakenReturn(reply.id))
}

/// A prompt sent to a session host stays in the outbox until the host says it queued it,
/// written together with the cleared composer, and is put back once whichever way it returns.
private func draftOutboxTests(_ t: T, dir: URL) throws {
  let url = dir.appendingPathComponent("outbox.json")
  let a = UUID(), b = UUID()
  let shot = dir.appendingPathComponent("outbox-shot.png")
  try Data("png".utf8).write(to: shot)
  let image = Attachment(kind: .image, path: shot.path)

  // Sent: one synchronous write holds the entry and the cleared composer and tray, never
  // the text in both places. A save still waiting can't bring the text back.
  let store = DraftStore(url: url, delay: 60)
  store.save([a: "typed", b: "other"])
  store.saveAttachments([a: [image]])
  let q = DraftStore.Submission(id: "s1", thread: a, text: "typed", attachments: [image])
  t.expect(store.addSubmission(q, clearing: [b: "other"]))
  let afterSend = DraftStore(url: url)
  t.eq(afterSend.load(keeping: nil), [b: "other"])
  t.eq(afterSend.loadAttachments(keeping: nil), [:])
  t.eq(afterSend.submissions, [q])
  store.flush()
  t.eq(DraftStore(url: url).load(keeping: nil), [b: "other"])

  // Confirmed by the host: gone with the next write.
  let confirming = DraftStore(url: url, delay: 0.01)
  confirming.confirmSubmissions(["s1"])
  confirming.flush()
  t.eq(DraftStore(url: url).submissions, [])
  t.eq(DraftStore(url: url).load(keeping: nil), [b: "other"])

  // Never confirmed (the reply was lost, or the window died): put back once under its id.
  // A later return of the same prompt from the host is skipped, and can be acknowledged.
  let window = DraftStore(url: url, delay: 60)
  let r = DraftStore.Submission(id: "s2", thread: a, text: "lost", attachments: [])
  t.expect(window.addSubmission(r, clearing: [b: "other"]))
  t.expect(!window.hasTakenReturn("s2"))
  t.expect(window.takeReturns(["s2"], thread: a, into: [a: "lost", b: "other"]))
  t.expect(window.hasTakenReturn("s2"))
  t.eq(window.submissions, [])
  t.eq(window.savedReturns(among: ["s2"]), ["s2"])
  let relaunched = DraftStore(url: url)
  t.eq(relaunched.load(keeping: nil), [a: "lost", b: "other"])
  t.eq(relaunched.submissions, [])
  t.expect(relaunched.hasTakenReturn("s2"), "remembered across a relaunch")
  t.eq(relaunched.returnReceipts, [])  // not a receipt: no host will confirm it
  // A receipt confirmed for it (the window acknowledges the host's copy) leaves it remembered.
  relaunched.confirmReturns(["s2"])
  t.expect(relaunched.hasTakenReturn("s2"))
  // A host return taken first, then the outbox: the outbox copy is skipped by the caller,
  // which asks `hasTakenReturn` (AppModel.restoreDraft).
  let order = DraftStore(url: dir.appendingPathComponent("outbox-order.json"), delay: 60)
  t.expect(order.addSubmission(DraftStore.Submission(id: "s3", thread: a, text: "x", attachments: []), clearing: [:]))
  t.expect(order.takeReturns(["s3"], thread: a, into: [a: "x"]))
  t.expect(order.hasTakenReturn("s3"))

  // Deleted threads lose their entries; an unreadable index (nil) prunes nothing.
  let pruned = DraftStore(url: url, delay: 60)
  t.expect(pruned.addSubmission(DraftStore.Submission(id: "s4", thread: b, text: "y", attachments: []), clearing: [:]))
  t.eq(DraftStore(url: url).loadAttachments(keeping: nil).count, 0)
  let unread = DraftStore(url: url)
  _ = unread.loadAttachments(keeping: nil)
  t.eq(unread.submissions.map(\.id), ["s4"])
  let gone = DraftStore(url: url)
  _ = gone.loadAttachments(keeping: [a])
  t.eq(gone.submissions, [])

  // One that would not fit the file is refused, and nothing is recorded.
  let small = DraftStore(url: dir.appendingPathComponent("outbox-small.json"), delay: 60, maxFileBytes: 2048)
  let big = DraftStore.Submission(id: "big", thread: a, text: String(repeating: "x", count: 4096), attachments: [])
  t.expect(!small.addSubmission(big, clearing: [:]))
  t.eq(small.submissions, [])

  // A slow host can have a full outbox. An attempted send must not evict an earlier
  // prompt on relaunch, or remove the new draft's tray before the caller sends it.
  let fullURL = dir.appendingPathComponent("outbox-full.json")
  let waiting = (0..<DraftStore.maxOutbox).map {
    DraftStore.Submission(id: "waiting-\($0)", thread: b, text: "prompt \($0)", attachments: [])
  }
  try DraftStore.encode([a: q.text], trays: [a: [image]], outbox: waiting).write(to: fullURL)
  let full = DraftStore(url: fullURL, delay: 60)
  t.expect(!full.addSubmission(q, clearing: [:]))
  t.eq(full.submissions, waiting)
  t.eq(full.loadAttachments(keeping: nil), [a: [image]])
  full.flush()
  let recovered = DraftStore(url: fullURL)
  t.eq(recovered.load(keeping: nil), [a: q.text])
  t.eq(recovered.submissions, waiting)
  full.confirmSubmissions([waiting[0].id])
  t.expect(full.addSubmission(q, clearing: [:]))
  t.eq(DraftStore(url: fullURL).submissions, Array(waiting.dropFirst()) + [q])

  // Nor one that can't be written.
  let blocked = dir.appendingPathComponent("outbox-blocked")
  try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
  let refused = DraftStore(url: blocked, delay: 60)
  refused.saveAttachments([a: [image]])
  t.expect(!refused.addSubmission(q, clearing: [:]))
  t.eq(refused.submissions, [])
  t.eq(refused.loadAttachments(keeping: nil), [a: [image]])  // the tray stays with the unsent prompt

  // A save of the typed text due while the submission is written can't put the text back
  // beside the outbox entry: the cleared draft replaced it in the same step.
  let racing = DraftStore(url: dir.appendingPathComponent("outbox-race.json"), delay: 0.05)
  racing.save([a: "typed"])
  t.expect(racing.addSubmission(DraftStore.Submission(id: "s5", thread: a, text: "typed", attachments: []), clearing: [:]))
  Thread.sleep(forTimeInterval: 0.2)
  racing.flush()
  let raced = DraftStore(url: dir.appendingPathComponent("outbox-race.json"))
  t.eq(raced.load(keeping: nil), [:])
  t.eq(raced.submissions.map(\.id), ["s5"])

  // More files than a tray's usual limit: a tray-only return is kept whole (and only then
  // acknowledged), and so is an outbox entry.
  let many = (0..<(DraftStore.maxTrayAttachments + 5)).map { Attachment(id: "f\($0)", kind: .file, path: "/tmp/many-\($0)") }
  let wide = dir.appendingPathComponent("outbox-wide.json")
  let trayOnly = DraftStore(url: wide, delay: 60)
  t.expect(trayOnly.takeReturns(["wide"], thread: b, into: [:], tray: many))
  t.eq(trayOnly.savedReturns(among: ["wide"]), ["wide"])
  t.eq(DraftStore(url: wide).loadAttachments(keeping: nil)[b]?.count, many.count)
  trayOnly.confirmReturns(["wide"])
  trayOnly.save([:])
  trayOnly.flush()
  t.eq(DraftStore(url: wide).loadAttachments(keeping: nil)[b]?.count, many.count)  // after the receipt too
  let wideOut = DraftStore(url: dir.appendingPathComponent("outbox-wide2.json"), delay: 60)
  let bulky = DraftStore.Submission(id: "bulk", thread: a, text: "", attachments: many)
  t.expect(wideOut.addSubmission(bulky, clearing: [:]))
  t.eq(DraftStore(url: dir.appendingPathComponent("outbox-wide2.json")).submissions, [bulky])

  // Tolerant decoding: entries of the wrong shape are skipped one by one.
  let entry = #"{"id":"ok","thread":"\#(a.uuidString)","text":"t","attachments":[{"kind":"image","path":"\#(shot.path)"},{"kind":"x"}]}"#
  let mixed = #"{"drafts":{},"outbox":[\#(entry),{"id":"","thread":"\#(a.uuidString)","text":"t"},{"id":"n","thread":"nope","text":"t"},7],"restoredSubmissions":["r",3]}"#
  let decoded = DraftStore.decodeOutbox(Data(mixed.utf8))
  t.eq(decoded.map(\.id), ["ok"])
  t.eq(decoded.first?.attachments.map(\.path), [shot.path])
  t.eq(DraftStore.decodeRestored(Data(mixed.utf8)), ["r"])
  t.eq(DraftStore.decodeOutbox(Data(#"{"drafts":{}}"#.utf8)), [])
  t.eq(DraftStore.decode(Data(mixed.utf8)), [:])
}

/// A composer tray is saved with the drafts: returned prompts' files and anything else
/// waiting in it come back after a relaunch, as long as their files are still there.
private func draftTrayTests(_ t: T, dir: URL) throws {
  let url = dir.appendingPathComponent("trays.json")
  let a = UUID(), b = UUID(), gone = UUID()
  let shot = dir.appendingPathComponent("shot.png"), notes = dir.appendingPathComponent("notes.txt")
  try Data("png".utf8).write(to: shot)
  try Data("notes".utf8).write(to: notes)
  let image = Attachment(kind: .image, path: shot.path, name: "Shot.png", mimeType: "image/png")
  let file = Attachment(kind: .file, path: notes.path)

  // Saved on their own, beside the drafts already on file, and read back in order.
  let store = DraftStore(url: url, delay: 0.01)
  store.save([a: "text"])
  store.flush()
  let launched = DraftStore(url: url, delay: 0.01)
  t.eq(launched.loadAttachments(keeping: [a, b]), [:])
  launched.saveAttachments([a: [image, file], b: [file], gone: [file]])
  launched.flush()
  t.eq(DraftStore(url: url).load(keeping: nil), [a: "text"])  // a tray change keeps the drafts
  t.eq(DraftStore(url: url).loadAttachments(keeping: [a, b, gone]), [a: [image, file], b: [file], gone: [file]])
  // Pruned with the drafts. A file that can't be found (an unmounted volume), or is now a
  // folder, is kept but unavailable: it comes back with its volume or the user removes it.
  try FileManager.default.removeItem(at: notes)
  let reopened = DraftStore(url: url, delay: 0.01)
  t.eq(reopened.loadAttachments(keeping: [a, b]), [a: [image, file], b: [file]])
  t.expect(DraftStore.isAvailable(image) && !DraftStore.isAvailable(file))
  try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
  t.expect(!DraftStore.isAvailable(file), "a folder is not a file to send")
  try FileManager.default.removeItem(at: notes)
  try Data("notes".utf8).write(to: notes)
  t.expect(DraftStore.isAvailable(file), "back with its volume")
  // The app asks off the main thread, and shares one check per path.
  final class ProbeBox: @unchecked Sendable { var found: [Bool]?? = .none; var cancelled: [Bool]?? = .none }
  let box = ProbeBox()
  let probed = DispatchSemaphore(value: 0)
  Task.detached {
    box.found = .some(await DraftStore.probeAvailable([image, file, file, image]))
    let gone = Task { await DraftStore.probeAvailable([file], timeout: .seconds(30)) }
    gone.cancel()
    box.cancelled = .some(await gone.value)
    probed.signal()
  }
  t.expect(probed.wait(timeout: .now() + 10) == .success)
  t.eq(box.found, .some([true, true, true, true]))
  // A cancelled check answers at once (nil, or the answer if it was already in).
  t.expect(box.cancelled != nil)
  try FileManager.default.removeItem(at: notes)
  // The next write keeps what was loaded, the unavailable entries too, but not the
  // pruned thread's.
  reopened.save([a: "text", b: "more"])
  reopened.flush()
  t.eq(DraftStore.decodeTrays(try Data(contentsOf: url)), [a: [image, file], b: [file]])
  reopened.saveAttachments([a: [image]])  // the user removed them
  reopened.flush()
  // A text save never drops a tray it was not told about.
  let typing = DraftStore(url: url, delay: 0.01)
  typing.save([a: "typed"])
  typing.flush()
  t.eq(DraftStore(url: url).loadAttachments(keeping: nil), [a: [image]])

  // A returned prompt's files go into the same synchronous write as its text and receipt.
  let slow = DraftStore(url: url, delay: 60)  // only a synchronous write can land
  _ = slow.loadAttachments(keeping: nil)
  t.expect(slow.takeReturns(["r1"], thread: b, into: [a: "text", b: "back"], tray: [image]))
  t.eq(DraftStore(url: url).loadAttachments(keeping: nil), [a: [image], b: [image]])
  t.eq(slow.savedReturns(among: ["r1"]), ["r1"])

  // Tolerant decoding: entries of the wrong shape are skipped one by one; a relative path
  // is not a staged file. Old files (no key) have no trays.
  let entry = #"{"id":"x","kind":"image","path":"\#(shot.path)","name":"Shot.png","mimeType":"image/png"}"#
  let mixed = #"{"drafts":{},"attachments":{"\#(a.uuidString)":[\#(entry),{"kind":"video","path":"/x"},{"kind":"file","path":"rel/x"},7],"nope":[\#(entry)],"\#(b.uuidString)":"x"}}"#
  t.eq(DraftStore.decodeTrays(Data(mixed.utf8)), [a: [Attachment(id: "x", kind: .image, path: shot.path, name: "Shot.png", mimeType: "image/png")]])
  t.eq(DraftStore.decodeTrays(Data(#"{"drafts":{}}"#.utf8)), [:])
  t.eq(DraftStore.decodeTrays(Data("junk".utf8)), [:])
  t.eq(DraftStore.decode(DraftStore.encode([:], trays: [a: [image]])), [:])
  let crowded = DraftStore.encode([:], trays: [a: Array(repeating: file, count: DraftStore.maxTrayAttachments + 5)])
  t.eq(DraftStore.decodeTrays(crowded)[a]?.count, DraftStore.maxTrayAttachments)

  // A keystroke that lands after prompts came back, before the editor showed them, is
  // made to the merged draft rather than replacing it (and the merge keeps the keystroke).
  let merged = ReturnedPrompt.mergedDraft("abc", returning: [ReturnedPrompt(text: "back")])
  t.eq(ReturnedPrompt.rebase(edit: "abcd", of: "abc", onto: merged), "back\n\nabcd")
  t.eq(ReturnedPrompt.rebase(edit: "", of: "abc", onto: merged), "back")  // sent or cleared
  t.eq(ReturnedPrompt.rebase(edit: "x", of: "", onto: "back"), "back\n\nx")
  t.eq(ReturnedPrompt.rebase(edit: "", of: "", onto: "back"), "back")
  t.eq(ReturnedPrompt.rebase(edit: "abX", of: "abc", onto: "abc"), "abX")  // nothing rewritten
  // An insertion goes after the draft: the edit is made at the start.
  t.eq(ReturnedPrompt.rebase(edit: "abcd", of: "abc", onto: "abc\n\n```\nlog\n```"), "abcd\n\n```\nlog\n```")
  // Neither end: not placed, and the caller keeps the rewritten draft.
  t.eq(ReturnedPrompt.rebase(edit: "abcd", of: "abc", onto: "something else"), nil)

  // In memory (isolated runs): nothing is written, and the tray is still remembered.
  let memory = DraftStore(url: nil)
  memory.saveAttachments([a: [image]])
  t.eq(memory.loadAttachments(keeping: nil), [a: [image]])
}

func promptHistoryTests(_ t: T) throws {
  // Own prompts newest first, then other threads'; blanks and repeats dropped.
  let list = PromptHistory.entries(
    own: ["fix the bug", "  ", "run tests", "fix the bug"], others: ["ship it", "run tests ", "explain"])
  t.eq(list, ["fix the bug", "run tests", "ship it", "explain"])
  t.eq(PromptHistory.entries(own: [], others: ["a", "b"]), ["a", "b"])
  t.eq(PromptHistory.entries(own: ["a", "b", "c"], others: ["d"], limit: 2), ["c", "b"])

  var h = PromptHistory()
  var asked = 0
  let source = { () -> [String] in asked += 1; return list }
  // Newer with nothing recalled does nothing, and doesn't even build the list.
  t.eq(h.step(older: false, current: "my draft", source: source), nil)
  t.eq(asked, 0)

  t.eq(h.step(older: true, current: "my draft", source: source), "fix the bug")
  t.eq(h.step(older: true, current: "fix the bug", source: source), "run tests")
  t.eq(h.step(older: true, current: "run tests", source: source), "ship it")
  t.eq(h.step(older: true, current: "ship it", source: source), "explain")
  // At the oldest: stays put.
  t.eq(h.step(older: true, current: "explain", source: source), nil)
  t.eq(h.cursor, 3)
  t.eq(h.step(older: false, current: "explain", source: source), "ship it")
  t.eq(h.step(older: false, current: "ship it", source: source), "run tests")
  t.eq(h.step(older: false, current: "run tests", source: source), "fix the bug")
  // Past the newest: the draft comes back.
  t.eq(h.step(older: false, current: "fix the bug", source: source), "my draft")
  t.eq(h.cursor, nil)
  t.eq(asked, 1)
  t.eq(h.step(older: false, current: "my draft", source: source), nil)

  // An empty draft is restored as empty.
  t.eq(h.step(older: true, current: "", source: source), "fix the bug")
  t.eq(h.step(older: false, current: "fix the bug", source: source), "")

  // With nothing set aside, editing a recalled prompt makes it the draft: ⌘↓ leaves it alone, and
  // ⌘↑ stashes it.
  t.eq(h.step(older: true, current: "", source: source), "fix the bug")
  t.eq(h.edit(from: "", to: "fix the bug"), "")  // unedited, not the user's writing
  t.eq(h.edit(from: "fix the bug", to: "fix the bug in the parser"), "fix the bug in the parser")
  t.eq(h.cursor, nil)
  t.eq(h.step(older: false, current: "fix the bug in the parser", source: source), nil)
  t.eq(h.step(older: true, current: "fix the bug in the parser", source: source), "fix the bug")
  t.eq(h.step(older: false, current: "fix the bug", source: source), "fix the bug in the parser")

  // The text already in the box is not offered back.
  t.eq(h.step(older: true, current: "fix the bug ", source: source), "run tests")
  t.eq(h.step(older: false, current: "run tests", source: source), "fix the bug ")

  // Nothing to recall, and reset.
  var empty = PromptHistory()
  t.eq(empty.step(older: true, current: "x", source: { [] }), nil)
  t.eq(empty.cursor, nil)
  t.eq(h.step(older: true, current: "", source: source), "fix the bug")
  h.reset()
  t.eq(h, PromptHistory())

  // Editing only the Unicode spelling of a copied filename still changes the submitted bytes.
  let composed = "café", decomposed = "cafe\u{301}"
  t.eq(h.step(older: true, current: "draft", source: { [composed] }), composed)
  t.eq(h.edit(from: "draft", to: composed), "draft")
  t.eq(h.edit(from: composed, to: decomposed).utf8.elementsEqual(decomposed.utf8), true)
  t.eq(h.aside, "draft")

  try setAsideDraftTests(t)
}

/// The draft a recalled prompt replaced is always either the saved draft or `aside`, and goes back
/// into the box exactly once.
private func setAsideDraftTests(_ t: T) throws {
  let source = { ["fix the bug", "run tests"] }
  /// ⌘↑ over "my draft".
  func recalled() -> PromptHistory {
    var h = PromptHistory()
    t.eq(h.step(older: true, current: "my draft", source: source), "fix the bug")
    t.eq(h.edit(from: "my draft", to: "fix the bug"), "my draft")
    t.eq(h.aside, "my draft")
    return h
  }

  // Edited: both are kept, wherever ⌘↑ / ⌘↓ go.
  var e = recalled()
  t.eq(e.edit(from: "fix the bug", to: "fix the bugs"), "fix the bugs")
  t.eq(e.step(older: true, current: "fix the bugs", source: source), "run tests")
  t.eq(e.edit(from: "fix the bugs", to: "run tests"), "my draft")
  t.eq(e.step(older: false, current: "run tests", source: source), "fix the bugs")
  t.eq(e.edit(from: "run tests", to: "fix the bugs"), "fix the bugs")
  t.eq(e.step(older: false, current: "fix the bugs", source: source), "my draft")
  t.eq(e.edit(from: "fix the bugs", to: "my draft"), "my draft")
  t.eq(e, PromptHistory())

  // Cleared: the saved draft is the one set aside, and stays within reach.
  for edits in [[], ["fix the bugs"]] {
    var h = recalled()
    var shown = "fix the bug"
    for text in edits { t.eq(h.edit(from: shown, to: text), text); shown = text }
    t.eq(h.edit(from: shown, to: ""), "my draft")
    // Text inserted now joins that draft, so nothing is left aside to come back twice.
    var inserted = h
    inserted.rewritten(to: "my draft @a.swift")
    t.eq(inserted, PromptHistory())
    // Leaving and coming back shows it.
    var back = h
    t.eq(back.edit(from: "", to: "my draft"), "my draft")
    t.eq(back, PromptHistory())
    var typed = h
    t.eq(typed.edit(from: "", to: "something else"), "something else")
    t.eq(typed.draft(afterSending: "something else"), "my draft")
    t.eq(h.step(older: false, current: "", source: source), "my draft")
  }

  // Sent, edited or not.
  t.eq(recalled().draft(afterSending: "fix the bug"), "my draft")
  var s = recalled()
  _ = s.edit(from: "fix the bug", to: "fix the bugs")
  t.eq(s.draft(afterSending: "fix the bugs"), "my draft")
  t.eq(PromptHistory().draft(afterSending: "anything"), nil)
  // Failed: back in the box as the user's, the draft still aside.
  var failed = recalled()
  failed.unsent("fix the bug")
  t.eq(failed.edit(from: "", to: "fix the bug"), "fix the bug")
  t.eq(failed.step(older: false, current: "fix the bug", source: source), "my draft")

  // Inserted into an edited prompt, on screen or not: still aside.
  var i = recalled()
  _ = i.edit(from: "fix the bug", to: "fix the bugs")
  i.rewritten(to: "fix the bugs @a.swift")
  t.eq(i.edit(from: "", to: "fix the bugs @a.swift"), "fix the bugs @a.swift")
  t.eq(i.aside, "my draft")
  // Into an unedited one it joins the draft itself, which is then all there is.
  var plain = recalled()
  plain.rewritten(to: "my draft @a.swift")
  t.eq(plain, PromptHistory())

  // Two message boxes of one thread. The second still shows the draft: sending or editing it there
  // leaves no older copy to come back.
  t.eq(recalled().draft(afterSending: "my draft"), nil)
  var peer = recalled()
  t.eq(peer.edit(from: "my draft", to: "my draft 2"), "my draft 2")
  t.eq(peer, PromptHistory())
  // Edited in the first, sent or edited on from the second: the draft comes back.
  var both = recalled()
  _ = both.edit(from: "fix the bug", to: "fix the bugs")
  _ = both.edit(from: "fix the bugs", to: "fix the bugs!")
  t.eq(both.draft(afterSending: "fix the bugs!"), "my draft")
}

func slashCommandTests(_ t: T) throws {
  func names(_ list: [String], _ query: String) -> [String] {
    SlashCommands.matches(list.map { SessionChoice(id: $0, name: $0) }, query: query).map(\.name)
  }
  let list = ["preview", "code-review", "review-pr", "tools:review", "review", "compact"]
  t.eq(names(list, "review"), ["review", "review-pr", "code-review", "tools:review", "preview"])
  t.eq(names(list, "REV"), ["review-pr", "review", "code-review", "tools:review", "preview"])
  t.eq(names(list, ""), list)
  t.eq(names(list, "nothing"), [])
  // Some agents list the slash too.
  t.eq(names(["/code-review", "/review"], "review"), ["/review", "/code-review"])
}

func approvalGateTests(_ t: T) throws {
  func gate(_ following: Bool, _ card: ClosedRange<CGFloat>?, _ age: TimeInterval = 5) -> ApprovalGate {
    ApprovalGate.decide(following: following, card: card, viewport: 100...500, shownFor: age)
  }
  // Following, or scrolled a little with the whole card still in view: one press answers.
  t.eq(gate(true, 300...450), .answer)
  t.eq(gate(false, 300...450), .answer)
  t.eq(gate(false, 99...501), .answer)
  // A card taller than the pane, at the bottom.
  t.eq(gate(true, 20...450), .answer)
  // Following, but the transcript hasn't got there yet (a jump, or a finger on the trackpad).
  t.eq(gate(true, 600...800), .reveal)
  t.eq(gate(true, 400...520), .reveal)
  t.eq(gate(true, 10...90), .reveal)
  // Out of view, or cut off, while scrolled up.
  t.eq(gate(false, 600...800), .reveal)
  t.eq(gate(false, 400...520), .reveal)
  t.eq(gate(false, 20...450), .reveal)
  // Not drawn yet.
  t.eq(gate(true, nil), .reveal)
  // It only just appeared.
  t.eq(gate(true, 300...450, 0.1), .wait)
  t.eq(gate(false, 600...800, 0.1), .reveal)
}

func modeCycleTests(_ t: T) throws {
  func ch(_ id: String, _ name: String) -> SessionChoice { SessionChoice(id: id, name: name, detail: nil) }
  let claude = [
    ch("default", "Manual"), ch("acceptEdits", "Accept Edits"), ch("auto", "Auto"), ch("plan", "Plan"),
    ch("bypassPermissions", "Bypass"),
  ]
  t.eq(ModeCycle.nextMode(after: "default", in: claude), "acceptEdits")
  t.eq(ModeCycle.nextMode(after: "auto", in: claude), "plan")
  // Wraps past bypass, never onto it.
  t.eq(ModeCycle.nextMode(after: "plan", in: claude), "default")
  // Already in full access: steps out.
  t.eq(ModeCycle.nextMode(after: "bypassPermissions", in: claude), "default")
  t.eq(ModeCycle.nextMode(after: nil, in: claude), "default")
  t.eq(ModeCycle.nextMode(after: "unknown", in: claude), "default")

  // A whole cycle from every start never reaches a full-access mode.
  let codex = ThreadSession.presentedModes([
    ch("read-only", "Read Only"), ch("workspace-write", "Auto"), ch("agent", "Auto review"),
    ch("agent-full-access", "Full Access"),
  ])
  let odd = [ch("a", "Ask"), ch("yolo", "YOLO"), ch("b", "Dangerous Mode"), ch("c", "Plan"), ch("x", "Full-Access")]
  for modes in [claude, codex, odd] {
    for start in modes.map(\.id) + ["?"] {
      var current: String? = start
      for _ in 0..<(modes.count * 2) {
        guard let next = ModeCycle.nextMode(after: current, in: modes) else { break }
        t.expect(ThreadSession.fullAccessModeID(in: modes.filter { $0.id == next }) == nil, "\(start) reached \(next)")
        t.expect(modes.contains { $0.id == next })
        current = next
      }
    }
  }
  t.eq(ModeCycle.cycle(odd).map(\.id), ["a", "c"])
  t.eq(ModeCycle.nextMode(after: "workspace-write", in: codex), "agent")
  t.eq(ModeCycle.nextMode(after: "agent", in: codex), "read-only")

  // A subagent's picker (auto + full access) has nowhere to cycle.
  let sub = ThreadSession.offeredModes(claude, subagent: true)
  t.eq(ModeCycle.nextMode(after: "auto", in: sub), nil)
  t.eq(ModeCycle.nextMode(after: "bypassPermissions", in: sub), "auto")
  t.eq(ModeCycle.nextMode(after: "default", in: []), nil)
  t.eq(ModeCycle.nextMode(after: "bypassPermissions", in: [ch("bypassPermissions", "Bypass")]), nil)
}

func composerInsertionTests(_ t: T) throws {
  func merged(_ draft: String, _ text: String) -> String { ComposerInsertion.merged(draft: draft, inserting: text) }
  // A mention or a one-line prompt joins the sentence being typed.
  t.eq(merged("", "@Sources/App.swift "), "@Sources/App.swift ")
  t.eq(merged("look at", "@Sources/App.swift "), "look at @Sources/App.swift ")
  t.eq(merged("look at ", "@a.swift "), "look at @a.swift ")
  t.eq(merged("first line\n", "@a.swift "), "first line\n@a.swift ")
  t.eq(merged("draft", ""), "draft")
  // Two inserts in a row both land.
  t.eq(merged(merged("", "@a.swift "), "@b.swift "), "@a.swift @b.swift ")

  // A block starts a new paragraph, whatever the draft ends with.
  let block = "CI failed:\n```\nerror\n```\n"
  t.eq(merged("", block), block)
  t.eq(merged("please fix", block), "please fix\n\n" + block)
  t.eq(merged("please fix\n", block), "please fix\n\n" + block)
  t.eq(merged("please fix\n\n", block), "please fix\n\n" + block)
  t.eq(merged("please fix\n\n\n", block), "please fix\n\n\n" + block)
  // A caller that still sends its own separator gets the same draft.
  t.eq(merged("please fix", "\n\n" + block), "please fix\n\n" + block)
  t.eq(merged("please fix", "\n" + block), "please fix\n\n" + block)
  t.eq(merged("please fix\n", "\n" + block), "please fix\n\n" + block)
  t.eq(merged("", "\n\n" + block), block)
  // A one-line block led by a separator is still a block.
  t.eq(merged("please fix", "\nApp.swift:12: rename this"), "please fix\n\nApp.swift:12: rename this")
  t.eq(merged("draft", "\n\n"), "draft")
  // After a mention, whose trailing space would otherwise be left dangling.
  t.eq(merged("see @a.swift ", block), "see @a.swift\n\n" + block)
  t.eq(merged("  ", block), block)
  // Two blocks.
  t.eq(merged(merged("", block), block), block + "\n" + block)
}

/// What a write certifies is what the next launch reads: every write fits the loader's
/// limits, and a draft or tray holding returned prompts is never cut or evicted while its
/// receipt is outstanding.
private func draftLimitTests(_ t: T, dir: URL) throws {
  let file = dir.appendingPathComponent("limits.json")
  func reload(_ limit: Int = DraftStore.maxFileBytes) -> DraftStore { DraftStore(url: file, maxFileBytes: limit) }
  let a = UUID(), b = UUID()

  // A returned text past the old 16 MiB limit is acknowledged only because a load reads it back whole.
  let huge = String(repeating: "r", count: 17 << 20)
  let store = DraftStore(url: file, delay: 60)
  t.expect(store.takeReturns(["huge"], thread: a, into: [a: huge, b: "other"]))
  t.eq(store.savedReturns(among: ["huge"]), ["huge"])
  t.eq(reload().load(keeping: nil)[a]?.utf8.count, huge.utf8.count)
  t.expect(reload().hasTakenReturn("huge"))
  try FileManager.default.removeItem(at: file)

  // Too large for the file even alone: never acknowledged, and the file written instead
  // still loads, with its receipt left out and the draft cut like any other.
  let small = 1 << 20
  let tight = DraftStore(url: file, delay: 60, maxFileBytes: small)
  let tooBig = String(repeating: "t", count: small + 4096)
  t.expect(!tight.takeReturns(["big"], thread: a, into: [a: tooBig, b: "kept"]))
  t.eq(tight.savedReturns(among: ["big"]), [])
  let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? .max
  t.expect(size <= small, "written within the limit: \(size)")
  t.eq(reload(small).load(keeping: nil)[b], "kept")
  t.eq(reload(small).load(keeping: nil)[a]?.utf8.count, DraftStore.maxDraftBytes)
  t.expect(!reload(small).hasTakenReturn("big"), "no receipt without its whole draft")
  try FileManager.default.removeItem(at: file)

  // Ordinary drafts give way, largest first, so the returned one fits whole.
  let fits = DraftStore(url: file, delay: 60, maxFileBytes: small)
  var crowd: [UUID: String] = [a: String(repeating: "k", count: small / 2)]
  for _ in 0..<8 { crowd[UUID()] = String(repeating: "o", count: DraftStore.maxDraftBytes) }
  t.expect(fits.takeReturns(["fits"], thread: a, into: crowd))
  t.eq(fits.savedReturns(among: ["fits"]), ["fits"])
  let loaded = reload(small).load(keeping: nil)
  t.eq(loaded[a]?.utf8.count, small / 2)
  t.expect(loaded.count > 1 && loaded.count < crowd.count, "some ordinary drafts kept, some shed: \(loaded.count)")
  try FileManager.default.removeItem(at: file)

  // More drafts than the count limit: a short returned draft keeps its place through an
  // ordinary save (its exemption holds while the receipt is outstanding).
  let last = UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!
  var many: [UUID: String] = [last: "returned"]
  for _ in 0..<(DraftStore.maxDrafts + 20) { many[UUID()] = "x" }
  let counted = DraftStore(url: file, delay: 0)
  t.expect(counted.takeReturns(["short"], thread: last, into: many))
  counted.save(many.merging([UUID(): "typed"]) { $1 })
  counted.flush()
  t.eq(reload().load(keeping: nil)[last], "returned")
  t.eq(counted.savedReturns(among: ["short"]), ["short"])
  try FileManager.default.removeItem(at: file)

  // A returned tray past the per-tray limit is saved and loaded whole, by the checked
  // write and by every ordinary one after it.
  let shot = dir.appendingPathComponent("limit-shot.png")
  try Data("png".utf8).write(to: shot)
  let tray = (0..<(DraftStore.maxTrayAttachments + 5)).map { Attachment(id: "a\($0)", kind: .image, path: shot.path) }
  let trays = DraftStore(url: file, delay: 0)
  t.expect(trays.takeReturns(["tray"], thread: a, into: [a: "see files"], tray: tray))
  t.eq(trays.savedReturns(among: ["tray"]), ["tray"])
  t.eq(reload().loadAttachments(keeping: nil)[a]?.count, tray.count)
  trays.save([a: "see files", b: "typing"])
  trays.flush()
  t.eq(reload().loadAttachments(keeping: nil)[a]?.count, tray.count)
  // Still whole once the receipt is confirmed: the returned files are in no other place.
  trays.confirmReturns(["tray"])
  trays.save([a: "see files", b: "typed on"])
  trays.flush()
  t.eq(reload().loadAttachments(keeping: nil)[a]?.count, tray.count)
  // An ordinary tray is still cut to the limit.
  let plain = DraftStore(url: file, delay: 0)
  plain.saveAttachments([b: tray])
  plain.flush()
  t.eq(reload().loadAttachments(keeping: nil)[b]?.count, DraftStore.maxTrayAttachments)
}

/// A new chat's unsent message has no thread yet: it is saved under its project.
func newChatDraftTests(_ t: T) throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-new-chats-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("drafts.json")
  let thread = UUID(), p = UUID(), q = UUID(), empty = UUID()
  let shot = Attachment(kind: .image, path: "/tmp/new-chat.png", name: "Shot.png", mimeType: "image/png")
  let chats = [p: DraftStore.NewChat(text: "first", attachments: [shot]), q: .init(attachments: [shot])]
  func reopened() -> DraftStore { DraftStore(url: url, delay: 60) }

  let store = reopened()
  store.save([thread: "draft"])
  store.saveNewChats(chats.merging([empty: .init()]) { a, _ in a })
  store.flush()
  t.eq(reopened().loadNewChats(keeping: nil), chats)
  t.eq(reopened().load(keeping: nil), [thread: "draft"])
  t.eq(DraftStore.decodeTrays(try Data(contentsOf: url)), [:])

  // Every other write carries them, one made without an outbox or return included.
  let typing = reopened()
  typing.save([thread: "more"])
  typing.flush()
  t.expect(typing.takeReturns(["r"], thread: thread, into: [thread: "back"]))
  t.expect(typing.addSubmission(.init(id: "s", thread: thread, text: "back", attachments: []), clearing: [:]))
  t.eq(reopened().loadNewChats(keeping: nil), chats)

  // Pruned against projects, but not when the index couldn't be read.
  let pruned = reopened()
  t.eq(pruned.loadNewChats(keeping: [q]), [q: chats[q]!])
  pruned.save([:])
  pruned.flush()
  t.eq(reopened().loadNewChats(keeping: nil), [q: chats[q]!])
  pruned.saveNewChats([:])
  pruned.flush()
  t.eq(reopened().loadNewChats(keeping: nil), [:])

  // Older files have none, and a damaged entry loses only itself.
  t.eq(DraftStore.decodeNewChats(Data(#"{"drafts":{}}"#.utf8)), [:])
  let mixed = #"{"newChats":{"\#(p.uuidString)":{"text":"kept","attachments":[7,{"kind":"file","path":"rel"}]},"\#(q.uuidString)":"x","nope":{"text":"y"},"\#(empty.uuidString)":{"text":3}}}"#
  t.eq(DraftStore.decodeNewChats(Data(mixed.utf8)), [p: .init(text: "kept")])

  // Typing in a new chat before any draft changed keeps the drafts there, pruned as they were loaded.
  let early = DraftStore(url: dir.appendingPathComponent("early.json"), delay: 60)
  early.save([thread: "draft", q: "gone"])
  early.flush()
  let launched = DraftStore(url: dir.appendingPathComponent("early.json"), delay: 60)
  t.eq(launched.load(keeping: [thread]), [thread: "draft"])
  for text in ["a", "ab"] {
    launched.saveNewChats([p: .init(text: text)])
    launched.flush()
  }
  let after = DraftStore(url: dir.appendingPathComponent("early.json"), delay: 60)
  t.eq(after.load(keeping: nil), [thread: "draft"])
  t.eq(after.loadNewChats(keeping: nil), [p: .init(text: "ab")])

  // Texts and trays share one limit.
  var crowd: [UUID: DraftStore.NewChat] = [:]
  for i in 0..<(DraftStore.maxDrafts * 2) { crowd[UUID()] = i.isMultiple(of: 2) ? .init(text: "x") : .init(attachments: [shot]) }
  t.eq(DraftStore.decodeNewChats(DraftStore.encode([:], newChats: crowd)).count, DraftStore.maxDrafts)

  // Within the file's limit, a returned prompt stays before an unsent new chat.
  let small = DraftStore(url: dir.appendingPathComponent("small.json"), delay: 60, maxFileBytes: 4096)
  small.saveNewChats([p: .init(text: String(repeating: "n", count: 3000)), q: .init(text: "short")])
  t.expect(small.takeReturns(["r"], thread: thread, into: [thread: String(repeating: "r", count: 3000)]))
  let kept = DraftStore(url: dir.appendingPathComponent("small.json"), delay: 60, maxFileBytes: 4096)
  t.eq(kept.load(keeping: nil)[thread]?.count, 3000)
  t.eq(kept.loadNewChats(keeping: nil), [q: .init(text: "short")])

  let memory = DraftStore(url: nil)
  memory.saveNewChats(chats)
  t.eq(memory.loadNewChats(keeping: nil), chats)

  // Editing just the spelling of a Unicode path is still an edit.
  let decomposed = "cafe\u{301}.swift"
  launched.saveNewChats([p: .init(text: "café.swift")])
  launched.flush()
  launched.saveNewChats([p: .init(text: decomposed)])
  launched.flush()
  let reloaded = DraftStore(url: dir.appendingPathComponent("early.json"))
  t.expect(reloaded.loadNewChats(keeping: nil)[p]?.text.utf8.elementsEqual(decomposed.utf8) == true)
}
