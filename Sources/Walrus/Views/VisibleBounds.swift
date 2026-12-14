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
