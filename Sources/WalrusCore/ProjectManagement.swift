import Foundation

/// What removing a project takes with it, for the confirmation. Removal forgets every record
/// of the project (`ThreadDeletion(removingProject:)`) but never touches a checkout, so the
/// message has to say both.
public struct ProjectRemovalSummary: Equatable, Sendable {
  /// Threads the user can see in the sidebar, archived ones included.
  public var threads = 0
  public var archived = 0
  public var subagents = 0
  /// Agents with a turn in flight or waiting on the user. Idle sessions are stopped too,
  /// but only these lose work in progress.
  public var running = 0
  /// Distinct worktree checkouts the project's threads were using.
  public var worktrees = 0
  public var rambles = 0
  /// The project itself is on a device.
  public var isRemote = false
  /// Threads working on a device, whose worktrees there stay too.
  public var onDevices = 0

  public init(project: Project, threads all: [ThreadInfo], rambles: Int = 0, isRunning: (ThreadInfo) -> Bool) {
    var paths: Set<String> = []
    isRemote = project.isRemote
    for thread in all where thread.projectID == project.id {
      if isRunning(thread) { running += 1 }
      if thread.isWorktree { paths.insert(thread.effectiveWorktreePath) }
      if thread.isRemote, !project.isRemote { onDevices += 1 }
      guard !thread.isHidden else { continue }
      if thread.isSubagent {
        subagents += 1
      } else {
        threads += 1
        if thread.archived { archived += 1 }
      }
    }
    worktrees = paths.count
    self.rambles = rambles
  }

  public var message: String {
    func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }
    var parts: [String] = []
    var removed: [String] = []
    if threads > 0 { removed.append(count(threads, "thread") + (archived > 0 ? " (\(archived) archived)" : "")) }
    if subagents > 0 { removed.append(count(subagents, "subagent session")) }
    if removed.isEmpty {
      parts.append("This removes the project from Walrus. It has no threads.")
    } else {
      let several = threads + subagents > 1
      parts.append(
        "This removes the project from Walrus with \(removed.joined(separator: " and ")), "
          + "\(several ? "their transcripts" : "its transcript") and terminal sessions.")
    }
    // Everything saved on the project record, plus what `AppModel.removeProject` drops beside it.
    parts.append(
      isRemote
        ? "Its Status report and settings, sidebar groups and pins, board and pane layout go with it."
        : "Its Status report and settings, sidebar groups and pins, board, pane layout, worktree setup and cached "
          + "GitHub data go with it.")
    if rambles > 0 { parts.append("\(count(rambles, "ramble")) \(rambles == 1 ? "is" : "are") removed too.") }
    if running > 0 { parts.append("\(count(running, "running agent")) \(running == 1 ? "is" : "are") stopped.") }
    if isRemote { return (parts + ["The folder on the device isn’t touched."]).joined(separator: " ") }
    if onDevices > 0 { parts.append("Its copies on devices, and the worktrees and branches there, stay too.") }
    parts.append(
      worktrees > 0
        ? "The project folder and \(count(worktrees, "worktree")) stay on disk, with their branches and files."
        : "The project folder stays on disk.")
    return parts.joined(separator: " ")
  }
}

extension Project {
  /// A display name only: nothing on disk or in a session is keyed by it.
  public static func cleanName(_ name: String) -> String? {
    let name = name.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    return name.isEmpty ? nil : name
  }

  /// The list after moving `id` by `offset` places (clamped), or nil when it would not move.
  public static func moving(_ id: UUID, by offset: Int, in projects: [Project]) -> [Project]? {
    guard let from = projects.firstIndex(where: { $0.id == id }) else { return nil }
    let to = min(max(0, from + offset), projects.count - 1)
    guard to != from else { return nil }
    var moved = projects
    moved.insert(moved.remove(at: from), at: to)
    return moved
  }

  /// Remember the New Thread sheet's picks for `agent`. All defaults forgets the entry.
  public mutating func rememberLaunch(_ launch: ThreadLaunchOptions, for agent: String) {
    guard !agent.isEmpty else { return }
    var all = lastLaunch ?? [:]
    all[agent] = launch.isDefault ? nil : launch
    lastLaunch = all.isEmpty ? nil : all
  }
}

/// A branch for a new worktree when the user left the name empty.
public enum NewThreadBranch {
  /// Slug of the first message's first line, made distinct from `existing` branches: Git
  /// would otherwise check out a same-named branch that belongs to other work.
  /// A message with nothing a branch name can use (CJK, emoji) takes `thread-<fallbackID>`,
  /// so the sheet can still create the worktree. An empty message has no branch.
  public static func derived(from message: String, existing: [String], fallbackID: String = "") -> String? {
    let line = message.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    var base = GitHubAssignImpl.slug(line)
    if base.isEmpty, !line.trimmingCharacters(in: .whitespaces).isEmpty {
      let id = GitHubAssignImpl.slug(fallbackID)
      if !id.isEmpty { base = "thread-\(id)" }
    }
    guard !base.isEmpty else { return nil }
    let taken = Set(existing)
    guard taken.contains(base) else { return base }
    return (2...).lazy.map { "\(base)-\($0)" }.first { !taken.contains($0) }
  }
}

public enum ArchivedThreads {
  /// Which of the threads a Delete All Archived confirmation listed may still go. The dialog
  /// can stay open while a thread is restored, so the answer comes from the current index.
  public static func stillDeletable(_ ids: [UUID], in threads: [ThreadInfo]) -> [ThreadInfo] {
    let listed = Set(ids)
    return threads.filter { listed.contains($0.id) && $0.archived && !$0.isHidden }
  }

  /// Archived threads the sidebar filter reveals: by the thread's own text or its project's name.
  public static func matching(_ archived: [ThreadInfo], filter: String, projects: [Project]) -> [ThreadInfo] {
    let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else { return archived }
    let named = Set(projects.filter { $0.name.localizedCaseInsensitiveContains(query) }.map(\.id))
    return archived.filter { named.contains($0.projectID) || $0.matchesSidebarFilter(query) }
  }
}

extension ThreadDeletion {
  /// For chats whose subagents' worktrees went earlier: their branches are all that is left.
  public static let subagentBranchNote = "Subagent branches are deleted too, unless they have unmerged work."

  /// One confirmation for many threads, with the same promises about worktrees as a single delete.
  /// `missingWorktrees` are threads whose checkout is already gone (`AppModel.missingWorktrees`,
  /// read from disk off the main thread): there is no folder left to remove, so they aren't
  /// counted. `worktrees()` still lists them, so deleting drops their recreate notes.
  public func bulkMessage(count: Int, missingWorktrees: Set<UUID> = []) -> String {
    let noun = count == 1 ? "1 archived thread" : "\(count) archived threads"
    let all = worktrees()
    let targets = all.filter { !missingWorktrees.contains($0.id) }
    guard !targets.isEmpty else {
      return "This removes \(noun), \(count == 1 ? "its transcript" : "their transcripts") and terminal sessions."
        + (all.contains(where: \.isSubagent) ? " " + Self.subagentBranchNote : "")
    }
    let own = targets.filter { !$0.isSubagent }.count
    let subagents = targets.count - own
    var text =
      "This removes \(noun), \(count == 1 ? "its transcript" : "their transcripts"), terminal sessions and "
      + "\(targets.count == 1 ? "1 worktree" : "\(targets.count) worktrees"). "
    if own > 0 {
      text +=
        "\(own == 1 ? "The thread’s branch is" : "The threads’ branches are") kept. Staged changes, working edits "
        + "and untracked files are saved to a walrus-wt-delete branch. "
    }
    if subagents > 0 {
      text +=
        "\(subagents) subagent worktree\(subagents == 1 ? "" : "s") \(subagents == 1 ? "is" : "are") "
        + "removed too: uncommitted work is saved to a walrus-wt-delete branch, and a subagent’s branch is deleted unless it has unmerged work. "
    }
    return text + "Ignored untracked files are deleted with a removed worktree."
  }
}
