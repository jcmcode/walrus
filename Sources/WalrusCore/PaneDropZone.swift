import CoreGraphics
import Foundation

/// Where a pane or sidebar row dragged over a workspace pane would land.
///
/// The pane is split like a picture frame: the outer `edgeFraction` of each side splits toward
/// that side, and the middle opens or swaps. In a corner, where two bands overlap, the pane's
/// longer dimension is split (the bottom-right corner of a tall column gives its bottom half,
/// a square quarter of a side-by-side workspace); a roughly square pane goes to the side the
/// pointer is proportionally closer to. The bands scale with the pane, so
/// "drag to the right half" splits right whatever the pane's size, and the very edge of the
/// workspace splits too (people push the pointer all the way to the side they want). Dropping
/// on a pane's own header strip means "here" rather than "split above".
public enum PaneDropZone: Equatable, Sendable {
  /// Open the dragged thread in this pane, or swap with it if it's already shown.
  case center
  /// Split this pane and put the dragged thread on `edge`.
  case edge(PaneEdge)
  /// Put the dragged thread along a whole side of the workspace (a full-height column, a
  /// full-width row), for a drop in the outermost strip of a pane on that side.
  case outer(PaneEdge)

  /// Share of a pane's width or height, from each side, that splits toward that side.
  public static let edgeFraction: CGFloat = 0.3
  /// How much longer one dimension must be for a corner to always split it (see `zone`).
  public static let cornerBias: CGFloat = 1.15

  /// The zone under `point` (in the pane's own coordinates), or nil for a pane with no area.
  /// - Parameter header: height of the pane's title strip; a drop on it opens/swaps, never splits.
  public static func zone(at point: CGPoint, in size: CGSize, header: CGFloat = 0) -> PaneDropZone? {
    guard size.width > 0, size.height > 0 else { return nil }
    if header > 0, point.y < header { return .center }
    // Below a header the top side starts at the header, so the top band keeps its full depth.
    let top = min(max(0, header), max(0, size.height - 1))
    let height = size.height - top
    let x = min(max(point.x, 0), size.width), y = min(max(point.y, top), size.height)
    let sides: [(PaneEdge, CGFloat)] = [(.leading, x / size.width), (.trailing, (size.width - x) / size.width)]
    let ends: [(PaneEdge, CGFloat)] = [(.top, (y - top) / height), (.bottom, (size.height - y) / height)]
    let side = sides.min(by: { $0.1 < $1.1 })!, end = ends.min(by: { $0.1 < $1.1 })!
    switch (side.1 < edgeFraction, end.1 < edgeFraction) {
    case (false, false): return .center
    case (true, false): return .edge(side.0)
    case (false, true): return .edge(end.0)
    case (true, true):
      // A corner, inside both bands. Split the pane's longer dimension, so the corner of a
      // tall column gives a square quarter rather than a sliver of a third column (and a wide
      // pane's corner a column). A roughly square pane goes to the proportionally closer side.
      if height > size.width * cornerBias { return .edge(end.0) }
      if size.width > height * cornerBias { return .edge(side.0) }
      return .edge(side.1 <= end.1 ? side.0 : end.0)
    }
  }

  /// A drop along a whole side of the workspace rather than into one pane.
  public var isOuter: Bool {
    if case .outer = self { return true }
    return false
  }

  /// How close to the workspace's own side a drop docks along that whole side: the outer part
  /// of a pane's side band, deep enough to hit on purpose, thin enough to leave the pane split.
  public static let outerBand: CGFloat = 28

  /// The zone under `point` in a pane at `frame` of a workspace of `workspace` size holding
  /// `panes` panes. Like `zone(at:in:header:)`, except that the outermost `outerBand` of a side
  /// that lies on the workspace's own side docks along all of it (`outer`). With one pane the
  /// two would be the same split, so there's no outer zone. The header strip still opens here.
  public static func zone(
    at point: CGPoint, in size: CGSize, header: CGFloat = 0, frame: CGRect, workspace: CGSize, panes: Int
  ) -> PaneDropZone? {
    guard let inner = zone(at: point, in: size, header: header) else { return nil }
    guard panes > 1, case .edge = inner else { return inner }
    let slack: CGFloat = 1
    // Distance to each of the pane's sides that is also the workspace's (the top one measured
    // from below the header, which opens here).
    var sides: [(PaneEdge, CGFloat)] = []
    if frame.minX <= slack { sides.append((.leading, point.x)) }
    if frame.maxX >= workspace.width - slack { sides.append((.trailing, size.width - point.x)) }
    if frame.minY <= slack { sides.append((.top, point.y - max(0, header))) }
    if frame.maxY >= workspace.height - slack { sides.append((.bottom, size.height - point.y)) }
    // In a small pane the band is at most half its side band, so the pane can still be split.
    let band = { (edge: PaneEdge) in
      // The top side band starts below the header, like `zone(at:in:header:)`'s.
      let side = edge.axis == .horizontal ? size.width : size.height - (edge == .top ? max(0, header) : 0)
      return min(outerBand, side * edgeFraction / 2)
    }
    // A point a little outside the pane (a drag reported on its border) counts as on the side.
    guard let nearest = sides.map({ ($0.0, max(0, $0.1)) }).filter({ $0.1 < band($0.0) }).min(by: { $0.1 < $1.1 })
    else { return inner }
    return .outer(nearest.0)
  }

  /// The part of the pane the drop would occupy: all of it, or the half it splits off.
  /// For `outer`, `size` is the workspace's and `share` the part the docked pane takes.
  public func highlight(in size: CGSize, share: CGFloat = 0.5) -> CGRect {
    let rect = CGRect(origin: .zero, size: size)
    switch self {
    case .center: return rect
    case .outer(.leading): return rect.divided(atDistance: size.width * share, from: .minXEdge).slice
    case .outer(.trailing): return rect.divided(atDistance: size.width * share, from: .maxXEdge).slice
    case .outer(.top): return rect.divided(atDistance: size.height * share, from: .minYEdge).slice
    case .outer(.bottom): return rect.divided(atDistance: size.height * share, from: .maxYEdge).slice
    case .edge(.leading): return rect.divided(atDistance: size.width / 2, from: .minXEdge).slice
    case .edge(.trailing): return rect.divided(atDistance: size.width / 2, from: .maxXEdge).slice
    case .edge(.top): return rect.divided(atDistance: size.height / 2, from: .minYEdge).slice
    case .edge(.bottom): return rect.divided(atDistance: size.height / 2, from: .maxYEdge).slice
    }
  }

  /// The label shown in the drop preview, so the outcome is clear before release.
  /// `moving` is true when the dragged thread is already a pane in this workspace.
  public func title(moving: Bool) -> String {
    switch self {
    case .center: return moving ? "Swap Panes" : "Open Here"
    case .edge(let edge):
      let side: String
      switch edge {
      case .leading: side = "Left"
      case .trailing: side = "Right"
      case .top: side = "Above"
      case .bottom: side = "Below"
      }
      return (moving ? "Move " : "Split ") + side
    case .outer(.leading): return "Full Height, Left"
    case .outer(.trailing): return "Full Height, Right"
    case .outer(.top): return "Full Width, Top"
    case .outer(.bottom): return "Full Width, Bottom"
    }
  }

  /// The label for a center drop from the sidebar onto a chat or one of its companions: the
  /// incoming thread takes the whole group's place (like opening it from the sidebar), so the
  /// preview names what goes away. `terminals` and `others` count the chat's visible companions.
  public static func replaceTitle(chat: String, terminals: Int = 0, others: Int = 0) -> String {
    let name = chat.count > 40 ? String(chat.prefix(39)) + "…" : chat
    let title = "Replace ‘\(name)’"
    switch (terminals, others) {
    case (0, 0): return title
    case (1, 0): return title + " and its terminal"
    case (_, 0): return title + " and its terminals"
    default: return title + (terminals + others == 1 ? " and its pane" : " and its panes")
    }
  }

  /// SF Symbol for the preview label.
  public func symbol(moving: Bool) -> String {
    switch self {
    case .center: return moving ? "arrow.left.arrow.right" : "rectangle.inset.filled"
    case .outer(.leading): return "rectangle.leadingthird.inset.filled"
    case .outer(.trailing): return "rectangle.trailingthird.inset.filled"
    case .outer(.top): return "rectangle.topthird.inset.filled"
    case .outer(.bottom): return "rectangle.bottomthird.inset.filled"
    case .edge(.leading): return "rectangle.lefthalf.inset.filled"
    case .edge(.trailing): return "rectangle.righthalf.inset.filled"
    case .edge(.top): return "rectangle.tophalf.inset.filled"
    case .edge(.bottom): return "rectangle.bottomhalf.inset.filled"
    }
  }
}
