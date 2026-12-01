import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

extension UTType {
  static let walrusSession = UTType(exportedAs: "dev.jcmcode.walrus.session", conformingTo: .data)
}

struct SessionDrag: Codable, Transferable {
  let id: UUID
  static var transferRepresentation: some TransferRepresentation {
    CodableRepresentation(contentType: .walrusSession).visibility(.ownProcess)
  }
}

/// The single drop preview shared by every pane. SwiftUI does not reliably send
/// `dropExited` (cancelled drags, drops elsewhere, the pane moving under the cursor),
/// so the preview is also cleared as soon as the mouse button is no longer held.
@MainActor @Observable
final class PaneDropPreview {
  struct Target: Equatable {
    let pane: UUID
    let zone: DropZone
  }

  private(set) var target: Target?
  /// The thread being dragged, recorded when the drag payload is created.
  @ObservationIgnored static var dragging: UUID?
  @ObservationIgnored private var watchdog: Timer?

  func show(_ zone: DropZone, on pane: UUID) {
    let next = Target(pane: pane, zone: zone)
    if target != next { target = next }
    guard watchdog == nil else { return }
    let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        if NSEvent.pressedMouseButtons & 1 == 0 || !NSApp.isActive { self?.clear() }
      }
    }
    RunLoop.main.add(timer, forMode: .common)  // keeps firing inside the drag loop
    watchdog = timer
  }

  func exit(_ pane: UUID) {
    if target?.pane == pane { target = nil }
  }

  func clear() {
    if target != nil { target = nil }
    watchdog?.invalidate()
    watchdog = nil
    Self.dragging = nil
  }
}

struct WorkspaceView: View {
  @Environment(AppModel.self) private var model
  let root: WorkspaceNode
  @State private var drop = PaneDropPreview()

  var body: some View {
    GeometryReader { proxy in
      let zoomed = model.workspace.zoomed.flatMap { root.threadIDs.contains($0) ? $0 : nil }
      let layout = WorkspaceGeometry(root: root, viewport: proxy.size) { id in
        model.terminalThreads.contains(id)
          ? WorkspaceGeometry.minimumTerminalPane : WorkspaceGeometry.minimumPane
      }
      let multiple = layout.panes.count > 1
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
                id: pane.id, size: frame.size, multiple: multiple, zoomed: zoomed == pane.id, drop: drop
              )
              .frame(width: frame.width, height: frame.height)
              .offset(x: frame.minX, y: frame.minY)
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
                WorkspaceDivider(divider: divider)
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
          .frame(width: content.width, height: content.height, alignment: .topLeading)
          .scrollIndicators(.automatic)  // don't leak the outer setting into transcripts
        }
        .scrollIndicators(axes.isEmpty ? .never : .automatic)
        .onChange(of: model.selection, initial: true) { _, id in
          if !axes.isEmpty, zoomed == nil, let id { scroller.scrollTo(id) }
        }
      }
    }
    .background(Theme.border)  // the gaps between panes read as hairline gutters
    .background {
      if multiple {
        // ⇧⌘↩ zooms the active pane (or restores the split), like iTerm.
        Button("Zoom Pane") { if let id = model.selection { model.toggleZoom(id) } }
          .keyboardShortcut(.return, modifiers: [.command, .shift])
          .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
      }
    }
    .background(ZoomEscape(active: model.workspace.zoomed != nil) { unzoomOnEscape() })
    .onDisappear { drop.clear() }
  }

  private var multiple: Bool { root.threadIDs.count > 1 }

  /// Esc restores a zoomed pane unless something in it wants the key (a draft or
  /// popup in the composer, a permission prompt, a terminal, the palette).
  private func unzoomOnEscape() -> Bool {
    guard let zoomed = model.workspace.zoomed, !model.showPalette, model.newThreadProject == nil,
      model.existingSession(zoomed)?.permission == nil
    else { return false }
    let responder = NSApp.keyWindow?.firstResponder
    if let text = responder as? NSTextView, !text.string.isEmpty { return false }
    if let responder, String(describing: type(of: responder)).localizedCaseInsensitiveContains("terminal") {
      return false
    }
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
  let drop: PaneDropPreview

  private var showsHeader: Bool { multiple || zoomed }

  var body: some View {
    VStack(spacing: 0) {
      if let session = model.existingSession(id) {
        if showsHeader {
          PaneHeader(session: session, active: model.selection == id, zoomed: zoomed)
        }
        ThreadView(session: session, paneHeight: size.height - (showsHeader ? PaneHeader.height : 0))
      } else if model.threads.contains(where: { $0.id == id }) {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if ScratchStore.shared.entry(id) != nil {
        // A terminal or note tab: it draws its own header (title, pop out, close).
        ScratchPaneView(id: id, context: .pane(active: model.selection == id, multiple: multiple, zoomed: zoomed))
      } else {
        MissingPane(id: id)
      }
    }
    .background(Theme.bg)
    .clipped()
    .background(PaneMouseFocus {
      if !model.showPalette, model.newThreadProject == nil { model.activatePane(id) }
    })
    .overlay {
      if let target = drop.target, target.pane == id {
        let rect = target.zone.highlight(in: size).insetBy(dx: 4, dy: 4)
        RoundedRectangle(cornerRadius: Theme.radiusLarge).fill(Theme.accent.opacity(0.14))
          .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).strokeBorder(Theme.accent.opacity(0.9), lineWidth: 1.5))
          .frame(width: max(0, rect.width), height: max(0, rect.height))
          .position(x: rect.midX, y: rect.midY)
          .allowsHitTesting(false)
          .transition(.opacity)
      }
    }
    .animation(.easeOut(duration: 0.08), value: drop.target)
    .onDrop(
      of: [.walrusSession],
      delegate: PaneDrop(
        pane: id, size: size, preview: drop, accepts: { model.canPlace($0) }
      ) { source, edge in
        model.placeThread(source, beside: id, edge: edge)
      })
    .task(id: id) {
      if let thread = model.threads.first(where: { $0.id == id }) {
        _ = await model.loadSession(for: thread)
      }
    }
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
  @State private var hovered = false

  var body: some View {
    let thread = session.thread
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        HStack(spacing: 7) {
          AgentLogo(agent: session.spec.id, size: 12)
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
          Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.toggleZoom(thread.id) }
        .sessionDragSource(thread)
        .help(zoomed ? "Double-click to restore the split" : "Drag to a pane edge to split, or to its center to swap. Double-click to zoom.")

        headerButton(zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                     label: zoomed ? "Restore panes" : "Zoom pane",
                     help: zoomed ? "Restore split (⇧⌘↩ or ⎋)" : "Zoom pane (⇧⌘↩)") {
          model.toggleZoom(thread.id)
        }
        if model.workspace.threadIDs.count > 1 && !zoomed {
          headerButton("xmark", label: "Close pane", help: "Close pane and keep the thread") {
            model.closePane(thread.id)
          }
        }
      }
      .padding(.leading, 10).padding(.trailing, 5)
      .frame(height: Self.height - 1)
      .background(active ? Theme.panel : Theme.sidebar)
      .overlay(alignment: .top) {
        if active { Rectangle().fill(Theme.accent).frame(height: 2) }
      }
      Hairline()
    }
    .onHover { hovered = $0 }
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

  var body: some View {
    VStack(spacing: 8) {
      Text("This thread is no longer available").font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
      if model.workspace.threadIDs.count > 1 {
        Button("Close Pane") { model.closePane(id) }.font(Theme.ui(11.5))
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

enum DropZone: Equatable {
  case center, edge(PaneEdge)

  init(at point: CGPoint, in size: CGSize) {
    let x = point.x / max(1, size.width), y = point.y / max(1, size.height)
    let edges: [(PaneEdge, CGFloat)] = [(.leading, x), (.trailing, 1 - x), (.top, y), (.bottom, 1 - y)]
    if let nearest = edges.min(by: { $0.1 < $1.1 }), nearest.1 < 0.25 {
      self = .edge(nearest.0)
    } else {
      self = .center
    }
  }

  func highlight(in size: CGSize) -> CGRect {
    let rect = CGRect(origin: .zero, size: size)
    switch self {
    case .center: return rect
    case .edge(.leading): return rect.divided(atDistance: size.width / 2, from: .minXEdge).slice
    case .edge(.trailing): return rect.divided(atDistance: size.width / 2, from: .maxXEdge).slice
    case .edge(.top): return rect.divided(atDistance: size.height / 2, from: .minYEdge).slice
    case .edge(.bottom): return rect.divided(atDistance: size.height / 2, from: .maxYEdge).slice
    }
  }
}

private struct PaneDrop: DropDelegate {
  let pane: UUID
  let size: CGSize
  let preview: PaneDropPreview
  /// Threads of another project (or archived ones) can't join this project's workspace.
  let accepts: @MainActor (UUID) -> Bool
  let place: @MainActor (UUID, PaneEdge?) -> Bool

  /// Dropping a pane onto itself does nothing, and threads from another project are
  /// refused, so neither is advertised (no highlight, not-allowed cursor).
  private var isSelf: Bool {
    guard let dragging = PaneDropPreview.dragging else { return false }
    return dragging == pane || !MainActor.assumeIsolated { accepts(dragging) }
  }

  func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.walrusSession]) }

  func dropEntered(info: DropInfo) { update(info) }

  func dropUpdated(info: DropInfo) -> DropProposal? {
    update(info)
    return DropProposal(operation: isSelf ? .forbidden : .move)
  }

  func dropExited(info: DropInfo) { preview.exit(pane) }

  func performDrop(info: DropInfo) -> Bool {
    preview.clear()
    guard !isSelf, let provider = info.itemProviders(for: [.walrusSession]).first else { return false }
    let zone = DropZone(at: info.location, in: size)
    _ = provider.loadTransferable(type: SessionDrag.self) { result in
      guard case .success(let drag) = result else { return }
      Task { @MainActor in
        if case .edge(let edge) = zone { _ = place(drag.id, edge) } else { _ = place(drag.id, nil) }
      }
    }
    return true
  }

  private func update(_ info: DropInfo) {
    if isSelf { preview.exit(pane) } else { preview.show(DropZone(at: info.location, in: size), on: pane) }
  }
}

private struct WorkspaceDivider: View {
  /// Extra grab area on each side of the visible gutter.
  static let hitInset: CGFloat = 3
  @Environment(AppModel.self) private var model
  let divider: WorkspaceGeometry.Divider
  @State private var start: WorkspaceGeometry.Divider?
  @State private var hovered = false

  private var cursor: NSCursor { divider.axis == .horizontal ? .resizeLeftRight : .resizeUpDown }

  var body: some View {
    let horizontal = divider.axis == .horizontal
    let lit = hovered || start != nil
    ZStack {
      Rectangle()
        .fill(lit ? Theme.accent.opacity(0.85) : .clear)
        .frame(width: horizontal ? 2 : nil, height: horizontal ? nil : 2)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .contentShape(Rectangle())
    // `set()` instead of push/pop: hover callbacks can be skipped (view moved,
    // drag ended outside) and an unbalanced stack leaves the wrong cursor behind.
    .onContinuousHover { phase in
      switch phase {
      case .active:
        hovered = true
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
        if abs(fraction - currentFraction) > 0.0005 { model.resizeSplit(divider.id, fraction: fraction) }
      }
      .onEnded { _ in
        start = nil
        if !hovered { NSCursor.arrow.set() }
        model.persist()
      })
    .onDisappear { if hovered || start != nil { NSCursor.arrow.set() } }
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
private struct PaneMouseFocus: NSViewRepresentable {
  var action: () -> Void
  func makeNSView(context: Context) -> FocusView { FocusView() }
  func updateNSView(_ view: FocusView, context: Context) { view.action = action }

  final class FocusView: NSView {
    var action: (() -> Void)?
    private var monitor: Any?
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
      guard window != nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
        guard let self, event.window === self.window, !self.isHiddenOrHasHiddenAncestor,
          self.visibleRect.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
        self.action?()
        return event
      }
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }
}

/// Esc handler for a zoomed pane. A local monitor sees the key before the focused
/// view; `handle` decides whether to consume it.
private struct ZoomEscape: NSViewRepresentable {
  let active: Bool
  let handle: () -> Bool
  func makeNSView(context: Context) -> KeyView { KeyView() }
  func updateNSView(_ view: KeyView, context: Context) {
    view.handle = active ? handle : nil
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
  }
}
