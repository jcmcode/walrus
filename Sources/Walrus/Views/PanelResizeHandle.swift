import AppKit
import SwiftUI

/// The leading edge of a side panel, or the top edge of one along the bottom: a hairline in a grab strip of its own, dragged by an
/// AppKit view. A SwiftUI gesture overlaid on the panel lost its hits and cursor to the text
/// views and terminals beside it, which left about a point of edge that could be caught.
struct PanelResizeHandle: View {
  /// The strip takes layout space, so no neighbor ever lies under it.
  static let width: CGFloat = 9

  let label: String
  /// The panel's width (its height, along the bottom) now; a drag measures from the value it
  /// started on.
  let panelWidth: CGFloat
  /// The direction it is dragged in.
  var axis: Axis = .horizontal
  /// The width the pointer asks for while dragging, before any clamping.
  let drag: (CGFloat) -> Void
  let end: () -> Void
  let reset: () -> Void
  @State private var lit = false

  var body: some View {
    let side = axis == .horizontal, line: CGFloat = lit ? 2 : 1
    ZStack {
      Rectangle()
        .fill(lit ? Theme.accent.opacity(0.85) : Theme.border)
        .frame(width: side ? line : nil, height: side ? nil : line)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: side ? .leading : .top)
      Capsule()
        .fill(lit ? Theme.accent : Theme.borderStrong)
        .frame(width: side ? 3 : 32, height: side ? 32 : 3)
    }
    .frame(width: side ? Self.width : nil, height: side ? nil : Self.width)
    .frame(maxWidth: side ? nil : .infinity, maxHeight: side ? .infinity : nil)
    .background(Theme.sidebar)
    .overlay {
      PanelDragArea(panelWidth: panelWidth, axis: axis, lit: $lit, drag: drag, end: end, reset: reset)
    }
    .help("Drag to resize. Double-click to reset.")
    .accessibilityElement()
    .accessibilityLabel(label)
    .accessibilityAdjustableAction { direction in
      drag(panelWidth + (direction == .increment ? 24 : -24))
      end()
    }
  }
}

/// Drags an edge between two areas. `panelWidth` is the size of the one after it.
struct PanelDragArea: NSViewRepresentable {
  let panelWidth: CGFloat
  let axis: Axis
  @Binding var lit: Bool
  let drag: (CGFloat) -> Void
  let end: () -> Void
  let reset: () -> Void

  func makeNSView(context: Context) -> DragView { DragView() }
  func updateNSView(_ view: DragView, context: Context) { view.area = self }

  final class DragView: NSView {
    var area: PanelDragArea?
    /// Where the drag began, in screen coordinates: the view itself moves as the panel does.
    private var origin: (at: CGFloat, width: CGFloat)?
    private var dragged = false
    private var inside = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      trackingAreas.forEach(removeTrackingArea)
      addTrackingArea(NSTrackingArea(
        rect: .zero, options: [.mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
        owner: self))
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: cursor) }
    override func cursorUpdate(with event: NSEvent) { cursor.set() }
    private var cursor: NSCursor { area?.axis == .vertical ? .resizeUpDown : .resizeLeftRight }

    override func mouseEntered(with event: NSEvent) {
      inside = true
      light(true)
    }

    override func mouseExited(with event: NSEvent) {
      inside = false
      if origin == nil { light(false) }
    }

    override func mouseDown(with event: NSEvent) {
      if event.clickCount == 2 {
        area?.reset()
        return
      }
      guard let area else { return }
      origin = (position(event), area.panelWidth)
      dragged = false
      light(true)
    }

    override func mouseDragged(with event: NSEvent) {
      guard let origin else { return }
      cursor.set()
      let moved = origin.at - position(event)
      // A click that wobbles isn't a resize.
      guard dragged || abs(moved) >= 1 else { return }
      dragged = true
      area?.drag(origin.width + moved)
    }

    override func mouseUp(with event: NSEvent) {
      origin = nil
      if dragged { area?.end() }
      dragged = false
      if !inside { light(false) }
    }

    /// Falls as the panel grows: leftward, or up (where the screen's own numbers rise).
    private func position(_ event: NSEvent) -> CGFloat {
      let point = window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
      return area?.axis == .vertical ? -point.y : point.x
    }

    private func light(_ on: Bool) {
      if area?.lit != on { area?.lit = on }
    }
  }
}
