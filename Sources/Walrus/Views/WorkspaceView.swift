import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

extension NSWindow {
  /// New chat, handoff and file sheets can mount the destination before dismissing.
  /// Wait for this sheet only. Don't take the keyboard back from a more recent click.
  func readyForFocusAfterSheet() async -> Bool {
    guard attachedSheet != nil else { return true }
    let previous = firstResponder
    let field = (previous as? NSTextView)?.delegate
    for await _ in NotificationCenter.default.notifications(named: NSWindow.didEndSheetNotification, object: self) {
      break
    }
    guard !Task.isCancelled, attachedSheet == nil else { return false }
    return firstResponder == nil || firstResponder === self
      || (firstResponder === previous && (previous as? NSTextView)?.delegate === field)
  }
}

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
  /// Kept local during divider drag to avoid re-rendering `RootView` on every frame.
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
      let layout = WorkspaceGeometry(root: shown, viewport: proxy.size) { _ in WorkspaceGeometry.minimumPane }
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
              // Its composer lets go of the keyboard: ⏎ could answer an approval nobody sees.
              .environment(\.workspaceCovered, hidden || covered)
              .shown(!hidden)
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
      if model.workspace.zoomed != nil, model.codeViewPane == nil { ZoomEscape(handle: model.unzoomOnEscape) }
    }
    .onDisappear { drop.clear() }
  }

  /// Header ✕ tooltip, or nil to hide it when closing the chat's group would leave nothing on screen.
  /// Worded like `PaneDropZone.replaceTitle` since the group can hold a browser.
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
}

extension AppModel {
  /// A monitor sees Esc before the responder, even inside a field or an overlay. Leave it
  /// there to cancel a rename, close a picker, or finish an input method's composition.
  func unzoomOnEscape(in window: NSWindow) -> Bool {
    guard let zoomed = workspace.zoomed, paneAcceptsInput(zoomed), window.attachedSheet == nil,
      !markdownPanelFocused, !FileReaderMarker.hasKeyboard, !panelHasKeyboard,
      existingSession(zoomed)?.permission == nil
    else { return false }
    let responder = window.firstResponder
    if let text = responder as? NSTextView, text.isEditable,
      !(text is ComposerNSTextView) || text.hasMarkedText() || !text.string.isEmpty { return false }
    if let prose = responder as? ProseTextView, prose.selectedRange().length > 0 { return false }
    if responder is BrowserPickerView { return false }
    if let responder, String(describing: type(of: responder)).localizedCaseInsensitiveContains("terminal") {
      return false
    }
    // Let focused web pages handle Escape themselves.
    if let responder, String(describing: type(of: responder)).hasPrefix("WK") { return false }
    if TranscriptCommands.shared.closeFindOnEscape(self) { return true }
    toggleZoom(zoomed)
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
  /// Panes replaced together on a center drop; dropping onto any of them highlights all.
  let group: (anchor: UUID, members: [UUID])
  let closeHelp: String?
  let drop: DragPreview<PaneDropZone>
  /// Pane frame and workspace dimensions for outer-edge drops (`PaneDropZone.outer`).
  let frame: CGRect
  let workspace: CGSize
  let panes: Int
  /// Stable instance so `.environment(\.paneDropTarget, ...)` never invalidates child views.
  @State private var dropTarget = PaneDropTarget()

  private var showsHeader: Bool { multiple || zoomed }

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

  /// Title strip height treated as "open here" instead of "split above".
  private var headerHeight: CGFloat {
    if model.existingSession(id) != nil { return showsHeader ? PaneHeader.height : 0 }
    if ScratchStore.shared.entry(id) != nil || model.browsers.page(pane: id) != nil { return PaneHeader.height }
    return 0
  }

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
          session: session, fitsSubagents: size.width >= SubagentPanelState.minimumPaneWidth)
      } else if model.threadInfo(for: id) != nil {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if ScratchStore.shared.entry(id) != nil {
        ScratchPaneView(id: id, context: .pane(active: model[selected: id], multiple: multiple, zoomed: zoomed))
      } else if let page = model.browsers.page(pane: id) {
        BrowserPaneView(page: page, context: .pane(active: model[selected: id], multiple: multiple, zoomed: zoomed))
      } else {
        MissingPane(id: id, multiple: multiple)
      }
    }
    .themedSurface(.content)
    .clipped()
    .background {
      if multiple && !anyZoomed {
        PaneMouseFocus {
          guard model.paneAcceptsInput(id) else { return false }
          model.activatePane(id)
          return true
        } focusElsewhere: {
          if model.workspace.active == id, model.paneAcceptsInput(id) {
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

/// Separate view for workspace-edge drop previews so only it re-renders as the drag moves.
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
          DeviceMark(thread: thread, color: active ? Theme.textDim : Theme.textMuted)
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

/// Invisible frame marker behind a pane bar so `PaneMouseFocus` can distinguish bar clicks
/// from content clicks (SwiftUI doesn't nest the pane under it).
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

/// Frame-based focus checks (SwiftUI hosts AppKit views in sibling layers, breaking tree checks).
enum FocusedRect {
  @MainActor static func of(_ window: NSWindow) -> CGRect? {
    guard var responder = window.firstResponder as? NSView, responder !== window.contentView else { return nil }
    if let editor = responder as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSView {
      responder = field
    }
    let focused = responder.convert(responder.visibleBounds, to: nil)
    return focused.isEmpty ? nil : focused
  }

  /// Checks containment with 1pt slack for rounding.
  @MainActor static func contains(_ view: NSView, _ focused: CGRect) -> Bool {
    view.convert(view.bounds, to: nil).insetBy(dx: -1, dy: -1).contains(focused)
  }
}

/// Shared by a pane's drop destination and inner destinations (e.g. `AttachmentDropZone`):
/// AppKit routes drags only to the frontmost destination and SwiftUI won't pass refused drags
/// through, so inner destinations forward session drags here in `space` coordinates.
@MainActor final class PaneDropTarget {
  static let space = "walrus.pane-drop"

  var pane = UUID()
  var preview: DragPreview<PaneDropZone>?
  /// Threads of another project (or archived ones) can't join this project's workspace.
  var accepts: (UUID) -> Bool = { _ in false }
  var zone: (CGPoint) -> PaneDropZone? = { _ in nil }
  var place: (UUID, PaneDropZone) -> Bool = { _, _ in false }
  var docksSelf: (PaneEdge) -> Bool = { _ in false }

  /// Separate AppKit destinations that drive one pane's preview; each only clears what it
  /// showed so moving between header and content preserves the preview regardless of call order.
  enum Destination: Hashable {
    case pane
    case content
  }

  /// The target a drag last went through, so `PaneDragChecks` can read the preview it drives.
  static weak var lastUsed: PaneDropTarget?

  /// Refuses other-project threads and self-drops, except a pane's own outer edge when
  /// `docksSelf` would actually move it (so the preview never promises a no-op).
  func target(at point: CGPoint) -> PaneDropZone? {
    guard let dragging = SessionDrag.source else { return zone(point) }
    guard accepts(dragging) else { return nil }
    guard dragging == pane else { return zone(point) }
    guard let zone = zone(point), case .outer(let edge) = zone, docksSelf(edge) else { return nil }
    return zone
  }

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
  /// Enclosing pane's drop target (nil outside the workspace). Sheets inherit this without
  /// the pane's coordinate space, so drags inside a sheet need their own conversion.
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

/// Observes clicks before AppKit consumes them (including in Ghostty/editors). Give the click
/// itself first chance at the keyboard so a text selection is never interrupted.
private struct PaneMouseFocus: NSViewRepresentable {
  var action: () -> Bool
  var focusElsewhere: () -> Void
  func makeNSView(context: Context) -> FocusView { FocusView() }
  func updateNSView(_ view: FocusView, context: Context) {
    view.action = action
    view.focusElsewhere = focusElsewhere
  }

  final class FocusView: EventMonitorView {
    var action: (() -> Bool)?
    var focusElsewhere: (() -> Void)?
    private var click = 0

    override func observe(_ event: NSEvent) -> NSEvent? {
      click &+= 1
      guard isUnder(event), let window, window.attachedSheet == nil,
        !MarkdownPanelHitArea.contains(event),  // the markdown panel lies over this pane
        !FileReaderMarker.contains(event),  // or a file being read, over the chats
        !TerminalPanelMarker.contains(event),  // or the terminal panel, filling the window
        action?() == true
      else { return event }
      guard event.type == .leftMouseDown else { return event }
      // An empty stretch of transcript can leave the old pane's composer or shell typing
      // even though the highlight moved. Only recover if it still has the keyboard.
      let bar = PaneBarMarker.contains(event, within: self)
      let previous = window.firstResponder
      if bar || (previous as? NSView).map(MarkdownPanelHitArea.isPane) == true {
        DispatchQueue.main.async { [weak self, weak window, weak previous, click] in
          guard let self, let window, self.window === window, self.click == click,
            window.firstResponder === previous else { return }
          self.checkFocus()
        }
      }
      return event
    }

    private func checkFocus() {
      guard let window, window.isKeyWindow, window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor else { return }
      // Don't move focus during event tracking (open bar menu or title drag).
      guard RunLoop.current.currentMode != .eventTracking else { return }
      if let focused = FocusedRect.of(window), FocusedRect.contains(self, focused) { return }
      focusElsewhere?()
    }
  }
}

/// Local key monitor so Esc reaches a zoomed pane before the focused view.
private struct ZoomEscape: NSViewRepresentable {
  let handle: (NSWindow) -> Bool
  func makeNSView(context: Context) -> KeyView { KeyView() }
  func updateNSView(_ view: KeyView, context: Context) {
    view.handle = handle
  }

  final class KeyView: EventMonitorView {
    var handle: ((NSWindow) -> Bool)?
    override var observed: NSEvent.EventTypeMask { .keyDown }

    override func observe(_ event: NSEvent) -> NSEvent? {
      // Not a repeat: held down, the one that rejected an approval would go on to unzoom.
      guard let handle, event.keyCode == 53, !event.isARepeat, let window, event.window === window,
        event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]).isEmpty
      else { return event }
      return handle(window) ? nil : event
    }
  }
}
