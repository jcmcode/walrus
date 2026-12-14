import AppKit
import SwiftUI

/// The Walrus vector mark from `Resources/walrus.svg` (transparent glyph without the app-icon
/// squircle), rendered as a template `NSImage` for the macOS menu bar.
enum WalrusLogo {
  private static let leftEar = SVGPath.parse(
    "M 382 344 C 330 324, 330 264, 376 260 C 398 258, 410 274, 412 290"
  ).cgPath
  private static let rightEar = SVGPath.parse(
    "M 642 344 C 694 324, 694 264, 648 260 C 626 258, 614 274, 612 290"
  ).cgPath
  private static let head = SVGPath.parse(
    "M 512 232 C 594 232, 634 282, 652 362 L 694 568 C 642 598, 582 612, 512 612 C 442 612, 382 598, 330 568 L 372 362 C 390 282, 430 232, 512 232 Z"
  ).cgPath
  private static let leftTusk = SVGPath.parse(
    "M 418 556 C 418 656, 436 756, 468 824 C 475 838, 487 835, 485 818 C 476 744, 472 652, 474 558"
  ).cgPath
  private static let rightTusk = SVGPath.parse(
    "M 606 556 C 606 656, 588 756, 556 824 C 549 838, 537 835, 539 818 C 548 744, 552 652, 550 558"
  ).cgPath
  private static let muzzle = SVGPath.parse(
    "M 512 456 C 444 456, 404 492, 404 540 C 404 582, 440 598, 476 584 C 492 578, 503 566, 512 558 C 521 566, 532 578, 548 584 C 584 598, 620 582, 620 540 C 620 492, 580 456, 512 456 Z"
  ).cgPath

  /// How the glyph is drawn: the app icon's line art, or a filled silhouette with the eyes and
  /// muzzle cut out.
  enum GlyphStyle: Sendable { case outline, solid }

  /// Cached 16×18pt template icons for `MenuBarExtra` so AppKit renders them crisply at any
  /// display scale and adapts automatically to light and dark menu bars.
  private static let outlineMenuBarIcon = templateImage(size: NSSize(width: 16, height: 18), style: .outline)
  private static let solidMenuBarIcon = templateImage(size: NSSize(width: 16, height: 18), style: .solid)

  static func menuBarIcon(_ style: GlyphStyle) -> NSImage {
    style == .solid ? solidMenuBarIcon : outlineMenuBarIcon
  }

  /// Render the Walrus glyph as a crisp vector-backed template `NSImage`.
  static func templateImage(size: NSSize, style: GlyphStyle = .outline) -> NSImage {
    let image = NSImage(size: size, flipped: true) { rect in
      guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

      // Optical weight tuning: the 1024px app icon uses a 24px stroke, which becomes hairline
      // at 18pt. Boost slightly at menu bar sizes so the silhouette matches macOS status icons.
      let smallFactor = min(1, max(0, (32 - rect.height) / 14))
      let strokeWidth: CGFloat = 24 + 13 * smallFactor
      // The solid glyph's eyes are holes, which read smaller than dots of the same size.
      let eyeRadius: CGFloat = 17 + (style == .solid ? 10 : 5) * smallFactor

      // Glyph bounds in SVG space: x ∈ [330, 694] (center 512), y ∈ [232, 838] (center 535).
      let glyphWidth: CGFloat = 364 + strokeWidth
      let glyphHeight: CGFloat = 606 + strokeWidth
      let insetY: CGFloat = rect.height * 0.04
      let insetX: CGFloat = rect.width * 0.04
      let scale = min(
        (rect.width - insetX * 2) / glyphWidth,
        (rect.height - insetY * 2) / glyphHeight
      )

      ctx.saveGState()
      ctx.translateBy(x: rect.midX, y: rect.midY)
      ctx.scaleBy(x: scale, y: scale)
      ctx.translateBy(x: -512, y: -535)
      drawGlyph(
        in: ctx, style: style, ink: CGColor(gray: 0, alpha: 1), strokeWidth: strokeWidth,
        eyeRadius: eyeRadius)
      ctx.restoreGState()
      return true
    }
    image.isTemplate = true
    return image
  }

  /// Draw the glyph in `Resources/walrus.svg`'s 1024-unit space (the caller sets the transform)
  /// inside its own transparency layer. Overlapping parts are separated with `.clear` fills
  /// (head over ears, tusks over neck, muzzle over tusks), so whatever is behind the layer, a
  /// menu bar or an icon's background, shows through the glyph's interior and cut-outs.
  static func drawGlyph(
    in ctx: CGContext, style: GlyphStyle, ink: CGColor, strokeWidth: CGFloat = 24,
    eyeRadius: CGFloat = 17
  ) {
    ctx.saveGState()
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setStrokeColor(ink)
    ctx.setFillColor(ink)
    ctx.setLineWidth(strokeWidth)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    func stroke(_ path: CGPath) {
      ctx.setBlendMode(.normal)
      ctx.addPath(path)
      ctx.strokePath()
    }
    func occludeAndStroke(_ path: CGPath) {
      ctx.setBlendMode(.clear)
      ctx.addPath(path)
      ctx.fillPath()
      stroke(path)
    }
    func fillAndStroke(_ path: CGPath) {
      ctx.setBlendMode(.normal)
      ctx.addPath(path)
      ctx.fillPath()
      stroke(path)
    }
    func eyes(_ mode: CGBlendMode) {
      ctx.setBlendMode(mode)
      for x: CGFloat in [444, 580] {
        ctx.fillEllipse(in: CGRect(x: x - eyeRadius, y: 382 - eyeRadius, width: eyeRadius * 2, height: eyeRadius * 2))
      }
    }

    // Ears behind the head.
    stroke(leftEar)
    stroke(rightEar)
    switch style {
    case .outline:
      occludeAndStroke(head)
      eyes(.normal)
      occludeAndStroke(leftTusk)
      occludeAndStroke(rightTusk)
      occludeAndStroke(muzzle)
    case .solid:
      fillAndStroke(head)
      fillAndStroke(leftTusk)
      fillAndStroke(rightTusk)
      // The muzzle is a line cut through the silhouette; the eyes are holes.
      ctx.setBlendMode(.clear)
      ctx.addPath(muzzle)
      ctx.strokePath()
      eyes(.clear)
    }

    ctx.endTransparencyLayer()
    ctx.restoreGState()
  }
}
