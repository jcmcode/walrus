import SwiftUI
import WalrusCore

/// For the context menu of every "+", whose click makes the kind Settings picks.
struct NewSessionMenuItems: View {
  @Environment(AppModel.self) private var model
  let project: Project

  var body: some View {
    let unifiedFirst = model.config.unifiedByDefault
    Button(AppModel.newSessionTitle(unified: unifiedFirst)) {
      model.openNewSession(in: project, unified: unifiedFirst)
    }
    Button(AppModel.newSessionTitle(unified: !unifiedFirst)) {
      model.openNewSession(in: project, unified: !unifiedFirst)
    }
  }
}
