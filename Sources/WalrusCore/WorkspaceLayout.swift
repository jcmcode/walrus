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

  public func contains(_ id: UUID) -> Bool {
    switch self {
    case .pane(let pane): return pane == id
    case .split(_, _, _, let first, let second): return first.contains(id) || second.contains(id)
    }
  }

  /// A pane spanning the entire edge would only resize on redocking. Every ancestor split must share
  /// the edge axis and place it on that side.
  public func spans(_ id: UUID, along edge: PaneEdge) -> Bool {
    switch self {
    case .pane(let pane): return pane == id
    case .split(_, let axis, _, let first, let second):
      guard axis == edge.axis else { return false }
      return (edge.insertsFirst ? first : second).spans(id, along: edge)
    }
  }

  /// The tree with `anchor`'s leaf split in half to show `node` at `edge` of it.
  func splitting(_ anchor: UUID, with node: WorkspaceNode, at edge: PaneEdge) -> WorkspaceNode {
    mapPanes { existing in
      guard existing == anchor else { return .pane(existing) }
      return .split(id: UUID(), axis: edge.axis, fraction: 0.5,
                    first: edge.insertsFirst ? node : .pane(anchor),
                    second: edge.insertsFirst ? .pane(anchor) : node)
    } ?? self
  }

  /// Collapses a divider automatically when only one child survives.
  func mapPanes(_ transform: (UUID) -> WorkspaceNode?) -> WorkspaceNode? {
    switch self {
    case .pane(let id): return transform(id)
    case .split(let id, let axis, let fraction, let first, let second):
      let a = first.mapPanes(transform)
      let b = second.mapPanes(transform)
      guard let a, let b else { return a ?? b }
      return .split(id: id, axis: axis, fraction: fraction, first: a, second: b)
    }
  }

  /// Clamp drag previews like committed divider changes.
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

  /// Focus the adjacent leaf in the sibling subtree after close.
  func neighbor(of id: UUID) -> UUID? {
    guard case .split(_, _, _, let first, let second) = self else { return nil }
    if first == .pane(id) { return second.threadIDs.first }
    if second == .pane(id) { return first.threadIDs.last }
    return first.neighbor(of: id) ?? second.neighbor(of: id)
  }
}

/// Show each thread once. Owners never nest. Stash each departing group for restoration with its
/// owner and at least one companion. Stashed companions are unique and hidden. A visible owner's
/// stash queues background additions until reopening so repairs can't disturb the current split.
public struct WorkspaceLayout: Equatable, Codable, Sendable {
  public private(set) var root: WorkspaceNode?
  public private(set) var active: UUID?
  /// A pane temporarily filling the whole workspace. Not persisted.
  public private(set) var zoomed: UUID?
  /// Companion pane → the thread it belongs to.
  public private(set) var owners: [UUID: UUID] = [:]
  /// Restrict the tree to group members to preserve axes, order and divider fractions across
  /// intervening panes.
  public private(set) var stash: [UUID: WorkspaceNode] = [:]
  /// Visible panes only; stashed companions are in `stashedIDs`.
  public var threadIDs: [UUID] { root?.threadIDs ?? [] }
  /// Include companions queued for visible owners but exclude owners themselves.
  public var stashedIDs: [UUID] {
    stash.sorted { $0.key.uuidString < $1.key.uuidString }
      .flatMap { owner, tree in tree.threadIDs.filter { $0 != owner } }
  }
  /// Nothing on screen and nothing remembered, so a container may drop the layout.
  public var isEmpty: Bool { root == nil && stash.isEmpty }

  private enum CodingKeys: String, CodingKey { case root, active, owners, stash }

  public init() {}

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    root = try c.decodeIfPresent(WorkspaceNode.self, forKey: .root)
    active = try c.decodeIfPresent(UUID.self, forKey: .active)
    // String keys encode as JSON objects instead of flat UUID arrays. Decode entries independently
    // so restore can repair malformed arrangements without losing state.
    let owners = (try? c.decodeIfPresent([String: LenientValue<UUID>].self, forKey: .owners)) ?? [:]
    for (key, owner) in owners {
      if let id = UUID(uuidString: key), let owner = owner.value { self.owners[id] = owner }
    }
    let stash = (try? c.decodeIfPresent([String: LenientValue<WorkspaceNode>].self, forKey: .stash)) ?? [:]
    for (key, tree) in stash {
      if let id = UUID(uuidString: key), let tree = tree.value { self.stash[id] = tree }
    }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encodeIfPresent(root, forKey: .root)
    try c.encodeIfPresent(active, forKey: .active)
    // Omitted when empty so layouts without companions save exactly as before.
    if !owners.isEmpty {
      try c.encode(Dictionary(uniqueKeysWithValues: owners.map { ($0.key.uuidString, $0.value) }), forKey: .owners)
    }
    if !stash.isEmpty {
      try c.encode(Dictionary(uniqueKeysWithValues: stash.map { ($0.key.uuidString, $0.value) }), forKey: .stash)
    }
  }

  // MARK: Companions

  public func owner(of pane: UUID) -> UUID? { owners[pane] }

  /// `owner`'s companions: the visible ones in screen order, then the stashed ones.
  public func companions(of owner: UUID) -> [UUID] {
    let visible = visibleCompanions(of: owner)
    let stashed = (stash[owner]?.threadIDs ?? []).filter { owners[$0] == owner && !visible.contains($0) }
    return visible + stashed
  }

  private func visibleCompanions(of owner: UUID) -> [UUID] {
    threadIDs.filter { owners[$0] == owner }
  }

  /// Flatten ownership and reject panes with companions. Stash with hidden owners. Otherwise dock
  /// the first companion at edge and stack later ones to avoid squeezing the chat. Focus only when
  /// shown and requested.
  @discardableResult
  public mutating func attach(_ pane: UUID, to owner: UUID, edge: PaneEdge = .trailing, focus: Bool = true) -> Bool {
    guard canOwn(pane, by: owner) else { return false }
    let owner = owners[owner] ?? owner
    let ids = threadIDs
    let shown = ids.contains(pane)
    // A visible owner shows it now, so it leaves even the owner's own queued stash.
    unstash(pane, except: ids.contains(owner) ? nil : owner)
    if ids.contains(owner) {
      if !shown, let root { self.root = adding(pane, to: root, owner: owner, edge: edge) }
      owners[pane] = owner
      if focus {
        active = pane
        if zoomed != nil, zoomed != pane { zoomed = nil }
      }
    } else if shown {
      owners[pane] = owner  // stays put; the group reunites when the owner is opened
    } else {
      queue(pane, with: owner, edge: edge)
    }
    return true
  }

  /// Queue background repairs until the owner reopens to preserve visible splits. Reject visible
  /// panes, owners and self-ownership.
  @discardableResult
  public mutating func stashCompanion(_ pane: UUID, for owner: UUID) -> Bool {
    guard canOwn(pane, by: owner), !threadIDs.contains(pane) else { return false }
    let owner = owners[owner] ?? owner
    unstash(pane, except: owner)
    queue(pane, with: owner, edge: .trailing)
    return true
  }

  /// Reject self-ownership and nested groups.
  private func canOwn(_ pane: UUID, by owner: UUID) -> Bool {
    pane != (owners[owner] ?? owner) && stash[pane] == nil && !owners.values.contains(pane)
  }

  /// Preserve a queued pane's position to prevent duplicates.
  private mutating func queue(_ pane: UUID, with owner: UUID, edge: PaneEdge) {
    if stash[owner]?.contains(pane) != true {
      stash[owner] = adding(pane, to: stash[owner] ?? .pane(owner), owner: owner, edge: edge)
    }
    owners[pane] = owner
  }

  /// Make a visible companion a standalone pane where it is: it no longer leaves with its owner.
  @discardableResult
  public mutating func detach(_ pane: UUID) -> Bool {
    guard owners[pane] != nil, threadIDs.contains(pane) else { return false }
    owners[pane] = nil
    return true
  }

  /// Notifications count a visible companion's visible owner as watched, otherwise the companion
  /// itself. Exclude covered or zoom-hidden panes. Code view ignores the underlying zoom.
  public func watchedPane(covered: Set<UUID> = [], ignoringZoom: Bool = false) -> UUID? {
    let ids = threadIDs
    guard let active, ids.contains(active) else { return nil }
    let pane = owners[active].flatMap { ids.contains($0) ? $0 : nil } ?? active
    if !ignoringZoom, let zoomed, zoomed != pane { return nil }
    return covered.contains(pane) ? nil : pane
  }

  /// Anchor replacement at the owner and list visible members in screen order.
  public func group(containing pane: UUID) -> (anchor: UUID, members: [UUID]) {
    let (anchor, members) = groupMembers(of: pane)
    return (anchor, threadIDs.filter(members.contains))
  }

  /// Hide close when removing the whole owner group would empty the workspace.
  public func canClose(_ id: UUID) -> Bool {
    let ids = threadIDs
    guard ids.contains(id), ids.count > 1 else { return false }
    if owners[id] != nil { return true }
    return ids.contains { $0 != id && owners[$0] != id }
  }

  /// Detach visible companions and return unreachable stashed ones for disposal. Remove the owner
  /// first to include its visible companions too.
  @discardableResult
  public mutating func forget(_ pane: UUID) -> [UUID] {
    var orphaned: [UUID] = []
    if let tree = stash.removeValue(forKey: pane) { orphaned = tree.threadIDs.filter { $0 != pane } }
    for (companion, owner) in owners where owner == pane { owners[companion] = nil }
    owners[pane] = nil
    unstash(pane, except: nil)
    if threadIDs.contains(pane) { removeLeaves([pane], anchor: pane) }
    return orphaned
  }

  /// Companions stand alone when their owner is hidden.
  private func groupMembers(of pane: UUID) -> (anchor: UUID, members: Set<UUID>) {
    let ids = threadIDs
    if let owner = owners[pane] {
      guard ids.contains(owner) else { return (pane, [pane]) }
      return (owner, Set([owner] + visibleCompanions(of: owner)))
    }
    return (pane, Set([pane] + visibleCompanions(of: pane)))
  }

  /// Remember the visible `members` of a group before they leave the screen.
  private mutating func stashGroup(anchor: UUID, members: Set<UUID>) {
    if let owner = owners[anchor] {
      // A lone companion: re-dock it into its hidden owner's saved arrangement.
      guard !threadIDs.contains(owner) else { return }
      unstash(anchor, except: owner)
      queue(anchor, with: owner, edge: .trailing)
    } else if var tree = root?.mapPanes({ members.contains($0) ? .pane($0) : nil }) {
      // Companions queued in the background while the owner was visible join the group now.
      let queued = (stash[anchor]?.threadIDs ?? []).filter { $0 != anchor && !members.contains($0) && owners[$0] == anchor }
      for pane in queued { tree = adding(pane, to: tree, owner: anchor, edge: .trailing) }
      stash[anchor] = tree.threadIDs.count > 1 ? tree : nil
    }
  }

  /// `id`'s leaf plus its stashed companions that aren't on screen, consuming the stash.
  private mutating func takeIncoming(_ id: UUID, visible: Set<UUID>) -> WorkspaceNode {
    unstash(id, except: nil)
    guard let tree = stash.removeValue(forKey: id) else { return .pane(id) }
    let kept = tree.mapPanes { $0 == id || (owners[$0] == id && !visible.contains($0)) ? .pane($0) : nil }
    guard let kept, kept.contains(id) else { return .pane(id) }
    return kept
  }

  /// Take `pane` out of every stashed arrangement but `except`'s, so it is never in two places.
  private mutating func unstash(_ pane: UUID, except: UUID?) {
    for (owner, tree) in stash where owner != except && owner != pane && tree.contains(pane) {
      let rest = tree.mapPanes { $0 == pane ? nil : .pane($0) }
      stash[owner] = rest.flatMap { $0.threadIDs.count > 1 ? $0 : nil }
    }
  }

  /// Stack subsequent companions perpendicular to the original split.
  private func adding(_ pane: UUID, to tree: WorkspaceNode, owner: UUID, edge: PaneEdge) -> WorkspaceNode {
    if let last = tree.threadIDs.last(where: { owners[$0] == owner }) {
      return tree.splitting(last, with: .pane(pane), at: edge.axis == .horizontal ? .bottom : .trailing)
    }
    return tree.splitting(owner, with: .pane(pane), at: edge)
  }

  /// Put `id` (with its stashed companions) where `target`'s group is, stashing that group.
  private mutating func replace(_ target: UUID, with id: UUID) {
    let (anchor, members) = groupMembers(of: target)
    stashGroup(anchor: anchor, members: members)
    let incoming = takeIncoming(id, visible: Set(threadIDs).subtracting(members))
    root = root?.mapPanes { $0 == anchor ? incoming : (members.contains($0) ? nil : .pane($0)) }
    if let zoomed, members.contains(zoomed) { self.zoomed = id }
  }

  // MARK: Navigation

  /// Focus visible threads. Otherwise stash the active group and restore the incoming thread's
  /// companions.
  public mutating func open(_ id: UUID) { open(id, replacing: active) }

  /// Target the last chat to preserve a standalone project terminal. Fall back to the first pane.
  public mutating func open(_ id: UUID, replacing target: UUID?) {
    let ids = threadIDs
    if !ids.contains(id) {
      if let target = target.flatMap({ ids.contains($0) ? $0 : nil }) ?? ids.first {
        replace(target, with: id)
      } else {
        root = takeIncoming(id, visible: [])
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

  /// Edges split and centers swap visible panes or replace sidebar targets as groups. Restore
  /// incoming stashes. Keep ownership only within the group, including subagents identified by
  /// ownerRelated.
  @discardableResult
  public mutating func place(
    _ id: UUID, beside target: UUID, edge: PaneEdge?,
    ownerRelated: (_ target: UUID, _ owner: UUID) -> Bool = { _, _ in false }
  ) -> Bool {
    let ids = threadIDs
    guard id != target, ids.contains(target) else { return false }
    if let edge {
      if let owner = owners[id], !groupMembers(of: id).members.contains(target), !ownerRelated(target, owner) {
        owners[id] = nil
      }
      let incoming = ids.contains(id) ? .pane(id) : takeIncoming(id, visible: Set(ids))
      let remainder = root?.mapPanes { $0 == id ? nil : .pane($0) }
      root = remainder?.splitting(target, with: incoming, at: edge)
    } else if ids.contains(id) {
      root = root?.mapPanes { .pane($0 == target ? id : ($0 == id ? target : $0)) }
    } else {
      replace(target, with: id)
    }
    active = id
    zoomed = nil
    return true
  }

  /// Dock across a whole side using outerShare. Hidden threads bring stashed companions. Keep
  /// ownership only if all remaining panes belong to the group, including ownerRelated subagents.
  @discardableResult
  public mutating func placeAtEdge(
    _ id: UUID, edge: PaneEdge, ownerRelated: (_ pane: UUID, _ owner: UUID) -> Bool = { _, _ in false }
  ) -> Bool {
    let ids = threadIDs
    guard let root, let remainder = root.mapPanes({ $0 == id ? nil : .pane($0) }) else { return false }
    if let owner = owners[id] {
      let group = groupMembers(of: id).members
      let ownersOnly = remainder.threadIDs.allSatisfy { group.contains($0) || ownerRelated($0, owner) }
      if !ownersOnly || !remainder.threadIDs.contains(where: { $0 == owner || ownerRelated($0, owner) }) {
        owners[id] = nil
      }
    }
    let incoming = ids.contains(id) ? .pane(id) : takeIncoming(id, visible: Set(ids))
    let share = Self.outerShare(edge, beside: remainder)
    self.root = .split(
      id: UUID(), axis: edge.axis, fraction: edge.insertsFirst ? share : 1 - share,
      first: edge.insertsFirst ? incoming : remainder, second: edge.insertsFirst ? remainder : incoming)
    active = id
    zoomed = nil
    return true
  }

  /// Suppress resize-only drops on fully spanned edges. A shared edge remains a valid target even on
  /// the dragged pane itself.
  public func edgeDockMoves(_ id: UUID, edge: PaneEdge) -> Bool {
    guard let root else { return false }
    return !root.spans(id, along: edge)
  }

  /// Size as one additional segment on that axis, at least a quarter to avoid slivers. Remove the
  /// moving pane first so preview and drop agree.
  public static func outerShare(_ edge: PaneEdge, beside tree: WorkspaceNode, moving: UUID? = nil) -> Double {
    if let moving, let rest = tree.mapPanes({ $0 == moving ? nil : .pane($0) }), rest != tree {
      return outerShare(edge, beside: rest)
    }
    func segments(_ node: WorkspaceNode) -> Int {
      guard case .split(_, let axis, _, let first, let second) = node, axis == edge.axis else { return 1 }
      return segments(first) + segments(second)
    }
    return max(0.25, 1 / Double(segments(tree) + 1))
  }

  /// Never steal focus for automatic panes. Prefer a visible target, even a subagent whose owner is
  /// hidden, then the owner or active pane. Stash when neither owner nor target is visible. Remove
  /// standalone panes from any stash to prevent duplicates.
  public mutating func dock(_ id: UUID, beside target: UUID?, edge: PaneEdge, owner: UUID? = nil) {
    let ids = threadIDs
    var target = target
    if let requested = owner, canOwn(id, by: requested) {
      let owner = owners[requested] ?? requested
      let anchored = target.map(ids.contains) ?? false
      // Keep visible panes in place. Queue hidden ones when the whole group is offscreen.
      guard ids.contains(owner) || anchored, !ids.contains(id) else {
        attach(id, to: owner, edge: edge, focus: false)
        return
      }
      if !anchored { target = owner }
      unstash(id, except: nil)  // shown now, so it leaves even the owner's own queued stash
      owners[id] = owner
    } else if !ids.contains(id) {
      unstash(id, except: nil)
      owners[id] = nil
    }
    guard !ids.contains(id) else { return }
    guard let anchor = target.flatMap({ ids.contains($0) ? $0 : nil }) ?? active ?? ids.last else {
      root = .pane(id)
      active = id
      return
    }
    root = root?.splitting(anchor, with: .pane(id), at: edge)
    // A zoomed pane stays zoomed: the user chose to focus on it.
  }

  /// Closing an owner stashes its group. Closing a companion ends ownership.
  public mutating func remove(_ id: UUID) {
    guard threadIDs.contains(id) else { return }
    if owners[id] != nil {
      _ = forget(id)
      return
    }
    let members = groupMembers(of: id).members
    stashGroup(anchor: id, members: members)
    removeLeaves(members, anchor: id)
  }

  /// Transfer removed focus to the visual successor of anchor.
  private mutating func removeLeaves(_ members: Set<UUID>, anchor: UUID) {
    let collapsed = root?.mapPanes { members.contains($0) && $0 != anchor ? nil : .pane($0) }
    let index = collapsed?.threadIDs.firstIndex(of: anchor) ?? 0
    let neighbor = collapsed?.neighbor(of: anchor)
    root = root?.mapPanes { members.contains($0) ? nil : .pane($0) }
    if let zoomed, members.contains(zoomed) { self.zoomed = nil }
    if threadIDs.count < 2 { zoomed = nil }
    if let active, members.contains(active) {
      let remaining = threadIDs
      if let neighbor, remaining.contains(neighbor) {
        self.active = neighbor
      } else {
        self.active = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)]
      }
    }
  }

  public mutating func resize(_ id: UUID, fraction: Double) {
    guard fraction.isFinite else { return }
    root = root?.resizing(id, fraction: fraction)
  }

  // MARK: Repair

  /// Collapse removed splits while preserving surviving divider fractions. Drop zoom.
  public func filtered(_ keep: (UUID) -> Bool) -> WorkspaceLayout {
    var copy = self
    copy.root = root?.mapPanes { keep($0) ? .pane($0) : nil }
    copy.prune(keep)
    copy.zoomed = nil
    if let active, !copy.threadIDs.contains(active) { copy.active = copy.threadIDs.first }
    return copy
  }

  /// Repair duplicates and stale leaves before starting agents. Retain ownership and stashes only
  /// for available IDs.
  public mutating func restore(available: Set<UUID>, fallback: UUID?) {
    var seen = Set<UUID>()
    root = root?.mapPanes { available.contains($0) && seen.insert($0).inserted ? .pane($0) : nil }
    prune { available.contains($0) }
    zoomed = nil
    if let active, seen.contains(active) { return }
    active = threadIDs.first
    if root == nil, let fallback, available.contains(fallback) { open(fallback) }
  }

  /// Restore group invariants even for hand-edited or newer state.
  private mutating func prune(_ keep: (UUID) -> Bool) {
    let visible = Set(threadIDs)
    let raw = owners.filter { keep($0.key) && keep($0.value) && $0.key != $0.value }
    owners = raw.filter { raw[$0.value] == nil }  // no chains
    var placed = visible
    var kept: [UUID: WorkspaceNode] = [:]
    // Visible owners can queue companions but can't appear inside another owner's stash.
    for (owner, tree) in stash.sorted(by: { $0.key.uuidString < $1.key.uuidString })
    where keep(owner) && owners[owner] == nil {
      let t = tree.mapPanes {
        $0 == owner || (owners[$0] == owner && !placed.contains($0)) ? .pane($0) : nil
      }
      guard let t, t.contains(owner), t.threadIDs.count > 1 else { continue }
      placed.formUnion(t.threadIDs)
      kept[owner] = t
    }
    stash = kept
    owners = owners.filter { placed.contains($0.key) }
  }
}
