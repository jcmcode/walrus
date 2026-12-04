import Foundation

/// Every size shares a top-center anchor, so a transition can move both wings and the
/// lower edge while keeping the display's camera housing clear.
package struct IslandLayout: Equatable {
  package var frame = CGRect.zero
  package var cutout: CGFloat = 0
  package var headerHeight: CGFloat = 30
  /// Content keeps its natural width while the shell grows or retracts around it.
  package var expandedWidth: CGFloat = 0
  package var peekWidth: CGFloat = 0
  package static let peekHeight: CGFloat = 32
  package static let rowHeight: CGFloat = 48
  package static let footerHeight: CGFloat = 41
  package static let composerHeight: CGFloat = 108

  package init() {}

  /// The header uses the current spring width to keep both wings outside the camera.
  package func notchWingWidth(at width: CGFloat) -> CGFloat {
    cutout > 0 ? max(0, (width - cutout) / 2) : 0
  }

  package init(screenFrame: CGRect, visibleFrame: CGRect, safeTop: CGFloat, left: CGRect?, right: CGRect?,
    activity: IslandActivity, expanded: Bool, composing: Bool, hovered: Bool = false)
  {
    let usable = screenFrame.intersection(visibleFrame)
    let visible = usable.isEmpty ? screenFrame : usable
    let center: CGFloat
    let top: CGFloat
    let horizontalBounds: CGRect
    if safeTop > 0, let left, let right, !left.isEmpty, !right.isEmpty,
      left.maxX >= screenFrame.minX, right.minX <= screenFrame.maxX, right.minX > left.maxX
    {
      cutout = right.minX - left.maxX
      center = left.maxX + cutout / 2
      top = screenFrame.maxY
      horizontalBounds = screenFrame
      headerHeight = safeTop
    } else {
      center = visible.midX
      top = max(visible.minY, visible.maxY - 6)
      horizontalBounds = visible
    }

    // An off-center cutout can run out of room on one side first. Preserve the
    // camera alignment even when the full requested width won't fit.
    let available = 2 * min(center - horizontalBounds.minX, horizontalBounds.maxX - center)
    expandedWidth = min(available, max(410, cutout + 224))
    peekWidth = min(available, cutout > 0 ? cutout + 128 : 226)
    let targetWidth: CGFloat
    let bodyHeight: CGFloat
    let peek = activity.peek != nil
    if expanded {
      targetWidth = expandedWidth
      let count = max(1, min(4, activity.rows.count))
      bodyHeight = composing ? Self.composerHeight : Self.rowHeight * CGFloat(count) + Self.footerHeight
    } else {
      if peek {
        targetWidth = peekWidth
      } else if cutout > 0 {
        targetWidth = cutout + 72
      } else if activity.needsInput > 0 || activity.running > 0 {
        // Fit the widest built-in UI font without resizing the panel on theme changes.
        let waiting = activity.needsInput > 0
        let digits = String(waiting ? activity.needsInput : activity.running).count
        targetWidth = (waiting ? 170 : 148) + CGFloat(digits - 1) * 8
      } else {
        targetWidth = 110
      }
      bodyHeight = peek ? Self.peekHeight : 0
    }
    let hover = hovered && !expanded
    if hover { headerHeight += 3 }
    let width = min(available, targetWidth + (hover ? 12 : 0))
    let height = min(top - visible.minY, headerHeight + bodyHeight)
    frame = CGRect(x: center - width / 2, y: top - height, width: width, height: height)
  }
}
