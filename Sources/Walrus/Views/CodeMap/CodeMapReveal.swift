import AppKit
import SwiftUI

/// Scrolls the map just far enough to show the box the keyboard went to. Lies under the drawn
/// map, at its size and zoom: boxes are put in place with `.offset`, so SwiftUI's own `scrollTo`
/// would look for them where they aren't.
struct CodeMapReveal: NSViewRepresentable {
  /// A new number is a new wish. The same one again does nothing, however far the user has scrolled since.
  let request: Int?
  /// The box, in this view.
  let box: CGRect

  func makeNSView(context: Context) -> RevealView { RevealView() }

  func updateNSView(_ view: RevealView, context: Context) {
    guard let request, request != view.done else { return }
    view.wanted = (request, box)
    view.revealSoon()
  }

  final class RevealView: NSView {
    fileprivate var wanted: (request: Int, box: CGRect)?
    fileprivate var done: Int?
    /// Between the box and the edge it came in by.
    private static let margin: CGFloat = 24

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// A level that was just opened is laid out first.
    override func layout() {
      super.layout()
      if wanted != nil { revealSoon() }
    }

    fileprivate func revealSoon() { DispatchQueue.main.async { [weak self] in self?.reveal() } }

    private func reveal() {
      guard let (request, box) = wanted, window != nil, let scroll = enclosingScrollView, let content = scroll.documentView,
        bounds.contains(CGPoint(x: box.midX, y: box.midY)), scroll.contentView.bounds.width > 0
      else { return }
      wanted = nil
      done = request
      let clip = scroll.contentView, target = convert(box, to: content)
      let x = Self.origin(clip.bounds.minX, clip.bounds.width, target.minX, target.maxX)
      let y = Self.origin(clip.bounds.minY, clip.bounds.height, target.minY, target.maxY)
      guard x != clip.bounds.minX || y != clip.bounds.minY else { return }
      // Constrained, so the margin never goes past the end of the map.
      let to = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: x, y: y), size: clip.bounds.size)).origin
      clip.scroll(to: to)
      scroll.reflectScrolledClipView(clip)
    }

    /// Where one axis starts to have `low...high` in sight: where it is, if it already does.
    private static func origin(_ start: CGFloat, _ length: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
      if low < start || high - low > length { return low - margin }
      return high > start + length ? high + margin - length : start
    }
  }
}
