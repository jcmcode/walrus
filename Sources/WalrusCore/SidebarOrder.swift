import Foundation

extension Project {
  public func orderedThreads(_ threads: [ThreadInfo]) -> [ThreadInfo] {
    let active = threads.filter(isSidebarThread)
    guard let threadOrder else { return pinnedFirst(active.sorted { $0.updated > $1.updated }) }
    let ranks = Dictionary(
      threadOrder.enumerated().map { index, id in (id, index) }, uniquingKeysWith: min)
    return pinnedFirst(active.sorted { lhs, rhs in
      // Newly created threads appear above the saved order, newest first.
      let left = ranks[lhs.id] ?? -1, right = ranks[rhs.id] ?? -1
      return left == right ? lhs.created > rhs.created : left < right
    })
  }

  /// Group IDs share the saved order with thread IDs. Older orders contain only threads
  /// and show existing groups first, in creation order.
  func sidebarItemOrder(ordered threads: [ThreadInfo]) -> [UUID] {
    let current = (threadGroups ?? []).map(\.id) + threads.map(\.id)
    guard let threadOrder else { return current }
    let ranked = Set(threadOrder)
    var live = Set(current)
    return current.filter { !ranked.contains($0) } + threadOrder.filter { live.remove($0) != nil }
  }

  @discardableResult
  public mutating func moveThreadGroup(
    _ source: UUID, relativeTo target: UUID, after: Bool, threads: [ThreadInfo]
  ) -> Bool {
    guard threadGroups?.contains(where: { $0.id == source }) == true, group(containing: target) == nil || isPinned(target)
    else { return false }
    let order = sidebarItemOrder(ordered: orderedThreads(threads))
    // The pinned block holds only threads. A group dropped on it lands directly below.
    if isPinned(target) {
      threadOrder = [source] + order.filter { $0 != source }
      return true
    }
    return moveSidebarItem(source, relativeTo: target, after: after, in: order)
  }

  /// Resolve the drop against all active threads, even when a filter hides some rows.
  @discardableResult
  public mutating func moveThread(
    _ source: UUID, relativeTo target: UUID, after: Bool, threads: [ThreadInfo]
  ) -> Bool {
    guard source != target else { return false }
    let ordered = orderedThreads(threads)
    guard let sourceThread = ordered.first(where: { $0.id == source }), ordered.contains(where: { $0.id == target })
    else { return false }
    // A drop inside the pinned block pins the thread there and leaves its group alone.
    if isPinned(target) { return pin(source, relativeTo: target, after: after) }
    // A pinned member dropped on a loose row only leaves the block. It returns to its group
    // at its saved place, as Unpin does; leaving the group is a second, visible move.
    if isPinned(source), group(containing: source) != nil, group(containing: target) == nil {
      unpin([source])
      return true
    }
    guard moveSidebarItem(source, relativeTo: target, after: after, in: sidebarItemOrder(ordered: ordered))
    else { return false }
    // Dragging a pinned thread down into the list is how it leaves the block.
    unpin([source])
    moveThread(sourceThread, toGroup: group(containing: target)?.id)
    return true
  }

  private mutating func moveSidebarItem(_ source: UUID, relativeTo target: UUID, after: Bool, in order: [UUID]) -> Bool {
    var moved = order.filter { $0 != source }
    guard let targetIndex = moved.firstIndex(of: target) else { return false }
    moved.insert(source, at: after ? targetIndex + 1 : targetIndex)
    threadOrder = moved
    return true
  }
}
