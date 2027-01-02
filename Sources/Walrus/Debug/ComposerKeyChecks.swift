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

    let prompts = (0..<(PromptRecall.maxPerThread + 2)).map { ChatItem(kind: .user, text: String($0)) }
    let recent = PromptRecall.userPrompts(in: prompts + [ChatItem(kind: .assistant, text: "ignored"), ChatItem(kind: .user, text: "")])
    expect(recent.map(\.text) == prompts.dropFirst(2).map(\.text), "recent prompt order or limit changed")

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

    window.makeFirstResponder(tv)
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
      applied = nil
      tv.insertText("p", replacementRange: tv.selectedRange())
      popup.completeMention("Sources/App.swift")
      expect(applied == nil, "a stale suggestion replaced a more recent edit")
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
      func enter() {
        if let event = Snapshots.keyDown(code: 36, in: sheet) { second.keyDown(with: event) }
      }
      pressBack(up, .command)
      back.insertText("~", replacementRange: back.selectedRange())
      let before = s.items.filter { $0.kind == .user }.count
      enter()
      expect(s.items.filter { $0.kind == .user }.count == before, "a peer sent another editor's unseen change")
      settle()
      expect(second.string == back.string && back.string.hasSuffix("~"), "the peer didn't take the edit: \(second.string)")
      // An edit made here needs no round trip through SwiftUI. The restored draft does.
      second.insertText("!", replacementRange: second.selectedRange())
      let sent = second.string
      enter()
      enter()
      settle()
      let users = s.items.filter { $0.kind == .user }
      expect(users.count == before + 1 && users.last?.text == sent, "the peer lost Return or sent the restored draft")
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

    burstChecks(r, expect: expect)
    sheetFocusChecks(expect: expect)
    paneSwitchChecks(r, expect: expect)
    outboxRecoveryChecks(r, expect: expect)
    peerChecks(r, expect: expect)

    failures.report("composer keys", failed: "composer keys: FAILED: ")
  }

  /// A single transcript read must still recover interleaved sends in their original order.
  private static func outboxRecoveryChecks(_ r: Snapshots.Renderer, expect: (Bool, String) -> Void) {
    let model = Snapshots.scratchModel("outbox-recovery")
    let project = Project(name: "Outbox", path: r.dir.path)
    let a = ThreadInfo(projectID: project.id, agent: "check", cwd: project.path)
    let b = ThreadInfo(projectID: project.id, agent: "check", cwd: project.path)
    model.stage([project], [a, b], select: false)
    model.drafts[a.id] = "draft"
    model.store.saveTranscript(a.id, [ChatItem(id: "arrived", kind: .user, text: "arrived")])
    model.store.flush()
    let sends = [(a.id, "arrived"), (b.id, "one"), (a.id, "two"), (UUID(), "missing"), (b.id, "three"), (a.id, "four")]
    for (thread, id) in sends {
      let entry = DraftStore.Submission(id: id, thread: thread, text: id, attachments: [])
      expect(model.draftStore.addSubmission(entry, preserving: model.drafts), "failed to seed the outbox")
    }
    model.resolveSubmissions()
    model.resolveSubmissions()
    expect(model.drafts[a.id] == "two\n\nfour\n\ndraft" && model.drafts[b.id] == "one\n\nthree"
      && model.draftStore.submissions.map(\.id) == ["missing"], "outbox recovery lost, reordered or repeated sends")
  }

  /// A composer for `session` in a hidden window, and its editor once SwiftUI has mounted it.
  private static func mount(
    _ session: ThreadSession, in model: AppModel, size: CGSize
  ) -> (NSWindow, ComposerNSTextView?) {
    let (window, host) = Snapshots.mount(ComposerView(session: session), model, size: size)
    Snapshots.spin(0.15)
    return (window, host.firstDescendant(of: ComposerNSTextView.self))
  }

  /// A new chat can mount before the sheet that created it finishes closing.
  private static func sheetFocusChecks(expect: (Bool, String) -> Void) {
    let root = Snapshots.tempDirectory("composer-sheet")
    let model = Snapshots.scratchModel(in: root)
    let project = Project(name: "Sheet", path: root.path)
    let chat = ThreadInfo(projectID: project.id, agent: "check", cwd: root.path)
    model.stage([project], [chat])
    let session = model.session(for: chat, cachedItems: [])
    let content = NSView()
    let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
    content.addSubview(field)
    let window = Snapshots.hiddenWindow(content, size: CGSize(width: 640, height: 220))
    window.makeFirstResponder(field)
    let sheet = Snapshots.beginCheckSheet(in: window)
    defer {
      if window.attachedSheet === sheet { window.endSheet(sheet) }
      window.discard()
      session.terminateNow()
    }
    let host = NSHostingView(rootView: ComposerView(session: session).environment(model))
    host.frame = CGRect(x: 0, y: 25, width: 640, height: 195)
    content.addSubview(host)
    host.layoutSubtreeIfNeeded()
    Snapshots.spin(0.25)
    guard let editor = host.firstDescendant(of: ComposerNSTextView.self)
    else { return expect(false, "no composer under the closing sheet") }
    expect(!editor.canReceiveInput && window.firstResponder !== editor, "the composer took input under a sheet")
    window.endSheet(sheet)
    expect(Snapshots.wait(upTo: 2, step: 0.02) { window.firstResponder === editor && editor.canReceiveInput },
      "a new composer missed focus after its sheet closed")
    window.press("x", code: 7)
    expect(model.drafts[chat.id] == "x", "the first key after sheet dismissal missed the new draft")

    window.makeFirstResponder(nil)
    Snapshots.spin(0.1)
    let next = Snapshots.beginCheckSheet(in: window)
    model.focusComposer(chat.id)
    Snapshots.spin(0.15)
    window.endSheet(next)
    window.makeFirstResponder(field)
    Snapshots.spin(0.4)
    expect(window.firstResponder === field, "a sheet's delayed focus stole a later click")
  }

  /// Key events can be waiting back-to-back when a busy window returns to the event loop.
  /// Don't give SwiftUI a layout pass between the command and the next character.
  private static func burstChecks(_ r: Snapshots.Renderer, expect: (Bool, String) -> Void) {
    let root = Snapshots.tempDirectory("composer-burst")
    let model = Snapshots.scratchModel(in: root)
    let project = Project(name: "Burst", path: root.path)
    let chat = ThreadInfo(projectID: project.id, agent: "check", title: "Burst", cwd: root.path)
    model.stage([project], [chat])
    let s = model.session(for: chat, cachedItems: [ChatItem(kind: .user, text: "remember")])
    s.updateSpec(AgentSpec(id: "check", name: "Check", command: ["/usr/bin/false"]))
    s.onError = nil
    s.onPromptsReturned = nil
    s.commands = [SessionChoice(id: "d", name: "redo"), SessionChoice(id: "r", name: "review")]
    let (window, editor) = mount(s, in: model, size: CGSize(width: 640, height: 260))
    defer {
      window.discard()
      s.terminateNow()
      Snapshots.spin(0.1)
      model.store.flush()
    }
    guard let editor else { return expect(false, "no editor for fast keys") }
    func settle() { Snapshots.spin(0.15) }
    func type(_ value: String) { editor.insertText(value, replacementRange: editor.selectedRange()) }
    func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
      if let event = Snapshots.keyDown(code: code, flags, in: window) { editor.keyDown(with: event) }
    }
    func checkDraft(_ wanted: String, _ label: String) {
      settle()
      expect(editor.string == wanted && model.drafts[chat.id] == wanted,
        "\(label): editor \(editor.string), draft \(model.drafts[chat.id] ?? "nil")")
    }
    window.makeFirstResponder(editor)
    let file = Attachment(kind: .file, path: root.appendingPathComponent("keep.txt").path)
    model.setComposerAttachments([file], for: chat.id)
    key(51)
    expect(model.draftAttachments[chat.id] == [file], "Delete discarded a file before the tray appeared")
    settle()
    if let held = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
      windowNumber: window.windowNumber, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}",
      isARepeat: true, keyCode: 51)
    {
      editor.keyDown(with: held)
      expect(model.draftAttachments[chat.id] == [file], "holding Delete discarded a file")
    }
    key(51)
    expect(model.draftAttachments[chat.id]?.isEmpty != false, "a fresh Delete didn't remove the last file")
    settle()

    // Returning an attachment-only prompt changes the revision even though the text stays empty.
    model.restoreDraft(chat.id, [ReturnedPrompt(text: "", attachments: [file])])
    key(51)
    expect(model.draftAttachments[chat.id] == [file], "Delete discarded a newly returned file")
    settle()
    let second = Attachment(kind: .file, path: root.appendingPathComponent("second.txt").path)
    model.restoreDraft(chat.id, [ReturnedPrompt(text: "", attachments: [second])])
    key(51)
    expect(model.draftAttachments[chat.id] == [second, file], "Delete acted while the restored tray was changing")
    settle()
    key(51)
    expect(model.draftAttachments[chat.id] == [second], "a fresh Delete didn't remove the visible last file")
    key(51)
    expect(model.draftAttachments[chat.id] == nil, "separate Delete presses didn't remove both visible files")
    type("/r")
    settle()
    key(125)
    type("e")
    key(48)
    expect(editor.string == "/redo ", "Tab reused the selected row of an earlier query")
    editor.selectAll(nil)
    type("/rev")
    settle()
    s.modes = [SessionChoice(id: "default", name: "Ask"), SessionChoice(id: "plan", name: "Plan")]
    s.currentMode = "default"
    s.contextSize = 100
    s.contextUsed = 77
    key(48, .shift)
    key(48)
    type("it")
    checkDraft("/review it", "typing right after completion")
    key(126, .command)
    type("!")
    checkDraft("remember!", "typing right after recall")
    key(125, .command)
    checkDraft("/review it", "recall kept the original draft")
    _ = try? window.contentView?.writePNG(to: r.dir.appendingPathComponent("composer-controls-updated.png"))
    key(36)
    type("Next")
    expect(editor.string == "Next" && model.drafts[chat.id] == "Next", "typing right after send")
    key(36)
    expect(s.items.filter { $0.kind == .user }.suffix(2).map(\.text) == ["/review it", "Next"],
      "a second message typed and sent before redraw lost Return or changed the first message")
    type("Another draft")
    checkDraft("Another draft", "typing right after two sends")

    editor.selectAll(nil)
    type("A")
    settle()
    editor.setMarkedText("A", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 1))
    model.restoreDraft(chat.id, [ReturnedPrompt(text: "returned")])
    settle()
    expect(editor.hasMarkedText(), "a restored draft cancelled composition")
    editor.unmarkText()
    checkDraft("returned\n\nA", "ending composition without another edit")

    // Same displayed character, different UTF-16 offsets for the next selection.
    editor.selectAll(nil)
    type("café")
    settle()
    editor.selectAll(nil)
    let decomposed = "cafe\u{301}"
    type(decomposed)
    settle()
    expect(model.drafts[chat.id]?.utf8.elementsEqual(decomposed.utf8) == true
      && editor.selectedRange().location == decomposed.utf16.count, "a Unicode edit was normalized or lost")
    expect(!editor.isAutomaticTextCompletionEnabled && !editor.isAutomaticSpellingCorrectionEnabled
      && editor.inlinePredictionType == .no,
      "system text suggestions compete with composer keys")
    if #available(macOS 15, *) {
      expect(editor.mathExpressionCompletionType == .no, "math completion competes with composer keys")
    }

    let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
    window.contentView?.addSubview(field)
    window.makeFirstResponder(nil)
    settle()
    editor.coordinator?.parent.focused = true
    editor.coordinator?.requestFocus(editor)
    window.makeFirstResponder(field)
    s.contextUsed = 100
    settle()
    expect(window.firstResponder === field, "a deferred composer request stole focus from a later click")
    model.focusComposer(chat.id)
    settle()
    expect(window.firstResponder === editor, "a fresh request didn't refocus the composer")

    // Resignation is reported on the next turn. Force the redraw that can land first when
    // another session streams, then do the same with an explicit request for this chat.
    func redraw() {
      window.contentView?.needsLayout = true
      window.contentView?.layoutSubtreeIfNeeded()
    }
    for round in 0..<3 {
      window.makeFirstResponder(field)
      s.commands = [SessionChoice(id: "r", name: "review-\(round)")]
      redraw()
      settle()
      expect(window.firstResponder === field, "a redraw undid a newer click")
      window.makeFirstResponder(editor)
      settle()
      window.makeFirstResponder(field)
      model.focusPane(chat.id)
      redraw()
      settle()
      expect(window.firstResponder === editor, "a queued resignation cancelled a newer pane request")
    }
    window.makeFirstResponder(nil)
    settle()
    model.focusPane(chat.id)
    redraw()
    window.makeFirstResponder(field)
    settle()
    expect(window.firstResponder === field, "an explicit focus request stole a later click")
    window.makeFirstResponder(editor)
    settle()
    model.showPalette = true
    key(36)
    model.showPalette = false
    expect(model.drafts[chat.id] == decomposed, "Return escaped the palette before it landed in the search field")
    editor.coordinator?.parent.sync?.submit?()
    expect(editor.string.isEmpty && s.items.last { $0.kind == .user }?.text == decomposed,
      "the Send button used an older draft")

    let newChat = NewChatView(project: project, previewOffers: [], previewIsRepository: false)
    let (newWindow, host) = Snapshots.mount(newChat, model, size: CGSize(width: 700, height: 540))
    defer { newWindow.discard() }
    settle()
    guard let first = host.firstDescendant(of: ComposerNSTextView.self) else { return expect(false, "no new chat editor") }
    first.insertText("keep me", replacementRange: first.selectedRange())
    expect(model.newChatDrafts[project.id] == "keep me", "a new chat still waits for a layout pass to save its edit")
  }

  /// The shortcut has selected the other chat, but the responder change is still queued.
  private static func paneSwitchChecks(_ r: Snapshots.Renderer, expect: (Bool, String) -> Void) {
    let root = Snapshots.tempDirectory("composer-panes")
    let model = Snapshots.scratchModel(in: root)
    let p = Project(name: "Panes", path: root.path)
    let one = ThreadInfo(projectID: p.id, agent: "check", title: "Left", cwd: root.path)
    let two = ThreadInfo(projectID: p.id, agent: "check", title: "Right", cwd: root.path)
    model.stage([p], [one, two])
    let left = model.session(for: one, cachedItems: []), right = model.session(for: two, cachedItems: [])
    for s in [left, right] { s.updateSpec(AgentSpec(id: "check", name: "Check", command: ["/usr/bin/false"])) }
    model.drafts[one.id] = "left draft"
    guard model.placeThread(two.id, beside: one.id, edge: .trailing) else { return expect(false, "composer split") }
    model.focusPane(one.id)
    let views = HStack { ComposerView(session: left); ComposerView(session: right) }
    let (window, _) = Snapshots.mount(views, model, size: CGSize(width: 1100, height: 260))
    defer { window.discard(); left.terminateNow(); right.terminateNow() }
    Snapshots.spin(0.3)
    guard let a = model.composerPeers.editor(for: one.id, in: window),
      let b = model.composerPeers.editor(for: two.id, in: window), window.makeFirstResponder(a)
    else { return expect(false, "missing a split composer") }
    model.focusPane(two.id)
    expect(!a.canReceiveInput && b.canReceiveInput && model.composerFocus?.thread == two.id,
      "pane navigation left the wrong editor enabled")
    for code: UInt16 in [36, 53, 126] {
      if let event = Snapshots.keyDown(code: code, in: window) { a.keyDown(with: event) }
    }
    if let event = Snapshots.keyDown("≈", code: 7, .option, in: window) { a.keyDown(with: event) }
    expect(window.firstResponder === a && left.items.isEmpty && right.items.isEmpty,
      "a command key escaped during pane navigation")
    if let event = Snapshots.keyDown("X", code: 7, .shift, in: window) { a.keyDown(with: event) }
    Snapshots.spin(0.2)
    expect(window.firstResponder === b && model.selection == two.id && model.drafts[two.id] == "X"
      && model.drafts[one.id] == "left draft" && a.string == "left draft" && b.string == "X",
      "first character after switching panes went to the wrong chat (left \(a.string), right \(b.string))")
    if let event = Snapshots.keyDown(code: 36, .shift, in: window) { b.keyDown(with: event) }
    if let event = Snapshots.keyDown("≈", code: 7, .option, in: window) { b.keyDown(with: event) }
    expect(b.string == "X\n≈" && right.items.isEmpty, "modified typing after switching panes: \(b.string)")

    // Both drafts start a command. Only the focused one should present the command list.
    left.commands = [SessionChoice(id: "r", name: "review")]
    right.commands = left.commands
    func command(_ view: ComposerNSTextView) {
      view.selectAll(nil)
      view.insertText("/rev", replacementRange: view.selectedRange())
    }
    command(b)
    Snapshots.spin(0.15)
    let pending = b.coordinator?.parent.sync?.suggestions
    pending?.pending = (.enter, b.string, b.selectedRange().location, root.path)
    model.activatePane(one.id)
    window.makeFirstResponder(a)
    expect(pending?.pending == nil, "a delayed completion outlived the original responder")
    command(a)
    if let event = Snapshots.keyDown(code: 48, in: window) { a.keyDown(with: event) }
    expect(a.string == "/review " && b.string == "/rev", "Tab before focus propagated missed the active command")
    command(a)
    Snapshots.spin(0.2)
    _ = try? window.contentView?.writePNG(to: r.dir.appendingPathComponent("composer-split-commands.png"))
    expect(a.coordinator?.parent.focused == true && b.coordinator?.parent.focused == false,
      "more than one composer remained focused")

    // Clicking a non-editable pane can change selection without moving first responder.
    model.activatePane(two.id)
    Snapshots.spin(0.15)
    expect(window.firstResponder === a && a.coordinator?.parent.focused == false,
      "the inactive composer kept its command list")
    model.activatePane(one.id)
    Snapshots.spin(0.15)
    expect(window.firstResponder === a && a.coordinator?.parent.focused == true,
      "a reselected composer didn't resume suggestions")

    a.setMarkedText("中", selectedRange: NSRange(location: 1, length: 0), replacementRange: a.selectedRange())
    model.focusPane(two.id)
    if let event = Snapshots.keyDown("x", code: 7, in: window) { a.keyDown(with: event) }
    expect(window.firstResponder === a && a.hasMarkedText() && b.string == "/rev",
      "an active input method leaked a key across panes")
    a.unmarkText()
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
    expect(model.hostUpdateBusyCount == 1, "a host update could cancel the pending Return")
    expect(model.branchBlocker(project.path, users: [thread])?.contains(thread.title) == true,
      "the branch switch missed a pending attachment check")
    model.switchingCheckout = project.path
    finish(checking)
    expect(model.hostUpdateBusyCount == 0, "a completed file check blocked the host update")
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
    // to this check. Stop shuts down a hung startup, so hold open an actual turn instead.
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
      let spec = try ApprovalKeyChecks.fixture(in: dir)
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
      let working = "working 0"
      child.send(working)
      expect(hosted.branchBlocker(childInfo.cwd, users: [childInfo])?.contains(childInfo.title) == true,
        "the switch missed a send awaiting the host's reply")
      client.settle()
      guard Snapshots.wait(upTo: 10, step: 0.02, until: { child.status == .working && child.isConnected })
      else { return expect(false, "hosted child never started its turn: \(child.status)") }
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
      expect(child.items.filter { $0.kind == .user }.map(\.text) == [working], "hosted child sent after Stop")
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
        return expect(false, "expected the host to have stopped the child before its mounted mirror saw Stop (host \(delivered.stopCount), mounted \(child.stopCount))")
      }
      finish(late)
      Snapshots.wait(upTo: 5, step: 0.02) { !returned.isEmpty }
      expect(returned.count == 1 && returned.first?.id != nil && child.lastError == nil,
        "the host did not return the stale composer's submission once")
      expect(delivered.queued.isEmpty && delivered.items.filter { $0.kind == .user }.map(\.text) == [working],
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

      // An island reply shares the host's outbox with the open chat, but not its draft.
      hosted.insertIntoComposer("typing in chat", thread: childInfo.id, focus: false)
      hosted.setComposerAttachments([attachment], for: childInfo.id)
      let island = ActivityIslandController(model: hosted, screen: { nil })
      defer { island.stop() }
      island.compose(childInfo.id)
      let reply = "island reply 0"
      island.drafts[childInfo.id] = reply
      island.send()
      guard let saved = hosted.draftStore.submissions.first(where: { $0.thread == childInfo.id && $0.text == reply })
      else { return expect(false, "hosted island reply bypassed the outbox") }
      expect(island.drafts[childInfo.id] == nil && saved.attachments.isEmpty
        && hosted.draftStore.latest?[childInfo.id] == "typing in chat"
        && hosted.draftStore.loadAttachments(keeping: nil)[childInfo.id] == [attachment],
        "island reply took or cleared the chat draft or tray")
      client.settle()
      expect(child.items.contains { $0.id == saved.id && $0.text == reply && $0.attachments == nil }
        && !hosted.draftStore.submissions.contains { $0.id == saved.id }
        && hosted.drafts[childInfo.id] == "typing in chat" && hosted.draftAttachments[childInfo.id] == [attachment],
        "the host did not accept the island reply separately from the chat draft")

      let first = hosted.startThread(in: project, agent: spec.id, cwd: dir.path, firstMessage: "first 0", select: false)
      mirrors[first.id] = hosted.existingSession(first.id)
      guard let initial = hosted.draftStore.submissions.first(where: { $0.thread == first.id })
      else { return expect(false, "a text-only first message bypassed the outbox") }
      client.settle()
      expect(mirrors[first.id]?.items.contains { $0.id == initial.id && $0.text == "first 0" } == true
        && hosted.drafts[first.id] == nil && hosted.draftStore.submissions.isEmpty,
        "the host did not accept a text-only first message")

      // Fill the isolated in-memory outbox. Even a recalled prompt that has been edited
      // must stay in the field, with the original draft still set aside, until a retry.
      let full = (0..<DraftStore.maxOutbox).map { "pending-\($0)" }
      for id in full {
        let entry = DraftStore.Submission(id: id, thread: first.id, text: id, attachments: [])
        guard hosted.draftStore.addSubmission(entry, preserving: hosted.drafts)
        else { return expect(false, "could not fill the isolated outbox") }
      }
      wait()
      if let event = Snapshots.keyDown(code: 126, .command, in: w) { view.keyDown(with: event) }
      let edited = "edited recall 0"
      view.selectAll(nil)
      view.insertText(edited, replacementRange: view.selectedRange())
      wait()
      let history = hosted.promptRecall.histories[childInfo.id]
      let queued = child.queued
      returnNow(view, w)
      until("outbox refusal did not check the tray") { !probes.isEmpty }
      finish(child.composerFileCheck)
      expect(child.submissionNotice == AppModel.submissionSaveFailure && view.string == edited
        && hosted.drafts[childInfo.id] == edited && hosted.draftAttachments[childInfo.id] == [attachment]
        && history?.aside == "typing in chat" && hosted.promptRecall.histories[childInfo.id] == history,
        "a full outbox cleared the editor, tray or recall state")

      island.compose(childInfo.id)
      let retry = "island retry 0"
      island.drafts[childInfo.id] = retry
      island.send()
      let refused = hosted.startThread(in: project, agent: spec.id, cwd: dir.path, firstMessage: "blocked 0", select: false)
      mirrors[refused.id] = hosted.existingSession(refused.id)
      client.settle()
      expect(island.replyTo == childInfo.id && island.drafts[childInfo.id] == retry
        && island.unsavedReplies.contains(childInfo.id) && child.queued == queued
        && !child.items.contains { $0.text == retry || $0.text == edited },
        "a full outbox sent a message anyway or lost the island reply")
      expect(hosted.drafts[refused.id] == "blocked 0" && mirrors[refused.id]?.items.isEmpty == true
        && mirrors[refused.id]?.submissionNotice == AppModel.submissionSaveFailure,
        "a full outbox sent or lost the first message")

      hosted.draftStore.confirmSubmissions(full)
      returnNow(view, w)
      until("a retry did not check the tray") { !probes.isEmpty }
      finish(child.composerFileCheck)
      client.settle()
      expect(child.submissionNotice == nil && child.queued == queued + [edited]
        && hosted.drafts[childInfo.id] == "typing in chat" && hosted.draftAttachments[childInfo.id] == nil,
        "a successful retry did not restore the draft set aside")
      island.send()
      client.settle()
      expect(island.replyTo == nil && island.drafts[childInfo.id] == nil && island.unsavedReplies.isEmpty
        && child.items.filter { $0.text == retry }.count == 1,
        "the island did not send its retained reply exactly once on retry")
    } catch {
      expect(false, "hosted composer check: \(error)")
    }
  }
}
