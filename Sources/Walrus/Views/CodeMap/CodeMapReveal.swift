import AppKit
import SwiftUI

/// Scrolls to the keyboard-selected box. Needed because boxes use `.offset`, which SwiftUI's `scrollTo` ignores.
struct CodeMapReveal: NSViewRepresentable {
  /// Monotonic token; a repeated value is ignored so manual scrolling isn't overridden.
  let request: Int?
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
    private static let margin: CGFloat = 24

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Retry pending reveal once a newly opened level finishes layout.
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

    private static func origin(_ start: CGFloat, _ length: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
      if low < start || high - low > length { return low - margin }
      return high > start + length ? high + margin - length : start
    }
  }
}
