import Foundation

/// Display geometry snapshot used to pick a host screen and anchor the island deterministically.
package struct IslandScreen: Equatable, Sendable {
  package let id: UInt32
  package let frame: CGRect
  package let visibleFrame: CGRect
  package let safeTop: CGFloat
  package let left: CGRect?
  package let right: CGRect?
  package let isBuiltIn: Bool
  package let isPrimary: Bool
  package let hasPointer: Bool

  package init(
    id: UInt32,
    frame: CGRect,
    visibleFrame: CGRect,
    safeTop: CGFloat,
    left: CGRect?,
    right: CGRect?,
    isBuiltIn: Bool,
    isPrimary: Bool,
    hasPointer: Bool = false
  ) {
    self.id = id
    self.frame = frame
    self.visibleFrame = visibleFrame
    self.safeTop = safeTop
    self.left = left
    self.right = right
    self.isBuiltIn = isBuiltIn
    self.isPrimary = isPrimary
    self.hasPointer = hasPointer
  }

  package var hasValidNotch: Bool {
    IslandLayout.notch(screenFrame: frame, safeTop: safeTop, left: left, right: right) != nil
  }
}

/// Pure transition decision for `IslandPanel.present(...)` so ordinary resizes/hides
/// are never confused with external WindowServer frame drift.
package enum IslandPanelAction: Equatable {
  case noop
  case snapDrift
  case settleImmediately
  case animate

  package static func framesMatch(_ a: CGRect, _ b: CGRect) -> Bool {
    abs(a.origin.x - b.origin.x) < 0.5
      && abs(a.origin.y - b.origin.y) < 0.5
      && abs(a.size.width - b.size.width) < 0.5
      && abs(a.size.height - b.size.height) < 0.5
  }

  package static func decide(
    entering: Bool,
    isVisible: Bool,
    wasShowing: Bool,
    visible: Bool,
    previousDestination: CGRect,
    target: CGRect,
    actualFrame: CGRect,
    hasActiveLink: Bool,
    movedDisplay: Bool,
    animated: Bool,
    forceSnap: Bool
  ) -> IslandPanelAction {
    let sameTarget = !entering && wasShowing == visible && previousDestination == target && !movedDisplay
    if sameTarget {
      if !forceSnap && (animated || !hasActiveLink) {
        if isVisible && !hasActiveLink && !framesMatch(actualFrame, target) {
          return .snapDrift
        }
        return .noop
      }
      return .settleImmediately
    }
    if !animated || movedDisplay || forceSnap {
      return .settleImmediately
    }
    return .animate
  }
}

/// Every size shares a top-center anchor, so a transition can move both wings and the
/// lower edge while keeping the display's camera housing clear.
package struct IslandLayout: Equatable {
  package var frame = CGRect.zero
  package var cutout: CGFloat = 0
  package var headerHeight: CGFloat = 32
  /// Content keeps its natural width while the shell grows or retracts around it.
  package var expandedWidth: CGFloat = 0
  package var peekWidth: CGFloat = 0
  /// Viewport height allocated to the session list after reserving header and footer.
  package var bodyRowsHeight: CGFloat = 0
  /// True whenever the full session list exceeds `bodyRowsHeight`, including on short displays.
  package var rowsScrollable = false
  package static let bodyTopPadding: CGFloat = 6
  package static let peekHeight: CGFloat = 38
  package static let permissionPeekHeight: CGFloat = 46
  package static let rowHeight: CGFloat = 56
  package static let permissionRowHeight: CGFloat = 84
  package static let footerHeight: CGFloat = 42
  package static let composerHeight: CGFloat = 114

  package var hasNotch: Bool { cutout > 0 }

  package init() {}

  /// Choose which display hosts the island according to the user's display preference.
  package static func pickScreen(
    from screens: [IslandScreen],
    mode: IslandDisplayMode,
    previousID: UInt32? = nil
  ) -> IslandScreen? {
    guard !screens.isEmpty else { return nil }
    func autoChoice() -> IslandScreen? {
      screens.first(where: { $0.hasValidNotch && $0.isBuiltIn })
        ?? screens.first(where: \.hasValidNotch)
        ?? screens.first(where: \.isPrimary)
        ?? screens.first
    }
    switch mode {
    case .auto:
      return autoChoice()
    case .primary:
      return screens.first(where: \.isPrimary) ?? screens.first
    case .active:
      if let pointed = screens.first(where: \.hasPointer) { return pointed }
      if let previousID, let kept = screens.first(where: { $0.id == previousID }) { return kept }
      return autoChoice()
    }
  }

  /// Height for an individual row in the expanded session list.
  package static func height(for row: IslandActivity.Row) -> CGFloat {
    row.phase == .needsInput ? permissionRowHeight : rowHeight
  }

  /// Total height of all rows in the session list.
  package static func totalRowsHeight(for rows: [IslandActivity.Row]) -> CGFloat {
    guard !rows.isEmpty else { return rowHeight }
    return rows.reduce(0) { $0 + height(for: $1) }
  }

  /// Preferred viewport height of the scrollable rows area (capped at 4 visible rows).
  package static func rowsAreaHeight(for rows: [IslandActivity.Row]) -> CGFloat {
    guard !rows.isEmpty else { return rowHeight }
    return rows.prefix(4).reduce(0) { $0 + height(for: $1) }
  }

  /// The menu-bar areas beside the camera housing, when they describe a usable notch.
  fileprivate static func notch(screenFrame: CGRect, safeTop: CGFloat, left: CGRect?, right: CGRect?)
    -> (left: CGRect, right: CGRect)?
  {
    guard safeTop > 0, let left, let right, !left.isEmpty, !right.isEmpty,
      left.maxX >= screenFrame.minX, right.minX <= screenFrame.maxX, right.minX > left.maxX
    else { return nil }
    return (left, right)
  }

  /// The header uses the current spring width to keep both wings outside the camera.
  package func notchWingWidth(at width: CGFloat) -> CGFloat {
    cutout > 0 ? max(0, (width - cutout) / 2) : 0
  }

  package init(
    screenFrame: CGRect,
    visibleFrame: CGRect,
    safeTop: CGFloat,
    left: CGRect?,
    right: CGRect?,
    activity: IslandActivity,
    expanded: Bool,
    composing: Bool,
    hovered: Bool = false
  ) {
    let usable = screenFrame.intersection(visibleFrame)
    let visible = usable.isEmpty ? screenFrame : usable
    let center: CGFloat
    let top: CGFloat
    let horizontalBounds: CGRect
    if let notch = Self.notch(screenFrame: screenFrame, safeTop: safeTop, left: left, right: right) {
      cutout = notch.right.minX - notch.left.maxX
      center = notch.left.maxX + cutout / 2
      top = screenFrame.maxY
      horizontalBounds = screenFrame
      headerHeight = safeTop
    } else {
      center = visible.midX
      // Keep a consistent cushion below the menu bar (or top edge in full-screen spaces).
      top = max(visible.minY, visible.maxY - 6)
      horizontalBounds = visible
      headerHeight = 32
    }

    // An off-center cutout can run out of room on one side first. Preserve the
    // camera alignment even when the full requested width won't fit.
    let available = 2 * min(center - horizontalBounds.minX, horizontalBounds.maxX - center)
    // Notched shells flare inward at the top bezel by ~13pt per side; reserve that extra width
    // so inner cards and rows keep the same generous horizontal margin as the floating pill.
    let notchEarReserve: CGFloat = cutout > 0 ? 26 : 0
    expandedWidth = min(available, max(424 + notchEarReserve, cutout + 240 + notchEarReserve))
    let activePeek = activity.activePeek
    let isPermissionPeek: Bool
    if case .permission = activePeek { isPermissionPeek = true } else { isPermissionPeek = false }
    if isPermissionPeek {
      peekWidth = min(available, cutout > 0 ? max(396 + notchEarReserve, cutout + 216 + notchEarReserve) : 396)
    } else {
      peekWidth = min(available, cutout > 0 ? max(300 + notchEarReserve, cutout + 150 + notchEarReserve) : 276)
    }

    let hover = hovered && !expanded && activePeek == nil
    if hover { headerHeight += 3 }

    // Budget the rows viewport from the display's actual vertical room after reserving
    // the header and footer, so short screens keep controls reachable and scroll cleanly.
    let maxHeight = max(0, top - visible.minY)
    let preferredRows = Self.rowsAreaHeight(for: activity.rows)
    let totalRows = Self.totalRowsHeight(for: activity.rows)
    let availableForRows = max(0, maxHeight - headerHeight - Self.bodyTopPadding - Self.footerHeight)
    bodyRowsHeight = min(preferredRows, availableForRows)
    rowsScrollable = !activity.rows.isEmpty && totalRows > bodyRowsHeight + 0.5

    let targetWidth: CGFloat
    let bodyHeight: CGFloat
    if expanded {
      targetWidth = expandedWidth
      bodyHeight = composing
        ? Self.composerHeight
        : Self.bodyTopPadding + bodyRowsHeight + Self.footerHeight
    } else if activePeek != nil {
      targetWidth = peekWidth
      bodyHeight = isPermissionPeek ? Self.permissionPeekHeight : Self.peekHeight
    } else {
      if cutout > 0 {
        targetWidth = cutout + 84
      } else if activity.needsInput > 0 || activity.running > 0 {
        // Fit the widest built-in UI font without resizing the panel on theme changes.
        let waiting = activity.needsInput > 0
        let digits = String(waiting ? activity.needsInput : activity.running).count
        targetWidth = (waiting ? 178 : 156) + CGFloat(digits - 1) * 8
      } else {
        targetWidth = 114
      }
      bodyHeight = 0
    }

    let width = min(available, targetWidth + (hover ? 14 : 0))
    let height = min(maxHeight, headerHeight + bodyHeight)
    frame = CGRect(x: center - width / 2, y: top - height, width: width, height: height)
  }
}
