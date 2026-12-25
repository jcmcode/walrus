import Foundation

/// Every project's open threads as one list: the sidebar's Threads tab.
public enum ThreadList {
  /// Open threads, the most recently active first whichever project they are in. Archived,
  /// hidden (planner, Status) and subagent threads are left out, as in a project's own list.
  public static func recent(
    _ threads: [ThreadInfo], projects: [Project], matching filter: String = ""
  ) -> [ThreadInfo] {
    let words = filter.split(whereSeparator: \.isWhitespace)
    let byID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    return threads
      .filter { thread in
        guard isOpen(thread), let project = byID[thread.projectID] else { return false }
        return matches(thread, project: project, words: words)
      }
      // The id breaks ties, so threads touched in the same moment don't trade places.
      .sorted { $0.updated != $1.updated ? $0.updated > $1.updated : $0.id.uuidString < $1.id.uuidString }
  }

  /// How many of the listed threads wait on the user, errors included.
  public static func needingYou(
    _ threads: [ThreadInfo], projects: [Project], status: (ThreadInfo) -> ThreadStatus
  ) -> Int {
    let known = Set(projects.map(\.id))
    return threads.filter { thread in
      guard isOpen(thread), known.contains(thread.projectID) else { return false }
      let status = status(thread)
      return status == .needsInput || status == .error
    }.count
  }

  /// Every word has to appear somewhere in the title, branch, agent or project name.
  public static func matches(_ thread: ThreadInfo, project: Project, filter: String) -> Bool {
    matches(thread, project: project, words: filter.split(whereSeparator: \.isWhitespace))
  }

  private static func matches(_ thread: ThreadInfo, project: Project, words: [Substring]) -> Bool {
    guard !words.isEmpty else { return true }
    let text = [thread.title, thread.branch ?? "", thread.agent, project.name].joined(separator: "\n")
    return words.allSatisfy { text.localizedCaseInsensitiveContains($0) }
  }

  private static func isOpen(_ thread: ThreadInfo) -> Bool {
    !thread.archived && !thread.isHidden && !thread.isSubagent
  }
}
