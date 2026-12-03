import SwiftUI
import WalrusCore

/// Share one insertion preview across the destinations in a sidebar or workspace. SwiftUI does not reliably send
/// `dropExited` (cancelled drags, drops elsewhere, the pane moving under the cursor),
/// so the preview is also cleared as soon as the mouse button is no longer held.
@MainActor @Observable
final class DragPreview<Zone: Equatable> {
  struct Target: Equatable {
    let id: UUID
    let zone: Zone
  }

  private(set) var target: Target?
  /// True from drag start until the drag ends, so views can do drag-only work (like measuring rows) only then.
  private(set) var active = false
  @ObservationIgnored private var watchdog: Timer?

  func show(_ zone: Zone?, on id: UUID) {
    let next = zone.map { Target(id: id, zone: $0) }
    if target != next { target = next }
    trackDrag()
  }

  func trackDrag() {
    guard watchdog == nil else { return }
    if !active { active = true }
    let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        if NSEvent.pressedMouseButtons & 1 == 0 || !NSApp.isActive { self?.clear() }
      }
    }
    RunLoop.main.add(timer, forMode: .common)  // keeps firing inside the drag loop
    watchdog = timer
  }

  func exit(_ id: UUID) {
    if target?.id == id { target = nil }
  }

  func clear() {
    if target != nil { target = nil }
    if active { active = false }
    watchdog?.invalidate()
    watchdog = nil
    SessionDrag.source = nil
    ThreadGroupDrag.source = nil
  }
}

extension View {
  @ViewBuilder
  func sessionDragSource(_ thread: ThreadInfo, enabled: Bool = true, onStart: @escaping () -> Void = {}) -> some View {
    if thread.archived || !enabled {
      self
    } else {
      // The payload is built when the drag starts; remember the source so a pane
      // doesn't offer itself as a drop target.
      draggable({
        SessionDrag.source = thread.id
        onStart()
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
