import AppKit
import GhosttyTerminal

/// The platform view behind every embedded terminal (`TerminalCache` installs it through
/// `TerminalViewState.makePlatformView`).
///
/// It accepts the first mouse. Without that, a click on a terminal in a window that isn't key
/// (Walrus in the background, or a popped-out terminal window in front) only brings the window
/// forward: AppKit never delivers `mouseDown`, so the terminal never takes the keyboard. The
/// pane under the click still became the active one (`PaneMouseFocus` sees every click), so the
/// highlight moved to the terminal while the typing went on landing in the composer it left.
final class WalrusTerminalView: TerminalView {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
