import Foundation

public enum SessionKanbanColumn: String, CaseIterable, Codable, Hashable, Sendable {
  case ready, working, needsInput, done

  public static func derived(for thread: ThreadInfo, status: ThreadStatus) -> Self {
    if thread.archived { return .done }
    switch status {
    case .idle: return .ready
    case .starting, .working: return .working
    case .needsInput, .error: return .needsInput
    }
  }
}

/// One shared order preserves an automatic card's rank as it travels between columns.
/// Column overrides are independent so reordering an automatic card keeps it automatic.
public struct SessionKanban: Codable, Hashable, Sendable {
  public fileprivate(set) var overrides: [UUID: SessionKanbanColumn] = [:]
  fileprivate var order: [UUID] = []

  fileprivate var isEmpty: Bool { overrides.isEmpty && order.isEmpty }
}

extension Project {
  private func includesInKanban(_ thread: ThreadInfo) -> Bool {
    thread.projectID == id && !thread.isHidden && !thread.isSubagent
  }

  public func kanbanColumns(
    threads: [ThreadInfo], status: (ThreadInfo) -> ThreadStatus
  ) -> [SessionKanbanColumn: [ThreadInfo]] {
    kanbanColumns(ordered: kanbanThreads(threads), status: status)
  }

  /// A missing anchor means append. A stale anchor or a card in another project cannot change the board.
  /// Use the column at drag start so an intervening status change cannot turn a reorder into a pin.
  public mutating func moveKanbanThread(
    _ id: UUID, from source: SessionKanbanColumn, to column: SessionKanbanColumn, before anchor: UUID? = nil,
    threads: [ThreadInfo], status: (ThreadInfo) -> ThreadStatus
  ) {
    let ordered = kanbanThreads(threads)
    guard let thread = ordered.first(where: { $0.id == id }) else { return }
    let board = kanbanColumns(ordered: ordered, status: status)
    let destination = (board[column] ?? []).map(\.id)
    let crossesColumns = source != column
    guard crossesColumns || destination.contains(id) else { return }
    if anchor == id {
      if crossesColumns && destination.contains(id) { pinKanbanThread(thread, to: column) }
      return
    }
    var visible = destination.filter { $0 != id }
    let index: Int
    if let anchor {
      guard let position = visible.firstIndex(of: anchor) else { return }
      index = position
    } else {
      index = visible.count
    }
    visible.insert(id, at: index)

    var placement = kanban ?? SessionKanban()
    if crossesColumns { placement.overrides[id] = column }
    if visible != destination {
      var order = ordered.map(\.id).filter { $0 != id }
      if let anchor, let position = order.firstIndex(of: anchor) {
        order.insert(id, at: position)
      } else if let last = destination.last(where: { $0 != id }), let position = order.firstIndex(of: last) {
        order.insert(id, at: position + 1)
      } else {
        order.append(id)
      }
      placement.order = order
    }
    kanban = placement.isEmpty ? nil : placement
  }

  public mutating func pinKanbanThread(_ thread: ThreadInfo, to column: SessionKanbanColumn) {
    guard includesInKanban(thread) else { return }
    var placement = kanban ?? SessionKanban()
    placement.overrides[thread.id] = column
    kanban = placement
  }

  public mutating func followKanbanStatus(_ id: UUID) {
    kanban?.overrides[id] = nil
    if kanban?.isEmpty == true { kanban = nil }
  }

  public mutating func removeFromKanban(_ ids: Set<UUID>) {
    guard kanban != nil else { return }
    kanban?.order.removeAll { ids.contains($0) }
    for id in ids { kanban?.overrides[id] = nil }
    if kanban?.isEmpty == true { kanban = nil }
  }

  private func kanbanThreads(_ threads: [ThreadInfo]) -> [ThreadInfo] {
    let ranks = Dictionary(
      (kanban?.order ?? []).enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
    var seen: Set<UUID> = []
    return threads.filter { includesInKanban($0) && seen.insert($0.id).inserted }.sorted { lhs, rhs in
      let left = ranks[lhs.id] ?? Int.max, right = ranks[rhs.id] ?? Int.max
      if left != right { return left < right }
      if lhs.updated != rhs.updated { return lhs.updated > rhs.updated }
      return lhs.id.uuidString < rhs.id.uuidString
    }
  }

  private func kanbanColumns(
    ordered: [ThreadInfo], status: (ThreadInfo) -> ThreadStatus
  ) -> [SessionKanbanColumn: [ThreadInfo]] {
    Dictionary(grouping: ordered) { thread in
      if let column = kanban?.overrides[thread.id] { return column }
      return SessionKanbanColumn.derived(for: thread, status: thread.archived ? .idle : status(thread))
    }
  }
}
