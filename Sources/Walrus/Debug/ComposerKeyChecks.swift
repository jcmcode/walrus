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
    var failures: [String] = []
    func expect(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }
    func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }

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

    let size = CGSize(width: 700, height: 160)
    let host = NSHostingView(
      rootView: ComposerView(session: s).environment(r.model).frame(width: size.width, height: size.height))
    host.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.isReleasedWhenClosed = false
    defer {
      window.contentView = nil
      window.close()
    }
    window.contentView = host
    window.orderBack(nil)
    host.layoutSubtreeIfNeeded()
    settle()

    func find(_ view: NSView) -> ComposerNSTextView? {
      if let tv = view as? ComposerNSTextView { return tv }
      for sub in view.subviews { if let tv = find(sub) { return tv } }
      return nil
    }
    guard let tv = find(host) else {
      print("composer keys: FAILED: no editor in the composer")
      return
    }
    /// The characters a real press of each key carries. An event with none matches every menu
    /// item that has no shortcut: a plain Tab the composer passed on chose "About Walrus" and
    /// put the About panel in the middle of the user's screen until the run ended.
    let characters: [UInt16: String] = [
      36: "\r", 48: "\t",
      125: String(UnicodeScalar(NSDownArrowFunctionKey)!), 126: String(UnicodeScalar(NSUpArrowFunctionKey)!),
    ]
    func press(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags) {
      guard let chars = characters[keyCode] else {
        failures.append("no characters known for key \(keyCode)")
        return
      }
      guard let e = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
        isARepeat: false, keyCode: keyCode)
      else { return }
      tv.keyDown(with: e)
      settle()
    }
    let up: UInt16 = 126, down: UInt16 = 125, tab: UInt16 = 48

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

    peerChecks(r, expect: expect)

    print(failures.isEmpty ? "composer keys: ok" : failures.map { "composer keys: FAILED: \($0)" }.joined(separator: "\n"))
  }

  /// Hold the availability answer until the edit, Stop or navigation has happened.
  /// A late successful answer exercises the send even when the probe ignored cancellation.
  private static func peerChecks(_ r: Snapshots.Renderer, expect: (Bool, String) -> Void) {
    let model = Snapshots.scratchModel(in: r.dir, prefix: "composer-check-")
    let project = Project(name: "Composer checks", path: r.dir.path)
    let thread = ThreadInfo(projectID: project.id, agent: "check", title: "peers", cwd: project.path)
    let other = ThreadInfo(projectID: project.id, agent: "check", title: "other", cwd: project.path)
    model.projects = [project]
    model.threads = [thread, other]
    model.selection = thread.id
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
      c.terminateNow()
      try? FileManager.default.removeItem(at: file)
    }
    func wait(_ seconds: TimeInterval = 0.15) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    func until(_ message: String, _ ready: () -> Bool) {
      let deadline = Date().addingTimeInterval(3)
      while !ready(), Date() < deadline { wait(0.01) }
      expect(ready(), message)
    }
    var probes: [CheckedContinuation<[Bool]?, Never>] = []
    model.probeComposerFiles = { _ in await withCheckedContinuation { probes.append($0) } }
    func mount(_ session: ThreadSession, in owner: AppModel? = nil) -> (NSWindow, ComposerNSTextView?) {
      let size = CGSize(width: 600, height: 120)
      let composer = ComposerView(session: session)
      let host = NSHostingView(rootView: composer.environment(owner ?? model).frame(width: size.width, height: size.height))
      host.frame = NSRect(origin: .zero, size: size)
      let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
        styleMask: [.borderless], backing: .buffered, defer: false)
      window.alphaValue = 0
      window.ignoresMouseEvents = true
      window.isReleasedWhenClosed = false
      window.contentView = host
      window.orderBack(nil)
      host.layoutSubtreeIfNeeded()
      wait()
      func find(_ view: NSView) -> ComposerNSTextView? {
        if let tv = view as? ComposerNSTextView { return tv }
        for sub in view.subviews { if let tv = find(sub) { return tv } }
        return nil
      }
      return (window, find(host))
    }
    func unmount(_ w: NSWindow) {
      w.contentView = nil
      w.close()
      wait()
    }
    func returnNow(_ tv: ComposerNSTextView, _ w: NSWindow) {
      guard let e = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: w.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
        isARepeat: false, keyCode: 36)
      else { return }
      tv.keyDown(with: e)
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
    expect(sent() == ["hello there!"] && model.drafts[thread.id] == "later" && model.draftAttachments[thread.id] == [attachment],
      "Terminal UI round trip let the old check send or clear the draft")

    let deleted = start(back, wf)
    unmount(wf)
    model.deleteThread(thread)
    finish(deleted)
    expect(sent() == ["hello there!"] && model.existingSession(thread.id) == nil && model.drafts[thread.id] == nil,
      "a deleted thread sent or regained a draft")

    // Opt in with the matching walrus-mcp binary. The host, store and socket are private
    // to this check. A child waiting for its fake adapter to initialize is busy on the host.
    guard let helper = ProcessInfo.processInfo.environment["WALRUS_MCP_BIN"], !helper.isEmpty else { return }
    do {
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-stop-\(UUID())")
      defer { try? FileManager.default.removeItem(at: dir) }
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
      child.send("working")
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
      let returnDeadline = Date().addingTimeInterval(5)
      while returned.isEmpty && Date() < returnDeadline { wait(0.02) }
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
      let deadline = Date().addingTimeInterval(5)
      while child.queued.isEmpty && Date() < deadline { wait(0.02) }
      expect(child.queued == ["follow-up"], "fresh Return after hosted Stop did not queue the follow-up")
    } catch {
      expect(false, "hosted composer check: \(error)")
    }
  }
}
