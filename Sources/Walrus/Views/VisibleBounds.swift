import AppKit

extension NSView {
  /// On-screen portion of this view in its own coordinates.
  ///
  /// Use instead of `visibleRect` for hit/focus checks: since macOS 14 views default to
  /// `clipsToBounds = false`, so `visibleRect` extends past `bounds` into sibling panes.
  var visibleBounds: NSRect { visibleRect.intersection(bounds) }
}

/// Invisible view installing a local event monitor while attached to a window.
class EventMonitorView: NSView {
  private var monitor: Any?
  var observed: NSEvent.EventTypeMask { [.leftMouseDown, .rightMouseDown] }

  /// Receives events from any app window; return the event to pass it on, or nil to consume.
  func observe(_ event: NSEvent) -> NSEvent? { event }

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
