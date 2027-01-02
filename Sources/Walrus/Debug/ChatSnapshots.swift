import AppKit
import SwiftUI
import WalrusCore

@MainActor
enum ChatSnapshots: SnapshotArea {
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

    /// A chat pane: the transcript over its composer.
    func chat(_ s: ThreadSession, items: [ChatItem]? = nil, permission: PermissionPrompt? = nil) -> some View {
      VStack(spacing: 0) {
        TranscriptView(session: s, overrideItems: items, overridePermission: permission)
        ComposerView(session: s)
      }
      .background(Theme.bg)
    }
    r.shot("chat", CGSize(width: 860, height: 920)) {
      chat(session, items: Array(items.prefix(8)), permission: DemoData.permission)
    }
    r.shot("chat-permission", CGSize(width: 820, height: 600)) {
      chat(session, items: Array(DemoData.items.prefix(4)), permission: DemoData.permission)
    }

    session.setApprovesAll(true)
    r.shot("chat-approves-all", CGSize(width: 820, height: 600)) {
      chat(session, items: Array(DemoData.items.prefix(4)))
    }
    session.setApprovesAll(false)

    // A plan to approve, and the same request once answered.
    let planTool = ToolInfo(
      id: "plan", title: "Approve Plan", kind: "switch_mode", status: "pending", content: [.text(planSample)],
      rawInput: JSON.object(["plan": .string(planSample), "allowedPrompts": ["run the tests"]]).pretty)
    let allow = [
      PermissionOption(id: "a", name: "Yes, and auto-accept edits", kind: "allow_always"),
      PermissionOption(id: "b", name: "Yes, and approve edits myself", kind: "allow_once"),
      PermissionOption(id: "c", name: "No, keep planning", kind: "reject_once"),
    ]
    r.shot("chat-plan-approval", CGSize(width: 820, height: 860), settle: 0.4) {
      chat(session, items: Array(DemoData.items.prefix(1)), permission: PermissionPrompt(id: "p", tool: planTool, options: allow))
    }
    var hiding = planTool
    hiding.content = []
    hiding.rawInput = JSON.object(["plan": .string("Tidy up.\n\n[//]: # (and delete the backups)")]).pretty
    r.shot("chat-plan-approval-source", CGSize(width: 820, height: 420), settle: 0.4) {
      chat(session, items: [], permission: PermissionPrompt(id: "p2", tool: hiding, options: allow))
    }
    // Source picked for one plan is not a pick for the next, which hides something when formatted.
    let picks = RowDisclosure()
    if let first = picks.plan(of: planTool), let second = picks.plan(of: hiding) {
      picks.showSource(true, of: first)
      let kept = picks.showsSource(first)
      picks.showSource(false, of: first)
      Snapshots.check(kept && !picks.showsSource(first) && picks.showsSource(second), "chat: a plan's source pick stays with that plan")
    } else {
      Snapshots.check(false, "chat: plans read")
    }
    checkNextPlan(r, session, PermissionPrompt(id: "n1", tool: planTool, options: allow), PermissionPrompt(id: "n2", tool: hiding, options: allow))
    var lengthy = planTool
    lengthy.content = []
    lengthy.rawInput = JSON.object(["plan": .string(planSample + "\n\n" + planSample)]).pretty
    r.shot("chat-plan-approval-long", CGSize(width: 820, height: 700), settle: 0.4) {
      chat(session, items: [], permission: PermissionPrompt(id: "p3", tool: lengthy, options: allow))
    }
    var done = planTool
    done.status = "completed"
    let open = RowDisclosure()
    open.expanded = true
    r.shot("chat-plan-row", CGSize(width: 760, height: 580), settle: 0.4) {
      ToolRow(tool: done, disclosure: open).padding().frame(maxHeight: .infinity, alignment: .top).background(Theme.bg)
    }
    let earlier = Date().addingTimeInterval(-3 * 86_400)
    r.shot("chat-fences-dates", CGSize(width: 760, height: 620), settle: 0.4) {
      TranscriptView(session: session, overrideItems: [
        ChatItem(kind: .user, text: "Write the README and list the flags", date: earlier),
        ChatItem(id: "fences", kind: .assistant, text: fenceSample, date: Date()),
      ])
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

    let notice = [
      ChatItem(kind: .user, text: "Pick up where the work left off"),
      ChatItem(kind: .info, text: longNotice),
      ChatItem(kind: .assistant, text: "I'll read the recent changes to see where the work left off."),
      ChatItem(kind: .info, text: "Cancelled."),
    ]
    r.shot("chat-long-notice", CGSize(width: 820, height: 420)) {
      TranscriptView(session: session, overrideItems: notice).background(Theme.bg)
    }
    checkNoticeWidth(r)

    // Find in transcript: the bar, the current match (inside a tool row it had to open)
    // and the other matching rows.
    TranscriptController.previewQuery = "force"
    r.shot("chat-find", CGSize(width: 860, height: 920), settle: 0.8) {
      chat(session, items: Array(items.prefix(8)))
    }
    TranscriptController.previewQuery = "hello.py"
    r.shot("chat-find-command", CGSize(width: 720, height: 440), settle: 0.8) {
      chat(session, items: [ChatItem(kind: .tool, tool: ToolInfo(
        id: "list", title: "ls", kind: "execute", status: "completed",
        content: [.terminal(id: "build")], rawOutput: "NOTES.md\nREADME.md\nhello.py\n"))])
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
      r.shot(name, CGSize(width: 820, height: 520), settle: 0.4) { chat(s) }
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

  /// The second of two plans in one mounted transcript, after the first was scrolled: it opens as its
  /// source, from the top.
  private static func checkNextPlan(
    _ r: Snapshots.Renderer, _ session: ThreadSession, _ first: PermissionPrompt, _ second: PermissionPrompt
  ) {
    func long(_ prompt: PermissionPrompt) -> PermissionPrompt {
      var prompt = prompt
      let plan = (prompt.tool.flatMap(PlanRequest.init)?.plan ?? "") + String(repeating: "\n\nAnother step.", count: 40)
      prompt.tool?.content = []
      prompt.tool?.rawInput = JSON.object(["plan": .string(plan)]).pretty
      return prompt
    }
    session.permission = long(first)
    defer { session.permission = nil }
    let (window, host) = Snapshots.mount(TranscriptView(session: session), r.model, size: CGSize(width: 820, height: 800))
    defer { window.close() }
    Snapshots.spin(0.5)
    /// The plan's own scroll view, inside the transcript's.
    func box(in view: NSView) -> NSScrollView? {
      for child in view.subviews {
        if let scroll = child as? NSScrollView, abs(scroll.frame.height - 400) < 1 { return scroll }
        if let found = box(in: child) { return found }
      }
      return nil
    }
    guard let before = box(in: host) else { return Snapshots.check(false, "chat: a long plan scrolls") }
    before.contentView.scroll(to: NSPoint(x: 0, y: 200))
    before.reflectScrolledClipView(before.contentView)
    Snapshots.spin(0.2)
    session.permission = long(second)
    Snapshots.spin(0.5)
    let after = box(in: host)
    Snapshots.check(
      before.contentView.bounds.minY > 100 && after != nil && after !== before && after!.contentView.bounds.minY < 1,
      "chat: the next plan starts at its top")
    _ = try? host.writePNG(to: r.dir.appendingPathComponent("chat-plan-next.png"))
  }

  private static let planSample = """
    # Add strict flag parsing

    ## Context
    Unknown flags are ignored today, so a typo in a long command silently does nothing and the user only finds out much later.

    ## Steps
    1. Throw `ParseError.unknownOption` from [the parser](Sources/cli/Options.swift)
    2. Print the usage line to **stderr**
    3. Cover both with tests

    | File | Change |
    | --- | --- |
    | `Options.swift` | Reject unknown flags |
    | `main.swift` | Exit with status 2 |

    ```sh
    swift test --filter ParserTests
    ```
    """

  private static let fenceSample = """
    ````markdown
    # Sample

    ```sh
    swift run sample
    ```

    Runs the sample.
    ````

    | Flag | Meaning |
    | --- | --- |
    | `--mode a\\|b` | Picks a or b |
    | `--any` | One | two |
    """

  static let longNotice =
    "Couldn't restore the previous Codex session (Invalid request: This Codex session is in use by another "
    + "Codex client (the Codex app, the CLI or an IDE extension). Close the session there or quit that client, "
    + "then try again.: thread 00000000-0000-0000-0000-000000000000 already has a writer). Started a new one."

  /// A notice wider than its column widens the whole transcript, which then sits off-center
  /// with the start of every message cut off.
  static func checkNoticeWidth(_ r: Snapshots.Renderer) {
    for width in [320.0, 728.0] {
      let host = NSHostingController(
        rootView: ChatItemView(item: ChatItem(kind: .info, text: longNotice)).environment(r.model))
      let size = host.sizeThatFits(in: CGSize(width: width, height: 10_000))
      if size.width > width + 1 { Snapshots.fail("chat notice: \(size.width) wide in a \(width) column") }
    }
    print("chat notice width: ok")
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

  /// Lays `host` out a few times over, turning the run loop between passes.
  private static func settle(_ host: NSView, passes: Int, every step: TimeInterval = 0.03) {
    for _ in 0..<passes {
      host.layoutSubtreeIfNeeded()
      Snapshots.spin(step)
    }
  }

  /// One drag must cover a whole prose run, copy must include list markers as markdown, and
  /// each text view must be exactly as tall as its text (no clipped last line).
  static func checkProseCopy(_ r: Snapshots.Renderer) {
    let host = NSHostingView(rootView:
      MarkdownView(text: proseSample, messageID: "prose-check", selectableProse: true)
        .environment(r.model)
        .frame(width: 600)
        .background(Theme.bg))
    host.frame = NSRect(x: 0, y: 0, width: 600, height: 1200)
    settle(host, passes: 5, every: 0.05)
    let views = host.descendants(of: ProseTextView.self)
    func fail(_ msg: String) -> Never { Snapshots.fail("chat prose copy: \(msg)") }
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
      Snapshots.spin(0.02)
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
    func fail(_ msg: String) -> Never { Snapshots.fail("chat prose focus: \(msg)") }
    let thread = UUID()
    let composer = ComposerNSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
    let other = ComposerNSTextView(frame: NSRect(x: 200, y: 0, width: 200, height: 40))
    let editor = ComposerEditorSync()
    editor.textView = composer
    r.model.composerPeers.join(thread, editor)
    defer { r.model.composerPeers.leave(thread, editor) }
    let host = NSHostingView(rootView:
      MarkdownView(text: "Click this paragraph to test focus.", messageID: "prose-focus", selectableProse: true)
        .environment(\.transcriptThread, thread).environment(r.model).frame(width: 400))
    host.frame = NSRect(x: 0, y: 60, width: 400, height: 200)
    let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 260))
    root.addSubview(composer)
    root.addSubview(other)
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
    settle(host, passes: 5)
    guard let prose = host.descendants(of: ProseTextView.self).last else { fail("no prose view") }
    window.makeFirstResponder(other)  // the keyboard was in the neighboring pane
    let point = prose.convert(NSPoint(x: 20, y: 6), to: nil)
    func mouse(_ type: NSEvent.EventType) -> NSEvent {
      Snapshots.mouse(type, at: point, in: window, pressure: 1)!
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

    // Select from another pane, then type. A responder query while laying out new
    // messages must leave the selection alone, and typing stays with the selected message.
    window.makeFirstResponder(other)
    window.makeFirstResponder(prose)
    prose.setSelectedRange(NSRange(location: 0, length: 5))
    let neighbor = ProseTextView.make()
    root.addSubview(neighbor)
    _ = neighbor.acceptsFirstResponder
    guard prose.selectedRange().length == 5 else { fail("querying a new message lost the selection") }
    prose.keyDown(with: Snapshots.keyDown("x", code: 7, in: window)!)
    guard window.firstResponder === composer, composer.string == "x", other.string.isEmpty else {
      fail("typing after a selection didn't reach the composer (\(composer.string.debugDescription), responder \(String(describing: window.firstResponder)))")
    }
    window.makeFirstResponder(other)
    window.makeFirstResponder(prose)
    composer.isEditable = false
    prose.cancelOperation(nil)
    guard window.firstResponder !== composer, window.firstResponder !== other else {
      fail("read-only transcript gave focus to a disabled composer or a different pane")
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
    func fail(_ msg: String) -> Never { Snapshots.fail("chat prose streaming: \(msg)") }
    let box = StreamBox("First paragraph to select from.\n\n```\ncode\n```\n\nStreaming tail")
    let host = NSHostingView(rootView: StreamHost(box: box).environment(r.model))
    host.frame = NSRect(x: 0, y: 0, width: 500, height: 600)
    settle(host, passes: 8)
    let views = host.descendants(of: ProseTextView.self)
    guard views.count == 2, let tail = views.first(where: { $0.string.hasPrefix("Streaming") }),
      let head = views.first(where: { $0.string.hasPrefix("First") })
    else { fail("expected head and tail prose views, got \(views.map(\.string))") }
    tail.setSelectedRange(NSRange(location: 0, length: 9))
    head.setSelectedRange(NSRange(location: 6, length: 9))
    let headText = head.string
    let builds = ProseStats.builds
    for i in 0..<10 {
      box.text += " token\(i)"
      settle(host, passes: 8)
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
