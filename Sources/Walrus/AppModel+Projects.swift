import Foundation
import WalrusCore

/// Project prompts are presented once in `RootView`: the context menu that raises them is
/// shared by the switcher, its popover rows and the sidebar's project headers.
struct ProjectPrompts {
  var removal: Project?
  var rename: Project?
  var renameText = ""
}

extension AppModel {
  // MARK: - Remove, rename, reorder

  /// Non-nil asks the user to confirm before `removeProject` forgets the project's threads.
  var pendingProjectRemoval: Project? {
    get { projectPrompts.removal }
    set { projectPrompts.removal = newValue }
  }

  func projectRemovalSummary(_ project: Project) -> ProjectRemovalSummary {
    ProjectRemovalSummary(
      project: project, threads: threads, rambles: rambles.filter { $0.projectID == project.id }.count
    ) { thread in
      let status = status(of: thread)
      return status == .working || status == .needsInput || status == .starting
    }
  }

  func beginProjectRename(_ project: Project) {
    projectPrompts.renameText = project.name
    projectPrompts.rename = project
  }

  /// The name is only a label: paths, sessions and worktrees are keyed by the project's ID and path.
  func renameProject(_ project: Project, to name: String) {
    guard let name = Project.cleanName(name), let i = projects.firstIndex(where: { $0.id == project.id }),
      projects[i].name != name
    else { return }
    projects[i].name = name
    persist()
  }

  /// Reordering also changes which project ⌃1–9 selects.
  func moveProject(_ project: Project, by offset: Int) {
    guard let moved = Project.moving(project.id, by: offset, in: projects) else { return }
    projects = moved
    persist()
  }

  // MARK: - Pinned threads

  func setPinned(_ thread: ThreadInfo, _ pinned: Bool) {
    editSidebar(in: thread.projectID) { $0.setPinned(thread, pinned) }
  }

  // MARK: - New Thread choices

  /// Follows "remember last agent": with it off, every sheet starts from the defaults.
  func rememberedLaunch(agent: String, in projectID: UUID) -> ThreadLaunchOptions? {
    guard config.rememberLastAgent else { return nil }
    return projects.first { $0.id == projectID }?.lastLaunch?[agent]
  }

  /// Called by the New Thread sheet only. Rambles, handoffs and GitHub assignments choose
  /// their own options and must not replace what the user last picked by hand.
  func rememberLaunch(_ launch: ThreadLaunchOptions, agent: String, in projectID: UUID) {
    guard config.rememberLastAgent, let i = projects.firstIndex(where: { $0.id == projectID }) else { return }
    var project = projects[i]
    project.rememberLaunch(launch, for: agent)
    guard project != projects[i] else { return }
    projects[i] = project
    persist()
  }

  // MARK: - Inspector state

  private static let inspectorOpenKey = "inspectorOpen"
  private static let inspectorTabKey = "inspectorTab"
  private static let inspectorWideKey = "inspectorWide"

  /// View state, kept in UserDefaults like the collapsed projects. Isolated runs start closed.
  func restoreInspectorState() {
    guard !Snapshots.isIsolatedRun else { return }
    let defaults = UserDefaults.standard
    if let tab = defaults.string(forKey: Self.inspectorTabKey).flatMap(InspectorTab.init(rawValue:)) {
      inspectorTab = tab
    }
    inspectorWide = defaults.bool(forKey: Self.inspectorWideKey)
    // Files used to be a tab here; it is in the left column now.
    let wasFiles = defaults.string(forKey: Self.inspectorTabKey) == "files"
    showDiff = !wasFiles && defaults.bool(forKey: Self.inspectorOpenKey)
  }

  func saveInspectorState() {
    guard !Snapshots.isIsolatedRun else { return }
    let defaults = UserDefaults.standard
    defaults.set(showDiff, forKey: Self.inspectorOpenKey)
    defaults.set(inspectorTab.rawValue, forKey: Self.inspectorTabKey)
    defaults.set(inspectorWide, forKey: Self.inspectorWideKey)
  }
}
