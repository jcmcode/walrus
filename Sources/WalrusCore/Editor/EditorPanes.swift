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
    let wasEven = isEven
    let new = Pane(id: UUID(), tabs: tab.map { [$0] } ?? [], selected: tab)
    contents[new.id] = new
    root = root.splitting(pane, with: .pane(new.id), at: edge)
    focused = new.id
    if wasEven { even() }
    return new.id
  }

  /// Move `tab` to another pane, or with an `edge` to a new one there.
  @discardableResult
  package mutating func move(_ tab: UUID, from: UUID, to: UUID, edge: PaneEdge? = nil) -> Bool {
    guard contents[from]?.tabs.contains(tab) == true, contents[to] != nil else { return false }
    var to = to
    if let edge {
      // Its only tab beside itself would close the pane it splits off from.
      guard from != to || contents[from]!.tabs.count > 1, let new = split(to, edge) else { return false }
      to = new
    }
    guard from != to else { return false }
    if contents[to]!.tabs.contains(tab) == false { contents[to]!.tabs.append(tab) }
    select(tab, in: to)
    close(tab, in: from)
    focused = to
    return true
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
