import AppKit
import Observation

/// Whether at least one regular Walrus window is partly on screen. Not whether the app is
/// active: people keep Walrus beside their editor and expect its git badges to follow their
/// edits. Background pollers gate on this, so an app left buried for hours spawns nothing, and
/// catch up the moment it shows.
@MainActor
@Observable
final class AppActivity {
  static let shared = AppActivity()

  private(set) var isForeground: Bool
  @ObservationIgnored private var handlers: [(Bool) -> Void] = []
  @ObservationIgnored private var waiters: [UUID: Waiter] = [:]

  private struct Waiter {
    let continuation: CheckedContinuation<Void, Never>
    let timer: Task<Void, Never>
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
      center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.update() }
      }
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
      for id in waiters.keys { resume(id) }
    }
    for handler in handlers { handler(now) }
  }

  /// Called with the new state on every foreground/background transition.
  func onChange(_ handler: @escaping (Bool) -> Void) { handlers.append(handler) }

  /// Waits `interval` between polls. In the background it waits until the app comes back, and
  /// then returns at once. Returns early on cancellation.
  func pause(_ interval: Duration) async {
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        let timer = Task { [weak self] in
          try? await Task.sleep(for: interval)
          guard !Task.isCancelled, let self, self.isForeground else { return }
          self.resume(id)
        }
        waiters[id] = Waiter(continuation: c, timer: timer)
      }
    } onCancel: {
      Task { @MainActor in AppActivity.shared.resume(id) }
    }
  }

  private func resume(_ id: UUID) {
    guard let w = waiters.removeValue(forKey: id) else { return }
    w.timer.cancel()
    w.continuation.resume()
  }
}
