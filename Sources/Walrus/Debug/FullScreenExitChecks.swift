import AppKit
import WalrusCore

/// Headless check of `FullScreenExitGuard`, run with the Chrome snapshots. It never enters full
/// screen (that would take over one of the user's displays): it posts the notifications AppKit
/// would and stages the leftovers by hand, in windows far off screen. Prints
/// `ok full-screen exit` or a `FAIL` line for each broken case.
@MainActor
enum FullScreenExitChecks {
  static func run() {
    guard let screen = NSScreen.screens.first?.frame.size else {
      print("skipped full-screen exit: no screen")
      return
    }
    var failures: [String] = []
    /// Borderless like every debug window: AppKit moves a titled one onto a screen.
    func window(size: CGSize, id: String? = nil) -> NSWindow {
      let w = NSWindow(
        contentRect: NSRect(origin: CGPoint(x: -30_000, y: -30_000), size: size), styleMask: [.borderless],
        backing: .buffered, defer: false)
      w.isReleasedWhenClosed = false
      w.alphaValue = 0
      w.identifier = id.map { NSUserInterfaceItemIdentifier($0) }
      w.orderBack(nil)
      return w
    }
    func wait(_ seconds: TimeInterval) { Snapshots.spin(seconds) }
    func post(_ name: Notification.Name, _ w: NSWindow) { NotificationCenter.default.post(name: name, object: w) }

    /// Whether a click still reaches a window of the app. AppKit drops them all during an exit.
    func clickable() -> Bool {
      final class Target: NSView {
        var pressed = false
        override func mouseDown(with event: NSEvent) { pressed = true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
      }
      let target = Target()
      let w = Snapshots.hiddenWindow(target, size: CGSize(width: 200, height: 200))
      defer { w.close() }
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        Snapshots.mouse(type, at: NSPoint(x: 100, y: 100), in: w).map(NSApp.sendEvent)
      }
      return target.pressed
    }

    /// One exit. `stuck` stages what a failed exit leaves: the window ordered out and a
    /// screen-sized picture of it on screen. Returns the windows to inspect.
    func exit(stuck: Bool, announceEnd: Bool) -> (main: NSWindow, picture: NSWindow?, others: [NSWindow]) {
      let main = window(size: CGSize(width: 900, height: 600), id: "main")
      // There before full screen, so never the exit's own: same shape as the picture.
      let old = window(size: screen)
      let guardian = FullScreenExitGuard(window: main, stallDeadline: 0.3, stallConfirmation: 0.1, settleDelay: 0.15)
      post(NSWindow.willEnterFullScreenNotification, main)
      post(NSWindow.didEnterFullScreenNotification, main)
      // Made while in full screen but not the picture: a small panel, one of our own windows
      // and a floating one.
      let small = window(size: CGSize(width: 269, height: 32))
      let ours = window(size: screen, id: "scratch")
      let floating = window(size: screen)
      floating.level = .floating
      // AppKit may make the picture on either side of announcing the exit.
      var picture: NSWindow?
      if stuck, !announceEnd { picture = window(size: screen) }
      post(NSWindow.willExitFullScreenNotification, main)
      if stuck {
        if picture == nil { picture = window(size: screen) }
        main.orderOut(nil)
      }
      if announceEnd { post(NSWindow.didExitFullScreenNotification, main) }
      wait(0.7)
      if !clickable() { failures.append("\(stuck ? "stuck" : "healthy") exit, end \(announceEnd ? "" : "never ")announced: the app takes no clicks") }
      withExtendedLifetime(guardian) {}
      return (main, picture, [old, small, ours, floating])
    }
    func close(_ r: (main: NSWindow, picture: NSWindow?, others: [NSWindow])) {
      ([r.main] + [r.picture].compactMap { $0 } + r.others).forEach { $0.close() }
    }

    for announceEnd in [false, true] {
      let label = announceEnd ? "end announced" : "end never announced"
      let stuck = exit(stuck: true, announceEnd: announceEnd)
      if stuck.picture?.isVisible != false { failures.append("stuck exit (\(label)): the picture stayed") }
      if !stuck.main.isVisible { failures.append("stuck exit (\(label)): the window stayed hidden") }
      if stuck.others.contains(where: { !$0.isVisible }) { failures.append("stuck exit (\(label)): another window was removed") }
      close(stuck)

      let healthy = exit(stuck: false, announceEnd: announceEnd)
      if !healthy.main.isVisible || healthy.others.contains(where: { !$0.isVisible }) {
        failures.append("healthy exit (\(label)): a window was touched")
      }
      close(healthy)
    }

    // Closed in full screen: the window must stay closed, whichever of the close and the exit
    // AppKit announces first, and whether or not the exit's end is announced.
    for closeFirst in [true, false] {
      for announceEnd in [true, false] {
        let main = window(size: CGSize(width: 900, height: 600), id: "main")
        let guardian = FullScreenExitGuard(window: main, stallDeadline: 0.3, stallConfirmation: 0.1, settleDelay: 0.15)
        post(NSWindow.willEnterFullScreenNotification, main)
        post(NSWindow.didEnterFullScreenNotification, main)
        if closeFirst { main.close() }
        post(NSWindow.willExitFullScreenNotification, main)
        if !closeFirst { main.close() }
        if announceEnd { post(NSWindow.didExitFullScreenNotification, main) }
        wait(0.7)
        withExtendedLifetime(guardian) {}
        if !clickable() { failures.append("closed \(closeFirst ? "before" : "during") the exit: the app takes no clicks") }
        if main.isVisible {
          failures.append("closed \(closeFirst ? "before" : "during") the exit: the window came back")
        }
      }
    }

    // A slow exit whose end arrives inside the confirmation gap is healthy: nothing is touched.
    let slow = window(size: CGSize(width: 900, height: 600), id: "main")
    let slowGuard = FullScreenExitGuard(window: slow, stallDeadline: 0.2, stallConfirmation: 0.4, settleDelay: 0.6)
    post(NSWindow.willEnterFullScreenNotification, slow)
    post(NSWindow.didEnterFullScreenNotification, slow)
    post(NSWindow.willExitFullScreenNotification, slow)
    let live = window(size: screen)
    wait(0.35)
    post(NSWindow.didExitFullScreenNotification, slow)
    wait(0.3)
    if !live.isVisible { failures.append("slow exit: the live transition window was removed") }
    withExtendedLifetime(slowGuard) {}
    slow.close()
    live.close()

    failures.forEach {
      print("FAIL full-screen exit: \($0)")
      Snapshots.record("full-screen exit: \($0)")
    }
    if failures.isEmpty { print("ok full-screen exit") }
  }
}
