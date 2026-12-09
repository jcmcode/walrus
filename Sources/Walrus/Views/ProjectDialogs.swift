import SwiftUI
import WalrusCore

/// The project prompts, and the inspector's saved state, attached once at the window root.
struct ProjectDialogs: ViewModifier {
  @Environment(AppModel.self) private var model

  private struct InspectorState: Equatable {
    var open: Bool
    var tab: AppModel.InspectorTab
    var wide: Bool
  }

  func body(content: Content) -> some View {
    @Bindable var model = model
    content
      .confirmationDialog(
        "Remove “\(model.pendingProjectRemoval?.name ?? "")” from Walrus?",
        isPresented: Binding(
          get: { model.pendingProjectRemoval != nil }, set: { if !$0 { model.pendingProjectRemoval = nil } }),
        titleVisibility: .visible,
        presenting: model.pendingProjectRemoval
      ) { project in
        Button("Remove Project", role: .destructive) {
          model.pendingProjectRemoval = nil
          model.removeProject(project)
        }
        Button("Cancel", role: .cancel) { model.pendingProjectRemoval = nil }
      } message: { project in
        Text(model.projectRemovalSummary(project).message)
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
  }
}
