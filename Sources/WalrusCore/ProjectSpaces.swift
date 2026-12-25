import Foundation

/// Background layouts and sessions persist. Each layout may contain only its project's threads and
/// non-thread panes.
public struct ProjectSpaces: Equatable, Sendable {
  public private(set) var active: UUID?
  public private(set) var layouts: [UUID: WorkspaceLayout]

  public init(active: UUID? = nil, layouts: [UUID: WorkspaceLayout] = [:]) {
    self.active = active
    self.layouts = layouts
  }

  /// The active project's layout (empty when no project is active).
  public var current: WorkspaceLayout {
    get { active.flatMap { layouts[$0] } ?? WorkspaceLayout() }
    set { if let active { layouts[active] = newValue } }
  }

  public func layout(for project: UUID) -> WorkspaceLayout { layouts[project] ?? WorkspaceLayout() }

  /// Include stashed companions when deciding which terminals remain reachable.
  public var allPaneIDs: Set<UUID> { Set(layouts.values.flatMap { $0.threadIDs + $0.stashedIDs }) }

  /// Make `project` active. An empty layout opens `fallback` (e.g. its most recent thread).
  public mutating func activate(_ project: UUID, fallback: UUID? = nil) {
    active = project
    if layouts[project]?.root == nil, let fallback {
      layouts[project, default: WorkspaceLayout()].open(fallback)
    }
  }

  /// Open `thread` in its own project's space, switching to that project first.
  public mutating func open(_ thread: UUID, in project: UUID) {
    active = project
    layouts[project, default: WorkspaceLayout()].open(thread)
  }

  public mutating func open(_ thread: UUID, in project: UUID, replacing target: UUID?) {
    active = project
    layouts[project, default: WorkspaceLayout()].open(thread, replacing: target)
  }

  /// Refuse cross-project splits and swaps.
  @discardableResult
  public mutating func place(
    _ thread: UUID, of project: UUID, beside target: UUID, edge: PaneEdge?,
    ownerRelated: (_ target: UUID, _ owner: UUID) -> Bool = { _, _ in false }
  ) -> Bool {
    guard project == active else { return false }
    return layouts[project]?.place(thread, beside: target, edge: edge, ownerRelated: ownerRelated) ?? false
  }

  /// Refuse cross-project docking.
  public mutating func placeAtEdge(
    _ thread: UUID, of project: UUID, edge: PaneEdge,
    ownerRelated: (_ pane: UUID, _ owner: UUID) -> Bool = { _, _ in false }
  ) -> Bool {
    guard project == active else { return false }
    return layouts[project]?.placeAtEdge(thread, edge: edge, ownerRelated: ownerRelated) ?? false
  }

  /// Dock automatic panes without changing project or focus. Owned companions hide with their
  /// thread.
  public mutating func dock(
    _ pane: UUID, in project: UUID, beside target: UUID?, edge: PaneEdge = .trailing, owner: UUID? = nil
  ) {
    layouts[project, default: WorkspaceLayout()].dock(pane, beside: target, edge: edge, owner: owner)
  }

  /// Stash companions until their owner is visible.
  @discardableResult
  public mutating func attach(
    _ pane: UUID, to owner: UUID, in project: UUID, edge: PaneEdge = .trailing, focus: Bool = true
  ) -> Bool {
    layouts[project, default: WorkspaceLayout()].attach(pane, to: owner, edge: edge, focus: focus)
  }

  /// Queue hidden companions without disturbing visible panes.
  @discardableResult
  public mutating func stashCompanion(_ pane: UUID, for owner: UUID, in project: UUID) -> Bool {
    layouts[project, default: WorkspaceLayout()].stashCompanion(pane, for: owner)
  }

  /// Make a visible companion standalone, in whichever layout shows it.
  @discardableResult
  public mutating func detach(_ pane: UUID) -> Bool {
    for (pid, var layout) in layouts where layout.detach(pane) {
      layouts[pid] = layout
      return true
    }
    return false
  }

  /// The thread `pane` belongs to, in whichever layout records it.
  public func owner(of pane: UUID) -> UUID? {
    layouts.values.lazy.compactMap { $0.owner(of: pane) }.first
  }

  /// Return orphaned stashed companions for disposal.
  @discardableResult
  public mutating func forget(_ pane: UUID) -> [UUID] {
    var orphaned: [UUID] = []
    for (pid, var layout) in layouts {
      orphaned += layout.forget(pane)
      layouts[pid] = layout.isEmpty ? nil : layout
    }
    return orphaned
  }

  /// Retain empty layouts that still own stashed companions.
  public mutating func remove(thread: UUID) {
    for (pid, var layout) in layouts where layout.threadIDs.contains(thread) {
      layout.remove(thread)
      layouts[pid] = layout.isEmpty ? nil : layout
    }
  }

  /// Refill only after visible removal. Background archival or helper completion must preserve empty
  /// workspaces.
  public mutating func remove(thread: ThreadInfo, fallback: () -> UUID?) {
    let shown = current.threadIDs.contains(thread.id)
    remove(thread: thread.id)
    guard shown, !thread.isHidden, active == thread.projectID, current.root == nil, let next = fallback() else { return }
    activate(thread.projectID, fallback: next)
  }

  /// Choose the next surviving neighbor in pre-removal order, falling back to the previous one.
  public mutating func removeProject(_ id: UUID, order: [UUID]) {
    layouts[id] = nil
    guard active == id else { return }
    if let i = order.firstIndex(of: id) {
      let rest = order.filter { $0 != id }
      active = rest.isEmpty ? nil : rest[min(i, rest.count - 1)]
    } else {
      active = order.first { $0 != id }
    }
  }

  /// The project `offset` steps from `current` in `order`, wrapping around.
  public static func cycle(from current: UUID?, order: [UUID], by offset: Int) -> UUID? {
    guard !order.isEmpty else { return nil }
    guard let current, let i = order.firstIndex(of: current) else {
      return offset >= 0 ? order.first : order.last
    }
    let n = order.count
    return order[((i + offset) % n + n) % n]
  }

  // MARK: Persistence

  /// Split legacy workspace by project, preserving sizes, arrangement and active pane's project.
  /// Keep only live project threads and approved extra panes. Reopen the most recent thread in empty
  /// layouts unless leftEmpty records deliberate closure.
  public static func restore(
    from state: AppState, extra: [UUID: Set<UUID>] = [:], leftEmpty: Set<UUID> = []
  ) -> ProjectSpaces {
    let projectIDs = state.projects.map(\.id)
    let knownProjects = Set(projectIDs)
    let eligible = state.threads.filter {
      !$0.archived && !$0.isSubagent && !$0.isHidden && knownProjects.contains($0.projectID)
    }
    let byProject = Dictionary(grouping: eligible, by: \.projectID)
    var saved: [UUID: WorkspaceLayout] = [:]
    var active = state.activeProject
    if let spaces = state.workspaces {
      for (key, layout) in spaces { if let id = UUID(uuidString: key) { saved[id] = layout } }
    } else if let legacy = state.workspace {
      let projectOf = Dictionary(eligible.map { ($0.id, $0.projectID) }, uniquingKeysWith: { a, _ in a })
      for pid in projectIDs { saved[pid] = legacy.filtered { projectOf[$0] == pid } }
      if active == nil, let a = legacy.active { active = projectOf[a] }
    }
    var spaces = ProjectSpaces()
    for pid in projectIDs {
      let mine = byProject[pid] ?? []
      var layout = saved[pid] ?? WorkspaceLayout()
      layout.restore(available: Set(mine.map(\.id)).union(extra[pid] ?? []), fallback: leftEmpty.contains(pid) ? nil : mine.max { $0.updated < $1.updated }?.id)
      if !layout.isEmpty { spaces.layouts[pid] = layout }
    }
    if let a = active, projectIDs.contains(a) {
      spaces.active = a
    } else {
      spaces.active = eligible.max { $0.updated < $1.updated }?.projectID ?? projectIDs.first
    }
    return spaces
  }

  /// Mirror the active layout to workspace for older builds.
  public func save(into state: inout AppState) {
    state.workspaces = Dictionary(uniqueKeysWithValues: layouts.map { ($0.key.uuidString, $0.value) })
    state.activeProject = active
    state.workspace = current.root == nil ? nil : current
  }
}

public struct ProjectActivity: Equatable, Sendable {
  public var running = 0
  public var needsInput = 0
  public var unread = 0

  public init(running: Int = 0, needsInput: Int = 0, unread: Int = 0) {
    self.running = running
    self.needsInput = needsInput
    self.unread = unread
  }

  public var isQuiet: Bool { running == 0 && needsInput == 0 && unread == 0 }

  /// Nil state means no live session.
  public static func summarize(
    threads: [ThreadInfo], state: (UUID) -> (busy: Bool, status: ThreadStatus)?,
    notifications: NotificationFeed
  ) -> [UUID: ProjectActivity] {
    var out: [UUID: ProjectActivity] = [:]
    var projectOf: [UUID: UUID] = [:]
    for t in threads where !t.isHidden {
      projectOf[t.id] = t.projectID
      guard !t.archived, let s = state(t.id) else { continue }
      if s.busy { out[t.projectID, default: ProjectActivity()].running += 1 }
      if s.status == .needsInput { out[t.projectID, default: ProjectActivity()].needsInput += 1 }
    }
    for n in notifications.items where !n.read {
      if let tid = n.threadID, let pid = projectOf[tid] { out[pid, default: ProjectActivity()].unread += 1 }
    }
    return out.filter { !$0.value.isQuiet }
  }
}

/// A small palette of project accents, auto-assigned and editable per project.
public enum ProjectColors {
  public static let keys = ["blue", "green", "amber", "purple", "pink", "teal", "orange", "red"]

  /// The project's accent: its chosen key, else one derived from its id (stable).
  public static func key(for project: Project) -> String {
    if let c = project.color, keys.contains(c) { return c }
    return key(for: project.id)
  }

  static func key(for id: UUID) -> String {
    let sum = withUnsafeBytes(of: id.uuid) { $0.reduce(0) { $0 + Int($1) } }
    return keys[sum % keys.count]
  }

  /// The least-used accent among `projects` (palette order breaks ties).
  public static func next(for projects: [Project]) -> String {
    next(usedKeys: projects.map { key(for: $0) })
  }

  static func next(usedKeys: [String]) -> String {
    var used: [String: Int] = [:]
    for key in usedKeys { used[key, default: 0] += 1 }
    return keys.min { (used[$0] ?? 0) < (used[$1] ?? 0) } ?? keys[0]
  }
}

extension Project {
  /// Project defaults precede optional local and global recall, then explicit global defaults.
  /// Installed agents may replace the factory fallback.
  public func preferredAgent(
    enabled: [String],
    globalLast: String?,
    globalDefault: String?,
    rememberLast: Bool = true,
    available: Set<String>? = nil,
    globalDefaultIsExplicit: Bool = true
  ) -> String? {
    var explicit: [String?] = [defaultAgent]
    if rememberLast {
      explicit += [lastAgent, globalLast]
    }
    if globalDefaultIsExplicit { explicit.append(globalDefault) }
    for candidate in explicit.compactMap({ $0 }) where enabled.contains(candidate) {
      return candidate
    }
    let fallback = globalDefault.flatMap { enabled.contains($0) ? $0 : nil }
    if let available {
      if let fallback, available.contains(fallback) { return fallback }
      if let firstReady = enabled.first(where: { available.contains($0) }) { return firstReady }
    }
    return fallback ?? enabled.first
  }
}
