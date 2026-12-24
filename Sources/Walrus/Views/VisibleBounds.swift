import AppKit

extension NSView {
  /// The part of this view that is on screen, in its own coordinates.
  ///
  /// Use this, not `visibleRect`, to ask whether a click or a focused view lies within this
  /// view. Since macOS 14 views don't clip to their bounds by default (`clipsToBounds`), and
  /// `visibleRect` then spans everything the ancestors show, well past the view itself. A
  /// pane's click monitor claimed clicks in its neighbours that way, so every pane in a split
  /// made itself active on every click and the last monitor to run won.
  var visibleBounds: NSRect { visibleRect.intersection(bounds) }
}

/// An invisible view that sees its window's events before AppKit delivers them, for as long as
/// it is in one.
class EventMonitorView: NSView {
  private var monitor: Any?
  var observed: NSEvent.EventTypeMask { [.leftMouseDown, .rightMouseDown] }

  /// An event of any of the app's windows. Returns what to pass on, nil to consume it.
  func observe(_ event: NSEvent) -> NSEvent? { event }

  /// The pointer is over the visible part of this view, in its own window.
  func isUnder(_ event: NSEvent) -> Bool {
    event.window === window && !isHiddenOrHasHiddenAncestor
      && visibleBounds.contains(convert(event.locationInWindow, from: nil))
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: observed) { [weak self] event in
      guard let self else { return event }
      return observe(event)
    }
  }

  deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}
