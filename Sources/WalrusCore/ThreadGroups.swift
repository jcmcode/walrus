import Foundation

public struct ThreadGroup: Codable, Identifiable, Hashable, Sendable {
  public let id: UUID
  public fileprivate(set) var name: String
  public fileprivate(set) var threadIDs: Set<UUID>
  public fileprivate(set) var collapsed = false
}

public struct SidebarThreadSection: Identifiable {
  public let group: ThreadGroup?
  public let threads: [ThreadInfo]
  public var id: UUID? { group?.id }
}

extension Project {
  public func group(containing threadID: UUID) -> ThreadGroup? {
    threadGroups?.first { $0.threadIDs.contains(threadID) }
  }

  public mutating func setThreadGroupCollapsed(_ id: UUID, _ collapsed: Bool) {
    guard let index = threadGroups?.firstIndex(where: { $0.id == id }) else { return }
    threadGroups?[index].collapsed = collapsed
  }

  public mutating func removeThreadGroup(_ id: UUID) {
    threadGroups?.removeAll { $0.id == id }
    if threadGroups?.isEmpty == true { threadGroups = nil }
  }

  public func canNameThreadGroup(_ name: String, editing id: UUID?) -> Bool {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return !name.isEmpty && !(threadGroups ?? []).contains {
      $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
    }
  }

  /// The editor lists active threads. Archived members retain their group until restored.
  @discardableResult
  public mutating func saveThreadGroup(
    id: UUID?, name: String, selected: Set<UUID>, threads: [ThreadInfo]
  ) -> UUID? {
    guard canNameThreadGroup(name, editing: id) else { return nil }
    var groups = threadGroups ?? []
    let groupID = id ?? UUID()
    if id == nil {
      groups.append(ThreadGroup(id: groupID, name: "", threadIDs: []))
    }
    guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return nil }
    let eligible = Set(threads.filter(isSidebarThread).map(\.id))
    let added = selected.intersection(eligible)
    for i in groups.indices {
      groups[i].threadIDs.subtract(i == index ? eligible : added)
    }
    groups[index].threadIDs.formUnion(added)
    groups[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    threadGroups = groups
    return groupID
  }

  @discardableResult
  public mutating func moveThread(_ thread: ThreadInfo, toGroup id: UUID?) -> Bool {
    guard isSidebarThread(thread), group(containing: thread.id)?.id != id,
      id == nil || threadGroups?.contains(where: { $0.id == id }) == true
    else { return false }
    removeFromThreadGroups([thread.id])
    if let id, let index = threadGroups?.firstIndex(where: { $0.id == id }) {
      threadGroups?[index].threadIDs.insert(thread.id)
    }
    return true
  }

  /// A permanent deletion clears references even when the thread was already archived.
  public mutating func removeFromThreadGroups(_ ids: Set<UUID>) {
    guard let indices = threadGroups?.indices else { return }
    for i in indices {
      threadGroups?[i].threadIDs.subtract(ids)
    }
  }

  func isSidebarThread(_ thread: ThreadInfo) -> Bool {
    thread.projectID == id && !thread.archived && !thread.isSubagent && !thread.isHidden
  }

  /// Partition the existing sidebar order. A group-name match reveals every member.
  public func sidebarSections(ordered threads: [ThreadInfo], matching filter: String) -> [SidebarThreadSection] {
    let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
    let groups = threadGroups ?? []
    let showAll = query.isEmpty || name.localizedCaseInsensitiveContains(query)
    let membership = Dictionary(
      groups.flatMap { group in group.threadIDs.map { ($0, group.id) } },
      uniquingKeysWith: { first, _ in first })
    let buckets = Dictionary(grouping: threads, by: { membership[$0.id] })
    func section(_ group: ThreadGroup?) -> SidebarThreadSection? {
      let matchesGroup = group?.name.localizedCaseInsensitiveContains(query) == true
      var rows = buckets[group?.id] ?? []
      if !showAll && !matchesGroup {
        rows = rows.filter {
          $0.title.localizedCaseInsensitiveContains(query) || $0.agent.localizedCaseInsensitiveContains(query)
            || $0.branch?.localizedCaseInsensitiveContains(query) == true
        }
      }
      guard !rows.isEmpty || (group != nil && (showAll || matchesGroup)) else { return nil }
      return SidebarThreadSection(group: group, threads: rows)
    }
    var sections = groups.compactMap { section($0) }
    if let ungrouped = section(nil) { sections.append(ungrouped) }
    return sections
  }
}
