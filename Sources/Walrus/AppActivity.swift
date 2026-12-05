import AppKit
import Observation

/// Whether Walrus is in front of the user: at least one of its regular windows is at
/// least partly on screen. Not whether the app is active: people often keep Walrus
/// visible beside their editor and still expect its git badges to follow their edits.
/// Background pollers (git status, usage probes, GitHub) gate on this so an app left
/// buried or hidden for hours spawns no subprocesses, and catch up the moment it shows. Views may read
/// `isForeground` to hold animations still; it changes only on those transitions.
@MainActor
@Observable
final class AppActivity {
  static let shared = AppActivity()

  private(set) var isForeground: Bool
  @ObservationIgnored private var handlers: [(Bool) -> Void] = []
  @ObservationIgnored private var waiters: [UUID: Waiter] = [:]
  @ObservationIgnored private var observers: [NSObjectProtocol] = []

  private struct Waiter {
    var continuation: CheckedContinuation<Void, Never>
    var timer: Task<Void, Never>?
    /// Wake as soon as the app returns to the foreground, even before the interval is up.
    var wakeOnForeground: Bool
    /// The interval ran out while in the background; resume on the next return.
    var due = false
  }

  private init() {
    isForeground = Self.measure()
    let center = NotificationCenter.default
    let names: [Notification.Name] = [
      NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
      NSApplication.didHideNotification, NSApplication.didUnhideNotification,
      NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
    ]
    for name in names {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.update() }
        })
    }
  }

  /// Panels (the island, popovers) stay on screen while the main windows are buried,
  /// so only regular windows count as "visible".
  private static func measure() -> Bool {
    let app = NSApplication.shared
    guard !app.isHidden else { return false }
    return app.windows.contains { w in
      !(w is NSPanel) && w.isVisible && w.occlusionState.contains(.visible)
    }
  }

  private func update() {
    // A closing window is still in `windows` during `willClose`; measure on the next turn.
    DispatchQueue.main.async {
      MainActor.assumeIsolated { self.apply(Self.measure()) }
    }
  }

  private func apply(_ now: Bool) {
    guard now != isForeground else { return }
    isForeground = now
    if now {
      for (id, w) in waiters where w.wakeOnForeground || w.due { resume(id) }
    }
    for handler in handlers { handler(now) }
  }

  /// Called with the new state on every foreground/background transition.
  func onChange(_ handler: @escaping (Bool) -> Void) { handlers.append(handler) }

  /// Waits `interval` of foreground time between polls. In the background it waits until
  /// the app comes back; with `wakeOnForeground` it then returns at once (a refresh on
  /// return), otherwise only if the interval also ran out. Returns early on cancellation.
  func pause(_ interval: Duration, wakeOnForeground: Bool = true) async {
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        let timer = Task { [weak self] in
          try? await Task.sleep(for: interval)
          guard !Task.isCancelled, let self else { return }
          if self.isForeground { self.resume(id) } else { self.waiters[id]?.due = true }
        }
        waiters[id] = Waiter(continuation: c, timer: timer, wakeOnForeground: wakeOnForeground)
      }
    } onCancel: {
      Task { @MainActor in AppActivity.shared.resume(id) }
    }
  }

  private func resume(_ id: UUID) {
    guard let w = waiters.removeValue(forKey: id) else { return }
    w.timer?.cancel()
    w.continuation.resume()
  }
}
