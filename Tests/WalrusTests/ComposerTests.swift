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
