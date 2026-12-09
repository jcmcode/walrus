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
  let reopened = DraftStore(url: url)
  t.eq(reopened.load(keeping: [a, b, gone]).count, 3)

  // Prune: a draft whose thread no longer exists is not handed back.
  t.eq(reopened.load(keeping: [a, b]), [a: "half a prompt\nsecond line", b: "héllo 🦭"])
  t.eq(reopened.load(keeping: []), [:])

  // The debounced write lands by itself, without a flush.
  store.save([a: "later"])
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
  t.eq(DraftStore.bounded(many), DraftStore.bounded(many))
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
  let copy = reopened.keepBadCopy(stamp: 42)
  t.eq(copy?.lastPathComponent, url.lastPathComponent + ".bad-42")
  t.eq(copy.flatMap { try? Data(contentsOf: $0) }.map(DraftStore.decode), [a: "kept", gone: "also kept"])
  // The launch sequence with a garbled index: `Store.load()` hands back no threads.
  let dir = url.deletingLastPathComponent()
  let index = Store(stateURL: dir.appendingPathComponent("state.json"), threadsDir: dir.appendingPathComponent("threads"))
  try Data("{ not an index".utf8).write(to: index.stateURL)
  let readable = index.loadIfReadable()
  t.expect(readable == nil)
  t.eq(index.load().threads.count, 0)
  let launched = DraftStore(url: url, delay: 0.01)
  let drafts = launched.load(keeping: readable.map { Set($0.threads.map(\.id)) })
  launched.save(drafts.merging([b: "typed after launch"]) { $1 })
  launched.flush()
  t.eq(DraftStore(url: url).load(keeping: nil), [a: "kept", gone: "also kept", b: "typed after launch"])
  // A missing drafts file has nothing to copy.
  try FileManager.default.removeItem(at: url)
  t.eq(reopened.keepBadCopy(stamp: 43), nil)

  try draftTrayTests(t, dir: dir)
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
  // Pruned with the drafts, and a file that is gone (or is now a folder) is dropped.
  try FileManager.default.removeItem(at: notes)
  try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
  let reopened = DraftStore(url: url, delay: 0.01)
  t.eq(reopened.loadAttachments(keeping: [a, b]), [a: [image]])
  // The next write keeps what was loaded, not the stale entries.
  reopened.save([a: "text", b: "more"])
  reopened.flush()
  t.eq(DraftStore.decodeTrays(try Data(contentsOf: url)), [a: [image]])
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

  // Editing a recalled prompt makes it the draft: ⌘↓ leaves it alone, and ⌘↑ stashes it.
  t.eq(h.step(older: true, current: "", source: source), "fix the bug")
  t.eq(h.step(older: false, current: "fix the bug in the parser", source: source), nil)
  t.eq(h.cursor, nil)
  t.eq(h.step(older: true, current: "fix the bug in the parser", source: source), "fix the bug")
  t.eq(h.step(older: false, current: "fix the bug", source: source), "fix the bug in the parser")

  // While a recalled prompt is showing untouched, the saved draft is still what was
  // typed before; an edit makes the text the draft, and so does stepping back out.
  var r = PromptHistory()
  t.eq(r.draft(showing: "half a thought"), "half a thought")
  t.eq(r.step(older: true, current: "half a thought", source: source), "fix the bug")
  t.eq(r.draft(showing: "fix the bug"), "half a thought")
  t.eq(r.step(older: true, current: "fix the bug", source: source), "run tests")
  t.eq(r.draft(showing: "run tests"), "half a thought")
  t.eq(r.draft(showing: "run tests again"), "run tests again")
  t.eq(r.step(older: false, current: "run tests", source: source), "fix the bug")
  t.eq(r.step(older: false, current: "fix the bug", source: source), "half a thought")
  t.eq(r.draft(showing: "half a thought"), "half a thought")
  r.reset()
  t.eq(r.draft(showing: ""), "")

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
