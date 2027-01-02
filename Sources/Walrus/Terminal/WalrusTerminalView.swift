import AppKit
import GhosttyTerminal

/// The platform view behind every embedded terminal (installed through
/// `TerminalViewState.makePlatformView`).
///
/// It accepts the first mouse. Otherwise a click on a terminal in a non-key window only brings the
/// window forward: the pane becomes active (`PaneMouseFocus` sees every click) while typing still
/// lands in the composer.
final class WalrusTerminalView: TerminalView {
  var sessionName = ""

  /// SwiftUI can briefly mount two views for one state. If the last one
  /// configured goes away, Ghostty's weak attachment can be nil even though
  /// the original view still displays the shell and takes mouse input.
  private static let mounted = NSHashTable<WalrusTerminalView>.weakObjects()

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      Self.mounted.remove(self)
    } else {
      Self.mounted.add(self)
      TerminalCache.shared.shown(sessionName)
    }
  }

  static func mountedView(for state: TerminalViewState, in window: NSWindow? = nil) -> TerminalView? {
    if let view = state.attachedPlatformView, let host = view.window, window == nil || host === window {
      return view
    }
    let matches = mounted.allObjects.filter {
      $0.delegate as AnyObject? === state && $0.window != nil && (window == nil || $0.window === window)
    }
    return matches.count == 1 ? matches.first : nil
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func becomeFirstResponder() -> Bool {
    let taken = super.becomeFirstResponder()
    if taken {
      TerminalCache.shared.lastFocused = sessionName
      noteTypingHere(true)
    }
    return taken
  }

  override func resignFirstResponder() -> Bool {
    let given = super.resignFirstResponder()
    if given { noteTypingHere(false) }
    return given
  }

  /// Later: focus can move during a view update, where observed state must not change.
  private func noteTypingHere(_ here: Bool) {
    let name = sessionName
    DispatchQueue.main.async {
      let cache = TerminalCache.shared
      if here { cache.typingSession = name } else if cache.typingSession == name { cache.typingSession = nil }
    }
  }

  // Keys are followed for `AppModel.runInTerminal`: an untouched shell shows what its empty prompt
  // looks like, and one whose last key wasn't Return isn't free. Any doubt counts as typed.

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
