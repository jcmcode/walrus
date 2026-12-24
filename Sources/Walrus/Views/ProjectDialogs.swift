import SwiftUI
import WalrusCore

/// The project prompts, the "Remove Worktree…" confirmation, and the inspector's saved state,
/// attached once at the window root.
struct ProjectDialogs: ViewModifier {
  @Environment(AppModel.self) private var model

  private struct InspectorState: Equatable {
    var open: Bool
    var tab: AppModel.InspectorTab
    var wide: Bool
  }

  private enum Confirmation {
    case projectRemoval(Project)
    case worktreeRemoval(ThreadInfo)

    var title: String {
      switch self {
      case .projectRemoval(let project): "Remove “\(project.name)” from Walrus?"
      case .worktreeRemoval(let thread): "Remove the worktree for “\(thread.title)”?"
      }
    }
  }

  /// The project prompt first: it is asked from the project switcher, which is in front.
  /// A worktree request only while its removal is still possible.
  private var confirmation: Confirmation? {
    if let project = model.pendingProjectRemoval { return .projectRemoval(project) }
    guard let id = model.worktreeRemovalRequest, let thread = model.threadInfo(for: id),
      model.worktreeRelease(for: thread) != nil
    else { return nil }
    return .worktreeRemoval(thread)
  }

  private var staleWorktreeRequest: Bool {
    guard let id = model.worktreeRemovalRequest else { return false }
    return model.threadInfo(for: id).flatMap(model.worktreeRelease(for:)) == nil
  }

  func body(content: Content) -> some View {
    @Bindable var model = model
    content
      // One dialog for both confirmations: of two chained on a view, SwiftUI presents only one
      // (see `SidebarView.DeleteRequest`).
      .confirmationDialog(
        confirmation?.title ?? "",
        isPresented: Binding(
          get: { confirmation != nil },
          set: {
            guard !$0 else { return }
            model.pendingProjectRemoval = nil
            model.worktreeRemovalRequest = nil
          }),
        titleVisibility: .visible,
        presenting: confirmation
      ) { confirmation in
        switch confirmation {
        case .projectRemoval(let project):
          Button("Remove Project", role: .destructive) {
            model.pendingProjectRemoval = nil
            model.removeProject(project)
          }
          Button("Cancel", role: .cancel) { model.pendingProjectRemoval = nil }
        case .worktreeRemoval(let thread):
          Button("Remove Worktree", role: .destructive) {
            model.worktreeRemovalRequest = nil
            // Read again: the thread may have changed while the dialog was open.
            if let current = model.threadInfo(for: thread.id) { model.removeWorktree(for: current) }
          }
          .disabled(model.threadInfo(for: thread.id).flatMap(model.worktreeRelease(for:)) == nil)
          Button("Cancel", role: .cancel) { model.worktreeRemovalRequest = nil }
        }
      } message: { confirmation in
        switch confirmation {
        case .projectRemoval(let project):
          let hasServers = model.sharedMCP.servers.contains { $0.project == project.id }
          let hasSkills = model.projectSkills.rows[project.id]?.contains { $0.scope?.enabled(project.id) == true } == true
          Text(model.projectRemovalSummary(project).message
            + (hasSkills ? " Walrus removes its skill copies and saves edits separately." : "")
            + (hasServers ? " MCP servers added only to this project are removed too." : ""))
        case .worktreeRemoval(let thread): Text(model.worktreeRemovalMessage(for: thread))
        }
      }
      // A thread deleted, or whose worktree went or started going, while the request waited:
      // drop it rather than ask about a removal that can't happen.
      .onChange(of: staleWorktreeRequest) { _, stale in
        if stale { model.worktreeRemovalRequest = nil }
      }
      .alert("Project kept", isPresented: Binding(
        get: { model.projectPrompts.removalError != nil },
        set: { if !$0 { model.projectPrompts.removalError = nil } })
      ) {
        Button("OK") {}
      } message: {
        Text("Walrus couldn’t update MCP Servers. Check the file and click Reload in the sidebar, then try removing the project again.\n\n"
          + (model.projectPrompts.removalError ?? ""))
      }
      .alert(
        "Rename Project",
        isPresented: Binding(
          get: { model.projectPrompts.rename != nil }, set: { if !$0 { model.projectPrompts.rename = nil } }),
        presenting: model.projectPrompts.rename
      ) { project in
        TextField("Name", text: $model.projectPrompts.renameText)
        Button("Rename") {
          model.renameProject(project, to: model.projectPrompts.renameText)
          model.projectPrompts.rename = nil
        }
        Button("Cancel", role: .cancel) { model.projectPrompts.rename = nil }
      } message: { project in
        Text("Only the name shown in Walrus changes. The folder stays at \((project.path as NSString).abbreviatingWithTildeInPath).")
      }
      .onChange(of: InspectorState(open: model.showDiff, tab: model.inspectorTab, wide: model.inspectorWide)) {
        model.saveInspectorState()
      }
      .onChange(of: model.editorTabsShape) { model.saveEditorTabs() }
  }
}
