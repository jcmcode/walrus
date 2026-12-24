import Foundation
import WalrusCore

/// Project prompts are presented once in `RootView`: the context menu that raises them is
/// shared by the switcher, its popover rows and the sidebar's project headers.
struct ProjectPrompts {
  /// Asks the user to confirm before `removeProject` forgets the project's threads.
  var removal: Project?
  var removalError: String?
  var rename: Project?
  var renameText = ""
}

extension AppModel {
  // MARK: - Remove, rename, reorder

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
    guard let name = Project.cleanName(name) else { return }
    editSidebar(in: project.id) { $0.name = name }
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
    return project(projectID)?.lastLaunch?[agent]
  }

  /// Called by the New Thread sheet only. Rambles, handoffs and GitHub assignments choose
  /// their own options and must not replace what the user last picked by hand.
  func rememberLaunch(_ launch: ThreadLaunchOptions, agent: String, in projectID: UUID) {
    guard config.rememberLastAgent else { return }
    editSidebar(in: projectID) { $0.rememberLaunch(launch, for: agent) }
  }

  // MARK: - Inspector state

  private static let inspectorOpenKey = "inspectorOpen"
  private static let inspectorTabKey = "inspectorTab"
  private static let inspectorWideKey = "inspectorWide"

  /// View state, kept in UserDefaults like the collapsed projects. Isolated runs start closed.
  func restoreInspectorState() {
    guard let defaults = Self.viewDefaults else { return }
    inspectorWide = defaults.bool(forKey: Self.inspectorWideKey)
    showDiff = defaults.bool(forKey: Self.inspectorOpenKey)
    // Files used to be a tab of this panel as well. Left open there, it is now the column's.
    if defaults.string(forKey: Self.inspectorTabKey) == "files" {
      if showDiff { agentsShowFiles = true }
      showDiff = false
      defaults.set(false, forKey: Self.inspectorOpenKey)
    }
    defaults.removeObject(forKey: Self.inspectorTabKey)
  }

  func saveInspectorState() {
    guard let defaults = Self.viewDefaults else { return }
    defaults.set(showDiff, forKey: Self.inspectorOpenKey)
    defaults.set(inspectorWide, forKey: Self.inspectorWideKey)
  }
}
