import AppKit
import SwiftUI
import WalrusCore

/// Who has the keyboard once a found message is open, read from the window's real first
/// responder (part of `WALRUS_SNAPSHOT_ONLY=MessageSearch`). Every chat has an unsent draft:
/// if a composer had the keyboard for even a moment, a Return meant for the find bar would
/// send it.
@MainActor
struct MessageFocusChecks {
  let model: AppModel
  let check: (String, Bool, String) -> Void

  private static let draft = "not to be sent"

  /// The find field's editor, when it is what gets the keys in `window`.
  private func finder(in window: NSWindow) -> NSTextView? {
    guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
      let field = editor.delegate as? NSTextField, field.placeholderString == "Find in transcript"
        || field.placeholderAttributedString?.string == "Find in transcript"
    else { return nil }
    return editor
  }

  private func holder(_ window: NSWindow) -> String { window.firstResponder.map { "\(type(of: $0))" } ?? "none" }

  /// Keeps the sheets of an off-screen window invisible as well.
  private static func hideSheets(over main: NSWindow) -> any NSObjectProtocol {
    NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: main, queue: nil) { _ in
      MainActor.assumeIsolated {
        for window in NSApp.windows where window !== main {
          window.alphaValue = 0
          window.ignoresMouseEvents = true
        }
      }
    }
  }

  /// Picks `hit` as the palette does and watches the keyboard in `windows` all the way to the
  /// find field; then presses Return there. `sheet` gives the window a subagent opens in.
  private func pick(
    _ name: String, _ hit: MessageSearch.Hit, _ query: String, in main: NSWindow, sheet: (() -> NSWindow?)? = nil
  ) {
    model.drafts[hit.chat.id] = Self.draft
    model.drafts[hit.chat.root] = Self.draft
    model.showPalette = true
    let searching = Snapshots.wait(upTo: 3, step: 0.02) { (main.firstResponder as? NSTextView)?.isFieldEditor == true }
    check("the palette takes the keyboard: \(name)", searching, "held by \(holder(main))")
    model.showPalette = false
    model.openMessage(hit, query: query)
    var strays = 0
    func composerHasKeys() -> Bool {
      main.firstResponder is ComposerNSTextView || sheet?()?.firstResponder is ComposerNSTextView
    }
    var window: NSWindow? { sheet == nil ? main : sheet?() }
    let arrived = Snapshots.wait(upTo: 8, step: 0.005) {
      if composerHasKeys() { strays += 1 }
      return window.flatMap { finder(in: $0) } != nil
    }
    // Whatever asks for the keyboard late has asked by now.
    Snapshots.wait(upTo: 1.2, step: 0.01) {
      if composerHasKeys() { strays += 1 }
      return false
    }
    guard arrived, let window, let editor = finder(in: window) else {
      return check("find field has the keyboard: \(name)", false, "held by \(window.map(holder) ?? "no window"), selected \(model.selection == hit.chat.root), archived \(model.threadInfo(for: hit.chat.id)?.archived == true), bar open \(TranscriptCommands.shared.controller(for: hit.chat.id)?.find.open == true)")
    }
    check("find field has the keyboard: \(name)", true, "")
    check("no composer had it on the way: \(name)", strays == 0, "\(strays) times")

    let session = model.existingSession(hit.chat.id)
    let rows = session?.items.count
    let find = TranscriptCommands.shared.controller(for: hit.chat.id)?.find
    if model.savedTranscript != nil, let host = window.contentView, let dir = Snapshots.requested,
      let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
      host.cacheDisplay(in: host.bounds, to: image)
      let url = dir.appendingPathComponent("palette-messages-terminal.png")
      try? image.representation(using: .png, properties: [:])?.write(to: url)
      print("snapshot \(url.path)")
    }
    let before = find?.current
    if let press = Snapshots.keyDown("\r", code: 36, in: window) { editor.keyDown(with: press) }
    Snapshots.spin(0.3)
    let stepped = (find?.matches.count ?? 0) < 2 || find?.current != before
    check("Return there steps and sends nothing: \(name)",
      stepped && finder(in: window) != nil && session?.items.count == rows && session?.isBusy == false
        && model.drafts[hit.chat.id] == Self.draft && model.drafts[hit.chat.root] == Self.draft,
      "stepped \(stepped), \(holder(window)), rows \(session?.items.count ?? -1) of \(rows ?? -1)")
  }

  func run(
    project: Project, front: ThreadInfo, visible: ThreadInfo, archived: ThreadInfo, unified: ThreadInfo, child: ThreadInfo,
    cold: ThreadInfo, hit: (ThreadInfo, String) -> MessageSearch.Hit?
  ) {
    // Off screen as well as invisible: a real sheet comes up over this window.
    let main = Snapshots.hiddenWindow(NSHostingView(rootView: RootView().environment(model)), size: CGSize(width: 1200, height: 800))
    let hideSheets = Self.hideSheets(over: main)
    defer {
      NotificationCenter.default.removeObserver(hideSheets)
      SubagentNavigator.shared.close()
      Snapshots.spin(0.6)
      main.contentView = nil
      main.close()
    }
    Snapshots.spin(0.6)

    // The checks below mean nothing if composers can't take the keyboard here.
    model.selection = visible.id
    let takes = Snapshots.wait(upTo: 4, step: 0.02) { main.firstResponder is ComposerNSTextView }
    check("a chat opened the usual way gives its composer the keyboard", takes, holder(main))
    model.selection = front.id
    Snapshots.spin(0.5)

    let query = "backoff"
    func open(_ name: String, _ thread: ThreadInfo, sheet: (() -> NSWindow?)? = nil) {
      guard let found = hit(thread, query) else { return check("found: \(name)", false, "") }
      pick(name, found, query, in: main, sheet: sheet)
    }
    open("hidden chat", visible)
    TranscriptCommands.shared.controller(for: visible.id)?.closeFind()
    model.selection = front.id
    _ = model.placeThread(visible.id, beside: front.id, edge: .trailing)
    model.selection = front.id
    Snapshots.spin(0.8)
    check("both chats are on screen", Set(model.workspace.threadIDs) == [front.id, visible.id] && model.selection == front.id, "")
    open("chat in another pane", visible)
    open("chat already in front, its bar open", visible)
    model.showCode()
    model.toggleMaximizedEditor()
    Snapshots.spin(0.5)
    open("chat behind the code", visible)
    model.hideMarkdownPanel()
    model.openNewSession(in: project, unified: true)
    Snapshots.spin(0.5)
    open("chat behind a new chat", visible)
    open("archived chat", archived)
    open("unified chat", unified)

    let sheet = { main.attachedSheet }
    if let index = model.threads.firstIndex(where: { $0.id == cold.id }), let match = hit(cold, query) {
      model.threads[index].terminalHandoff = true
      model.openMessage(match, query: query)
      let found = Snapshots.wait(upTo: 10, step: 0.02) {
        guard let controller = TranscriptCommands.shared.controller(for: cold.id), let sheet = sheet() else { return false }
        return controller.window === sheet && controller.find.currentMatch?.id == match.item
      }
      check("a restored Terminal UI result reads disk without loading an agent session",
        found && model.existingSession(cold.id) == nil && model.selection == unified.id, "")
      model.savedTranscript = nil
      Snapshots.wait(upTo: 6, step: 0.02) { main.attachedSheet == nil }
      model.threads[index].terminalHandoff = nil
    } else { check("found: saved Terminal UI chat", false, "") }
    let session = model.session(for: archived)
    session.handedOff = true
    if let found = hit(archived, query) {
      pick("saved Terminal UI transcript", found, query, in: main, sheet: sheet)
      let controller = TranscriptCommands.shared.controller(for: archived.id)
      check("Terminal UI result shows the saved match without switching chats",
        controller?.find.currentMatch?.id == found.item && controller?.window === main.attachedSheet
          && session.handedOff && model.selection == unified.id && !session.isConnected, "")
      model.savedTranscript = nil
      check("closing the saved transcript preserves Terminal UI",
        Snapshots.wait(upTo: 6, step: 0.02) { main.attachedSheet == nil } && session.handedOff, "")
    } else { check("found: Terminal UI transcript", false, "") }
    session.handedOff = false
    open("subagent sheet", child, sheet: sheet)
    check("an archived subagent is restored, in its sheet only",
      model.threadInfo(for: child.id)?.archived == false && !model.workspace.threadIDs.contains(child.id), "")
    // Another message of the subagent that is already up.
    if let next = hit(child, "Row 100 of") {
      let before = main.attachedSheet
      pick("subagent already in its sheet", next, "Row 100 of", in: main, sheet: sheet)
      let find = TranscriptCommands.shared.controller(for: child.id)?.find
      check("the open sheet goes to the other message",
        before != nil && main.attachedSheet === before && find?.currentMatch?.id == next.item, find?.currentMatch?.id ?? "none")
    } else {
      check("found: subagent already in its sheet", false, "")
    }
  }

  /// The hold on the keyboard is only against what opening a message sets off. Whatever the
  /// user does next gets the keyboard at once.
  func release(front: ThreadInfo, visible: ThreadInfo, child: ThreadInfo, hit: (ThreadInfo, String) -> MessageSearch.Hit?) {
    let main = Snapshots.hiddenWindow(NSHostingView(rootView: RootView().environment(model)), size: CGSize(width: 1200, height: 800))
    let hideSheets = Self.hideSheets(over: main)
    defer {
      NotificationCenter.default.removeObserver(hideSheets)
      SubagentNavigator.shared.close()
      Snapshots.spin(0.6)
      main.contentView = nil
      main.close()
    }
    let commands = TranscriptCommands.shared
    let query = "backoff"
    guard let inVisible = hit(visible, query), let inChild = hit(child, query) else { return check("found: release", false, "") }
    func composer(of thread: ThreadInfo) -> Bool {
      Snapshots.wait(upTo: 3, step: 0.01) { main.firstResponder is ComposerNSTextView && model.selection == thread.id }
    }
    model.selection = visible.id
    _ = model.placeThread(front.id, beside: visible.id, edge: .trailing)
    Snapshots.spin(0.8)

    /// Opens the message and acts in the same turn, before the find field can have the keyboard.
    func act(_ name: String, _ hit: MessageSearch.Hit, _ action: () -> Void, gets thread: ThreadInfo) {
      TranscriptCommands.shared.controller(for: hit.chat.id)?.closeFind()
      Snapshots.spin(0.3)
      model.openMessage(hit, query: query)
      let held = commands.claimsKeyboard(hit.chat.root)
      action()
      check("released at once: \(name)", held && !commands.claimsKeyboard(hit.chat.root), "held before \(held)")
      check("the composer gets the keyboard: \(name)", composer(of: thread), holder(main))
      Snapshots.spin(0.6)
      check("and keeps it: \(name)", main.firstResponder is ComposerNSTextView, holder(main))
    }
    act("another chat selected", inVisible, { model.selection = front.id }, gets: front)
    act("the same chat's pane focused", inVisible, { model.focusPane(visible.id) }, gets: visible)
    act("a composer clicked", inVisible, {
      let editors = main.contentView?.descendants(of: ComposerNSTextView.self) ?? []
      guard let editor = editors.min(by: { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }) else { return }
      // `NSTextView.mouseDown` follows the mouse until it goes up, so that has to be queued.
      let point = editor.convert(NSPoint(x: 4, y: 4), to: nil)
      func mouse(_ kind: NSEvent.EventType) -> NSEvent? {
        NSEvent.mouseEvent(
          with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: main.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
      }
      if let up = mouse(.leftMouseUp) { NSApp.postEvent(up, atStart: true) }
      if let down = mouse(.leftMouseDown) { main.sendEvent(down) }
    }, gets: visible)

    // Closed before the subagent's transcript is up: its chat is usable straight away.
    model.openMessage(inChild, query: query)
    let held = commands.claimsKeyboard(visible.id)
    SubagentNavigator.shared.close()
    check("released at once: sheet closed", held && !commands.claimsKeyboard(visible.id), "held before \(held)")
    Snapshots.spin(0.8)
    model.focusPane(visible.id)
    check("the composer gets the keyboard: sheet closed", composer(of: visible), holder(main))

    // A chat in its Terminal UI has no find bar to pass the keyboard to.
    model.selection = front.id
    Snapshots.spin(0.3)
    if let session = model.existingSession(visible.id) {
      model.openMessage(inVisible, query: query)
      let held = commands.claimsKeyboard(visible.id)
      // Already a chat, so nothing is started: only the switch itself is what counts.
      OpenInTerminal.setTerminalUI(false, session: session, model: model)
      check("released at once: out of the Terminal UI", held && !commands.claimsKeyboard(visible.id), "held before \(held)")
    }

    // A window that won't give it the keyboard: it gives up, and stops asking.
    commands.controller(for: visible.id)?.closeFind()
    Snapshots.spin(0.3)
    model.openMessage(inVisible, query: query)
    let start = ProcessInfo.processInfo.systemUptime
    var gaveUp: TimeInterval?
    Snapshots.wait(upTo: 6, step: 0.005) {
      main.makeFirstResponder(nil)
      if !commands.claimsKeyboard(visible.id) { gaveUp = ProcessInfo.processInfo.systemUptime - start }
      return gaveUp != nil
    }
    check("gives up on a window without the keyboard", gaveUp.map { $0 > 0.5 } == true, gaveUp.map { "after \($0) s" } ?? "still trying")
    commands.controller(for: visible.id)?.closeFind()
  }

  /// Typing in the real palette: the field stays where it is, Return waits for the messages,
  /// and the footer leads to the ones out of view.
  func palette(below query: String, in jitter: UUID, only: String, shots dir: URL) {
    let host = NSHostingView(rootView: RootView().environment(model).environment(\.colorScheme, .dark))
    let window = Snapshots.hiddenWindow(host, size: CGSize(width: 1000, height: 720))
    Snapshots.spin(0.4)
    model.showPalette = true
    let hideSheets = Self.hideSheets(over: window)
    defer {
      NotificationCenter.default.removeObserver(hideSheets)
      Snapshots.spin(0.6)
      model.showPalette = false
      window.contentView = nil
      window.close()
    }
    var editor: NSTextView? {
      (window.firstResponder as? NSTextView).flatMap { $0.isFieldEditor ? $0 : nil }
    }
    CommandPalette.footerHeights = []
    guard Snapshots.wait(upTo: 3, step: 0.02, until: { editor != nil }), let field = editor?.delegate as? NSTextField
    else {
      return check("palette field has the keyboard", false, holder(window))
    }
    func type(_ text: String) {
      guard let editor else { return }
      editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
    }
    func save(_ name: String) {
      guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
      host.cacheDisplay(in: host.bounds, to: image)
      try? image.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
      print("snapshot \(dir.path)/\(name).png")
    }
    var places: Set<CGFloat> = []
    func watch(_ seconds: TimeInterval) {
      Snapshots.wait(upTo: seconds, step: 0.01) {
        places.insert(field.convert(field.bounds, to: nil).midY.rounded())
        return false
      }
    }
    watch(0.2)
    // A chat that can be opened in a split: the footer is at its fullest.
    type("reconnect race")
    watch(0.5)
    save("palette-messages-footer")
    check("the footer never wraps", CommandPalette.footerHeights.count == 1, "\(CommandPalette.footerHeights.sorted())")
    type("zzqx")
    watch(0.6)
    type(only)
    Snapshots.spin(0.03)
    // Nothing but messages will match, and they aren't here yet.
    if let editor, let press = Snapshots.keyDown("\r", code: 36, in: window) { editor.keyDown(with: press) }
    Snapshots.spin(0.05)
    check("Return waits for the messages", model.showPalette, "it closed the palette")
    model.showPalette = true
    watch(0.8)
    type(query)
    watch(0.8)
    check("the search field stays put", places.count == 1, "at \(places.sorted())")

    save("palette-messages-below")
    // The hint is at the right end of the footer, whose panel starts at a known height.
    guard let list = host.descendants(of: NSScrollView.self).first(where: { abs($0.bounds.width - 580) < 2 }) else { return check("palette has a list", false, "") }
    let frame = list.convert(list.bounds, to: nil)
    let hint = NSPoint(x: frame.maxX - 34, y: frame.minY - 15)
    let top = list.documentVisibleRect.minY
    for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      if let event = NSEvent.mouseEvent(
        with: kind, location: hint, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
        window.sendEvent(event)
      }
    }
    Snapshots.spin(0.5)
    // All the way down: this query's one message is the last row.
    let end = (list.documentView?.frame.height ?? 0) - list.contentView.bounds.height
    check("the footer leads to the messages", end > 60 && abs(list.documentVisibleRect.minY - end) < 2,
      "scrolled from \(top) to \(list.documentVisibleRect.minY) of \(end)")
    save("palette-messages-revealed")
    // ⌘P in the same palette: the same words name chats and messages, but no file.
    // A real checkout by now: until here, that its files can't be listed was part of the check.
    if let cwd = model.chromeThread?.cwd {
      type("zzqx nothing says this")
      watch(0.8)
      check("the empty result has a file error", model.fileIndexErrors[cwd] != nil, "expected a missing checkout")
      let folder = URL(fileURLWithPath: cwd)
      try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      for name in ["App.swift", "AppDelegate.swift", "README.md"] {
        try? Data().write(to: folder.appendingPathComponent(name))
      }
      _ = Shell.run(["git", "init", "-q", cwd])
      if let editor, let press = Snapshots.keyDown("\r", code: 36, in: window) { editor.keyDown(with: press) }
      let loaded = Snapshots.wait(upTo: 10, step: 0.02) { model.fileIndex[cwd]?.contains("App.swift") == true }
      check("Return retries the file listing without closing search",
        loaded && model.showPalette && model.fileIndexErrors[cwd] == nil && editor?.string == "zzqx nothing says this",
        "listed \(loaded), palette \(model.showPalette)")
      type(query)
      watch(0.6)
    }
    model.togglePalette(.files)
    watch(0.6)
    save("palette-messages-files")
    let listed = list.documentView?.frame.height ?? 0
    if let editor { editor.keyDown(with: Snapshots.keyDown("\r", code: 36, in: window)!) }
    Snapshots.spin(0.2)
    check("⌘P finds only files", listed < 120 && model.paletteScope == .files && model.selection != jitter, "\(listed) pt of rows")
    type("app")
    watch(0.6)
    save("palette-messages-files-found")
    model.togglePalette(.all)
    type(query)
    watch(0.8)
    let messages = NSPoint(x: hint.x, y: list.convert(list.bounds, to: nil).minY - 15)
    for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      if let event = NSEvent.mouseEvent(
        with: kind, location: messages, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
        window.sendEvent(event)
      }
    }
    Snapshots.spin(0.5)
    if let editor { editor.keyDown(with: Snapshots.keyDown("\r", code: 36, in: window)!) }
    Snapshots.spin(0.3)
    check("Return then opens the message", !model.showPalette && SubagentNavigator.shared.path == [.session(threadID: jitter)],
      "in front \(model.selectedThread?.title ?? "nothing"), sheet \(window.attachedSheet != nil), palette \(model.showPalette), \(SubagentNavigator.shared.path), keyboard \(holder(window))")
    SubagentNavigator.shared.close()
  }
}
