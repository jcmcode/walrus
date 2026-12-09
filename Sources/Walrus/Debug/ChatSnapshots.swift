import AppKit
import SwiftUI
import WalrusCore

@MainActor
enum ChatSnapshots {
  static func render(_ r: Snapshots.Renderer) {
    let thread = ThreadInfo(
      projectID: UUID(), agent: "claude", title: "Add --verbose flag and strict parsing",
      cwd: "/Users/dev/walrus", branch: "feat/cli-flags")
    let session = ThreadSession(thread: thread, spec: AgentSpec.defaults[0])
    session.models = [
      SessionChoice(id: "sonnet", name: "Claude Sonnet 4"),
      SessionChoice(id: "opus", name: "Claude Opus 4"),
    ]
    session.currentModel = "sonnet"
    session.modes = [
      SessionChoice(id: "acceptEdits", name: "Accept Edits"),
      SessionChoice(id: "plan", name: "Plan"),
    ]
    session.currentMode = "acceptEdits"
    session.contextUsed = 48_200
    session.contextSize = 200_000

    var items = DemoData.items
    // Insert a markdown table example to verify GFM table rendering
    items.insert(
      ChatItem(
        id: "d-table", kind: .assistant,
        text: """
          | Flag | Short | Behavior |
          | --- | --- | --- |
          | `--verbose` | `-v` | Emit structured trace logs |
          | `--force` | `-f` | Overwrite existing outputs |
          | `--unknown` | — | Throws `ParseError.unknownOption` |
          """),
      at: 5
    )

    r.shot("chat", CGSize(width: 860, height: 920)) {
      VStack(spacing: 0) {
        TranscriptView(
          session: session,
          overrideItems: Array(items.prefix(8)),
          overridePermission: DemoData.permission
        )
        ComposerView(session: session)
      }
      .background(Theme.bg)
    }

    r.shot("chat-permission", CGSize(width: 820, height: 600)) {
      VStack(spacing: 0) {
        TranscriptView(
          session: session,
          overrideItems: [DemoData.items[0], DemoData.items[1], DemoData.items[2], DemoData.items[3]],
          overridePermission: DemoData.permission
        )
        ComposerView(session: session)
      }
      .background(Theme.bg)
    }

    r.shot("chat-prose", CGSize(width: 760, height: 900)) {
      TranscriptView(session: session, overrideItems: [ChatItem(id: "prose", kind: .assistant, text: proseSample)])
        .background(Theme.bg)
    }
    // The same message through both renderers, to keep their spacing and fonts in step.
    r.shot("chat-prose-compare", CGSize(width: 1240, height: 760)) {
      HStack(alignment: .top, spacing: 40) {
        MarkdownView(text: proseSample, selectableProse: true)
        MarkdownView(text: proseSample)
      }
      .font(.system(size: 13))
      .padding(24)
      .frame(maxHeight: .infinity, alignment: .top)
      .background(Theme.bg)
    }
    checkProseCopy(r)

    // Find in transcript: the bar, the current match (inside a tool row it had to open)
    // and the other matching rows.
    TranscriptController.previewQuery = "force"
    r.shot("chat-find", CGSize(width: 860, height: 920), settle: 0.8) {
      VStack(spacing: 0) {
        TranscriptView(session: session, overrideItems: Array(items.prefix(8)))
        ComposerView(session: session)
      }
      .background(Theme.bg)
    }
    TranscriptController.previewQuery = nil

    // A failed turn offers Retry under its error; a running one shows elapsed time, the
    // finished reply's duration, and waiting follow-ups with edit and remove.
    let history = [
      ChatItem(kind: .user, text: "Add a --verbose flag"),
      ChatItem(kind: .assistant, text: "Added `--verbose` and a test for it.", worked: 192),
    ]
    let failed = ThreadSession(thread: thread, spec: AgentSpec.defaults[0], cachedItems: history)
    failed.stageForSnapshot(queued: [], failed: ("Now make unknown flags an error", "Claude exited unexpectedly (status 9)."))
    let running = ThreadSession(thread: thread, spec: AgentSpec.defaults[0], cachedItems: history)
    running.stageForSnapshot(queued: ["Also update the README", "Then run the tests"])
    running.status = .working
    running.turnStarted = Date().addingTimeInterval(-83)
    for (name, s) in [("chat-retry", failed), ("chat-working-queue", running)] {
      r.shot(name, CGSize(width: 820, height: 520), settle: 0.4) {
        VStack(spacing: 0) {
          TranscriptView(session: s)
          ComposerView(session: s)
        }
        .background(Theme.bg)
      }
    }

    r.shot("chat-empty", CGSize(width: 820, height: 560)) {
      VStack(spacing: 0) {
        TranscriptView(session: session, overrideItems: [])
        ComposerView(session: session)
        EmptyComposerFooter(empty: true)
      }
      .background(Theme.bg)
    }
  }

  static let proseSample = """
    ## Summary
    The parser now rejects **unknown flags** and the `--verbose` option prints *structured* logs.
    A second line in the same paragraph.

    1. Add the flag to `Options.swift`
    2. Thread it through `run()`
       - nested detail one
       - nested detail two
    3. Update the tests

    - [x] Done item
    - [ ] Open item

    > Quoted note with `code`.
    > Still the quote.
    >
    > > A nested reply.

    ```swift
    let v = Options.parse(args)
    ```

    After the code block, more prose with a [link](https://example.com).
    """

  /// One drag must cover a whole prose run, copy must include list markers as markdown, and
  /// each text view must be exactly as tall as its text (no clipped last line).
  static func checkProseCopy(_ r: Snapshots.Renderer) {
    let host = NSHostingView(rootView:
      MarkdownView(text: proseSample, messageID: "prose-check", selectableProse: true)
        .environment(r.model)
        .frame(width: 600)
        .background(Theme.bg))
    host.frame = NSRect(x: 0, y: 0, width: 600, height: 1200)
    for _ in 0..<5 {
      host.layoutSubtreeIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    var views: [ProseTextView] = []
    func collect(_ v: NSView) {
      if let p = v as? ProseTextView { views.append(p) }
      v.subviews.forEach(collect)
    }
    collect(host)
    func fail(_ msg: String) -> Never {
      print("FAIL chat prose copy: \(msg)")
      exit(EXIT_FAILURE)
    }
    guard views.count == 2 else { fail("expected 2 prose views around the code block, found \(views.count)") }
    let first = views.sorted { $0.convert($0.bounds, to: host).minY > $1.convert($1.bounds, to: host).minY }
    for view in first {
      view.selectAll(nil)
      guard let lm = view.layoutManager, let tc = view.textContainer else { fail("no layout manager") }
      lm.ensureLayout(for: tc)
      let used = ceil(lm.usedRect(for: tc).height)
      if abs(used - view.frame.height) > 1 { fail("frame \(view.frame.height) vs text \(used)") }
    }
    let texts = views.map(\.selectedPlainText)
    guard let top = texts.first(where: { $0.hasPrefix("Summary") }) else { fail("no summary run: \(texts)") }
    let expected = [
      "Summary\n\nThe parser now rejects unknown flags",
      "structured logs.\nA second line in the same paragraph.\n\n1. Add the flag",
      "\n1. Add the flag to Options.swift\n2. Thread it through run()\n  - nested detail one\n  - nested detail two\n3. Update the tests\n\n",
      "- [x] Done item\n- [ ] Open item\n\n",
      "Quoted note with code.\nStill the quote.",
    ]
    for e in expected where !top.contains(e) { fail("copy is missing \(e.debugDescription):\n\(top)") }
    print("chat prose copy: ok (\(views.count) prose views, \(top.count) chars in the first)")

    // Idle: once laid out, more layout passes must not rebuild or re-measure any text.
    let builds = ProseStats.builds, measures = ProseStats.measures
    for _ in 0..<20 {
      host.needsLayout = true
      host.layoutSubtreeIfNeeded()
      host.display()
      RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    if ProseStats.builds != builds || ProseStats.measures != measures {
      fail("idle passes rebuilt \(ProseStats.builds - builds) and measured \(ProseStats.measures - measures) times")
    }
    checkProseStreaming(r)
    checkProseFocus(r)
  }

  private final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
  }

  /// A plain click in a message hands focus straight back to the composer; a selection
  /// keeps it until a printable key, which goes on to the composer.
  static func checkProseFocus(_ r: Snapshots.Renderer) {
    func fail(_ msg: String) -> Never {
      print("FAIL chat prose focus: \(msg)")
      exit(EXIT_FAILURE)
    }
    let composer = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 40))
    let host = NSHostingView(rootView:
      MarkdownView(text: "Click this paragraph to test focus.", messageID: "prose-focus", selectableProse: true)
        .environment(r.model).frame(width: 400))
    host.frame = NSRect(x: 0, y: 60, width: 400, height: 200)
    let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 260))
    root.addSubview(composer)
    root.addSubview(host)
    let window = KeyWindow(contentRect: root.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = root
    // Invisible and click-through, and never `makeKeyAndOrderFront`: this runs while the
    // user works in other apps. The check sends its events straight to the window.
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.orderFrontRegardless()
    window.makeKey()
    defer { window.close() }
    for _ in 0..<5 {
      host.layoutSubtreeIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.03))
    }
    var found: ProseTextView?
    func collect(_ v: NSView) {
      if let p = v as? ProseTextView { found = p }
      v.subviews.forEach(collect)
    }
    collect(host)
    guard let prose = found else { fail("no prose view") }
    window.makeFirstResponder(composer)
    let point = prose.convert(NSPoint(x: 20, y: 6), to: nil)
    func mouse(_ type: NSEvent.EventType) -> NSEvent {
      NSEvent.mouseEvent(
        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    let returns = ProseStats.focusReturns
    NSApp.postEvent(mouse(.leftMouseUp), atStart: false)
    // What NSWindow does with a click (a locked screen or inactive snapshot app won't route
    // a synthesized one): ask the view, make it first responder, then send mouseDown.
    guard prose.acceptsFirstResponder, window.makeFirstResponder(prose) else { fail("message refused focus") }
    prose.mouseDown(with: mouse(.leftMouseDown))
    guard ProseStats.focusReturns == returns + 1 else {
      fail("the click never focused the message (key \(window.isKeyWindow), responder \(type(of: window.firstResponder as Any)))")
    }
    guard window.firstResponder === composer else { fail("click kept focus in the message: \(String(describing: window.firstResponder))") }

    // Select, then type: the key lands in the composer.
    window.makeFirstResponder(prose)
    prose.setSelectedRange(NSRange(location: 0, length: 5))
    let key = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
      windowNumber: window.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x",
      isARepeat: false, keyCode: 7)!
    prose.keyDown(with: key)
    guard window.firstResponder === composer, composer.string == "x" else {
      fail("typing after a selection didn't reach the composer (\(composer.string.debugDescription), responder \(String(describing: window.firstResponder)))")
    }
    print("chat prose focus: ok")
  }

  private final class StreamBox: ObservableObject {
    @Published var text: String
    init(_ text: String) { self.text = text }
  }

  private struct StreamHost: View {
    @ObservedObject var box: StreamBox
    var body: some View {
      MarkdownView(text: box.text, messageID: "prose-stream", selectableProse: true).frame(width: 500)
    }
  }

  /// Streaming appends to the last paragraph: only that text view rebuilds, the reader's
  /// selection in it survives, and the earlier prose run isn't touched.
  static func checkProseStreaming(_ r: Snapshots.Renderer) {
    func fail(_ msg: String) -> Never {
      print("FAIL chat prose streaming: \(msg)")
      exit(EXIT_FAILURE)
    }
    let box = StreamBox("First paragraph to select from.\n\n```\ncode\n```\n\nStreaming tail")
    let host = NSHostingView(rootView: StreamHost(box: box).environment(r.model))
    host.frame = NSRect(x: 0, y: 0, width: 500, height: 600)
    func settle() {
      for _ in 0..<8 {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
      }
    }
    settle()
    var views: [ProseTextView] = []
    func collect(_ v: NSView) {
      if let p = v as? ProseTextView { views.append(p) }
      v.subviews.forEach(collect)
    }
    collect(host)
    guard views.count == 2, let tail = views.first(where: { $0.string.hasPrefix("Streaming") }),
      let head = views.first(where: { $0.string.hasPrefix("First") })
    else { fail("expected head and tail prose views, got \(views.map(\.string))") }
    tail.setSelectedRange(NSRange(location: 0, length: 9))
    head.setSelectedRange(NSRange(location: 6, length: 9))
    let headText = head.string
    let builds = ProseStats.builds
    for i in 0..<10 {
      box.text += " token\(i)"
      settle()
    }
    guard tail.string.hasSuffix("token9") else { fail("tail didn't update: \(tail.string)") }
    guard tail.selectedRange() == NSRange(location: 0, length: 9) else { fail("tail selection lost: \(tail.selectedRange())") }
    guard head.string == headText, head.selectedRange() == NSRange(location: 6, length: 9) else {
      fail("head changed or lost its selection")
    }
    let rebuilt = ProseStats.builds - builds
    guard rebuilt <= 10 else { fail("\(rebuilt) rebuilds for 10 tokens; only the tail should rebuild") }
    let tailFrame = tail.frame.height
    guard let lm = tail.layoutManager, let tc = tail.textContainer else { fail("no layout") }
    lm.ensureLayout(for: tc)
    if abs(ceil(lm.usedRect(for: tc).height) - tailFrame) > 1 { fail("tail clipped after streaming") }
    print("chat prose streaming: ok (\(rebuilt) rebuilds for 10 tokens, selections kept)")
  }
}
