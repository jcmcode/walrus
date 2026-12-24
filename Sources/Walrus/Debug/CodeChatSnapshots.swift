import AppKit
import SwiftUI
import WalrusCore

/// The chat beside the code: its header, hidden and closed, the one-click questions, and handing
/// code over as a new task. Drives a real model in a throwaway repository and prints
/// `code chat: ok`; the `layout-chat-*` pictures are the whole window.
@MainActor
enum CodeChatSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("walrus-code-chat-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    do {
      try run(r, tmp: tmp)
      print("code chat: ok")
    } catch { Snapshots.fail("code chat: \(error)") }
  }

  private static func run(_ r: Snapshots.Renderer, tmp: URL) throws {
    func expect(_ ok: Bool, _ what: String) throws { if !ok { throw MarkdownSnapshots.Failure(description: what) } }
    let checkout = tmp.appendingPathComponent("app"), tree = tmp.appendingPathComponent("app-tree")
    func git(_ args: [String]) throws {
      let result = Shell.run(["git", "-C", checkout.path] + args)
      try expect(result.ok, "git \(args): \(result.stderr)")
    }
    let source = checkout.appendingPathComponent("Sources/Measure.swift")
    let code = "/// The widest row.\nfunc widest(_ rows: [String]) -> Int {\n  var best = 0\n  for row in rows { best = max(best, row.count) }\n  return best\n}\n"
    try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
    try code.write(to: source, atomically: true, encoding: .utf8)
    try "# App\n".write(to: checkout.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
    try git(["init", "-q", "-b", "main"])
    try git(["add", "."])
    try git(["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgSign=false", "commit", "-qm", "one"])
    try git(["worktree", "add", "-q", "-b", "fix/widest", tree.path])

    let project = Project(name: "app", path: checkout.path)
    let bare = Project(name: "notes", path: tmp.appendingPathComponent("notes").path)
    let front = ThreadInfo(projectID: project.id, agent: "claude", title: "Tidy the table layout", cwd: checkout.path, branch: "main")
    let second = ThreadInfo(projectID: project.id, agent: "codex", title: "Migration tests", cwd: checkout.path, branch: "main")
    let away = ThreadInfo(
      projectID: project.id, agent: "codex", title: "Widest row", cwd: tree.path, branch: "fix/widest", isWorktree: true)
    let m = Snapshots.scratchModel(in: tmp)
    // Isolated runs must not start an agent: these exit at once.
    m.config.agents = [
      AgentSpec(id: "claude", name: "Claude", command: ["/usr/bin/false"]),
      AgentSpec(id: "codex", name: "Codex", command: ["/usr/bin/false"]),
    ]
    m.previewInstalledAgents(["claude", "codex"])
    m.config.worktreeRoot = tmp.appendingPathComponent("worktrees").path
    m.config.browserEnabled = false
    m.config.subagentsEnabled = false
    m.projects = [project, bare]
    m.threads = [front, second, away]
    for chat in m.threads { _ = m.session(for: chat, cachedItems: Array(DemoData.items.prefix(4))) }
    m.selection = front.id
    m.openFile("Sources/Measure.swift", in: front.id)
    guard let dock = m.markdownDock, let doc = dock.selected else { throw MarkdownSnapshots.Failure(description: "no file") }
    m.sidebarVisible = true

    let monitor = ChromeGitMonitor()
    monitor.preview(
      cwd: checkout.path, summary: Git.statusRaw(checkout.path).map { GitSyncSummary(Git.parseStatus($0)) }, pr: nil)
    let shots = Snapshots.Renderer(dir: r.dir, model: m)
    func shot(_ name: String, _ size: CGSize = CGSize(width: 1440, height: 860)) {
      shots.shot("layout-chat-" + name, size, settle: 0.7) { RootView(git: monitor) }
    }

    shot("one")
    shot("one-small", CGSize(width: 1000, height: 640))
    m.toggleChatBesideEditor()
    m.existingSession(front.id)?.status = .needsInput
    try expect(m.codeHidesPanes && m.hiddenChat == front.id && m.workspace.active == front.id && m.canStepPanes, "hidden, not closed")
    shot("hidden")
    m.stepPane(by: 1)
    try expect(!m.codeHidesPanes && m.workspace.active == front.id, "⌥⌘→ brings back the only chat")

    // Mounted from here on, for what the keyboard does.
    let size = CGSize(width: 1300, height: 800)
    let host = NSHostingView(rootView: RootView(git: monitor).environment(m).frame(width: size.width, height: size.height))
    let window = Snapshots.hiddenWindow(host, size: size)
    defer {
      window.contentView = nil
      window.close()
      for dock in m.markdownDocks.values { for doc in dock.docs { doc.close() } }
    }
    func settles(_ done: () -> Bool) -> Bool {
      Snapshots.wait(upTo: 5, step: 0.03) {
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        return done()
      }
    }
    let text = doc.editor.text
    var chatHasKeyboard: Bool { window.firstResponder is ComposerNSTextView }

    // Closing the only chat. The agent at work goes on, and nothing takes its place.
    m.existingSession(front.id)?.status = .working
    m.focusPane(front.id)
    try expect(settles { chatHasKeyboard }, "in the chat")
    m.closeAnyPane(front.id)
    func closed() -> Bool {
      m.workspace.root == nil && m.showingCode && m.codeHidesPanes && m.workPlace?.cwd == checkout.path
    }
    try expect(closed() && m.closedChat?.id == front.id && m.chromeThread?.id == front.id, "closed")
    try expect(m.existingSession(front.id)?.status == .working && m.threadInfo(for: front.id)?.archived == false, "its agent keeps going")
    try expect(m.watchedPane == nil && !m.watchedSessions.contains(front.id), "and its news is news")
    try expect(settles { window.firstResponder === text }, "the keyboard is in the code: \(String(describing: window.firstResponder))")
    m.archiveThread(second)
    m.removeFromWorkspace(UUID())
    m.switchProject(project.id)
    try expect(closed(), "it stays closed")
    m.switchProject(bare.id)
    m.switchProject(project.id)
    try expect(closed() && m.closedChat?.id == front.id, "through another project too")
    shot("closed")
    m.hideMarkdownPanel()
    try expect(!m.showingCode && m.workspace.root == nil && m.closedChat == nil, "Agents has a new chat")
    shot("closed-agents")
    m.showCode()
    try expect(closed(), "and the code is as it was")
    m.openInspector(.diff)
    try expect(m.changesShown, "with its changes")
    dock.showsChanges = false
    m.bringBackChat()
    try expect(!m.codeHidesPanes && m.workspace.active == front.id && dock.checkout == nil && !dock.emptied, "back again")

    // What is asked of a closed chat opens it.
    m.closeAnyPane(front.id)
    m.insertIntoComposer("see this", thread: front.id)
    try expect(m.workspace.active == front.id && !m.codeHidesPanes, "an insert shows it")
    m.drafts[front.id] = nil

    // The files follow a chat opened next, and stay where the user put them.
    m.closeAnyPane(front.id)
    m.selection = away.id
    try expect(m.workPlace?.cwd == tree.path && !m.codeHidesPanes, "another chat brings its checkout")
    m.closeAnyPane(away.id)
    try expect(m.workPlace?.cwd == tree.path && dock.checkout == tree.path, "which stays when it is closed")
    m.selection = front.id
    dock.checkout = tree.path
    m.closeAnyPane(front.id)
    m.bringBackChat()
    try expect(dock.checkout == tree.path && m.workPlace?.cwd == tree.path, "a picked checkout is the user's")
    dock.checkout = nil

    // The pictures took the text view along; a tab away and back mounts it here again.
    func remount() throws {
      dock.showsChanges = true
      _ = settles { host.descendants(of: CodeTextView.self).isEmpty }
      dock.showsChanges = false
      try expect(settles { text.window === window && doc.loaded }, "the file is back")
    }

    // One of two: the other is next. A new chat beside the code closes as well.
    m.placeThread(away.id, beside: front.id, edge: .trailing)
    m.showCode()
    shot("two")
    try remount()
    m.closeAnyPane(away.id)
    try expect(m.workspace.threadIDs == [front.id] && !m.codeHidesPanes, "closing one shows the other")
    m.closeAnyPane(front.id)
    try expect(closed() && settles { text.window === window }, "then the code alone")
    m.openNewChat(in: project)
    try expect(m.showingCode && !m.codeHidesPanes, "a new chat beside the code")
    try expect(settles { text.window === window }, "with the file on show")
    try expect(settles { chatHasKeyboard }, "ready to type: \(String(describing: window.firstResponder))")
    shot("new")
    m.closeNewChatBesideCode()
    try expect(closed() && m.newChatProject == nil, "and closed")
    m.bringBackChat()
    // Both in one turn: the editor moves to a new place in the window, and isn't left behind.
    try expect(settles { text.window === window }, "the file beside the chat")
    for _ in 0..<3 {
      m.closeAnyPane(front.id)
      m.openNewChat(in: project)
      try expect(settles { text.window === window && host.descendants(of: ComposerNSTextView.self).count == 1 }, "closed and opened at once, the file stays")
      m.closeNewChatBesideCode()
      m.bringBackChat()
      try expect(settles { text.window === window }, "and the other way")
    }
    m.existingSession(front.id)?.status = .idle

    // One click's question, from a maximized editor: sent, seen, and the keyboard stays.
    func asked(_ id: UUID, _ what: String) -> Bool {
      guard let session = m.existingSession(id) else { return false }
      return session.items.contains { $0.kind == .user && $0.text.contains(what) } || session.queued.contains { $0.contains(what) }
    }
    try remount()
    doc.editor.select(lines: 2...6)
    window.makeFirstResponder(text)
    m.toggleMaximizedEditor()
    let event = NSEvent.mouseEvent(
      with: .rightMouseDown, location: text.convert(NSPoint(x: 60, y: 30), to: nil), modifierFlags: [], timestamp: 0,
      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    guard let menu = text.menu(for: event) else { throw MarkdownSnapshots.Failure(description: "no menu") }
    try expect(Array(menu.items.map(\.title).prefix(6))
      == ["Ask Agent About Selection…", "Explain", "Review", "Fix", "Write Tests", "Hand Off as New Task…"], "menu: \(menu.items.map(\.title))")
    menu.performActionForItem(at: 1)
    let explain = EditorQuickAsk.explain.instruction(selection: true)
    try expect(settles { asked(front.id, "Sources/Measure.swift:2-6\n```swift\nfunc widest") && asked(front.id, explain) }, "Explain is sent")
    try expect(settles { !m.editorMaximized && !m.codeHidesPanes }, "and the chat is shown")
    try expect(window.firstResponder === text, "the keyboard stays in the code")

    // Never over a half-written message.
    m.drafts[front.id] = "Also,"
    m.quickAsk(doc, EditorQuickAsk.review.instruction(selection: true))
    try expect(settles { (m.drafts[front.id] ?? "").contains("Review this code") }, "joins the draft")
    try expect(m.drafts[front.id]?.hasPrefix("Also,") == true && !asked(front.id, "Review this code"), "unsent")
    m.drafts[front.id] = nil

    // To the chat the panel shows, when the user picked one there.
    m.unarchiveThread(second)
    if let back = m.threadInfo(for: second.id) { _ = m.session(for: back, cachedItems: []) }
    m.selection = front.id
    doc.askRequests += 1
    doc.askTarget = .chat(second.id)
    doc.askText = "half a question"
    shots.shot("editor-ask-quick", CGSize(width: 620, height: 190), settle: 0.4) { EditorAskCard(doc: doc, host: doc.editor) {} }
    shots.shot("editor-ask-quick-narrow", CGSize(width: 230, height: 190), settle: 0.4) { EditorAskCard(doc: doc, host: doc.editor) {} }
    shot("ask")
    try remount()
    m.quickAsk(doc, EditorQuickAsk.tests.instruction(selection: true))
    try expect(settles { asked(second.id, "Write tests for this code") } && m.workspace.active == second.id, "the picked chat gets it")
    try expect(doc.askText == "half a question", "what was typed stays")
    doc.asking = false
    try expect(doc.askTarget == nil, "a pick lasts as long as the panel")
    m.selection = front.id

    // The whole change set, by name.
    try (code + "// more\n").write(to: source, atomically: true, encoding: .utf8)
    let changes = m.changes(in: checkout.path)
    changes.status = Git.parseStatus(Git.statusRaw(checkout.path) ?? "")
    m.explainChanges(changes, in: front.id)
    try expect(settles { asked(front.id, "Changed file:\n- Sources/Measure.swift") }, "explain these changes")
    try expect(settles { doc.text.hasSuffix("// more\n") }, "the editor follows the disk")

    // A new task: here, and in a worktree that has what is being worked on.
    doc.editor.select(lines: 3...3)
    doc.text += "// unsaved\n"
    var draft: HandoffDraft?
    func open() throws {
      m.openEditorTask(doc, instruction: "Start at one")
      try expect(settles { m.handoffDraft != nil }, "the sheet opens")
      draft = m.handoffDraft
      try expect(settles { draft?.canCreateWorktree == true }, "it knows the checkout")
    }
    try open()
    try expect(!doc.isDirty && (try String(contentsOf: source, encoding: .utf8)).hasSuffix("// unsaved\n"), "saved first")
    try expect(draft?.message == "Sources/Measure.swift:3\n```swift\n  var best = 0\n```\n\nStart at one", "what is sent: \(draft?.message ?? "")")
    try expect(draft?.phase == .review && draft?.includeChanges == true && draft?.uncommitted == 1, "carries the file's changes")
    shots.shot("handoff-task", CGSize(width: 480, height: 590), settle: 0.4) { HandoffSheet(draft: draft!) }
    draft?.newWorktree = true
    draft?.includeChanges = false
    shots.shot("handoff-task-worktree", CGSize(width: 480, height: 590), settle: 0.4) { HandoffSheet(draft: draft!) }
    draft?.instruction = " "
    m.launchHandoff(draft!)
    try expect(draft?.phase == .review && draft?.error != nil, "code with nothing to do isn't sent")
    m.dismissHandoff()
    for worktree in [false, true] {
      try open()
      draft?.recipient = "codex"
      draft?.newWorktree = worktree
      let before = Set(m.threads.map(\.id))
      m.launchHandoff(draft!)
      try expect(settles { m.handoffDraft == nil }, "started: \(draft?.error ?? "")")
      guard let new = m.threads.first(where: { !before.contains($0.id) }) else { throw MarkdownSnapshots.Failure(description: "no task") }
      let file = URL(fileURLWithPath: new.cwd).appendingPathComponent("Sources/Measure.swift")
      try expect(new.agent == "codex" && new.title == "Start at one" && new.isWorktree == worktree
        && (new.cwd == checkout.path) != worktree && m.workspace.active == new.id && !m.codeHidesPanes, "task: \(new)")
      try expect((try String(contentsOf: file, encoding: .utf8)).hasSuffix("// unsaved\n"), "with the edits")
      try expect(settles { asked(new.id, "Start at one") }, "and the words")
    }

    // Somebody picked in the panel who can't take it any more isn't replaced by another agent.
    func messages() -> Int { m.threads.reduce(0) { $0 + (m.existingSession($1.id)?.items.filter { $0.kind == .user }.count ?? 0) } }
    m.selection = front.id
    doc.askRequests += 1
    doc.askTarget = .chat(second.id)
    m.archiveThread(second)
    var count = (m.threads.count, messages())
    m.quickAsk(doc, "To nobody else")
    Snapshots.spin(0.5)
    try expect(m.askTarget(doc) == nil && m.threads.count == count.0 && messages() == count.1, "an archived pick is refused")
    try expect(m.noAskTarget(doc).contains("Migration tests"), "by name: \(m.noAskTarget(doc))")
    var outcome: AppModel.EditorAskOutcome?
    m.askAgent(doc, instruction: "To nobody else", target: .chat(second.id), send: true) { outcome = $0 }
    try expect(settles { outcome != nil }, "answered")
    if case .failed = outcome {} else { throw MarkdownSnapshots.Failure(description: "sent to an archived chat: \(outcome!)") }
    doc.askTarget = .newChat(agent: "gone")
    try expect(m.askTarget(doc) == nil, "nor is an agent that was turned off")
    doc.asking = false

    // A file in a worktree nobody works in, inside the project's own folder, where a chat in the
    // main checkout seems to hold it. Work about it goes there and nowhere else.
    let lone = checkout.appendingPathComponent(".trees/lone")
    try git(["worktree", "add", "-q", "-b", "lone", lone.path])
    let only = lone.appendingPathComponent("Only.swift")
    try "let only = 1\n".write(to: only, atomically: true, encoding: .utf8)
    for args in [["add", "."], ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgSign=false", "commit", "-qm", "two"]] {
      try expect(Shell.run(["git", "-C", lone.path] + args).ok, "commit in the worktree")
    }
    let loneHead = Git.resolveCommit(lone.path)
    m.chooseCheckout(lone.path)
    m.openFile("Only.swift", in: lone.path)
    guard let stray = dock.selected, stray.title == "Only.swift", stray.loaded else { throw MarkdownSnapshots.Failure(description: "not open") }
    try expect(m.editorTargets(stray).isEmpty, "no chat works there: \(m.editorTargets(stray).map(\.title))")
    // The composer's line about the open file follows the same rule, and so does the code map.
    m.sendsEditorContext = true
    try expect(m.addingEditorContext(to: "Hi", for: front) == "Hi", "a chat around the worktree isn't told of its file")
    m.sendsEditorContext = false
    m.openCodeMap(project)
    try expect(m.gitGraphCWD == lone.path && m.codeMap?.cwd == lone.path, "the map is of the picked checkout: \(m.gitGraphCWD ?? "")")
    m.closeGitGraph()
    count.0 = m.threads.count
    m.quickAsk(stray, "Explain only")
    try expect(settles { m.threads.count == count.0 + 1 }, "a new chat")
    let there = m.threads.last!
    try expect(there.cwd == lone.path && there.branch == "lone" && settles { asked(there.id, "Only.swift (cursor") }, "in that worktree: \(there)")
    try expect(!there.isWorktree && !m.isManagedWorktree(there) && !m.offersWorktreeRemoval(there), "which isn't its own")
    try expect(m.editorTargets(stray).map(\.id) == [there.id] && m.workPlace?.cwd == lone.path, "the next question goes to it")
    if let place = m.editorPlace(only) { try expect(!place.isOutside(there), "and it is at home there") }
    try expect(m.addingEditorContext(to: "Hi", for: there) == "Hi", "switched off")
    m.sendsEditorContext = true
    try expect(m.addingEditorContext(to: "Hi", for: there).contains("Editor context: Only.swift"), "and its chat is told of the file")
    m.sendsEditorContext = false
    // A CSV's questions, also after it was opened from a chat somewhere else.
    try "Part,Count\nPin,4\n".write(to: lone.appendingPathComponent("parts.csv"), atomically: true, encoding: .utf8)
    m.openFile("parts.csv", in: lone.path)
    guard let parts = dock.selected, parts.isCSV else { throw MarkdownSnapshots.Failure(description: "no csv") }
    parts.discussionThread = front.id
    try expect(m.discussionTarget(parts, in: project)?.id == there.id, "a CSV asks in its own checkout")
    let home = dock.docs.first { $0.title == "Measure.swift" }!
    try expect(m.discussionTarget(home, in: project).map { $0.cwd == checkout.path } == true, "and one of the main checkout there")
    // A new name keeps the question and who was picked for it.
    stray.askRequests += 1
    stray.askTarget = .chat(there.id)
    stray.askText = "kept"
    try expect(m.renameFile("Only.swift", to: "Sole.swift", cwd: lone.path, thread: there.id) == nil, "renamed")
    let sole = dock.docs.first { $0.title == "Sole.swift" }
    try expect(sole?.asking == true && sole?.askText == "kept" && sole?.askTarget == .chat(there.id), "with its question and pick")
    sole?.asking = false
    try expect(m.renameFile("Sole.swift", to: "Only.swift", cwd: lone.path, thread: there.id) == nil, "and back")
    // Pictures have no code to ask about; a drawn SVG has no lines.
    let pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
    try Data(base64Encoded: pixel)!.write(to: lone.appendingPathComponent("dot.png"))
    m.openFile("dot.png", in: lone.path)
    try expect(settles { dock.selected?.media != nil }, "the picture is shown")
    try expect(m.askableDocument == nil && !m.editorPaletteItems().contains { $0.id.hasPrefix("ask-") }, "nothing to ask about a picture")
    try "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"9\" height=\"9\">\n<g/></svg>\n".write(
      to: lone.appendingPathComponent("logo.svg"), atomically: true, encoding: .utf8)
    m.openFile("logo.svg", in: lone.path)
    guard let logo = dock.selected, logo.isSVG else { throw MarkdownSnapshots.Failure(description: "no svg") }
    func offered() -> String? { m.editorPaletteItems().first { $0.id == "ask-explain" }?.title }
    logo.mode = .edit
    try expect(settles { logo.editor.text.window === window }, "its code")
    logo.editor.select(lines: 1...2)
    try expect(offered() == "Explain: logo.svg:1-2", "its lines: \(offered() ?? "")")
    logo.mode = .preview
    try expect(offered() == "Explain: logo.svg", "drawn, the file: \(offered() ?? "")")
    m.changeEditor { $0.trimsOnSave = true }
    logo.text = logo.text.replacingOccurrences(of: "<g/>", with: "<g/>   \n")
    var saved: Bool?
    MarkdownPanelActions.save(logo, in: nil, tidy: true) { saved = $0 }
    try expect(settles { saved != nil }, "saved")
    m.changeEditor { $0.trimsOnSave = false }
    let onDisk = try String(contentsOf: lone.appendingPathComponent("logo.svg"), encoding: .utf8)
    try expect(saved == true && !onDisk.contains("/>  ") && onDisk.contains("<g/>\n"), "tidied while drawn: \(onDisk.debugDescription)")
    m.deleteThread(there)
    let renamed = dock.docs.first { $0.title == "Only.swift" }!
    Snapshots.spin(0.5)
    try expect(FileManager.default.fileExists(atPath: only.path), "deleting the chat leaves the worktree")
    m.openEditorTask(renamed, instruction: "Start from two")
    try expect(settles { m.handoffDraft?.canCreateWorktree == true } && m.handoffDraft?.source.cwd == lone.path, "a task starts there too")
    m.handoffDraft?.newWorktree = true
    m.launchHandoff(m.handoffDraft!)
    try expect(settles { m.handoffDraft == nil }, "started: \(m.handoffDraft?.error ?? "")")
    try expect(m.threads.last?.worktreeBaseSHA == loneHead && loneHead != nil, "from that worktree's commit")

    // New files count, whatever `git status` is told to leave out; ignored ones can't come along.
    try git(["config", "status.showUntrackedFiles", "no"])
    try "Secret.swift\n".write(to: lone.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
    for (name, ignored) in [("Fresh.swift", false), ("Secret.swift", true)] {
      try "let a = 1\n".write(to: lone.appendingPathComponent(name), atomically: true, encoding: .utf8)
      m.openFile(name, in: lone.path)
      guard let new = dock.selected, new.title == name else { throw MarkdownSnapshots.Failure(description: "not open: \(name)") }
      m.openEditorTask(new, instruction: "Finish it")
      try expect(settles { m.handoffDraft?.canCreateWorktree == true }, "\(name) read")
      let draft = m.handoffDraft!
      try expect(draft.includeChanges == !ignored && draft.uncommitted > 0, "\(name): \(draft.uncommitted)")
      draft.newWorktree = true
      count.0 = m.threads.count
      let kept = draft.includeChanges
      draft.includeChanges = false
      m.launchHandoff(draft)
      try expect(settles { draft.error != nil } && draft.phase == .review && m.threads.count == count.0, "\(name) would be left behind")
      draft.includeChanges = true
      m.launchHandoff(draft)
      if kept {
        try expect(settles { m.handoffDraft == nil }, "carried: \(draft.error ?? "")")
        try expect(FileManager.default.fileExists(atPath: m.threads.last!.cwd + "/" + name), "it is there")
      } else {
        try expect(settles { draft.phase == .review && draft.error?.contains("ignores") == true }, "ignored: \(draft.error ?? "")")
        m.dismissHandoff()
      }
    }

    // Closed is still closed after a relaunch, in the same checkout.
    m.selection = away.id
    dock.checkout = nil
    m.closeAnyPane(m.workspace.active!)
    while let id = m.workspace.active { m.closeAnyPane(id) }
    let last = m.closedChat, place = m.workPlace?.cwd
    try expect(last != nil && place == last?.cwd, "closed: \(place ?? "")")
    func relaunch(_ tabs: [UUID: EditorTabs]) -> AppModel {
      m.persist()
      m.store.flush()
      return AppModel(store: Store(stateURL: m.store.stateURL, threadsDir: tmp.appendingPathComponent("threads")), savedTabs: tabs)
    }
    let tabs = EditorTabs.decode(EditorTabs.encode(m.editorTabs)!)
    let next = relaunch(tabs)
    try expect(next.activeProjectID == project.id && next.workspace.root == nil && next.codeHidesPanes
      && next.closedChat?.id == last?.id && next.workPlace?.cwd == place && next.hiddenChat == last?.id, "a relaunch keeps it")
    try expect(next.editorTabs[project.id]?.closed == tabs[project.id]?.closed, "and saves it again")
    // The chat is gone and so is the checkout: still nothing opens by itself.
    var stale = tabs
    stale[project.id]?.closed = .init(chat: UUID(), checkout: "/nowhere")
    let bareNext = relaunch(stale)
    try expect(bareNext.workspace.root == nil && bareNext.closedChat == nil && bareNext.markdownDock?.checkout == nil, "stale details are dropped")
    // As an older build saves it.
    var old = tabs
    old[project.id]?.closed = nil
    try expect(relaunch(old).workspace.root != nil, "without the mark a chat opens as before")
    next.bringBackChat()
    try expect(next.workspace.active == last?.id && !next.codeHidesPanes && next.markdownDock?.checkout == nil, "and brings it back")
    for other in [next, bareNext] { for dock in other.markdownDocks.values { for doc in dock.docs { doc.close() } } }
  }
}
