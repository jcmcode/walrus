import SwiftUI
import WalrusCore

/// Both kinds of new session, for the context menu of every "+" that makes one: a click there
/// makes the kind Settings picks, and this keeps the other a right-click away.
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
