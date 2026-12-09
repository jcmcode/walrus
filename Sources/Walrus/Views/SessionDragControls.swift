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

private struct PaneBarMovesWindowKey: EnvironmentKey { static let defaultValue = true }

extension EnvironmentValues {
  /// The pane's bar runs along the workspace's top edge, right under the top bar: its blank
  /// part moves the window there (see `PaneBarFill`).
  var paneBarMovesWindow: Bool {
    get { self[PaneBarMovesWindowKey.self] }
    set { self[PaneBarMovesWindowKey.self] = newValue }
  }
}

/// The empty part of a pane bar. Along the workspace's top edge it moves the window like the top
/// bar right above it (people reach for it to do exactly that). Lower down, where no one expects
/// to move the window, it is more of the pane's drag handle (`handle`), so dragging a pane is
/// easy to find. Double-click zooms either way.
struct PaneBarFill<Handle: View>: View {
  @Environment(\.paneBarMovesWindow) private var movesWindow
  var onDoubleClick: () -> Void
  @ViewBuilder var handle: Handle

  var body: some View {
    if movesWindow {
      PaneBarBlank(onDoubleClick: onDoubleClick)
    } else {
      handle
    }
  }
}

/// Window-moving blank bar area (see `PaneBarFill`): it doesn't start a pane drag that could
/// drop onto another pane and rearrange the split. Double-click still zooms the pane.
struct PaneBarBlank: NSViewRepresentable {
  var onDoubleClick: () -> Void

  final class BlankView: NSView {
    var onDoubleClick: (() -> Void)?
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) {
      if event.clickCount == 2 { onDoubleClick?() } else { window?.performDrag(with: event) }
    }
  }

  func makeNSView(context: Context) -> BlankView { BlankView() }
  func updateNSView(_ view: BlankView, context: Context) { view.onDoubleClick = onDoubleClick }
}

/// The drop preview over a pane: the area the dragged thread will take, labeled with what
/// releasing does ("Split Right", "Open Here", "Swap Panes"…), so a split is never a surprise.
/// A center drop that replaces a whole group (a chat and its terminals) highlights every pane
/// of it; only the pane under the pointer carries the label (`showsLabel`).
struct PaneDropPreview: View {
  let zone: PaneDropZone
  let moving: Bool
  let size: CGSize
  /// Replaces the zone's own title (e.g. "Replace ‘Fix login’ and its terminal").
  var title: String? = nil
  var showsLabel = true

  var body: some View {
    let rect = zone.highlight(in: size).insetBy(dx: 4, dy: 4)
    RoundedRectangle(cornerRadius: Theme.radiusLarge).fill(Theme.accent.opacity(0.14))
      .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).strokeBorder(Theme.accent.opacity(0.9), lineWidth: 1.5))
      .overlay {
        if showsLabel, rect.width > 90, rect.height > 40 {
          Label(title ?? zone.title(moving: moving), systemImage: zone.symbol(moving: moving))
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
