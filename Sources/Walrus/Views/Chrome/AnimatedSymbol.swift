import AppKit
import SwiftUI

/// Repeating SF Symbol backed by `NSImageView` so the animation runs off the main thread.
/// Never use SwiftUI's `.symbolEffect(..., options: .repeating)`: it redraws every display
/// frame on the main thread and stalls on the render server (30-100% CPU even in background).
/// Measured by `WALRUS_SNAPSHOT_ONLY=IslandSoak`.
struct AnimatedSymbol: NSViewRepresentable {
  enum Effect { case variableColor, pulse }

  let name: String
  let size: CGFloat
  let weight: NSFont.Weight
  let color: Color
  let effect: Effect?
  var animatesReplacement = false

  func makeNSView(context: Context) -> SymbolView { SymbolView() }

  func updateNSView(_ view: SymbolView, context: Context) {
    view.contentTintColor = NSColor(color)
    // Stop the old effect before replacing the image; `removeAllSymbolEffects` would cut the
    // replace transition short.
    let changed = view.effect != effect
    if changed { view.effect = nil }
    view.show(name, size: size, weight: weight, animated: animatesReplacement)
    if changed { view.effect = effect }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: SymbolView, context: Context) -> CGSize? {
    nsView.image?.size
  }

  final class SymbolView: NSImageView {
    private var shown: (name: String, size: CGFloat, weight: NSFont.Weight)?
    var effect: Effect? {
      didSet {
        guard effect != oldValue else { return }
        if oldValue != nil { removeAllSymbolEffects(options: .default, animated: false) }
        start()
      }
    }

    init() {
      super.init(frame: .zero)
      imageScaling = .scaleNone
      setAccessibilityElement(false)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Purely a picture: clicks belong to the button around it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ name: String, size: CGFloat, weight: NSFont.Weight, animated: Bool) {
      if let shown, shown == (name, size, weight) { return }
      let replaces = animated && window != nil && shown != nil && shown?.name != name
      shown = (name, size, weight)
      guard let next = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: weight)) else { return image = nil }
      if replaces { setSymbolImage(next, contentTransition: .replace) } else { image = next }
    }

    /// Layers drop their animations on leaving a window, so each arrival starts the effect.
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      removeAllSymbolEffects(options: .default, animated: false)
      start()
    }

    private func start() {
      guard window != nil else { return }
      switch effect {
      case .variableColor: addSymbolEffect(.variableColor.iterative, options: .repeating)
      case .pulse: addSymbolEffect(.pulse, options: .repeating)
      case nil: break
      }
    }
  }
}
