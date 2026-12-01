import CoreGraphics
import Foundation

/// Frames are calculated from the split tree, but rendered as siblings keyed by
/// thread ID. Moving a pane therefore preserves its composer and terminal surface.
public struct WorkspaceGeometry {
  public struct Pane: Identifiable {
    public let id: UUID
    public let frame: CGRect
  }

  public struct Divider: Identifiable {
    public let id: UUID
    public let axis: SplitAxis
    public let frame: CGRect
    let available: CGFloat
    let first: CGFloat
    let range: ClosedRange<CGFloat>

    public func fraction(after translation: CGSize) -> Double {
      let delta = axis == .horizontal ? translation.width : translation.height
      return min(range.upperBound, max(range.lowerBound, first + delta)) / available
    }
  }

  public private(set) var panes: [Pane] = []
  public private(set) var dividers: [Divider] = []
  public let size: CGSize
  /// Gap between panes; the divider's hit area extends a few points past it.
  public static let dividerWidth: CGFloat = 5
  /// Smallest usable pane: a compact header, a few transcript lines and the composer.
  /// Sized so four columns or four rows fit a typical 1440pt-wide window.
  public static let minimumPane = CGSize(width: 300, height: 200)
  /// With the terminal drawer open the pane also needs room for a short terminal.
  public static let minimumTerminalPane = CGSize(width: 300, height: 380)

  public init(root: WorkspaceNode, viewport: CGSize, minimum: (UUID) -> CGSize) {
    var minima: [UUID: CGSize] = [:]
    func measure(_ node: WorkspaceNode) -> CGSize {
      switch node {
      case .pane(let id): return minimum(id)
      case .split(let id, let axis, _, let first, let second):
        let a = measure(first), b = measure(second)
        let size = axis == .horizontal
          ? CGSize(width: a.width + Self.dividerWidth + b.width, height: max(a.height, b.height))
          : CGSize(width: max(a.width, b.width), height: a.height + Self.dividerWidth + b.height)
        minima[id] = size
        return size
      }
    }
    func minimumSize(_ node: WorkspaceNode) -> CGSize {
      switch node {
      case .pane(let id): return minimum(id)
      case .split(let id, _, _, _, _): return minima[id] ?? .zero
      }
    }
    let required = measure(root)
    size = CGSize(width: max(viewport.width, required.width), height: max(viewport.height, required.height))

    func arrange(_ node: WorkspaceNode, in frame: CGRect) {
      switch node {
      case .pane(let id): panes.append(Pane(id: id, frame: frame))
      case .split(let id, let axis, let fraction, let first, let second):
        let horizontal = axis == .horizontal
        let length = (horizontal ? frame.width : frame.height) - Self.dividerWidth
        let a = minimumSize(first), b = minimumSize(second)
        let lower = horizontal ? a.width : a.height
        let upper = max(lower, length - (horizontal ? b.width : b.height))
        let firstLength = min(upper, max(lower, (length * fraction).rounded()))
        let edge: CGRectEdge = horizontal ? .minXEdge : .minYEdge
        let (firstFrame, remainder) = frame.divided(atDistance: firstLength, from: edge)
        let (divider, secondFrame) = remainder.divided(atDistance: Self.dividerWidth, from: edge)
        dividers.append(Divider(id: id, axis: axis, frame: divider, available: length,
                                first: firstLength, range: lower...upper))
        arrange(first, in: firstFrame)
        arrange(second, in: secondFrame)
      }
    }
    arrange(root, in: CGRect(origin: .zero, size: size))
  }
}
