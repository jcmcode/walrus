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

  /// Whether pane `id` runs the whole length of the tree's `edge` side (a full-height column at
  /// the leading or trailing side, a full-width row at the top or bottom): every split above it
  /// divides along `edge`'s axis with it on `edge`'s side. Such a pane is the only one on that
  /// side, so docking it there (`WorkspaceLayout.placeAtEdge`) would only resize it.
  public func spans(_ id: UUID, along edge: PaneEdge) -> Bool {
    switch self {
    case .pane(let pane): return pane == id
    case .split(_, let axis, _, let first, let second):
      guard axis == edge.axis else { return false }
      return (edge.insertsFirst ? first : second).spans(id, along: edge)
    }
  }

  /// The tree with `anchor`'s leaf split in half to show `node` at `edge` of it.
  fileprivate func splitting(_ anchor: UUID, with node: WorkspaceNode, at edge: PaneEdge) -> WorkspaceNode {
    mapPanes { existing in
      guard existing == anchor else { return .pane(existing) }
      return .split(id: UUID(), axis: edge.axis, fraction: 0.5,
                    first: edge.insertsFirst ? node : .pane(anchor),
                    second: edge.insertsFirst ? .pane(anchor) : node)
    } ?? self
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
///
/// Companion panes: a terminal, note or browser can belong to an *owner* thread (`owners`).
/// The owner and its visible companions form a group that comes and goes together: when the
/// owner leaves the screen (something else opens in its place, or its pane closes) the group's
/// arrangement is saved in `stash` under the owner, and opening the owner again puts it back.
/// Invariants (re-established by `restore`): an owner is never itself a companion, a `stash`
/// entry always contains the owner's leaf plus at least one companion, and each stashed pane
/// appears once and is not visible. A stash entry normally exists only while its owner is off
/// screen; one for a visible owner holds companions added in the background (`stashCompanion`)
/// that join the group the next time it leaves and comes back, so a repair never splits the
/// screen behind the user's back.
public struct WorkspaceLayout: Equatable, Codable, Sendable {
  public private(set) var root: WorkspaceNode?
  public private(set) var active: UUID?
  /// A pane temporarily filling the whole workspace. Not persisted.
  public private(set) var zoomed: UUID?
  /// Companion pane → the thread it belongs to.
  public private(set) var owners: [UUID: UUID] = [:]
  /// Off-screen owner → the subtree of it and its companions as last shown. It is the visible
  /// tree restricted to the group, so axes, order and the fractions of the splits between
  /// group members survive even when other panes sat between them.
  public private(set) var stash: [UUID: WorkspaceNode] = [:]
  /// Visible panes only; stashed companions are in `stashedIDs`.
  public var threadIDs: [UUID] { root?.threadIDs ?? [] }
  /// Companions waiting off screen for their owner (owners themselves excluded), including
  /// ones queued for a visible owner's next showing.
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
    // String keys: a `[UUID: _]` dictionary would encode as a flat array, not a JSON object.
    // Decoded leniently, key by key and entry by entry: a malformed value only loses that
    // companion arrangement (`restore` repairs the rest), never the whole state file.
    let owners = (try? c.decodeIfPresent([String: Lenient<UUID>].self, forKey: .owners)) ?? [:]
    for (key, owner) in owners {
      if let id = UUID(uuidString: key), let owner = owner.value { self.owners[id] = owner }
    }
    let stash = (try? c.decodeIfPresent([String: Lenient<WorkspaceNode>].self, forKey: .stash)) ?? [:]
    for (key, tree) in stash {
      if let id = UUID(uuidString: key), let tree = tree.value { self.stash[id] = tree }
    }
  }

  /// A dictionary value that decodes to nil instead of failing its whole container.
  private struct Lenient<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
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

  /// Make `pane` a companion of `owner` (or of `owner`'s owner, so groups never nest). A visible
  /// owner gets it docked beside: at `edge` of the owner when it has no visible companion yet,
  /// else stacked under/after its last one so terminals pile up instead of squeezing the chat.
  /// A hidden owner just gets it added to its stash. `focus` activates the new pane when shown.
  /// Refused (false) when `pane` owns companions itself.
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

  /// Make an off-screen `pane` a companion of `owner` without showing it, even when the owner is
  /// on screen: it joins the owner's saved arrangement and appears with the owner the next time
  /// the owner is opened. For background repairs (a terminal the layout lost track of), which
  /// must never rearrange the visible split. Refused (false) for a visible pane, an owner, or
  /// `owner` itself.
  @discardableResult
  public mutating func stashCompanion(_ pane: UUID, for owner: UUID) -> Bool {
    guard canOwn(pane, by: owner), !threadIDs.contains(pane) else { return false }
    let owner = owners[owner] ?? owner
    unstash(pane, except: owner)
    queue(pane, with: owner, edge: .trailing)
    return true
  }

  /// `pane` may become a companion of `owner` (resolved to its own owner): groups never nest,
  /// so neither an owner nor the owner itself qualifies.
  private func canOwn(_ pane: UUID, by owner: UUID) -> Bool {
    pane != (owners[owner] ?? owner) && stash[pane] == nil && !owners.values.contains(pane)
  }

  /// Add an off-screen `pane` to hidden `owner`'s saved arrangement and record the ownership.
  /// One already waiting there keeps its place (re-adding would duplicate it).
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

  /// The pane the user counts as looking at while the active pane holds the focus: the active
  /// pane itself, or the chat it belongs to when it is that chat's terminal or browser shown
  /// beside it (working in a chat's own terminal, its replies are in plain view). Nil when that
  /// pane isn't actually in view: hidden behind another zoomed pane, or in `covered` (panes
  /// under something laid over the workspace, the markdown panel). A companion on screen
  /// without its owner stands for itself. Notifications ask this to decide what is news.
  /// With `ignoringZoom`, Code view's: it shows the active pane beside the editor whatever is
  /// zoomed in the split behind it.
  public func watchedPane(covered: Set<UUID> = [], ignoringZoom: Bool = false) -> UUID? {
    let ids = threadIDs
    guard let active, ids.contains(active) else { return nil }
    let pane = owners[active].flatMap { ids.contains($0) ? $0 : nil } ?? active
    if !ignoringZoom, let zoomed, zoomed != pane { return nil }
    return covered.contains(pane) ? nil : pane
  }

  /// The visible panes that leave together with `pane` when something opens in its place:
  /// `anchor` is the owner (or `pane` itself) and `members` lists the group in screen order.
  public func group(containing pane: UUID) -> (anchor: UUID, members: [UUID]) {
    let (anchor, members) = groupMembers(of: pane)
    return (anchor, threadIDs.filter(members.contains))
  }

  /// Closing `id` (with `remove`) leaves at least one pane on screen. False for the last pane,
  /// and for an owner whose visible companions are all that's left: closing its group would
  /// blank the workspace, so the chat gets no close button there, like a lone pane.
  public func canClose(_ id: UUID) -> Bool {
    let ids = threadIDs
    guard ids.contains(id), ids.count > 1 else { return false }
    if owners[id] != nil { return true }
    return ids.contains { $0 != id && owners[$0] != id }
  }

  /// Drop `pane` from the tree, ownership and every stash. When it was an owner, its companions
  /// become plain panes: visible ones stay on screen, and the stashed ones, now unreachable, are
  /// returned so the app can discard them (close the owner's pane with `remove` first to have its
  /// visible companions included).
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

  /// The leaf where `owner`'s group lives, and the group's members. A companion whose owner is
  /// visible belongs to the owner's group; a companion shown without its owner stands alone.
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

  /// `tree` with `pane` docked for `owner`: at `edge` of the owner when the tree has no other
  /// companion of it, else beside the last one on the perpendicular edge so they stack.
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

  /// Opening a hidden thread replaces the active pane's group (the active pane, or the owner
  /// and companions of the active companion), stashing it, and brings back the thread's own
  /// stashed companions. A visible thread is just focused.
  public mutating func open(_ id: UUID) { open(id, replacing: active) }

  /// `open`, choosing which visible pane's group makes way: `target` when it's on screen (the app
  /// passes the last chat the user was in when the active pane is a standalone terminal, so
  /// opening a chat doesn't replace the project terminal beside it), else the first pane.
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

  /// An edge inserts a split. A center drop exchanges visible panes, or opens the incoming
  /// thread in the target's place if it was dragged from the sidebar (stashing the target's
  /// group like `open`). A thread brought in from the sidebar comes with its stashed companions.
  /// A companion moved to an edge of its own group keeps its owner; moved beside any other pane
  /// it becomes standalone there (the user put it with something else), so it no longer leaves
  /// with its owner. `ownerRelated(target, owner)` names other panes that count as the owner's
  /// own: the layout doesn't know thread lineage, and a chat's browser or terminal dragged beside
  /// one of that chat's subagents is still the chat's.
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

  /// Put `id` along a whole side of the workspace: a full-height column at the leading or
  /// trailing side, a full-width row above or below, as wide or tall as one of the segments
  /// already along that axis (`outerShare`). A pane already shown moves there; a hidden thread
  /// brings its stashed companions, like a drop beside a pane. A companion stays its owner's
  /// only when everything left on screen is its own group.
  /// `ownerRelated` is `place`'s: a pane the app knows belongs to the owner's lineage (a subagent
  /// beside its chat's browser) counts as the owner's own.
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

  /// Whether `placeAtEdge(id, edge:)` would rearrange the workspace rather than just resize a
  /// pane already there: false when `id` already runs the whole length of that side (the lone
  /// pane included), so a drag of a pane onto its own outer strip is offered only when the drop
  /// moves it. A pane that touches the side without spanning it shares the side with another
  /// pane, whose strip gives the same result; its own strip is where the pointer is, though.
  public func edgeDockMoves(_ id: UUID, edge: PaneEdge) -> Bool {
    guard let root else { return false }
    return !root.spans(id, along: edge)
  }

  /// The share of the workspace a pane docked along `edge` takes: one more segment along that
  /// axis (a third beside two columns), never less than a quarter, so it doesn't arrive as a
  /// sliver; half beside a single pane or a split the other way.
  /// `moving` is a pane of `tree` being dragged there, which leaves its place first (so the
  /// preview shows the size the drop gives).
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

  /// Split `target` (else the active pane) to show `id` beside it, without moving focus: a
  /// pane the app opens on its own, like an agent's browser, mustn't take the keyboard from
  /// whatever the user is typing in. An empty layout just shows it. No-op if already shown.
  /// With an `owner`, `id` becomes its companion: docked beside `target`, else the owner, when
  /// the owner is visible, and stashed with the owner when it isn't. `target` may be another pane
  /// than the owner (a subagent's pane, for its top-level chat's browser): when that pane is on
  /// screen but the owner isn't, `id` shows beside it anyway, still the owner's, like a
  /// companion left on screen without its owner (it rejoins the owner's arrangement when it
  /// leaves the screen). Without an owner, a pane waiting in some owner's stash is taken out of
  /// it and stands alone, so it is never in two places.
  public mutating func dock(_ id: UUID, beside target: UUID?, edge: PaneEdge, owner: UUID? = nil) {
    let ids = threadIDs
    var target = target
    if let requested = owner, canOwn(id, by: requested) {
      let owner = owners[requested] ?? requested
      let anchored = target.map(ids.contains) ?? false
      // A hidden owner with nothing of its own on screen queues it; one already on screen is
      // just owned where it is.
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

  /// Close a pane. Closing an owner stashes its visible companions with it, so reopening the
  /// thread brings them back. Closing a companion forgets its ownership (the app discards it).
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

  /// Remove `members`; if the active pane was among them, focus moves to the pane that takes
  /// over visually from `anchor` once the group is gone.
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

  /// A copy keeping only the panes `keep` accepts, visible or stashed. Splits around removed
  /// panes collapse and the surviving dividers keep their fractions; zoom is dropped.
  public func filtered(_ keep: (UUID) -> Bool) -> WorkspaceLayout {
    var copy = self
    copy.root = root?.mapPanes { keep($0) ? .pane($0) : nil }
    copy.prune(keep)
    copy.zoomed = nil
    if let active, !copy.threadIDs.contains(active) { copy.active = copy.threadIDs.first }
    return copy
  }

  /// Repair stale or duplicate leaves before opening any agent on restore. Stashed panes and
  /// ownership count as kept only for `available` ids.
  public mutating func restore(available: Set<UUID>, fallback: UUID?) {
    var seen = Set<UUID>()
    root = root?.mapPanes { available.contains($0) && seen.insert($0).inserted ? .pane($0) : nil }
    prune { available.contains($0) }
    zoomed = nil
    if let active, seen.contains(active) { return }
    active = threadIDs.first
    if root == nil, let fallback, available.contains(fallback) { open(fallback) }
  }

  /// Drop ownership and stashed panes `keep` rejects, then re-establish the invariants in the
  /// type comment (saved state may be stale, hand-edited or from a newer build).
  private mutating func prune(_ keep: (UUID) -> Bool) {
    let visible = Set(threadIDs)
    let raw = owners.filter { keep($0.key) && keep($0.value) && $0.key != $0.value }
    owners = raw.filter { raw[$0.value] == nil }  // no chains
    var placed = visible
    var kept: [UUID: WorkspaceNode] = [:]
    // An owner that is visible may keep a queued stash (see the type comment); an owner is
    // never a companion, so it can't already be placed inside another entry.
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
