import AppKit
import SwiftUI
import WalrusCore

/// What the debug checks share: throwaway state, windows nobody sees, synthesized input and the
/// ways they report.
extension Snapshots {
  // MARK: Throwaway state

  private nonisolated(unsafe) static var temporaryDirectories: [URL] = []

  /// A new folder under the temporary directory (symlinks resolved). It is removed after its area,
  /// or when the process exits early.
  static func tempDirectory(_ label: String) -> URL {
    if temporaryDirectories.isEmpty {
      atexit { Snapshots.removeTemporaryDirectories() }
    }
    let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("walrus-\(label)-\(UUID().uuidString)")
    do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    catch { fail("temp folder \(label): \(error)") }
    temporaryDirectories.append(dir)
    return dir
  }

  static func removeTemporaryDirectories() {
    for dir in temporaryDirectories { try? FileManager.default.removeItem(at: dir) }
    temporaryDirectories = []
  }

  // MARK: Reporting

  /// A `PASS` / `FAIL` line for a check that lets later ones run; a failure is recorded.
  static func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "PASS" : "FAIL") \(what)")
    if !ok { record(what) }
  }

  /// Prints `PASS what`, or only records `FAIL` for a non-zero exit, with `failure` when that
  /// says more than `what`.
  static func pass(_ ok: Bool, _ what: String, else failure: @autoclosure () -> String? = nil) {
    if ok { print("PASS \(what)") } else { record("FAIL \(failure() ?? what)") }
  }

  /// Ends a soak that found something wrong.
  static func die(_ message: String) -> Never {
    print(message)
    exit(1)
  }

  /// What ends an area whose later steps depend on the one that failed.
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  /// An `expect` that throws at the first failure, naming the `part` it was in.
  static func requirement(_ part: String = "") -> (Bool, String) throws -> Void {
    { ok, what in if !ok { throw Failure(description: part + what) } }
  }

  // MARK: Waiting

  /// Turns the run loop until `work` has answered; nil if it hasn't after `timeout`.
  static func result<T>(
    upTo timeout: TimeInterval, step: TimeInterval = 0.01, of work: @escaping @MainActor () async -> T
  ) -> T? {
    var value: T?
    Task { value = await work() }
    wait(upTo: timeout, step: step) { value != nil }
    return value
  }

  // MARK: Windows and input

  /// Exercise AppKit's real sheet lifetime, including requests made during dismissal.
  static func beginCheckSheet(in window: NSWindow) -> NSWindow {
    let sheet = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 160, height: 60),
      styleMask: .titled, backing: .buffered, defer: false)
    sheet.isReleasedWhenClosed = false
    sheet.alphaValue = 0
    sheet.ignoresMouseEvents = true
    window.beginSheet(sheet)
    guard wait(upTo: 3, step: 0.02, until: { window.attachedSheet === sheet })
    else { fail("test sheet never attached") }
    return sheet
  }

  /// `view` with `model`, laid out at `size` in a `hiddenWindow`.
  static func mount(_ view: some View, _ model: AppModel, size: CGSize) -> (window: NSWindow, host: NSView) {
    let host = NSHostingView(rootView: view.environment(model).frame(width: size.width, height: size.height))
    return (hiddenWindow(host, size: size), host)
  }

  /// Runs `body` against a mounted `view` once it has had `settle` seconds, then closes the window.
  static func mounted(
    _ view: some View, _ model: AppModel, size: CGSize, settle: TimeInterval = 0.3, _ body: (NSWindow) -> Void
  ) {
    let window = mount(view, model, size: size).window
    spin(settle)
    body(window)
    window.discard()
  }

  /// The characters a real press of a key that types no text carries. An event with none matches
  /// every menu item that has no shortcut: a plain Tab the composer passed on once chose "About
  /// Walrus" and put the About panel in the middle of the user's screen.
  private static let keyCharacters: [UInt16: String] = {
    func function(_ key: Int) -> String { String(UnicodeScalar(key)!) }
    return [
      36: "\r", 48: "\t", 51: "\u{7F}", 53: "\u{1B}",
      123: function(NSLeftArrowFunctionKey), 124: function(NSRightArrowFunctionKey),
      125: function(NSDownArrowFunctionKey), 126: function(NSUpArrowFunctionKey),
    ]
  }()

  /// `keyDown` for one of `keyCharacters`; nil for any other key.
  static func keyDown(code: UInt16, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow? = nil) -> NSEvent? {
    // Sending nothing would let a "this key does nothing" check pass untested.
    guard let characters = keyCharacters[code] else {
      fail("no characters known for key \(code)")
      return nil
    }
    return keyDown(characters, code: code, flags, in: window)
  }

  /// Both halves of a click, sent straight to `window`.
  static func click(_ point: NSPoint, in window: NSWindow, clickCount: Int = 1) {
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      mouse(type, at: point, in: window, clickCount: clickCount, pressure: 1).map(window.sendEvent)
    }
  }
}

extension NSWindow {
  /// Takes the content down with the window, so nothing in it goes on running.
  func discard() {
    contentView = nil
    close()
  }

  /// Sends a key press straight to this window.
  func press(_ characters: String, code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
    Snapshots.keyDown(characters, code: code, flags, in: self).map(sendEvent)
  }

  /// `press` for a key that types no text.
  func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
    Snapshots.keyDown(code: code, flags, in: self).map(sendEvent)
  }
}

extension NSView {
  /// Waits for `done`, asking for a layout pass before each look: off screen, nothing reliably
  /// drives an animated update.
  func settles(upTo timeout: TimeInterval = 4, _ done: () -> Bool) -> Bool {
    Snapshots.wait(upTo: timeout, step: 0.03) {
      needsLayout = true
      layoutSubtreeIfNeeded()
      return done()
    }
  }

  /// Draws this view into a PNG at `url`; false when there is nothing to draw into.
  @discardableResult
  func writePNG(to url: URL) throws -> Bool {
    guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return false }
    cacheDisplay(in: bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    try png.write(to: url)
    return true
  }
}

extension UndoManager {
  /// AppKit makes one undo group per event. No event loop runs in a check, so it brackets each
  /// simulated event itself.
  func grouped(_ body: () -> Void) {
    beginUndoGrouping()
    body()
    endUndoGrouping()
  }
}

/// What a check found wrong, reported when it ends.
@MainActor
final class CheckFailures {
  private(set) var all: [String] = []

  func expect(_ ok: Bool, _ what: String) {
    if !ok { all.append(what) }
  }

  /// `name: ok`, or a `FAIL name: …` line per problem, recorded so the run exits non-zero.
  func report(_ name: String, passed: String? = nil, failed: String? = nil, records: Bool = true) {
    if all.isEmpty { return print(passed ?? "\(name): ok") }
    for failure in all {
      print((failed ?? "FAIL \(name): ") + failure)
      if records { Snapshots.record("\(name): \(failure)") }
    }
  }
}

extension AppModel {
  /// Stages what a check starts from, with the first thread in front unless `select` is false.
  func stage(_ projects: [Project], _ threads: [ThreadInfo], select: Bool = true) {
    self.projects = projects
    self.threads = threads
    if select { selection = threads.first?.id }
  }
}

extension Snapshots {
  /// The four chats the split-layout pictures stage, titled `titles` and a minute apart.
  static func quartet(_ project: Project, _ titles: [String]) -> [ThreadInfo] {
    zip(["claude", "codex", "agy", "claude"], titles).enumerated().map { i, spec in
      ThreadInfo(projectID: project.id, agent: spec.0, title: spec.1, cwd: project.path, branch: "main")
        .aged(TimeInterval(60 * i))
    }
  }
}

extension AppModel {
  /// A session for each of `threads`, with a model to show in its composer.
  func showDefaultModel(_ threads: [ThreadInfo]) {
    for thread in threads {
      let s = session(for: thread)
      s.models = [SessionChoice(id: "default", name: "Default model")]
      s.currentModel = "default"
    }
  }
}

extension ThreadInfo {
  /// Last used `seconds` ago, so demo rows sort and show different times.
  func aged(_ seconds: TimeInterval) -> ThreadInfo {
    var thread = self
    thread.updated = Date().addingTimeInterval(-seconds)
    return thread
  }
}
