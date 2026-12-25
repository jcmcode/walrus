import Foundation

/// Store chat kind per thread so changing unifiedByDefault affects only new threads. Unified chats
/// keep Walrus identity across agent switches.
extension Project {
  public func isUnified(_ id: UUID) -> Bool { unifiedThreads?.contains(id) == true }

  /// Subagents and hidden helpers are always agent sessions: they were started on one agent
  /// for one job. Returns whether anything changed.
  @discardableResult
  public mutating func setUnified(_ thread: ThreadInfo, _ unified: Bool) -> Bool {
    guard thread.projectID == id, !thread.isSubagent, !thread.isHidden, isUnified(thread.id) != unified
    else { return false }
    if unified {
      unifiedThreads = (unifiedThreads ?? []) + [thread.id]
    } else {
      forgetUnified([thread.id])
    }
    return true
  }

  /// A permanent deletion forgets the thread here too.
  public mutating func forgetUnified(_ ids: Set<UUID>) {
    unifiedThreads?.removeAll(where: ids.contains)
    if unifiedThreads?.isEmpty == true { unifiedThreads = nil }
  }
}
