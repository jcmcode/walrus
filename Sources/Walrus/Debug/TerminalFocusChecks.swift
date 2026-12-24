import AppKit
import GhosttyTerminal
import SwiftUI
import WalrusCore

/// Clicks and types through a real workspace (a chat with its ⌘J drawer open, a terminal split
/// beside it) and checks, step by step, which view holds the keyboard, which pane is active and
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

    let side = UUID()
    ScratchStore.shared.add(ScratchEntry(
      item: .terminal(id: side, cwd: "/tmp"), projectID: project.id, title: "Side", windowed: false))
    model.dockBesideActive(side, in: project.id)
    Snapshots.spin(1.5)
    model.activatePane(chat.id)
    model.selection = chat.id
    Snapshots.spin(0.5)
    model.showTerminal = true

    let cache = TerminalCache.shared
    let sideName = ScratchWindows.sessionName(side)
    let drawerName = model.terminalSessionName(chat)
    var names = [sideName, drawerName]
    /// Run before every exit: `Snapshots.fail` exits the process, which skips `defer`.
    func cleanUp() {
      window.close()
      for name in names {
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
      [sideName, drawerName].allSatisfy { view($0)?.window === window && Tmux.hasSession($0) }
    }
    guard ready else {
      let detail = [sideName, drawerName].map { "\($0 == sideName ? "side" : "drawer"): state \(cache.states[$0] != nil), view \(view($0) != nil), in window \(view($0)?.window === window), tmux \(Tmux.hasSession($0))" }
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
      if let name = names.first(where: { r === view($0) }) { return name == sideName ? "side" : name == drawerName ? "drawer" : name }
      if r === composer() { return "composer" }
      return r.map { String(describing: Swift.type(of: $0)) } ?? "nothing"
    }
    func activePane() -> String { model.workspace.active == side ? "side" : model.workspace.active == chat.id ? "chat" : "?" }

    var failures = 0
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

    model.focusComposer(chat.id)
    Snapshots.wait(upTo: 1, step: 0.05) { holder() == "composer" }
    check("composer focused", keyboard: "composer", active: "chat")

    click(point(view(sideName)))
    check("click beside terminal", keyboard: "side", active: "side")
    typeInto(sideName, "type in beside terminal")

    click(point(composer()))
    check("click composer", keyboard: "composer", active: "chat")

    click(point(view(drawerName)))
    check("click drawer terminal", keyboard: "drawer", active: "chat")
    typeInto(drawerName, "type in drawer")

    click(point(view(sideName)))
    check("click beside terminal again", keyboard: "side", active: "side")
    typeInto(sideName, "type in beside terminal again")

    click(point(view(drawerName)), drag: true)
    check("drag-select in drawer", keyboard: "drawer", active: "chat")
    typeInto(drawerName, "type after drag-select (tmux copy mode)")

    model.showTerminal = false  // ⌘J with the chat selected
    pump(0.6)
    check("hide drawer while typing in it", keyboard: "composer", active: "chat")

    model.showTerminal = true
    pump(0.8)
    check("show drawer", keyboard: "drawer", active: "chat")

    // Not checked here: a click on a pane's bar hands the keyboard to the pane only in the key
    // window (`PaneMouseFocus.checkFocus`), and an isolated run never has one.

    click(point(view(drawerName)))
    guard let added = TerminalTabStore.shared.addTab(for: chat, model: model) else { fail("couldn't add a drawer tab") }
    names.append(added.sessionName)
    let tabReady = Snapshots.wait(upTo: 10, step: 0.05) {
      view(added.sessionName)?.window === window && Tmux.hasSession(added.sessionName) && holder() == added.sessionName
    }
    if !tabReady { failures += 1 }
    print("\(tabReady ? "PASS" : "FAIL") new drawer tab takes the keyboard: keyboard \(holder())")
    Snapshots.spin(1)
    typeInto(added.sessionName, "type in new drawer tab")

    TerminalTabStore.shared.select(chat.id, for: chat, model: model)  // back to the first tab
    pump(0.6)
    check("switch back to first drawer tab", keyboard: "drawer", active: "chat")
    typeInto(drawerName, "type in first drawer tab")

    click(point(view(drawerName), aboveTop: 600))  // the chat's transcript: nothing to type into
    click(point(view(sideName)))
    check("click beside terminal from transcript", keyboard: "side", active: "side")

    guard failures == 0 else { fail("terminal focus: \(failures) step(s) failed") }
    cleanUp()
    print("terminal focus: ok")
  }
}
