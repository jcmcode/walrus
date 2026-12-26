import AppKit
import SwiftUI
import WalrusCore

/// Drives a real composer with key events in an offscreen window (part of
/// `WALRUS_SNAPSHOT_ONLY=Composer`): drafts reach the draft store, ⌘↑ / ⌘↓ walk the
/// history and give the draft back, and ⇧Tab steps the mode without reaching full access.
/// Prints `composer keys: ok` or one line per failure.
@MainActor
enum ComposerKeyChecks {
  static func run(_ r: Snapshots.Renderer, session sample: ThreadSession) {
    let s = r.model.session(for: sample.thread, cachedItems: [])
    s.updateSpec(AgentSpec(id: "check", name: "Check", command: ["/usr/bin/false"]))
    s.modes = sample.modes
    s.currentMode = sample.currentMode
    let failures = CheckFailures(), expect = failures.expect
    func settle() { Snapshots.spin(0.15) }

    // A second thread of the same project, loaded, whose prompt the first can recall.
    let other = ThreadInfo(
      projectID: s.thread.projectID, agent: s.thread.agent, title: "other", cwd: s.thread.cwd, branch: "main")
    r.model.threads.append(other)
    _ = r.model.session(
      for: other,
      cachedItems: [ChatItem(kind: .user, text: "from another thread", date: Date(timeIntervalSince1970: 10))])
    s.items = [
      ChatItem(kind: .user, text: "first prompt"), ChatItem(kind: .assistant, text: "Done."),
      ChatItem(kind: .user, text: "second prompt"),
    ]
    defer {
      r.model.threads.removeAll { $0.id == other.id }
      r.model.drafts[s.thread.id] = nil
    }

    let (window, editor) = mount(s, in: r.model, size: CGSize(width: 700, height: 160))
    defer { window.discard() }
    guard let tv = editor else {
      print("composer keys: FAILED: no editor in the composer")
      Snapshots.record("composer keys: no editor in the composer")
      return
    }
    func press(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags) {
      guard let e = Snapshots.keyDown(code: keyCode, flags, in: window) else {
        return expect(false, "no characters known for key \(keyCode)")
      }
      tv.keyDown(with: e)
      settle()
    }
    let up: UInt16 = 126, down: UInt16 = 125, tab: UInt16 = 48

    r.model.previewFiles(["Sources/App.swift"], in: s.thread.cwd)
    tv.insertText("🧪 @Ap then test", replacementRange: tv.selectedRange())
    settle()
    tv.setSelectedRange(NSRange(location: 6, length: 0))
    settle()
    press(tab, [])
    expect(tv.string == "🧪 @Sources/App.swift then test", "mid-draft completion: \(tv.string)")
    expect(tv.selectedRange().location == "🧪 @Sources/App.swift ".utf16.count, "completion caret")
    tv.setSelectedRange(NSRange(location: "🧪 @Sources/App.swift".utf16.count, length: 0))
    settle()
    press(tab, [])
    expect(tv.selectedRange().location == "🧪 @Sources/App.swift ".utf16.count, "exact match advances the caret")
    // ACP passes command names through verbatim. Even a matching command with
    // a tab in its name must leave the next token to the file popup.
    let commands = s.commands
    s.commands = [SessionChoice(id: "cmd", name: "cmd\t@Ap")]
    tv.selectAll(nil)
    tv.insertText("/cmd\t@Ap", replacementRange: tv.selectedRange())
    settle()
    press(tab, [])
    expect(tv.string == "/cmd\t@Sources/App.swift ", "tab-separated mention: \(tv.string)")
    s.commands = commands

    // Exercise the row action directly. A key event would be intercepted by
    // the input method before it reached the popup.
    tv.selectAll(nil)
    tv.insertText("@Ap ", replacementRange: tv.selectedRange())
    tv.setSelectedRange(NSRange(location: 3, length: 0))
    settle()
    tv.setMarkedText("Ap", selectedRange: NSRange(location: 2, length: 0),
      replacementRange: NSRange(location: 1, length: 2))
    settle()
    let caret = tv.selectedRange()
    expect(tv.hasMarkedText() && tv.string == "@Ap " && caret.location == 3, "marked mention setup")
    if let sync = tv.coordinator?.parent.sync {
      expect(sync.cursor(in: tv.string) == caret.location, "marked mention caret is active")
      var applied: String?
      let popup = ComposerSuggestions(model: r.model, cwd: s.thread.cwd, text: tv.string, commands: [],
        editor: sync, focused: true, apply: { applied = $0 }, resumeKey: { _ in false })
      popup.completeMention("Sources/App.swift")
      expect(applied == nil && sync.completion == nil, "file click replaced a marked mention")
      popup.completeMention("Ap")
      expect(tv.hasMarkedText() && tv.selectedRange() == caret, "exact match disturbed marked text")
      tv.unmarkText()
      popup.completeMention("Sources/App.swift")
      expect(applied == "@Sources/App.swift ", "completion still blocked after unmarking")
    } else {
      expect(false, "missing composer editor sync")
    }
    tv.selectAll(nil)
    // Typing reaches the model's drafts, and through `didSet` the draft store.
    tv.insertText("my draft", replacementRange: tv.selectedRange())
    settle()
    expect(r.model.drafts[s.thread.id] == "my draft", "draft not recorded: \(r.model.drafts[s.thread.id] ?? "nil")")
    expect(r.model.draftStore.latest?[s.thread.id] == "my draft", "draft not handed to the draft store")

    // History: own prompts newest first, then the other thread's, then back to the draft.
    var seen: [String] = []
    for _ in 0..<4 { press(up, .command); seen.append(tv.string) }
    expect(
      seen == ["second prompt", "first prompt", "from another thread", "from another thread"],
      "history older: \(seen)")
    // A recalled prompt is not saved over what was typed.
    expect(r.model.drafts[s.thread.id] == "my draft", "recall replaced the saved draft: \(r.model.drafts[s.thread.id] ?? "nil")")
    seen = []
    for _ in 0..<4 { press(down, .command); seen.append(tv.string) }
    expect(seen == ["first prompt", "second prompt", "my draft", "my draft"], "history newer: \(seen)")

    // ⇧Tab walks every mode but the full-access one, and wraps.
    let start = s.currentMode
    var modes: [String] = []
    for _ in 0..<s.modes.count { press(tab, .shift); modes.append(s.currentMode ?? "nil") }
    let safe = ModeCycle.cycle(s.modes).map(\.id)
    expect(Set(modes) == Set(safe), "⇧Tab visited \(modes), expected \(safe)")
    expect(ThreadSession.fullAccessModeID(in: s.modes).map { !modes.contains($0) } ?? false, "⇧Tab reached full access")
    expect(modes.count > 1 && modes[safe.count - 1] == start, "⇧Tab did not wrap to \(start ?? "nil"): \(modes)")
    // Plain Tab still leaves the mode alone.
    let before = s.currentMode
    press(tab, [])
    expect(s.currentMode == before, "Tab changed the mode")
    expect(tv.string == "my draft", "keys changed the draft: \(tv.string)")

    // Inserts go through the draft: the mounted composer shows them, and a thread with no
    // composer on screen keeps every one.
    r.model.insertIntoComposer("@Sources/App.swift ", thread: s.thread.id)
    settle()
    expect(tv.string == "my draft @Sources/App.swift ", "mention insert: \(tv.string)")
    r.model.insertIntoComposer("\n\n```\nerror\n```\n", thread: s.thread.id)
    settle()
    expect(tv.string == "my draft @Sources/App.swift\n\n```\nerror\n```\n", "block insert: \(tv.string)")
    expect(r.model.drafts[s.thread.id] == tv.string, "insert not saved as the draft")
    r.model.insertIntoComposer("@a.swift ", thread: other.id)
    r.model.insertIntoComposer("@b.swift ", thread: other.id)
    expect(r.model.drafts[other.id] == "@a.swift @b.swift ", "inserts for an unmounted composer: \(r.model.drafts[other.id] ?? "nil")")
    r.model.drafts[other.id] = nil

    // Keystrokes and returned prompts that land before the view catches up (no settle in
    // between) keep each other: the model's draft is what both write to.
    let typed = tv.string
    tv.insertText("!", replacementRange: tv.selectedRange())
    r.model.restoreDraft(s.thread.id, [ReturnedPrompt(text: "came back")])
    tv.insertText("?", replacementRange: tv.selectedRange())
    settle()
    let both = "came back\n\n" + typed + "!?"
    expect(r.model.drafts[s.thread.id] == both, "keystroke and return: \(r.model.drafts[s.thread.id] ?? "nil")")
    expect(tv.string == both, "keystroke and return on screen: \(tv.string)")

    // An IME composition keeps the view from installing a restored draft. Every edit until
    // it does, not only the first, is made to the restored draft.
    let composing = tv.string
    tv.setMarkedText("k", selectedRange: NSRange(location: 1, length: 0), replacementRange: tv.selectedRange())
    r.model.restoreDraft(s.thread.id, [ReturnedPrompt(text: "again")])
    settle()
    expect(tv.hasMarkedText(), "composition ended early")
    tv.insertText("か", replacementRange: NSRange(location: NSNotFound, length: 0))
    tv.insertText("!", replacementRange: tv.selectedRange())
    settle()
    let composed = "again\n\n" + composing + "か!"
    expect(r.model.drafts[s.thread.id] == composed, "edits during a composition: \(r.model.drafts[s.thread.id] ?? "nil")")
    expect(tv.string == composed, "edits during a composition on screen: \(tv.string)")

    // Return pressed before the editor shows prompts that came back sends nothing: the
    // tray already has their files, the editor not yet their text. It shows them instead.
    let rows = s.items.count
    let file = Attachment(kind: .file, path: "/tmp/walrus-composer-check.txt")
    r.model.restoreDraft(s.thread.id, [ReturnedPrompt(text: "with a file", attachments: [file])])
    press(36, [])
    expect(s.items.count == rows && s.queued.isEmpty, "sent before the returned prompt was shown")
    expect(r.model.draftAttachments[s.thread.id] == [file], "tray changed")
    expect(tv.string.hasPrefix("with a file\n\n"), "returned text not shown: \(tv.string)")
    r.model.draftAttachments[s.thread.id] = nil

    // Editing a recalled prompt keeps the draft it replaced, also across leaving the chat.
    let id = s.thread.id
    func replace(_ text: String) {
      tv.selectAll(nil)
      tv.insertText(text, replacementRange: tv.selectedRange())
      settle()
    }
    replace("half a thought")
    press(up, .command)
    let recalled = tv.string
    tv.insertText("!", replacementRange: tv.selectedRange())
    settle()
    expect(tv.string == recalled + "!" && r.model.drafts[id] == recalled + "!", "edited recall: \(tv.string)")
    press(down, .command)
    expect(tv.string == "half a thought" && r.model.drafts[id] == "half a thought", "edit cost the draft: \(tv.string)")
    press(up, .command)
    tv.insertText("?", replacementRange: tv.selectedRange())
    settle()
    window.discard()
    settle()
    let (again, reopened) = mount(s, in: r.model, size: CGSize(width: 700, height: 160))
    defer { again.discard() }
    guard let back = reopened else { return Snapshots.record("composer keys: no editor on return") }
    func pressBack(_ code: UInt16, _ flags: NSEvent.ModifierFlags) {
      if let e = Snapshots.keyDown(code: code, flags, in: again) { back.keyDown(with: e) }
      settle()
    }
    expect(back.string == recalled + "?", "the edited prompt after leaving: \(back.string)")
    pressBack(down, .command)
    expect(back.string == "half a thought", "the draft after leaving: \(back.string)")
    // Clearing a recalled prompt doesn't clear the saved draft.
    pressBack(up, .command)
    back.selectAll(nil)
    back.insertText("", replacementRange: back.selectedRange())
    settle()
    expect(back.string.isEmpty && r.model.drafts[id] == "half a thought", "clearing a recalled prompt cost the draft")
    pressBack(down, .command)
    // Edited in one message box of the thread, sent from another.
    let (sheet, second) = mount(s, in: r.model, size: CGSize(width: 700, height: 160))
    if let second {
      pressBack(up, .command)
      back.insertText("~", replacementRange: back.selectedRange())
      settle()
      expect(second.string == back.string && back.string.hasSuffix("~"), "the peer didn't take the edit: \(second.string)")
      if let e = Snapshots.keyDown(code: 36, in: sheet) { second.keyDown(with: e) }
      settle()
      expect(back.string == "half a thought" && second.string == "half a thought",
        "a send from the other composer cost the draft: \(back.string) / \(second.string)")
    } else { expect(false, "no second editor") }
    sheet.discard()
    settle()
    // Sending a recalled prompt as it is brings the draft back.
    pressBack(up, .command)
    let sent = back.string, count = s.items.filter { $0.kind == .user }.count
    pressBack(36, [])
    expect(s.items.filter { $0.kind == .user }.count == count + 1 && s.items.last { $0.kind == .user }?.text == sent,
      "the recalled prompt wasn't sent")
    expect(back.string == "half a thought" && r.model.drafts[id] == "half a thought",
      "sending a recalled prompt cost the draft: \(back.string)")

    // The slash menu reaches every command, and puts the one typed in full first.
    s.commands = (1...12).map { SessionChoice(id: "c\($0)", name: "command-\($0)", detail: "Does thing \($0)") }
      + [SessionChoice(id: "cr", name: "code-review"), SessionChoice(id: "r", name: "review")]
    back.selectAll(nil)
    back.insertText("/", replacementRange: back.selectedRange())
    settle()
    for _ in 0..<10 { pressBack(down, []) }
    pressBack(tab, [])
    expect(back.string == "/command-11 ", "the eleventh command: \(back.string)")
    back.selectAll(nil)
    back.insertText("/review", replacementRange: back.selectedRange())
    settle()
    pressBack(36, [])
    expect(back.string == "/review ", "the exact command: \(back.string)")
    s.commands = commands
    s.terminateNow()

    peerChecks(r, expect: expect)

    failures.report("composer keys", failed: "composer keys: FAILED: ")
  }

  /// A composer for `session` in a hidden window, and its editor once SwiftUI has mounted it.
  private static func mount(
    _ session: ThreadSession, in model: AppModel, size: CGSize
  ) -> (NSWindow, ComposerNSTextView?) {
    let (window, host) = Snapshots.mount(ComposerView(session: session), model, size: size)
    Snapshots.spin(0.15)
    return (window, host.firstDescendant(of: ComposerNSTextView.self))
  }

  /// Hold the availability answer until the edit, Stop or navigation has happened.
  /// A late successful answer exercises the send even when the probe ignored cancellation.
  private static func peerChecks(_ r: Snapshots.Renderer, expect: (Bool, String) -> Void) {
    // Outside the snapshot folder, which holds only PNGs, and removed when the check ends.
    let scratch = Snapshots.tempDirectory("composer-check")
    let model = Snapshots.scratchModel(in: scratch)
    let project = Project(name: "Composer checks", path: r.dir.path)
    let thread = ThreadInfo(projectID: project.id, agent: "check", title: "peers", cwd: project.path)
    let other = ThreadInfo(projectID: project.id, agent: "check", title: "other", cwd: project.path)
    model.stage([project], [thread, other])
    let c = model.session(for: thread, cachedItems: [])
    c.updateSpec(AgentSpec(id: "check", name: "Check", command: ["/usr/bin/false"]))
    c.onError = nil
    c.onPromptsReturned = nil
    let otherSession = model.session(for: other, cachedItems: [])
    model.drafts[other.id] = "other draft"
    let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("walrus-peer-check-\(UUID().uuidString).txt")
    try? Data("x".utf8).write(to: file)
    let attachment = Attachment(kind: .file, path: file.path)
    model.setComposerAttachments([attachment], for: other.id)
    defer {
      // In order: stop the sessions (which may queue saves), let those settle, drain the
      // store's writer, and only then delete its folder. Removing it earlier lets a late
      // `saveTranscript` recreate `threads/` behind the check.
      c.terminateNow()
      otherSession.terminateNow()
      Snapshots.spin(0.2)
      model.store.flush()
      try? FileManager.default.removeItem(at: scratch)
      try? FileManager.default.removeItem(at: file)
    }
    func wait(_ seconds: TimeInterval = 0.15) { Snapshots.spin(seconds) }
    func until(_ message: String, _ ready: () -> Bool) {
      expect(Snapshots.wait(upTo: 3, step: 0.01, until: ready), message)
    }
    var probes: [CheckedContinuation<[Bool]?, Never>] = []
    model.probeComposerFiles = { _ in await withCheckedContinuation { probes.append($0) } }
    func mount(_ session: ThreadSession, in owner: AppModel? = nil) -> (NSWindow, ComposerNSTextView?) {
      Self.mount(session, in: owner ?? model, size: CGSize(width: 600, height: 120))
    }
    func unmount(_ w: NSWindow) {
      w.discard()
      wait()
    }
    func returnNow(_ tv: ComposerNSTextView, _ w: NSWindow) {
      if let e = Snapshots.keyDown("\r", code: 36, in: w) { tv.keyDown(with: e) }
    }
    func start(_ tv: ComposerNSTextView, _ w: NSWindow) -> Task<Void, Never>? {
      let before = probes.count
      returnNow(tv, w)
      until("Return did not reach the file check") { probes.count > before }
      return c.composerFileCheck
    }
    func finish(_ task: Task<Void, Never>?, found: [Bool]? = [true]) {
      guard let task, !probes.isEmpty else { return expect(false, "no file check to finish") }
      probes.removeFirst().resume(returning: found)
      var done = false
      Task { await task.value; done = true }
      until("file check did not finish") { done }
    }
    func sent() -> [String] { c.items.filter { $0.kind == .user }.map(\.text) }

    let (wa, a) = mount(c), (wb, b) = mount(c)
    guard let a, let b else { return expect(false, "peers: no editors") }
    a.insertText("hello", replacementRange: a.selectedRange())
    wait()
    expect(b.string == "hello", "peer did not take the edit: \(b.string)")
    b.insertText(" there", replacementRange: b.selectedRange())
    wait()
    expect(a.string == "hello there" && model.drafts[thread.id] == "hello there",
      "edit in the second composer: \(a.string) / \(model.drafts[thread.id] ?? "nil")")

    model.attach([attachment], to: thread.id)
    wait()
    let checking = start(a, wa)
    expect(model.branchBlocker(project.path, users: [thread])?.contains(thread.title) == true,
      "the branch switch missed a pending attachment check")
    model.switchingCheckout = project.path
    finish(checking)
    model.submitComposerDraft("hello there", in: c)
    expect(sent().isEmpty && c.composerFileCheck == nil && model.drafts[thread.id] == "hello there"
      && model.draftAttachments[thread.id] == [attachment], "a checkout change sent or lost the draft or tray")
    model.switchingCheckout = nil
    let stopped = start(a, wa)
    c.cancel()
    let edited = start(a, wa)
    finish(stopped)
    expect(sent().isEmpty && c.composerFileCheck != nil, "late Stop result sent or cancelled the retry")
    expect(model.drafts[thread.id] == "hello there" && model.draftAttachments[thread.id] == [attachment],
      "Stop cleared the draft")

    unmount(wa)
    b.insertText("!", replacementRange: b.selectedRange())
    finish(edited)
    expect(sent().isEmpty && model.drafts[thread.id] == "hello there!", "late check overwrote a peer edit")

    let changedTray = start(b, wb)
    model.removeAttachments([attachment], from: thread.id)
    model.attach([attachment], to: thread.id)
    finish(changedTray)
    expect(sent().isEmpty && model.draftAttachments[thread.id] == [attachment], "sent after replacing the tray")

    // A returned attachment-only prompt can move the revision without changing either value.
    let restored = start(b, wb)
    model.restoreDraft(thread.id, [ReturnedPrompt(text: "", attachments: [attachment])])
    finish(restored)
    expect(sent().isEmpty && model.drafts[thread.id] == "hello there!" && model.draftAttachments[thread.id] == [attachment],
      "sent a restored draft before the user submitted its new revision")
    wait()

    let failed = start(b, wb)
    unmount(wb)
    finish(failed, found: nil)
    let (wc, editor) = mount(c)
    guard let editor else { return expect(false, "no editor on return") }
    expect(c.missingComposerFiles == 1 && editor.string == "hello there!" && sent().isEmpty,
      "offscreen file check failed without keeping the draft and its notice")

    // Both editors press Return. Switch threads and retire both before releasing the check.
    let (wd, peer) = mount(c)
    guard let peer else { return expect(false, "no peer on return") }
    let good = start(editor, wc)
    returnNow(peer, wd)
    returnNow(editor, wc)
    model.selection = other.id
    unmount(wc)
    unmount(wd)
    let (we, otherEditor) = mount(otherSession)
    expect(probes.count == 1, "duplicate Return started another check")
    finish(good)
    expect(sent() == ["hello there!"] && c.items.first(where: { $0.kind == .user })?.attachments == [attachment],
      "offscreen submit did not send the original text and tray exactly once")
    expect(model.drafts[thread.id] == nil && model.draftAttachments[thread.id] == nil && c.missingComposerFiles == 0,
      "offscreen submit did not clear its own composer")
    expect(model.selection == other.id && otherSession.items.isEmpty && otherEditor?.string == "other draft"
      && model.drafts[other.id] == "other draft" && model.draftAttachments[other.id] == [attachment],
      "offscreen submit changed the new thread")
    unmount(we)

    model.selection = thread.id
    let (wf, back) = mount(c)
    guard let back else { return expect(false, "no editor after switching back") }
    expect(back.string.isEmpty, "sent draft reappeared on return")
    back.insertText("later", replacementRange: back.selectedRange())
    model.attach([attachment], to: thread.id)
    wait()
    let handoff = start(back, wf)
    c.handedOff = true
    c.resumeHere()
    finish(handoff)
    // The first message may still have been on its way to the agent: then leaving takes it back.
    func onlyFirst() -> Bool { sent().allSatisfy { $0 == "hello there!" } }
    expect(onlyFirst() && model.drafts[thread.id] == "later" && model.draftAttachments[thread.id] == [attachment],
      "Terminal UI round trip let the old check send or clear the draft: sent \(sent()), draft \(model.drafts[thread.id] ?? "none"), files \(model.draftAttachments[thread.id]?.count ?? 0)")

    let deleted = start(back, wf)
    unmount(wf)
    model.deleteThread(thread)
    finish(deleted)
    expect(onlyFirst() && model.existingSession(thread.id) == nil && model.drafts[thread.id] == nil,
      "a deleted thread sent or regained a draft: sent \(sent()), session \(model.existingSession(thread.id) != nil), draft \(model.drafts[thread.id] ?? "none")")

    // Opt in with the matching walrus-mcp binary. The host, store and socket are private
    // to this check. A child waiting for its fake adapter to initialize is busy on the host.
    guard let helper = ProcessInfo.processInfo.environment["WALRUS_MCP_BIN"], !helper.isEmpty else { return }
    do {
      let dir = Snapshots.tempDirectory("stop")
      let store = Store(stateURL: dir.appendingPathComponent("state.json"), threadsDir: dir.appendingPathComponent("threads"))
      let client = try SessionHostClient(helper: URL(fileURLWithPath: helper), store: store,
        handoffs: dir.appendingPathComponent("handoffs"), bridgePath: "/tmp/walrus-stop-\(UUID()).sock")
      defer {
        try? client.quit()
        client.sessionForDelivery = nil
      }
      let spec = AgentSpec(id: "check", name: "Check", command: ["/bin/sleep", "60"])
      var config = WalrusConfig()
      config.agents = [spec]
      config.subagentsEnabled = false
      config.browserEnabled = false
      let childInfo = ThreadInfo(projectID: thread.projectID, agent: spec.id, cwd: dir.path,
        parentThreadID: thread.id, subagentDepth: 1)
      let hosted = AppModel(store: store, sessionHost: client)
      hosted.config = config
      hosted.projects = [project]
      hosted.threads = [thread, childInfo]
      hosted.probeComposerFiles = model.probeComposerFiles
      let parent = hosted.session(for: thread, cachedItems: [])
      let child = hosted.session(for: childInfo, cachedItems: [])
      var mirrors = [thread.id: parent, childInfo.id: child]
      client.sessionForDelivery = { mirrors[$0.id] }
      try client.start()
      try client.configure(config, projects: [])
      hosted.switchingCheckout = thread.cwd
      parent.send("keep in composer")
      expect(!parent.hasPendingPrompts && hosted.drafts[thread.id] == "keep in composer",
        "sent to the host during a checkout change")
      hosted.switchingCheckout = nil
      child.send("working")
      expect(hosted.branchBlocker(childInfo.cwd, users: [childInfo])?.contains(childInfo.title) == true,
        "the switch missed a send awaiting the host's reply")
      client.settle()
      let (w, view) = mount(child, in: hosted)
      defer { unmount(w) }
      guard let view, child.isBusy else { return expect(false, "hosted child did not start") }
      view.insertText("follow-up", replacementRange: view.selectedRange())
      hosted.setComposerAttachments([attachment], for: childInfo.id)
      wait()
      returnNow(view, w)
      until("hosted Return did not begin checking the tray") { !probes.isEmpty }
      let pending = child.composerFileCheck
      parent.cancel()
      client.settle()
      client.startDrain()
      client.settle()
      expect(child.stopCount == 1, "hosted parent Stop did not reach the child mirror")
      finish(pending)
      client.settle()
      expect(child.items.filter { $0.kind == .user }.map(\.text) == ["working"], "hosted child sent after Stop")
      expect(hosted.drafts[childInfo.id] == "follow-up" && hosted.draftAttachments[childInfo.id] == [attachment],
        "hosted parent Stop cleared the child's draft or tray")

      // Hold the next Stop's presentation in a second mirror. The host has processed
      // Stop when that mirror sees it, while the mounted composer can still finish its
      // file probe and submit with the previous count.
      let delivered = client.session(childInfo, spec: spec, cached: child.items)
      mirrors[childInfo.id] = delivered
      var returned: [ReturnedPrompt] = []
      let restore = child.onPromptsReturned
      child.onPromptsReturned = { info, prompts in
        returned += prompts
        restore?(info, prompts)
      }
      returnNow(view, w)
      until("late hosted Return did not begin checking the tray") { !probes.isEmpty }
      let late = child.composerFileCheck
      parent.cancel()
      client.settle()
      client.startDrain()
      client.settle()
      guard delivered.stopCount == 2, child.stopCount == 1 else {
        return expect(false, "expected the host to have stopped the child before its mounted mirror saw Stop")
      }
      finish(late)
      Snapshots.wait(upTo: 5, step: 0.02) { !returned.isEmpty }
      expect(returned.count == 1 && returned.first?.id != nil && child.lastError == nil,
        "the host did not return the stale composer's submission once")
      expect(delivered.queued.isEmpty && delivered.items.filter { $0.kind == .user }.map(\.text) == ["working"],
        "the host queued the follow-up after it processed Stop")
      expect(hosted.drafts[childInfo.id] == "follow-up" && hosted.draftAttachments[childInfo.id] == [attachment]
        && !hosted.draftStore.submissions.contains { $0.thread == childInfo.id },
        "the host's refusal did not restore the draft and tray from the outbox")

      // Now let the mounted mirror catch up. A new Return should use the new count.
      mirrors[childInfo.id] = child
      try SessionWire.replay(SessionWire.delivery(delivered, returned: []), to: child)
      wait()
      returnNow(view, w)
      until("fresh hosted Return did not check the tray") { !probes.isEmpty }
      finish(child.composerFileCheck)
      Snapshots.wait(upTo: 5, step: 0.02) { !child.queued.isEmpty }
      expect(child.queued == ["follow-up"], "fresh Return after hosted Stop did not queue the follow-up")
    } catch {
      expect(false, "hosted composer check: \(error)")
    }
  }
}
