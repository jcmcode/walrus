import CoreGraphics
import Foundation
import WalrusCore

func paneDropZoneTests(_ t: T) throws {
  let size = CGSize(width: 800, height: 600)
  func zone(_ x: CGFloat, _ y: CGFloat, header: CGFloat = 0, outer: Set<PaneEdge> = []) -> PaneDropZone? {
    PaneDropZone.zone(at: CGPoint(x: x, y: y), in: size, header: header, outer: outer)
  }

  // Bands are narrow: capped at 80pt, and at 20% of a small side.
  t.eq(PaneDropZone.band(for: 800), 80)
  t.eq(PaneDropZone.band(for: 200), 40)
  t.eq(PaneDropZone.band(for: -5), 0)

  // The old 25% rule split at x = 150 on an 800pt pane; now that's the middle.
  t.eq(zone(150, 300), .center)
  t.eq(zone(400, 300), .center)
  t.eq(zone(40, 300), .edge(.leading))
  t.eq(zone(770, 300), .edge(.trailing))
  t.eq(zone(400, 20), .edge(.top))
  t.eq(zone(400, 590), .edge(.bottom))
  // A corner goes to the side it is relatively closer to.
  t.eq(zone(10, 70), .edge(.leading))
  t.eq(zone(70, 10), .edge(.top))

  // The header strip opens/swaps rather than splitting above; the top band starts below it.
  t.eq(zone(400, 10, header: 29), .center)
  t.eq(zone(400, 40, header: 29), .edge(.top))
  t.eq(zone(400, 29 + 120, header: 29), .center)
  // Left/right bands still apply below the header, and the header wins inside it.
  t.eq(zone(10, 10, header: 29), .center)
  t.eq(zone(10, 200, header: 29), .edge(.leading))

  // Overshooting the sidebar into the leftmost pane by a few points is refused, not a split.
  t.eq(zone(5, 300, outer: [.leading]), nil)
  t.eq(zone(30, 300, outer: [.leading]), .edge(.leading))
  // Inner sides (shared with another pane) have no guard.
  t.eq(zone(5, 300, outer: [.trailing]), .edge(.leading))
  t.eq(zone(795, 300, outer: [.trailing, .top]), nil)
  t.eq(zone(400, 5, header: 29, outer: [.top]), nil)

  // Degenerate sizes refuse rather than divide by zero.
  t.eq(PaneDropZone.zone(at: .zero, in: .zero), nil)

  // Highlights show the half the new pane will take.
  t.eq(PaneDropZone.edge(.leading).highlight(in: size), CGRect(x: 0, y: 0, width: 400, height: 600))
  t.eq(PaneDropZone.edge(.bottom).highlight(in: size), CGRect(x: 0, y: 300, width: 800, height: 300))
  t.eq(PaneDropZone.center.highlight(in: size), CGRect(origin: .zero, size: size))

  // Labels say what will happen.
  t.eq(PaneDropZone.center.title(moving: false), "Open Here")
  t.eq(PaneDropZone.center.title(moving: true), "Swap Panes")
  t.eq(PaneDropZone.edge(.trailing).title(moving: false), "Split Right")
  t.eq(PaneDropZone.edge(.bottom).title(moving: true), "Move Below")
  // A sidebar drop onto a chat's group names everything it replaces.
  t.eq(PaneDropZone.replaceTitle(chat: "Fix login"), "Replace ‘Fix login’")
  t.eq(PaneDropZone.replaceTitle(chat: "Fix login", terminals: 1), "Replace ‘Fix login’ and its terminal")
  t.eq(PaneDropZone.replaceTitle(chat: "Fix login", terminals: 2), "Replace ‘Fix login’ and its terminals")
  t.eq(PaneDropZone.replaceTitle(chat: "Fix login", others: 1), "Replace ‘Fix login’ and its pane")
  t.eq(PaneDropZone.replaceTitle(chat: "Fix login", terminals: 1, others: 1), "Replace ‘Fix login’ and its panes")
  t.eq(PaneDropZone.replaceTitle(chat: String(repeating: "a", count: 60)).count, "Replace ‘’".count + 40)
}
