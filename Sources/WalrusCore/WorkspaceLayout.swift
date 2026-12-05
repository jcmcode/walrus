import Foundation

public enum SplitAxis: String, Codable, Sendable {
  case horizontal, vertical
}

public enum PaneEdge: CaseIterable, Sendable {
  case leading, trailing, top, bottom

  var axis: SplitAxis { self == .leading || self == .trailing ? .horizontal : .vertical }
  var insertsFirst: Bool { self == .leading || self == .top }
}

public indirect enum WorkspaceNode: Equatable, Codable, Sendable {
  case pane(UUID)
  case split(id: UUID, axis: SplitAxis, fraction: Double, first: WorkspaceNode, second: WorkspaceNode)

  public var threadIDs: [UUID] {
    switch self {
    case .pane(let id): return [id]
    case .split(_, _, _, let first, let second): return first.threadIDs + second.threadIDs
    }
  }

  /// Collapses a divider automatically when only one child survives.
  fileprivate func mapPanes(_ transform: (UUID) -> WorkspaceNode?) -> WorkspaceNode? {
    switch self {
    case .pane(let id): return transform(id)
    case .split(let id, let axis, let fraction, let first, let second):
      let a = first.mapPanes(transform)
      let b = second.mapPanes(transform)
      guard let a, let b else { return a ?? b }
      return .split(id: id, axis: axis, fraction: fraction, first: a, second: b)
    }
  }

  /// The tree with one split's fraction changed (clamped like `WorkspaceLayout.resize`), for
  /// showing a divider drag live before it is committed to the layout.
  public func resizing(_ divider: UUID, fraction: Double) -> WorkspaceNode {
    guard fraction.isFinite else { return self }
    return resized(divider, to: min(1, max(0, fraction)))
  }

  fileprivate func resized(_ divider: UUID, to value: Double) -> WorkspaceNode {
    guard case .split(let id, let axis, let fraction, let first, let second) = self else { return self }
    if id == divider {
      return .split(id: id, axis: axis, fraction: value, first: first, second: second)
    }
    return .split(id: id, axis: axis, fraction: fraction,
                  first: first.resized(divider, to: value), second: second.resized(divider, to: value))
  }

  /// The pane that takes over visually when `id` closes: the nearest leaf of its
  /// sibling subtree (the side of the sibling that touched the closed pane).
  fileprivate func neighbor(of id: UUID) -> UUID? {
    guard case .split(_, _, _, let first, let second) = self else { return nil }
    if first == .pane(id) { return second.threadIDs.first }
    if second == .pane(id) { return first.threadIDs.last }
    return first.neighbor(of: id) ?? second.neighbor(of: id)
  }
}

/// Each visible thread has one pane. Navigation opens a thread in the active pane,
/// or focuses its existing pane when the thread is already visible.
public struct WorkspaceLayout: Equatable, Codable, Sendable {
  public private(set) var root: WorkspaceNode?
  public private(set) var active: UUID?
  /// A pane temporarily filling the whole workspace. Not persisted.
  public private(set) var zoomed: UUID?
  public var threadIDs: [UUID] { root?.threadIDs ?? [] }

  private enum CodingKeys: String, CodingKey { case root, active }

  public init() {}

  public mutating func open(_ id: UUID) {
    if !threadIDs.contains(id) {
      if let active {
        root = root?.mapPanes { .pane($0 == active ? id : $0) }
        if zoomed == active { zoomed = id }
      } else {
        root = .pane(id)
      }
    } else if zoomed != nil, zoomed != id {
      zoomed = nil  // show the pane the user asked for
    }
    active = id
  }

  /// Activate a visible pane without changing what it shows (pane click).
  public mutating func focus(_ id: UUID) {
    guard threadIDs.contains(id) else { return }
    active = id
  }

  /// Toggle filling the workspace with `id`. Zooming a single pane is a no-op.
  public mutating func toggleZoom(_ id: UUID) {
    if zoomed != nil { zoomed = nil; return }
    guard threadIDs.count > 1, threadIDs.contains(id) else { return }
    zoomed = id
    active = id
  }

  /// An edge inserts a split. A center drop exchanges visible panes, or opens
  /// the incoming thread in the target if it was dragged from the sidebar.
  @discardableResult
  public mutating func place(_ id: UUID, beside target: UUID, edge: PaneEdge?) -> Bool {
    let ids = threadIDs
    guard id != target, ids.contains(target) else { return false }
    if let edge {
      let remainder = root?.mapPanes { $0 == id ? nil : .pane($0) }
      root = remainder?.mapPanes { existing in
        guard existing == target else { return .pane(existing) }
        return .split(id: UUID(), axis: edge.axis, fraction: 0.5,
                      first: .pane(edge.insertsFirst ? id : target),
                      second: .pane(edge.insertsFirst ? target : id))
      }
    } else {
      root = root?.mapPanes { .pane($0 == target ? id : ($0 == id ? target : $0)) }
    }
    active = id
    zoomed = nil
    return true
  }

  /// Split `target` (else the active pane) to show `id` beside it, without moving focus: a
  /// pane the app opens on its own, like an agent's browser, mustn't take the keyboard from
  /// whatever the user is typing in. An empty layout just shows it. No-op if already shown.
  public mutating func dock(_ id: UUID, beside target: UUID?, edge: PaneEdge) {
    let ids = threadIDs
    guard !ids.contains(id) else { return }
    guard let anchor = target.flatMap({ ids.contains($0) ? $0 : nil }) ?? active ?? ids.last else {
      root = .pane(id)
      active = id
      return
    }
    root = root?.mapPanes { existing in
      guard existing == anchor else { return .pane(existing) }
      return .split(id: UUID(), axis: edge.axis, fraction: 0.5,
                    first: .pane(edge.insertsFirst ? id : anchor),
                    second: .pane(edge.insertsFirst ? anchor : id))
    }
    // A zoomed pane stays zoomed: the user chose to focus on it.
  }

  public mutating func remove(_ id: UUID) {
    let ids = threadIDs
    guard let index = ids.firstIndex(of: id) else { return }
    let neighbor = root?.neighbor(of: id)
    root = root?.mapPanes { $0 == id ? nil : .pane($0) }
    if zoomed == id || threadIDs.count < 2 { zoomed = nil }
    if active == id {
      let remaining = threadIDs
      if let neighbor, remaining.contains(neighbor) {
        active = neighbor
      } else {
        active = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)]
      }
    }
  }

  public mutating func resize(_ id: UUID, fraction: Double) {
    guard fraction.isFinite else { return }
    root = root?.resized(id, to: min(1, max(0, fraction)))
  }

  /// A copy keeping only the panes `keep` accepts. Splits around removed panes collapse
  /// and the surviving dividers keep their fractions; zoom is dropped.
  public func filtered(_ keep: (UUID) -> Bool) -> WorkspaceLayout {
    var copy = self
    copy.root = root?.mapPanes { keep($0) ? .pane($0) : nil }
    copy.zoomed = nil
    if let active, !copy.threadIDs.contains(active) { copy.active = copy.threadIDs.first }
    return copy
  }

  /// Repair stale or duplicate leaves before opening any agent on restore.
  public mutating func restore(available: Set<UUID>, fallback: UUID?) {
    var seen = Set<UUID>()
    root = root?.mapPanes { available.contains($0) && seen.insert($0).inserted ? .pane($0) : nil }
    zoomed = nil
    if let active, seen.contains(active) { return }
    active = threadIDs.first
    if root == nil, let fallback, available.contains(fallback) { open(fallback) }
  }
}
