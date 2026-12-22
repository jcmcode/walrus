import Foundation

/// Which of a project's threads are unified chats. A unified chat can run on any agent (the
/// model menu switches it in place) and shows Walrus as its identity; every other thread is an
/// agent session, as before. The choice belongs to the thread, so both kinds live side by side,
/// and `WalrusConfig.unifiedByDefault` only decides which kind New Thread makes.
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
