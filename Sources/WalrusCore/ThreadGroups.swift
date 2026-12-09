import Foundation

public struct ThreadGroup: Codable, Identifiable, Hashable, Sendable {
  public let id: UUID
  public fileprivate(set) var name: String
  public fileprivate(set) var threadIDs: Set<UUID>
  public fileprivate(set) var collapsed = false
  fileprivate var color: String?

  /// Older groups have no saved tint. Their IDs keep the band recognizable across edits and launches.
  public var colorKey: String { color ?? ProjectColors.key(for: id) }
}

public struct SidebarThreadSection: Identifiable {
  public let group: ThreadGroup?
  public let threads: [ThreadInfo]
  public let id: UUID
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
    threadOrder?.removeAll { $0 == id }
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
    id: UUID?, name: String, selected: Set<UUID>, threads: [ThreadInfo], at anchor: UUID? = nil
  ) -> UUID? {
    guard canNameThreadGroup(name, editing: id) else { return nil }
    var groups = threadGroups ?? []
    let groupID = id ?? UUID()
    if id == nil {
      let color = groups.isEmpty ? ProjectColors.key(for: self) : ProjectColors.next(usedKeys: groups.map(\.colorKey))
      groups.append(ThreadGroup(id: groupID, name: "", threadIDs: [], color: color))
    }
    guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return nil }
    let eligible = Set(threads.filter(isSidebarThread).map(\.id))
    let added = selected.intersection(eligible)
    for i in groups.indices {
      groups[i].threadIDs.subtract(i == index ? eligible : added)
    }
    groups[index].threadIDs.formUnion(added)
    groups[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if id == nil, let anchor, eligible.contains(anchor), group(containing: anchor) == nil {
      var order = sidebarItemOrder(ordered: orderedThreads(threads))
      if let position = order.firstIndex(of: anchor) {
        order.insert(groupID, at: position)
        threadOrder = order
      }
    }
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

  /// A drop on a group's bubble. A pinned thread shows in the block whatever its group, so
  /// it also leaves the block: otherwise the drop would change nothing the user can see.
  @discardableResult
  public mutating func dropThread(_ thread: ThreadInfo, onGroup id: UUID) -> Bool {
    guard isSidebarThread(thread), threadGroups?.contains(where: { $0.id == id }) == true else { return false }
    let wasPinned = isPinned(thread.id)
    guard moveThread(thread, toGroup: id) || wasPinned else { return false }
    unpin([thread.id])
    return true
  }

  /// Whether dropping a thread on the middle of this loose row can start a group. A pinned
  /// member is a loose row that already has a group, so the drop is a plain move instead.
  public func canStartGroup(onto target: UUID) -> Bool { group(containing: target) == nil }

  /// Merge the picker selection with current membership because threads can change while the sheet is open.
  public mutating func addThreads(_ selected: Set<UUID>, toGroup id: UUID, threads: [ThreadInfo]) {
    guard let group = threadGroups?.first(where: { $0.id == id }) else { return }
    saveThreadGroup(id: id, name: group.name, selected: group.threadIDs.union(selected), threads: threads)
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

  /// A drop seeds the naming sheet. Membership changes only when the user saves it.
  public func newGroupMembers(dragging source: UUID, onto target: UUID?, threads: [ThreadInfo]) -> Set<UUID>? {
    let eligible = threads.filter(isSidebarThread)
    guard eligible.contains(where: { $0.id == source }) else { return nil }
    guard let target else { return [source] }
    guard source != target, group(containing: target) == nil, eligible.contains(where: { $0.id == target })
    else { return nil }
    return [source, target]
  }

  /// Partition the existing sidebar order. A group-name match reveals every member.
  /// Pinned threads come first as loose rows, lifted out of their groups: a collapsed
  /// group must not hide a thread the user pinned to keep in view.
  public func sidebarSections(ordered threads: [ThreadInfo], matching filter: String) -> [SidebarThreadSection] {
    let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
    let groups = threadGroups ?? []
    let showAll = query.isEmpty || name.localizedCaseInsensitiveContains(query)
    func matching(_ rows: [ThreadInfo]) -> [ThreadInfo] {
      if showAll { return rows }
      return rows.filter { $0.matchesSidebarFilter(query) }
    }
    let (pinned, threads) = splitPinned(threads)
    let pinnedSections = pinned.filter { thread in
      showAll || thread.matchesSidebarFilter(query)
        || group(containing: thread.id)?.name.localizedCaseInsensitiveContains(query) == true
    }.map { SidebarThreadSection(group: nil, threads: [$0], id: $0.id) }
    // Ungrouped projects already have their final row order.
    if groups.isEmpty {
      return pinnedSections + matching(threads).map { SidebarThreadSection(group: nil, threads: [$0], id: $0.id) }
    }
    let membership = Dictionary(
      groups.flatMap { group in group.threadIDs.map { ($0, group.id) } },
      uniquingKeysWith: { first, _ in first })
    let buckets = Dictionary(grouping: threads, by: { membership[$0.id] })
    var sections: [UUID: SidebarThreadSection] = [:]
    for group in groups {
      let rows = buckets[group.id] ?? []
      let groupMatch = group.name.localizedCaseInsensitiveContains(query)
      let visible = groupMatch ? rows : matching(rows)
      if !visible.isEmpty || showAll || groupMatch {
        sections[group.id] = SidebarThreadSection(group: group, threads: visible, id: group.id)
      }
    }
    for thread in matching(buckets[nil] ?? []) {
      sections[thread.id] = SidebarThreadSection(group: nil, threads: [thread], id: thread.id)
    }
    return pinnedSections + sidebarItemOrder(ordered: threads).compactMap { sections[$0] }
  }
}
