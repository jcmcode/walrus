import AppKit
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
  /// Which destination showed `target`, when several share it (a pane and the chat inside it,
  /// see `PaneDropTarget`). Only that one's exit clears it, so a late exit from the destination
  /// the pointer just left can't wipe what the new one showed.
  @ObservationIgnored private var shownBy: AnyHashable?
  /// True from drag start until the drag ends, so views can do drag-only work (like measuring rows) only then.
  private(set) var active = false
  /// The drag is a whole group, not a chat. Set with `active`, which views observe.
  @ObservationIgnored private(set) var movesGroup = false
  @ObservationIgnored private var watchdog: Timer?

  func show(_ zone: Zone?, on id: UUID, by source: AnyHashable? = nil) {
    let next = zone.map { Target(id: id, zone: $0) }
    if target != next { target = next }
    shownBy = source
    trackDrag()
  }

  func trackDrag() {
    guard watchdog == nil else { return }
    if !active {
      movesGroup = ThreadGroupDrag.source != nil
      active = true
    }
    // A file dragged in from another app leaves that app in front the whole time.
    let wasActive = NSApp.isActive
    let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        if NSEvent.pressedMouseButtons & 1 == 0 || (wasActive && !NSApp.isActive) { self?.clear() }
      }
    }
    RunLoop.main.add(timer, forMode: .common)  // keeps firing inside the drag loop
    watchdog = timer
  }

  /// Clears the preview if it is on `id` and was shown by `source` (the same one that passed to
  /// `show`). A cancelled drag whose exit never comes is still cleared by the watchdog.
  func exit(_ id: UUID, by source: AnyHashable? = nil) {
    if target?.id == id, shownBy == source { target = nil }
  }

  func clear() {
    if target != nil { target = nil }
    shownBy = nil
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

/// A pane header's "Split Right" / "Split Below" menus: the deliberate way to put another
/// thread of this project beside `target`, without dragging. Its own view so only an open
/// menu reads the thread list (a pane header re-rendering on every thread update would be
/// wasted work).
struct PaneSplitMenu: View {
  @Environment(AppModel.self) private var model
  let target: UUID

  var body: some View {
    let shown = Set(model.workspace.threadIDs)
    let candidates = model.threads
      .filter { $0.projectID == model.activeProjectID && !$0.archived && !$0.isHidden && !$0.isSubagent }
      .filter { !shown.contains($0.id) }
      .sorted { $0.updated > $1.updated }
      .prefix(12)
    ForEach([PaneEdge.trailing, .bottom], id: \.self) { edge in
      Menu(edge == .trailing ? "Split Right" : "Split Below") {
        if candidates.isEmpty {
          Text("No other open threads in this project")
        }
        ForEach(Array(candidates)) { thread in
          Button(thread.title) { _ = model.placeThread(thread.id, beside: target, edge: edge) }
        }
      }
      .disabled(candidates.isEmpty)
    }
  }
}

/// The drop preview over a pane: the area the dragged thread will take, labeled with what
/// releasing does ("Split Right", "Open Here", "Swap Panes"…), so a split is never a surprise.
/// A center drop that replaces a whole group (a chat and its terminals) highlights every pane
/// of it; only the pane under the pointer carries the label (`showsLabel`).
struct PaneDropPreview: View {
  let zone: PaneDropZone
  let moving: Bool
  let size: CGSize
  /// For an `outer` zone, the part of the workspace (`size`) the docked pane takes.
  var share: CGFloat = 0.5
  /// Replaces the zone's own title (e.g. "Replace ‘Fix login’ and its terminal").
  var title: String? = nil
  var showsLabel = true

  var body: some View {
    DropHighlight(
      frame: zone.highlight(in: size, share: share),
      title: showsLabel ? title ?? zone.title(moving: moving) : nil, symbol: zone.symbol(moving: moving))
  }
}

/// The area a drop will take, in the coordinates of the view it is laid over.
struct DropHighlight: View {
  let frame: CGRect
  let title: String?
  let symbol: String

  var body: some View {
    let rect = frame.insetBy(dx: 4, dy: 4)
    RoundedRectangle(cornerRadius: Theme.radiusLarge).fill(Theme.accent.opacity(0.14))
      .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).strokeBorder(Theme.accent.opacity(0.9), lineWidth: 1.5))
      .overlay {
        if let title, rect.width > 90, rect.height > 40 {
          Label(title, systemImage: symbol)
            .font(Theme.ui(12, .semibold))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Theme.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.9), lineWidth: 1))
            .shadow(color: Theme.floatShadow(0.3), radius: 8, y: 3)
            .lineLimit(1)
            // A long "Replace ‘…’" label truncates inside a narrow pane instead of overflowing it.
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: max(0, rect.width - 24))
        }
      }
      .frame(width: max(0, rect.width), height: max(0, rect.height))
      .position(x: rect.midX, y: rect.midY)
      .allowsHitTesting(false)
  }
}

/// Context menu of a terminal, note or browser bar: split another thread beside it, zoom, pop
/// out, detach from its chat, close. Its own view so the model is read only when the menu is
/// built, not on every bar render.
struct PaneBarMenu: View {
  @Environment(AppModel.self) private var model
  let id: UUID
  let multiple: Bool
  let zoomed: Bool

  var body: some View {
    let entry = ScratchStore.shared.entry(id)
    let page = entry == nil ? model.browsers.page(pane: id) : nil
    PaneSplitMenu(target: id)
    Divider()
    if multiple || zoomed {
      Button(zoomed ? "Restore Split" : "Zoom Pane") { model.toggleZoom(id) }
    }
    if entry != nil {
      Button("Pop Out to Window") { model.popOutScratch(id) }
    }
    if entry?.ownerThread != nil || (page != nil && model.spaces.owner(of: id) != nil) {
      Button("Detach from Chat") { model.detachCompanion(id) }
    }
    Divider()
    if let page {
      Button("Hide Pane") { model.removeFromWorkspace(id) }
      Button("Close Browser") { model.closeBrowser(page) }
    } else {
      Button(entry?.item.isTerminal == true ? "Close Terminal" : "Close") { model.requestCloseScratch(id) }
    }
  }
}
