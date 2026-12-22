import AppKit
import SwiftUI

/// The leading edge of a side panel: a hairline in a grab strip of its own, dragged by an
/// AppKit view. A SwiftUI gesture overlaid on the panel lost its hits and cursor to the text
/// views and terminals beside it, which left about a point of edge that could be caught.
struct PanelResizeHandle: View {
  /// The strip takes layout space, so no neighbor ever lies under it.
  static let width: CGFloat = 9

  let label: String
  /// The panel's width now; a drag measures from the value it started on.
  let panelWidth: CGFloat
  /// The width the pointer asks for while dragging, before any clamping.
  let drag: (CGFloat) -> Void
  let end: () -> Void
  let reset: () -> Void
  @State private var lit = false

  var body: some View {
    ZStack {
      Rectangle()
        .fill(lit ? Theme.accent.opacity(0.85) : Theme.border)
        .frame(width: lit ? 2 : 1)
        .frame(maxWidth: .infinity, alignment: .leading)
      Capsule()
        .fill(lit ? Theme.accent : Theme.borderStrong)
        .frame(width: 3, height: 32)
    }
    .frame(width: Self.width)
    .frame(maxHeight: .infinity)
    .background(Theme.sidebar)
    .overlay {
      PanelDragArea(panelWidth: panelWidth, lit: $lit, drag: drag, end: end, reset: reset)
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

private struct PanelDragArea: NSViewRepresentable {
  let panelWidth: CGFloat
  @Binding var lit: Bool
  let drag: (CGFloat) -> Void
  let end: () -> Void
  let reset: () -> Void

  func makeNSView(context: Context) -> DragView { DragView() }
  func updateNSView(_ view: DragView, context: Context) { view.area = self }

  final class DragView: NSView {
    var area: PanelDragArea?
    /// Where the drag began, in screen coordinates: the view itself moves as the panel does.
    private var origin: (x: CGFloat, width: CGFloat)?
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

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func cursorUpdate(with event: NSEvent) { NSCursor.resizeLeftRight.set() }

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
      origin = (screenX(event), area.panelWidth)
      dragged = false
      light(true)
    }

    override func mouseDragged(with event: NSEvent) {
      guard let origin else { return }
      NSCursor.resizeLeftRight.set()
      let dx = screenX(event) - origin.x
      // A click that wobbles isn't a resize.
      guard dragged || abs(dx) >= 1 else { return }
      dragged = true
      area?.drag(origin.width - dx)
    }

    override func mouseUp(with event: NSEvent) {
      origin = nil
      if dragged { area?.end() }
      dragged = false
      if !inside { light(false) }
    }

    private func screenX(_ event: NSEvent) -> CGFloat {
      window?.convertPoint(toScreen: event.locationInWindow).x ?? event.locationInWindow.x
    }

    private func light(_ on: Bool) {
      if area?.lit != on { area?.lit = on }
    }
  }
}
