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
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-terminal-focus-" + UUID().uuidString)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let model = Snapshots.scratchModel(in: dir)
    let project = Project(name: "Focus check", path: "/tmp")
    let chat = ThreadInfo(projectID: project.id, agent: "codex", title: "Focus check", cwd: "/tmp")
    model.projects = [project]
    model.threads = [chat]
    _ = model.session(for: chat, cachedItems: Array(DemoData.items.prefix(3)))
    model.selection = chat.id

    let window = LayoutSoakSnapshots.soakWindow(size: NSSize(width: 1200, height: 800), styleMask: [.titled, .resizable])
    window.contentView = NSHostingView(rootView: RootView().environment(model))
    window.orderFrontRegardless()
    Snapshots.spin(1)

    model.openTerminal(beside: chat)  // ⌘T: the chat's own, so the panel stays the chat's in it
    let side = model.workspace.active ?? UUID()
    Snapshots.spin(1.5)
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
      try? FileManager.default.removeItem(at: dir)
    }
    func fail(_ message: String) -> Never {
      cleanUp()
      Snapshots.fail(message)
    }
    /// The terminal view in this window showing `name`, found by the state it reports to.
    /// Not `attachedPlatformView`: that weak link can be empty after an earlier area in the
    /// same run mounted terminals of its own, while the view on screen still works.
    func view(_ name: String) -> NSView? {
      guard let state = cache.states[name], let root = window.contentView else { return nil }
      func find(_ v: NSView) -> NSView? {
        if let t = v as? TerminalView, t.delegate as AnyObject? === state { return t }
        for s in v.subviews { if let f = find(s) { return f } }
        return nil
      }
      return find(root)
    }
    let ready = Snapshots.wait(upTo: 20, step: 0.05) {
      [sideName, panelName].allSatisfy { view($0)?.window === window && Tmux.hasSession($0) }
    }
    guard ready else {
      let detail = [sideName, panelName].map { "\($0 == sideName ? "side" : "panel"): state \(cache.states[$0] != nil), view \(view($0) != nil), in window \(view($0)?.window === window), tmux \(Tmux.hasSession($0))" }
      fail("terminal focus: terminals never attached (\(detail.joined(separator: "; ")); workspace \(model.workspace.threadIDs.map { $0 == side ? "side" : $0 == chat.id ? "chat" : "?" }))")
    }
    Snapshots.spin(1.5)  // the shells print their prompts

    func composer() -> NSView? {
      func find(_ v: NSView) -> NSView? {
        if v is ComposerNSTextView { return v }
        for s in v.subviews { if let f = find(s) { return f } }
        return nil
      }
      return window.contentView.flatMap(find)
    }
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
    func click(_ p: NSPoint, drag: Bool = false) {
      var steps: [(NSEvent.EventType, NSPoint)] = [(.leftMouseDown, p)]
      if drag { steps.append((.leftMouseDragged, NSPoint(x: p.x + 40, y: p.y))) }
      steps.append((.leftMouseUp, drag ? NSPoint(x: p.x + 40, y: p.y) : p))
      for (type, at) in steps {
        if let e = NSEvent.mouseEvent(
          with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        {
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
    func expect(_ ok: Bool, _ label: String, _ detail: @autoclosure () -> String = "") {
      if !ok { failures += 1 }
      print("\(ok ? "PASS" : "FAIL") \(label)\(ok ? "" : ": \(detail())")")
    }
    func check(_ label: String, keyboard: String, active: String) {
      let (k, a) = (holder(), activePane())
      let ok = k == keyboard && a == active
      if !ok { failures += 1 }
      print("\(ok ? "PASS" : "FAIL") \(label): keyboard \(k) (want \(keyboard)), active pane \(a) (want \(active))")
    }
    var token = 0
    /// Types a fresh word and checks it reached `name`'s shell and no other.
    func typeInto(_ name: String, _ label: String) {
      token += 1
      let word = "wfc\(token)x"
      type(word)
      let got = Snapshots.wait(upTo: 2, step: 0.05) { screen(name).contains(word) }
      let strays = names.filter { $0 != name && screen($0).contains(word) }
      let ok = got && strays.isEmpty
      if !ok { failures += 1 }
      print("\(ok ? "PASS" : "FAIL") \(label): typing reached \(got ? "its shell" : "nothing")\(strays.isEmpty ? "" : ", and \(strays)")")
    }

    /// The panel beyond one chat: ⌘J's three answers, following chats, the editor, running.
    func panelSteps() {
      let place = TerminalPlace(chat), store = TerminalTabStore.shared
      func pid(_ name: String) -> String {
        Shell.run(["tmux", "-L", Tmux.socket, "display-message", "-p", "-t", "=\(name):", "#{pane_pid}"]).stdout
      }
      /// Ends when the keyboard is where it should be, so slow machines only take longer.
      func settle(_ label: String, keyboard: String, active: String) {
        let end = Date().addingTimeInterval(8)
        while holder() != keyboard, Date() < end { pump(0.05) }
        pump(0.3)  // and stays there
        check(label, keyboard: keyboard, active: active)
      }

      click(point(composer()))
      model.toggleTerminalPanel()
      settle("⌘J from the chat with the panel open", keyboard: "panel", active: "chat")
      model.toggleTerminalPanel()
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
        let end = Date().addingTimeInterval(15)
        while Date() < end {
          // Printed by the command, not just typed: on a line of its own.
          if screen(name).split(separator: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces) == word }) { return true }
          pump(0.1)
        }
        return false
      }
      // A new tab gets a unique session even if earlier tabs were closed.
      func added(after count: Int) -> String {
        let end = Date().addingTimeInterval(10)
        while store.tabs(for: place).count <= count, Date() < end { pump(0.1) }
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
      let second = added(after: before)
      names.append(second)
      expect(ran("walrus-run-2", in: second), "not behind something half typed",
        "\(store.tabs(for: place).map(\.title)): \(screen(second).suffix(300))")
      expect(screen(panelName).contains("half") && !screen(panelName).contains("walrus-run-2"), "which stays")
      // Until the prompt is drawn again it isn't known to be free.
      let drawn = Date().addingTimeInterval(8)
      while Tmux.prompt(second, in: "/tmp") != cache.emptyPrompts[second].map(Tmux.Prompt.editing), Date() < drawn { pump(0.1) }
      model.runInTerminal("sleep 30")
      let slept = Date().addingTimeInterval(8)
      while Tmux.foregroundCommand(second) != "sleep", Date() < slept { pump(0.1) }
      expect(Tmux.foregroundCommand(second) == "sleep", "another command reuses the tab in front")
      model.runInTerminal("echo walrus-run-'3'", execute: false)
      let third = added(after: before + 1)
      names.append(third)
      let typed = Date().addingTimeInterval(15)
      while !screen(third).contains("walrus-run-'3'"), Date() < typed { pump(0.1) }
      pump(0.5)
      expect(screen(third).contains("walrus-run-'3'") && !screen(third).split(separator: "\n").contains("walrus-run-3")
        && !screen(second).contains("walrus-run"  + "-'3'"), "never into a running program, and only typed with ⌥",
        screen(third))

      // A checkout no chat works in has terminals of its own.
      model.openPanelDocument(file.path)
      model.chooseCheckout(dir.path)
      let folder = Tmux.folderSessionName(dir.path)
      extra.append(folder)
      let opened = Date().addingTimeInterval(10)
      while !Tmux.hasSession(folder), Date() < opened { pump(0.1) }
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
      let learned = Date().addingTimeInterval(20)
      while cache.emptyPrompts[quoted] == nil || holder() != quoted, Date() < learned { pump(0.1) }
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
      let started = Date().addingTimeInterval(10)
      while view(model.terminalSessionName(late)).map({ window.firstResponder !== $0 }) ?? true, Date() < started { pump(0.1) }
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
      let taken = Date().addingTimeInterval(8)
      while !TerminalPanelMarker.hasKeyboard, Date() < taken { pump(0.05) }
      expect(TerminalPanelMarker.hasKeyboard, "⌘J from it")
      model.toggleTerminalPanel()
      pump(0.8)
      expect(window.firstResponder is ComposerNSTextView, "and back in the new chat", holder())
      for doc in model.markdownDock?.docs ?? [] { doc.close() }
      TerminalTabStore.shared.forgetFolders(in: dir.path)
    }

    model.focusComposer(chat.id)
    Snapshots.wait(upTo: 1, step: 0.05) { holder() == "composer" }
    check("composer focused", keyboard: "composer", active: "chat")

    click(point(view(sideName)))
    check("click beside terminal", keyboard: "side", active: "side")
    typeInto(sideName, "type in beside terminal")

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
    model.newTerminalTab()  // the panel's +
    let place = TerminalPlace(chat)
    let store = TerminalTabStore.shared
    let added = store.activeTab(for: place)
    names.append(added.sessionName)
    let tabReady = Snapshots.wait(upTo: 10, step: 0.05) {
      view(added.sessionName)?.window === window && Tmux.hasSession(added.sessionName) && holder() == added.sessionName
    }
    if !tabReady { failures += 1 }
    print("\(tabReady ? "PASS" : "FAIL") new panel tab takes the keyboard: keyboard \(holder())")
    Snapshots.spin(1)
    typeInto(added.sessionName, "type in new panel tab")

    model.selectTerminalTab(store.tabs(for: place)[0], in: place)  // back to the first tab
    pump(0.6)
    check("switch back to first panel tab", keyboard: "panel", active: "side")
    typeInto(panelName, "type in first panel tab")

    click(point(view(panelName), aboveTop: 150))  // the chat's transcript: nothing to type into
    click(point(view(sideName)))
    check("click beside terminal from transcript", keyboard: "side", active: "side")

    panelSteps()
    guard failures == 0 else { fail("terminal focus: \(failures) step(s) failed") }
    cleanUp()
    print("terminal focus: ok")
  }
}
