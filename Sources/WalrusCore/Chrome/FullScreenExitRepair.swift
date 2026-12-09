import CoreGraphics
import Foundation

/// Decides what to clean up when leaving full screen never finishes.
///
/// To leave full screen AppKit orders the real window out, covers the screen with a picture of
/// it in a window of its own, and swaps them back once the Dock has finished the Space
/// animation. That last step can fail to happen: the picture then stays on the desktop for
/// good, looking like a second Walrus window that takes no clicks, while the real window stays
/// hidden until something else orders it in. Nothing in the app is told, so the window's chrome
/// checks for itself a little after every exit (`FullScreenExitGuard` in the app target).
package enum FullScreenExitRepair {
  /// What the rule needs to know about one of the app's windows.
  package struct WindowFacts: Equatable {
    /// Existed before the window went into full screen. AppKit makes its picture window for
    /// the exit, whether just before or just after it announces one.
    package var existedBefore: Bool
    package var isVisible: Bool
    /// Has a title bar. The picture window is borderless.
    package var isTitled: Bool
    /// Has an identifier. SwiftUI's scene windows have one; AppKit's picture doesn't.
    package var hasIdentifier: Bool
    /// Sits at the normal window level, as the picture does. The island, menus and tooltips
    /// float above it.
    package var isNormalLevel: Bool
    package var size: CGSize

    package init(
      existedBefore: Bool, isVisible: Bool, isTitled: Bool, hasIdentifier: Bool, isNormalLevel: Bool, size: CGSize
    ) {
      self.existedBefore = existedBefore
      self.isVisible = isVisible
      self.isTitled = isTitled
      self.hasIdentifier = hasIdentifier
      self.isNormalLevel = isNormalLevel
      self.size = size
    }
  }

  /// How long an exit may run before it is treated as stuck. A healthy one takes about a second.
  package static let stallDeadline: TimeInterval = 5
  /// A second look after the deadline before acting. If the main thread was busy for the whole
  /// deadline, a healthy exit's end is queued right behind the check and arrives in this gap.
  package static let stallConfirmation: TimeInterval = 1
  /// How long after a finished exit the check runs, so AppKit's own fade is over.
  package static let settleDelay: TimeInterval = 2

  /// True for a window that can only be the exit's leftover picture: made for the exit, on
  /// screen, borderless, anonymous, at the normal level and exactly the size of a screen. Each
  /// condition alone is common (the island is borderless, menus are anonymous), so all of them
  /// must hold, and a window that fails any is never touched.
  package static func isLeftover(_ window: WindowFacts, screens: [CGSize]) -> Bool {
    guard !window.existedBefore, window.isVisible, !window.isTitled, !window.hasIdentifier, window.isNormalLevel
    else { return false }
    return screens.contains { abs($0.width - window.size.width) < 1 && abs($0.height - window.size.height) < 1 }
  }

  /// Whether the exiting window should be ordered back in: it is off screen for no reason the
  /// user gave (they didn't minimize it, close it or hide the app).
  package static func shouldRestore(isVisible: Bool, isMiniaturized: Bool, appHidden: Bool, closed: Bool) -> Bool {
    !isVisible && !isMiniaturized && !appHidden && !closed
  }
}
