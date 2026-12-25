import AppKit
import SwiftUI
import WalrusCore

/// Offscreen design snapshots: `WALRUS_SNAPSHOT=/some/dir Walrus` renders key views to PNGs
/// with ImageRenderer and exits. Lets us review the UI without screen-recording permission.
/// Each area conforms to `SnapshotArea` and is listed in `run`.
@MainActor
enum Snapshots {
  /// AppKit consults the current pointer position as well as the event when tracking hover.
  /// Keep both in this offscreen window without moving the user's cursor.
  private final class SnapshotWindow: NSWindow {
    var simulatedPointer: NSPoint?
    override var mouseLocationOutsideOfEventStream: NSPoint {
      simulatedPointer ?? super.mouseLocationOutsideOfEventStream
    }
  }

  @MainActor struct Renderer {
    let dir: URL
    let model: AppModel

    /// Render `view` at `size` (points, 2x scale) via NSHostingView in an offscreen window
    /// so AppKit-backed controls (ScrollView, TextField, Menu, Picker, Toggle) render faithfully.
    func shot<V: View>(_ name: String, _ size: CGSize, settle: TimeInterval = 0.15,
                       preview: SurfacePreview = .bitmap, hoverAt: CGPoint? = nil, @ViewBuilder _ view: () -> V) {
      let content = view()
        .environment(model)
        .environment(\.surfacePreview, preview)
        .frame(width: size.width, height: size.height)
        .background(Theme.bg)
        .environment(\.colorScheme, Theme.isLight ? .light : .dark)

      let host = NSHostingView(rootView: content)
      host.frame = NSRect(origin: .zero, size: size)
      let appearance = NSAppearance(named: Theme.isLight ? .aqua : .darkAqua)
      host.appearance = appearance

      let window = SnapshotWindow(
        contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
        styleMask: [.borderless], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      defer {
        window.contentView = nil
        window.close()
      }
      window.appearance = appearance
      if hoverAt != nil {
        window.acceptsMouseMovedEvents = true
        window.simulatedPointer = CGPoint(x: size.width / 2, y: size.height / 2)
      }
      window.backgroundColor = NSColor(Theme.bg)
      window.contentView = host
      window.orderBack(nil)
      host.layoutSubtreeIfNeeded()
      // Let SwiftUI flush layout & onAppear/task passes briefly.
      Snapshots.spin(settle)
      host.layoutSubtreeIfNeeded()

      if let hoverAt, let move = Snapshots.mouse(.mouseMoved, at: host.convert(hoverAt, to: nil), in: window) {
        window.simulatedPointer = move.locationInWindow
        window.sendEvent(move)
        Snapshots.spin(0.1)
        host.layoutSubtreeIfNeeded()
      }

      guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(size.width * 2),
        pixelsHigh: Int(size.height * 2),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
      else {
        print("snapshot \(name): bitmap init failed")
        Snapshots.record("snapshot \(name): bitmap init failed")
        return
      }
      rep.size = size
      host.cacheDisplay(in: host.bounds, to: rep)

      guard let png = rep.representation(using: .png, properties: [:]) else {
        print("snapshot \(name): png encode failed")
        Snapshots.record("snapshot \(name): png encode failed")
        return
      }
      let url = dir.appendingPathComponent("\(name).png")
      do {
        try png.write(to: url)
        print("snapshot \(url.path)")
      } catch {
        print("snapshot \(name): write failed: \(error.localizedDescription)")
        Snapshots.record("snapshot \(name): write failed")
      }
    }
  }

  /// Runs `body` in a new temporary folder (symlinks resolved) and removes it afterwards.
  static func withDirectory(_ label: String = "snap", _ body: @MainActor (URL) throws -> Void) rethrows {
    let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("walrus-\(label)-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try body(dir)
  }

  private struct GitFailure: LocalizedError, CustomStringConvertible {
    let message: String
    var errorDescription: String? { message }
    var description: String { message }
  }

  /// Runs git in `dir` with a fixed fixture identity and disabled hooks/signing.
  @discardableResult
  static func git(_ dir: String, _ args: [String]) throws -> String {
    let r = Shell.run(
      ["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
       "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null"] + args, cwd: dir)
    guard r.ok else { throw GitFailure(message: "git \(args.joined(separator: " ")): \(r.stderr)") }
    return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// A model on a throwaway store in `dir`, for areas that stage their own projects and threads.
  /// `prefix` keeps several stores apart in one folder.
  static func scratchModel(in dir: URL, prefix: String = "") -> AppModel {
    AppModel(store: Store(
      stateURL: dir.appendingPathComponent(prefix + "state.json"), threadsDir: dir.appendingPathComponent(prefix + "threads")))
  }

  /// Lets the main run loop turn for `seconds`, so SwiftUI, timers and file watchers catch up.
  static func spin(_ seconds: TimeInterval) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
  }

  /// Spins in `step`s until `done` holds or `timeout` has passed, and returns whether it holds.
  @discardableResult
  static func wait(upTo timeout: TimeInterval, step: TimeInterval, until done: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !done(), Date() < deadline { spin(step) }
    return done()
  }

  /// Failures from checks that report by printing and let later areas still render. The run
  /// ends non-zero if any were recorded: a printed line alone leaves a passing exit status.
  static var recordedFailures: [String] = []

  /// Notes a failure without stopping the run; `run` exits non-zero at the end.
  static func record(_ message: String) {
    recordedFailures.append(message)
  }

  /// Ends the run with a `FAIL` line: a broken check must not leave a passing exit status.
  static func fail(_ message: String) -> Never {
    print("FAIL \(message)")
    exit(EXIT_FAILURE)
  }

  /// A window for a check that drives `content` with events: far off screen, invisible and
  /// click-through, because these runs go on while the user works in other apps.
  static func hiddenWindow(_ content: NSView, size: CGSize) -> NSWindow {
    content.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.isReleasedWhenClosed = false
    window.contentView = content
    window.orderBack(nil)
    content.layoutSubtreeIfNeeded()
    return window
  }

  /// A mouse event as AppKit would deliver it to `window`.
  static func mouse(
    _ type: NSEvent.EventType, at location: NSPoint, in window: NSWindow,
    modifiers: NSEvent.ModifierFlags = [], clickCount: Int = 1, pressure: Float? = nil
  ) -> NSEvent? {
    let defaultPressure: Float = (type == .leftMouseDown || type == .rightMouseDown) ? 1 : 0
    return NSEvent.mouseEvent(
      with: type, location: location, modifierFlags: modifiers,
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
      context: nil, eventNumber: 0, clickCount: clickCount, pressure: pressure ?? defaultPressure)
  }

  /// A key press as AppKit would deliver it to `window`. It carries its characters: an event
  /// with none matches every menu item that has no shortcut.
  static func keyDown(
    _ characters: String, code: UInt16, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow? = nil
  ) -> NSEvent? {
    NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
      windowNumber: window?.windowNumber ?? 0, context: nil, characters: characters,
      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
  }

  static var requested: URL? {
    guard let s = ProcessInfo.processInfo.environment["WALRUS_SNAPSHOT"], !s.isEmpty else {
      return nil
    }
    return URL(fileURLWithPath: s)
  }

  /// How long a snapshot or soak run may take before the watchdog ends it. A full run takes
  /// a few minutes; `WALRUS_SNAPSHOT_TIMEOUT` (seconds) overrides it.
  static let timeout: TimeInterval =
    ProcessInfo.processInfo.environment["WALRUS_SNAPSHOT_TIMEOUT"].flatMap(Double.init) ?? 900

  static func run(model: AppModel) {
    guard let dir = requested else { return }
    // A run hung in layout (the very loop the soaks look for) would otherwise sit there for
    // good, burning CPU in the background after the agent that started it has given up. The
    // timer is on a background queue because a stuck main thread can't fire one, and `_exit`
    // skips cleanup that might itself be what stalled.
    let limit = timeout
    DispatchQueue.global().asyncAfter(deadline: .now() + limit) {
      FileHandle.standardError.write(Data("walrus: snapshot run passed \(Int(limit)) s, exiting\n".utf8))
      _exit(EXIT_FAILURE)
    }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // WALRUS_SNAPSHOT_THEME=<theme id> renders in that theme;
    // WALRUS_SNAPSHOT_ONLY=Shell,Chrome limits which areas render (prefix match on the enum name).
    let env = ProcessInfo.processInfo.environment
    if let themeID = env["WALRUS_SNAPSHOT_THEME"], !themeID.isEmpty {
      var cfg = model.config
      cfg.appearance = themeID
      cfg.accentHex = ThemePalette.resolve(themeID).accentHex
      cfg.currentSurface = ThemeSurfaceOptions(
        material: env["WALRUS_SNAPSHOT_MATERIAL"].flatMap(WindowMaterial.init(rawValue:)),
        tintHex: env["WALRUS_SNAPSHOT_TINT"])
      model.config = cfg
    }
    NSApp.appearance = NSAppearance(named: Theme.isLight ? .aqua : .darkAqua)
    let only = env["WALRUS_SNAPSHOT_ONLY"].map { $0.split(separator: ",").map(String.init) }
    func want(_ area: any SnapshotArea.Type) -> Bool {
      guard let only else { return true }
      let name = String(describing: area)
      return only.contains { name.hasPrefix($0) }
    }
    let r = Renderer(dir: dir, model: model)
    let areas: [any SnapshotArea.Type] = [
      WindowGuardSnapshots.self,
      ShellSnapshots.self, ChromeSnapshots.self, ChatSnapshots.self, DiffSnapshots.self, GitGraphSnapshots.self,
      CodeMapSnapshots.self,
      GitHubSnapshots.self, LogoSnapshots.self, ComposerSnapshots.self, NotificationSnapshots.self,
      IslandSnapshots.self, ViewerSnapshots.self, CSVSnapshots.self, TerminalModeSnapshots.self,
      WorkspaceSnapshots.self, ProjectSpacesSnapshots.self, ThreadListSnapshots.self, WorktreeSnapshots.self, SubagentSnapshots.self,
      ScratchSnapshots.self, ThemeSnapshots.self, RambleSnapshots.self, StatusSnapshots.self, HandoffSnapshots.self,
      UsageSnapshots.self, UsagePanelSnapshots.self, BrowserSnapshots.self, ThreadNavSnapshots.self, MCPSnapshots.self, SkillSnapshots.self,
      MessageSearchSnapshots.self, SourceControlSnapshots.self,
      LandingSnapshots.self, MarkdownSnapshots.self, EditorSnapshots.self, LayoutSnapshots.self, CodeChatSnapshots.self, UnifiedChatSnapshots.self, RemoteProjectSnapshots.self, DevicesSnapshots.self, SetupSnapshots.self, SettingsSnapshots.self,
    ]
    var sightings = 0
    for area in areas where want(area) {
      autoreleasepool { area.render(r) }
      newSightings(after: "\(area)", since: &sightings)
    }
    if only == ["HandoffFlow"] {
      do { try HandoffFlow.run(model) } catch { fail("handoff flow: \(error.localizedDescription)") }
    }
    // Opt-in only: it idles for several seconds to measure CPU (see LayoutSoak.swift).
    if only?.contains(where: { "LayoutSoakSnapshots".hasPrefix($0) }) == true { LayoutSoakSnapshots.render(r) }
    if only?.contains("ThemeSoak") == true { LayoutSoakSnapshots.checkThemeSwitching() }
    if only?.contains("IslandSoak") == true { LayoutSoakSnapshots.checkIsland() }
    if only?.contains("TypingSoak") == true { LayoutSoakSnapshots.checkTyping() }
    if only == ["NavigationSoak"] { LayoutSoakSnapshots.checkNavigation(r) }
    if only?.contains("ThemeContrast") == true { ThemeSnapshots.checkContrast() }
    newSightings(after: "the run", since: &sightings)
    exit(recordedFailures.isEmpty ? 0 : EXIT_FAILURE)
  }

  /// A snapshot run goes on while the user works in other apps, so none of its windows may be
  /// seen. `WindowGuard` hides them all and watches throughout; anything it saw fails the run.
  private static func newSightings(after area: String, since count: inout Int) {
    let all = WindowGuard.sightings
    guard all.count > count else { return }
    count = all.count
    print("FAIL window on screen during \(area); seen so far: \(all.joined(separator: ", "))")
    record("window on screen during \(area)")
  }
}

/// One area of the UI. `WALRUS_SNAPSHOT_ONLY` matches a prefix of the conforming type's name.
@MainActor
protocol SnapshotArea {
  static func render(_ r: Snapshots.Renderer)
}

extension NSView {
  /// Every view of `type` below this one, depth first.
  func descendants<T: NSView>(of type: T.Type) -> [T] {
    subviews.flatMap { [$0 as? T].compactMap { $0 } + $0.descendants(of: type) }
  }

  func firstDescendant<T: NSView>(of type: T.Type) -> T? {
    for sub in subviews {
      if let hit = sub as? T { return hit }
      if let hit = sub.firstDescendant(of: type) { return hit }
    }
    return nil
  }
}

// Area snapshots for sidebar, full shell, command palette, and new-thread sheet.
@MainActor
enum ShellSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let p1 = Project(name: "walrus", path: "/Users/dev/Projects/walrus")
    let p2 = Project(name: "agent-sdk", path: "/Users/dev/Projects/agent-sdk")

    let t1 = ThreadInfo(
      projectID: p1.id, agent: "claude", title: "Redesign sidebar & Files panel",
      cwd: p1.path, branch: "ui-polish")
    var t2 = ThreadInfo(
      projectID: p1.id, agent: "codex", title: "Fix ACP reconnect race on wake",
      cwd: p1.path + ".worktrees/fix-acp", branch: "fix/acp-wake", isWorktree: true)
    t2.updated = Date().addingTimeInterval(-420)
    var t3 = ThreadInfo(
      projectID: p2.id, agent: "agy", title: "Add streaming diff benchmarks",
      cwd: p2.path, branch: "main")
    t3.updated = Date().addingTimeInterval(-3600)
    var t4 = ThreadInfo(
      projectID: p1.id, agent: "claude", title: "Old prototype notes", cwd: p1.path)
    t4.archived = true

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-snap-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let previewModel = Snapshots.scratchModel(in: tmp)
    previewModel.projects = [p1, p2]
    previewModel.threads = [t1, t2, t3, t4]
    previewModel.selection = t1.id
    let s1 = previewModel.session(for: t1, cachedItems: [])
    s1.status = ThreadStatus.working
    s1.models = [SessionChoice(id: "sonnet", name: "Claude Sonnet 4")]
    s1.currentModel = "sonnet"
    s1.modes = [SessionChoice(id: "acceptEdits", name: "Accept Edits")]
    s1.currentMode = "acceptEdits"
    s1.contextUsed = 36_000
    s1.contextSize = 200_000
    let s2 = previewModel.session(for: t2, cachedItems: [])
    s2.status = ThreadStatus.needsInput

    let usageSnaps = [
      UsageSnapshot(
        agent: "claude",
        gauges: [
          UsageGauge(label: "5h", percent: 42, resetsAt: Date().addingTimeInterval(7200)),
          UsageGauge(label: "7d", percent: 78, resetsAt: Date().addingTimeInterval(172800)),
        ],
        updated: Date().addingTimeInterval(-90)),
      UsageSnapshot(
        agent: "codex",
        gauges: [UsageGauge(label: "5h", percent: 18, resetsAt: Date().addingTimeInterval(10800))],
        updated: Date().addingTimeInterval(-240)),
      UsageSnapshot(
        agent: "agy",
        gauges: [
          UsageGauge(label: "5h gemini", percent: 12, resetsAt: Date().addingTimeInterval(9000)),
          UsageGauge(label: "7d gemini", percent: 64, resetsAt: Date().addingTimeInterval(400_000)),
        ],
        updated: Date().addingTimeInterval(-3 * 3600)),
    ]

    let pr = Snapshots.Renderer(dir: r.dir, model: previewModel)

    pr.shot("sidebar", CGSize(width: 270, height: 680)) {
      VStack(spacing: 0) {
        SidebarView()
      }
      .overlay(alignment: .bottom) {
        VStack(spacing: 0) {
          Hairline()
          UsagePanel(overrideSnapshots: usageSnaps)
        }
      }
    }

    previewModel.previewFiles(["README.md", "Sources/App.swift", "Tests/AppTests.swift"], in: t1.cwd)
    pr.shot("palette", CGSize(width: 720, height: 520)) {
      CommandPalette()
    }

    previewModel.paletteScope = .files
    pr.shot("palette-files", CGSize(width: 720, height: 520)) {
      CommandPalette()
    }
    previewModel.showPalette = false

    pr.shot("new-thread", CGSize(width: 530, height: 580)) {
      NewThreadSheet(
        project: p1,
        previewOffers: [
          AgentOffer(
            id: previewModel.config.agents.first { $0.enabled }?.id ?? "claude", name: "Claude",
            models: [SessionChoice(id: "opus", name: "Opus"), SessionChoice(id: "sonnet", name: "Sonnet")],
            effortsByModel: ["opus": ["low", "medium", "high"], "sonnet": ["low", "high"]],
            modes: [SessionChoice(id: "auto", name: "Auto"), SessionChoice(id: "plan", name: "Plan")])
        ]
      )
      .padding(16)
    }

    previewModel.placeThread(t2.id, beside: t1.id, edge: .trailing)
    previewModel.placeThread(t3.id, beside: t2.id, edge: .bottom)
    if let root = previewModel.workspace.root {
      pr.shot("shell-workspace", CGSize(width: 1100, height: 750)) {
        WorkspaceView(root: root)
      }
    }

    pr.shot("empty-state", CGSize(width: 760, height: 480)) {
      EmptyStateView()
    }
  }
}
