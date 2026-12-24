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
  /// The tmux session it shows.
  var sessionName = ""

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func becomeFirstResponder() -> Bool {
    let taken = super.becomeFirstResponder()
    if taken { TerminalCache.shared.lastFocused = sessionName }
    return taken
  }

  // Keys are followed for `AppModel.runInTerminal`: a shell nobody has typed into shows what its
  // empty prompt looks like, and one whose last key wasn't Return isn't free. Any doubt counts
  // as typed.

  override func keyDown(with event: NSEvent) {
    let composing = hasMarkedText()
    super.keyDown(with: event)
    let held = event.modifierFlags.intersection([.command, .control, .option, .shift])
    let key = event.charactersIgnoringModifiers?.lowercased()
    if held.contains(.command), key != "v" { return }  // the app's and Ghostty's own, not the shell's
    let entered = !composing && ((held.isEmpty && [36, 76].contains(event.keyCode)) || (held == .control && key == "c"))
    TerminalCache.shared.noteTyping(in: sessionName, entered: entered)
  }

  /// Dictation and the emoji picker insert text without a key.
  override func insertText(_ string: Any, replacementRange: NSRange) {
    super.insertText(string, replacementRange: replacementRange)
    if NSApp.currentEvent?.type != .keyDown { TerminalCache.shared.noteTyping(in: sessionName, entered: false) }
  }

  override func paste(_ sender: Any?) {
    super.paste(sender)
    TerminalCache.shared.noteTyping(in: sessionName, entered: false)
  }

  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    TerminalCache.shared.noteTyping(in: sessionName, entered: false)
    return super.performDragOperation(sender)
  }

  override func otherMouseDown(with event: NSEvent) {
    super.otherMouseDown(with: event)
    TerminalCache.shared.noteTyping(in: sessionName, entered: false)
  }
}
