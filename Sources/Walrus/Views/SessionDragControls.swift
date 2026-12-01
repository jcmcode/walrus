import SwiftUI
import WalrusCore

extension View {
  @ViewBuilder
  func sessionDragSource(_ thread: ThreadInfo, enabled: Bool = true) -> some View {
    if thread.archived || !enabled {
      self
    } else {
      // The payload is built when the drag starts; remember the source so a pane
      // doesn't offer itself as a drop target.
      draggable({
        PaneDropPreview.dragging = thread.id
        return SessionDrag(id: thread.id)
      }()) {
        Text(thread.title).font(Theme.ui(12)).padding(8)
          .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
      }
    }
  }
}

struct SessionSplitMenu: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo

  var body: some View {
    if model.canPlace(thread.id), let selection = model.selection, selection != thread.id {
      Menu("Open in Split") {
        Button("Split Right") { _ = model.placeThread(thread.id, beside: selection, edge: .trailing) }
        Button("Split Below") { _ = model.placeThread(thread.id, beside: selection, edge: .bottom) }
      }
    }
  }
}
