import AppKit
import SwiftUI

/// An SF Symbol whose effect repeats for as long as something runs.
///
/// Use this, never SwiftUI's `.symbolEffect(…, options: .repeating)`. SwiftUI redraws its own
/// effect on the main thread every display frame and waits for the render server each time,
/// which kept the main thread 30% to 100% busy whenever two agents ran, with Walrus in the
/// background too. `NSImageView` plays the same system effect without the main thread.
/// `WALRUS_SNAPSHOT_ONLY=IslandSoak` measures it.
struct AnimatedSymbol: NSViewRepresentable {
  enum Effect { case variableColor, pulse }

  let name: String
  let size: CGFloat
  let weight: NSFont.Weight
  let color: Color
  /// The effect to repeat, or nil to hold still.
  let effect: Effect?
  /// Swap a changed symbol with the system's replace transition rather than at once.
  var animatesReplacement = false

  func makeNSView(context: Context) -> SymbolView { SymbolView() }

  func updateNSView(_ view: SymbolView, context: Context) {
    view.contentTintColor = NSColor(color)
    // The old effect stops before the symbol changes: stopping removes every effect on the
    // view, which would cut the replace transition short.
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
