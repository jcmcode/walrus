import AppKit
import SwiftUI
import WalrusCore

/// The code map in the whole window, with a real `AppModel` on a throwaway repository and a
/// worktree of it (part of `WALRUS_SNAPSHOT_ONLY=CodeMap`): opened from every place that opens
/// it, read from disk, clicked and typed on. Prints `code map window: ok` or a `FAIL` line per
/// problem.
@MainActor
enum CodeMapWindowChecks {
  /// A click or key at a time, as a person would, on a window nobody can see.
  @MainActor final class Hand {
    let window: NSWindow
    let size: CGSize
    init(_ window: NSWindow, size: CGSize) {
      self.window = window
      self.size = size
    }

    /// `p` from the window's top left.
    func click(_ p: CGPoint, times: Int = 1, in other: NSWindow? = nil) {
      let window = other ?? window
      let height = other?.contentView?.bounds.height ?? size.height
      for n in 1...times {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
          guard let e = NSEvent.mouseEvent(
            with: type, location: CGPoint(x: p.x, y: height - p.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: n, pressure: 1)
          else { continue }
          // A text view tracks the mouse in a loop of its own until the button is up.
          if type == .leftMouseDown, let up = NSEvent.mouseEvent(
            with: .leftMouseUp, location: e.locationInWindow, modifierFlags: [], timestamp: e.timestamp + 0.02,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: n, pressure: 0)
          { NSApp.postEvent(up, atStart: false) }
          window.sendEvent(e)
          Snapshots.spin(0.03)
        }
      }
      while NSApp.nextEvent(matching: .leftMouseUp, until: nil, inMode: .default, dequeue: true) != nil {}
      Snapshots.spin(0.15)
    }

    func press(_ characters: String, _ code: UInt16) {
      guard let e = Snapshots.keyDown(characters, code: code, [], in: window) else { return }
      window.sendEvent(e)
      Snapshots.spin(0.1)
    }
    func enter() { press("\r", 36) }
    func escape() { press("\u{1b}", 53) }
    /// Nobody types within a few frames of a screen appearing, and the keyboard needs those.
    func settle() { Snapshots.spin(0.4) }
    func right() { press(String(UnicodeScalar(NSRightArrowFunctionKey)!), 124) }

    /// The middle of the button or checkbox with this accessibility label, from the window's top
    /// left. SwiftUI's own elements answer the calls but don't adopt `NSAccessibilityProtocol`.
    func button(_ label: String, in view: NSView) -> CGPoint? {
      var left: [NSObject] = [view]
      while let next = left.popLast() {
        if next.value(forKey: "accessibilityLabel") as? String == label,
          let role = next.value(forKey: "accessibilityRole") as? String, [NSAccessibility.Role.button, .checkBox].contains(.init(rawValue: role)),
          let frame = (next.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
        {
          let place = window.convertFromScreen(frame)
          return CGPoint(x: place.midX, y: size.height - place.midY)
        }
        left += next.value(forKey: "accessibilityChildren") as? [NSObject] ?? []
      }
      return nil
    }

    /// Where a point of a scroll view's content is in the window, from its top left.
    func point(_ p: CGPoint, in scroll: NSScrollView) -> CGPoint? {
      guard let content = scroll.documentView else { return nil }
      let q = content.convert(CGPoint(x: p.x, y: content.isFlipped ? p.y : content.bounds.height - p.y), to: nil)
      return CGPoint(x: q.x, y: size.height - q.y)
    }
  }

  static func run(_ r: Snapshots.Renderer) {
    var failures: [String] = []
    func expect(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }
    func wait(_ what: String, _ done: () -> Bool) { expect(Snapshots.wait(upTo: 8, step: 0.02, until: done), what) }

    let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("walrus-map-\(UUID().uuidString)")
    let shop = tmp.appendingPathComponent("shop"), notes = tmp.appendingPathComponent("notes"), bare = tmp.appendingPathComponent("empty")
    defer { try? FileManager.default.removeItem(at: tmp) }
    func write(_ text: String, _ path: String, in folder: URL) {
      let url = folder.appendingPathComponent(path)
      try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? text.write(to: url, atomically: true, encoding: .utf8)
    }
    for (path, text) in sources { write(text, path, in: shop) }
    // Not a repository, and one with nothing in it.
    write("export const note = () => title()\nconst title = () => \"a\"\n", "src/note.ts", in: notes)
    try? FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
    let git = ["git", "-C", shop.path, "-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgSign=false"]
    let tree = tmp.appendingPathComponent("shop.worktrees/pay").path
    for args in [["init", "-q", "-b", "main"], ["add", "."], ["commit", "-qm", "one"], ["worktree", "add", "-q", "-b", "pay", tree]] {
      guard Shell.run(git + args).ok else { return Snapshots.record("code map window: git \(args)") }
    }
    write("struct Refund { func pay() { Till().open() } }\n", "Sources/Shop/Refund.swift", in: URL(fileURLWithPath: tree))

    let project = Project(name: "shop", path: shop.path), other = Project(name: "notes", path: notes.path)
    let empty = Project(name: "empty", path: bare.path)
    let chat = ThreadInfo(projectID: project.id, agent: "claude", title: "Tidy the till", cwd: shop.path, branch: "main")
    let work = ThreadInfo(projectID: project.id, agent: "codex", title: "Refunds", cwd: tree, branch: "pay", isWorktree: true)
    let elsewhere = ThreadInfo(projectID: other.id, agent: "claude", title: "Notes", cwd: notes.path)
    let m = Snapshots.scratchModel(in: tmp)
    m.projects = [project, other, empty]
    m.threads = [chat, work, elsewhere]
    for thread in m.threads {
      m.session(for: thread, cachedItems: Array(DemoData.items.prefix(4))).updateSpec(AgentSpec(id: "claude", name: "Claude", command: ["/usr/bin/false"]))
    }
    m.select(chat.id)

    let size = CGSize(width: 1440, height: 860)
    let monitor = ChromeGitMonitor()
    let host = NSHostingView(rootView: RootView(git: monitor).environment(m).environment(\.surfacePreview, .bitmap)
      .environment(\.colorScheme, Theme.isLight ? .light : .dark).frame(width: size.width, height: size.height))
    let window = Snapshots.hiddenWindow(host, size: size)
    defer {
      window.contentView = nil
      window.close()
    }
    let hand = Hand(window, size: size)
    // SwiftUI only says what is on screen once something asks as VoiceOver does. Only for this
    // check: keeping that up to date costs time, which the soak after it measures.
    let assisted = "accessibilityEnhancedUserInterface"
    NSApp.setValue(true, forKey: assisted)
    defer { NSApp.setValue(false, forKey: assisted) }
    Snapshots.spin(0.6)
    func ready() -> Bool { m.codeMapShown && m.codeMap?.map != nil && m.codeMap?.loading == false }
    func shot(_ name: String) {
      host.layoutSubtreeIfNeeded()
      guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
      host.cacheDisplay(in: host.bounds, to: rep)
      let url = r.dir.appendingPathComponent("code-map-window-\(name).png")
      try? rep.representation(using: .png, properties: [:])?.write(to: url)
      print("snapshot \(url.path)")
    }
    /// The widest scroll view that holds the map or the code.
    func canvas() -> NSScrollView? {
      host.descendants(of: NSScrollView.self).filter { $0.window != nil && $0.convert($0.bounds, to: nil).minX > 200 }
        .max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
    }
    func box(_ title: String, side: CodeMapScope.Side = .inside) -> CGPoint? {
      guard let map = m.codeMap, let node = map.scope.nodes.first(where: { $0.title == title && $0.side == side }), let scroll = canvas() else { return nil }
      return hand.point(CodeMapCanvas(model: map) {}.center(node.id, in: scroll.contentView.bounds.size), in: scroll)
    }

    func place() -> String { m.codeMap.flatMap { c in c.map.flatMap { map in map.symbol(at: c.place).map(map.title) } } ?? "\(String(describing: m.codeMap?.place))" }
    /// The middle of some of the code on screen.
    func codePoint(_ text: String) -> CGPoint? {
      guard let source = m.codeMap?.shown.source, let row = source.firstIndex(where: { $0.contains(text) }),
        let column = source[row].range(of: text).map({ source[row].distance(from: source[row].startIndex, to: $0.lowerBound) }),
        let scroll = host.descendants(of: NSScrollView.self).filter({ (500..<900).contains($0.convert($0.bounds, to: nil).minX) }).last,
        let map = m.codeMap?.map, let n = map.symbol(at: m.codeMap!.place)
      else { return nil }
      let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
      let w = ("0" as NSString).size(withAttributes: [.font: font]).width, h = NSLayoutManager().defaultLineHeight(for: font) + 3
      let numbers = CGFloat(String(map.symbols[n].line + source.count - 1).count) * w
      return hand.point(CGPoint(x: 16 + numbers + 14 + (CGFloat(column) + 1.5) * w, y: 16 + (CGFloat(row) + 0.5) * h - 1), in: scroll)
    }

    /// By its accessibility label, because the buttons around one come and go.
    func click(_ label: String) {
      guard let p = hand.button(label, in: host) else { return expect(false, "no button \(label)") }
      hand.click(p)
    }

    // From the rail, for the chat's checkout. The keyboard works once the code is read, with no
    // click first, although the message box had it.
    shot("chat")
    click("Map")
    wait("the rail button didn't open the map", ready)
    expect(m.codeMap?.cwd == shop.path, "the rail opened another folder")
    hand.settle()
    hand.right()
    expect(m.codeMap?.selected != nil, "keys don't work after reading")
    shot("project")
    hand.escape()

    // In by double click, to a file and a function.
    func open(_ title: String) {
      guard let p = box(title) else { return expect(false, "no box \(title)") }
      Snapshots.spin(NSEvent.doubleClickInterval + 0.1)
      hand.click(p, times: 2)
      Snapshots.spin(0.2)
    }
    open("Till.swift")
    expect(m.codeMap?.place == .file("Sources/Shop/Till.swift"), "a double click didn't open the file: \(String(describing: m.codeMap?.place))")
    shot("file")
    open("open")
    expect(m.codeMap?.shown.focus != nil, "a double click didn't open the function")
    hand.settle()
    expect(!(window.firstResponder is NSText), "going in gave the search field the keyboard")
    shot("function")

    // A name in the code leads to that one, although the text can be selected too.
    if let p = codePoint("add(coin)") {
      hand.click(p)
      Snapshots.spin(0.3)
      expect(place() == "Till.add", "a click on a name in the code didn't follow it: \(place())")
    } else {
      expect(false, "no code to click")
    }

    // From Agents the file opens beside the chats, to read, on its line. From Code, in the
    // editor. Either way the map comes back to the same place.
    let line = m.codeMap?.map.flatMap { map in map.symbol(at: m.codeMap!.place).map { map.symbols[$0].line } }
    expect(line != nil, "the function has no line")
    click("Open File")
    wait("Open File in Agents isn't on line \(line ?? 0)") { m.reader?.lineBeingRead == line }
    expect(!m.codeMapShown && !m.showingCode, "Open File in Agents didn't go back to the chats")
    expect(m.reader?.url?.lastPathComponent == "Till.swift", "Open File in Agents opened another file")
    expect(m.markdownDock?.docs.isEmpty != false, "Open File in Agents left a tab open in Code")
    shot("reader")
    click("Map")
    wait("the map didn't reopen over the file being read", ready)
    expect(place() == "Till.add", "reopened from Agents somewhere else: \(place())")
    m.closeGitGraph()
    m.closeReader()

    m.showCode()
    wait("Code didn't show") { m.showingCode }
    click("Map")
    wait("the rail button didn't open the map from Code", ready)
    expect(place() == "Till.add", "opened from Code somewhere else: \(place())")
    hand.settle()
    click("Open File")
    wait("Open File in Code isn't on line \(line ?? 0)") { m.markdownDock?.selected?.caret.lines.lowerBound == line }
    expect(!m.codeMapShown && m.showingCode && m.reader == nil, "Open File in Code left the editor covered")
    expect(m.markdownDock?.selected?.url?.lastPathComponent == "Till.swift", "Open File in Code opened another file")
    shot("editor")
    m.toggleCodeMap(m.gitGraphTargetProject)
    wait("the map didn't reopen", ready)
    expect(place() == "Till.add", "reopened from Code somewhere else: \(place())")

    // An agent moves the function while the map is open: its new lines show, not what is there now.
    m.codeMap?.up()
    write("// A line more.\n\n" + sources["Sources/Shop/Till.swift"]!, "Sources/Shop/Till.swift", in: shop)
    if let node = m.codeMap?.scope.nodes.first(where: { $0.title == "add" }) { m.codeMap?.go(to: node.place) }
    wait("a changed file wasn't read again") { m.codeMap?.shown.source.first?.contains("func add") == true && ready() }
    // Gone altogether: out to the nearest place that is left.
    try? FileManager.default.removeItem(at: shop.appendingPathComponent("Sources/Shop/Coin.swift"))
    if let map = m.codeMap?.map, let coin = map.symbols.indices.first(where: { map.title($0) == "Coin" }) { m.codeMap?.go(to: map.place(of: coin)) }
    wait("a vanished file wasn't noticed") { ready() && m.codeMap?.map?.file(at: "Sources/Shop/Coin.swift") == nil }
    expect(m.codeMap?.shown.focus == nil && m.codeMap?.scope.nodes.isEmpty == false, "a vanished file left an empty screen")
    // Going on while it reads keeps the place gone to.
    m.codeMap?.refresh()
    m.codeMap?.go(to: .file("Sources/Shop/Till.swift"))
    wait("refresh didn't finish", ready)
    expect(m.codeMap?.place == .file("Sources/Shop/Till.swift"), "a refresh undid a move")
    hand.settle()
    hand.right()
    expect(m.codeMap?.selected != nil, "a refresh took the keyboard")

    // Search from the field, the Tests box, zooming and scrolling.
    if let model = m.codeMap, let field = field(in: host, "Find a file") {
      window.makeFirstResponder(field)
      field.currentEditor()?.insertText("receipt")
      Snapshots.spin(0.3)
      shot("search")
      hand.enter()
      expect(model.place == .file("Sources/Shop/Receipt.swift") || model.shown.focus != nil, "a search didn't open what it found")
      hand.settle()
      hand.escape()
      model.go(to: .root)
      Snapshots.spin(0.2)
      let without = model.scope.nodes.count
      click("Tests")
      expect(model.tests && model.scope.nodes.count == without + 1, "the Tests box didn't add the tests")
      model.tests = false
      model.zoom = 1.6
      Snapshots.spin(0.2)
      if let scroll = canvas() {
        let most = (scroll.documentView?.frame.width ?? 0) - scroll.contentView.bounds.width
        expect(most > 0, "zoomed in, the map can't be scrolled")
        scroll.contentView.scroll(to: NSPoint(x: most, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        Snapshots.spin(0.2)
        // The boxes are where they are drawn, scrolled and zoomed.
        if let node = model.scope.nodes.max(by: { (model.layout.spots[$0.id]?.column ?? 0) < (model.layout.spots[$1.id]?.column ?? 0) }), let p = box(node.title) {
          hand.click(p)
          expect(model.selectedNode?.title == node.title, "a click on a scrolled, zoomed map missed")
        }
      }
      model.go(to: .file("Sources/Shop/Till.swift"))
      Snapshots.spin(0.2)
    } else {
      expect(false, "no search field")
    }

    // To the branch graph and back: the same checkout and place.
    m.openGitGraph(project)
    Snapshots.spin(0.3)
    expect(m.branchGraphShown && !m.codeMapShown, "the branch graph didn't open over the map")
    m.toggleCodeMap(project)
    wait("the map didn't come back", ready)
    expect(m.codeMap?.place == .file("Sources/Shop/Till.swift"), "the branch graph lost the place")

    // A chat over it.
    m.select(work.id)
    Snapshots.spin(0.3)
    expect(!m.codeMapShown && m.gitGraphProject == nil, "picking a chat left the map open")

    // The palette, for the worktree of the chat now in front, whose code has a file more.
    m.showPalette = true
    Snapshots.spin(0.4)
    if let field = field(in: host, "Jump to") {
      window.makeFirstResponder(field)
      field.currentEditor()?.insertText("code map")
      Snapshots.spin(0.4)
      shot("palette")
      hand.enter()
    } else {
      expect(false, "no palette field")
    }
    wait("the palette didn't open the map", ready)
    expect(m.codeMap?.cwd == tree && m.codeMap?.map?.file(at: "Sources/Shop/Refund.swift") != nil, "the palette opened another checkout")
    hand.settle()
    hand.right()
    expect(m.codeMap?.selected != nil, "keys don't work after the palette")
    shot("worktree")

    // Its worktree goes while it is on screen.
    m.removeWorktree(for: work)
    wait("the worktree wasn't removed") { m.worktreeWork.isEmpty && !FileManager.default.fileExists(atPath: tree) }
    expect(!m.codeMapShown && m.codeMap == nil, "a removed worktree is still on the map")

    // The tools menu, for a project with other code that isn't a repository.
    m.select(elsewhere.id)
    Snapshots.spin(0.3)
    let before = Set(NSApp.windows.map(ObjectIdentifier.init))
    click("Tools")
    if Snapshots.wait(upTo: 3, step: 0.05, until: { NSApp.windows.contains { !before.contains(ObjectIdentifier($0)) && $0.isVisible } }),
      let popover = NSApp.windows.first(where: { !before.contains(ObjectIdentifier($0)) && $0.isVisible }), let content = popover.contentView
    {
      Snapshots.spin(0.4)
      hand.click(CGPoint(x: content.bounds.midX, y: content.bounds.height - 34), in: popover)
    } else {
      expect(false, "the tools menu didn't open")
    }
    wait("the tools menu didn't open the map", ready)
    expect(m.codeMap?.cwd == notes.path && m.codeMap?.map?.files.count == 1, "a folder without git wasn't read: \(m.codeMap?.map?.error ?? "")")
    shot("no-git")

    // Nothing to map.
    m.switchProject(empty.id)
    m.openCodeMap(empty)
    wait("an empty folder never finished", ready)
    expect(m.codeMap?.map?.files.isEmpty == true && m.codeMap?.map?.error == nil, "an empty folder is an error: \(m.codeMap?.map?.error ?? "")")
    shot("empty")
    hand.settle()
    hand.escape()
    expect(!m.codeMapShown, "Esc didn't close an empty map")

    print("code map window: \(failures.isEmpty ? "ok" : "\(failures.count) problems")")
    for f in failures {
      print("FAIL code map window: \(f)")
      Snapshots.record("code map window: \(f)")
    }
  }

  private static func field(in view: NSView, _ placeholder: String) -> NSTextField? {
    view.descendants(of: NSTextField.self).first { $0.isEditable && ($0.placeholderString ?? $0.placeholderAttributedString?.string ?? "").hasPrefix(placeholder) }
  }

  private static let sources = [
    "Sources/Shop/main.swift": "let till = Till()\ntill.open()\nReceipt.print(till)\n",
    "Sources/Shop/Till.swift": """
    /// Where money goes.
    final class Till {
      private var coins: [Coin] = []

      func open() {
        let coin = Coin(value: 1)
        add(coin)
        Receipt.print(self)
      }

      func add(_ coin: Coin) {
        coins.append(coin)
        count()
      }

      func count() -> Int { coins.map(\\.value).reduce(0, +) }
    }
    """,
    "Sources/Shop/Coin.swift": "struct Coin { let value: Int }\n",
    "Sources/Shop/Receipt.swift": "enum Receipt {\n  static func print(_ till: Till) { line(till.count()) }\n  static func line(_ n: Int) {}\n}\n",
    "Tests/ShopTests/TillTests.swift": "func tillTests() { Till().open() }\n",
  ]
}
