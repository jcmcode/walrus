import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

extension UTType {
  static let walrusSession = UTType(exportedAs: "dev.jcmcode.walrus.session", conformingTo: .data)
}

struct SessionDrag: Codable, Transferable {
  let id: UUID
  @MainActor static var source: UUID?
  static var transferRepresentation: some TransferRepresentation {
    CodableRepresentation(contentType: .walrusSession).visibility(.ownProcess)
  }
}

struct WorkspaceView: View {
  @Environment(AppModel.self) private var model
  @Environment(\.workspaceCovered) private var covered
  let root: WorkspaceNode
  @State private var drop = DragPreview<PaneDropZone>()
  /// A divider drag in progress. It stays local until the drag ends: writing the model on
  /// every frame re-rendered RootView and everything else that reads the workspace.
  @State private var liveResize: LiveResize?

  struct LiveResize: Equatable {
    var divider: UUID
    var fraction: Double
  }

  var body: some View {
    GeometryReader { proxy in
      // Code view shows one pane the way zooming does, without changing what is zoomed.
      let solo = model.codeViewPane.flatMap { root.threadIDs.contains($0) ? $0 : nil }
      let zoomed = solo ?? model.workspace.zoomed.flatMap { root.threadIDs.contains($0) ? $0 : nil }
      let shown = liveResize.map { root.resizing($0.divider, fraction: $0.fraction) } ?? root
      let layout = WorkspaceGeometry(root: shown, viewport: proxy.size) { id in
        model.terminalThreads.contains(id)
          ? WorkspaceGeometry.minimumTerminalPane : WorkspaceGeometry.minimumPane
      }
      let multiple = layout.panes.count > 1 && solo == nil
      let paneIDs = Set(layout.panes.map(\.id))
      let current = model.workspace
      let content = zoomed == nil ? layout.size : proxy.size
      let axes: Axis.Set = [
        content.width > proxy.size.width + 0.5 ? .horizontal : [],
        content.height > proxy.size.height + 0.5 ? .vertical : [],
      ]
      ScrollViewReader { scroller in
        // The scroll view stays in the hierarchy even when everything fits (empty
        // axes) so panes, composers and terminals keep their identity on resize.
        ScrollView(axes) {
          ZStack(alignment: .topLeading) {
            ForEach(layout.panes) { pane in
              let hidden = zoomed != nil && zoomed != pane.id
              let frame = zoomed == pane.id ? CGRect(origin: .zero, size: proxy.size) : pane.frame
              SessionPane(
                id: pane.id, size: frame.size, multiple: multiple, zoomed: solo == nil && zoomed == pane.id,
                anyZoomed: zoomed != nil, paneIDs: paneIDs,
                group: current.group(containing: pane.id), closeHelp: Self.closeHelp(pane.id, in: current), drop: drop,
                frame: pane.frame, workspace: layout.size, panes: zoomed == nil ? layout.panes.count : 1
              )
              .frame(width: frame.width, height: frame.height)
              .offset(x: frame.minX, y: frame.minY)
              .environment(\.terminalPaneVisible, !hidden && !covered)
              .opacity(hidden ? 0 : 1)
              .allowsHitTesting(!hidden)
              .accessibilityHidden(hidden)
              .zIndex(zoomed == pane.id ? 1 : 0)
              .id(pane.id)
            }
            if zoomed == nil {
              ForEach(layout.dividers) { divider in
                let hit = WorkspaceDivider.hitInset
                let vertical = divider.axis == .horizontal
                WorkspaceDivider(divider: divider) { fraction in
                  liveResize = fraction.map { LiveResize(divider: divider.id, fraction: $0) }
                }
                  .frame(
                    width: divider.frame.width + (vertical ? hit * 2 : 0),
                    height: divider.frame.height + (vertical ? 0 : hit * 2))
                  .offset(
                    x: divider.frame.minX - (vertical ? hit : 0),
                    y: divider.frame.minY - (vertical ? 0 : hit))
                  .zIndex(2)
              }
            }
          }
          .overlay(alignment: .topLeading) {
            OuterDropPreview(drop: drop, size: layout.size, share: { edge in
              WorkspaceLayout.outerShare(edge, beside: shown, moving: SessionDrag.source)
            })
          }
          .frame(width: content.width, height: content.height, alignment: .topLeading)
          .scrollIndicators(.automatic)  // don't leak the outer setting into transcripts
        }
        .scrollIndicators(axes.isEmpty ? .never : .automatic)
        .onChange(of: model.selection, initial: true) { _, id in
          if !axes.isEmpty, zoomed == nil, let id { scroller.scrollTo(id) }
        }
      }
    }
    .background {
      if multiple, model.codeViewPane == nil {
        // ⇧⌘↩ zooms the active pane (or restores the split), like iTerm.
        Button("Zoom Pane") { if let id = model.selection { model.toggleZoom(id) } }
          .keyboardShortcut(.return, modifiers: [.command, .shift])
          .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
      }
    }
    .background {
      if model.workspace.zoomed != nil, model.codeViewPane == nil { ZoomEscape { unzoomOnEscape() } }
    }
    .onDisappear { drop.clear() }
  }

  private var multiple: Bool { root.threadIDs.count > 1 }

  /// The chat header's ✕ tooltip, or nil for no ✕: closing must leave something on screen, so a
  /// chat whose group (it and its terminals or browser) fills the workspace has none, like a
  /// lone pane. Worded like `PaneDropZone.replaceTitle`, since the group can hold a browser.
  static func closeHelp(_ id: UUID, in layout: WorkspaceLayout) -> String? {
    guard layout.canClose(id) else { return nil }
    let group = layout.group(containing: id)
    guard group.anchor == id, group.members.count > 1 else { return "Close pane and keep the thread" }
    let companions = group.members.filter { $0 != id }
    let terminals = companions.filter { ScratchStore.shared.entry($0)?.item.isTerminal == true }.count
    let what = terminals == companions.count
      ? (terminals == 1 ? "its terminal" : "its terminals")
      : (companions.count == 1 ? "its pane" : "its panes")
    return "Close pane and \(what), keeping the thread"
  }

  /// Esc restores a zoomed pane unless something in it wants the key (a draft or
  /// popup in the composer, a permission prompt, a terminal, the palette).
  private func unzoomOnEscape() -> Bool {
    guard let zoomed = model.workspace.zoomed, !model.showPalette, model.newThreadProject == nil,
      !model.markdownPanelFocused,  // Esc there is the panel's (its find bar, say)
      model.existingSession(zoomed)?.permission == nil
    else { return false }
    let responder = NSApp.keyWindow?.firstResponder
    // A draft wants Escape; so does a selection in a chat message (it clears first).
    if let text = responder as? NSTextView, text.isEditable, !text.string.isEmpty { return false }
    if let prose = responder as? ProseTextView, prose.selectedRange().length > 0 { return false }
    // An open find bar closes first (its empty field passes the draft check above).
    if TranscriptCommands.shared.closeFindOnEscape(model) { return true }
    if let responder, String(describing: type(of: responder)).localizedCaseInsensitiveContains("terminal") {
      return false
    }
    // A web page may use Escape itself (closing its own dialog) when a browser pane has focus.
    if let responder, String(describing: type(of: responder)).hasPrefix("WK") { return false }
    model.toggleZoom(zoomed)
    return true
  }
}

private struct SessionPane: View {
  @Environment(AppModel.self) private var model
  let id: UUID
  let size: CGSize
  let multiple: Bool
  let zoomed: Bool
  /// Layout facts passed down rather than read from `model.workspace`, which would make
  /// every pane re-render on each selection change.
  let anyZoomed: Bool
  let paneIDs: Set<UUID>
  /// The panes that leave with this one when something opens in its place (it, or its chat and
  /// the chat's visible terminals): a sidebar drop onto any of them highlights them all.
  let group: (anchor: UUID, members: [UUID])
  /// The header ✕'s tooltip; nil hides it (see `WorkspaceView.closeHelp`).
  let closeHelp: String?
  let drop: DragPreview<PaneDropZone>
  /// Where the pane sits in the workspace, the workspace's size and how many panes it shows,
  /// for drops along a whole side of the workspace (`PaneDropZone.outer`).
  let frame: CGRect
  let workspace: CGSize
  let panes: Int
  /// Kept for the pane's life so the environment value handed to drop targets inside it (the
  /// chat's attachment zone) stays the same object and invalidates nothing.
  @State private var dropTarget = PaneDropTarget()

  private var showsHeader: Bool { multiple || zoomed }

  /// `dropTarget` with this render's size, header and model hooks.
  private var configuredDropTarget: PaneDropTarget {
    let model = model, id = id, size = size, header = headerHeight
    let frame = frame, workspace = workspace, panes = panes
    dropTarget.pane = id
    dropTarget.preview = drop
    dropTarget.accepts = { model.canPlace($0) }
    dropTarget.zone = {
      PaneDropZone.zone(at: $0, in: size, header: header, frame: frame, workspace: workspace, panes: panes)
    }
    // Read when a drag asks, not in `body`, so the pane doesn't observe the whole layout.
    dropTarget.docksSelf = { model.workspace.edgeDockMoves(id, edge: $0) }
    dropTarget.place = { source, zone in
      switch zone {
      case .center: return model.placeThread(source, beside: id, edge: nil)
      case .edge(let edge): return model.placeThread(source, beside: id, edge: edge)
      case .outer(let edge): return model.placeThread(source, atWorkspaceEdge: edge)
      }
    }
    return dropTarget
  }

  /// Height of the title strip a drop treats as "open here" rather than "split above":
  /// thread panes show one only in a split, terminal/note/browser bars always do.
  private var headerHeight: CGFloat {
    if model.existingSession(id) != nil { return showsHeader ? PaneHeader.height : 0 }
    if ScratchStore.shared.entry(id) != nil || model.browsers.page(pane: id) != nil { return PaneHeader.height }
    return 0
  }

  /// "Replace ‘Chat’ and its terminal" for a drop onto a chat's group; nil (plain "Open Here")
  /// when the group is a standalone terminal, note or browser.
  private var replaceTitle: String? {
    guard let chat = model.threadInfo(for: group.anchor) else { return nil }
    let companions = group.members.filter { $0 != group.anchor }
    let terminals = companions.filter { ScratchStore.shared.entry($0)?.item.isTerminal == true }.count
    return PaneDropZone.replaceTitle(chat: chat.title, terminals: terminals, others: companions.count - terminals)
  }

  var body: some View {
    VStack(spacing: 0) {
      if let session = model.existingSession(id) {
        if showsHeader {
          PaneHeader(session: session, active: model[selected: id], zoomed: zoomed, paneIDs: paneIDs, closeHelp: closeHelp)
        }
        ThreadView(
          session: session, paneHeight: size.height - (showsHeader ? PaneHeader.height : 0),
          fitsSubagents: size.width >= SubagentPanelState.minimumPaneWidth)
      } else if model.threadInfo(for: id) != nil {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if ScratchStore.shared.entry(id) != nil {
        // A terminal or note tab: it draws its own header (title, pop out, close).
        ScratchPaneView(id: id, context: .pane(active: model[selected: id], multiple: multiple, zoomed: zoomed))
      } else if let page = model.browsers.page(pane: id) {
        // An agent's browser: its own header (title, owner, zoom, close) and toolbar.
        BrowserPaneView(page: page, context: .pane(active: model[selected: id], multiple: multiple, zoomed: zoomed))
      } else {
        MissingPane(id: id, multiple: multiple)
      }
    }
    .themedSurface(.content)
    .clipped()
    .background {
      // Only a visible split needs clicks to activate a different pane.
      if multiple && !anyZoomed {
        PaneMouseFocus {
          if !model.showPalette, model.newThreadProject == nil { model.activatePane(id) }
        } focusElsewhere: {
          // A click on the pane's bar left the keyboard outside this pane: hand it to the
          // pane's content so typing goes where the highlight is.
          if !model.showPalette, model.newThreadProject == nil, model.workspace.active == id {
            model.focusPaneContent(id)
          }
        }
      }
    }
    .overlay {
      if let target = drop.target, !target.zone.isOuter {
        let moving = SessionDrag.source.map(paneIDs.contains) ?? false
        // A sidebar thread dropped in the middle replaces the target's whole group.
        let replacesGroup = target.zone == .center && !moving && group.members.contains(target.id)
        if target.id == id {
          PaneDropPreview(zone: target.zone, moving: moving, size: size, title: replacesGroup ? replaceTitle : nil)
            .transition(.opacity)
        } else if replacesGroup {
          PaneDropPreview(zone: .center, moving: false, size: size, showsLabel: false)
            .transition(.opacity)
        }
      }
    }
    .animation(.easeOut(duration: 0.08), value: drop.target)
    .coordinateSpace(name: PaneDropTarget.space)
    .environment(\.paneDropTarget, configuredDropTarget)
    .onDrop(of: [.walrusSession], delegate: PaneDrop(target: configuredDropTarget))
    .task(id: id) {
      if let thread = model.threadInfo(for: id) {
        _ = await model.loadSession(for: thread)
      }
    }
  }
}

/// The preview of a drop along a whole side of the workspace (`PaneDropZone.outer`), drawn over
/// every pane. Its own view so only it re-renders as the drag moves.
private struct OuterDropPreview: View {
  let drop: DragPreview<PaneDropZone>
  let size: CGSize
  let share: (PaneEdge) -> Double

  var body: some View {
    ZStack(alignment: .topLeading) {
      if let target = drop.target, case .outer(let edge) = target.zone {
        // An outer drop's label reads the same whether the thread is already shown or not.
        PaneDropPreview(zone: target.zone, moving: false, size: size, share: CGFloat(share(edge)))
          .transition(.opacity)
      }
    }
    .frame(width: size.width, height: size.height, alignment: .topLeading)
    .animation(.easeOut(duration: 0.08), value: drop.target)
    .allowsHitTesting(false)
  }
}

/// Compact pane chrome: drag handle, agent mark, status, title, zoom and close.
/// The active pane gets an accent rule along its top edge.
private struct PaneHeader: View {
  static let height: CGFloat = 29
  @Environment(AppModel.self) private var model
  let session: ThreadSession
  let active: Bool
  let zoomed: Bool
  let paneIDs: Set<UUID>
  let closeHelp: String?
  @State private var hovered = false

  var body: some View {
    let thread = session.thread
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        HStack(spacing: 7) {
          ChatLogo(thread: thread, size: 12)
            .frame(width: 14, height: 14)
            .opacity(active ? 1 : 0.7)
          StatusDot(status: session.status)
          Text(thread.title)
            .font(Theme.ui(12, active ? .semibold : .medium))
            .foregroundStyle(active ? Theme.text : Theme.textDim)
            .lineLimit(1).truncationMode(.tail)
            .layoutPriority(1)
          Text(session.spec.name)
            .font(Theme.ui(10.5))
            .foregroundStyle(Theme.textMuted)
            .lineLimit(1)
          if thread.archived {
            Image(systemName: "archivebox").font(.system(size: 9.5)).foregroundStyle(Theme.textMuted)
          }
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.toggleZoom(thread.id) }
        .sessionDragSource(thread)
        .help(zoomed ? "Double-click to restore the split" : "Drag the bar onto another pane to move it beside or swap with it. Double-click to zoom.")
        .layoutPriority(1)
        // The rest of the bar drags the pane too, so any grab of the header moves it.
        Color.clear.contentShape(Rectangle())
          .onTapGesture(count: 2) { model.toggleZoom(thread.id) }
          .sessionDragSource(thread)
          .frame(minWidth: 6, maxWidth: .infinity, maxHeight: .infinity)

        if let page = model.browsers.page(thread: thread.id), zoomed || !paneIDs.contains(page.id) {
          ShowBrowserButton(page: page)
        }
        headerButton(zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                     label: zoomed ? "Restore panes" : "Zoom pane",
                     help: zoomed ? "Restore split (⇧⌘↩ or ⎋)" : "Zoom pane (⇧⌘↩)") {
          model.toggleZoom(thread.id)
        }
        if let closeHelp, !zoomed {
          headerButton("xmark", label: "Close pane", help: closeHelp) {
            model.closePane(thread.id)
          }
        }
      }
      .padding(.leading, 10).padding(.trailing, 5)
      .frame(height: Self.height - 1)
      .background(active ? Theme.panel : Theme.sidebar)
      .background(PaneBarMarker())
      .overlay(alignment: .top) {
        if active { Rectangle().fill(Theme.accent).frame(height: 2) }
      }
      Hairline()
    }
    .onHover { hovered = $0 }
    .contextMenu {
      PaneSplitMenu(target: session.thread.id)
      Divider()
      Button(zoomed ? "Restore Split" : "Zoom Pane") { model.toggleZoom(session.thread.id) }
      if closeHelp != nil && !zoomed {
        Button("Close Pane") { model.closePane(session.thread.id) }
      }
    }
  }

  private func headerButton(_ symbol: String, label: String, help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundStyle(Theme.textMuted)
        .frame(width: 20, height: 20)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .opacity(hovered || active ? 1 : 0.45)
    .accessibilityLabel(label)
    .help(help)
  }
}

/// A persisted pane whose thread no longer exists.
private struct MissingPane: View {
  @Environment(AppModel.self) private var model
  let id: UUID
  let multiple: Bool

  var body: some View {
    VStack(spacing: 8) {
      Text("This thread is no longer available").font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
      if multiple {
        Button("Close Pane") { model.closePane(id) }.font(Theme.ui(11.5))
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

/// An invisible view behind a chat's ⌘J drawer, so ⌘W can tell the keyboard focus is in the
/// drawer: there it hides the drawer rather than closing the chat's pane. SwiftUI doesn't nest
/// the focused AppKit view under the marker, so containment is checked by frame in the window.
/// A closed drawer stays mounted at zero height (clipped), so it is marked only while `open`.
struct DrawerFocusMarker: NSViewRepresentable {
  let thread: UUID
  let open: Bool

  final class MarkerView: NSView {
    var thread: UUID?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  @MainActor private static let markers = NSHashTable<MarkerView>.weakObjects()

  func makeNSView(context: Context) -> MarkerView {
    let view = MarkerView()
    Self.markers.add(view)
    return view
  }

  func updateNSView(_ view: MarkerView, context: Context) {
    view.thread = open ? thread : nil
  }

  /// The thread whose open ⌘J drawer has the keyboard focus in `window`, if any.
  @MainActor static func focusedDrawer(in window: NSWindow) -> UUID? {
    guard let focused = FocusedRect.of(window) else { return nil }
    return markers.allObjects.first { marker in
      marker.thread != nil && marker.window === window && !marker.isHiddenOrHasHiddenAncestor
        && marker.bounds.height > 1 && FocusedRect.contains(marker, focused)
    }?.thread
  }
}

/// An invisible view behind a pane's bar (title, drag area and buttons), so a click there can
/// move the keyboard into the pane (`PaneMouseFocus`) while clicks in its content don't. Like
/// `DrawerFocusMarker`, it is found by frame: SwiftUI doesn't nest the pane under it.
struct PaneBarMarker: NSViewRepresentable {
  final class MarkerView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  @MainActor private static let markers = NSHashTable<MarkerView>.weakObjects()

  func makeNSView(context: Context) -> MarkerView {
    let view = MarkerView()
    Self.markers.add(view)
    return view
  }

  func updateNSView(_ view: MarkerView, context: Context) {}

  /// `event` landed on a pane bar inside `pane` (a view spanning the whole pane).
  @MainActor static func contains(_ event: NSEvent, within pane: NSView) -> Bool {
    guard let window = pane.window, event.window === window else { return false }
    let point = event.locationInWindow
    guard pane.convert(pane.visibleBounds, to: nil).contains(point) else { return false }
    return markers.allObjects.contains { marker in
      marker.window === window && !marker.isHiddenOrHasHiddenAncestor
        && marker.convert(marker.visibleBounds, to: nil).contains(point)
    }
  }
}

/// Where a window's keyboard focus is, for checks by frame (SwiftUI hosts AppKit views in
/// sibling layers, so "is the focus inside this pane" can't be asked of the view tree).
enum FocusedRect {
  /// The first responder's visible rect in window coordinates. A text field's shared field
  /// editor stands in for its field. Nil when no view has focus.
  @MainActor static func of(_ window: NSWindow) -> CGRect? {
    guard var responder = window.firstResponder as? NSView, responder !== window.contentView else { return nil }
    if let editor = responder as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSView {
      responder = field
    }
    let focused = responder.convert(responder.visibleBounds, to: nil)
    return focused.isEmpty ? nil : focused
  }

  /// `focused` lies within `view`'s frame (a point of slack for rounding).
  @MainActor static func contains(_ view: NSView, _ focused: CGRect) -> Bool {
    view.convert(view.bounds, to: nil).insetBy(dx: -1, dy: -1).contains(focused)
  }
}

/// Where a session dragged over a pane lands, and the placing once it's dropped. Shared by the
/// pane's own drop destination and by destinations inside the pane (the chat's attachment
/// zone, `AttachmentDropZone`): AppKit hands a drag only to the frontmost destination under
/// the pointer, and SwiftUI doesn't pass one it refuses on to the pane's behind it, so a
/// destination inside a pane forwards session drags here (in pane coordinates, the
/// `space` coordinate space). Without that a pane could only be split from its title bar.
@MainActor final class PaneDropTarget {
  /// Names the pane's coordinate space, so an inner destination can turn its drop location
  /// into the pane's.
  static let space = "walrus.pane-drop"

  var pane = UUID()
  var preview: DragPreview<PaneDropZone>?
  /// Threads of another project (or archived ones) can't join this project's workspace.
  var accepts: (UUID) -> Bool = { _ in false }
  /// The zone under a point in the pane (see `PaneDropZone`); nil only for a pane with no area.
  var zone: (CGPoint) -> PaneDropZone? = { _ in nil }
  var place: (UUID, PaneDropZone) -> Bool = { _, _ in false }
  /// Whether this pane, dragged to its own outer strip on `edge`, would move
  /// (`WorkspaceLayout.edgeDockMoves`).
  var docksSelf: (PaneEdge) -> Bool = { _ in false }

  /// The two drop destinations that drive one pane's preview. They are separate AppKit
  /// destinations, so moving between them (the chat body up onto the header) is an exit from
  /// one and an entry into the other; each exits only what it showed, so the preview survives
  /// whichever of the two calls comes first.
  enum Destination: Hashable {
    /// The pane's own `.onDrop` (its header, and anywhere no inner destination covers).
    case pane
    /// A destination inside the pane that forwards session drags (`AttachmentDropZone`).
    case content
  }

  /// The target a drag last went through, so `PaneDragChecks` can read the preview it drives.
  static weak var lastUsed: PaneDropTarget?

  /// The zone a drop at `point` would take. Threads from another project are refused, and so is
  /// a pane dropped onto itself (no highlight, not-allowed cursor): opening or splitting a pane
  /// beside itself does nothing. The one exception is its own outer strip when that docks it
  /// along a side it shares with other panes, like pushing a window to the screen's edge; a pane
  /// that already runs the length of that side stays refused, so the preview never promises a
  /// change the drop won't make.
  func target(at point: CGPoint) -> PaneDropZone? {
    guard let dragging = SessionDrag.source else { return zone(point) }
    guard accepts(dragging) else { return nil }
    guard dragging == pane else { return zone(point) }
    guard let zone = zone(point), case .outer(let edge) = zone, docksSelf(edge) else { return nil }
    return zone
  }

  /// Shows the preview for a drag at `point` and returns the operation to advertise.
  func update(at point: CGPoint, from source: Destination) -> DropOperation {
    Self.lastUsed = self
    let zone = target(at: point)
    if let zone { preview?.show(zone, on: pane, by: source) } else { preview?.exit(pane, by: source) }
    return zone == nil ? .forbidden : .move
  }

  func exit(from source: Destination) {
    Self.lastUsed = self
    preview?.exit(pane, by: source)
  }

  /// Places the dragged thread where `point` is, the same rule as the preview.
  func perform(at point: CGPoint, providers: [NSItemProvider]) -> Bool {
    let zone = target(at: point)
    preview?.clear()
    guard let zone, let provider = providers.first else { return false }
    let place = place
    _ = provider.loadTransferable(type: SessionDrag.self) { result in
      guard case .success(let drag) = result else { return }
      Task { @MainActor in _ = place(drag.id, zone) }
    }
    return true
  }
}

private struct PaneDropTargetKey: EnvironmentKey {
  static let defaultValue: PaneDropTarget? = nil
}

extension EnvironmentValues {
  /// The enclosing workspace pane's drop target; nil outside the workspace. A sheet over a pane
  /// (the subagent drawer) inherits it but not the pane's coordinate space, so a drag source
  /// added inside such a sheet would need its own conversion.
  var paneDropTarget: PaneDropTarget? {
    get { self[PaneDropTargetKey.self] }
    set { self[PaneDropTargetKey.self] = newValue }
  }
}

private struct PaneDrop: DropDelegate {
  let target: PaneDropTarget

  func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.walrusSession]) }
  func dropEntered(info: DropInfo) { _ = dropUpdated(info: info) }
  func dropUpdated(info: DropInfo) -> DropProposal? {
    DropProposal(operation: MainActor.assumeIsolated { target.update(at: info.location, from: .pane) })
  }
  func dropExited(info: DropInfo) { MainActor.assumeIsolated { target.exit(from: .pane) } }
  func performDrop(info: DropInfo) -> Bool {
    let providers = info.itemProviders(for: [.walrusSession])
    return MainActor.assumeIsolated { target.perform(at: info.location, providers: providers) }
  }
}

private struct WorkspaceDivider: View {
  /// Extra grab area on each side of the visible gutter.
  static let hitInset: CGFloat = 3
  @Environment(AppModel.self) private var model
  let divider: WorkspaceGeometry.Divider
  /// Live drag fraction for the parent to show, nil once the drag is committed.
  let preview: (Double?) -> Void
  @State private var start: WorkspaceGeometry.Divider?
  @State private var dragged: Double?
  @State private var hovered = false

  private var cursor: NSCursor { divider.axis == .horizontal ? .resizeLeftRight : .resizeUpDown }

  var body: some View {
    let horizontal = divider.axis == .horizontal
    let lit = hovered || start != nil
    Rectangle()
      .fill(lit ? Theme.accent.opacity(0.85) : Theme.border)
      .frame(width: horizontal ? (lit ? 2 : divider.frame.width) : nil,
             height: horizontal ? nil : (lit ? 2 : divider.frame.height))
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    .contentShape(Rectangle())
    // `set()` instead of push/pop: hover callbacks can be skipped (view moved,
    // drag ended outside) and an unbalanced stack leaves the wrong cursor behind.
    .onContinuousHover { phase in
      switch phase {
      case .active:
        // Re-sent after every layout pass while the pointer rests here; only write on change.
        if !hovered { hovered = true }
        cursor.set()
      case .ended:
        hovered = false
        if start == nil { NSCursor.arrow.set() }
      }
    }
    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
      .onChanged { value in
        let initial = start ?? divider
        if start == nil { start = initial }
        cursor.set()
        let fraction = initial.fraction(after: value.translation)
        if abs(fraction - currentFraction) > 0.0005 {
          dragged = fraction
          preview(fraction)
        }
      }
      .onEnded { _ in
        start = nil
        if !hovered { NSCursor.arrow.set() }
        if let dragged { model.resizeSplit(divider.id, fraction: dragged) }
        dragged = nil
        preview(nil)
        model.persist()
      })
    .onDisappear {
      if hovered || start != nil { NSCursor.arrow.set() }
      if dragged != nil { preview(nil) }
    }
    .accessibilityLabel("Resize split")
    .accessibilityAdjustableAction { direction in
      let step: CGFloat = direction == .increment ? 24 : -24
      model.resizeSplit(divider.id, fraction: divider.fraction(after: CGSize(width: step, height: step)))
      model.persist()
    }
  }

  private var currentFraction: Double { divider.fraction(after: .zero) }
}

/// Observe the click before AppKit consumes it. This includes clicks inside a
/// Ghostty surface or text editor, and leaves their first responder intact.
/// After a left click on the pane's bar (`PaneBarMarker`) has been handled, `focusElsewhere`
/// runs if the keyboard focus isn't inside this pane, so typing doesn't keep going to the pane
/// the user just left. Clicks in the pane's content never move focus: a drag-select in
/// selectable text (code blocks, tool output, diffs) mustn't be cut short by the composer
/// taking the keyboard, and a click that lands on nothing focusable is the user's business.
private struct PaneMouseFocus: NSViewRepresentable {
  var action: () -> Void
  var focusElsewhere: () -> Void
  func makeNSView(context: Context) -> FocusView { FocusView() }
  func updateNSView(_ view: FocusView, context: Context) {
    view.action = action
    view.focusElsewhere = focusElsewhere
  }

  final class FocusView: NSView {
    var action: (() -> Void)?
    var focusElsewhere: (() -> Void)?
    private var monitor: Any?
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
      guard window != nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
        guard let self, event.window === self.window, !self.isHiddenOrHasHiddenAncestor,
          self.visibleBounds.contains(self.convert(event.locationInWindow, from: nil)),
          !MarkdownPanelHitArea.contains(event)  // the markdown panel lies over this pane
        else { return event }
        self.action?()
        // The monitor runs before AppKit delivers the click, so look once it has landed.
        if event.type == .leftMouseDown, PaneBarMarker.contains(event, within: self) {
          DispatchQueue.main.async { [weak self] in self?.checkFocus() }
        }
        return event
      }
    }

    private func checkFocus() {
      guard let window, window.isKeyWindow, !isHiddenOrHasHiddenAncestor else { return }
      // A bar menu is open or the title is being dragged (main-queue work runs during event
      // tracking too): leave the keyboard alone rather than move it under the menu or drag.
      guard RunLoop.current.currentMode != .eventTracking else { return }
      if let focused = FocusedRect.of(window), FocusedRect.contains(self, focused) { return }
      focusElsewhere?()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
  }
}

/// Esc handler for a zoomed pane. A local monitor sees the key before the focused
/// view; `handle` decides whether to consume it.
private struct ZoomEscape: NSViewRepresentable {
  let handle: () -> Bool
  func makeNSView(context: Context) -> KeyView { KeyView() }
  func updateNSView(_ view: KeyView, context: Context) {
    view.handle = handle
  }

  final class KeyView: NSView {
    var handle: (() -> Bool)?
    private var monitor: Any?
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
      guard window != nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self, let handle = self.handle, event.window === self.window, event.keyCode == 53,
          event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]).isEmpty
        else { return event }
        return handle() ? nil : event
      }
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
  }
}
