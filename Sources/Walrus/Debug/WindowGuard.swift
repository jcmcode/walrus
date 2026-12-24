import AppKit
import SwiftUI

/// Keeps every window of an isolated run off the user's screen.
///
/// Checks hide the windows they make, but AppKit and SwiftUI make windows too: a sheet, an alert
/// or a popover is a window of its own that doesn't inherit its parent's transparency, and
/// opening a sheet also moves an off-screen parent back onto the display. So a test's sheet sat
/// on the user's desktop while its parent was properly hidden. Hiding is therefore the rule for
/// the whole process, not something each check has to remember.
enum WindowGuard {
  /// Makes every window, existing and future, transparent and click-through for good. Views
  /// still lay out, draw into bitmaps and take events sent to them. Call once, before any check.
  @MainActor static func install() {
    guard Snapshots.isIsolatedRun, !installed else { return }
    installed = true

    typealias SetAlpha = @convention(c) (NSWindow, Selector, CGFloat) -> Void
    let alphaSelector = #selector(setter: NSWindow.alphaValue)
    let createSelector = #selector(NSWindow.init(contentRect:styleMask:backing:defer:))
    typealias SetIgnores = @convention(c) (NSWindow, Selector, Bool) -> Void
    let ignoresSelector = #selector(setter: NSWindow.ignoresMouseEvents)
    guard let alpha = class_getInstanceMethod(NSWindow.self, alphaSelector),
      let ignores = class_getInstanceMethod(NSWindow.self, ignoresSelector),
      let create = class_getInstanceMethod(NSWindow.self, createSelector)
    else { Snapshots.fail("window guard: NSWindow has changed") }

    let setAlpha = unsafeBitCast(method_getImplementation(alpha), to: SetAlpha.self)
    let hide: @convention(block) (NSWindow, CGFloat) -> Void = { window, _ in setAlpha(window, alphaSelector, 0) }
    method_setImplementation(alpha, imp_implementationWithBlock(hide))

    // A popover turns its clicks back on as it opens, and an unseen window must not take the user's.
    let setIgnores = unsafeBitCast(method_getImplementation(ignores), to: SetIgnores.self)
    let passThrough: @convention(block) (NSWindow, Bool) -> Void = { window, _ in setIgnores(window, ignoresSelector, true) }
    method_setImplementation(ignores, imp_implementationWithBlock(passThrough))

    // `init` consumes its receiver and returns it retained. Passing both through unmanaged
    // keeps ARC from adding a retain or release of its own.
    typealias RawCreate = @convention(c) (UnsafeRawPointer, Selector, NSRect, UInt, UInt, Bool) -> UnsafeRawPointer?
    let original = unsafeBitCast(method_getImplementation(create), to: RawCreate.self)
    let made: @convention(block) (UnsafeRawPointer, NSRect, UInt, UInt, Bool) -> UnsafeRawPointer? = {
      let pointer = original($0, createSelector, $1, $2, $3, $4)
      if let pointer { conceal(Unmanaged<NSWindow>.fromOpaque(pointer).takeUnretainedValue()) }
      return pointer
    }
    method_setImplementation(create, imp_implementationWithBlock(made))

    NSApp.windows.forEach(conceal)
    watch()
  }

  /// What the user could see so far, one line per window.
  static var sightings: [String] {
    lock.lock()
    defer { lock.unlock() }
    return seen.values.sorted()
  }

  private static func conceal(_ window: NSWindow) {
    window.alphaValue = 0
    window.ignoresMouseEvents = true
  }

  @MainActor private static var installed = false
  private static let lock = NSLock()
  private static var seen: [Int: String] = [:]
  private static var timer: DispatchSourceTimer?

  /// Asks WindowServer, not AppKit, what is on screen, all through the run and off the main
  /// thread. Looking only once an area had finished missed windows that had closed by then.
  private static func watch() {
    let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "walrus.window-guard", qos: .utility))
    source.schedule(deadline: .now(), repeating: .milliseconds(200))
    source.setEventHandler { look() }
    source.resume()
    timer = source
  }

  private static func look() {
    var displays = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetActiveDisplayList(16, &displays, &count)
    let screens = displays.prefix(Int(count)).map { CGDisplayBounds($0) }
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    for window in windows {
      guard window[kCGWindowOwnerPID as String] as? Int32 == getpid(),
        let alpha = window[kCGWindowAlpha as String] as? Double, alpha > 0,
        let number = window[kCGWindowNumber as String] as? Int,
        let bounds = window[kCGWindowBounds as String] as? NSDictionary,
        let frame = CGRect(dictionaryRepresentation: bounds), !frame.isEmpty,
        screens.contains(where: { $0.intersects(frame) })
      else { continue }
      lock.lock()
      if seen[number] == nil {
        seen[number] = "\(Int(frame.width))x\(Int(frame.height)) at \(Int(frame.minX)),\(Int(frame.minY))"
      }
      lock.unlock()
    }
  }
}

/// Opens the windows a check doesn't make itself, and prints `window guard: ok` if none could be
/// seen. They are a few points wide, so a failure here is no nuisance either.
@MainActor
enum WindowGuardSnapshots: SnapshotArea {
  private struct Opener: View {
    let sheet: Bool
    @State private var open = false
    var body: some View {
      Color.clear.frame(width: 40, height: 40)
        .sheet(isPresented: .constant(open && sheet)) { Color.gray.frame(width: 4, height: 4) }
        .popover(isPresented: .constant(open && !sheet)) { Color.gray.frame(width: 4, height: 4) }
        .onAppear { open = true }
    }
  }

  static func render(_ r: Snapshots.Renderer) {
    let before = WindowGuard.sightings.count
    for sheet in [true, false] {
      let kind = sheet ? "sheet" : "popover"
      let known = Set(NSApp.windows.map(ObjectIdentifier.init))
      let parent = Snapshots.hiddenWindow(NSHostingView(rootView: Opener(sheet: sheet)), size: CGSize(width: 40, height: 40))
      if !sheet, let screen = NSScreen.main { parent.setFrameOrigin(screen.visibleFrame.origin) }
      func opened() -> [NSWindow] {
        NSApp.windows.filter { $0 !== parent && $0.isVisible && ($0 === parent.attachedSheet || !known.contains(ObjectIdentifier($0))) }
      }
      if !Snapshots.wait(upTo: 5, step: 0.05, until: { !opened().isEmpty }) { Snapshots.fail("window guard: the \(kind) didn't open") }
      Snapshots.spin(0.8)
      let windows = opened()
      if windows.contains(where: { $0.alphaValue > 0 || !$0.ignoresMouseEvents }) { Snapshots.fail("window guard: the \(kind) isn't hidden: \(windows.map { "\(type(of: $0)) alpha \($0.alphaValue) clickThrough \($0.ignoresMouseEvents)" }), seen: \(WindowGuard.sightings)") }
      for window in windows where window === parent.attachedSheet { parent.endSheet(window) }
      windows.forEach { $0.orderOut(nil) }
      parent.contentView = nil
      parent.close()
    }
    if WindowGuard.sightings.count > before { Snapshots.fail("window guard: seen on screen: \(WindowGuard.sightings)") }
    print("window guard: ok")
  }
}
