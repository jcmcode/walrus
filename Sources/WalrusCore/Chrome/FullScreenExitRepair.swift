import CoreGraphics
import Foundation

/// AppKit hides the real window behind a snapshot during the Dock's Space animation. A failed swap
/// leaves an inert duplicate and a hidden window without notification, so FullScreenExitGuard checks
/// after every exit.
package enum FullScreenExitRepair {
  /// What the rule needs to know about one of the app's windows.
  package struct WindowFacts: Equatable {
    /// AppKit may create the snapshot just before or after announcing exit.
    package var existedBefore: Bool
    package var isVisible: Bool
    /// Has a title bar. The picture window is borderless.
    package var isTitled: Bool
    /// Has an identifier. SwiftUI's scene windows have one; AppKit's picture doesn't.
    package var hasIdentifier: Bool
    /// Normal level excludes the island, menus and tooltips.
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
  /// Give a healthy exit queued behind a busy main thread time to finish before repair.
  package static let stallConfirmation: TimeInterval = 1
  /// How long after a finished exit the check runs, so AppKit's own fade is over.
  package static let settleDelay: TimeInterval = 2

  /// Require every snapshot trait before touching a window. Real windows can match individual
  /// traits.
  package static func isLeftover(_ window: WindowFacts, screens: [CGSize]) -> Bool {
    guard !window.existedBefore, window.isVisible, !window.isTitled, !window.hasIdentifier, window.isNormalLevel
    else { return false }
    return screens.contains { abs($0.width - window.size.width) < 1 && abs($0.height - window.size.height) < 1 }
  }

  /// Never undo a user minimize, close or app hide.
  package static func shouldRestore(isVisible: Bool, isMiniaturized: Bool, appHidden: Bool, closed: Bool) -> Bool {
    !isVisible && !isMiniaturized && !appHidden && !closed
  }
}
