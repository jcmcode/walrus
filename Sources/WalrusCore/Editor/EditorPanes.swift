import CoreGraphics
import Foundation

/// The editor's split: one to four panes, each with its own tabs (documents, by id) and the one
/// it shows. A file can have a tab in several panes, which is how two places in it are compared.
///
/// Only the arrangement lives here; the documents are the app's. The tree and its geometry are
/// the workspace's (`WorkspaceNode`, `WorkspaceGeometry`), with panes of the editor as leaves.
package struct EditorPanes: Equatable, Sendable {
  package struct Pane: Identifiable, Equatable, Sendable {
    package let id: UUID
    package fileprivate(set) var tabs: [UUID] = []
    /// Always one of `tabs`, and never nil while there are any.
    package fileprivate(set) var selected: UUID?
  }

  /// More than four leaves no pane wide enough to read code in.
  package static let limit = 4
  /// Below this a pane shows too little of a line to be worth having.
  package static let minimumPane = CGSize(width: 250, height: 150)

  package private(set) var root: WorkspaceNode
  package private(set) var focused: UUID
  /// The pane showing the checkout's changes instead of its file. One at most: they are one list.
  package private(set) var changesPane: UUID?
  private var contents: [UUID: Pane]

  package init() {
    let pane = Pane(id: UUID())
    root = .pane(pane.id)
    focused = pane.id
    contents = [pane.id: pane]
  }

  // MARK: Reading

  package var ids: [UUID] { root.threadIDs }
  package var count: Int { contents.count }
  /// Left to right, top to bottom.
  package var panes: [Pane] { ids.compactMap { contents[$0] } }
  package var current: Pane { contents[focused]! }
  package func pane(_ id: UUID) -> Pane? { contents[id] }
  package var canSplit: Bool { count < Self.limit }

  /// The pane whose bar carries the whole editor's own buttons.
  package var topTrailing: UUID {
    var node = root
    while case .split(_, let axis, _, let first, let second) = node { node = axis == .horizontal ? second : first }
    return node.threadIDs[0]
  }

  package func panes(holding tab: UUID) -> [UUID] { ids.filter { contents[$0]?.tabs.contains(tab) == true } }

  /// Where to go for `tab`: the pane in use if it has it, else one already showing it, else any.
  package func home(of tab: UUID) -> UUID? {
    let holders = panes(holding: tab)
    return holders.first { $0 == focused } ?? holders.first { contents[$0]?.selected == tab } ?? holders.first
  }

  /// The one pane that acts for a file on screen in several: where a line that was asked for is
  /// scrolled to, and where the question for an agent opens.
  package func leads(_ pane: UUID, for tab: UUID) -> Bool {
    let shown = ids.filter { contents[$0]?.selected == tab && $0 != changesPane }
    return (shown.contains(focused) ? focused : shown.first) == pane
  }

  /// Every tab once, in the order the panes list them.
  package var tabs: [UUID] {
    var seen = Set<UUID>()
    return panes.flatMap(\.tabs).filter { seen.insert($0).inserted }
  }

  package func geometry(in size: CGSize) -> WorkspaceGeometry {
    WorkspaceGeometry(root: root, viewport: size) { _ in Self.minimumPane }
  }

  /// Every pane has its minimum. Otherwise the editor shows only the pane in use.
  package func fit(in size: CGSize) -> Bool {
    guard count > 1 else { return true }
    let needed = geometry(in: size).size
    return needed.width <= size.width + 0.5 && needed.height <= size.height + 0.5
  }

  // MARK: Tabs

  /// Show `tab` where it already is, else as a new tab of the pane in use.
  package mutating func open(_ tab: UUID) {
    if home(of: tab) == nil { contents[focused]!.tabs.append(tab) }
    select(tab)
  }

  /// Show `tab` in `pane`, or where it is. Does nothing for one that isn't open there.
  package mutating func select(_ tab: UUID, in pane: UUID? = nil) {
    guard let pane = pane ?? home(of: tab), contents[pane]?.tabs.contains(tab) == true else { return }
    contents[pane]!.selected = tab
    focused = pane
    if changesPane == pane { changesPane = nil }
  }

  package mutating func focus(_ pane: UUID) {
    if contents[pane] != nil { focused = pane }
  }

  /// The pane `offset` steps on, around the end.
  package mutating func step(_ offset: Int) {
    let ids = ids
    guard ids.count > 1, let at = ids.firstIndex(of: focused) else { return }
    focused = ids[((at + offset) % ids.count + ids.count) % ids.count]
  }

  /// Take `tab` out of one pane. Its last tab takes the pane with it, unless it is the only one.
  package mutating func close(_ tab: UUID, in pane: UUID) {
    guard let at = contents[pane]?.tabs.firstIndex(of: tab) else { return }
    contents[pane]!.tabs.remove(at: at)
    let left = contents[pane]!.tabs
    if contents[pane]!.selected == tab { contents[pane]!.selected = left.isEmpty ? nil : left[min(at, left.count - 1)] }
    closeIfEmpty(pane)
  }

  /// Take `tab` out of every pane: its document is closed.
  package mutating func remove(_ tab: UUID) {
    for pane in panes(holding: tab) { close(tab, in: pane) }
  }

  package mutating func replace(_ old: UUID, with new: UUID) {
    for id in contents.keys {
      contents[id]!.tabs = contents[id]!.tabs.map { $0 == old ? new : $0 }
      if contents[id]!.selected == old { contents[id]!.selected = new }
    }
  }

  // MARK: Panes

  /// A new pane at `edge` of `pane`, in use, with `tab` in it: the same file twice, nothing moved.
  /// Nil when there are enough panes already.
  @discardableResult
  package mutating func split(_ pane: UUID, _ edge: PaneEdge, showing tab: UUID? = nil) -> UUID? {
    guard canSplit, contents[pane] != nil else { return nil }
    return add(tab) { root, new in root.splitting(pane, with: new, at: edge) }
  }

  private mutating func add(_ tab: UUID?, _ place: (WorkspaceNode, WorkspaceNode) -> WorkspaceNode) -> UUID {
    let wasEven = isEven
    let new = Pane(id: UUID(), tabs: tab.map { [$0] } ?? [], selected: tab)
    contents[new.id] = new
    root = place(root, .pane(new.id))
    focused = new.id
    if wasEven { even() }
    return new.id
  }

  /// Move `tab` to another pane, reorder within its own with `index`, or with an `edge` to a new one there.
  @discardableResult
  package mutating func move(_ tab: UUID, from: UUID, to: UUID, edge: PaneEdge? = nil, index: Int? = nil) -> Bool {
    guard let next = dropping(tab, from: from, at: edge.map { .edge($0) } ?? .center, of: to, index: index) else { return false }
    self = next
    return true
  }

  // MARK: Dropping

  /// The panes once `tab` is let go at `zone` of `pane`; the one it lands in is in use. It leaves
  /// `from`, whose last tab takes that pane along; without `from` it is a file from elsewhere,
  /// and any tab it has stays. For `.center`, `index` places it at that slot in `pane`'s tabs as
  /// shown now (before removing `tab`), clamped to range; nil keeps the append behavior. Nil when
  /// there would be too many panes or nothing would change.
  package func dropping(
    _ tab: UUID, from: UUID? = nil, at zone: PaneDropZone, of pane: UUID, index: Int? = nil
  ) -> EditorPanes? {
    guard let target = contents[pane], from.map({ contents[$0]?.tabs.contains(tab) == true }) ?? true else { return nil }
    var next = self
    switch zone {
    case .center:
      if let index {
        let clamped = max(0, min(target.tabs.count, index))
        if let existing = target.tabs.firstIndex(of: tab) {
          // Dropping a tab on either side of itself in its own pane changes nothing, even if unselected.
          if from == pane, clamped == existing || clamped == existing + 1 { return nil }
          var tabs = target.tabs
          tabs.remove(at: existing)
          tabs.insert(tab, at: clamped > existing ? clamped - 1 : clamped)
          next.contents[pane]!.tabs = tabs
        } else {
          next.contents[pane]!.tabs.insert(tab, at: clamped)
        }
      } else if !target.tabs.contains(tab) {
        next.contents[pane]!.tabs.append(tab)
      }
      next.select(tab, in: pane)
    case .edge(let edge):
      // Nothing to put it beside.
      guard !target.tabs.isEmpty || changesPane == pane else { return nil }
      _ = next.add(tab) { root, new in root.splitting(pane, with: new, at: edge) }
    case .outer(let edge):
      let leaving = from.flatMap { contents[$0]!.tabs.count == 1 && changesPane != $0 ? $0 : nil }
      let share = WorkspaceLayout.outerShare(edge, beside: root, moving: leaving)
      _ = next.add(tab) { root, new in
        .split(
          id: UUID(), axis: edge.axis, fraction: edge.insertsFirst ? share : 1 - share,
          first: edge.insertsFirst ? new : root, second: edge.insertsFirst ? root : new)
      }
    }
    let landed = next.focused
    if let from, from != landed {
      next.close(tab, in: from)
      next.focused = landed
    }
    // A file already there still brings its pane into use.
    let brings = from == nil && (index == nil || landed != focused)
    guard next.count <= Self.limit, brings || next.arrangement != arrangement else { return nil }
    return next
  }

  /// Where a drag over the editor would land.
  package struct Landing: Equatable, Sendable {
    package var pane: UUID
    package var zone: PaneDropZone
    /// What the pane it lands in will cover, as the drop leaves the panes.
    package var frame: CGRect
    /// Insertion slot in `pane`'s current tabs when dropping over a non-empty tab bar.
    package var index: Int? = nil
  }

  /// Where a drop at `x` goes among `tabs` (in order, with each tab's frame in the same
  /// coordinate space as `x`; tabs without a frame are skipped). Before a tab when left of its
  /// midpoint, else after. Nil when `tabs` is empty or no tab has a frame.
  package static func tabInsertionIndex(at x: CGFloat, in tabs: [UUID], frames: [UUID: CGRect]) -> Int? {
    var after: Int?
    for (i, id) in tabs.enumerated() {
      guard let frame = frames[id] else { continue }
      if x < frame.midX { return i }
      after = i + 1
    }
    return after
  }

  /// Horizontal center for a 2 pt insertion line at `index` among `tabs`. Nil when no tab has a frame.
  package static func tabInsertionX(for index: Int, in tabs: [UUID], frames: [UUID: CGRect]) -> CGFloat? {
    let clamped = max(0, min(tabs.count, index))
    let prev = tabs.prefix(clamped).reversed().compactMap { frames[$0] }.first
    let next = tabs.dropFirst(clamped).compactMap { frames[$0] }.first
    switch (prev, next) {
    case (let a?, let b?): return (a.maxX + b.minX) / 2
    case (nil, let b?): return b.minX - 1
    case (let a?, nil): return a.maxX + 1
    case (nil, nil): return nil
    }
  }

  /// Where `tab` (nil for a file that isn't a tab yet) lands when let go at `point` of an editor
  /// of `size`. A split there is no room for becomes a tab of the pane under the pointer. Over a
  /// non-empty tab bar, `tabFrames` (where a pane's tabs are in sight) chooses an insertion index. Nil where letting go would change
  /// nothing.
  package func landing(
    at point: CGPoint, in size: CGSize, header: CGFloat, tab: UUID? = nil, from: UUID? = nil,
    tabFrames: (_ pane: UUID) -> [UUID: CGRect] = { _ in [:] }
  ) -> Landing? {
    let whole = CGRect(origin: .zero, size: size), fits = fit(in: size)
    let frames = fits ? geometry(in: size).panes.map { ($0.id, $0.frame) } : [(focused, whole)]
    // The nearest one: an edge between two panes belongs to neither.
    func distance(_ frame: CGRect) -> CGFloat {
      hypot(max(frame.minX - point.x, 0, point.x - frame.maxX), max(frame.minY - point.y, 0, point.y - frame.maxY))
    }
    guard let (pane, frame) = frames.min(by: { distance($0.1) < distance($1.1) }) else { return nil }
    let inside = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
    let barIndex = header > 0 && inside.y < header
      ? Self.tabInsertionIndex(at: point.x, in: contents[pane]?.tabs ?? [], frames: tabFrames(pane))
      : nil
    let zones = [
      PaneDropZone.zone(at: inside, in: frame.size, header: header, frame: frame, workspace: size, panes: frames.count),
      PaneDropZone.zone(at: inside, in: frame.size, header: header), .center,
    ].compactMap { $0 }
    for zone in zones {
      let index = zone == .center ? barIndex : nil
      guard let next = dropping(tab ?? UUID(), from: from, at: zone, of: pane, index: index) else { continue }
      if zone == .center { return Landing(pane: pane, zone: zone, frame: frame, index: index) }
      guard fits, next.fit(in: size), let landed = next.geometry(in: size).panes.first(where: { $0.id == next.focused })
      else { continue }
      return Landing(pane: pane, zone: zone, frame: landed.frame)
    }
    return nil
  }

  /// What the user sees, without the ids and sizes: two that are equal look the same.
  private indirect enum Arrangement: Equatable {
    case pane(tabs: [UUID], selected: UUID?, changes: Bool)
    case split(SplitAxis, Arrangement, Arrangement)
  }

  private var arrangement: Arrangement {
    func look(_ node: WorkspaceNode) -> Arrangement {
      switch node {
      case .pane(let id):
        return .pane(tabs: contents[id]?.tabs ?? [], selected: contents[id]?.selected, changes: changesPane == id)
      case .split(_, let axis, _, let first, let second): return .split(axis, look(first), look(second))
      }
    }
    return look(root)
  }

  /// Close a pane and keep its files: those not open in the pane beside it move there.
  package mutating func dissolve(_ pane: UUID) {
    guard count > 1, let gone = contents[pane], let into = root.neighbor(of: pane) else { return }
    let new = gone.tabs.filter { !contents[into]!.tabs.contains($0) }
    contents[into]!.tabs += new
    if contents[into]!.selected == nil { contents[into]!.selected = contents[into]!.tabs.first }
    drop(pane)
  }

  private mutating func closeIfEmpty(_ pane: UUID) {
    if contents[pane]?.tabs.isEmpty == true, changesPane != pane { drop(pane) }
  }

  private mutating func drop(_ pane: UUID) {
    guard count > 1 else { return }
    let next = root.neighbor(of: pane)
    let wasEven = isEven
    root = root.mapPanes { $0 == pane ? nil : .pane($0) } ?? root
    contents[pane] = nil
    if changesPane == pane { changesPane = nil }
    if focused == pane { focused = next ?? ids[0] }
    if wasEven { even() }
  }

  // MARK: Changes

  package mutating func showChanges() { changesPane = focused }

  package mutating func hideChanges() {
    guard let pane = changesPane else { return }
    changesPane = nil
    closeIfEmpty(pane)
  }

  // MARK: Sizes

  package mutating func resize(_ divider: UUID, fraction: Double) { root = root.resizing(divider, fraction: fraction) }

  /// Every column as wide as the next, and every row as tall.
  package mutating func even() { root = Self.evened(root) }

  /// Nobody has dragged a divider, so the next split or close shares the room out again.
  private var isEven: Bool { root == Self.evened(root) }

  private static func evened(_ node: WorkspaceNode) -> WorkspaceNode {
    guard case .split(let id, let axis, _, let first, let second) = node else { return node }
    func share(_ node: WorkspaceNode) -> Double {
      guard case .split(_, let a, _, let first, let second) = node else { return 1 }
      return a == axis ? share(first) + share(second) : max(share(first), share(second))
    }
    let a = share(first), b = share(second)
    return .split(id: id, axis: axis, fraction: a / (a + b), first: evened(first), second: evened(second))
  }
}

// MARK: - Between launches

extension EditorPanes {
  /// Put back a saved split. `id` finds the document of a path. What is damaged or gone is left
  /// out: every document in `all` ends up in some pane, whatever the saved layout says.
  package init(_ saved: EditorTabs.Split?, all: [UUID], selected: UUID?, id: (String) -> UUID?) {
    self.init()
    if let saved {
      var seen = Set<UUID>()
      var kept: [UUID: Pane] = [:]
      let tree = saved.root.mapPanes { pane in
        guard let entry = saved.panes[pane.uuidString], seen.insert(pane).inserted, kept.count < Self.limit else { return nil }
        var once = Set<UUID>()
        let tabs = entry.tabs.compactMap(id).filter { once.insert($0).inserted }
        guard !tabs.isEmpty else { return nil }
        let shown = entry.selected.flatMap(id).flatMap { tabs.contains($0) ? $0 : nil }
        kept[pane] = Pane(id: pane, tabs: tabs, selected: shown ?? tabs[0])
        return .pane(pane)
      }
      if let tree {
        root = tree
        contents = kept
        focused = saved.focused.flatMap { kept[$0] == nil ? nil : $0 } ?? tree.threadIDs[0]
      }
    }
    let placed = Set(tabs)
    contents[focused]!.tabs += all.filter { !placed.contains($0) }
    if saved == nil || current.selected == nil {
      contents[focused]!.selected = selected.flatMap { current.tabs.contains($0) ? $0 : nil } ?? current.tabs.first
    }
  }

  /// What to save of the split, naming documents by path. Nil for one pane: the plain list of
  /// tabs says it all, as it did before there were panes.
  package func saved(path: (UUID) -> String?) -> EditorTabs.Split? {
    var panes: [String: EditorTabs.Split.Pane] = [:]
    let tree = root.mapPanes { pane in
      let tabs = contents[pane]!.tabs.compactMap(path)
      guard !tabs.isEmpty else { return nil }
      panes[pane.uuidString] = .init(tabs: tabs, selected: contents[pane]!.selected.flatMap(path))
      return .pane(pane)
    }
    guard let tree, panes.count > 1 else { return nil }
    return EditorTabs.Split(root: tree, focused: panes[focused.uuidString] == nil ? nil : focused, panes: panes)
  }
}
