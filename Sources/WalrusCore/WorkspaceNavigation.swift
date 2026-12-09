import CoreGraphics
import Foundation

extension WorkspaceNode {
  /// Each pane's frame in a unit square, from the split fractions alone. The real frames
  /// also honour minimum pane sizes, but which panes touch along which edge is the same.
  func unitFrames(in rect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> [(id: UUID, frame: CGRect)] {
    switch self {
    case .pane(let id): return [(id, rect)]
    case .split(_, let axis, let fraction, let first, let second):
      let f = CGFloat(min(1, max(0, fraction.isFinite ? fraction : 0.5)))
      let a: CGRect, b: CGRect
      if axis == .horizontal {
        let cut = rect.minX + rect.width * f
        a = CGRect(x: rect.minX, y: rect.minY, width: cut - rect.minX, height: rect.height)
        b = CGRect(x: cut, y: rect.minY, width: rect.maxX - cut, height: rect.height)
      } else {
        let cut = rect.minY + rect.height * f
        a = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: cut - rect.minY)
        b = CGRect(x: rect.minX, y: cut, width: rect.width, height: rect.maxY - cut)
      }
      return first.unitFrames(in: a) + second.unitFrames(in: b)
    }
  }
}

extension WorkspaceLayout {
  /// The pane beside `id` in the direction of `edge`, for moving focus with the keyboard.
  /// When several panes share that edge it is the one sharing the most of it (the first of
  /// them on a tie), so focus moves to what is visually next to the pane rather than to
  /// whatever the split tree happens to list first. Nil at the workspace's border, and
  /// while a pane is zoomed (its neighbours aren't on screen).
  public func neighbor(of id: UUID, toward edge: PaneEdge) -> UUID? {
    guard zoomed == nil, let root else { return nil }
    let frames = root.unitFrames()
    guard let source = frames.first(where: { $0.id == id })?.frame else { return nil }
    let epsilon: CGFloat = 1e-6
    var best: (id: UUID, shared: CGFloat)?
    for (other, frame) in frames where other != id {
      let touches: Bool
      switch edge {
      case .leading: touches = abs(frame.maxX - source.minX) < epsilon
      case .trailing: touches = abs(frame.minX - source.maxX) < epsilon
      case .top: touches = abs(frame.maxY - source.minY) < epsilon
      case .bottom: touches = abs(frame.minY - source.maxY) < epsilon
      }
      guard touches else { continue }
      let shared =
        edge.axis == .horizontal
        ? min(frame.maxY, source.maxY) - max(frame.minY, source.minY)
        : min(frame.maxX, source.maxX) - max(frame.minX, source.minX)
      guard shared > epsilon else { continue }
      if let current = best, shared <= current.shared + epsilon { continue }
      best = (other, shared)
    }
    return best?.id
  }
}
