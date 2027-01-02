import AppKit
import GhosttyTerminal
import SwiftUI
import WalrusCore

/// Clicks and types through a real window (a chat with the ⌘J terminal panel open, a terminal split
/// beside it, then a second chat and the code editor) and checks, step by step, which view holds the keyboard, which pane is active and
/// which shell received the typing. Events are posted to the queue and dispatched as
/// `NSApp.run` would, so local monitors (`PaneMouseFocus`, the markdown panel) see them too.
/// The window is not key (isolated runs never activate), which also covers a click that brings
/// Walrus forward from another app.
///
/// Run with `WALRUS_TERMINAL_FOCUS_CHECK=1 WALRUS_SNAPSHOT=/tmp/snaps WALRUS_SNAPSHOT_ONLY=TerminalMode`.
/// Needs tmux; prints a `PASS` / `FAIL` line per step and `terminal focus: ok` at the end.
/// Keep it to the `TerminalMode` area: after `Chrome` (full-screen exits staged in hidden
/// windows) AppKit stops handing clicks to this background app's windows at all.
@MainActor
enum TerminalFocusChecks {
  static func run() {
    setvbuf(stdout, nil, _IOLBF, 0)  // each step shows even if a later one hangs
    let dir = Snapshots.tempDirectory("terminal-focus")
    let model = Snapshots.scratchModel(in: dir)
    let project = Project(name: "Focus check", path: "/tmp")
    let chat = ThreadInfo(projectID: project.id, agent: "codex", title: "Focus check", cwd: "/tmp")
    model.stage([project], [chat])
    _ = model.session(for: chat, cachedItems: Array(DemoData.items.prefix(3)))

    let window = LayoutSoakSnapshots.soak(
      NSHostingView(rootView: RootView().environment(model)), size: NSSize(width: 1200, height: 800),
      styleMask: [.titled, .resizable])
    let restore = TerminalModeSnapshots.asMainWindow(window, for: model)
    defer { restore() }
    Snapshots.spin(1)

    let sheet = Snapshots.beginCheckSheet(in: window)
    model.openTerminal(beside: chat)  // ⌘T: the chat's own, so the panel stays the chat's in it
    let side = model.workspace.active ?? UUID()
    let appeared = Snapshots.wait(upTo: 12, step: 0.05) {
      window.contentView?.firstDescendant(of: TerminalView.self) != nil
    }
    Snapshots.spin(0.2)
    let waited = appeared && !(window.firstResponder is TerminalView)
    window.endSheet(sheet)
    let focused = Snapshots.wait(upTo: 3, step: 0.05) { window.firstResponder is TerminalView }
    model.activatePane(chat.id)
    model.selection = chat.id
    Snapshots.spin(0.5)
    let other = ThreadInfo(projectID: project.id, agent: "claude", title: "Other chat", cwd: "/tmp")
    model.threads.append(other)
    _ = model.session(for: other, cachedItems: Array(DemoData.items.prefix(2)))
    model.showTerminal = true

    let cache = TerminalCache.shared
    let sideName = ScratchWindows.sessionName(side)
    let panelName = model.terminalSessionName(chat)
    let otherName = model.terminalSessionName(other)
    var names = [sideName, panelName]
    var extra = [otherName]  // ended with the rest, never expected to hear anything
    /// Run before every exit: `Snapshots.fail` exits the process, which skips `defer`.
    func cleanUp() {
      window.close()
      for name in Set(names + extra + TerminalTabStore.shared.sessionNames(for: .thread(chat.id))) {
        cache.remove(name)
        Tmux.kill(name)
      }
      ScratchStore.shared.remove(side)
    }
    func fail(_ message: String) -> Never {
      cleanUp()
      Snapshots.fail(message)
    }
    /// The terminal view in this window showing `name`, found by the state it reports to.
    /// Not `attachedPlatformView`: that weak link can be empty after an earlier area in the
    /// same run mounted terminals of its own, while the view on screen still works.
    func view(_ name: String) -> NSView? {
      guard let state = cache.states[name] else { return nil }
      return window.contentView?.descendants(of: TerminalView.self).first { $0.delegate as AnyObject? === state }
    }
    let ready = Snapshots.wait(upTo: 20, step: 0.05) {
      [sideName, panelName].allSatisfy { view($0)?.window === window && Tmux.hasSession($0) }
    }
    guard ready else {
      let detail = [sideName, panelName].map { "\($0 == sideName ? "side" : "panel"): state \(cache.states[$0] != nil), view \(view($0) != nil), in window \(view($0)?.window === window), tmux \(Tmux.hasSession($0))" }
      fail("terminal focus: terminals never attached (\(detail.joined(separator: "; ")); workspace \(model.workspace.threadIDs.map { $0 == side ? "side" : $0 == chat.id ? "chat" : "?" }))")
    }
    Snapshots.spin(1.5)  // the shells print their prompts

    func composer() -> NSView? { window.contentView?.firstDescendant(of: ComposerNSTextView.self) }
    /// The middle of a view, or `dy` points above its top edge (a pane's bar), in the window.
    func point(_ v: NSView?, aboveTop dy: CGFloat? = nil) -> NSPoint {
      guard let v else { fail("terminal focus: view missing") }
      let r = v.convert(v.visibleBounds, to: nil)
      return NSPoint(x: r.midX, y: dy.map { r.maxY + $0 } ?? r.midY)
    }
    func pump(_ seconds: TimeInterval) {
      let end = Date().addingTimeInterval(seconds)
      while Date() < end {
        if let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) {
          NSApp.sendEvent(e)
        }
      }
    }
    /// `pump`s until `done` holds or `timeout` has passed, and returns whether it holds.
    @discardableResult func pumpUntil(_ timeout: TimeInterval, step: TimeInterval = 0.1, _ done: () -> Bool) -> Bool {
      let end = Date().addingTimeInterval(timeout)
      while !done(), Date() < end { pump(step) }
      return done()
    }
    func click(_ p: NSPoint, drag: Bool = false) {
      var steps: [(NSEvent.EventType, NSPoint)] = [(.leftMouseDown, p)]
      if drag { steps.append((.leftMouseDragged, NSPoint(x: p.x + 40, y: p.y))) }
      steps.append((.leftMouseUp, drag ? NSPoint(x: p.x + 40, y: p.y) : p))
      for (type, at) in steps {
        if let e = Snapshots.mouse(type, at: at, in: window, pressure: 1) {
          NSApp.postEvent(e, atStart: false)
        }
      }
      // Queued whole before any is dispatched: a text view's `mouseDown` tracks the drag in a
      // loop of its own until it sees the button come up.
      pump(0.5)
    }
    func type(_ text: String) {
      for ch in text + "\r" {
        if let e = Snapshots.keyDown(String(ch), code: ch == "\r" ? 36 : 0, in: window) { NSApp.postEvent(e, atStart: false) }
        pump(0.03)
      }
      pump(0.5)
    }
    func screen(_ name: String) -> String {
      Shell.run(["tmux", "-L", Tmux.socket, "capture-pane", "-p", "-t", "=\(name):"]).stdout
    }
    func holder() -> String {
      let r = window.firstResponder
      if let name = names.first(where: { r === view($0) }) { return name == sideName ? "side" : name == panelName ? "panel" : name }
      if r === view(otherName) { return "other panel" }
      if let r, r === model.markdownDock?.selected?.editorIfCode?.text { return "editor" }
      if r === composer() { return "composer" }
      return r.map { String(describing: Swift.type(of: $0)) } ?? "nothing"
    }
    func activePane() -> String {
      switch model.workspace.active {
      case side: "side"
      case chat.id: "chat"
      case other.id: "other"
      default: "?"
      }
    }

    var failures = 0
    func line(_ ok: Bool, _ text: String) {
      if !ok { failures += 1 }
      print("\(ok ? "PASS" : "FAIL") \(text)")
    }
    func expect(_ ok: Bool, _ label: String, _ detail: @autoclosure () -> String = "") {
      line(ok, label + (ok ? "" : ": \(detail())"))
    }
    func check(_ label: String, keyboard: String, active: String) {
      let (k, a) = (holder(), activePane())
      line(k == keyboard && a == active, "\(label): keyboard \(k) (want \(keyboard)), active pane \(a) (want \(active))")
    }
    var token = 0
    /// Types a fresh word and checks it reached `name`'s shell and no other.
    func typeInto(_ name: String, _ label: String) {
      token += 1
      let word = "wfc\(token)x"
      type(word)
      let got = Snapshots.wait(upTo: 2, step: 0.05) { screen(name).contains(word) }
      let strays = names.filter { $0 != name && screen($0).contains(word) }
      line(got && strays.isEmpty,
        "\(label): typing reached \(got ? "its shell" : "nothing")\(strays.isEmpty ? "" : ", and \(strays)")")
    }

    /// The panel beyond one chat: ⌘J's three answers, following chats, the editor, running.
    func panelSteps() {
      let place = TerminalPlace(chat), store = TerminalTabStore.shared
      func pid(_ name: String) -> String {
        Shell.run(["tmux", "-L", Tmux.socket, "display-message", "-p", "-t", "=\(name):", "#{pane_pid}"]).stdout
      }
      /// Ends when the keyboard is where it should be, so slow machines only take longer.
      func settle(_ label: String, keyboard: String, active: String) {
        pumpUntil(8, step: 0.05) { holder() == keyboard }
        pump(0.3)  // and stays there
        check(label, keyboard: keyboard, active: active)
      }

      click(point(composer()))
      model.toggleTerminalPanel()
      expect(window.firstResponder === view(panelName), "⌘J reaches an open shell before the next key", holder())
      settle("⌘J from the chat with the panel open", keyboard: "panel", active: "chat")
      model.toggleTerminalPanel()
      expect(window.firstResponder === composer(), "closing the panel gives the next key to the chat", holder())
      settle("⌘J from the panel hides it", keyboard: "composer", active: "chat")
      expect(!model.showTerminal, "hidden")

      // Following a chat: its own shell, no keyboard, and the first one's goes on.
      model.closeScratch(side)
      pump(0.5)
      model.placeThread(other.id, beside: chat.id, edge: .trailing)
      model.toggleTerminalPanel()
      pump(0.5)
      model.focusPane(chat.id)
      settle("a split of two chats", keyboard: "composer", active: "chat")
      let shell = pid(panelName)
      model.openTerminalPanel()
      settle("the panel shows the chat in front", keyboard: "panel", active: "chat")
      model.focusPane(other.id)
      pump(1.5)
      expect(view(otherName) != nil && Tmux.hasSession(otherName) && model.terminalPlace == TerminalPlace(other),
        "the panel follows to the other chat")
      expect(holder() != "other panel" && holder() != "panel" && activePane() == "other", "without the keyboard", holder())
      model.focusPane(chat.id)
      settle("and back", keyboard: "composer", active: "chat")
      expect(!shell.isEmpty && pid(panelName) == shell, "no shell restarted")
      model.openTerminalPanel()
      pump(0.5)
      // Both terminals and both editors are mounted. SwiftUI can still be
      // processing the pane shortcut when the subsequent ⌘J has already run.
      model.focusPane(other.id)
      model.openTerminalPanel()
      settle("the later shortcut wins in a mounted split", keyboard: "other panel", active: "other")
      model.focusPane(chat.id)
      model.openTerminalPanel()
      settle("the later shortcut wins coming back", keyboard: "panel", active: "chat")
      model.activatePane(other.id)  // as a click on its transcript does: nothing takes the keyboard
      pump(0.8)
      expect(holder().contains("omposer") || window.firstResponder is ComposerNSTextView,
        "a terminal left behind hands its keyboard to the chat now in front", holder())
      model.focusPane(chat.id)
      pump(0.3)

      // The editor: the panel opens under it, maximized too, and gives the keyboard back to it.
      let file = dir.appendingPathComponent("Focus.swift")
      try? "let answer = 42\n".write(to: file, atomically: true, encoding: .utf8)
      model.showTerminal = false
      model.openPanelDocument(file.path)
      settle("a file opened", keyboard: "editor", active: "chat")
      for maximized in [false, true] {
        let how = maximized ? "maximized editor" : "editor"
        if maximized { model.toggleMaximizedEditor() }
        model.toggleTerminalPanel()
        settle("⌘J from the \(how)", keyboard: "panel", active: "chat")
        expect(model.editorMaximized == maximized && model.showingCode, "the \(how) stays")
        typeInto(panelName, "type under the \(how)")
        model.toggleTerminalPanel()
        settle("hidden again, back to the \(how)", keyboard: "editor", active: "chat")
      }
      click(point(model.markdownDock?.selected?.editorIfCode?.text))
      model.toggleTerminalPanel()
      pump(0.5)
      model.toggleTerminalFill()
      settle("filling the window", keyboard: "panel", active: "chat")
      expect(model.editorMaximized && model.markdownCoveredPanes.contains(chat.id), "the editor behind it is as it was")
      click(point(view(panelName)))
      check("click in it", keyboard: "panel", active: "chat")
      expect(model.markdownDock?.focused == false, "the click isn't the editor's")
      model.focusComposer(chat.id)
      pump(0.3)
      check("no hidden chat takes the keyboard", keyboard: "panel", active: "chat")
      model.markdownDock?.takeKeyboard()
      pump(0.3)
      check("nor does the hidden editor", keyboard: "panel", active: "chat")
      model.markdownDock?.focused = false
      model.toggleTerminalPanel()
      settle("⌘J hides it whole", keyboard: "editor", active: "chat")
      model.toggleMaximizedEditor()
      model.hideMarkdownPanel()

      // Running a command: here when the prompt is free, elsewhere when it isn't.
      func ran(_ word: String, in name: String) -> Bool {
        // Printed by the command, not just typed: on a line of its own.
        pumpUntil(15) { screen(name).split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == word } }
      }
      // A new tab gets a unique session even if earlier tabs were closed.
      func added(after count: Int) -> String {
        pumpUntil(10) { store.tabs(for: place).count > count }
        guard store.tabs(for: place).count == count + 1 else { fail("expected a new command tab") }
        return store.tabs(for: place)[count].sessionName
      }
      let before = store.tabs(for: place).count
      model.runInTerminal("echo walrus-run-'1'")
      expect(ran("walrus-run-1", in: panelName) && store.tabs(for: place).count == before, "a command runs in the free tab",
        "\(store.tabs(for: place).map(\.title)): \(screen(panelName).suffix(300))")
      settle("with the keyboard", keyboard: "panel", active: "chat")
      model.toggleTerminalFill()
      model.sendPanelOutput(question: AppModel.explainOutput)
      settle("explaining its output shows the chat", keyboard: "composer", active: "chat")
      let draft = model.drafts[chat.id] ?? ""
      expect(draft.contains("walrus-run-1") && draft.hasSuffix(AppModel.explainOutput) && !model.terminalFillsContent,
        "the output and a question are in the message, unsent", draft)
      model.toggleTerminalPanel()
      settle("back in the panel", keyboard: "panel", active: "chat")
      for ch in "half" { if let e = Snapshots.keyDown(String(ch), code: 0, in: window) { NSApp.postEvent(e, atStart: false) } }
      pump(0.5)
      model.runInTerminal("echo walrus-run-'2'")
      model.focusPane(chat.id)
      let second = added(after: before)
      names.append(second)
      expect(ran("walrus-run-2", in: second), "not behind something half typed",
        "\(store.tabs(for: place).map(\.title)): \(screen(second).suffix(300))")
      expect(screen(panelName).contains("half") && !screen(panelName).contains("walrus-run-2"), "which stays")
      expect(holder() == "composer", "a delayed Run leaves the keyboard in the chat", holder())
      model.openTerminalPanel()
      // Until the prompt is drawn again it isn't known to be free.
      pumpUntil(8) { Tmux.prompt(second, in: "/tmp") == cache.emptyPrompts[second].map(Tmux.Prompt.editing) }
      model.runInTerminal("sleep 30")
      pumpUntil(8) { Tmux.foregroundCommand(second) == "sleep" }
      expect(Tmux.foregroundCommand(second) == "sleep", "another command reuses the tab in front")
      model.runInTerminal("echo walrus-run-'3'", execute: false)
      let third = added(after: before + 1)
      names.append(third)
      pumpUntil(15) { screen(third).contains("walrus-run-'3'") }
      pump(0.5)
      expect(screen(third).contains("walrus-run-'3'") && !screen(third).split(separator: "\n").contains("walrus-run-3")
        && !screen(second).contains("walrus-run"  + "-'3'"), "never into a running program, and only typed with ⌥",
        screen(third))

      // A checkout no chat works in has terminals of its own.
      model.openPanelDocument(file.path)
      model.chooseCheckout(dir.path)
      let folder = Tmux.folderSessionName(dir.path)
      extra.append(folder)
      pumpUntil(10) { Tmux.hasSession(folder) }
      expect(Tmux.folderSessions(in: dir.path) == [folder], "a folder's own shell", "\(String(describing: model.terminalPlace))")
      // Two chats in the picked checkout: which was active last changes as they work, and must
      // not swap the terminals under the user.
      let older = ThreadInfo(projectID: project.id, agent: "codex", title: "First here", cwd: dir.path)
      var newer = older
      newer.id = UUID()
      TerminalTabStore.shared.forgetFolders(in: dir.path)
      model.threads += [older]
      model.chooseCheckout(nil)
      pump(0.3)
      model.chooseCheckout(dir.path)
      pump(0.5)
      expect(model.terminalPlace == TerminalPlace(older), "the picked checkout's chat")
      newer.updated = Date().addingTimeInterval(60)
      model.threads += [newer]
      pump(0.3)
      expect(model.workPlace?.thread == newer.id && model.terminalPlace == TerminalPlace(older), "another one working there doesn't swap it")
      extra += [older, newer].map { model.terminalSessionName($0) }
      model.chooseCheckout(nil)
      pump(0.3)

      // Closing the last chat beside the code: its terminals stay on show, running.
      model.closeAnyPane(other.id)
      model.openTerminalPanel()
      settle("one chat beside the code", keyboard: third, active: "chat")
      let tabs = store.tabs(for: place), running = pid(panelName)
      model.closeAnyPane(chat.id)
      settle("closing the last chat leaves the keyboard in its terminal", keyboard: third, active: "?")
      expect(model.workspace.root == nil && model.showTerminal && model.terminalPlace == place
        && store.tabs(for: place) == tabs && pid(panelName) == running && !running.isEmpty, "and the panel as it was",
        "\(String(describing: model.terminalPlace))")
      model.toggleTerminalPanel()
      settle("⌘J then goes to the editor", keyboard: "editor", active: "?")
      model.bringBackChat()
      expect(model.terminalPlace == place && store.tabs(for: place) == tabs, "back with its chat")

      // Return isn't always the end of a line: after an open quote it only asks for more.
      model.newTerminalTab()
      let quoted = store.activeTab(for: place).sessionName
      names.append(quoted)
      guard pumpUntil(20, { cache.emptyPrompts[quoted] != nil && holder() == quoted }) else {
        fail("new tab after reopening the chat: learned prompt \(cache.emptyPrompts[quoted] != nil), keyboard \(holder())")
      }
      type("echo 'open")
      let count = store.tabs(for: place).count
      model.runInTerminal("echo walrus-run-'5'")
      let fresh = added(after: count)
      names.append(fresh)
      expect(ran("walrus-run-5", in: fresh) && !screen(quoted).contains("walrus-run"), "not into an open quote",
        "\(store.tabs(for: place).map(\.title)): \(screen(quoted).suffix(300))")

      // The palette has the keyboard while it is up.
      model.showPalette = true
      model.toggleTerminalPanel()
      expect(model.showTerminal, "⌘J does nothing behind the palette")
      model.showPalette = false
      model.showTerminal = false
      pump(0.3)
      model.showPalette = true
      model.toggleTerminalPanel()
      expect(!model.showTerminal, "nor opens it there")
      model.showPalette = false

      // A chat whose shell has yet to start, asked for from another one's panel.
      let late = ThreadInfo(projectID: project.id, agent: "codex", title: "Late shell", cwd: "/tmp")
      model.threads.append(late)
      _ = model.session(for: late, cachedItems: [])
      extra.append(model.terminalSessionName(late))
      model.openTerminalPanel()
      settle("one chat's panel", keyboard: fresh, active: "chat")
      model.selection = late.id
      model.openTerminalPanel()
      pumpUntil(10) { view(model.terminalSessionName(late)).map { window.firstResponder === $0 } == true }
      pump(0.3)
      expect(view(model.terminalSessionName(late)).map { window.firstResponder === $0 } == true,
        "a terminal asked for before its shell exists gets the keyboard", holder())
      model.selection = chat.id
      pump(0.5)

      // Another project, its editor in use, from behind a filled panel.
      let next = Project(name: "Next", path: dir.path)
      model.projects.append(next)
      model.switchProject(next.id)
      model.openPanelDocument(file.path)
      settle("the other project's editor", keyboard: "editor", active: "?")
      model.switchProject(project.id)
      pump(0.5)
      model.openTerminalPanel()
      settle("back in the first", keyboard: fresh, active: "chat")
      model.toggleTerminalFill()
      pump(0.3)
      model.switchProject(next.id)
      settle("its editor again", keyboard: "editor", active: "?")
      expect(model.showTerminal && !model.terminalFillsContent, "and in sight")
      extra.append(Tmux.folderSessionName(dir.path))
      model.switchProject(project.id)
      pump(0.5)

      // A new chat has no pane, and still gets the keyboard back.
      model.showTerminal = false
      model.hideMarkdownPanel()
      model.openNewChat(in: project)
      pump(0.8)
      expect(window.firstResponder is ComposerNSTextView, "a new chat has the keyboard", holder())
      model.toggleTerminalPanel()
      pumpUntil(8, step: 0.05) { TerminalPanelMarker.hasKeyboard }
      expect(TerminalPanelMarker.hasKeyboard, "⌘J from it")
      model.toggleTerminalPanel()
      pump(0.8)
      expect(window.firstResponder is ComposerNSTextView, "and back in the new chat", holder())
      for doc in model.markdownDock?.docs ?? [] { doc.close() }
      TerminalTabStore.shared.forgetFolders(in: dir.path)
    }

    expect(waited && focused, "a new terminal waits for its sheet to close", "mounted \(appeared), waited \(waited), focused \(focused)")
    model.focusComposer(chat.id)
    Snapshots.wait(upTo: 1, step: 0.05) { holder() == "composer" }
    check("composer focused", keyboard: "composer", active: "chat")

    click(point(view(sideName)))
    check("click beside terminal", keyboard: "side", active: "side")
    typeInto(sideName, "type in beside terminal")

    // A pane shortcut and the next key may be queued back to back. Nothing typed for
    // the draft may be left in the shell, ready for a later Return.
    model.focusPane(chat.id)
    if let key = Snapshots.keyDown("x", code: 7, in: window) { window.sendEvent(key) }
    pump(0.3)
    expect(model.drafts[chat.id] == "x" && holder() == "composer",
      "the first key after leaving a terminal reaches the chat", holder())
    if let editor = composer() as? ComposerNSTextView, editor.string == "x" {
      editor.insertText("", replacementRange: NSRange(location: 0, length: 1))
    }
    model.focusPane(side)
    let attached = cache.states[sideName]?.attachedPlatformView
    expect(window.firstResponder === view(sideName), "a pane shortcut reaches a mounted shell before the next key",
      "\(holder()), active \(activePane()), eligible \(model.paneAcceptsInput(side)), main \(model.mainWindow === window), "
        + "state \(cache.states[sideName] != nil), cached view \(attached != nil), matches \(attached === view(sideName)), "
        + "in window \(attached?.window === window), hidden \(attached?.isHiddenOrHasHiddenAncestor == true)")
    pump(0.3)

    // The old shell still contains part of a command. Select another shell
    // before it has a view, then close it without waiting for a layout pass.
    model.openTerminal(beside: chat)
    guard let starting = model.workspace.active, starting != chat.id, starting != side else {
      fail("a second companion did not open")
    }
    expect(window.firstResponder !== view(sideName), "a new companion releases the half-typed shell immediately", holder())
    extra.append(ScratchWindows.sessionName(starting))
    model.closeScratch(starting)
    model.focusPane(side)
    pump(0.3)

    click(point(composer()))
    check("click composer", keyboard: "composer", active: "chat")

    click(point(view(panelName)))
    check("click panel terminal", keyboard: "panel", active: "chat")
    typeInto(panelName, "type in panel")

    click(point(view(sideName)))
    check("click beside terminal again", keyboard: "side", active: "side")
    typeInto(sideName, "type in beside terminal again")

    click(point(view(panelName)), drag: true)
    // The panel isn't a pane: a click in it leaves the active one alone.
    check("drag-select in panel", keyboard: "panel", active: "side")
    typeInto(panelName, "type after drag-select (tmux copy mode)")

    model.showTerminal = false  // ⌘J with the chat selected
    pump(0.6)
    check("hide panel while typing in it", keyboard: "side", active: "side")

    model.showTerminal = true
    pump(0.8)
    check("show panel", keyboard: "panel", active: "side")
    expect(model.terminalOutputSource(for: chat).session == panelName, "its output is the one inserted, not the active pane's")

    // Not checked here: a click on a pane's bar hands the keyboard to the pane only in the key
    // window (`PaneMouseFocus.checkFocus`), and an isolated run never has one.

    click(point(view(panelName)))
    model.newTerminal()  // ⌘T with the keyboard in the panel
    expect(window.firstResponder !== view(panelName), "a new tab doesn't leave typing in the old shell", holder())
    expect(!model.shouldFocusTerminalOnShow(in: side), "a late companion waits for the requested panel tab")
    let place = TerminalPlace(chat)
    let store = TerminalTabStore.shared
    let added = store.activeTab(for: place)
    names.append(added.sessionName)
    let tabReady = Snapshots.wait(upTo: 10, step: 0.05) {
      view(added.sessionName)?.window === window && Tmux.hasSession(added.sessionName) && holder() == added.sessionName
    }
    line(tabReady, "new panel tab takes the keyboard: keyboard \(holder())")
    Snapshots.spin(1)
    typeInto(added.sessionName, "type in new panel tab")

    model.selectTerminalTab(store.tabs(for: place)[0], in: place)  // back to the first tab
    expect(window.firstResponder === view(panelName), "tab selection moves the keyboard immediately", holder())
    pump(0.6)
    check("switch back to first panel tab", keyboard: "panel", active: "side")
    typeInto(panelName, "type in first panel tab")

    // The shell may still be launching when a keyboard shortcut selects the chat.
    // Unlike a click, that transition doesn't pass through the panel's mouse monitor.
    click(point(composer()))
    if let editor = composer() as? ComposerNSTextView {
      editor.setMarkedText("中", selectedRange: NSRange(location: 1, length: 0), replacementRange: editor.selectedRange())
      model.openTerminalPanel()
      expect(window.firstResponder === editor && editor.hasMarkedText() && editor.canReceiveInput,
        "opening the panel leaves an active input method in control", holder())
      editor.unmarkText()
      editor.insertText("", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    }
    model.newTerminalTab()
    expect(window.firstResponder !== composer() || (composer() as? ComposerNSTextView)?.canReceiveInput == false,
      "a pending terminal tab never sends a draft from the previous chat", holder())
    let lateTab = store.activeTab(for: place)
    names.append(lateTab.sessionName)
    model.focusPane(chat.id)
    let mounted = pumpUntil(10) { view(lateTab.sessionName)?.window === window && Tmux.hasSession(lateTab.sessionName) }
    pump(0.3)
    expect(mounted && holder() == "composer", "a late shell respects a newer chat shortcut", holder())

    // The command was requested here. The user changed tabs before the
    // tmux lookup even began. Only the previous shell may get the command.
    let late = lateTab.sessionName
    guard pumpUntil(20, { cache.emptyPrompts[late] != nil }) else { fail("no prompt for the delayed Run check") }
    model.runInTerminal("echo walrus-focus-'ready'")
    model.selectTerminalTab(added, in: place)
    let ran = pumpUntil(15) { screen(late).contains("walrus-focus-ready") }
    expect(ran && !screen(added.sessionName).contains("walrus-focus") && store.activeTab(for: place) == added
      && holder() == added.sessionName, "a delayed Run keeps the newer tab selected", holder())
    typeInto(added.sessionName, "the next key after the delayed Run")

    // If the requested tab becomes busy, Run must also leave the user alone
    // while adding a fallback tab.
    model.selectTerminalTab(lateTab, in: place)
    guard let key = Snapshots.keyDown("z", code: 6, in: window), window.firstResponder === view(late) else {
      fail("couldn't type in the first command tab")
    }
    window.sendEvent(key)
    let count = store.tabs(for: place).count
    model.runInTerminal("echo walrus-focus-'background'")
    model.selectTerminalTab(added, in: place)
    guard pumpUntil(10, { store.tabs(for: place).count == count + 1 }),
      let fallback = store.tabs(for: place).last else { fail("no fallback tab for a busy prompt") }
    names.append(fallback.sessionName)
    let background = pumpUntil(18) { screen(fallback.sessionName).contains("walrus-focus-background") }
    expect(background && store.activeTab(for: place) == added && holder() == added.sessionName,
      "a late command can start a new tab in the background", holder())

    // An exited shell has no pending attachment to receive the keyboard.
    model.selectTerminalTab(lateTab, in: place)
    let oldState = cache.states[late]
    Tmux.kill(late)
    // Ghostty can wait for a key after the attach process exits. Acknowledge
    // only the closed test session, while its original view has the keyboard.
    pump(0.5)
    oldState?.controller.tick()
    if !cache.ended.contains(late), !Tmux.hasSession(late), oldState === cache.states[late],
      let shell = view(late), window.firstResponder === shell, let key = Snapshots.keyDown(" ", code: 49, in: window) {
      window.sendEvent(key)
    }
    guard pumpUntil(5, { cache.ended.contains(late) }) else {
      fail("the disposable shell didn't exit: session live \(Tmux.hasSession(late)), same state \(oldState === cache.states[late])")
    }
    pump(0.3)
    model.toggleTerminalPanel()
    pump(0.5)
    expect(!model.showTerminal && holder() == "composer", "hiding an exited shell gives the keyboard back", holder())
    model.openTerminalPanel()
    expect(holder() == "composer" && !model.terminalPanelTyping && !model.panelHasKeyboard,
      "the ended tab leaves the chat typing", holder())
    model.toggleTerminalPanel()
    expect(!model.showTerminal && holder() == "composer", "⌘J can hide an ended tab", holder())
    model.openTerminalPanel()
    model.selectTerminalTab(added, in: place)
    model.selectTerminalTab(lateTab, in: place)
    expect(window.firstResponder !== view(added.sessionName), "switching to an ended tab releases the old shell")
    pump(0.3)
    model.newTerminalTab()
    names.append(store.activeTab(for: place).sessionName)
    model.toggleTerminalPanel()
    pump(0.5)
    expect(!model.showTerminal && holder() == "composer", "closing a starting tab returns the keyboard to the chat", holder())
    model.openTerminalPanel()
    model.selectTerminalTab(store.tabs(for: place)[0], in: place)
    pump(0.3)

    click(point(view(panelName), aboveTop: 150))  // the chat's transcript: nothing to type into
    click(point(view(sideName)))
    check("click beside terminal from transcript", keyboard: "side", active: "side")

    panelSteps()
    guard failures == 0 else { fail("terminal focus: \(failures) step(s) failed") }
    cleanUp()
    print("terminal focus: ok")
  }
}
