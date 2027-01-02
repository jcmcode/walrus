import AppKit
import SwiftUI
import UniformTypeIdentifiers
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
    let tmp = Snapshots.tempDirectory("editor")
    let checkout = tmp.appendingPathComponent("app")
    let source = checkout.appendingPathComponent("Sources/Measure.swift")
    do {
      try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
      try committed.write(to: source, atomically: true, encoding: .utf8)
      try "{\n  \"name\": \"app\"\n}\n".write(
        to: checkout.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
      for args in [["init", "-q"], ["add", "."], ["commit", "-qm", "one"]] {
        try Snapshots.git(checkout.path, args)
      }
      try committed.replacingOccurrences(of: "    var best = 0\n", with: "    var best = 0  // columns\n    var seen = 0\n")
        .replacingOccurrences(of: "// One per window.\n", with: "")
        .write(to: source, atomically: true, encoding: .utf8)
      try run(r, tmp: tmp, checkout: checkout, source: source)
      print("editor: ok")
    } catch { Snapshots.fail("editor: \(error)") }
  }

  /// The workspace with the editor beside it, as the window docks them.
  private static func dockedWorkspace(_ m: AppModel) -> some View {
    MarkdownDockHost(root: m.workspace.root) { WorkspaceView(root: m.workspace.root!) }
  }

  private static func run(_ r: Snapshots.Renderer, tmp: URL, checkout: URL, source: URL) throws {
    let expect = Snapshots.requirement()
    func wait(_ what: String, _ done: () -> Bool) throws {
      try expect(Snapshots.wait(upTo: 6, step: 0.03, until: done), what)
    }

    let project = Project(name: "app", path: checkout.path)
    let chat = ThreadInfo(projectID: project.id, agent: "claude", title: "Tidy the table layout", cwd: checkout.path, branch: "main")
    let elsewhere = ThreadInfo(
      projectID: project.id, agent: "codex", title: "Another worktree", cwd: tmp.appendingPathComponent("other").path)
    let m = Snapshots.scratchModel(in: tmp)
    m.stage([project], [chat, elsewhere])
    // Isolated runs must not start an agent: this one exits at once.
    let session = m.session(for: chat, cachedItems: [])
    session.updateSpec(AgentSpec(id: "claude", name: "Claude", command: ["/usr/bin/false"]))
    session.items = [
      ChatItem(kind: .user, text: "Track how many rows were measured."),
      ChatItem(kind: .assistant, text: "I started in `Sources/Measure.swift:8`: `widest()` now has a counter."),
    ]

    // A link in chat opens the file beside it, at its line.
    m.openInCode("Sources/Measure.swift:8", in: chat.id)
    guard let dock = m.markdownDock, let doc = dock.selected else { throw Snapshots.Failure(description: "no editor") }
    try expect(doc.isCode && doc.mode == .edit && dock.isShown && doc.lineJump?.line == 8, "code opens in the editor at the line")
    let editor = doc.editor, tv = editor.text

    let size = CGSize(width: 1280, height: 760)
    let (window, host) = Snapshots.mount(
      dockedWorkspace(m).environment(\.colorScheme, Theme.isLight ? .light : .dark), m, size: size)
    defer { window.discard() }
    try wait("the editor is mounted with the text") { tv.window === window && tv.string == doc.text && !doc.text.isEmpty }
    try wait("the caret is on the linked line") { doc.caret.lines == 8...8 && tv.highlightedLine == 8 }
    try wait("marks against HEAD") { doc.changes.map(\.kind) == [.modified, .deleted] }
    try expect(doc.changes[0].new == 7..<9 && doc.changes[0].old == 7..<8, "mark covers the changed lines: \(doc.changes)")
    let whole = (tv.string as NSString).range(of: "return")
    let color = tv.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: whole.location, effectiveRange: nil)
    try expect(color != nil, "keywords are colored")

    let undo = editor.undoManager(for: tv)!
    undo.groupsByEvent = false
    func press(_ chars: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
      guard let e = Snapshots.keyDown(chars, code: code, flags, in: window) else { return }
      undo.grouped { if flags.contains(.command) { _ = tv.performKeyEquivalent(with: e) } else { tv.keyDown(with: e) } }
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
    undo.grouped { tv.insertText("seen += 1", replacementRange: tv.selectedRange()) }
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
    m.openInCode("package.json", in: checkout.path)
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
    undo.grouped { editor.revert(doc.changes[0]) }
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
      shots.shot(name, size, settle: 0.8) { dockedWorkspace(m) }
    }
    shot("editor-beside-chat")
    shots.shot("editor-ask", CGSize(width: 620, height: 170), settle: 0.4) { EditorAskCard(doc: doc, host: doc.editor) {} }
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
    guard let live = dock.selected else { throw Snapshots.Failure(description: "no document") }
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
    try checkFilesSide(tmp: tmp, checkout: checkout)
    try checkPanes(tmp: tmp, checkout: checkout, shots: r)
    try checkSettings(tmp: tmp, checkout: checkout)

    // Typing in a long file: the main thread's share of one key, with the panel mounted.
    let long = checkout.appendingPathComponent("Long.swift")
    try (0..<20_000).map { "  let value\($0) = \($0)  // row" }.joined(separator: "\n").write(to: long, atomically: true, encoding: .utf8)
    m.openInCode("Long.swift:15000", in: chat.id)
    guard let big = dock.selected else { throw Snapshots.Failure(description: "long file") }
    try wait("the long file is at its line") { big.editor.text.window === window && big.caret.lines == 15_000...15_000 }
    Snapshots.spin(0.5)
    window.makeFirstResponder(big.editor.text)
    func type(_ what: String) {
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
      print(String(format: "editor typing, 20,000 lines\(what): %.1f ms a key, slowest %.1f", ms(total) / 20, ms(slowest)))
    }
    type("")
    dock.expanded = true  // room for two
    dock.split(.trailing)
    try wait("the long file is in both panes") { big.editors.count == 2 && big.editors.allSatisfy { $0.text.window === window } }
    try wait("the new pane has the keyboard") { window.firstResponder === big.editor.text }
    Snapshots.spin(0.5)
    type(" in two panes")
    session.cancel()
    for open in dock.docs { open.close() }
  }

  /// A model on a store of its own with the checkout as its project and a chat for each of
  /// `agents`, named after it, with a session unless `sessions` is false.
  private static func model(
    _ tmp: URL, _ checkout: URL, _ name: String, agents: [String] = ["claude"], suffix: String = "",
    sessions: Bool = true
  ) -> (m: AppModel, project: Project, chats: [ThreadInfo]) {
    let project = Project(name: "app", path: checkout.path)
    let chats = agents.map { ThreadInfo(projectID: project.id, agent: $0, title: $0 + suffix, cwd: checkout.path) }
    let m = Snapshots.scratchModel(in: tmp, prefix: name + "-")
    m.stage([project], chats)
    if sessions { for chat in chats { _ = m.session(for: chat, cachedItems: []) } }
    return (m, project, chats)
  }

  /// `view` mounted at `size`; `close` takes it down with the files opened in it.
  private static func editorWindow(
    _ view: some View, _ m: AppModel, _ size: CGSize
  ) -> (window: NSWindow, host: NSView, close: () -> Void) {
    let (window, host) = Snapshots.mount(view, m, size: size)
    return (window, host, {
      window.discard()
      for doc in m.markdownDocks.values.flatMap(\.docs) { doc.close() }
    })
  }

  /// The editor's panel on its own, `width` wide in a window of `viewport`.
  private static func panel(
    _ dock: MarkdownDock, _ mode: MarkdownDockGeometry.Mode, _ width: CGFloat, viewport: CGFloat = 1280
  ) -> MarkdownPanel {
    MarkdownPanel(dock: dock, mode: mode, width: width, viewport: viewport, liveFraction: .constant(nil))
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
    let expect = Snapshots.requirement("ask: ")
    func settles(_ done: () -> Bool) -> Bool { Snapshots.wait(upTo: 5, step: 0.03, until: done) }
    let (m, project, chats) = model(tmp, checkout, "ask", agents: ["claude", "codex"], suffix: " chat", sessions: false)
    // Isolated runs must not start an agent: these exit at once.
    m.config.agents = m.config.agents.map { agent in
      var agent = agent
      agent.command = ["/usr/bin/false"]
      return agent
    }
    for chat in chats { _ = m.session(for: chat, cachedItems: []) }
    /// Bubbles only: one that waits for the agent is in `queued` as well.
    func asked(_ id: UUID) -> [String] {
      m.existingSession(id)?.items.filter { $0.kind == .user }.map(\.text) ?? []
    }
    try (0..<120).map { "let value\($0) = other\($0)" }.joined(separator: "\n")
      .write(to: checkout.appendingPathComponent("Ask.swift"), atomically: true, encoding: .utf8)
    m.openInCode("Ask.swift:10", in: chats[0].id)
    guard let dock = m.markdownDock, let doc = dock.selected else { throw Snapshots.Failure(description: "ask: no editor") }
    let size = CGSize(width: 1280, height: 760)
    let (window, host, close) = editorWindow(
      LiveWorkspace().environment(\.colorScheme, Theme.isLight ? .light : .dark), m, size)
    defer { close() }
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
      throw Snapshots.Failure(description: "ask: no card")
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
    if case .failed? = outcome {} else { throw Snapshots.Failure(description: "ask: not refused: \(String(describing: outcome))") }
    try expect((m.drafts[chats[0].id] ?? "").isEmpty, "nor left in a box nobody sees")
    m.threads[away].terminalHandoff = nil

    // ⌘⏎ starts another agent in the same checkout, named after the question.
    try open("other8")
    type("Explain this value")
    try expect(settles { doc.askText == "Explain this value" }, "typed")
    let known = Set(m.threads.map(\.id))
    guard let field = window.firstResponder as? NSTextView, field.string.hasSuffix("e"), let question = card,
      let command = Snapshots.keyDown("\r", code: 36, .command, in: window)
    else { throw Snapshots.Failure(description: "ask: missing question field") }
    field.setMarkedText("e", selectedRange: NSRange(location: 1, length: 0),
      replacementRange: NSRange(location: field.string.utf16.count - 1, length: 1))
    _ = question.performKeyEquivalent(with: command)
    try expect(field.hasMarkedText() && doc.asking && !doc.askWorking && m.threads.count == known.count,
      "⌘⏎ waits for the question's input method")
    field.unmarkText()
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
    m.bringForward(chats[0].id, focus: false)
    try expect(m.quietPane == nil, "nothing is mounted to keep quiet")
    m.quietPane = chats[0].id
    m.selection = chats[0].id
    try expect(m.quietPane == nil && m.showingWorkspace, "picking a chat ends it")
    m.bringForward(new.id, focus: false)

    // Another tab and back with a question open: typing goes on in it, never into the file.
    try open("other8")
    type("Half a")
    m.openInCode("package.json", in: checkout.path)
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
    Snapshots.spin(0.2)  // it puts the caret after the text last
    doc.writeBlocker = nil
    doc.text = before
    key("\u{1b}", 53)
    try expect(settles { !doc.asking && doc.askError == nil }, "closed: \(doc.asking), \(doc.askError ?? "-"), \(String(describing: window.firstResponder))")

    // Clicking the code with nothing typed puts it away; with a question it stays.
    try open("other8")
    doc.askText = "half"
    doc.editor.ask.codeClicked()
    try expect(doc.asking, "a question keeps it open")
    doc.askText = ""
    doc.editor.ask.codeClicked()
    try expect(!doc.asking, "nothing typed: it goes")

    try checkAskPanes(m, dock, doc, host: host, window: window, shots: r)

    // Pictures: the button by a selection, and the card in a narrow editor low in the file.
    tv.setSelectedRange((tv.string as NSString).range(of: "value8 = other8"))
    let shots = Snapshots.Renderer(dir: r.dir, model: m)
    func picture(_ name: String, _ width: CGFloat) {
      shots.shot(name, CGSize(width: width, height: 420), settle: 0.8) { panel(dock, .push, width) }
    }
    picture("editor-ask-button", 760)
    tv.setSelectedRange((tv.string as NSString).range(of: "other11"))
    m.drafts[new.id] = "Also,"
    doc.askText = "Is this still used anywhere? If nothing reads it, remove it and whatever only it needed."
    doc.asking = true
    picture("editor-ask-narrow", 340)
    doc.asking = false

    // A worktree inside the project's folder is not the project's own chats' to work on.
    let inner = checkout.appendingPathComponent("trees/fix")
    try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
    try "let a = 1\n".write(to: inner.appendingPathComponent("In.swift"), atomically: true, encoding: .utf8)
    let tree = ThreadInfo(projectID: project.id, agent: "claude", title: "fix", cwd: inner.path, branch: "fix", isWorktree: true,
      worktreePath: inner.path)
    m.threads.append(tree)
    m.openInCode("In.swift", in: tree.id)
    guard let nested = dock.selected else { return }
    try expect(nested.title == "In.swift" && m.editorTargets(nested).map(\.id) == [tree.id], "only the worktree's own chat")
    for chat in m.threads { m.existingSession(chat.id)?.cancel() }
    print("editor ask: ok")
  }

  /// The card in a split editor: one file in two panes is asked about in one of them.
  private static func checkAskPanes(
    _ m: AppModel, _ dock: MarkdownDock, _ doc: MarkdownDocument, host: NSView, window: NSWindow, shots r: Snapshots.Renderer
  ) throws {
    let expect = Snapshots.requirement("ask panes: ")
    func settles(_ done: () -> Bool) -> Bool { host.settles(upTo: 8, done) }
    func inside(_ view: NSView) -> Bool { (window.firstResponder as? NSView)?.isDescendant(of: view) == true }
    if !m.codeHidesPanes { m.toggleChatBesideEditor() }  // room for two
    let left = dock.panes.focused
    dock.split(.trailing)
    let right = dock.panes.focused
    let a = doc.editor(in: left), b = doc.editor(in: right)
    try expect(left != right && settles { a.text.window === window && b.text.window === window && window.firstResponder === b.text }, "two panes")
    func select(_ host: CodeEditorHost, _ what: String) {
      window.makeFirstResponder(host.text)
      host.text.setSelectedRange((host.text.string as NSString).range(of: what))
    }
    select(a, "other8")
    dock.focusPane(left)
    select(b, "other20")
    dock.focusPane(right)
    b.askAgent()
    try expect(settles { b.ask.isOpen && b.ask.cardHasKeyboard } && !a.ask.isOpen, "one card, where it was asked for")
    try expect(b.scroll.superview!.bounds.contains(b.ask.frame), "inside its pane: \(b.ask.frame)")
    let shots = Snapshots.Renderer(dir: r.dir, model: m)

    // Back in the other pane: the card stays with its own lines, and leaves the keyboard alone.
    doc.askText = "Which one?"
    dock.focusPane(left)
    window.makeFirstResponder(a.text)
    Snapshots.spin(0.2)
    try expect(b.ask.isOpen && !a.ask.isOpen && window.firstResponder === a.text,
      "it stays in its pane: \(a.ask.isOpen), \(b.ask.isOpen), \(String(describing: window.firstResponder))")
    a.ask.codeClicked()
    try expect(doc.asking, "clicks in the other pane are not its business")
    let told = m.editorSelection(doc, for: m.workPlace?.cwd ?? "", in: b)
    try expect(told?.lines == 21...21 && told?.exact == "other20", "it is about its own pane: \(String(describing: told))")

    // A problem clicked in the pane that isn't in use is about that pane's lines.
    doc.asking = false
    let place = LSPPosition(line: 30, character: 4)
    let problem = EditorProblem(range: LSPRange(start: place, end: place), severity: .error, message: "odd")
    _ = settles { !b.ask.isOpen }
    b.explainWithAgent(problem)
    let id = m.askTarget(doc)
    guard case .chat(let asked)? = id else { throw Snapshots.Failure(description: "ask panes: nobody to ask") }
    func said() -> String { m.existingSession(asked).map { $0.items.filter { $0.kind == .user }.map(\.text) + $0.queued }?.joined() ?? "" }
    try expect(settles { said().contains("Ask.swift:31\n") && said().contains("odd") } && dock.panes.focused == left, "explained: \(said().suffix(200))")
    try expect(settles { !doc.askWorking }, "delivered")  // and only then is its chat shown
    if !m.codeHidesPanes { m.toggleChatBesideEditor() }
    try expect(settles { b.text.window === window && a.text.window === window }, "two panes again")
    dock.focusPane(left)
    b.fixWithAgent(problem)
    try expect(settles { b.ask.isOpen && b.ask.cardHasKeyboard } && !a.ask.isOpen && dock.panes.focused == right
      && b.shown.caret.lines == 31...31, "the fix is asked for there")
    doc.askText = "Which one?"
    dock.focusPane(left)
    window.makeFirstResponder(a.text)

    // An editor too small for two panes shows the one in use. When there is room again the card is
    // back, and typing goes on where it was.
    dock.widthFraction = 0.35
    m.toggleChatBesideEditor()
    try expect(settles { b.text.window == nil && a.text.window === window }, "one pane")
    m.toggleChatBesideEditor()
    dock.widthFraction = nil
    try expect(settles { b.text.window === window && b.ask.isOpen && a.text.window === window }, "it comes back")
    a.takeKeyboard()
    Snapshots.spin(0.4)
    try expect(window.firstResponder === a.text, "without the keyboard: \(String(describing: window.firstResponder))")

    // Another tab in its pane puts it away with the file; its pane closed, it goes on in the other.
    dock.focusPane(right)
    let cwd = m.workPlace?.cwd ?? ""
    try "let other = 1\n".write(toFile: cwd + "/AskOther.swift", atomically: true, encoding: .utf8)
    m.openInCode("AskOther.swift", in: cwd)
    try expect(settles { b.text.window == nil } && !a.ask.isOpen, "it goes with its tab, not to the other pane")
    dock.select(doc.id, in: right)
    try expect(settles { b.text.window === window && b.ask.isOpen }, "and comes with it")
    func transferQuestion(from pane: UUID, editor old: CodeEditorHost) throws {
      dock.dissolvePane(pane)
      let moved = settles { a.ask.isOpen && !old.ask.isOpen && old.text.window == nil }
      try expect(moved && doc.askText == "Which one?",
        "its pane closed: the question goes on in the other (open \(a.ask.isOpen), retired \(old.ask.isOpen), "
          + "asking \(doc.asking), text \(doc.askText.debugDescription), old mounted \(old.text.window != nil))")
    }
    try transferQuestion(from: right, editor: b)
    // A quick split and close can leave a card with queued layout and focus work.
    for _ in 0..<6 {
      dock.split(.trailing)
      let next = dock.panes.focused, sibling = doc.editor(in: next)
      try expect(settles { sibling.text.window === window }, "the new split mounts")
      sibling.askAgent()
      try expect(settles { sibling.ask.isOpen && !a.ask.isOpen }, "the question moves into the new split")
      try transferQuestion(from: next, editor: sibling)
    }
    doc.asking = false
    doc.askText = ""
    try expect(settles { !a.ask.isOpen }, "closed")

    // Pictures: at the edge of a split, and in a window of 1000 points.
    dock.split(.trailing)
    let second = dock.panes.focused, c = doc.editor(in: second)
    try expect(settles { c.text.window === window }, "split again")
    select(c, "value8 = other8")
    c.askAgent()
    try expect(settles { c.ask.isOpen && c.ask.cardHasKeyboard }, "asked again")
    for (name, width, height) in [
      ("editor-ask-panes", 1100.0, 420.0), ("editor-ask-panes-narrow", 520, 420), ("editor-ask-panes-short", 520, 190),
    ] {
      shots.shot(name, CGSize(width: width, height: height), settle: 0.8) { panel(dock, .cover, width, viewport: width) }
    }
    doc.asking = false
    dock.dissolvePane(second)
    if m.codeHidesPanes { m.toggleChatBesideEditor() }
    // A picture took the text views along; another tab and back mounts them here.
    m.openInCode("package.json", in: m.workPlace?.cwd ?? "")
    _ = settles { doc.editor.text.window !== window }
    dock.selectedID = doc.id
    try expect(settles { doc.editor.text.window === window }, "back to one")
    print("editor ask panes: ok")
  }

  /// Send each key in the navigation command's own turn, before any queued focus requests.
  private static func checkCodeHandoff(
    _ m: AppModel, dock: MarkdownDock, chat: UUID, window: NSWindow, host: NSView
  ) throws {
    let expect = Snapshots.requirement("code to chat: ")
    let restore = TerminalModeSnapshots.asMainWindow(window, for: m)
    defer { restore() }
    guard let doc = dock.selected else { throw Snapshots.Failure(description: "no file") }
    let code = doc.editor.text
    try expect(host.settles {
      code.window === window && code.string.hasPrefix("{") && m.composerPeers.editor(for: chat, in: window)?.canReceiveInput == true
    }, "the file and chat are both visible")
    guard let composer = m.composerPeers.editor(for: chat, in: window) else {
      throw Snapshots.Failure(description: "missing adjacent chat")
    }
    let file = code.string, draft = composer.string
    composer.setSelectedRange(NSRange(location: draft.utf16.count, length: 0))
    m.focusPane(chat)
    try expect(host.settles { window.firstResponder === composer }, "starting in the chat")
    let sheet = Snapshots.beginCheckSheet(in: window)
    dock.takeKeyboard()
    Snapshots.spin(0.2)
    let waited = window.firstResponder !== code
    window.endSheet(sheet)
    try expect(waited && host.settles { window.firstResponder === code }, "the file waits for its sheet to close")
    code.setMarkedText("{", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 1))
    if let indent = Snapshots.keyDown("]", code: 30, .command, in: window) { _ = code.performKeyEquivalent(with: indent) }
    m.focusPane(chat)
    try expect(window.firstResponder === code && code.hasMarkedText() && code.string == file,
      "neither indent nor the immediate handoff interrupts composition")
    code.unmarkText()

    dock.focused = true
    try expect(m.findInEditor(), "Find requested in the file")
    doc.editor.askAgent()
    m.focusPane(chat)
    window.press("x", code: 7)
    try expect(window.firstResponder === composer && m.drafts[chat] == draft + "x" && code.string == file,
      "the first key after switching panes reaches the draft")
    try expect(host.settles { doc.editor.ask.isOpen && doc.askServed == doc.askRequests }, "the question opened")
    Snapshots.spin(0.15)
    try expect(window.firstResponder === composer && !doc.editor.scroll.isFindBarVisible,
      "a delayed Find or question leaves the chat focused")
    doc.asking = false

    dock.focused = true
    try expect(window.makeFirstResponder(code), "back in the file")
    m.hideMarkdownPanel()
    window.press("y", code: 16)
    try expect(window.firstResponder === composer && m.drafts[chat] == draft + "xy" && code.string == file,
      "the first key after hiding Code reaches the draft")
  }

  /// Agents and Code are two views of one workspace: the split survives the trip, one chat is
  /// beside the code and it can be changed, and the others count as out of sight.
  private static func checkViews(tmp: URL, checkout: URL) throws {
    let expect = Snapshots.requirement("views: ")
    let (m, _, chats) = model(tmp, checkout, "views", agents: ["claude", "codex", "agy"])
    m.placeThread(chats[1].id, beside: chats[0].id, edge: .trailing)
    m.placeThread(chats[2].id, beside: chats[1].id, edge: .bottom)
    m.activatePane(chats[0].id)
    let split = m.workspace.root
    let size = CGSize(width: 1100, height: 700)
    let host = NSHostingView(rootView: dockedWorkspace(m).environment(m).frame(width: size.width, height: size.height))
    let window = Snapshots.hiddenWindow(host, size: size)
    defer {
      window.discard()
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

    m.openInCode("package.json", in: chats[0].id)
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
    guard let dock = m.markdownDock else { throw Snapshots.Failure(description: "no dock") }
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
    // Let an already queued editor handoff run behind the palette. Its toolbar or
    // code view would previously take typing from the newer field.
    dock.takeKeyboard()
    host.layoutSubtreeIfNeeded()
    m.showPalette = true
    Snapshots.spin(0.2)
    try expect(window.firstResponder === typing, "late editor focus leaves the palette's field alone")
    m.showPalette = false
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
    try expect(dock.expanded && m.showTerminal, "the terminal panel opens under the editor, without the chat")
    m.toggleTerminalFill()
    try expect(m.terminalFillsContent && m.enlargeTitle == "Restore Terminal Panel" && settle(Set(chats.map(\.id))), "over everything")
    m.openInCode("package.json", in: chats[2].id)
    try expect(!m.terminalFillsContent && m.showTerminal, "a file asked for is shown")
    m.showTerminal = false
    // The smallest window the app has: the column gives way, never the chat or the view.
    m.windowWidth = 880
    dock.expanded = true
    m.focusPane(chats[0].id)
    try expect(m.showingCode && !dock.expanded && !m.columnShown && dock.docs.count == 1, "a hidden chat picked in a small window is beside the code")
    m.windowWidth = 0
    try checkCodeHandoff(m, dock: dock, chat: chats[0].id, window: window, host: host)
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
    host.rootView = dockedWorkspace(m).environment(m).frame(width: size.width, height: size.height)

    // Squeezing the editor, or showing it again, never slides the code under the line numbers.
    guard let doc = m.markdownDock?.selected else { throw Snapshots.Failure(description: "no file") }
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
    let expect = Snapshots.requirement("maximized: ")
    let (m, project, chats) = model(tmp, checkout, "maximized", agents: ["claude", "codex"])
    let away = ThreadInfo(
      projectID: project.id, agent: "agy", title: "away", cwd: checkout.path + "-tree", branch: "fix/away", isWorktree: true)
    m.threads.append(away)
    m.placeThread(chats[1].id, beside: chats[0].id, edge: .trailing)
    m.activatePane(chats[0].id)
    let size = CGSize(width: 1100, height: 700)
    let (window, host, close) = editorWindow(dockedWorkspace(m), m, size)
    defer { close() }
    func settles(_ done: () -> Bool) -> Bool { host.settles(upTo: 4, done) }
    func composers() -> [ComposerNSTextView] { host.descendants(of: ComposerNSTextView.self) }
    func rect(_ view: NSView) -> CGRect { view.convert(view.bounds, to: nil) }
    var chatHasKeyboard: Bool { window.firstResponder is ComposerNSTextView }
    try expect(settles { composers().count == 2 }, "two chats mounted")
    let mounted = Set(composers().map(ObjectIdentifier.init))
    try expect(m.enlargeTitle == "Zoom Pane", "⇧⌘↩ is the pane's in Agents")

    m.openInCode("package.json", in: chats[0].id)
    m.openInCode("Sources/Measure.swift", in: chats[0].id)
    guard let dock = m.markdownDock, let doc = dock.selected else { throw Snapshots.Failure(description: "no dock") }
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
      guard let event = Snapshots.mouse(
        type, at: CGPoint(x: x, y: y ?? size.height / 2), in: window, clickCount: clicks, pressure: 1) else { return }
      window.sendEvent(event)
    }
    let edge = editorWidth - PanelResizeHandle.width / 2
    mouse(.leftMouseDown, edge)
    mouse(.leftMouseDragged, edge + 50)
    mouse(.leftMouseUp, edge + 50)
    try expect(settles { dock.widthFraction.map { abs($0 * size.width - editorWidth - 50) < 1 } == true },
      "dragged: \(dock.widthFraction.map { $0 * size.width } ?? -1) of \(editorWidth + 50)")
    let layout = (dock.expanded, dock.widthFraction, m.sidebarVisible, m.sideTool, m.workspace.root)
    func intact() -> Bool {
      layout == (dock.expanded, dock.widthFraction, m.sidebarVisible, m.sideTool, m.workspace.root)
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
    try expect(m.filesShown && m.peek == .column && !m.columnDocked && m.editorMaximized, "⇧⌘E opens the files over it")
    m.openInCode("package.json", in: chats[0].id)
    try expect(m.peek == nil && m.editorMaximized, "picking one puts them away")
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
    m.openChanges()
    try expect(m.changesShown && !m.showDiff && settles { code.window == nil }, "the changes replace the file")
    try expect(settles { window.firstResponder !== window && !chatHasKeyboard }, "the keyboard stays in the panel")
    try expect(m.editorDocument(for: chats[0]) == nil, "a file that isn't on screen isn't mentioned to the chat")
    try expect(settles { m.changes(in: checkout.path).loaded }, "they are read")
    m.changes(in: checkout.path).commitMessage = "half a message"
    dock.selectedID = doc.id
    try expect(!m.changesShown && settles { code.window === window }, "its own tab brings the file back")
    try expect(m.changes(in: checkout.path).commitMessage == "half a message", "a commit message survives the trip")
    m.toggleChanges()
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

    m.openInCode("package.json", in: chats[0].id)
    m.selection = away.id
    Snapshots.Renderer(dir: shots.dir, model: m).shot("editor-other-checkout", CGSize(width: 620, height: 200), settle: 0.6) {
      panel(dock, .push, 620)
    }
    print("editor maximized: ok")
  }

  /// Split panes: one file in two of them, moving and closing tabs, where the keyboard goes, a
  /// drag to an edge, too little room, and coming back after a launch.
  private static func checkPanes(tmp: URL, checkout: URL, shots: Snapshots.Renderer) throws {
    let expect = Snapshots.requirement("panes: ")
    let file = checkout.appendingPathComponent("Panes.swift")
    let text = (1...200).map { "let row\($0) = \($0)  // number" }.joined(separator: "\n") + "\n"
    try text.write(to: file, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: file) }
    let (m, project, chats) = model(tmp, checkout, "panes"), chat = chats[0]
    let size = CGSize(width: 1300, height: 700)
    let (window, host, close) = editorWindow(dockedWorkspace(m), m, size)
    defer { close() }
    func settles(_ done: () -> Bool) -> Bool { host.settles(upTo: 4, done) }
    func rect(_ view: NSView) -> CGRect { view.convert(view.bounds, to: nil) }
    func mouse(_ type: NSEvent.EventType, _ at: CGPoint, clicks: Int = 1) {
      guard let event = Snapshots.mouse(type, at: at, in: window, clickCount: clicks, pressure: 1) else { return }
      NSApp.sendEvent(event)  // through the app, whose monitors see where a click lands
    }
    func click(_ at: CGPoint) {
      // The text view tracks the mouse until it is let go, so that comes first in the queue.
      if let up = Snapshots.mouse(.leftMouseUp, at: at, in: window) { NSApp.postEvent(up, atStart: false) }
      mouse(.leftMouseDown, at)
    }

    m.openInCode("Panes.swift:120", in: chat.id)
    guard let dock = m.markdownDock, let doc = dock.selected else { throw Snapshots.Failure(description: "no dock") }
    let one = doc.editor
    try expect(settles { one.text.window === window && doc.caret.lines == 120...120 && one.scroll.contentView.bounds.minY > 500 }, "at its line")
    let left = dock.panes.focused
    m.splitEditor(.trailing)
    let right = dock.panes.focused
    try expect(settles { doc.editors.count == 2 && doc.editors.allSatisfy { $0.text.window === window } }, "the file is in both panes")
    let two = doc.editor
    try expect(two !== one && two.pane == right && one.pane == left, "each has its own view")
    try expect(settles { window.firstResponder === two.text }, "the new pane has the keyboard: \(String(describing: window.firstResponder))")
    try expect(settles { abs(two.scroll.contentView.bounds.minY - one.scroll.contentView.bounds.minY) < 40 } && two.shown.caret.lines == 120...120,
      "it starts at the same place: \(two.scroll.contentView.bounds.minY) and \(one.scroll.contentView.bounds.minY)")
    try expect(rect(one.scroll).maxX < rect(two.scroll).minX && rect(two.scroll).minX - rect(one.scroll).maxX < 8, "side by side")

    // One text and one history, two carets and two scroll positions.
    let undo = one.undoManager(for: one.text)!
    try expect(undo === two.undoManager(for: two.text), "one history")
    undo.groupsByEvent = false
    func type(_ s: String, _ host: CodeEditorHost, line: Int) {
      host.text.setSelectedRange(NSRange(location: host.index.starts[line - 1], length: 0))
      undo.grouped { host.text.insertText(s, replacementRange: host.text.selectedRange()) }
    }
    two.reveal(line: 10)
    let still = one.scroll.contentView.bounds.minY
    type("// first\n", two, line: 10)
    try expect(one.text.string == two.text.string && doc.text == two.text.string && doc.isDirty, "an edit is in both")
    try expect(one.shown.caret.lines == 121...121 && doc.caret.lines == 11...11, "the other caret stays on its text: \(one.shown.caret), \(doc.caret)")
    try expect(abs(one.scroll.contentView.bounds.minY - still) < 40, "and the other view where it was")
    type("// second\n", one, line: 150)
    type("// third\n", two, line: 5)
    let all = doc.text
    try expect(doc.text.contains("// second") && settles { doc.changes.isEmpty || doc.changesRevision == doc.textRevision }, "both typed")
    for editor in [one, two] {
      let at = (editor.text.string as NSString).range(of: "let", options: [], range: editor.index.range(ofLines: editor.shown.caret.lines.lowerBound...200)).location
      try expect(settles { editor.text.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: at, effectiveRange: nil) != nil }, "colored")
    }
    undo.undo()
    undo.undo()
    try expect(doc.text.contains("// first") && !doc.text.contains("// second") && !doc.text.contains("// third"), "undone in order, wherever typed")
    undo.undo()
    try expect(doc.text == text && one.text.string == text && two.text.string == text, "back to the start")
    for _ in 0..<3 { undo.redo() }
    try expect(doc.text == all, "and redone")
    for _ in 0..<3 { undo.undo() }
    Snapshots.spin(0.1)  // an undo in the other view is shown in this one a moment later
    // An agent's rewrite moves neither.
    let before = (one.shown.caret.lines.lowerBound, two.shown.caret.lines.lowerBound)
    try ("// new\n" + text).write(to: file, atomically: true, encoding: .utf8)
    try expect(settles { one.text.string.hasPrefix("// new") && two.text.string.hasPrefix("// new") }, "a rewrite is in both")
    try expect(one.shown.caret.lines.lowerBound == before.0 + 1 && two.shown.caret.lines.lowerBound == before.1 + 1, "both carets keep their line: \(before) to \(one.shown.caret), \(two.shown.caret)")

    // A line asked for scrolls the pane in use only.
    let kept = one.scroll.contentView.bounds.minY
    m.openInCode("Panes.swift:60", in: chat.id)
    try expect(settles { two.shown.caret.lines == 60...60 }, "the jump lands")
    Snapshots.spin(0.2)
    try expect(one.scroll.contentView.bounds.minY == kept && dock.docs.count == 1, "in one pane")

    // A click puts the keyboard and the pane in use where it lands, on the text or the bar.
    click(CGPoint(x: rect(one.scroll).midX, y: rect(one.scroll).midY))
    try expect(settles { dock.panes.focused == left && window.firstResponder === one.text } && doc.editor === one, "clicking the text")
    let bar = CGPoint(x: rect(two.scroll).midX, y: size.height - 14)
    mouse(.leftMouseDown, bar)
    mouse(.leftMouseUp, bar)
    try expect(settles { dock.panes.focused == right && window.firstResponder === two.text },
      "clicking the other's bar: right \(dock.panes.focused == right), keyboard in the other \(window.firstResponder === one.text), focused \(dock.focused), requests \(dock.focusRequests) seen \(two.focusRequests)")
    try expect(doc.editor === two && doc.caret == two.shown.caret, "its caret is the file's now")
    m.stepEditorPane(by: 1)
    try expect(settles { window.firstResponder === one.text }, "stepping")
    m.stepEditorPane(by: 1)

    // Files open in the pane in use; one that is open is shown where it is.
    m.openInCode("package.json", in: chat.id)
    guard let json = dock.selected else { throw Snapshots.Failure(description: "no file") }
    try expect(dock.panes.pane(right)?.tabs == [doc.id, json.id] && dock.panes.pane(left)?.tabs == [doc.id], "into the pane in use")
    try expect(settles { two.text.window == nil && one.text.window === window && window.firstResponder === json.editor.text }, "over the other tab")
    dock.focusPane(left)
    m.openInCode("package.json", in: chat.id)
    try expect(dock.panes.focused == right && dock.docs.count == 2, "where it is")
    // Its editor comes along when a tab is moved.
    let moved = json.editor
    moved.text.setSelectedRange(NSRange(location: 4, length: 0))
    dock.move(json.id, from: right, to: left)
    try expect(settles { moved.text.window === window && moved.pane == left && window.firstResponder === moved.text }
      && moved.text.selectedRange().location == 4 && json.editors.count == 1, "moving a tab keeps its place")

    // ⌘W: a file another pane has only leaves this one, without a question; the last tab takes
    // the pane along.
    dock.focusPane(right)
    dock.takeKeyboard()
    doc.text += "// unsaved\n"
    try expect(m.closeInEditor() && dock.panes.ids == [left] && dock.docs.count == 2 && doc.isDirty, "⌘W closes the second view")
    dock.select(doc.id)
    try expect(settles { window.firstResponder === one.text && one.text.string.hasSuffix("// unsaved\n") }, "the keyboard moves to what is left: \(String(describing: window.firstResponder))")
    try expect(doc.caret == one.shown.caret, "with its caret")
    doc.reloadFromDisk()
    try expect(settles { !doc.isDirty }, "clean")
    m.splitEditor(.trailing)
    try expect(settles { doc.editors.count == 2 && doc.editor === two && two.text.window === window }, "a split takes the spare view up again")
    dock.remove(json)
    dock.closeTab(doc.id, in: dock.panes.focused)

    // Beside the changes a split is empty and offers files; ⌘W closes it.
    m.openChanges()
    m.splitEditor(.bottom)
    try expect(dock.selected == nil && dock.panes.count == 2 && m.changesShown && !dock.showsChanges, "an empty pane, the changes still there")
    try expect(settles { window.firstResponder !== window && !(window.firstResponder is ComposerNSTextView) }, "the keyboard is in it")
    m.toggleChanges()
    try expect(dock.showsChanges, "asking for the changes goes to them")
    dock.stepPane(1)
    try expect(m.closeInEditor() && dock.panes.count == 1 && dock.showsChanges, "⌘W closes the empty pane")
    m.toggleChanges()
    try expect(!m.changesShown && settles { one.text.window === window || two.text.window === window }, "back to the file")
    // From code in another pane, the keyboard goes along: what is typed must not edit that file.
    m.toggleChanges()
    dock.split(.bottom, tab: doc.id)
    let below = dock.panes.focused
    try expect(settles { window.firstResponder === doc.editor.text } && m.changesShown && !dock.showsChanges, "in the code under them")
    m.toggleChanges()
    try expect(dock.showsChanges && settles { !(window.firstResponder is CodeTextView) && window.firstResponder !== window },
      "the keyboard goes to the changes: \(String(describing: window.firstResponder.map { Swift.type(of: $0) }))")
    dock.closeTab(doc.id, in: below)
    m.toggleChanges()
    _ = settles { doc.editor.text.window === window }

    // A tab dragged to an edge splits, onto a pane moves; never where nothing would change.
    m.openInCode("package.json", in: chat.id)
    guard let other = dock.selected else { throw Snapshots.Failure(description: "no file") }
    let pane = dock.panes.focused
    func drag(_ tab: MarkdownDocument, from: UUID, to point: CGPoint) -> Bool {
      // Only the installed app declares the type, so here nothing knows that it is data.
      let type = NSPasteboard.PasteboardType(UTType.walrusEditorTab.identifier)
      let board = NSPasteboard(name: .init("walrus-tab-\(UUID().uuidString)"))
      defer { board.releaseGlobally() }
      board.declareTypes([type], owner: nil)
      board.setData(Data("{}".utf8), forType: type)
      EditorTabDrag.source = EditorTabDrag(tab: tab.id, pane: from)
      guard let view = PaneDragChecks.destination(at: point, in: window, types: [type, .init(UTType.data.identifier)]) else { return false }
      let info = PaneDragChecks.FakeDrag(window: window, location: point, pasteboard: board, source: nil)
      guard !info.offer(to: view).isEmpty else { return false }
      let count = dock.panes
      return info.drop(on: view) && settles { dock.panes != count }
    }
    let area = CGRect(x: 0, y: 0, width: size.width - MarkdownDockGeometry.chatWidth, height: size.height)
    _ = settles { other.editor.text.window === window }
    // Drag a tab along its own bar to reorder it; dragging onto its own side does nothing.
    try expect(dock.panes.pane(pane)?.tabs == [doc.id, other.id], "two tabs before reorder")
    let barY = size.height - MarkdownTabBar.height / 2
    try expect(drag(other, from: pane, to: CGPoint(x: 20, y: barY))
      && dock.panes.pane(pane)?.tabs == [other.id, doc.id]
      && dock.panes.pane(pane)?.selected == other.id,
      "dragging onto the start of its bar reorders: \(String(describing: dock.panes.pane(pane)?.tabs))")
    Snapshots.spin(0.1)
    try expect(!drag(other, from: pane, to: CGPoint(x: 20, y: barY)), "onto its own side now does nothing")
    try expect(drag(other, from: pane, to: CGPoint(x: area.midX, y: barY))
      && dock.panes.pane(pane)?.tabs == [doc.id, other.id],
      "dragging past the end restores the order: \(String(describing: dock.panes.pane(pane)?.tabs))")
    Snapshots.spin(0.1)

    try expect(!drag(other, from: pane, to: CGPoint(x: area.midX, y: area.midY)), "onto its own pane does nothing")
    try expect(drag(other, from: pane, to: CGPoint(x: area.maxX - 40, y: area.midY)) && dock.panes.count == 2
      && dock.panes.current.tabs == [other.id] && dock.panes.ids.last == dock.panes.focused, "to the right edge splits: \(dock.panes.count)")
    _ = settles { other.editor.text.window === window && doc.editor.text.window === window }
    try expect(drag(other, from: dock.panes.focused, to: CGPoint(x: 200, y: area.midY)) && dock.panes.ids == [pane], "back onto the first joins them")

    // A file from the Files list or another app, over the code: opened there, never typed in.
    // A folder is refused.
    func dragFile(_ url: URL, own: EditorFileDrag?? = nil, to point: CGPoint, through text: NSView? = nil) -> Bool {
      let board = NSPasteboard(name: .init("walrus-file-\(UUID().uuidString)"))
      defer { board.releaseGlobally() }
      board.clearContents()
      board.writeObjects([url as NSURL])
      if let own {
        let marker = NSPasteboard.PasteboardType(UTType.walrusFile.identifier)
        board.addTypes([marker], owner: nil)
        board.setData(Data(), forType: marker)
        EditorFileDrag.source = own
      }
      guard let view = text ?? PaneDragChecks.destination(at: point, in: window, types: board.types ?? []) else { return false }
      let info = PaneDragChecks.FakeDrag(window: window, location: point, pasteboard: board, source: nil)
      guard !info.offer(to: view).isEmpty else {
        view.draggingEnded(info)
        return false
      }
      let count = dock.panes
      return info.drop(on: view) && settles { dock.panes != count }
    }
    _ = settles { other.editor.text.window === window }
    let texts = dock.docs.map(\.text), json2 = checkout.appendingPathComponent("package.json")
    let over = CGPoint(x: area.midX, y: 60)
    // The text view registers late here; on screen it takes the drag before the editor around it.
    let code = other.editor.text
    code.updateDragTypeRegistration()
    try expect(PaneDragChecks.destination(at: over, in: window, types: [.fileURL]) === code, "the code takes the drag first")
    try expect(dragFile(file, own: EditorFileDrag(url: file, line: 7), to: over) && dock.panes.count == 2
      && dock.panes.current.selected == doc.id && dock.panes.root.threadIDs.last == dock.panes.focused, "a file onto the bottom splits: \(dock.panes.count)")
    try expect(settles { doc.editor.text.window === window && doc.caret.lines == 7...7 && window.firstResponder === doc.editor.text }, "at its line, with the keyboard")
    dock.closeTab(doc.id, in: dock.panes.focused)
    try expect(settles { other.editor.text.window === window && dock.panes.ids == [pane] }, "closed again")
    try expect(dragFile(json2, to: CGPoint(x: area.maxX - 40, y: area.midY)) && dock.panes.count == 2, "one from another app too")
    dock.closeTab(other.id, in: dock.panes.focused)
    try expect(settles { other.editor.text.window === window && dock.panes.ids == [pane] }, "and closed")
    try expect(dragFile(file, own: EditorFileDrag(url: file), to: over, through: other.editor.text) && dock.panes.count == 2
      && dock.panes.current.selected == doc.id, "handed on by the code")
    dock.closeTab(doc.id, in: dock.panes.focused)
    try expect(settles { other.editor.text.window === window && dock.panes.ids == [pane] }, "closed once more")
    try expect(dragFile(json2, to: CGPoint(x: area.maxX - 40, y: area.midY), through: other.editor.text) && dock.panes.count == 2, "from another app, by the code")
    dock.closeTab(other.id, in: dock.panes.focused)
    try expect(settles { other.editor.text.window === window && dock.panes.ids == [pane] }, "and closed again")
    let before2 = dock.panes
    try expect(!dragFile(checkout, own: .some(nil), to: over, through: other.editor.text) && dock.panes == before2, "nor taken by the code")
    try expect(!dragFile(checkout, own: .some(nil), to: over) && dock.panes == before2, "a folder is refused")
    _ = dragFile(checkout, to: over)
    try expect(dock.panes == before2, "one from another app opens nothing")
    try expect(dock.docs.map(\.text) == texts && !dock.docs.contains(where: \.isDirty), "no path was typed into the code")

    // A chat let go over the code comes beside it, and the code stays.
    let beside = ThreadInfo(projectID: project.id, agent: "claude", title: "beside", cwd: checkout.path)
    m.threads.append(beside)
    _ = m.session(for: beside, cachedItems: [])
    /// Holds a drag of `type` over `point`; its destination, unless it refuses.
    func hold(_ type: UTType, at point: CGPoint) -> (NSView, PaneDragChecks.FakeDrag)? {
      let type = NSPasteboard.PasteboardType(type.identifier)
      let board = NSPasteboard(name: .init("walrus-editor-drag-check-\(getpid())"))
      board.clearContents()
      board.declareTypes([type], owner: nil)
      board.setData(Data("{}".utf8), forType: type)
      guard let view = PaneDragChecks.destination(at: point, in: window, types: [type, .init(UTType.data.identifier)]) else { return nil }
      let info = PaneDragChecks.FakeDrag(window: window, location: point, pasteboard: board, source: nil)
      _ = view.draggingEntered(info)
      return view.draggingUpdated(info).isEmpty ? nil : (view, info)
    }
    func picture(_ name: String) throws {
      Snapshots.spin(0.1)
      try window.contentView?.writePNG(to: shots.dir.appendingPathComponent("\(name).png"))
    }
    SessionDrag.source = chat.id
    try expect(hold(.walrusSession, at: over) == nil, "the chat there already is refused")
    SessionDrag.source = beside.id
    guard let (view, info) = hold(.walrusSession, at: over) else { throw Snapshots.Failure(description: "panes: a chat is refused") }
    try expect(view.prepareForDragOperation(info) && view.performDragOperation(info) && m.workspace.active == beside.id
      && m.showingCode && dock.panes == before2, "a chat comes beside the code")
    m.bringForward(chat.id)
    SessionDrag.source = beside.id
    _ = hold(.walrusSession, at: over)
    try picture("editor-drop-chat")

    // How a drop looks before it is let go: a quarter, and a whole side.
    /// No button is held here, so the last drag's watchdog clears its preview, and would this one's.
    func preview(_ type: UTType, at point: CGPoint, _ name: String) throws {
      Snapshots.spin(0.25)
      try expect(hold(type, at: point) != nil, "\(name) is refused")
      try picture(name)
    }
    dock.split(.trailing)
    dock.takeKeyboard()
    try expect(settles { other.editors.count == 2 && other.editors.allSatisfy { $0.text.window === window } }, "two for the pictures")
    EditorTabDrag.source = EditorTabDrag(tab: dock.panes.pane(pane)!.tabs[0], pane: pane)
    try preview(.walrusEditorTab, at: CGPoint(x: area.maxX - 120, y: 90), "editor-drop-quarter")
    try preview(.walrusEditorTab, at: CGPoint(x: area.maxX - 120, y: 6), "editor-drop-side")
    // Preview of the insertion line over the other pane's tab bar.
    try preview(.walrusEditorTab, at: CGPoint(x: area.midX + 20, y: size.height - MarkdownTabBar.height / 2), "editor-drop-tab-line")
    dock.closeTab(other.id, in: dock.panes.focused)
    try expect(settles { other.editor.text.window === window && dock.panes.ids == [pane] }, "one again")

    // The chat's edge is neither side's: dragging it leaves the keyboard alone.
    dock.takeKeyboard()
    mouse(.leftMouseDown, CGPoint(x: area.maxX - 4, y: 300))
    mouse(.leftMouseUp, CGPoint(x: area.maxX - 4, y: 300))
    try expect(dock.focused, "the chat's edge")
    // Every pane counts as the editor, for whatever hands the keyboard back to it.
    dock.split(.trailing)
    for pane in dock.panes.ids {
      dock.focusPane(pane)
      dock.takeKeyboard()
      try expect(settles { window.firstResponder === dock.selected?.editor.text }
        && MarkdownPanelHitArea.keyboardIsInside && !MarkdownPanelHitArea.chatHoldsKeyboard, "the keyboard is in the editor in each pane")
      m.terminalFilled = true
      m.stepEditorPane(by: 1)
      try expect(!m.terminalFilled, "stepping to a pane shows it")
    }
    dock.closeTab(other.id, in: dock.panes.ids[1])

    // The edge between panes: dragged, then even again.
    dock.split(.trailing)
    try expect(settles { other.editors.count == 2 && other.editors.allSatisfy { $0.text.window === window } }, "split again")
    let edge = rect(other.editors[0].scroll).maxX + 2.5
    try expect(abs(edge - area.width / 2) < 8, "halves")
    mouse(.leftMouseDown, CGPoint(x: edge, y: 300))
    mouse(.leftMouseDragged, CGPoint(x: edge + 80, y: 300))
    mouse(.leftMouseUp, CGPoint(x: edge + 80, y: 300))
    let slid = { rect(other.editors[0].scroll).maxX + 2.5 - edge }
    try expect(settles { abs(slid() - 80) < 2 }, "dragged by 80: \(slid())")
    mouse(.leftMouseDown, CGPoint(x: edge + 80, y: 300), clicks: 2)
    mouse(.leftMouseUp, CGPoint(x: edge + 80, y: 300), clicks: 2)
    try expect(settles { abs(slid()) < 2 }, "a double click evens them: \(slid())")

    // Too little room: the pane in use alone, the keyboard with it, and all of them back later.
    let shown = dock.panes
    m.markdownDock?.widthFraction = 0.35
    let used = other.editor
    try expect(settles { other.editors.filter { $0.text.window != nil }.count == 1 && used.text.window === window }, "one pane is shown")
    try expect(rect(used.scroll).minX < 1 && rect(used.scroll).width > size.width * 0.35 - 20, "at the full width")
    m.stepEditorPane(by: 1)
    try expect(settles { used.text.window == nil && window.firstResponder === other.editor.text && other.editor !== used }, "stepping shows the other, with the keyboard")
    m.markdownDock?.widthFraction = nil
    try expect(settles { other.editors.allSatisfy { $0.text.window === window } } && dock.panes.ids == shown.ids, "both are back")

    // The next launch, and a build that doesn't know about panes.
    m.openInCode("Panes.swift", in: chat.id)
    let tree = tmp.appendingPathComponent("picked")
    try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
    dock.checkout = tree.path
    let saved = EditorTabs.decode(EditorTabs.encode(m.editorTabs)!)
    try expect(saved[project.id]?.split?.panes.count == 2 && saved[project.id]?.tabs.count == 2, "saved, with every file listed")
    let next = Snapshots.scratchModel(in: tmp, prefix: "panes-next-")
    next.stage([project], [chat])
    next.restoreEditorTabs(saved)
    let names = { (dock: MarkdownDock?) in dock?.panes.panes.map { $0.tabs.map { dock?.doc($0)?.title ?? "" } } ?? [] }
    try expect(names(next.markdownDock) == names(dock) && next.markdownDock?.selected?.title == "Panes.swift", "as it was: \(names(next.markdownDock))")
    try expect(next.editorTabs == saved, "saving again before reading loses nothing")
    try expect(next.workPlace?.cwd == tree.path, "in the checkout that was picked")
    // One file in both panes, unread: whichever draws first, the pane in use is the one asked about.
    let both = MarkdownDock()
    let twice = next.makeDocument(file, mode: .edit)
    both.open(twice)
    both.split(.trailing)
    let layout = EditorTabs(tabs: [.init(path: file.path)], selected: file.path, split: both.panes.saved { _ in file.path })
    let again = MarkdownDock(), fresh = next.makeDocument(file, mode: .edit)
    again.restore([fresh], layout)
    try expect(again.panes.count == 2 && again.panes.focused == again.panes.ids[1], "the second pane is in use")
    let first = fresh.editor(in: again.panes.ids[0]), second = fresh.editor(in: again.panes.ids[1])
    try expect(first !== second && fresh.editor === second, "its editor is the file's")
    again.closeTab(fresh.id, in: again.panes.ids[1])
    try expect(fresh.editor === first, "until that pane is gone")
    twice.close()
    fresh.close()
    try FileManager.default.removeItem(at: tree)
    let later = Snapshots.scratchModel(in: tmp, prefix: "panes-later-")
    later.projects = [project]
    later.restoreEditorTabs(saved)
    try expect(later.markdownDock?.docs.count == 2 && later.markdownDock?.checkout == nil, "but not one that is gone")
    print("editor panes: ok")
  }

  /// Settings > Editor in open files: the size with the caret and scroll kept, the keys, wrapping,
  /// indentation, and what a save tidies.
  private static func checkSettings(tmp: URL, checkout: URL) throws {
    let expect = Snapshots.requirement("settings: ")
    let file = checkout.appendingPathComponent("Settings.swift")
    let text = (1...3000).map { "\tlet row\($0) = \($0)" }.joined(separator: "\n") + "\n"
    try text.write(to: file, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: file) }
    let (m, _, chats) = model(tmp, checkout, "settings", sessions: false), chat = chats[0]
    m.openInCode("Settings.swift:2000", in: chat.id)
    guard let dock = m.markdownDock, let doc = dock.selected else { throw Snapshots.Failure(description: "no dock") }
    let size = CGSize(width: 900, height: 500)
    let (window, _, close) = editorWindow(panel(dock, .cover, size.width, viewport: size.width), m, size)
    defer { close() }
    func settles(_ done: () -> Bool) -> Bool { Snapshots.wait(upTo: 4, step: 0.03, until: done) }
    let editor = doc.editor, tv = editor.text
    try expect(settles { tv.window === window && doc.caret.lines == 2000...2000 }, "mounted")
    dock.split(.trailing)
    try expect(settles { doc.editors.count == 2 && doc.editor.text.window === window && window.firstResponder === doc.editor.text },
      "split: \(doc.editors.count), in window \(doc.editors.map { $0.text.window != nil }), first \(window.firstResponder === tv), focused \(dock.focused)")
    let other = doc.editor
    other.reveal(line: 700)
    Snapshots.spin(0.1)
    /// The line at the top of a view, as laid out now.
    func top(_ host: CodeEditorHost) -> Int {
      guard let layout = host.text.layoutManager, let container = host.text.textContainer else { return 0 }
      let y = host.scroll.contentView.bounds.minY - host.text.textContainerOrigin.y + 2
      return host.index.line(at: layout.characterIndexForGlyph(at: layout.glyphIndex(for: NSPoint(x: 0, y: y), in: container)))
    }
    let tops = [top(editor), top(other)]
    try expect(tops[0] > 1900 && (600...700).contains(tops[1]), "scrolled: \(tops)")
    func press(_ chars: String, _ code: UInt16, shift: Bool = false) -> Bool {
      Snapshots.keyDown(chars, code: code, shift ? [.command, .shift] : .command, in: window).map(other.text.performKeyEquivalent) ?? false
    }
    func pointSize(_ host: CodeEditorHost) -> CGFloat {
      (host.text.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize ?? 0
    }
    try expect(press("=", 24) && press("+", 24, shift: true) && m.config.editor.fontSize == 14.5, "⌘+ twice: \(m.config.editor.fontSize)")
    try expect(settles { pointSize(editor) == 14.5 }, "at once, in every editor")
    try expect(abs(top(editor) - tops[0]) <= 1 && abs(top(other) - tops[1]) <= 1, "on the same lines: \(top(editor)), \(top(other)) from \(tops)")
    try expect(doc.caret.lines == 700...700 && editor.shown.caret.lines == 2000...2000, "carets stay")
    m.changeEditor { $0.fontSize = 28; $0.lineHeight = 1.6 }
    try expect(settles { pointSize(editor) == 28 } && abs(top(editor) - tops[0]) <= 1, "much larger: \(top(editor))")
    try expect(press("-", 27) && m.config.editor.fontSize == 27 && press("0", 29) && m.config.editor.fontSize == 12.5, "⌘- and ⌘0")
    m.changeEditor { $0.lineHeight = 1.2 }
    try expect(settles { pointSize(editor) == 12.5 } && abs(top(editor) - tops[0]) <= 1 && abs(top(other) - tops[1]) <= 1, "and back: \(top(editor)), \(top(other))")
    try expect(!doc.isDirty && !editor.undoManager(for: tv)!.canUndo, "none of it is an edit")
    let gutter = editor.scroll.verticalRulerView?.ruleThickness ?? 0
    m.changeEditor { $0.wraps = true; $0.lineNumbers = false; $0.highlightsLine = false }
    try expect(settles { !editor.scroll.hasHorizontalScroller && !tv.marksCaretLine }
      && (editor.scroll.verticalRulerView?.ruleThickness ?? 0) < gutter / 2, "wrapped, without numbers")
    try expect(editor.scroll.isAtLeft && abs(top(editor) - tops[0]) <= 1, "still there")
    m.changeEditor { $0.wraps = false; $0.lineNumbers = true; $0.highlightsLine = true }
    try expect(settles { editor.scroll.isAtLeft && other.scroll.isAtLeft && editor.scroll.verticalRulerView?.ruleThickness == gutter }, "the numbers are back, not over the code")

    // What Tab types: the file's own indent, unless told.
    let undo = other.undoManager(for: other.text)!
    undo.groupsByEvent = false
    try expect(other.text.unit == "\t", "the file's tabs")
    m.changeEditor { $0.indent = .spaces; $0.tabWidth = 3 }
    try expect(settles { other.text.unit == "   " && tv.unit == "   " }, "spaces when asked for")
    m.changeEditor { $0.indent = .automatic; $0.tabWidth = 4 }

    // Saving tidies only when told to, as an edit, and only the user's own save does.
    func save(tidy: Bool) throws {
      var saved: Bool?
      MarkdownPanelActions.save(doc, in: nil, tidy: tidy) { saved = $0 }
      try expect(settles { saved != nil } && saved == true && !doc.isDirty, "saved")
    }
    let end = NSRange(location: (other.text.string as NSString).length, length: 0)
    undo.grouped { other.text.insertText("let last = 1  ", replacementRange: end) }
    try save(tidy: true)
    try expect(doc.text.hasSuffix("last = 1  "), "off by default")
    m.changeEditor { $0.trimsOnSave = true; $0.endsWithNewline = true }
    _ = settles { other.shared.look?.settings.trimsOnSave == true }
    undo.grouped { other.text.insertText(" ", replacementRange: NSRange(location: 0, length: 0)) }
    try save(tidy: false)
    try expect(doc.text.hasSuffix("last = 1  "), "a file saved for an agent is written as it is")
    undo.undo()
    other.reveal(line: 700)  // away from what is tidied
    Snapshots.spin(0.1)
    let scrolled = other.scroll.contentView.bounds.minY, before = doc.text
    undo.beginUndoGrouping()
    try save(tidy: true)
    undo.endUndoGrouping()
    try expect(doc.text.hasSuffix("last = 1\n") && (try String(contentsOf: file, encoding: .utf8)) == doc.text, "tidied and written")
    try expect(abs(other.scroll.contentView.bounds.minY - scrolled) < 30, "without moving: \(other.scroll.contentView.bounds.minY) from \(scrolled)")
    undo.undo()
    try expect(doc.text == before && doc.isDirty, "⌘Z takes it back")

    // The markdown source reuses `CodeEditorPane`, with the same text and keys.
    m.openInCode("Notes.md", in: checkout.path)
    let notes = checkout.appendingPathComponent("Notes.md")
    try "# Notes  \n\ntext\n".write(to: notes, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: notes) }
    dock.selected?.reloadFromDisk()
    dock.selected?.mode = .preview
    try expect(settles { dock.selected?.showsCodeEditor == false }, "preview hides the code editor")
    try expect(!m.editorPaletteItems().contains { $0.id == "editor-go-to-line" }, "no editor palette commands in preview")
    dock.selected?.mode = .edit
    func source() -> ScratchTextView? {
      dock.selected.flatMap { $0.title == "Notes.md" ? $0.editor.text : nil }.flatMap { $0.window === window ? $0 : nil }
    }
    try expect(settles { source()?.string.hasPrefix("# Notes") == true }, "the source is shown")
    try expect(m.editorPaletteItems().contains { $0.id == "editor-go-to-line" }, "editor palette commands in source")
    guard let markdown = source() else { return }
    window.makeFirstResponder(markdown)
    if let plus = Snapshots.keyDown("=", code: 24, .command, in: window) { _ = markdown.performKeyEquivalent(with: plus) }
    try expect(settles { markdown.font?.pointSize == 13.5 }, "⌘+ there too: \(markdown.font?.pointSize ?? 0)")
    dock.selected?.tidy()
    try expect(dock.selected?.isDirty == false, "a markdown line break isn't trimmed")
    // Stepping onto a source that is already there puts the keyboard in it.
    dock.stepPane(1)
    try expect(settles { window.firstResponder !== markdown && window.firstResponder !== window }, "away from the source")
    dock.stepPane(-1)
    try expect(settles { window.firstResponder === markdown }, "and back in it: \(String(describing: window.firstResponder.map { type(of: $0) }))")

    // Refusing a save never runs tidy or records an undo step.
    let guarded = checkout.appendingPathComponent("Guarded.swift")
    try "let x = 1  ".write(to: guarded, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: guarded) }
    m.openInCode("Guarded.swift", in: checkout.path)
    guard let blockedDoc = dock.selected, blockedDoc.title == "Guarded.swift" else {
      throw Snapshots.Failure(description: "no guarded file")
    }
    try expect(settles { blockedDoc.editor.text.window === window }, "guarded shown")
    let blockedUndo = blockedDoc.editor.undoManager(for: blockedDoc.editor.text)!
    blockedUndo.removeAllActions()
    m.changeEditor { $0.trimsOnSave = true; $0.endsWithNewline = true }
    let prevBlocker = blockedDoc.writeBlocker
    blockedDoc.writeBlocker = { _ in "Blocked for check" }
    let refused = blockedDoc.write(tidy: true)
    blockedDoc.writeBlocker = prevBlocker
    try expect(!refused && blockedDoc.text == "let x = 1  " && !blockedUndo.canUndo, "refused save left text and undo untouched")
    // Deleting a clean file lets Save restore it, while detecting a different file that reappeared.
    try FileManager.default.removeItem(at: guarded)
    try expect(settles { blockedDoc.missing && !blockedDoc.isDirty }, "clean deleted file marked missing")
    try expect(!blockedDoc.diskConflict(), "still missing has no conflict")
    try "let different = 2\n".write(to: guarded, atomically: true, encoding: .utf8)
    try expect(blockedDoc.diskConflict(), "reappeared different file triggers conflict check")
    try FileManager.default.removeItem(at: guarded)
    var askedSave: Bool?
    MarkdownPanelActions.save(blockedDoc, in: nil, blocking: true, tidy: false) { askedSave = $0 }
    try expect(askedSave == true && blockedDoc.missing && !FileManager.default.fileExists(atPath: guarded.path),
               "asking an agent leaves a deleted clean file deleted")
    var restored: Bool?
    MarkdownPanelActions.save(blockedDoc, in: nil, blocking: true, tidy: true) { restored = $0 }
    try expect(restored == true && !blockedDoc.missing && (try? String(contentsOf: guarded, encoding: .utf8)) == "let x = 1\n",
               "deleted clean file restored on user save")
    m.changeEditor { $0.trimsOnSave = false; $0.endsWithNewline = false }

    // Out of sight, a file is saved by the settings as they are now, not as it last saw them.
    let hidden = checkout.appendingPathComponent("Hidden.txt")
    try "one\ntwo\n".write(to: hidden, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: hidden) }
    m.openInCode("Hidden.txt", in: checkout.path)
    guard let away = dock.selected, away !== doc else { throw Snapshots.Failure(description: "no hidden file") }
    try expect(settles { away.editor.text.window === window }, "shown once")
    let steps = away.editor.undoManager(for: away.editor.text)!
    steps.groupsByEvent = false
    steps.grouped { away.editor.text.insertText("three  ", replacementRange: NSRange(location: 8, length: 0)) }
    // Saved under a name where those spaces mean something, they stay.
    steps.grouped { away.tidy(for: checkout.appendingPathComponent("Hidden.md")) }
    steps.grouped { away.tidy(for: checkout.appendingPathComponent("Hidden.csv")) }
    try expect(away.text == "one\ntwo\nthree  ", "Save As to markdown or CSV keeps spaces")
    m.openInCode("Notes.md", in: checkout.path)
    try expect(settles { away.editor.text.window == nil }, "out of sight")
    m.changeEditor { $0.trimsOnSave = false; $0.endsWithNewline = false }
    steps.grouped { away.tidy() }
    try expect(away.text == "one\ntwo\nthree  ", "turned off since: written as it is")
    m.changeEditor { $0.trimsOnSave = true; $0.endsWithNewline = true }
    steps.grouped { away.tidy(for: checkout.appendingPathComponent("Other.swift")) }
    try expect(away.text == "one\ntwo\nthree\n", "turned on since: tidied")

    // A formatter rewrote the file: the next lines and indents are in its new style.
    try "a {\r\n\tb\r\n\tc\r\n}".write(to: hidden, atomically: true, encoding: .utf8)
    away.reloadFromDisk()
    m.openInCode("Hidden.txt", in: checkout.path)
    try expect(settles { away.editor.text.string.contains("\r\n") && away.editor.text.ending == "\r\n" && away.editor.text.unit == "\t" }, "endings and indent are read again")
    steps.grouped { away.tidy() }
    try expect(away.text == "a {\r\n\tb\r\n\tc\r\n}\r\n", "and the last line ends like the rest")
    // Save As between .txt and .csv (same Language.plain) updates wrapping; Save As to .md keeps undo.
    m.changeEditor { $0.wraps = false; $0.trimsOnSave = false; $0.endsWithNewline = false }
    try expect(settles { away.editor.text.textContainer?.widthTracksTextView == false }, "txt starts unwrapped")
    let savedCSV = checkout.appendingPathComponent("Hidden.csv")
    let savedMD = checkout.appendingPathComponent("Hidden.md")
    defer {
      try? FileManager.default.removeItem(at: savedCSV)
      try? FileManager.default.removeItem(at: savedMD)
    }
    try expect(away.write(to: savedCSV), "saved as csv")
    try expect(settles { away.editor.text.textContainer?.widthTracksTextView == true }, "csv wraps after Save As from txt")
    steps.grouped { away.editor.text.insertText("x", replacementRange: NSRange(location: 0, length: 0)) }
    try expect(steps.canUndo, "edit before Save As to md is undoable")
    try expect(away.write(to: savedMD), "saved as md")
    try expect(steps.canUndo, "Save As to md keeps undo history")
    try expect(away.write(to: hidden), "saved back as txt")
    try expect(settles { away.editor.text.textContainer?.widthTracksTextView == false }, "txt unwraps after Save As from md")
    print("editor settings: ok")
  }

  /// Files changes sides with the view: the left column in Agents, the right in Code.
  private static func checkFilesSide(tmp: URL, checkout: URL) throws {
    let expect = Snapshots.requirement("files side: ")
    let (m, _, chats) = model(tmp, checkout, "side"), chat = chats[0]
    let size = CGSize(width: 1440, height: 700)
    let (window, host, close) = editorWindow(RootView(git: ChromeGitMonitor()).environment(\.surfacePreview, .bitmap), m, size)
    defer { close() }
    func settles(_ done: () -> Bool) -> Bool { host.settles(upTo: 4, done) }
    /// Each text field that filters files.
    func searchFields() -> [NSTextField] {
      host.descendants(of: NSTextField.self).filter { $0.placeholderString?.hasSuffix("iles…") == true && $0.window != nil }
    }
    /// The one there is, when it is in the left half of the window.
    func fieldOnLeft() -> NSTextField? {
      let all = searchFields()
      return all.count == 1 && all[0].convert(all[0].bounds, to: nil).midX < size.width / 2 ? all[0] : nil
    }
    try expect(settles { m.windowWidth == size.width } && !m.filesShown && searchFields().isEmpty, "Agents lists only chats")
    try checkReader(m, chat: chat, checkout: checkout, host: host, window: window, settles: settles)
    m.openFile("package.json", in: checkout.path)
    m.openReaderInCode()
    try expect(m.showingCode && m.reader == nil && m.markdownDock?.selected?.title == "package.json", "Open in Code goes there with the file")
    m.showFiles()
    try expect(m.filesShown && m.columnDocked && settles { fieldOnLeft() != nil }, "the files are on the left: \(searchFields().count)")

    // ⌘W in the files' search field must not close the chat.
    guard let search = fieldOnLeft() else { return }
    window.makeFirstResponder(search)
    try expect(!MarkdownPanelHitArea.chatHoldsKeyboard, "its search field isn't the chat's")
    try expect(m.closeInEditor() && m.markdownDock?.docs.isEmpty == true && m.workspace.root != nil, "⌘W closes the file")

    m.toggleFiles()
    try expect(!m.columnShown && settles { searchFields().isEmpty }, "⇧⌘E puts the sidebar away")
    m.toggleFiles()
    try expect(m.filesShown && m.columnDocked, "and brings it back")
    m.toggleTool(.sourceControl)
    try expect(m.sourceControlShown && !m.filesShown && settles { searchFields().isEmpty }, "⌃⇧G picks Source Control")
    m.toggleTool(.sourceControl)
    try expect(!m.columnShown, "its own icon again puts it away")
    m.toggleThreadList()
    try expect(m.sideTool == .chats && m.threadsTabSelected && m.columnShown, "⇧⌘K switches to the chats")
    m.showTool(.sourceControl)
    m.hideMarkdownPanel()
    try expect(m.columnTool == .chats && !m.sourceControlShown, "Agents has no tools")
    m.showCode()
    try expect(m.sideTool == .sourceControl, "Code keeps the tool that was picked")
    m.hideMarkdownPanel()
    m.showFiles()
    try expect(m.showingCode && m.filesShown, "from Agents, Show Files goes to Code")

    // Less room: the column gives way to its strip, and still opens over the code.
    m.windowWidth = 1200
    try expect(m.filesShown && m.columnDocked, "beside the code where it fits")
    m.windowWidth = 1000
    try expect(!m.columnDocked && !m.filesShown, "then the strip")
    m.showFiles()
    try expect(m.peek == .column && m.filesShown, "over the code")
    m.showChats()
    try expect(m.peek == .column && !m.filesShown, "another tool in the same place")
    m.toggleColumn()
    try expect(m.peek == nil, "and away")
    print("editor files side: ok")
  }

  /// A file picked in Agents is read there, beside the chat or over it, and never changes the view.
  private static func checkReader(
    _ m: AppModel, chat: ThreadInfo, checkout: URL, host: NSView, window: NSWindow, settles: (() -> Bool) -> Bool
  ) throws {
    let expect = Snapshots.requirement("reader: ")
    var composer: ComposerNSTextView? { host.descendants(of: ComposerNSTextView.self).first }
    var chatHasKeyboard: Bool { window.firstResponder is ComposerNSTextView }
    func key(_ s: String, _ code: UInt16) { window.press(s, code: code) }
    m.focusPane(chat.id)
    try expect(settles { chatHasKeyboard }, "the chat has the keyboard")
    m.showDiff = true
    m.openFile("Sources/Measure.swift:5", in: checkout.path)
    guard let doc = m.reader else { throw Snapshots.Failure(description: "reader: nothing opened") }
    try expect(!m.showingCode && m.markdownDocks.values.allSatisfy { $0.docs.isEmpty && !$0.isShown }, "still in Agents, nothing open in Code")
    try expect(!m.changesShown && m.inspectorPlace == nil, "in the place of the changes")
    try expect(settles { doc.editor.text.window === window && doc.caret.lines == 5...5 }, "on its line: \(doc.caret)")
    let text = doc.editor.text, before = doc.text
    let width = text.enclosingScrollView?.frame.width ?? 0
    try expect(width > 300 && width < 460, "a small panel: \(width)")
    try expect(chatHasKeyboard && m.watchedPane == chat.id, "the chat keeps the keyboard and is in sight")

    // To read: nothing that types, edits or asks does anything.
    window.makeFirstResponder(text)
    key("x", 7)
    key("\t", 48)
    text.apply(CodeEditing.toggleComment(in: text.string as NSString, selection: text.selectedRange(), language: text.language))
    doc.editor.askAgent()
    try expect(!text.isEditable && text.string == before && doc.text == before && !doc.isDirty && !doc.asking, "it can't be edited")

    Snapshots.spin(0.5)  // the panel has slid in
    host.layoutSubtreeIfNeeded()
    let chatWidth = composer.map { $0.convert($0.bounds, to: nil).width } ?? 0
    m.toggleReaderExpanded()
    try expect(m.readerFillsContent && m.codeHidesPanes && m.watchedPane == nil, "expanded, the chat is out of sight")
    try expect(settles { (text.enclosingScrollView?.frame.width ?? 0) > 900 && !chatHasKeyboard }, "over the chat, with the keyboard")
    try expect(composer.map { abs($0.convert($0.bounds, to: nil).width - chatWidth) < 1 } == true, "which isn't laid out again: \(chatWidth), now \(composer.map { $0.convert($0.bounds, to: nil).width } ?? 0)")
    m.focusComposer(chat.id)
    Snapshots.spin(0.2)
    try expect(!chatHasKeyboard, "a hidden chat doesn't get the keyboard")
    window.makeFirstResponder(text)
    key("\u{1b}", 53)
    try expect(!m.readerExpanded && m.reader === doc && settles { chatHasKeyboard }, "Esc puts it back beside the chat")
    m.toggleReaderExpanded()
    m.focusPane(chat.id)
    try expect(!m.readerExpanded && m.reader === doc, "so does asking for the chat")

    m.showCode()
    try expect(m.showingCode && m.reader == nil && m.markdownDock?.docs.isEmpty == true, "Code is as it was left")
    m.hideMarkdownPanel()
    try expect(m.reader === doc, "and so is Agents")
    m.openFile("package.json", in: chat.id)
    try expect(m.reader?.title == "package.json" && m.readers.count == 1, "another file takes its place")
    // What has the keyboard in a preview doesn't answer Esc itself.
    try "a,b\n1,2\n".write(to: checkout.appendingPathComponent("cells.csv"), atomically: true, encoding: .utf8)
    try "# Notes\n\nSome words.\n".write(to: checkout.appendingPathComponent("Read.md"), atomically: true, encoding: .utf8)
    defer { for name in ["cells.csv", "Read.md", "Moved.md"] { try? FileManager.default.removeItem(at: checkout.appendingPathComponent(name)) } }
    let marker = { host.descendants(of: FileReaderMarker.MarkerView.self).first { $0.window != nil } }
    guard let esc = Snapshots.keyDown("\u{1b}", code: 53, [], in: window) else { return }
    m.openFile("cells.csv", in: chat.id)
    try expect(settles { host.descendants(of: CSVGridView.self).first?.window != nil }, "a table")
    if let grid = host.descendants(of: CSVGridView.self).first { window.makeFirstResponder(grid) }
    try expect(FileReaderMarker.hasKeyboard && marker()?.handlesEscape(esc) == true && m.reader == nil, "Esc closes it from the table")
    try expect(settles { chatHasKeyboard }, "and the chat has the keyboard again")

    m.openFile("Read.md", in: chat.id)
    Snapshots.spin(0.4)
    m.toggleReaderExpanded()
    do {
      let restore = TerminalModeSnapshots.asMainWindow(window, for: m)
      defer { restore() }
      guard let preview = m.reader else { throw Snapshots.Failure(description: "missing reader preview") }
      try expect(settles { preview.loaded && FileReaderMarker.hasKeyboard } && m.findInReader(), "Find requested in the preview")
      m.focusPane(chat.id)
      try expect(settles { preview.editor.text.window === window && chatHasKeyboard }, "back in chat while the reader mounts")
      Snapshots.spin(0.15)
      try expect(chatHasKeyboard && !preview.editor.scroll.isFindBarVisible, "the reader drops a stale Find")
      m.toggleReaderExpanded()
      try expect(m.findInReader() && settles { preview.editor.scroll.isFindBarVisible }, "Find opens when still in the reader")
    }
    m.openFile("package.json", in: chat.id)
    try expect(m.readerExpanded && settles { FileReaderMarker.hasKeyboard }, "another file opened over the chats has the keyboard")
    m.showPalette = true
    window.makeFirstResponder(nil)
    FileReaderMarker.takeKeyboard()
    try expect(marker()?.handlesEscape(esc) == false && !FileReaderMarker.hasKeyboard, "not from under the palette")
    m.showPalette = false
    m.openFile("Read.md", in: chat.id)
    try expect(m.renameFile("Read.md", to: "Moved.md", cwd: checkout.path, thread: chat.id) == nil && m.reader?.title == "Moved.md", "renamed, it follows")
    m.forgetCheckouts(removed: checkout.path)
    try expect(m.reader == nil && !m.readerExpanded, "gone with its checkout")
    m.openFile("package.json", in: chat.id)
    m.closeReader()
    try expect(m.reader == nil && m.changesShown, "closing it shows the changes again")
    m.openFile("package.json", in: chat.id)
    m.toggleChanges()
    try expect(m.reader == nil && m.changesShown, "⇧⌘D goes to the changes")
    m.showDiff = false
    print("file reader: ok")
  }

  /// The whole window, small enough that the files and the column lie over the code: where the keyboard goes,
  /// what puts them away, new chats behind a maximized editor, and one set of changes for
  /// both views.
  private static func checkWindow(tmp: URL, checkout: URL) throws {
    let expect = Snapshots.requirement("window: ")
    let (m, project, chats) = model(tmp, checkout, "window", agents: ["claude", "codex"])
    let bare = Project(name: "bare", path: tmp.appendingPathComponent("bare").path)
    try FileManager.default.createDirectory(atPath: bare.path, withIntermediateDirectories: true)
    m.config.unifiedByDefault = true
    m.projects.append(bare)
    let size = CGSize(width: 1000, height: 640)
    let (window, host, close) = editorWindow(RootView(git: ChromeGitMonitor()).environment(\.surfacePreview, .bitmap), m, size)
    defer { close() }
    func settles(_ done: () -> Bool) -> Bool { host.settles(upTo: 4, done) }
    var responder: String { window.firstResponder.map { String(reflecting: type(of: $0)) } ?? "none" }
    var chatHasKeyboard: Bool { window.firstResponder is ComposerNSTextView }
    var searching: Bool { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
    /// As a person presses it: after what the last step set off (a message box learning that the
    /// keyboard has left it) has run its course.
    func escape() {
      Snapshots.spin(0.1)
      window.press(53)
    }

    // One message for a checkout, in either view, and nothing to act on until Git is read again.
    try expect(settles { m.windowWidth == size.width && !host.descendants(of: ComposerNSTextView.self).isEmpty }, "the window is up")
    m.openChanges()
    let changes = m.changes(in: checkout.path)
    try expect(settles { changes.isOnScreen && changes.loaded && !changes.status.files.isEmpty }, "the panel reads the changes")
    changes.commitMessage = "half a message"
    m.openInCode("package.json", in: chats[0].id)
    try expect(settles { !changes.isOnScreen } && !changes.loaded && changes.status.files.isEmpty && changes.diff == nil,
      "away, only the message is kept")
    let head = Git.status(checkout.path)?.head
    changes.commit()
    changes.stageAll()
    Snapshots.spin(0.3)
    try expect(!changes.committing && Git.status(checkout.path)?.head == head && !Git.changedFiles(checkout.path).contains { $0.area == .staged },
      "nothing acts on a list that isn't fresh")
    m.openChanges()
    try expect(m.changes(in: checkout.path) === changes && settles { changes.loaded && !changes.status.files.isEmpty }
      && changes.commitMessage == "half a message", "the tab has the same message, over a new read")
    guard let dock = m.markdownDock, let doc = dock.selected else { throw Snapshots.Failure(description: "no dock") }

    // ⇧⌘M in a small window with nothing open: the files, over the code.
    m.removeMarkdown(doc, from: dock)
    dock.showsChanges = false
    m.hideMarkdownPanel()
    try expect(settles { m.sidebarVisible && m.columnShown && m.peek == nil }, "the column is beside the agents")
    m.showCode()
    try expect(m.peek == .column && m.filesShown, "⇧⌘M shows the files at once")
    try expect(settles { searching }, "with the keyboard in their search field: \(responder)")
    escape()
    try expect(m.peek == nil, "Esc puts them away")
    // Ask before the outgoing column has restored its old responder.
    m.focusPane(chats[0].id)
    try expect(settles { chatHasKeyboard }, "in the chat: \(responder)")
    m.toggleFiles()
    try expect(settles { searching }, "⇧⌘E moves the keyboard into the files: \(responder)")
    escape()
    try expect(m.peek == nil && settles { chatHasKeyboard }, "and Esc gives it back to the message box: \(responder)")
    m.showChats()
    try expect(settles { m.peek == .column && !chatHasKeyboard && window.firstResponder !== window }, "the chats hold it too: \(responder)")
    escape()
    try expect(m.peek == nil && settles { chatHasKeyboard }, "and give it back: \(responder)")

    // A picture picked in the files opens in the editor like any file, and puts them away.
    let shotFile = checkout.appendingPathComponent("shot.png")
    let bitmap = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 48, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    try bitmap?.representation(using: .png, properties: [:])?.write(to: shotFile)
    defer { try? FileManager.default.removeItem(at: shotFile) }
    m.showFiles()
    try expect(m.peek == .column && m.filesShown, "the files are over the code")
    m.openInCode("shot.png", in: checkout.path)
    try expect(m.peek == nil && dock.selected?.title == "shot.png", "a picture opens in the editor")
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
      let sheet = Snapshots.beginCheckSheet(in: window)
      dock.takeKeyboard()
      Snapshots.spin(0.2)
      let waited = (window.firstResponder as? NSView)?.isDescendant(of: viewer.view) != true
      window.endSheet(sheet)
      try expect(waited && settles { (window.firstResponder as? NSView)?.isDescendant(of: viewer.view) == true },
        "a picture waits for its sheet to close: \(responder)")
      m.focusPane(chats[0].id)
      try expect(settles { chatHasKeyboard }, "back to the chat after viewing the picture")
    }
    if let shot = dock.selected { m.removeMarkdown(shot, from: dock) }

    // Whatever was found, or asked for elsewhere, puts the files away.
    func puts(_ what: String, _ act: () -> Void) throws {
      m.showCode()
      m.showFiles()
      try expect(m.peek == .column && m.filesShown, "open before \(what)")
      act()
      try expect(m.peek == nil, what + " puts the files away")
      m.leaveBoards()
      m.peek = nil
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
    m.openInCode("blob.bin", in: chats[0].id)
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
    m.openChanges()
    try expect(m.changesShown && m.workPlace?.cwd == bare.path && m.workPlace?.thread == nil, "project changes without a chat")
    m.toggleChanges()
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
    let expect = Snapshots.requirement(live ? "live: " : "")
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
    guard let doc = m.markdownDock?.selected else { throw Snapshots.Failure(description: "no document") }
    let tv = doc.editor.text
    try wait("mounted") { tv.window === window && doc.loaded }
    try expect(tv.inlinePredictionType == .no && !tv.isAutomaticTextCompletionEnabled,
      "system suggestions can't cover the language server's list")
    if #available(macOS 15, *) {
      try expect(tv.mathExpressionCompletionType == .no, "no math completion in code")
    }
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
    let blank = (tv.string as NSString).range(of: "  \n}").location + 2
    tv.setSelectedRange(NSRange(location: blank, length: 0))
    for c in "help" { undo.grouped { tv.insertText(String(c), replacementRange: tv.selectedRange()) } }
    try wait("names are offered") { doc.editor.completion.shown && doc.editor.completion.items.first?.filter.hasPrefix("helper") == true }
    try expect(window.firstResponder === tv && !doc.editor.completion.items.contains { $0.label == "other" }, "only what matches")
    if !live {
      Snapshots.spin(0.2)
      try window.contentView?.writePNG(to: shots.dir.appendingPathComponent("editor-completion.png"))
    }
    undo.grouped { tv.insertTab(nil) }
    try expect(tv.string.contains("\n  helper(") && !doc.editor.completion.shown, "Tab takes the name: \(tv.string)")
    if !live { try expect((tv.string as NSString).substring(from: tv.selectedRange().location).hasPrefix("n)"), "the caret is inside the call") }
    undo.undo()

    // The pointer over a name finds it, and finds nothing where the Ask button lies on top.
    if !live, let layout = tv.layoutManager, let container = tv.textContainer {
      let name = (tv.string as NSString).range(of: "helper(1)").location + 2
      let glyph = layout.glyphIndexForCharacter(at: name)
      let box = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
      let origin = tv.textContainerOrigin
      let point = tv.convert(NSPoint(x: box.midX + origin.x, y: box.midY + origin.y), to: nil)
      try expect(tv.hovered(at: point) == name, "hover finds the name under the pointer")
      let draft = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 25))
      window.contentView?.addSubview(draft)
      window.makeFirstResponder(draft)
      try expect(window.firstResponder === draft && tv.hovered(at: point) == nil, "a late hover stays closed while editing elsewhere")
      window.makeFirstResponder(tv)
      draft.removeFromSuperview()
    }

    // The list belongs to its word: with the caret elsewhere, Return is only Return.
    if !live {
      let before = tv.string
      undo.grouped { tv.insertText("h", replacementRange: tv.selectedRange()) }
      try wait("offered again") { doc.editor.completion.shown }
      tv.moveLeft(nil)
      try expect(!doc.editor.completion.shown, "moving the caret closes the list")
      undo.undo()
      try expect(tv.string == before, "as it was")

      // An IME can start while the server's list is on screen. Its candidates take priority.
      undo.grouped { tv.insertText("h", replacementRange: tv.selectedRange()) }
      try wait("shown before composing") { doc.editor.completion.shown }
      undo.grouped {
        let mark = NSRange(location: tv.selectedRange().location - 1, length: 1)
        tv.setMarkedText("h", selectedRange: NSRange(location: 1, length: 0), replacementRange: mark)
      }
      try expect(tv.hasMarkedText() && !doc.editor.completion.shown && !doc.editor.completion.accept(),
        "the input method has the only completion list")
      undo.grouped { tv.unmarkText() }
      doc.text = before
      doc.editor.update(m.config.editor)
    }

    // Not in a comment, where Return has to stay Return.
    if !live {
      tv.setSelectedRange(NSRange(location: 0, length: 0))
      undo.grouped { tv.insertText("// ", replacementRange: tv.selectedRange()) }
      undo.grouped { tv.insertText("h", replacementRange: tv.selectedRange()) }
      Snapshots.spin(0.5)
      try expect(!doc.editor.completion.shown, "nothing is offered in a comment")
      doc.text = try String(contentsOf: use, encoding: .utf8)
      doc.editor.update(m.config.editor)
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
      throw Snapshots.Failure(description: "problem gone")
    }
    doc.editor.fixWithAgent(problem)
    try expect(doc.asking && doc.askText.hasPrefix("Fix this error: ") && doc.caret == EditorCaret(lines: 2...2, selected: true), "Fix with Agent")
    if !live {
      shots.shot("editor-problem", CGSize(width: 700, height: 420), settle: 0.8) { panel(m.markdownDock!, .push, 700) }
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
      guard let foreign = m.markdownDock?.selected else { throw Snapshots.Failure(description: "no foreign file") }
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
        throw Snapshots.Failure(description: "a missing server is explained: \(doc.languageStatus), \(m.languageServers.running) running, trusted \(m.allowsIntelligence(doc))")
      }
    }
    m.languageServers.stopAll()
    doc.asking = false
    doc.askText = ""
    print("editor intelligence\(live ? ", SourceKit-LSP" : ""): ok")
  }

  /// Tabs come back unread, in order, on the line they were left, and a deleted one goes quietly.
  private static func checkTabs(_ m: AppModel, tmp: URL) throws {
    let expect = Snapshots.requirement()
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
    guard let back = next.markdownDock, let first = back.selected else { throw Snapshots.Failure(description: "no tabs back") }
    try expect(next.markdownDocks.count == 1 && back.isShown && first.title == doc.title && back.docs.allSatisfy { !$0.loaded }, "restored, unread")
    try expect(next.editorTabs[id] == tabs, "saving again before reading loses nothing")
    let size = CGSize(width: 700, height: 400)
    let window = Snapshots.mount(panel(back, .push, 700), next, size: size).window
    defer {
      window.discard()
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
    let tmp = Snapshots.tempDirectory("editor-layouts")
    let checkout = tmp.appendingPathComponent("walrus")
    let files = ["Sources/App/Measure.swift", "Sources/App/Main.swift", "Sources/Core/Store.swift", "Tests/StoreTests.swift", "README.md"]
    for file in files {
      let url = checkout.appendingPathComponent(file)
      try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? committed.write(to: url, atomically: true, encoding: .utf8)
    }
    for args in [["init", "-q"], ["add", "."], ["commit", "-qm", "one"]] { _ = try? Snapshots.git(checkout.path, args) }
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
        m.stage([project], chats)
        for chat in chats { _ = m.session(for: chat, cachedItems: Array(DemoData.items.prefix(4))) }
        if panes > 1 { m.placeThread(chats[1].id, beside: chats[0].id, edge: .trailing) }
        if panes > 2 {
          m.placeThread(chats[2].id, beside: chats[0].id, edge: .bottom)
          m.placeThread(chats[3].id, beside: chats[1].id, edge: .bottom)
        }
        m.activatePane(chats[0].id)
        for file in files.prefix(3) { m.openInCode(file, in: chats[0].id) }
        m.sideTool = withFiles ? .files : .chats
        Snapshots.Renderer(dir: r.dir, model: m).shot(
          "layout-\(panes)\(withFiles ? "-files" : "")", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
        if panes == 1, withFiles {
          let shots = Snapshots.Renderer(dir: r.dir, model: m)
          m.sideTool = .sourceControl
          shots.shot("layout-source-control", CGSize(width: 1440, height: 860), settle: 1.2) { RootView(git: git) }
          m.sidebarVisible = false
          shots.shot("layout-tool-strip", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
          m.sidebarVisible = true
          m.sideTool = .files
          glass(r, m, git)
          FilesSnapshots.checkoutLayouts(r, m, project: project, chats: chats)
        }
        if panes == 1 { splits(r, m, git, files: withFiles) }
        if panes == 4, !withFiles {
          let shots = Snapshots.Renderer(dir: r.dir, model: m)
          // One of the others wants an answer while you are in the code.
          m.existingSession(chats[1].id)?.status = .needsInput
          m.existingSession(chats[2].id)?.status = .working
          m.attention = 1
          m.running = 1
          shots.shot("layout-small", CGSize(width: 1000, height: 640), settle: 0.7) { RootView(git: git) }
          m.sideTool = .files
          m.peek = .column
          shots.shot("layout-small-peek", CGSize(width: 1000, height: 640), settle: 0.7) { RootView(git: git) }
          m.sideTool = .chats
          shots.shot("layout-small-peek-column", CGSize(width: 1000, height: 640), settle: 0.7) { RootView(git: git) }
          m.peek = nil
          shots.shot("layout-medium-files", CGSize(width: 1200, height: 760), settle: 0.7) { RootView(git: git) }
          m.peek = nil
          m.openChanges()
          shots.shot("layout-changes-small", CGSize(width: 1000, height: 640), settle: 1.2) { RootView(git: git) }
          shots.shot("layout-changes", CGSize(width: 1440, height: 860), settle: 1.2) { RootView(git: git) }
          m.toggleMaximizedEditor()
          shots.shot("layout-changes-maximized", CGSize(width: 1440, height: 860), settle: 1.2) { RootView(git: git) }
          m.toggleChanges()
          shots.shot("layout-maximized", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
          m.showTerminal = true
          shots.shot("layout-terminal-maximized", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
          m.toggleMaximizedEditor()
          shots.shot("layout-terminal-code", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
          shots.shot("layout-terminal-small", CGSize(width: 1000, height: 640), settle: 0.7) { RootView(git: git) }
          m.toggleTerminalFill()
          shots.shot("layout-terminal-filled", CGSize(width: 1000, height: 640), settle: 0.7) { RootView(git: git) }
          m.showTerminal = false
          m.markdownDock?.selected?.text += "// edited\n"
          m.toggleMarkdownPanel()
          shots.shot("layout-agents", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
          m.showTerminal = true
          m.newTerminalTab()
          let place = TerminalPlace(chats[0]), tabs = TerminalTabStore.shared
          tabs.note(command: "npm run dev", in: tabs.tabs(for: place)[0].id, for: place)
          shots.shot("layout-terminal-agents", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
          shots.shot("layout-terminal-agents-small", CGSize(width: 1000, height: 640), settle: 0.7) { RootView(git: git) }
          m.showTerminal = false
          tabs.removeAll(for: .thread(chats[0].id))
          m.saveTerminalCommands([.init(name: "Everything", line: "npm run lint && npm test"), .init(line: "make release")], for: project.id)
          shots.shot("terminal-saved-commands", CGSize(width: 520, height: 280)) {
            SavedCommandsSheet(request: SavedCommandsRequest(project: m.projects[0], adding: true))
          }
          for doc in m.markdownDock?.docs ?? [] {
            if let dock = m.markdownDock { m.removeMarkdown(doc, from: dock) }
          }
          m.showDiff = false
          for (name, file) in [("code", "Sources/App/Measure.swift:8"), ("document", "Docs.md")] {
            m.openFile(file, in: chats[0].id)
            shots.shot("layout-reader-\(name)", CGSize(width: 1440, height: 860), settle: 0.8) { RootView(git: git) }
          }
          shots.shot("layout-reader-small", CGSize(width: 1000, height: 640), settle: 0.8) { RootView(git: git) }
          m.toggleReaderExpanded()
          shots.shot("layout-reader-expanded", CGSize(width: 1440, height: 860), settle: 0.8) { RootView(git: git) }
          m.closeReader()
          m.showCode()
          shots.shot("layout-empty", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
          m.toggleMaximizedEditor()
          m.markdownDock?.split(.trailing)
          shots.shot("layout-empty-split-maximized", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
          m.markdownDock.map { $0.dissolvePane($0.panes.focused) }
          m.toggleMaximizedEditor()
          m.openInCode("README.md", in: chats[0].id)
          m.showDiff = false
          shots.shot("layout-document", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
        }
        for doc in m.markdownDock?.docs ?? [] { doc.close() }
      }
    }
  }

  /// The editor split: two beside the chat, three with one stacked, and in a small window.
  private static func splits(_ r: Snapshots.Renderer, _ m: AppModel, _ git: ChromeGitMonitor, files: Bool) {
    guard let dock = m.markdownDock, let chat = m.selection else { return }
    let shots = Snapshots.Renderer(dir: r.dir, model: m), wide = CGSize(width: 1440, height: 860), small = CGSize(width: 1000, height: 640)
    let name = files ? "layout-split-files" : "layout-split"
    dock.focused = true
    m.openInCode("Sources/App/Measure.swift", in: chat)
    dock.split(.trailing)
    m.openInCode("Tests/StoreTests.swift", in: chat)
    shots.shot(name, wide, settle: 0.8) { RootView(git: git) }
    if files { return }
    shots.shot("layout-split-small", small, settle: 0.8) { RootView(git: git) }
    dock.expanded = true
    shots.shot("layout-split-small-no-chat", small, settle: 0.8) { RootView(git: git) }
    dock.expanded = false
    dock.split(.bottom)
    m.openInCode("README.md", in: chat)
    dock.focusPane(dock.panes.ids[0])
    m.toggleMaximizedEditor()
    shots.shot("layout-split-maximized", wide, settle: 0.8) { RootView(git: git) }
    m.toggleMaximizedEditor()
    dock.showsChanges = true
    dock.split(.bottom)
    shots.shot("layout-split-changes", wide, settle: 1.2) { RootView(git: git) }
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
    m.showTerminal = true
    Snapshots.Renderer(dir: r.dir, model: m).shot(
      "layout-terminal-glass", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: git) }
    m.showTerminal = false
  }
}

@MainActor
enum LayoutSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) { EditorSnapshots.layouts(r) }
}

extension AppModel {
  /// Snapshot checks of the editor: a file only opens there from Code.
  func openInCode(_ path: String, in cwd: String, line: Int? = nil) {
    if !showingCode { showCode() }
    openFile(path, in: cwd, line: line)
  }

  func openInCode(_ path: String, in thread: UUID) {
    if let project = threadInfo(for: thread)?.projectID, project != activeProjectID { switchProject(project) }
    if !showingCode { showCode() }
    openFile(path, in: thread)
  }
}
