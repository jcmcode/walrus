import AppKit
import WalrusCore

/// Recovers from stalled AppKit full-screen exits (see `FullScreenExitRepair`). One per window.
/// Checks after `stallDeadline` + `stallConfirmation` if exit never finishes, and after
/// `settleDelay` once it does in case the snapshot window outlives the transition.
@MainActor
final class FullScreenExitGuard {
  private weak var window: NSWindow?
  /// Windows present before full-screen (or at exit start if already full-screen at launch).
  /// Held weakly so a closed window's reused address isn't mistaken for an existing window.
  private var before: [WeakWindow] = []
  private var hasBaseline = false
  /// Bumped by every event, so a check scheduled before it is dropped.
  private var generation = 0
  private var closed = false
  /// True while exit is uncompleted; until `didExitFullScreen` posts, AppKit drops all mouse events.
  private var exiting = false
  private var observers: [NSObjectProtocol] = []

  private let stallDeadline: TimeInterval
  private let stallConfirmation: TimeInterval
  private let settleDelay: TimeInterval

  private struct WeakWindow { weak var window: NSWindow? }

  /// The delays are parameters only so the headless check (`FullScreenExitChecks`) can run fast.
  init(
    window: NSWindow, stallDeadline: TimeInterval = FullScreenExitRepair.stallDeadline,
    stallConfirmation: TimeInterval = FullScreenExitRepair.stallConfirmation,
    settleDelay: TimeInterval = FullScreenExitRepair.settleDelay
  ) {
    self.window = window
    self.stallDeadline = stallDeadline
    self.stallConfirmation = stallConfirmation
    self.settleDelay = settleDelay
    let center = NotificationCenter.default
    func on(_ name: Notification.Name, _ run: @escaping @MainActor (FullScreenExitGuard) -> Void) {
      observers.append(
        center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { if let self { run(self) } }
        })
    }
    on(NSWindow.willExitFullScreenNotification) { $0.exitBegan() }
    on(NSWindow.didExitFullScreenNotification) {
      $0.exiting = false
      // Without one this exit has been dealt with, and every window would look like its leftover.
      guard $0.hasBaseline else { return }
      $0.check(after: $0.settleDelay) { $0.repair() }
    }
    // Clear `closed` on re-entry, not exit start: closing a full-screen window posts `willClose`
    // before `willExitFullScreen`, and a closing window must stay closed.
    on(NSWindow.willEnterFullScreenNotification) {
      $0.generation += 1
      $0.closed = false
      $0.exiting = false
    }
    on(NSWindow.didEnterFullScreenNotification) { $0.takeBaseline() }
    on(NSWindow.willCloseNotification) {
      $0.generation += 1
      $0.closed = true
      $0.endExit()  // the check that would have is dropped
    }
  }

  deinit { observers.forEach(NotificationCenter.default.removeObserver) }

  private func takeBaseline() {
    before = NSApp.windows.map { WeakWindow(window: $0) }
    hasBaseline = true
  }

  private func exitBegan() {
    exiting = true
    if !hasBaseline { takeBaseline() }
    check(after: stallDeadline) { $0.check(after: $0.stallConfirmation) { $0.repair() } }
  }

  /// Runs `then` after `delay` unless any other event arrives first.
  private func check(after delay: TimeInterval, then: @escaping @MainActor (FullScreenExitGuard) -> Void) {
    generation += 1
    let scheduled = generation
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.generation == scheduled else { return }
        then(self)
      }
    }
  }

  /// Synthesizes `didExitFullScreen` so AppKit resumes mouse delivery; a late real notification is harmless.
  private func endExit() {
    guard exiting, let window else { return }
    exiting = false
    NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
  }

  private func repair() {
    guard let window else { return }
    defer { endExit() }
    let screens = NSScreen.screens.map(\.frame.size)
    let leftovers = NSApp.windows.filter { candidate in
      guard candidate !== window else { return false }
      let facts = FullScreenExitRepair.WindowFacts(
        existedBefore: before.contains { $0.window === candidate },
        isVisible: candidate.isVisible,
        isTitled: candidate.styleMask.contains(.titled),
        hasIdentifier: !(candidate.identifier?.rawValue ?? "").isEmpty,
        isNormalLevel: candidate.level == .normal,
        size: candidate.frame.size)
      return FullScreenExitRepair.isLeftover(facts, screens: screens)
    }
    leftovers.forEach { $0.orderOut(nil) }
    let restore = FullScreenExitRepair.shouldRestore(
      isVisible: window.isVisible, isMiniaturized: window.isMiniaturized, appHidden: NSApp.isHidden, closed: closed)
    if restore {
      window.orderFront(nil)
      // Reclaim key focus only if Walrus is already active; never steal focus.
      if NSApp.isActive { window.makeKey() }
    }
    before = []
    hasBaseline = false
    guard restore || !leftovers.isEmpty else { return }
    NSLog(
      "walrus: leaving full screen did not finish; removed %d leftover window(s)%@", leftovers.count,
      restore ? " and brought the window back" : "")
  }
}
