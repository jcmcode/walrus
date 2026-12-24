import AppKit
import SwiftUI
import WalrusCore

/// The code editor beside a chat, and live checks of what it does: opening at a line, code
/// keys, undo, following an agent's rewrite, change marks, tabs, saving and "Ask Agent".
/// Prints `editor: ok`, or `FAIL` and exits.
@MainActor
enum EditorSnapshots: SnapshotArea {
  private static let committed = """
    import Foundation

    /// Finds the widest row, so a table's columns can be laid out once.
    struct Measure {
      let rows: [String]

      func widest() -> Int {
        var best = 0
        for row in rows {
          best = max(best, row.count)
        }
        return best
      }
    }

    // One per window.
    let shared = Measure(rows: ["a", "bb", "ccc"])
    print(shared.widest())

    """

  static func render(_ r: Snapshots.Renderer) {
    let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("walrus-editor-\(UUID().uuidString)")
    let checkout = tmp.appendingPathComponent("app")
    let source = checkout.appendingPathComponent("Sources/Measure.swift")
    defer { try? FileManager.default.removeItem(at: tmp) }
    do {
      try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
      try committed.write(to: source, atomically: true, encoding: .utf8)
      try "{\n  \"name\": \"app\"\n}\n".write(
        to: checkout.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
      for args in [["init", "-q"], ["add", "."], ["-c", "user.name=T", "-c", "user.email=t@example.com",
        "-c", "commit.gpgSign=false", "commit", "-qm", "one"]]
      {
        guard Shell.run(["git", "-C", checkout.path] + args).ok else { Snapshots.fail("editor: git \(args)") }
      }
      try committed.replacingOccurrences(of: "    var best = 0\n", with: "    var best = 0  // columns\n    var seen = 0\n")
        .replacingOccurrences(of: "// One per window.\n", with: "")
        .write(to: source, atomically: true, encoding: .utf8)
      try run(r, tmp: tmp, checkout: checkout, source: source)
      print("editor: ok")
    } catch { Snapshots.fail("editor: \(error)") }
  }

  private static func run(_ r: Snapshots.Renderer, tmp: URL, checkout: URL, source: URL) throws {
    func expect(_ ok: Bool, _ what: String) throws {
      if !ok { throw MarkdownSnapshots.Failure(description: what) }
    }
    func wait(_ what: String, _ done: () -> Bool) throws {
      try expect(Snapshots.wait(upTo: 6, step: 0.03, until: done), what)
    }

    let project = Project(name: "app", path: checkout.path)
    let chat = ThreadInfo(projectID: project.id, agent: "claude", title: "Tidy the table layout", cwd: checkout.path, branch: "main")
    let elsewhere = ThreadInfo(
      projectID: project.id, agent: "codex", title: "Another worktree", cwd: tmp.appendingPathComponent("other").path)
    let m = Snapshots.scratchModel(in: tmp)
    m.projects = [project]
    m.threads = [chat, elsewhere]
    m.selection = chat.id
    // Isolated runs must not start an agent: this one exits at once.
    let session = m.session(for: chat, cachedItems: [])
    session.updateSpec(AgentSpec(id: "claude", name: "Claude", command: ["/usr/bin/false"]))
    session.items = [
      ChatItem(kind: .user, text: "Track how many rows were measured."),
      ChatItem(kind: .assistant, text: "I started in `Sources/Measure.swift:8`: `widest()` now has a counter."),
    ]

    // A link in chat opens the file beside it, at its line.
    m.openFile("Sources/Measure.swift:8", in: chat.id)
    guard let dock = m.markdownDock, let doc = dock.selected else { throw MarkdownSnapshots.Failure(description: "no editor") }
    try expect(doc.isCode && doc.mode == .edit && dock.isShown && doc.lineJump?.line == 8, "code opens in the editor at the line")
    let editor = doc.editor, tv = editor.text

    let size = CGSize(width: 1280, height: 760)
    let host = NSHostingView(rootView: MarkdownDockHost(root: m.workspace.root) { WorkspaceView(root: m.workspace.root!) }
      .environment(m).environment(\.colorScheme, Theme.isLight ? .light : .dark).frame(width: size.width, height: size.height))
    let window = Snapshots.hiddenWindow(host, size: size)
    defer {
      window.contentView = nil
      window.close()
    }
    try wait("the editor is mounted with the text") { tv.window === window && tv.string == doc.text && !doc.text.isEmpty }
    try wait("the caret is on the linked line") { doc.caret.lines == 8...8 && tv.highlightedLine == 8 }
    try wait("marks against HEAD") { doc.changes.map(\.kind) == [.modified, .deleted] }
    try expect(doc.changes[0].new == 7..<9 && doc.changes[0].old == 7..<8, "mark covers the changed lines: \(doc.changes)")
    let whole = (tv.string as NSString).range(of: "return")
    let color = tv.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: whole.location, effectiveRange: nil)
    try expect(color != nil, "keywords are colored")

    /// AppKit makes one undo group per event. No event loop runs here, so the check brackets
    /// each simulated event itself.
    let undo = editor.undoManager(for: tv)!
    undo.groupsByEvent = false
    func event(_ body: () -> Void) {
      undo.beginUndoGrouping()
      body()
      undo.endUndoGrouping()
    }
    func press(_ chars: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
      guard let e = Snapshots.keyDown(chars, code: code, flags, in: window) else { return }
      event { if flags.contains(.command) { _ = tv.performKeyEquivalent(with: e) } else { tv.keyDown(with: e) } }
    }
    func caret(after needle: String) {
      let at = (tv.string as NSString).range(of: needle)
      tv.setSelectedRange(NSRange(location: NSMaxRange(at), length: 0))
    }

    // Code keys, each one undo step, reaching the document.
    window.makeFirstResponder(tv)
    caret(after: "for row in rows {")
    press("\r", 36)
    try expect(tv.string.contains("for row in rows {\n      \n"), "Return indents one level, in the file's own width")
    event { tv.insertText("seen += 1", replacementRange: tv.selectedRange()) }
    try expect(doc.text == tv.string && doc.isDirty, "typing reaches the document")
    press("/", 44, .command)
    try expect(tv.string.contains("      // seen += 1\n"), "⌘/ comments the line")
    press("/", 44, .command)
    try expect(tv.string.contains("\n      seen += 1\n"), "⌘/ again uncomments it")
    let settled = tv.string
    press(String(UnicodeScalar(NSUpArrowFunctionKey)!), 126, .option)
    try expect(tv.string.contains("      seen += 1\n    for row in rows {"), "⌥↑ moves the line")
    tv.undoManager?.undo()
    try expect(tv.string == settled && doc.text == settled, "⌘Z takes back one step")
    try expect(tv.undoManager === undo, "undo belongs to the document")

    // Another tab and back: same view, caret and undo.
    let place = tv.selectedRange()
    m.openFile("package.json", in: checkout.path)
    try expect(dock.docs.count == 2 && dock.selected !== doc && dock.selected?.discussionThread == chat.id, "second tab, same chat")
    try wait("the other file is shown") { dock.selected?.editor.text.window === window }
    dock.selectedID = doc.id
    try wait("the first tab is back") { tv.window === window }
    try expect(tv.selectedRange() == place && tv.string == settled && tv.undoManager?.canUndo == true, "a tab keeps caret and undo")

    // An agent writes while there are unsaved edits: they stay, and Save would ask.
    try "// theirs\n".write(to: source, atomically: true, encoding: .utf8)
    try wait("the change is flagged") { doc.changedOnDisk }
    try expect(tv.string == settled && doc.diskConflict(), "unsaved edits survive an agent's write")
    doc.keepMine()
    try wait("kept") { !doc.diskConflict() }
    try expect(doc.write() && (try String(contentsOf: source, encoding: .utf8)) == settled, "saved")

    // A clean file follows the agent, and the caret stays on its text.
    Snapshots.spin(0.4)
    caret(after: "return best")
    let line = doc.caret.lines.lowerBound
    try ("// Copyright\n" + settled).write(to: source, atomically: true, encoding: .utf8)
    try wait("follows the rewrite") { tv.string == "// Copyright\n" + settled }
    try expect(!doc.isDirty && doc.caret.lines.lowerBound == line + 1, "the caret moved with its line: \(doc.caret)")

    // Revert puts one change back, undoably, without writing.
    try wait("marks follow") { doc.changes.first?.kind == .added && doc.changes.first?.new == 0..<1 }
    event { editor.revert(doc.changes[0]) }
    try expect(tv.string == settled && doc.isDirty, "revert removes the added line")
    tv.undoManager?.undo()
    try expect(tv.string == "// Copyright\n" + settled, "and ⌘Z brings it back")

    // The composer's switch: file and lines go with the message, from this checkout only.
    editor.select(lines: 8...9)
    try expect(doc.caret == EditorCaret(lines: 8...9, selected: true), "selected lines: \(doc.caret)")
    try expect(m.addingEditorContext(to: "Why?", for: chat) == "Why?", "off until switched on")
    m.sendsEditorContext = true
    try expect(m.addingEditorContext(to: "Why?", for: chat)
      == "Why?\n\nEditor context: Sources/Measure.swift:8-9 (selected)", "context line: \(m.addingEditorContext(to: "Why?", for: chat))")
    try expect(m.addingEditorContext(to: "Why?", for: elsewhere) == "Why?", "another checkout's chat isn't told")
    try expect(m.editorTargets(doc).map(\.id) == [chat.id], "only this checkout's chats are offered")

    // The pictures, with a selection and the hand-off open.
    doc.askText = "Rename seen to measured"
    doc.askRequests += 1
    let shots = Snapshots.Renderer(dir: r.dir, model: m)
    func shot(_ name: String, _ size: CGSize = CGSize(width: 1280, height: 760)) {
      shots.shot(name, size, settle: 0.8) { MarkdownDockHost(root: m.workspace.root) { WorkspaceView(root: m.workspace.root!) } }
    }
    shot("editor-beside-chat")
    shots.shot("editor-ask", CGSize(width: 620, height: 170), settle: 0.4) { EditorAskCard(doc: doc) {} }
    doc.asking = false
    dock.expanded = true
    shot("editor-expanded")
    dock.expanded = false

    // Handing off never sends a half-written message for the user.
    var outcome: AppModel.EditorAskOutcome?
    m.drafts[chat.id] = "Also,"
    doc.text = doc.text + "// unsaved\n"
    m.askAgent(doc, instruction: "Rename seen", target: .chat(chat.id), send: true) { outcome = $0 }
    try wait("added") { outcome != nil }
    let draft = m.drafts[chat.id] ?? ""
    try expect(outcome == .added(chat.id) && draft.hasPrefix("Also,\n\nSources/Measure.swift:8-9\n```swift\n")
      && draft.hasSuffix("```\nRename seen\n"), "joins the draft: \(draft)")
    try expect(!doc.isDirty && (try String(contentsOf: source, encoding: .utf8)).hasSuffix("// unsaved\n"), "the file was saved first")
    let sentBefore = session.items.filter { $0.kind == .user }.count
    try expect(sentBefore == 1, "nothing was sent")

    // From an empty message box, Send sends.
    m.drafts[chat.id] = nil
    outcome = nil
    m.askAgent(doc, instruction: "Rename seen", target: .chat(chat.id), send: true) { outcome = $0 }
    try wait("sent") { outcome != nil }
    try expect(outcome == .sent(chat.id) && m.drafts[chat.id] == nil, "sent: \(String(describing: outcome))")
    try wait("in the chat") {
      session.items.contains { $0.kind == .user && $0.text.hasSuffix("Rename seen") } || session.queued.contains { $0.hasSuffix("Rename seen") }
    }

    // A checkout that is going away takes no writes, which would bring its folder back.
    doc.text = doc.text + "// late\n"
    doc.writeBlocker = { _ in "going away" }
    try expect(!doc.write() && doc.saveError == "going away" && doc.isDirty, "refused, edits kept")

    // Files panel actions refuse rather than overwrite.
    try expect(m.createFile("Sources/Measure.swift", in: "", cwd: checkout.path, thread: chat.id) != nil, "New File never replaces")
    try expect(m.renameFile("Sources/Measure.swift", to: "M.swift", cwd: checkout.path, thread: chat.id) != nil, "unsaved file isn't renamed")
    try expect(m.createFile("Tests/New.swift", in: "", cwd: checkout.path, thread: chat.id) == nil
      && dock.selected?.title == "New.swift", "New File opens it")
    try expect(m.renameFile("Tests/New.swift", to: "Newer.swift", cwd: checkout.path, thread: chat.id) == nil
      && dock.selected?.title == "Newer.swift" && dock.docs.count == 3, "renaming keeps its tab")

    // Names that look like links, unsent questions, and a folder that turned into a way out.
    let odd = checkout.appendingPathComponent("parser#2.swift")
    try "let a = 1\n".write(to: odd, atomically: true, encoding: .utf8)
    try expect(m.editorPath(odd, in: checkout.path) == "parser#2.swift", "a # in a name is kept")
    dock.selected?.askText = "half a question"
    try expect(m.renameFile("Tests/Newer.swift", to: "Newest.swift", cwd: checkout.path, thread: chat.id) == nil
      && dock.selected?.askText == "half a question", "a rename keeps an unsent question")
    let outside = tmp.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try "theirs".write(to: outside.appendingPathComponent("x.swift"), atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(at: checkout.appendingPathComponent("lib"), withDestinationURL: outside)
    try expect(m.trashFile("lib/x.swift", cwd: checkout.path) != nil
      && FileManager.default.fileExists(atPath: outside.appendingPathComponent("x.swift").path), "Trash stays in the checkout")

    // Typing while Reload reads the file wins over the reload.
    guard let live = dock.selected else { throw MarkdownSnapshots.Failure(description: "no document") }
    live.reloadFromDisk()
    live.text = "typed meanwhile\n"
    try wait("reload settles") { live.changedOnDisk }
    try expect(live.text == "typed meanwhile\n", "typing survives a reload")

    // The tree marks the file on screen.
    shots.shot("editor-files", CGSize(width: 340, height: 420), settle: 1.0) { FilesPanel(cwd: checkout.path, threadID: chat.id) }

    try checkIntelligence(m, chat: chat, checkout: checkout, window: window, tmp: tmp, shots: shots, live: false)
    if ProcessInfo.processInfo.environment["WALRUS_LSP_LIVE"] != nil {
      try checkIntelligence(m, chat: chat, checkout: checkout, window: window, tmp: tmp, shots: shots, live: true)
    }
    try checkTabs(m, tmp: tmp)
    try checkViews(tmp: tmp, checkout: checkout)
    try checkAsk(tmp: tmp, checkout: checkout, shots: r)
    try checkMaximized(tmp: tmp, checkout: checkout, shots: r)
    try checkWindow(tmp: tmp, checkout: checkout)

    // Typing in a long file: the main thread's share of one key, with the panel mounted.
    let long = checkout.appendingPathComponent("Long.swift")
    try (0..<20_000).map { "  let value\($0) = \($0)  // row" }.joined(separator: "\n").write(to: long, atomically: true, encoding: .utf8)
    m.openFile("Long.swift:15000", in: chat.id)
    guard let big = dock.selected else { throw MarkdownSnapshots.Failure(description: "long file") }
    try wait("the long file is at its line") { big.editor.text.window === window && big.caret.lines == 15_000...15_000 }
    Snapshots.spin(0.5)
    window.makeFirstResponder(big.editor.text)
    let clock = ContinuousClock()
    var slowest = Duration.zero, total = Duration.zero
    for _ in 0..<20 {
      let spent = clock.measure {
        big.editor.text.insertText("x", replacementRange: big.editor.text.selectedRange())
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
      }
      slowest = max(slowest, spent)
      total += spent
      Snapshots.spin(0.01)
    }
    let ms = { (d: Duration) in Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000 }
    print(String(format: "editor typing, 20,000 lines: %.1f ms a key, slowest %.1f", ms(total) / 20, ms(slowest)))
    session.cancel()
    for open in dock.docs { open.close() }
  }

  /// The workspace as the window shows it: chats made or picked later are mounted too.
  private struct LiveWorkspace: View {
    @Environment(AppModel.self) private var model
    var body: some View {
      if let root = model.workspace.root { MarkdownDockHost(root: root) { WorkspaceView(root: root) } }
    }
  }

  /// The "Ask Agent" card, with real keys: it opens at the selection with the keyboard, says
  /// where the question goes, sends it there and gets out of the way.
  private static func checkAsk(tmp: URL, checkout: URL, shots r: Snapshots.Renderer) throws {
    func expect(_ ok: Bool, _ what: String) throws { if !ok { throw MarkdownSnapshots.Failure(description: "ask: " + what) } }
    func settles(_ done: () -> Bool) -> Bool { Snapshots.wait(upTo: 5, step: 0.03, until: done) }
    let project = Project(name: "app", path: checkout.path)
    let chats = ["claude", "codex"].map { ThreadInfo(projectID: project.id, agent: $0, title: "\($0) chat", cwd: checkout.path) }
    let m = Snapshots.scratchModel(in: tmp, prefix: "ask-")
    // Isolated runs must not start an agent: these exit at once.
    m.config.agents = m.config.agents.map { agent in
      var agent = agent
      agent.command = ["/usr/bin/false"]
      return agent
    }
    m.projects = [project]
    m.threads = chats
    m.selection = chats[0].id
    for chat in chats { _ = m.session(for: chat, cachedItems: []) }
    /// Bubbles only: one that waits for the agent is in `queued` as well.
    func asked(_ id: UUID) -> [String] {
      m.existingSession(id)?.items.filter { $0.kind == .user }.map(\.text) ?? []
    }
    try (0..<120).map { "let value\($0) = other\($0)" }.joined(separator: "\n")
      .write(to: checkout.appendingPathComponent("Ask.swift"), atomically: true, encoding: .utf8)
    m.openFile("Ask.swift:10", in: chats[0].id)
    guard let dock = m.markdownDock, let doc = dock.selected else { throw MarkdownSnapshots.Failure(description: "ask: no editor") }
    let size = CGSize(width: 1280, height: 760)
    let host = NSHostingView(rootView: LiveWorkspace()
      .environment(m).environment(\.colorScheme, Theme.isLight ? .light : .dark).frame(width: size.width, height: size.height))
    let window = Snapshots.hiddenWindow(host, size: size)
    defer {
      window.contentView = nil
      window.close()
      for doc in dock.docs { doc.close() }
    }
    let tv = doc.editor.text
    try expect(settles { tv.window === window && doc.caret.lines == 10...10 }, "the file is shown")
    func key(_ chars: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
      guard let event = Snapshots.keyDown(chars, code: code, flags, in: window) else { return }
      // NSApplication offers a command key around before it is typed.
      if !flags.contains(.command) || !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
      Snapshots.spin(0.05)
    }
    func type(_ text: String) { (window.firstResponder as? NSTextView)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
    var card: NSView? { tv.enclosingScrollView?.superview?.subviews.first { $0 !== doc.editor.scroll } }
    /// The keyboard is in the card's field.
    var typing: Bool {
      guard let card, let view = window.firstResponder as? NSView else { return false }
      return view !== tv && view.isDescendant(of: card)
    }
    func open(_ exact: String) throws {
      window.makeFirstResponder(tv)
      dock.focused = true
      tv.setSelectedRange((tv.string as NSString).range(of: exact))
      doc.editor.askAgent()
      try expect(settles { typing }, "the card has the keyboard: \(String(describing: window.firstResponder))")
    }

    // At the selection, over neither it nor the edge, and there after a scroll.
    try open("other9")
    guard let first = card, let selected = tv.lineFragments(tv.selectedRange(), index: doc.editor.index) else {
      throw MarkdownSnapshots.Failure(description: "ask: no card")
    }
    let holder = first.superview!
    func gap() -> CGFloat { holder.convert(selected, from: tv).minY - first.frame.maxY }
    try expect(settles { abs(gap() - 6) < 1 }, "just under the line: \(gap())")
    let short = first.frame.height
    doc.editor.scroll.contentView.scroll(to: NSPoint(x: doc.editor.scroll.contentView.bounds.minX, y: 1200))
    doc.editor.scroll.reflectScrolledClipView(doc.editor.scroll.contentView)
    Snapshots.spin(0.1)
    try expect(holder.bounds.contains(first.frame), "it stays in view after a scroll: \(first.frame)")
    doc.editor.reveal(line: 10)
    tv.setSelectedRange((tv.string as NSString).range(of: "other9"))

    // ⇧⏎ is a new line, and the card grows with it. Esc keeps the question.
    type("Why this")
    key("\r", 36, .shift)
    type("name?")
    try expect(settles { doc.askText == "Why this\nname?" }, "⇧⏎ is a new line: \(doc.askText.debugDescription)")
    try expect(settles { first.frame.height > short + 8 }, "it grows: \(short), \(first.frame.height)")
    key("\u{1b}", 53)
    try expect(settles { !doc.asking && card == nil && window.firstResponder === tv }, "Esc goes back to the code")
    try expect(doc.askText == "Why this\nname?" && asked(chats[0].id).isEmpty, "with the question kept, not sent")

    // ⏎ sends to the chat in front, with the exact words selected, and gives the code the keyboard.
    try open("other9")
    try expect(settles { (window.firstResponder as? NSTextView)?.selectedRange() == NSRange(location: 14, length: 0) },
      "typing goes on after a kept question, not over it: \(String(describing: (window.firstResponder as? NSTextView)?.selectedRange()))")
    key("\r", 36)
    try expect(settles { asked(chats[0].id).count == 1 }, "⏎ sends: \(doc.askError ?? doc.askText)")
    try expect(asked(chats[0].id)[0].trimmingCharacters(in: .whitespacesAndNewlines)
      == "Ask.swift:10 (selected `other9`)\n```swift\nlet value9 = other9\n```\nWhy this\nname?", "told: \(asked(chats[0].id))")
    try expect(settles { !doc.asking && doc.askText.isEmpty && window.firstResponder === tv }, "then it is out of the way")

    /// Nothing takes the keyboard from the code in the moment after a send either.
    func staysInCode() -> Bool {
      guard settles({ window.firstResponder === tv && dock.focused }) else { return false }
      Snapshots.spin(0.6)
      return window.firstResponder === tv && dock.focused
    }
    try expect(staysInCode(), "the code keeps the keyboard")

    // To another chat, from an editor filling the window: the answer is put beside the code.
    m.toggleMaximizedEditor()
    window.makeFirstResponder(tv)
    dock.focused = true
    var outcome: AppModel.EditorAskOutcome?
    m.askAgent(doc, instruction: "And here?", target: .chat(chats[1].id), send: true) { outcome = $0 }
    try expect(settles { outcome == .sent(chats[1].id) }, "sent: \(String(describing: outcome))")
    try expect(!m.editorMaximized && m.showingCode && m.selection == chats[1].id, "its chat is beside the code")
    try expect(staysInCode(), "which keeps the keyboard: \(String(describing: window.firstResponder))")

    // One that can't take it (its terminal has it) says so, and the question stays.
    let away = m.threads.firstIndex { $0.id == chats[0].id }!
    m.threads[away].terminalHandoff = true
    try expect(m.editorTargets(doc).map(\.id) == [chats[1].id], "a chat in its terminal isn't offered")
    outcome = nil
    m.askAgent(doc, instruction: "Lost?", target: .chat(chats[0].id), send: true) { outcome = $0 }
    try expect(settles { outcome != nil }, "answered")
    if case .failed? = outcome {} else { throw MarkdownSnapshots.Failure(description: "ask: not refused: \(String(describing: outcome))") }
    try expect((m.drafts[chats[0].id] ?? "").isEmpty, "nor left in a box nobody sees")
    m.threads[away].terminalHandoff = nil

    // ⌘⏎ starts another agent in the same checkout, named after the question.
    try open("other8")
    type("Explain this value")
    try expect(settles { doc.askText == "Explain this value" }, "typed")
    let known = Set(m.threads.map(\.id))
    key("\r", 36, .command)
    try expect(settles { m.threads.count == known.count + 1 && !doc.asking }, "⌘⏎ starts a chat: \(doc.askError ?? "no error"), \(m.threads.count - known.count) new, asking \(doc.asking), working \(doc.askWorking), typing \(typing), \(String(describing: window.firstResponder)), draft \(m.drafts), \(asked(chats[1].id).count)")
    guard let new = m.threads.first(where: { !known.contains($0.id) }) else { return }
    try expect(new.title == "Explain this value" && new.cwd == checkout.path && asked(new.id).count == 1
      && m.selection == new.id && m.showingCode, "here, with the question: \(new.title), \(asked(new.id))")
    try expect(settles { m.quietPane == nil && !host.descendants(of: ComposerNSTextView.self).isEmpty }, "its message box is on screen")
    try expect(staysInCode(), "the new chat doesn't take the keyboard: \(String(describing: window.firstResponder))")

    // Sent by clicking: the panel holds the keyboard meanwhile, and the code gets it back.
    try open("other7")
    doc.askText = "Clicked"
    doc.askWorking = true
    try expect(settles { !typing }, "the field lets go while it is sent")
    MarkdownPanelHitArea.claimForCheck()
    try expect(doc.editor.ask.isAttended(in: m), "still the user's place: \(String(describing: window.firstResponder))")
    dock.focused = false
    window.makeFirstResponder(nil)
    try expect(!doc.editor.ask.isAttended(in: m), "not once they have left it")
    doc.askWorking = false
    dock.focused = true
    doc.asking = false
    doc.askText = ""

    // Sent while a board covers the panes: the chat still gets the keyboard once it is picked.
    m.githubProject = project.id
    m.showQuietly(chats[0].id)
    try expect(m.quietPane == nil, "nothing is mounted to keep quiet")
    m.quietPane = chats[0].id
    m.selection = chats[0].id
    try expect(m.quietPane == nil && m.showingWorkspace, "picking a chat ends it")
    m.showQuietly(new.id)

    // Another tab and back with a question open: typing goes on in it, never into the file.
    try open("other8")
    type("Half a")
    m.openFile("package.json", in: checkout.path)
    try expect(settles { tv.window == nil }, "the other tab")
    dock.selectedID = doc.id
    dock.takeKeyboard()
    try expect(settles { tv.window === window && typing }, "the card has the keyboard again: \(String(describing: window.firstResponder))")
    try expect(doc.askText == "Half a", "with its text")
    // Esc from the code closes it too.
    window.makeFirstResponder(tv)
    key("\u{1b}", 53)
    try expect(settles { !doc.asking && card == nil } && doc.askText == "Half a", "Esc in the code")
    doc.askText = ""

    // A failure keeps the card, its text and the keyboard.
    try open("other8")
    type("Try")
    doc.writeBlocker = { _ in "going away" }
    let before = doc.text
    doc.text = before + "\n// edit"
    Snapshots.spin(0.1)
    key("\r", 36)
    try expect(settles { doc.askError != nil && !doc.askWorking } && doc.asking && doc.askText == "Try", "a failure is shown: \(doc.askError ?? "nil")")
    try expect(settles { typing }, "with the keyboard: \(String(describing: window.firstResponder))")
    doc.writeBlocker = nil
    doc.text = before
    key("\u{1b}", 53)
    try expect(settles { !doc.asking && doc.askError == nil }, "closed")

    // Clicking the code with nothing typed puts it away; with a question it stays.
    try open("other8")
    doc.askText = "half"
    doc.editor.ask.codeClicked()
    try expect(doc.asking, "a question keeps it open")
    doc.askText = ""
    doc.editor.ask.codeClicked()
    try expect(!doc.asking, "nothing typed: it goes")

    // Pictures: the button by a selection, and the card in a narrow editor low in the file.
    tv.setSelectedRange((tv.string as NSString).range(of: "value8 = other8"))
    let shots = Snapshots.Renderer(dir: r.dir, model: m)
    func panel(_ name: String, _ width: CGFloat) {
      shots.shot(name, CGSize(width: width, height: 420), settle: 0.8) {
        MarkdownPanel(dock: dock, mode: .push, width: width, viewport: 1280, liveFraction: .constant(nil))
      }
    }
    panel("editor-ask-button", 760)
    tv.setSelectedRange((tv.string as NSString).range(of: "other11"))
    m.drafts[new.id] = "Also,"
    doc.askText = "Is this still used anywhere? If nothing reads it, remove it and whatever only it needed."
    doc.asking = true
    panel("editor-ask-narrow", 340)
    doc.asking = false

    // A worktree inside the project's folder is not the project's own chats' to work on.
    let inner = checkout.appendingPathComponent("trees/fix")
    try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
    try "let a = 1\n".write(to: inner.appendingPathComponent("In.swift"), atomically: true, encoding: .utf8)
    let tree = ThreadInfo(projectID: project.id, agent: "claude", title: "fix", cwd: inner.path, branch: "fix", isWorktree: true,
      worktreePath: inner.path)
    m.threads.append(tree)
    m.openFile("In.swift", in: tree.id)
    guard let nested = dock.selected else { return }
    try expect(nested.title == "In.swift" && m.editorTargets(nested).map(\.id) == [tree.id], "only the worktree's own chat")
    for chat in m.threads { m.existingSession(chat.id)?.cancel() }
    print("editor ask: ok")
  }

  /// Agents and Code are two views of one workspace: the split survives the trip, one chat is
  /// beside the code and it can be changed, and the others count as out of sight.
  private static func checkViews(tmp: URL, checkout: URL) throws {
    func expect(_ ok: Bool, _ what: String) throws { if !ok { throw MarkdownSnapshots.Failure(description: "views: " + what) } }
    let project = Project(name: "app", path: checkout.path)
    let chats = ["claude", "codex", "agy"].map { ThreadInfo(projectID: project.id, agent: $0, title: $0, cwd: checkout.path) }
    let m = Snapshots.scratchModel(in: tmp, prefix: "views-")
    m.projects = [project]
    m.threads = chats
    m.selection = chats[0].id
    for chat in chats { _ = m.session(for: chat, cachedItems: []) }
    m.placeThread(chats[1].id, beside: chats[0].id, edge: .trailing)
    m.placeThread(chats[2].id, beside: chats[1].id, edge: .bottom)
    m.activatePane(chats[0].id)
    let split = m.workspace.root
    let size = CGSize(width: 1100, height: 700)
    let host = NSHostingView(rootView: MarkdownDockHost(root: m.workspace.root) { WorkspaceView(root: m.workspace.root!) }
      .environment(m).frame(width: size.width, height: size.height))
    let window = Snapshots.hiddenWindow(host, size: size)
    defer {
      window.contentView = nil
      window.close()
      for doc in m.markdownDock?.docs ?? [] { doc.close() }
    }
    /// The width each chat's composer is laid out at, as mounted.
    func composers() -> [ComposerNSTextView] { host.descendants(of: ComposerNSTextView.self) }
    func settle(_ covered: Set<UUID>) -> Bool {
      Snapshots.wait(upTo: 4, step: 0.03) { m.markdownCoveredPanes == covered }
    }
    try expect(!m.showingCode && settle([]), "starts with the agents")
    let mounted = Set(composers().map(ObjectIdentifier.init))
    try expect(mounted.count == 3, "three chats are mounted: \(mounted.count)")

    m.openFile("package.json", in: chats[0].id)
    try expect(m.showingCode && m.codeViewPane == chats[0].id && settle([chats[1].id, chats[2].id]), "code with the chat it was opened from")
    m.focusPane(chats[2].id)
    try expect(m.showingCode && m.codeViewPane == chats[2].id && settle([chats[0].id, chats[1].id]), "another chat beside the code")
    m.markdownDock?.expanded = true
    try expect(settle(Set(chats.map(\.id))), "no chat in sight with the chat hidden")
    m.insertCSVSelection("look", in: chats[1].id)
    try expect(m.showingCode && m.markdownDock?.expanded == false && settle([chats[0].id, chats[2].id])
      && m.drafts[chats[1].id] == "look", "a hand-off shows the chat it went to, beside the code")

    m.toggleMarkdownPanel()
    try expect(!m.showingCode && settle([]) && m.workspace.root == split && m.workspace.zoomed == nil, "the split comes back untouched")
    try expect(Set(composers().map(ObjectIdentifier.init)) == mounted, "no chat was remounted")
    m.toggleMarkdownPanel()

    // Asking for a pane shows it; hiding the chats takes the keyboard from them.
    m.focusPane(chats[0].id)
    guard let dock = m.markdownDock else { throw MarkdownSnapshots.Failure(description: "no dock") }
    try expect(Snapshots.wait(upTo: 3, step: 0.03) { window.firstResponder is ComposerNSTextView }, "the chat has the keyboard")
    let field = NSTextField(frame: NSRect(x: 600, y: 300, width: 100, height: 20))
    host.addSubview(field)
    dock.expanded = true
    // In the code itself, not merely out of the chat: the hand-over has landed when the next check starts.
    try expect(Snapshots.wait(upTo: 3, step: 0.03) { window.firstResponder === dock.selected?.editorIfCode?.text } && m.codeHidesPanes,
      "a hidden chat loses the keyboard: \(String(describing: window.firstResponder)), hides \(m.codeHidesPanes), focused \(dock.focused), requests \(dock.focusRequests) seen \(dock.selected?.editorIfCode?.focusRequests ?? -1), window \(dock.selected?.editorIfCode?.text.window === window)")
    // Only a chat's keyboard is moved: someone typing a question for an agent keeps their place.
    dock.expanded = false
    _ = settle(Set(chats.map(\.id)).subtracting([m.selection!]))
    window.makeFirstResponder(field)
    let typing = window.firstResponder
    dock.expanded = true
    Snapshots.spin(0.3)
    try expect(window.firstResponder === typing, "a field in the editor keeps the keyboard")
    field.removeFromSuperview()
    m.stepPane(by: 1)
    try expect(!dock.expanded && settle(Set(chats.map(\.id)).subtracting([m.selection!])), "stepping to a pane shows it")
    // What happens by itself leaves the user in the code.
    dock.expanded = true
    m.focusComposer(chats[0].id)
    m.focusPaneContent(chats[1].id)
    try expect(dock.expanded && m.showingCode, "a pane closing in the background doesn't bring the chats back")
    m.select(m.selection!)  // a notification for the chat already in front
    try expect(!dock.expanded, "so does asking for the one behind the editor")
    dock.expanded = true
    m.showTerminal = true
    try expect(!dock.expanded, "and a terminal drawer")
    m.showTerminal = false
    // The smallest window the app has: the column gives way, never the chat or the view.
    m.windowWidth = 880
    dock.expanded = true
    m.focusPane(chats[0].id)
    try expect(m.showingCode && !dock.expanded && !m.columnShown && dock.docs.count == 1, "a hidden chat picked in a small window is beside the code")
    m.windowWidth = 0
    m.hideMarkdownPanel()
    window.makeFirstResponder(nil)
    Snapshots.spin(0.3)
    m.toggleZoom(chats[0].id)
    m.showCode()
    try expect(settle([chats[1].id, chats[2].id]), "code beside the zoomed chat: beside \(chats.firstIndex { $0.id == m.codeViewPane }.map(String.init) ?? "none"), covered \(m.markdownCoveredPanes.compactMap { id in chats.firstIndex { $0.id == id } }.sorted()), code \(m.showingCode), alone \(dock.expanded), zoomed \(chats.firstIndex { $0.id == m.workspace.zoomed } ?? -1)")
    // Let the focus asked for above land first: a composer that takes the keyboard selects its chat.
    window.makeFirstResponder(nil)
    Snapshots.spin(0.3)
    m.activatePane(chats[1].id)
    try expect(settle([chats[0].id, chats[2].id]) && m.watchedPane == chats[1].id, "the chat on screen is the one watched, whatever is zoomed")
    m.hideMarkdownPanel()
    try expect(m.workspace.zoomed == nil, "going back shows the split, not another chat's zoom")
    m.showCode()
    _ = m.placeThread(chats[1].id, beside: chats[0].id, edge: .trailing)
    try expect(!m.showingCode, "asking for a split shows it")
    m.showCode()
    let rearranged = m.workspace.root
    host.rootView = MarkdownDockHost(root: m.workspace.root) { WorkspaceView(root: m.workspace.root!) }
      .environment(m).frame(width: size.width, height: size.height)

    // Squeezing the editor, or showing it again, never slides the code under the line numbers.
    guard let doc = m.markdownDock?.selected else { throw MarkdownSnapshots.Failure(description: "no file") }
    let scroll = doc.editor.scroll
    try expect(Snapshots.wait(upTo: 3, step: 0.03) { scroll.window === window }, "mounted")
    for fraction in [0.3, 0.7, 0.5] {
      m.markdownDock?.widthFraction = fraction
      Snapshots.spin(0.15)
      try expect(scroll.leftEdge < 0 && scroll.isAtLeft, "code starts beside the numbers at \(fraction): \(scroll.contentView.bounds.minX) of \(scroll.leftEdge)")
    }
    m.toggleMarkdownPanel()
    Snapshots.spin(0.1)
    m.toggleMarkdownPanel()
    try expect(Snapshots.wait(upTo: 3, step: 0.03) { scroll.window === window } && scroll.isAtLeft, "and after coming back")

    m.toggleMarkdownPanel()
    try expect(!m.showingCode && settle([]) && m.workspace.root == rearranged && m.workspace.zoomed == nil, "back to the same split")
    try expect(m.markdownDock?.docs.count == 1, "the file is still open")
    print("editor views: ok")
  }

  /// The chat on the editor's right, a maximized editor, the Changes tab, and what ⌘W and
  /// "next chat that needs you" do in each: nothing acts on what can't be seen, nothing is
  /// remounted, and leaving finds the layout as it was.
  private static func checkMaximized(tmp: URL, checkout: URL, shots: Snapshots.Renderer) throws {
    func expect(_ ok: Bool, _ what: String) throws { if !ok { throw MarkdownSnapshots.Failure(description: "maximized: " + what) } }
    let project = Project(name: "app", path: checkout.path)
    let chats = ["claude", "codex"].map { ThreadInfo(projectID: project.id, agent: $0, title: $0, cwd: checkout.path) }
    let away = ThreadInfo(
      projectID: project.id, agent: "agy", title: "away", cwd: checkout.path + "-tree", branch: "fix/away", isWorktree: true)
    let m = Snapshots.scratchModel(in: tmp, prefix: "maximized-")
    m.projects = [project]
    m.threads = chats + [away]
    m.selection = chats[0].id
    for chat in chats { _ = m.session(for: chat, cachedItems: []) }
    m.placeThread(chats[1].id, beside: chats[0].id, edge: .trailing)
    m.activatePane(chats[0].id)
    let size = CGSize(width: 1100, height: 700)
    let host = NSHostingView(rootView: MarkdownDockHost(root: m.workspace.root) { WorkspaceView(root: m.workspace.root!) }
      .environment(m).frame(width: size.width, height: size.height))
    let window = Snapshots.hiddenWindow(host, size: size)
    defer {
      window.contentView = nil
      window.close()
      for doc in m.markdownDock?.docs ?? [] { doc.close() }
    }
    func settles(_ done: () -> Bool) -> Bool {
      // Off screen, nothing reliably drives an animated update: ask for each layout pass.
      Snapshots.wait(upTo: 4, step: 0.03) {
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        return done()
      }
    }
    func composers() -> [ComposerNSTextView] { host.descendants(of: ComposerNSTextView.self) }
    func rect(_ view: NSView) -> CGRect { view.convert(view.bounds, to: nil) }
    var chatHasKeyboard: Bool { window.firstResponder is ComposerNSTextView }
    try expect(settles { composers().count == 2 }, "two chats mounted")
    let mounted = Set(composers().map(ObjectIdentifier.init))
    try expect(m.enlargeTitle == "Zoom Pane", "⇧⌘↩ is the pane's in Agents")

    m.openFile("package.json", in: chats[0].id)
    m.openFile("Sources/Measure.swift", in: chats[0].id)
    guard let dock = m.markdownDock, let doc = dock.selected else { throw MarkdownSnapshots.Failure(description: "no dock") }
    let code = doc.editor.text
    // Code, then its chat; each where a click finds it.
    let editorWidth = size.width - MarkdownDockGeometry.chatWidth
    try expect(settles { code.window === window && abs(rect(doc.editor.scroll).maxX - (editorWidth - PanelResizeHandle.width)) < 1 },
      "the editor starts at the left: \(rect(doc.editor.scroll))")
    try expect(rect(doc.editor.scroll).minX < 1, "from the very edge")
    func shownComposer() -> ComposerNSTextView? { composers().first { rect($0).minX >= editorWidth && rect($0).maxX <= size.width } }
    try expect(settles { shownComposer() != nil }, "the chat is on its right: \(composers().map(rect))")
    func hit(_ view: NSView) -> NSView? {
      let r = rect(view)
      return host.hitTest(host.superview!.convert(CGPoint(x: r.midX, y: r.midY), from: nil))
    }
    try expect(hit(shownComposer()!) is ComposerNSTextView, "a click in the message box reaches it")
    try expect(hit(doc.editor.scroll)?.isDescendant(of: doc.editor.scroll) == true, "a click in the code reaches it")

    // Dragging the chat's edge right makes the chat narrower, and the editor keeps its share.
    func mouse(_ type: NSEvent.EventType, _ x: CGFloat, y: CGFloat? = nil, clicks: Int = 1) {
      guard let event = NSEvent.mouseEvent(
        with: type, location: CGPoint(x: x, y: y ?? size.height / 2), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1) else { return }
      window.sendEvent(event)
    }
    let edge = editorWidth - PanelResizeHandle.width / 2
    mouse(.leftMouseDown, edge)
    mouse(.leftMouseDragged, edge + 50)
    mouse(.leftMouseUp, edge + 50)
    try expect(settles { dock.widthFraction.map { abs($0 * size.width - editorWidth - 50) < 1 } == true },
      "dragged: \(dock.widthFraction.map { $0 * size.width } ?? -1) of \(editorWidth + 50)")
    let layout = (dock.expanded, dock.widthFraction, m.sidebarVisible, m.codeShowsFiles, m.workspace.root)
    func intact() -> Bool {
      layout == (dock.expanded, dock.widthFraction, m.sidebarVisible, m.codeShowsFiles, m.workspace.root)
    }

    // A double click where the bar has no tab maximizes, and again restores.
    for on in [true, false] {
      for (clicks, type) in [(1, NSEvent.EventType.leftMouseDown), (1, .leftMouseUp), (2, .leftMouseDown), (2, .leftMouseUp)] {
        mouse(type, 500, y: size.height - 14, clicks: clicks)
      }
      try expect(settles { m.editorMaximized == on }, "double-clicking the tab bar: \(on)")
    }

    // Maximizing takes the keyboard from the chat, and gives everything back on the way out.
    m.focusPane(chats[0].id)
    try expect(settles { chatHasKeyboard }, "the chat has the keyboard")
    try expect(!m.closeInEditor() && dock.docs.count == 2, "⌘W in the chat isn't the editor's")
    try expect(m.enlargeTitle == "Maximize Editor", "⇧⌘↩ is the editor's in Code")
    m.toggleEnlarged()
    try expect(m.editorMaximized && m.enlargeTitle == "Restore Editor" && m.markdownCoveredPanes == Set(chats.map(\.id)), "maximized")
    try expect(settles { window.firstResponder === code }, "the keyboard goes to the code: \(String(describing: window.firstResponder))")
    try expect(settles { rect(doc.editor.scroll).width > size.width - 1 }, "it has the whole width: \(rect(doc.editor.scroll))")
    try expect(!m.columnShown, "no column over it")
    m.toggleFiles()
    try expect(m.columnShown && m.columnPeek && m.editorMaximized, "⇧⌘E opens the files over it")
    m.openFile("package.json", in: chats[0].id)
    try expect(!m.columnPeek && m.editorMaximized, "picking one puts them away")
    dock.selectedID = doc.id
    m.toggleEnlarged()
    try expect(!m.editorMaximized && intact(), "the layout is as it was")
    try expect(settles { shownComposer() != nil || dock.widthFraction != nil } && Set(composers().map(ObjectIdentifier.init)) == mounted,
      "no chat was remounted")

    // Hidden by its button, from a chat with the keyboard.
    m.focusPane(chats[0].id)
    try expect(settles { chatHasKeyboard }, "back in the chat")
    m.toggleChatBesideEditor()
    try expect(dock.expanded && settles { window.firstResponder === code }, "Hide Chat moves the keyboard too")
    m.toggleChatBesideEditor()

    // The Changes tab: in place of the file, left by picking any file, the open one included.
    window.makeFirstResponder(code)
    dock.focused = true
    m.openInspector(.diff)
    try expect(m.changesShown && !m.showDiff && settles { code.window == nil }, "the changes replace the file")
    try expect(settles { window.firstResponder !== window && !chatHasKeyboard }, "the keyboard stays in the panel")
    try expect(m.editorDocument(for: chats[0]) == nil, "a file that isn't on screen isn't mentioned to the chat")
    try expect(settles { m.changes(in: checkout.path).loaded }, "they are read")
    m.changes(in: checkout.path).commitMessage = "half a message"
    dock.selectedID = doc.id
    try expect(!m.changesShown && settles { code.window === window }, "its own tab brings the file back")
    try expect(m.changes(in: checkout.path).commitMessage == "half a message", "a commit message survives the trip")
    m.toggleInspector(.diff)
    m.toggleMaximizedEditor()
    m.focusComposer(chats[0].id)
    dock.focusRequests += 1
    try expect(settles { window.firstResponder !== window && !chatHasKeyboard }, "no hidden chat gets the keyboard")
    try expect(m.closeInEditor() && !m.changesShown && dock.docs.count == 2 && m.editorMaximized, "⌘W leaves the changes, not a file")

    // The one chat that needs you is the one behind the editor.
    m.existingSession(chats[0].id)?.status = .needsInput
    try expect(m.nextAttentionThread == chats[0].id, "it is offered: \(String(describing: m.nextAttentionThread))")
    m.jumpToNextAttention()
    try expect(!m.editorMaximized && m.showingCode && m.watchedPane == chats[0].id && intact(), "and shown")
    try expect(settles { chatHasKeyboard }, "with the keyboard")
    try expect(m.nextAttentionThread == nil, "then there is nowhere else to go")
    m.existingSession(chats[0].id)?.status = .idle
    m.toggleChatBesideEditor()
    m.selection = chats[0].id
    try expect(!dock.expanded, "picking the chat already in front shows it")

    // Whose checkout the file is in.
    let place = m.editorPlace(doc.url!)
    try expect(place?.isOutside(chats[0]) == false && place?.isOutside(away) == true, "other checkout: \(String(describing: place))")
    let theirs = m.editorPlace(URL(fileURLWithPath: away.cwd + "/Sources/Measure.swift"))
    try expect(theirs?.isOutside(chats[0]) == true && theirs?.isOutside(away) == false && theirs?.branch == "fix/away", "and the other way")

    // ⌘W closes the files, stays in Code (maximized) with none, and only then goes back.
    m.toggleMaximizedEditor()
    try expect(m.closeInEditor() && m.closeInEditor() && dock.docs.isEmpty, "both files close")
    try expect(m.editorMaximized && m.showingCode, "the last tab doesn't change the view")
    try expect(settles { window.firstResponder !== window && !chatHasKeyboard }, "nor hand the keyboard to a hidden chat: \(String(describing: window.firstResponder))")
    try expect(m.closeInEditor() && !m.showingCode && !m.editorMaximized && !m.closeInEditor(), "with nothing open, back to the agents")
    try expect(settles { Set(composers().map(ObjectIdentifier.init)) == mounted }, "the same chats, still mounted")

    m.openFile("package.json", in: chats[0].id)
    m.selection = away.id
    Snapshots.Renderer(dir: shots.dir, model: m).shot("editor-other-checkout", CGSize(width: 620, height: 200), settle: 0.6) {
      MarkdownPanel(dock: dock, mode: .push, width: 620, viewport: 1280, liveFraction: .constant(nil))
    }
    print("editor maximized: ok")
  }

  /// The whole window, small enough that the column lies over the code: where the keyboard goes,
  /// what puts the column away, new chats behind a maximized editor, and one set of changes for
  /// both views.
  private static func checkWindow(tmp: URL, checkout: URL) throws {
    func expect(_ ok: Bool, _ what: String) throws { if !ok { throw MarkdownSnapshots.Failure(description: "window: " + what) } }
    let project = Project(name: "app", path: checkout.path)
    let bare = Project(name: "bare", path: tmp.appendingPathComponent("bare").path)
    try FileManager.default.createDirectory(atPath: bare.path, withIntermediateDirectories: true)
    let chats = ["claude", "codex"].map { ThreadInfo(projectID: project.id, agent: $0, title: $0, cwd: checkout.path) }
    let m = Snapshots.scratchModel(in: tmp, prefix: "window-")
    m.config.unifiedByDefault = true
    m.projects = [project, bare]
    m.threads = chats
    m.selection = chats[0].id
    for chat in chats { _ = m.session(for: chat, cachedItems: []) }
    let size = CGSize(width: 1000, height: 640)
    let host = NSHostingView(rootView: RootView(git: ChromeGitMonitor()).environment(m).environment(\.surfacePreview, .bitmap)
      .frame(width: size.width, height: size.height))
    let window = Snapshots.hiddenWindow(host, size: size)
    defer {
      window.contentView = nil
      window.close()
      for doc in m.markdownDocks.values.flatMap(\.docs) { doc.close() }
    }
    func settles(_ done: () -> Bool) -> Bool {
      Snapshots.wait(upTo: 4, step: 0.03) {
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        return done()
      }
    }
    var responder: String { window.firstResponder.map { String(reflecting: type(of: $0)) } ?? "none" }
    var chatHasKeyboard: Bool { window.firstResponder is ComposerNSTextView }
    var searching: Bool { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
    /// As a person presses it: after what the last step set off (a message box learning that the
    /// keyboard has left it) has run its course.
    func escape() {
      Snapshots.spin(0.1)
      if let e = Snapshots.keyDown("\u{1b}", code: 53, [], in: window) { window.sendEvent(e) }
    }

    // One message for a checkout, in either view, and nothing to act on until Git is read again.
    try expect(settles { m.windowWidth == size.width && !host.descendants(of: ComposerNSTextView.self).isEmpty }, "the window is up")
    m.openInspector(.diff)
    let changes = m.changes(in: checkout.path)
    try expect(settles { changes.isOnScreen && changes.loaded && !changes.status.files.isEmpty }, "the panel reads the changes")
    changes.commitMessage = "half a message"
    m.openFile("package.json", in: chats[0].id)
    try expect(settles { !changes.isOnScreen } && !changes.loaded && changes.status.files.isEmpty && changes.diff == nil,
      "away, only the message is kept")
    let head = Git.status(checkout.path)?.head
    changes.commit(stageAllIfNone: true)
    changes.stageAll()
    Snapshots.spin(0.3)
    try expect(!changes.committing && Git.status(checkout.path)?.head == head && !Git.changedFiles(checkout.path).contains { $0.area == .staged },
      "nothing acts on a list that isn't fresh")
    m.openInspector(.diff)
    try expect(m.changes(in: checkout.path) === changes && settles { changes.loaded && !changes.status.files.isEmpty }
      && changes.commitMessage == "half a message", "the tab has the same message, over a new read")
    guard let dock = m.markdownDock, let doc = dock.selected else { throw MarkdownSnapshots.Failure(description: "no dock") }

    // ⇧⌘M in a small window with nothing open: the files, over the code.
    m.removeMarkdown(doc, from: dock)
    dock.showsChanges = false
    m.hideMarkdownPanel()
    try expect(settles { m.sidebarVisible && m.columnShown && !m.columnPeek }, "the column is beside the agents")
    m.showCode()
    try expect(m.columnPeek && m.showsFiles && m.columnShown, "⇧⌘M shows the files at once")
    try expect(settles { searching }, "with the keyboard in their search field: \(responder)")
    escape()
    try expect(!m.columnPeek, "Esc puts them away")
    m.focusPane(chats[0].id)
    try expect(settles { chatHasKeyboard }, "in the chat: \(responder)")
    m.toggleFiles()
    try expect(settles { searching }, "⇧⌘E moves the keyboard into the column: \(responder)")
    escape()
    try expect(!m.columnPeek && settles { chatHasKeyboard }, "and Esc gives it back to the message box: \(responder)")
    m.showsFiles = false
    m.showColumn()
    try expect(settles { m.columnPeek && !chatHasKeyboard && window.firstResponder !== window }, "the chats hold it too: \(responder)")
    escape()
    try expect(!m.columnPeek && settles { chatHasKeyboard }, "and give it back: \(responder)")

    // A picture picked in the column opens in the editor like any file, and puts the column away.
    let shotFile = checkout.appendingPathComponent("shot.png")
    let bitmap = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 48, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    try bitmap?.representation(using: .png, properties: [:])?.write(to: shotFile)
    defer { try? FileManager.default.removeItem(at: shotFile) }
    m.showFiles()
    try expect(m.columnPeek, "the files are over the code")
    m.openFile("shot.png", in: checkout.path)
    try expect(!m.columnPeek && dock.selected?.title == "shot.png", "a picture opens in the editor")
    try expect(settles { dock.selected?.shownViewer.map { (window.firstResponder as? NSView)?.isDescendant(of: $0.view) == true } == true },
      "and has the keyboard: \(responder)")
    if let viewer = dock.selected?.shownViewer, let larger = Snapshots.keyDown("+", code: 24, .command, in: window) {
      let scale = viewer.scale
      try expect(window.performKeyEquivalent(with: larger) && viewer.scale > scale && !viewer.fits, "⌘+ enlarges it")
      m.focusPane(chats[0].id)
      try expect(settles { chatHasKeyboard }, "the chat takes it back: \(responder)")
      let enlarged = viewer.scale
      _ = window.performKeyEquivalent(with: larger)
      try expect(viewer.scale == enlarged, "⌘+ in the chat isn't the picture's")
    }
    if let shot = dock.selected { m.removeMarkdown(shot, from: dock) }

    // Whatever was found, or asked for elsewhere, puts the column away.
    func puts(_ what: String, _ act: () -> Void) throws {
      m.showCode()
      m.showFiles()
      try expect(m.columnPeek, "open before \(what)")
      act()
      try expect(!m.columnPeek, what + " puts the column away")
      m.leaveBoards()
      m.columnPeek = false
    }
    try puts("the chat already in front") { m.selection = chats[0].id }
    try puts("the branch graph") { m.openGitGraph(project) }
    try puts("a new chat") { m.openNewChat(in: project) }
    try puts("another project") { m.switchProject(bare.id) }
    m.switchProject(project.id)
    try puts("going back to the agents") { m.hideMarkdownPanel() }

    // A file with no editor to show can't be what takes the keyboard from a chat.
    m.showCode()
    let blob = checkout.appendingPathComponent("blob.bin")
    try Data([0xff, 0xfe, 0x00, 0xd8]).write(to: blob)
    defer { try? FileManager.default.removeItem(at: blob) }
    m.openFile("blob.bin", in: chats[0].id)
    try expect(settles { dock.selected?.loadError != nil }, "unreadable")
    m.focusPane(chats[0].id)
    try expect(settles { chatHasKeyboard }, "in the chat again: \(responder)")
    m.toggleMaximizedEditor()
    try expect(settles { !chatHasKeyboard && window.firstResponder !== window }, "over an unreadable file: \(responder)")
    // A board closed over a maximized editor mounts the chat hidden.
    m.openGitGraph(project)
    try expect(settles { !m.showingCode && host.descendants(of: ComposerNSTextView.self).isEmpty }, "the graph is up")
    m.closeGitGraph()
    try expect(settles { m.editorMaximized && !host.descendants(of: ComposerNSTextView.self).isEmpty }, "back in the code")
    Snapshots.spin(0.3)
    try expect(settles { !chatHasKeyboard && window.firstResponder !== window }, "the chat behind it stays quiet: \(responder)")

    // The only chat that waits, beside the code that has the keyboard, is somewhere to go.
    m.toggleMaximizedEditor()
    dock.takeKeyboard()
    m.existingSession(chats[0].id)?.status = .needsInput
    try expect(m.nextAttentionThread == nil && m.canNavigate(.attention, from: .palette), "⇧⌘J is on")
    m.jumpToNextAttention()
    try expect(settles { chatHasKeyboard } && !m.canNavigate(.attention, from: .palette), "to its message box, and then off: \(responder)")
    m.existingSession(chats[0].id)?.status = .idle

    // Chats started from a maximized editor come into view.
    m.toggleMaximizedEditor()
    let started = m.createThread(in: project, agent: "claude")
    try expect(!m.editorMaximized && m.showingCode && m.watchedPane == started.id, "a chat just started is shown")
    m.switchProject(bare.id)
    m.newMarkdown()
    try expect(m.showingCode && m.chromeThread == nil, "code with no chat")
    m.openInspector(.diff)
    try expect(m.changesShown && m.workPlace?.cwd == bare.path && m.workPlace?.thread == nil, "project changes without a chat")
    m.toggleInspector(.diff)
    m.markdownDock?.expanded = true
    try expect(settles { !host.descendants(of: ComposerNSTextView.self).isEmpty }, "the new chat is mounted")
    m.openGitGraph(bare)
    _ = settles { host.descendants(of: ComposerNSTextView.self).isEmpty }
    m.closeGitGraph()
    try expect(settles { !host.descendants(of: ComposerNSTextView.self).isEmpty }, "and again, behind the editor")
    Snapshots.spin(0.3)
    try expect(settles { !chatHasKeyboard && window.firstResponder !== window }, "a hidden new chat takes no keys: \(responder)")
    m.openNewChat(in: bare)
    try expect(m.markdownDock?.expanded == false && settles { chatHasKeyboard }, "⌘N shows it, ready to type: \(responder)")

    // Remembered per checkout only while something works there.
    m.removeProject(project)
    try expect(m.changeModels[checkout.path] == nil && m.filePanelStates[checkout.path] == nil, "a project that is gone is forgotten")
    print("editor window: ok")
  }

  /// Marks "wrong" as an error, offers two names, and defines everything on line 2 of Defs.swift.
  private static let server = #"""
    import json, sys
    def send(m):
        b = json.dumps({"jsonrpc": "2.0", **m}).encode()
        sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(b) + b); sys.stdout.buffer.flush()
    def publish(uri, text):
        send({"method": "textDocument/publishDiagnostics", "params": {"uri": uri, "diagnostics": [
            {"range": {"start": {"line": i, "character": l.index("wrong")}, "end": {"line": i, "character": l.index("wrong") + 5}},
             "severity": 1, "message": "Cannot find 'wrong' in scope"} for i, l in enumerate(text.split("\n")) if "wrong" in l]}})
    while True:
        n = 0
        while True:
            l = sys.stdin.buffer.readline()
            if not l: sys.exit(0)
            if l == b"\r\n": break
            n = int(l.split(b":")[1])
        m = json.loads(sys.stdin.buffer.read(n)); method = m.get("method"); p = m.get("params", {})
        if method == "initialize":
            send({"id": m["id"], "result": {"capabilities": {"definitionProvider": True, "hoverProvider": True,
                "documentFormattingProvider": True, "completionProvider": {"triggerCharacters": ["."]}}}})
        elif method == "textDocument/didOpen": publish(p["textDocument"]["uri"], p["textDocument"]["text"])
        elif method == "textDocument/didChange": publish(p["textDocument"]["uri"], p["contentChanges"][0]["text"])
        elif method == "textDocument/completion":
            send({"id": m["id"], "result": [{"label": "helper(_ n: Int)", "filterText": "helper", "insertText": "helper(n)", "detail": "Int", "kind": 3},
                {"label": "helpless", "detail": "Bool", "kind": 6}, {"label": "other", "kind": 6}]})
        elif method == "textDocument/definition":
            uri = p["textDocument"]["uri"].rsplit("/", 1)[0] + "/Defs.swift"
            r = {"start": {"line": 1, "character": 0}, "end": {"line": 1, "character": 4}}
            send({"id": m["id"], "result": {"uri": uri, "range": r}})
        elif method == "textDocument/formatting":
            r = {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 0}}
            send({"id": m["id"], "result": [{"range": r, "newText": "// tidy\n"}]})
        elif "id" in m and method: send({"id": m["id"], "result": None})
    """#

  /// Errors, autocomplete, definitions and formatting in the mounted editor, from a stand-in
  /// server, or with `WALRUS_LSP_LIVE=1` from the Mac's own SourceKit-LSP.
  private static func checkIntelligence(
    _ m: AppModel, chat: ThreadInfo, checkout: URL, window: NSWindow, tmp: URL, shots: Snapshots.Renderer, live: Bool
  ) throws {
    func expect(_ ok: Bool, _ what: String) throws {
      if !ok { throw MarkdownSnapshots.Failure(description: (live ? "live: " : "") + what) }
    }
    func wait(_ what: String, _ done: () -> Bool) throws {
      try expect(Snapshots.wait(upTo: live ? 40 : 6, step: 0.03, until: done), what)
    }
    guard let python = Shell.which("python3") else { return print("editor intelligence: skipped, no python3") }
    let package = tmp.appendingPathComponent(live ? "app/Live" : "app/Tools"), sources = package.appendingPathComponent("Sources/Tools")
    try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
    try """
      // swift-tools-version:5.9
      import PackageDescription
      let package = Package(name: "Tools", targets: [.target(name: "Tools")])
      """.write(to: package.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    try "// Shared.\nfunc helper(_ n: Int) -> Int { n }\n".write(
      to: sources.appendingPathComponent("Defs.swift"), atomically: true, encoding: .utf8)
    let use = sources.appendingPathComponent("Use.swift")
    try "func use() {\n  _ = wrong\n  _ = helper(1)\n  \n}\n".write(to: use, atomically: true, encoding: .utf8)
    let script = tmp.appendingPathComponent("server.py")
    try server.write(to: script, atomically: true, encoding: .utf8)
    m.usesLanguageServers = true
    m.intelligentProjects = []
    defer { m.usesLanguageServers = false }
    m.languageServers.launcher = live ? { spec, _ in spec.launch() } : { _, _ in [python, script.path] }

    m.openPanelDocument(use.path, project: chat.projectID, from: chat.id)
    guard let doc = m.markdownDock?.selected else { throw MarkdownSnapshots.Failure(description: "no document") }
    let tv = doc.editor.text
    try wait("mounted") { tv.window === window && doc.loaded }
    // Nothing of the project's runs until the user says so.
    try wait("it is offered, not started") { if case .off = doc.languageStatus { true } else { false } }
    try expect(m.languageServers.running == 0, "no server before it is turned on")
    m.allowIntelligence(doc)
    try wait("the server is ready") { if case .ready = doc.languageStatus { true } else { false } }
    try wait("the error arrives") { doc.problems.contains { $0.message.contains("wrong") } && doc.editor.problemLines[2] == .error }
    let at = (tv.string as NSString).range(of: "wrong").location
    try expect(tv.layoutManager?.temporaryAttribute(.underlineStyle, atCharacterIndex: at, effectiveRange: nil) != nil, "it is underlined")

    // Typing a name offers it; Tab takes it. The list never takes the keyboard.
    window.makeFirstResponder(tv)
    let undo = doc.editor.undoManager(for: tv)!
    undo.groupsByEvent = false
    func event(_ body: () -> Void) {
      undo.beginUndoGrouping()
      body()
      undo.endUndoGrouping()
    }
    let blank = (tv.string as NSString).range(of: "  \n}").location + 2
    tv.setSelectedRange(NSRange(location: blank, length: 0))
    for c in "help" { event { tv.insertText(String(c), replacementRange: tv.selectedRange()) } }
    try wait("names are offered") { doc.editor.completion.shown && doc.editor.completion.items.first?.filter.hasPrefix("helper") == true }
    try expect(window.firstResponder === tv && !doc.editor.completion.items.contains { $0.label == "other" }, "only what matches")
    if !live {
      Snapshots.spin(0.2)
      if let content = window.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
        content.cacheDisplay(in: content.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: shots.dir.appendingPathComponent("editor-completion.png"))
      }
    }
    event { tv.insertTab(nil) }
    try expect(tv.string.contains("\n  helper(") && !doc.editor.completion.shown, "Tab takes the name: \(tv.string)")
    if !live { try expect((tv.string as NSString).substring(from: tv.selectedRange().location).hasPrefix("n)"), "the caret is inside the call") }
    undo.undo()

    // The pointer over a name finds it, and finds nothing where the Ask button lies on top.
    if !live, let layout = tv.layoutManager, let container = tv.textContainer {
      let name = (tv.string as NSString).range(of: "helper(1)").location + 2
      let glyph = layout.glyphIndexForCharacter(at: name)
      let box = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
      func over(_ point: NSPoint) -> Int? {
        NSEvent.mouseEvent(
          with: .mouseMoved, location: tv.convert(point, to: nil), modifierFlags: [], timestamp: 0,
          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0).flatMap(tv.hovered)
      }
      let origin = tv.textContainerOrigin
      try expect(over(NSPoint(x: box.midX + origin.x, y: box.midY + origin.y)) == name, "hover finds the name under the pointer")
    }

    // The list belongs to its word: with the caret elsewhere, Return is only Return.
    if !live {
      let before = tv.string
      event { tv.insertText("h", replacementRange: tv.selectedRange()) }
      try wait("offered again") { doc.editor.completion.shown }
      tv.moveLeft(nil)
      try expect(!doc.editor.completion.shown, "moving the caret closes the list")
      undo.undo()
      try expect(tv.string == before, "as it was")
    }

    // Not in a comment, where Return has to stay Return.
    if !live {
      tv.setSelectedRange(NSRange(location: 0, length: 0))
      event { tv.insertText("// ", replacementRange: tv.selectedRange()) }
      event { tv.insertText("h", replacementRange: tv.selectedRange()) }
      Snapshots.spin(0.5)
      try expect(!doc.editor.completion.shown, "nothing is offered in a comment")
      doc.text = try String(contentsOf: use, encoding: .utf8)
      doc.editor.update(wraps: false)
    }

    // To the definition and back.
    let call = (tv.string as NSString).range(of: "helper(1)").location
    tv.setSelectedRange(NSRange(location: call + 2, length: 0))
    doc.editor.goToDefinition()
    try wait("the definition opens") { m.markdownDock?.selected?.title == "Defs.swift" }
    try wait("at its line") { m.markdownDock?.selected?.caret.lines == 2...2 }
    m.goBackInEditor()
    try wait("and back") { m.markdownDock?.selected === doc && tv.window === window && doc.caret.lines == 3...3 }

    // A problem goes to an agent as a filled-in question, unsent.
    // A real server reports none for a moment after each edit, while it looks again.
    try wait("the error is back") { doc.problems.contains { $0.message.contains("wrong") } }
    guard let problem = doc.problems.first(where: { $0.message.contains("wrong") }) else {
      throw MarkdownSnapshots.Failure(description: "problem gone")
    }
    doc.editor.fixWithAgent(problem)
    try expect(doc.asking && doc.askText.hasPrefix("Fix this error: ") && doc.caret == EditorCaret(lines: 2...2, selected: true), "Fix with Agent")
    if !live {
      shots.shot("editor-problem", CGSize(width: 700, height: 420), settle: 0.8) {
        MarkdownPanel(dock: m.markdownDock!, mode: .push, width: 700, viewport: 1280, liveFraction: .constant(nil))
      }
      shots.shot("editor-hover", CGSize(width: 460, height: 190), settle: 0.4) {
        HoverCard(problems: [problem], text: "```swift\nfunc helper(_ n: Int) -> Int\n```\nReturns `n`.") { _ in }
      }
      m.openPanelDocument(use.path, project: chat.projectID, from: chat.id)
      try wait("mounted again") { tv.window === window }
      undo.groupsByEvent = true  // the answer arrives later, as it does in the app
      doc.editor.format()
      try wait("formatting applies") { tv.string.hasPrefix("// tidy\n") && doc.isDirty }
      // Trust in a project doesn't reach a repository beside it.
      let stranger = tmp.appendingPathComponent("stranger")
      try FileManager.default.createDirectory(at: stranger, withIntermediateDirectories: true)
      try "".write(to: stranger.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
      try "let a = 1\n".write(to: stranger.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
      let running = m.languageServers.running
      m.openPanelDocument(stranger.appendingPathComponent("a.swift").path, project: chat.projectID)
      guard let foreign = m.markdownDock?.selected else { throw MarkdownSnapshots.Failure(description: "no foreign file") }
      try wait("foreign file shown") { foreign.loaded && foreign.editor.text.window === window }
      Snapshots.spin(0.5)
      try expect(foreign.languageStatus == .none && m.languageServers.running == running, "no server for a file outside the project")
      m.removeMarkdown(foreign, from: m.markdownDock!)
      m.openPanelDocument(use.path, project: chat.projectID, from: chat.id)
      try wait("back on the project's file") { tv.window === window }
      // Removing the worktree stops what works in it.
      m.languageServers.stop(in: checkout.path)
      try expect(m.languageServers.running == 0 && doc.problems.isEmpty && doc.languageStatus == .none, "stopped with its folder")
      m.languageServers.launcher = { _, _ in nil }
      Task { await m.attachLanguageServer(doc) }
      Snapshots.wait(upTo: 3, step: 0.03) { if case .missing = doc.languageStatus { true } else { false } }
      guard case .missing = doc.languageStatus else {
        throw MarkdownSnapshots.Failure(description: "a missing server is explained: \(doc.languageStatus), \(m.languageServers.running) running, trusted \(m.allowsIntelligence(doc))")
      }
    }
    m.languageServers.stopAll()
    doc.asking = false
    doc.askText = ""
    print("editor intelligence\(live ? ", SourceKit-LSP" : ""): ok")
  }

  /// Tabs come back unread, in order, on the line they were left, and a deleted one goes quietly.
  private static func checkTabs(_ m: AppModel, tmp: URL) throws {
    func expect(_ ok: Bool, _ what: String) throws { if !ok { throw MarkdownSnapshots.Failure(description: what) } }
    guard let id = m.projects.first?.id, let dock = m.markdownDock, let doc = dock.selected else { return }
    doc.editor.reveal(line: 3)
    let saved = EditorTabs.decode(EditorTabs.encode(m.editorTabs)!)
    try expect(saved[id]?.tabs.count == dock.docs.count && saved[id]?.tabs.first { $0.path == doc.url?.path }?.line == 3, "tabs are saved")
    var tabs = saved[id]!
    tabs.tabs.append(.init(path: tmp.appendingPathComponent("gone.swift").path))
    let next = Snapshots.scratchModel(in: tmp, prefix: "next-")
    next.projects = m.projects
    next.threads = m.threads
    next.selection = m.selection
    next.restoreEditorTabs([id: tabs, UUID(): tabs])
    guard let back = next.markdownDock, let first = back.selected else { throw MarkdownSnapshots.Failure(description: "no tabs back") }
    try expect(next.markdownDocks.count == 1 && back.isShown && first.title == doc.title && back.docs.allSatisfy { !$0.loaded }, "restored, unread")
    try expect(next.editorTabs[id] == tabs, "saving again before reading loses nothing")
    let size = CGSize(width: 700, height: 400)
    let host = NSHostingView(rootView: MarkdownPanel(dock: back, mode: .push, width: 700, viewport: 1280, liveFraction: .constant(nil))
      .environment(next).frame(width: size.width, height: size.height))
    let window = Snapshots.hiddenWindow(host, size: size)
    defer {
      window.contentView = nil
      window.close()
      for open in back.docs { open.close() }
    }
    try expect(Snapshots.wait(upTo: 6, step: 0.03) { first.loaded && first.caret.lines == 3...3 }, "shown on its line: \(first.caret)")
    back.selectedID = back.docs.last?.id
    try expect(Snapshots.wait(upTo: 6, step: 0.03) { back.docs.count == tabs.tabs.count - 1 }, "a deleted file's tab goes")
    print("editor tabs: ok")
  }

  /// The whole window in the layouts people work in: one chat, a pair and a quartet, with the
  /// editor open and with Files beside it, at a laptop's size.
  static func layouts(_ r: Snapshots.Renderer) {
    let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("walrus-editor-layouts-\(UUID().uuidString)")
    let checkout = tmp.appendingPathComponent("walrus")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let files = ["Sources/App/Measure.swift", "Sources/App/Main.swift", "Sources/Core/Store.swift", "Tests/StoreTests.swift", "README.md"]
    for file in files {
      let url = checkout.appendingPathComponent(file)
      try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? committed.write(to: url, atomically: true, encoding: .utf8)
    }
    for args in [["init", "-q"], ["add", "."], ["-c", "user.name=T", "-c", "user.email=t@example.com",
      "-c", "commit.gpgSign=false", "commit", "-qm", "one"]]
    { _ = Shell.run(["git", "-C", checkout.path] + args) }
    // Work in progress, for the Changes tab.
    try? committed.replacingOccurrences(of: "    var best = 0\n", with: "    var best = 0  // columns\n    var seen = 0\n")
      .replacingOccurrences(of: "// One per window.\n", with: "")
      .write(to: checkout.appendingPathComponent(files[0]), atomically: true, encoding: .utf8)
    try? "# Store\n\nWhat it keeps, and for how long.\n".write(
      to: checkout.appendingPathComponent("Docs.md"), atomically: true, encoding: .utf8)
    let git = ChromeGitMonitor()
    git.preview(
      cwd: checkout.path, summary: Git.statusRaw(checkout.path).map { GitSyncSummary(Git.parseStatus($0)) }, pr: nil)
    let project = Project(name: "walrus", path: checkout.path)
    let titles = [("claude", "Tidy the table layout"), ("codex", "Migration tests"), ("agy", "Release notes"), ("claude", "Audit file watchers")]
    let chats = titles.map { ThreadInfo(projectID: project.id, agent: $0.0, title: $0.1, cwd: checkout.path, branch: "main") }
    for panes in [1, 2, 4] {
      for withFiles in [false, true] {
        let m = Snapshots.scratchModel(in: tmp, prefix: "\(panes)\(withFiles)-")
        m.projects = [project]
        m.threads = chats
        m.selection = chats[0].id
        for chat in chats { _ = m.session(for: chat, cachedItems: Array(DemoData.items.prefix(4))) }
        if panes > 1 { m.placeThread(chats[1].id, beside: chats[0].id, edge: .trailing) }
        if panes > 2 {
          m.placeThread(chats[2].id, beside: chats[0].id, edge: .bottom)
          m.placeThread(chats[3].id, beside: chats[1].id, edge: .bottom)
        }
        m.activatePane(chats[0].id)
        for file in files.prefix(3) { m.openFile(file, in: chats[0].id) }
        m.codeShowsFiles = withFiles
        Snapshots.Renderer(dir: r.dir, model: m).shot(
          "layout-\(panes)\(withFiles ? "-files" : "")", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
        if panes == 1, withFiles {
          glass(r, m, git)
          FilesSnapshots.checkoutLayouts(r, m, project: project, chats: chats)
        }
        if panes == 4, !withFiles {
          let shots = Snapshots.Renderer(dir: r.dir, model: m)
          // One of the others wants an answer while you are in the code.
          m.existingSession(chats[1].id)?.status = .needsInput
          m.existingSession(chats[2].id)?.status = .working
          m.attention = 1
          m.running = 1
          shots.shot("layout-small", CGSize(width: 1000, height: 640), settle: 0.7) { RootView(git: git) }
          m.codeShowsFiles = true
          m.columnPeek = true
          shots.shot("layout-small-peek", CGSize(width: 1000, height: 640), settle: 0.7) { RootView(git: git) }
          m.columnPeek = false
          m.openInspector(.diff)
          shots.shot("layout-changes-small", CGSize(width: 1000, height: 640), settle: 1.2) { RootView(git: git) }
          shots.shot("layout-changes", CGSize(width: 1440, height: 860), settle: 1.2) { RootView(git: git) }
          m.toggleMaximizedEditor()
          shots.shot("layout-changes-maximized", CGSize(width: 1440, height: 860), settle: 1.2) { RootView(git: git) }
          m.toggleInspector(.diff)
          shots.shot("layout-maximized", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
          m.toggleMaximizedEditor()
          m.codeShowsFiles = false
          m.markdownDock?.selected?.text += "// edited\n"
          m.toggleMarkdownPanel()
          shots.shot("layout-agents", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
          for doc in m.markdownDock?.docs ?? [] {
            if let dock = m.markdownDock { m.removeMarkdown(doc, from: dock) }
          }
          m.showCode()
          shots.shot("layout-empty", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
          m.openFile("README.md", in: chats[0].id)
          m.showDiff = false
          shots.shot("layout-document", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
        }
        for doc in m.markdownDock?.docs ?? [] { doc.close() }
      }
    }
  }

  /// Code view with its files in a glass theme, where the column is a floating card.
  private static func glass(_ r: Snapshots.Renderer, _ m: AppModel, _ git: ChromeGitMonitor) {
    let before = m.config
    defer { m.config = before }
    guard let theme = ThemePalette.all.first(where: \.isGlass) else { return }
    m.config.appearance = theme.id
    m.config.accentHex = theme.accentHex
    Snapshots.Renderer(dir: r.dir, model: m).shot(
      "layout-glass", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
  }
}

@MainActor
enum LayoutSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) { EditorSnapshots.layouts(r) }
}
