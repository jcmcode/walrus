import Foundation

/// Pinned threads form a block at the top of a project's sidebar list. The block has its own
/// order (`Project.pinnedThreads`), separate from `threadOrder`, so unpinning returns a thread
/// to where it was. An archived thread keeps its pin for when it is restored.
extension Project {
  public func isPinned(_ id: UUID) -> Bool { pinnedThreads?.contains(id) == true }

  /// New pins join the end of the block.
  @discardableResult
  public mutating func setPinned(_ thread: ThreadInfo, _ pinned: Bool) -> Bool {
    guard isSidebarThread(thread), isPinned(thread.id) != pinned else { return false }
    if pinned { pinnedThreads = (pinnedThreads ?? []) + [thread.id] } else { unpin([thread.id]) }
    return true
  }

  /// A permanent deletion clears the pin. Also how a thread leaves the block.
  public mutating func unpin(_ ids: Set<UUID>) {
    pinnedThreads?.removeAll(where: ids.contains)
    if pinnedThreads?.isEmpty == true { pinnedThreads = nil }
  }

  mutating func pin(_ source: UUID, relativeTo target: UUID, after: Bool) -> Bool {
    var pins = (pinnedThreads ?? []).filter { $0 != source }
    guard let index = pins.firstIndex(of: target) else { return false }
    pins.insert(source, at: after ? index + 1 : index)
    pinnedThreads = pins
    return true
  }

  /// Pinned rows in block order, then the rest in the order given.
  func splitPinned(_ threads: [ThreadInfo]) -> (pinned: [ThreadInfo], rest: [ThreadInfo]) {
    guard let pinnedThreads, !pinnedThreads.isEmpty else { return ([], threads) }
    let ranks = Dictionary(pinnedThreads.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
    var pinned: [(Int, ThreadInfo)] = []
    var rest: [ThreadInfo] = []
    for thread in threads {
      if let rank = ranks[thread.id] { pinned.append((rank, thread)) } else { rest.append(thread) }
    }
    return (pinned.sorted { $0.0 < $1.0 }.map(\.1), rest)
  }

  func pinnedFirst(_ threads: [ThreadInfo]) -> [ThreadInfo] {
    let split = splitPinned(threads)
    return split.pinned + split.rest
  }
}

extension ThreadInfo {
  /// The sidebar filter's per-thread rule, shared by open and archived rows.
  package func matchesSidebarFilter(_ query: String) -> Bool {
    title.localizedCaseInsensitiveContains(query) || agent.localizedCaseInsensitiveContains(query)
      || branch?.localizedCaseInsensitiveContains(query) == true
  }
}
