import AppKit
import SwiftUI
import WalrusCore

/// Drives a real composer with key events in an offscreen window (part of
/// `WALRUS_SNAPSHOT_ONLY=Composer`): drafts reach the draft store, ⌘↑ / ⌘↓ walk the
/// history and give the draft back, and ⇧Tab steps the mode without reaching full access.
/// Prints `composer keys: ok` or one line per failure.
@MainActor
enum ComposerKeyChecks {
  static func run(_ r: Snapshots.Renderer, session s: ThreadSession) {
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

    print(failures.isEmpty ? "composer keys: ok" : failures.map { "composer keys: FAILED: \($0)" }.joined(separator: "\n"))
  }
}
