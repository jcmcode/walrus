import AppKit
import Darwin
import SwiftUI
import WalrusCore

/// `WALRUS_SNAPSHOT=/tmp/x WALRUS_SNAPSHOT_ONLY=LayoutSoak swift run Walrus` hosts a long
/// transcript in an invisible on-screen window, shakes it the way a day of use does (scrolling, window resizes,
/// the markdown cache being evicted under memory pressure), then lets it sit idle and
/// measures how much CPU the main thread burns. A settled SwiftUI view costs nothing at
/// idle, so anything above a few percent is a layout pass that keeps re-dirtying itself:
/// the failure behind every "Walrus is at 100% CPU" report so far (603b094, 85f4a80 and
/// the transcript after them). It exits non-zero when the idle main thread stays busy.
///
/// Not part of a default snapshot run (it takes several seconds); name it in
/// `WALRUS_SNAPSHOT_ONLY` to run it. `WALRUS_SOAK_TRANSCRIPT=<path to threads/<id>.json>`
/// soaks a real cached transcript, `WALRUS_SOAK_WIDTH` / `WALRUS_SOAK_HEIGHT` size the pane.
/// `WALRUS_SOAK_WORKING=1` soaks it mid-turn, with "Working…" and its ticking elapsed time.
/// It also prints first-layout and re-layout times, worth checking after a transcript change.
@MainActor
enum LayoutSoakSnapshots {
  /// Main-thread CPU share above which an idle view counts as spinning.
  static let idleBudget = 0.10

  static func render(_ r: Snapshots.Renderer) {
    let thread = ThreadInfo(
      projectID: UUID(), agent: "claude", title: "Layout soak", cwd: "/Users/dev/walrus")
    let session = ThreadSession(thread: thread, spec: AgentSpec.defaults[0])
    let env = ProcessInfo.processInfo.environment
    let items = env["WALRUS_SOAK_TRANSCRIPT"].flatMap(load) ?? transcript(copies: 40)
    let size = NSSize(
      width: env["WALRUS_SOAK_WIDTH"].flatMap(Double.init) ?? 820,
      height: env["WALRUS_SOAK_HEIGHT"].flatMap(Double.init) ?? 700)
    session.items = items
    if env["WALRUS_SOAK_WORKING"] != nil {
      // The indicator shows after a prompt, before the reply starts.
      session.items = items + [ChatItem(kind: .user, text: "Keep going")]
      session.status = .working
      if env["WALRUS_SOAK_WORKING"] != "untimed" { session.turnStarted = Date().addingTimeInterval(-55) }
    }
    let host = NSHostingView(
      rootView: TranscriptView(session: session)
        .environment(r.model)
        .background(Theme.bg))
    host.frame = NSRect(origin: .zero, size: size)
    let window = soakWindow(size: size, styleMask: [.borderless])
    window.contentView = host
    window.orderFrontRegardless()
    defer { window.close() }

    let t0 = Date()
    host.layoutSubtreeIfNeeded()
    let firstLayout = Date().timeIntervalSince(t0)
    spin(1.5)
    let t1 = Date()
    window.setContentSize(NSSize(width: size.width - 40, height: size.height))
    host.layoutSubtreeIfNeeded()
    let relayout = Date().timeIntervalSince(t1)
    window.setContentSize(size)
    print(String(format: "layout-soak transcript: %d items, first layout %.0f ms, resize re-layout %.0f ms",
      items.count, firstLayout * 1000, relayout * 1000))
    guard let scroll = host.firstDescendant(of: NSScrollView.self) else {
      print("layout-soak: no scroll view found"); exit(1)
    }
    if session.status == .working {
      // The pulse has to be a layer animation: one driven by SwiftUI costs a pass per frame.
      guard let pulse = host.firstDescendant(of: Shimmer.PulseView.self), pulse.isPulsing else {
        print("layout-soak: \"Working…\" is not pulsing in a layer"); exit(1)
      }
    }
    checkScrollPosition(scroll, session: session, window: window)

    // Shake: jump around the history, evict parsed markdown, resize the pane.
    let heights: [CGFloat] = [1, 0.75, 1.1, 0.85, 1].map { size.height * $0 }
    for (i, height) in heights.enumerated() {
      for fraction in [0.0, 0.35, 0.7, 1.0] {
        scroll.scrollTo(fraction: fraction)
        if i % 2 == 0 {
          MarkdownParser.purgeCache()
          DiffView.purgeCache()
        }
        spin(0.12)
      }
      window.setContentSize(NSSize(width: size.width, height: height))
      spin(0.12)
    }
    TranscriptToolsSoak.check(scroll: scroll, session: session, idleBudget: idleBudget) { mainThreadCPU(during: $0) }
    // Back at the bottom, where the transcript follows new output.
    scroll.scrollTo(fraction: 1)
    MarkdownParser.purgeCache()
    spin(1.0)

    requireVisible(
      window, else: "layout-soak: window is occluded, so SwiftUI skips the passes that loop; result is meaningless")
    requireDisplayFrames(host)
    let cpu = mainThreadCPU(during: 3.0)
    let verdict = cpu <= idleBudget ? "settled" : "SPINNING"
    print(String(format: "layout-soak transcript: idle main-thread CPU %.1f%% (%@)", cpu * 100, verdict))
    if cpu > idleBudget { exit(1) }
    checkRevealOrdering(window: window)
    checkHistoryDiffHeights(window: window, model: r.model)
    checkSubagentPanel(r)
  }

  /// The subagent tree with an agent running, as it sits beside a chat for a whole turn. Its
  /// arcs and pulses have to be layer animations that cost the main thread nothing.
  private static func checkSubagentPanel(_ r: Snapshots.Renderer) {
    let thread = ThreadInfo(projectID: UUID(), agent: "claude", title: "Panel soak", cwd: "/Users/dev/walrus")
    let session = ThreadSession(thread: thread, spec: AgentSpec.defaults[0])
    session.items = SubagentSnapshots.demoItems()
    session.status = .working
    let panel = SubagentPanelState()
    let host = NSHostingView(
      rootView: SubagentSidePanel(session: session, panel: panel, wide: true).environment(r.model).background(Theme.bg))
    let window = soakWindow(
      size: NSSize(width: SubagentPanelState.panelWidth, height: 600), styleMask: [.borderless])
    window.contentView = host
    window.orderFrontRegardless()
    defer { window.close() }
    host.layoutSubtreeIfNeeded()
    spin(1.5)
    func flowing(in view: NSView) -> Bool {
      (view as? TreeBranch.BranchView)?.isFlowing == true || view.subviews.contains(where: flowing)
    }
    guard panel.activated, flowing(in: host) else {
      print("layout-soak: the subagent panel isn't open and animating for a running subagent"); exit(1)
    }
    requireVisible(window, else: "layout-soak: the subagent panel's window is occluded; result is meaningless")
    let cpu = mainThreadCPU(during: 3)
    print(String(format: "layout-soak subagent panel: main-thread CPU with an agent running %.1f%%", cpu * 100))
    if cpu > idleBudget { exit(1) }
  }

  /// The window every soak runs in. It has to be on screen: AppKit marks an offscreen
  /// window occluded, and SwiftUI then skips the display-driven passes that loop. But it
  /// must not be seen. These runs go on while the user works in other apps, and a floating
  /// window on every Space showed up as a ghost transcript over their apps and desktop.
  /// At alpha 0 WindowServer still counts it visible (`occlusionState`) and still drives
  /// its display link, so the soak measures the same passes with nothing drawn. It is
  /// click-through, floats so other windows can't occlude it, and joins every Space so
  /// switching Spaces doesn't either. Callers order it front with `orderFrontRegardless`.
  static func soakWindow(size: NSSize, styleMask: NSWindow.StyleMask) -> NSWindow {
    let origin = NSScreen.main?.visibleFrame.origin ?? .zero
    let window = NSWindow(contentRect: NSRect(origin: origin, size: size), styleMask: styleMask,
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    window.level = .floating
    return window
  }

  /// Something may have passed over the window (a Space switch, a full-screen app): bring it
  /// back, and end the run with `message` if it stays occluded.
  private static func requireVisible(_ window: NSWindow, else message: String) {
    if !window.occlusionState.contains(.visible) {
      window.orderFrontRegardless()
      spin(0.6)
    }
    guard window.occlusionState.contains(.visible) else { print(message); exit(1) }
  }

  /// The soak window is at alpha 0 on the bet that macOS still drives its display cycle.
  /// Check that bet before measuring, so a macOS that stops doing so fails the soak instead
  /// of letting it pass on an idle that was never driven.
  static func requireDisplayFrames(_ view: NSView) {
    final class Ticks: NSObject {
      var count = 0
      @objc func tick(_ link: CADisplayLink) { count += 1 }
    }
    let ticks = Ticks()
    let link = view.displayLink(target: ticks, selector: #selector(Ticks.tick(_:)))
    link.add(to: .main, forMode: .common)
    spin(0.5)
    link.invalidate()
    guard ticks.count >= 15 else {
      print("layout-soak: the soak window got \(ticks.count) display frames in 0.5 s; result is meaningless")
      exit(1)
    }
  }

  /// AppKit posts these two changes synchronously. Drive both orders before yielding
  /// to the follow controller, including the order async Markdown layout can produce.
  private static func checkRevealOrdering(window: NSWindow) {
    final class Document: NSView { override var isFlipped: Bool { true } }
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
    let doc = Document(frame: NSRect(x: 0, y: 0, width: 400, height: 4_000))
    scroll.documentView = doc
    window.contentView = scroll
    let scrolling = TranscriptScrolling()
    scrolling.attach(scroll)
    for growthFirst in [false, true] {
      scrolling.jumpToLatest()
      spin(0.1)
      let target = scroll.documentVisibleRect.offsetBy(dx: 0, dy: -300)
      func grow() { doc.setFrameSize(NSSize(width: doc.frame.width, height: doc.frame.height + 200)) }
      if growthFirst { grow() }
      doc.scrollToVisible(target)
      if !growthFirst { grow() }
      spin(0.1)
      guard !scrolling.following, abs(scroll.documentVisibleRect.minY - target.minY) <= 1 else {
        print("layout-soak: reveal lost to document growth (growth first: \(growthFirst))"); exit(1)
      }
    }
    scrolling.attach(nil)
  }

  /// A wheel step used to change the estimated height of the history above the reader
  /// by more than the step itself. Exercise the native scroll view with live row updates.
  private static func checkScrollPosition(_ scroll: NSScrollView, session: ThreadSession, window: NSWindow) {
    guard let doc = scroll.documentView else { print("layout-soak: missing document"); exit(1) }
    func bottomGap() -> CGFloat {
      let visible = scroll.documentVisibleRect
      return doc.isFlipped ? doc.bounds.maxY - visible.maxY : visible.minY - doc.bounds.minY
    }
    func checkLatest(_ label: String) {
      // A resize or long jump can realize several pages over successive display passes.
      let deadline = Date().addingTimeInterval(1)
      while bottomGap() > 3 && Date() < deadline { spin(0.02) }
      guard bottomGap() <= 3 else {
        print("layout-soak: \(label) left the latest output \(Int(bottomGap())) pt outside the viewport"); exit(1)
      }
    }
    func wheel(_ points: Int32, duringScroll: () -> Void = {}) {
      guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                             wheel1: points, wheel2: 0, wheel3: 0), let event = NSEvent(cgEvent: cg)
      else { print("layout-soak: could not create scroll event"); exit(1) }
      scroll.scrollWheel(with: event)
      duringScroll()
      spin(0.4)
    }
    func appendPage(_ prefix: String) {
      // Put the reply second in its page so the preceding row can reflow independently.
      let size = TranscriptLayout.pageSize
      let count = size + 1 + (size - session.rows.count % size) % size
      var messages = (0..<count).map {
        ChatItem(id: "\(prefix)-\($0)", kind: .user, text: "Message \($0)")
      }
      messages.append(ChatItem(id: "\(prefix)-reply", kind: .assistant, text: "A reply in progress."))
      session.items += messages
      spin(0.4)
    }
    // Even in a tall custom pane, the 360 pt wheel step should land inside this reply.
    let paragraphs = max(50, Int(ceil((scroll.contentView.bounds.height + 440) / 20)))
    let output = String(repeating: "\n\nAnother **paragraph** of output.", count: paragraphs)
    func growReply() {
      session.items[session.rows.count - 1].text += output
      spin(0.4)
    }
    checkLatest("opening the transcript")
    let saved = session.items
    appendPage("soak-burst")
    checkLatest("appending messages")
    growReply()
    checkLatest("growing a message in place")

    wheel(360)
    guard abs(bottomGap() - 360) <= 3 else {
      print("layout-soak: a 360 pt wheel step landed \(Int(bottomGap())) pt from the bottom"); exit(1)
    }
    func checkReading(_ label: String, at position: CGFloat) {
      let shift = scroll.documentVisibleRect.minY - position
      guard abs(shift) <= 3 else {
        print("layout-soak: \(label) moved the reader by \(Int(shift)) pt"); exit(1)
      }
    }
    let gapBeforeEdit = bottomGap()
    let heightBeforeEdit = doc.bounds.height
    session.items[session.rows.count - 2].text += String(repeating: "\nEarlier tool output", count: 40)
    spin(0.4)
    guard doc.bounds.height > heightBeforeEdit + 100, abs(bottomGap() - gapBeforeEdit) <= 3 else {
      print("layout-soak: an earlier row growing in the same page displaced the visible reply"); exit(1)
    }
    let position = scroll.documentVisibleRect.minY
    growReply()
    checkReading("streaming", at: position)
    appendPage("soak-followup")
    checkReading("appending a page", at: position)
    wheel(-200_000)
    checkLatest("scrolling back to the bottom")
    growReply()
    checkLatest("resuming follow after a user scroll")

    let endPosition = scroll.documentVisibleRect.minY
    wheel(360) { session.items[session.rows.count - 1].text += output }
    let travel = (scroll.documentVisibleRect.minY - endPosition) * (doc.isFlipped ? -1 : 1)
    guard abs(travel - 360) <= 3 else {
      print("layout-soak: streaming during a 360 pt wheel step moved the reader by \(Int(travel)) pt"); exit(1)
    }

    // Scrub to older pages, then use the same button as the reader to reattach.
    wheel(12_000)
    guard bottomGap() > 100 else { print("layout-soak: could not reach older pages"); exit(1) }
    let olderPosition = scroll.documentVisibleRect.minY
    appendPage("soak-background")
    checkReading("new output while reading older pages", at: olderPosition)
    func click(at location: NSPoint) {
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        guard let click = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { exit(1) }
        window.sendEvent(click)
      }
      spin(0.4)
    }
    click(at: NSPoint(x: window.frame.width / 2, y: 22))
    checkLatest("Jump to latest")
    growReply()
    checkLatest("resuming follow after Jump to latest")

    // Accessibility can reveal text without generating a live wheel gesture.
    let target = scroll.documentVisibleRect.offsetBy(dx: 0, dy: doc.isFlipped ? -300 : 300)
    doc.scrollToVisible(target)
    let revealed = scroll.documentVisibleRect.minY
    guard bottomGap() > 100 else { print("layout-soak: reveal did not move the viewport"); exit(1) }
    session.items[session.rows.count - 1].text += output
    window.contentView?.layoutSubtreeIfNeeded()
    spin(0.4)
    checkReading("output during a request to reveal text", at: revealed)

    // Visit a thought, expand it, and remount its page. The next click must collapse it.
    let thought = ChatItem(id: "soak-thought", kind: .thought, text: String(repeating: "Thought\n", count: 24))
    session.items = [thought] + (0..<(8 * TranscriptLayout.pageSize)).map {
      ChatItem(id: "soak-history-\($0)", kind: .user, text: "Message \($0)")
    }
    spin(0.4)
    wheel(200_000)
    func clickThought() {
      let x = max(0, (doc.bounds.width - 780) / 2) + 48
      let y = doc.isFlipped ? doc.bounds.minY + 29 : doc.bounds.maxY - 29
      click(at: doc.convert(NSPoint(x: x, y: y), to: nil))
    }
    let collapsed = doc.bounds.height
    clickThought()
    guard doc.bounds.height > collapsed + 100 else { print("layout-soak: thought did not expand"); exit(1) }
    wheel(-200_000)
    wheel(200_000)
    let expanded = doc.bounds.height
    clickThought()
    guard doc.bounds.height < expanded - 100 else { print("layout-soak: thought lost its disclosure state"); exit(1) }
    session.items = saved
    spin(0.3)
    print("layout-soak: wheel scrolling, streaming and Jump to latest held their positions")
  }

  /// Exercise the complete tool card, including its initial expansion and a cold diff.
  /// A placeholder that grows after the worker finishes can keep a lazy history row cycling.
  private static func checkHistoryDiffHeights(window: NSWindow, model: AppModel) {
    for lineCount in [6, 180] {
      let id = "soak-history-diff-\(lineCount)"
      let key = id + "/0"
      let old = (0..<lineCount).map { "let value\($0) = 0" }.joined(separator: "\n")
      let new = old.replacingOccurrences(of: "value3 = 0", with: "value3 = 4")
      let tool = ToolInfo(id: id, title: "Edit Values.swift", kind: "edit", status: "completed",
        content: [.diff(path: "Values.swift", oldText: old, newText: new)])
      DiffView.purgeCache()
      let host = NSHostingView(rootView: ToolRow(tool: tool)
        .environment(model).environment(\.isLazyTranscriptHistory, true).frame(width: 600))
      let first = host.fittingSize.height
      window.contentView = host
      let deadline = Date().addingTimeInterval(3)
      while !DiffView.isCached(key), Date() < deadline { spin(0.02) }
      host.layoutSubtreeIfNeeded()
      let settled = host.fittingSize.height
      guard DiffView.isCached(key), first > 50, abs(first - settled) <= 1 else {
        print("layout-soak: \(lineCount)-line cold history edit changed height from \(first) to \(settled)")
        exit(1)
      }
      print("layout-soak: \(lineCount)-line cold history edit held at \(Int(settled)) pt")
    }
  }

  /// WALRUS_SNAPSHOT_ONLY=ThemeSoak keeps a single workspace mounted while switching
  /// themes and overrides. This exercises the sidebar and composer alongside the chat.
  static func checkThemeSwitching() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-theme-soak-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = Snapshots.scratchModel(in: root)
    let project = Project(name: "Preview", path: root.path)
    model.projects = [project]
    model.threads = (0..<12).map { i in
      ThreadInfo(projectID: project.id, agent: i.isMultiple(of: 2) ? "claude" : "codex",
                 title: "Session " + String(i + 1), cwd: root.path)
    }
    for thread in model.threads.prefix(2) { _ = model.session(for: thread, cachedItems: transcript(copies: 2)) }
    model.selection = model.threads[0].id
    let size = NSSize(width: 1000, height: 660)
    let window = soakWindow(size: size, styleMask: [.titled])
    window.contentView = NSHostingView(rootView: RootView().environment(model))
    window.orderFrontRegardless()
    defer { window.close() }
    func checkWorkspace(_ label: String) {
      window.setContentSize(NSSize(width: size.width - 95, height: size.height))
      spin(0.2)
      model.selection = model.threads[1].id
      spin(0.2)
      window.setContentSize(size)
      model.selection = model.threads[0].id
      checkIdle(label)
    }
    func checkIdle(_ label: String) {
      spin(0.8)
      requireVisible(window, else: "theme-soak: window occluded")
      let cpu = mainThreadCPU(during: 1.5)
      print(String(format: "theme-soak %@ idle %.1f%%", label, cpu * 100))
      if cpu > idleBudget { exit(1) }
    }
    model.config.componentFinish = "automatic"
    for palette in ThemePalette.all {
      model.selectTheme(palette.id)
      checkWorkspace(palette.id)
    }
    model.selectTheme(ThemePalette.walrus.id)
    for material in WindowMaterial.allCases {
      model.config.currentSurface = ThemeSurfaceOptions(material: material, tintHex: "#45AA98")
      checkWorkspace("Walrus " + material.rawValue)
      guard Theme.palette.material == material, Theme.palette.tintHex == "#45AA98",
            window.isOpaque == (material == .opaque || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
      else { print("theme-soak: window did not adopt " + material.rawValue); exit(1) }
    }
    model.config.currentSurface = ThemeSurfaceOptions()
    for finish in ComponentFinish.allCases {
      model.config.componentFinish = finish.rawValue
      checkWorkspace(finish.rawValue)
    }
    model.config.componentFinish = "automatic"
    window.contentView = NSHostingView(rootView: AppearanceSettings().environment(model))
    window.setContentSize(NSSize(width: 660, height: 600))
    for palette in ThemePalette.all where palette.finish != .classic {
      model.selectTheme(palette.id)
      checkIdle("picker " + palette.id)
    }
  }

  /// `WALRUS_SNAPSHOT_ONLY=IslandSoak`: the things that move for as long as agents run, with no
  /// window of Walrus's own in front: the island with several sessions running, and the globe
  /// of a busy browser page. Neither may need the main thread. A repeating SwiftUI symbol
  /// effect redraws every display frame, and each redraw makes the main thread wait for the
  /// render server, which CPU time alone doesn't show.
  static func checkIsland() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-island-soak-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let model = Snapshots.scratchModel(in: root)
    let project = Project(name: "Studio", path: root.path)
    model.projects = [project]
    model.threads = (0..<3).map {
      ThreadInfo(projectID: project.id, agent: "claude", title: "Session \($0)", cwd: root.path)
    }
    for thread in model.threads { model.session(for: thread, cachedItems: []).status = .working }
    let island = ActivityIslandController(model: model, screen: { nil })
    island.refresh()
    guard island.activity.running == 3 else { print("island-soak: sessions aren't running"); exit(1) }
    let window = soakWindow(size: NSSize(width: 340, height: 60), styleMask: [.borderless])
    defer { window.close() }
    /// The view as its animations show it right now.
    func drawn(_ view: NSView) -> Data {
      guard let layer = view.layer, let context = CGContext(data: nil, width: 40, height: 40, bitsPerComponent: 8,
        bytesPerRow: 160, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
        let pixels = context.data else { return Data() }
      (layer.presentation() ?? layer).render(in: context)
      return Data(bytes: pixels, count: 160 * 40)
    }
    func check(_ label: String, _ view: some View) {
      let host = NSHostingView(rootView: view.environment(model))
      window.contentView = host
      window.orderFrontRegardless()
      host.layoutSubtreeIfNeeded()
      spin(1)
      requireVisible(window, else: "island-soak: window occluded")
      requireDisplayFrames(host)
      // Costing nothing only counts if it moves.
      guard let symbol = host.firstDescendant(of: AnimatedSymbol.SymbolView.self),
        Set((0..<10).map { _ in spin(0.1); return drawn(symbol) }).count > 2
      else { print("island-soak: \(label): the symbol isn't animating"); exit(1) }
      let busy = mainThreadBusy(during: 2)
      print(String(format: "island-soak: %@, main thread busy %.1f%%", label, busy * 100))
      if busy > idleBudget { Snapshots.record("island-soak: \(label) keeps the main thread busy") }
    }
    check("3 sessions running", IslandView(island: island))
    check("browser page busy", BrowserGlobe(busy: true, size: 13))
  }

  /// `WALRUS_SNAPSHOT_ONLY=TypingSoak`: main-thread work per keystroke in the composer, and
  /// while a reply streams, in a full window beside a long sidebar and transcript.
  static func checkTyping() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-typing-soak-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let model = Snapshots.scratchModel(in: root)
    let project = Project(name: "Studio", path: root.path)
    model.projects = [project]
    model.threads = (0..<32).map {
      ThreadInfo(projectID: project.id, agent: "claude", title: "Session \($0)", cwd: root.path)
    }
    let session = model.session(for: model.threads[0], cachedItems: transcript(copies: 6))
    model.selection = model.threads[0].id
    let host = NSHostingView(rootView: RootView().environment(model))
    let window = soakWindow(size: NSSize(width: 1100, height: 700), styleMask: [.titled])
    window.contentView = host
    window.orderFrontRegardless()
    defer { window.close() }
    spin(1.5)
    guard let editor = host.descendants(of: NSTextView.self).first(where: \.isEditable) else {
      print("typing-soak: no composer"); exit(1)
    }
    window.makeFirstResponder(editor)
    func measure(_ label: String, count: Int, every: TimeInterval, _ step: (Int) -> Void) {
      var work: [Double] = []
      for i in 0..<count {
        let start = threadCPUTime()
        step(i)
        spin(every)
        work.append((threadCPUTime() - start) * 1000)
      }
      work.sort()
      print(String(format: "typing-soak: %@ median %.1f ms, p95 %.1f ms", label, work[count / 2], work[count * 95 / 100]))
    }
    let words = Array("Please look at the parser and fix the failing case, then run the tests again. ")
    measure("main-thread work per keystroke", count: 120, every: 0.03) { i in
      editor.insertText(String(words[i % words.count]), replacementRange: editor.selectedRange())
    }
    guard editor.string.count == 120 else { print("typing-soak: the composer lost text"); exit(1) }
    session.status = .working
    session.items.append(ChatItem(id: "stream", kind: .assistant, text: "Here is"))
    spin(0.5)
    measure("main-thread work per streamed update", count: 200, every: 0.032) { i in
      let end = i % 40 == 39 ? ".\n\n" : i % 60 == 20 ? " `code` and **bold**" : ""
      session.items[session.rows.count - 1].text += " another few words" + end
    }
  }

  /// Drive real thread and project selections in a mounted workspace with a large
  /// saved index. Record the synchronous layout cost and check that the window settles.
  static func checkNavigation(_ r: Snapshots.Renderer) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-navigation-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = Store(stateURL: root.appendingPathComponent("state.json"), threadsDir: root.appendingPathComponent("threads"))
    let projects = (0..<16).map { Project(name: "Project \($0)", path: r.dir.path) }
    // Half the threads have a worktree on disk, as in daily use: a row whose menu or badge
    // resolves paths while the sidebar draws shows up here.
    let groups = projects.enumerated().map { p, project in
      (0..<32).map { i in
        guard !i.isMultiple(of: 2) else {
          return ThreadInfo(projectID: project.id, agent: "codex", title: "Session \(i)", cwd: project.path)
        }
        let checkout = root.appendingPathComponent("worktrees/\(p)-\(i)")
        try? FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        return ThreadInfo(projectID: project.id, agent: "codex", title: "Session \(i)", cwd: checkout.path,
          branch: "branch-\(i)", isWorktree: true)
      }
    }
    var state = AppState()
    state.projects = projects
    state.threads = groups.flatMap { $0 }
    state.activeProject = projects[0].id
    store.save(state)
    store.flush()
    let model = AppModel(store: store)
    guard model.activeProjectID == projects[0].id,
      let restored = model.selection, model[selected: restored],
      model.threads(in: projects[0]).count == groups[0].count else {
      print("navigation-soak: restored sidebar is incomplete"); exit(1)
    }
    // Narrow the transcript to find which rows cost the most to mount on a switch:
    // WALRUS_NAV_COPIES (default 2), WALRUS_NAV_KIND (e.g. "tool"), WALRUS_NAV_ID (a
    // DemoData id such as "d7", the edit card).
    let navEnv = ProcessInfo.processInfo.environment
    let items = transcript(copies: Int(navEnv["WALRUS_NAV_COPIES"] ?? "") ?? 2)
      .filter { item in navEnv["WALRUS_NAV_KIND"].map { $0 == "\(item.kind)" } ?? true }
      .filter { item in navEnv["WALRUS_NAV_ID"].map { item.id.hasPrefix($0 + "-") } ?? true }
    let targets = groups.prefix(4).flatMap { $0.prefix(2) }
    for t in targets { _ = model.session(for: t, cachedItems: items) }
    model.selection = targets[0].id
    let host = NSHostingView(rootView: RootView().environment(model))
    let window = soakWindow(size: NSSize(width: 1100, height: 700), styleMask: [.titled])
    window.contentView = host
    window.orderFrontRegardless()
    defer { window.close() }
    spin(0.5)
    var samples: [Double] = []
    // Main-thread CPU from the selection until the pane has settled, which also counts
    // the passes after the first layout (scroll anchoring, async markdown, file links).
    var settled: [Double] = []
    for _ in 0..<3 {
      for t in targets where model.selection != t.id {
        let cpuStart = threadCPUTime()
        let start = CACurrentMediaTime()
        model.selection = t.id
        host.layoutSubtreeIfNeeded()
        samples.append((CACurrentMediaTime() - start) * 1000)
        spin(0.4)
        settled.append((threadCPUTime() - cpuStart) * 1000)
        guard model.selectedThread?.id == t.id, model.activeProjectID == t.projectID else {
          print("navigation-soak: selected the wrong session"); exit(1)
        }
      }
    }
    spin(1)
    guard window.occlusionState.contains(.visible) else { print("navigation-soak: window occluded"); exit(1) }
    let cpu = mainThreadCPU(during: 3)
    samples.sort()
    settled.sort()
    print(String(format: "navigation-soak: %d threads, select + layout median %.1f ms, p95 %.1f ms, idle main-thread CPU %.1f%%",
      model.threads.count, samples[samples.count / 2], samples[Int(ceil(Double(samples.count) * 0.95)) - 1], cpu * 100))
    print(String(format: "navigation-soak: main-thread work until settled median %.1f ms, p95 %.1f ms",
      settled[settled.count / 2], settled[Int(ceil(Double(settled.count) * 0.95)) - 1]))
    if cpu > idleBudget { exit(1) }

    // Agents working in the background keep changing the thread index: a new activity time,
    // then the sidebar's pass for it.
    func measureUpdates(_ label: String) {
      var updates: [Double] = []
      for i in 0..<40 {
        let start = threadCPUTime()
        if let index = model.threads.firstIndex(where: { $0.id == groups[3][i % 32].id }) {
          model.threads[index].updated = Date()
        }
        host.layoutSubtreeIfNeeded()
        spin(0.03)
        updates.append((threadCPUTime() - start) * 1000)
      }
      updates.sort()
      print(String(format: "navigation-soak: main-thread work per background thread update%@ median %.1f ms, p95 %.1f ms",
        label, updates[updates.count / 2], updates[Int(ceil(Double(updates.count) * 0.95)) - 1]))
    }
    measureUpdates("")

    // Rows build their menus only when one opens; it still has to offer everything.
    let menu = stride(from: 20.0, to: 660, by: 12).lazy.compactMap { y -> [String]? in
      guard let click = NSEvent.mouseEvent(with: .rightMouseDown, location: NSPoint(x: 110, y: y), modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
        eventNumber: 1, clickCount: 1, pressure: 1) else { return nil }
      var view = host.hitTest(host.superview?.convert(click.locationInWindow, from: nil) ?? .zero)
      while let v = view {
        if let menu = v.menu(for: click) {
          menu.update()
          let titles = menu.items.map(\.title)
          if titles.contains(where: { $0.hasPrefix("Rename") }) { return titles }
        }
        view = v.superview
      }
      return nil
    }.first ?? []
    guard menu.contains(where: { $0.hasPrefix("Archive") }), menu.contains("Delete Thread…") else {
      print("navigation-soak: a sidebar row's menu is missing its actions: \(menu)"); exit(1)
    }
    // SwiftUI keeps an opened menu's view and evaluates it again on each update.
    measureUpdates(" after opening a menu")

    // Exercise the normal pane task too: an unopened session has to replace its
    // loading indicator with the transcript saved for that particular thread.
    let cold = groups[4][0]
    let saved = items + [ChatItem(id: "cold-reply", kind: .assistant, text: "Restored from disk")]
    store.saveTranscript(cold.id, saved)
    store.flush()
    guard model.existingSession(cold.id) == nil else { print("navigation-soak: cold session already loaded"); exit(1) }
    let start = CACurrentMediaTime()
    model.selection = cold.id
    host.layoutSubtreeIfNeeded()
    while model.existingSession(cold.id) == nil, CACurrentMediaTime() - start < 5 { spin(0.01) }
    host.layoutSubtreeIfNeeded()
    guard model.selection == cold.id, let loaded = model.existingSession(cold.id)?.items,
      loaded.map(\.id) == saved.map(\.id), loaded.last?.text == saved.last?.text else {
      print("navigation-soak: cold selection did not restore its transcript"); exit(1)
    }
    print(String(format: "navigation-soak: selected and restored %d items from disk in %.1f ms",
      loaded.count, (CACurrentMediaTime() - start) * 1000))
  }

  /// Copies of the demo transcript with distinct ids and long, varied markdown, so rows
  /// have very different heights and lazy estimates are far from the real sizes.
  private static func transcript(copies: Int) -> [ChatItem] {
    var out: [ChatItem] = []
    for c in 0..<copies {
      for item in DemoData.items where item.kind != .error {
        var copy = item
        copy.id = "\(item.id)-\(c)"
        if copy.kind == .assistant {
          let paragraphs = (0..<(1 + c % 6)).map { p in
            String(repeating: "Paragraph \(p) of reply \(c) explains another wrinkle in the parser. ", count: 1 + (c + p) % 5)
          }
          copy.text += "\n\n" + paragraphs.joined(separator: "\n\n")
        }
        if var tool = copy.tool {
          tool.id = "\(tool.id)-\(c)"
          if tool.status == "in_progress" { tool.status = "completed" }
          copy.tool = tool
        }
        out.append(copy)
      }
    }
    return out
  }

  private static func load(_ path: String) -> [ChatItem]? {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return try? decoder.decode([ChatItem].self, from: data)
  }

  private static func spin(_ seconds: TimeInterval) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
  }

  /// CPU seconds the calling (main) thread has used so far.
  private static func threadCPUTime() -> Double {
    var ts = timespec()
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts)
    return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
  }

  /// Share of `seconds` the main run loop was awake, on CPU or blocked: what an event would
  /// have had to wait behind.
  private static func mainThreadBusy(during seconds: TimeInterval) -> Double {
    var asleep = 0.0
    var since: CFTimeInterval?
    let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue
    let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, .max) { _, activity in
      if activity == .beforeWaiting {
        since = CACurrentMediaTime()
      } else if let start = since {
        asleep += CACurrentMediaTime() - start
        since = nil
      }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
    let start = CACurrentMediaTime()
    spin(seconds)
    return 1 - asleep / (CACurrentMediaTime() - start)
  }

  /// Share of `seconds` the main thread spent on-CPU while the run loop ran.
  private static func mainThreadCPU(during seconds: TimeInterval) -> Double {
    let start = threadCPUTime()
    spin(seconds)
    return (threadCPUTime() - start) / seconds
  }
}

private extension NSScrollView {
  func scrollTo(fraction: Double) {
    guard let doc = documentView else { return }
    let maxY = max(0, doc.frame.height - contentView.bounds.height)
    let y = doc.isFlipped ? maxY * fraction : maxY * (1 - fraction)
    contentView.scroll(to: NSPoint(x: 0, y: y))
    reflectScrolledClipView(contentView)
  }
}
