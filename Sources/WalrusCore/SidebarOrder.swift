import Foundation

extension Project {
  public func orderedThreads(_ threads: [ThreadInfo]) -> [ThreadInfo] {
    let active = threads.filter(isSidebarThread)
    guard let threadOrder else { return active.sorted { $0.updated > $1.updated } }
    let ranks = Dictionary(
      threadOrder.enumerated().map { index, id in (id, index) }, uniquingKeysWith: min)
    return active.sorted { lhs, rhs in
      // Newly created threads appear above the saved order, newest first.
      let left = ranks[lhs.id] ?? -1, right = ranks[rhs.id] ?? -1
      return left == right ? lhs.created > rhs.created : left < right
    }
  }

  /// Resolve the drop against all active threads, even when a filter hides some rows.
  @discardableResult
  public mutating func moveThread(
    _ source: UUID, relativeTo target: UUID, after: Bool, threads: [ThreadInfo]
  ) -> Bool {
    guard source != target else { return false }
    let ordered = orderedThreads(threads)
    guard let sourceThread = ordered.first(where: { $0.id == source }) else { return false }
    let current = ordered.map(\.id)
    var moved = current.filter { $0 != source }
    guard let targetIndex = moved.firstIndex(of: target) else { return false }
    moved.insert(source, at: after ? targetIndex + 1 : targetIndex)
    moveThread(sourceThread, toGroup: group(containing: target)?.id)
    threadOrder = moved
    return true
  }
}
