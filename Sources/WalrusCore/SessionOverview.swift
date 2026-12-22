import Foundation

/// Which sessions the Sessions view shows: every project's, or one project's.
public enum SessionScope: Hashable, Sendable {
  case all
  case project(UUID)

  public var projectID: UUID? { if case .project(let id) = self { id } else { nil } }
  public func includes(_ project: UUID) -> Bool { projectID == nil || projectID == project }
}

/// Sessions across projects, sorted into the board's columns or one list per project.
public enum SessionOverview {
  /// Columns in the order a glance should take them: what waits on the user comes first.
  public static let columnOrder: [SessionKanbanColumn] = [.needsInput, .working, .ready, .done]

  /// Each project's own board, merged. A project keeps the order the user gave its cards;
  /// across projects there is no such order, so the most recently active come first.
  public static func columns(
    projects: [Project], threads: [ThreadInfo], matching filter: String = "",
    status: (ThreadInfo) -> ThreadStatus
  ) -> [SessionKanbanColumn: [ThreadInfo]] {
    let byProject = Dictionary(grouping: threads, by: \.projectID)
    var out: [SessionKanbanColumn: [ThreadInfo]] = [:]
    for project in projects {
      let own = (byProject[project.id] ?? []).filter { matches($0, project: project, filter: filter) }
      for (column, cards) in project.kanbanColumns(threads: own, status: status) { out[column, default: []] += cards }
    }
    if projects.count > 1 {
      for column in out.keys { out[column]?.sort(by: recentFirst) }
    }
    return out
  }

  /// How many sessions wait on the user (errors included) and how many work, from what they are
  /// doing now. Where a card was put on the board, and any filter, don't change either, so
  /// "nothing needs you" is only said when it is so.
  public static func counts(
    threads: [ThreadInfo], status: (ThreadInfo) -> ThreadStatus
  ) -> (needsYou: Int, working: Int) {
    var out = (needsYou: 0, working: 0)
    for thread in threads where !thread.archived && !thread.isHidden && !thread.isSubagent {
      switch SessionKanbanColumn.derived(for: thread, status: status(thread)) {
      case .needsInput: out.needsYou += 1
      case .working: out.working += 1
      case .ready, .done: break
      }
    }
    return out
  }

  /// One project's sessions for the list: waiting on the user, then working, then the rest,
  /// newest first within each. Archived ones are left to the board's Done column.
  public static func rows(
    in project: Project, threads: [ThreadInfo], matching filter: String = "",
    status: (ThreadInfo) -> ThreadStatus
  ) -> [ThreadInfo] {
    let rank: [SessionKanbanColumn: Int] = [.needsInput: 0, .working: 1]
    return threads
      .filter {
        $0.projectID == project.id && !$0.archived && !$0.isHidden && !$0.isSubagent
          && matches($0, project: project, filter: filter)
      }
      .map { ($0, rank[SessionKanbanColumn.derived(for: $0, status: status($0))] ?? 2) }
      .sorted { $0.1 != $1.1 ? $0.1 < $1.1 : recentFirst($0.0, $1.0) }
      .map(\.0)
  }

  /// Every word has to appear somewhere in the title, branch, agent or project name.
  public static func matches(_ thread: ThreadInfo, project: Project, filter: String) -> Bool {
    guard filter.contains(where: { !$0.isWhitespace }) else { return true }
    let text = [thread.title, thread.branch ?? "", thread.agent, project.name].joined(separator: "\n")
    return filter.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedCaseInsensitiveContains($0) }
  }

  private static func recentFirst(_ a: ThreadInfo, _ b: ThreadInfo) -> Bool {
    a.updated != b.updated ? a.updated > b.updated : a.id.uuidString < b.id.uuidString
  }
}
