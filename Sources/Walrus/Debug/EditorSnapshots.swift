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
    shots.shot("editor-ask", CGSize(width: 620, height: 170), settle: 0.4) { EditorAskPanel(doc: doc) {} }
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
    try expect(Snapshots.wait(upTo: 3, step: 0.03) { !(window.firstResponder is ComposerNSTextView) } && m.codeHidesPanes,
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
    // Too narrow for both: the pane wins and the window goes back to the agents.
    _ = settle([])
    m.codeIsNarrow = true
    m.focusPane(chats[0].id)
    m.codeIsNarrow = false
    try expect(!m.showingCode && dock.docs.count == 1, "no room: back to the agents")
    window.makeFirstResponder(nil)
    Snapshots.spin(0.3)
    m.toggleZoom(chats[0].id)
    m.showCode()
    try expect(settle([chats[1].id, chats[2].id]), "code beside the zoomed chat: beside \(chats.firstIndex { $0.id == m.codeViewPane }.map(String.init) ?? "none"), covered \(m.markdownCoveredPanes.compactMap { id in chats.firstIndex { $0.id == id } }.sorted()), code \(m.showingCode), alone \(dock.expanded) \(m.codeIsNarrow), zoomed \(chats.firstIndex { $0.id == m.workspace.zoomed } ?? -1)")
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
    _ = Shell.run(["git", "-C", checkout.path, "init", "-q"])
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
        if withFiles { m.openInspector(.files) }
        Snapshots.Renderer(dir: r.dir, model: m).shot(
          "layout-\(panes)\(withFiles ? "-files" : "")", CGSize(width: 1440, height: 860), settle: 0.7) { RootView() }
        if panes == 4, !withFiles {
          let shots = Snapshots.Renderer(dir: r.dir, model: m)
          // One of the others wants an answer while you are in the code.
          m.existingSession(chats[1].id)?.status = .needsInput
          m.existingSession(chats[2].id)?.status = .working
          shots.shot("layout-small", CGSize(width: 1000, height: 640), settle: 0.7) { RootView() }
          m.markdownDock?.selected?.text += "// edited\n"
          m.toggleMarkdownPanel()
          shots.shot("layout-agents", CGSize(width: 1440, height: 860), settle: 0.7) { RootView() }
          for doc in m.markdownDock?.docs ?? [] {
            if let dock = m.markdownDock { m.removeMarkdown(doc, from: dock) }
          }
          m.showCode()
          shots.shot("layout-empty", CGSize(width: 1440, height: 860), settle: 0.7) { RootView() }
          m.openFile("README.md", in: chats[0].id)
          m.showDiff = false
          shots.shot("layout-document", CGSize(width: 1440, height: 860), settle: 0.7) { RootView() }
        }
        for doc in m.markdownDock?.docs ?? [] { doc.close() }
      }
    }
  }
}

@MainActor
enum LayoutSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) { EditorSnapshots.layouts(r) }
}
