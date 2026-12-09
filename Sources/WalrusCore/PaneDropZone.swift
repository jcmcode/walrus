import CoreGraphics
import Foundation

/// Where a pane or sidebar row dragged over a workspace pane would land.
///
/// Splitting is deliberate: edges are a narrow band (`band(for:)`, at most `maxBand` points),
/// so a sidebar drag that overshoots the sidebar a little, or a pane header dragged sideways
/// along the header row, doesn't split the workspace by accident. The pane's own header strip
/// means "here" rather than "split above", and the few points along the workspace's outer
/// boundary (next to the sidebar, top bar and window edges) accept nothing at all, so an
/// overshoot is refused instead of splitting.
public enum PaneDropZone: Equatable, Sendable {
  /// Open the dragged thread in this pane, or swap with it if it's already shown.
  case center
  /// Split this pane and put the dragged thread on `edge`.
  case edge(PaneEdge)

  /// Upper bound of an edge band, in points.
  public static let maxBand: CGFloat = 80
  /// An edge band never takes more than this share of the pane's width or height.
  public static let bandFraction: CGFloat = 0.2
  /// Points along the workspace's outer boundary that refuse a drop.
  public static let outerGuard: CGFloat = 14

  /// The split band for a pane side of `length` points.
  public static func band(for length: CGFloat) -> CGFloat {
    min(maxBand, max(0, length) * bandFraction)
  }

  /// The zone under `point` (in the pane's own coordinates), or nil where a drop is refused.
  /// - Parameters:
  ///   - header: height of the pane's title strip; a drop on it opens/swaps, never splits.
  ///   - outer: sides of this pane that lie on the workspace's outer boundary.
  public static func zone(
    at point: CGPoint, in size: CGSize, header: CGFloat = 0, outer: Set<PaneEdge> = []
  ) -> PaneDropZone? {
    guard size.width > 0, size.height > 0 else { return nil }
    let distances: [(PaneEdge, CGFloat, CGFloat)] = [
      (.leading, point.x, size.width), (.trailing, size.width - point.x, size.width),
      (.top, point.y, size.height), (.bottom, size.height - point.y, size.height),
    ]
    if distances.contains(where: { outer.contains($0.0) && $0.1 < outerGuard }) { return nil }
    if header > 0, point.y < header { return .center }
    let candidates = distances.compactMap { edge, distance, length -> (PaneEdge, CGFloat)? in
      // The top band starts below the header so it keeps its full depth.
      let start = edge == .top ? max(0, header) : 0
      let band = band(for: length - start)
      let d = distance - start
      return d < band && band > 0 ? (edge, d / band) : nil
    }
    if let nearest = candidates.min(by: { $0.1 < $1.1 }) { return .edge(nearest.0) }
    return .center
  }

  /// The part of the pane the drop would occupy: all of it, or the half it splits off.
  public func highlight(in size: CGSize) -> CGRect {
    let rect = CGRect(origin: .zero, size: size)
    switch self {
    case .center: return rect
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
    case .edge(.leading): return "rectangle.lefthalf.inset.filled"
    case .edge(.trailing): return "rectangle.righthalf.inset.filled"
    case .edge(.top): return "rectangle.tophalf.inset.filled"
    case .edge(.bottom): return "rectangle.bottomhalf.inset.filled"
    }
  }
}
