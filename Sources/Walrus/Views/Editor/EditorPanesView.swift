import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

/// The editor's panes side by side and stacked, with edges to drag between them. Laid out as
/// siblings by id, like the workspace's, so a pane keeps its views when the others move. With no
/// room for all of them it shows the pane in use, whose bar leads to the rest: nothing is cut off.
struct EditorPanesView: View {
  @Environment(AppModel.self) private var model
  let dock: MarkdownDock
  /// The width of the chat's edge beside it, which counts as part of the panel for clicks: one
  /// there moves the keyboard neither way.
  let handle: CGFloat
  /// An edge being dragged, committed when it is let go.
  @State private var live: (divider: UUID, fraction: Double)?
  @State private var drop = DragPreview<PaneDropZone>()

  var body: some View {
    GeometryReader { proxy in
      let size = proxy.size
      let panes = live.map { live in
        var moved = dock.panes
        moved.resize(live.divider, fraction: live.fraction)
        return moved
      } ?? dock.panes
      let alone = !panes.fit(in: size)
      let layout = alone ? nil : panes.geometry(in: size)
      let frames = layout.map { Dictionary(uniqueKeysWithValues: $0.panes.map { ($0.id, $0.frame) }) }
        ?? [panes.focused: CGRect(origin: .zero, size: size)]
      ZStack(alignment: .topLeading) {
        ForEach(panes.panes.filter { frames[$0.id] != nil }) { pane in
          let frame = frames[pane.id] ?? .zero
          EditorPaneView(dock: dock, pane: pane, size: frame.size, alone: alone || panes.count == 1, drop: drop)
            .frame(width: frame.width, height: frame.height)
            .clipped()
            .offset(x: frame.minX, y: frame.minY)
        }
        ForEach(layout?.dividers ?? []) { divider in
          EditorPaneDivider(divider: divider) { fraction in
            live = (divider.id, fraction)
          } end: {
            if let live { dock.resizePanes(live.divider, fraction: live.fraction) }
            live = nil
          } even: {
            dock.evenPanes()
          }
          .frame(width: divider.frame.width, height: divider.frame.height)
          .offset(x: divider.frame.minX, y: divider.frame.minY)
        }
      }
      .frame(width: size.width, height: size.height, alignment: .topLeading)
      .background {
        MarkdownPanelFocus(
          dock: dock,
          areas: panes.panes.compactMap { pane in
            frames[pane.id].map { .init(pane: pane.id, frame: $0, editor: editor(of: pane)) }
          }, covered: model.peek != nil || model.terminalFillsContent)
          .padding(.trailing, -handle)
      }
    }
    // The document's editor just went, with the keyboard if it had it.
    .onChange(of: dock.panes.changesPane) { _, pane in if pane != nil, dock.focused { dock.focusRequests += 1 } }
    .onDisappear { drop.clear() }
  }

  private func editor(of pane: EditorPanes.Pane) -> UUID? {
    if dock.panes.changesPane == pane.id, model.workPlace != nil { return nil }
    return dock.doc(pane.selected).flatMap { $0.showsCodeEditor ? $0.id : nil }
  }
}

/// One pane: its tabs, and the file or the checkout's changes.
private struct EditorPaneView: View {
  @Environment(AppModel.self) private var model
  let dock: MarkdownDock
  let pane: EditorPanes.Pane
  let size: CGSize
  let alone: Bool
  let drop: DragPreview<PaneDropZone>

  var body: some View {
    VStack(spacing: 0) {
      MarkdownTabBar(dock: dock, pane: pane, width: size.width, alone: alone, drop: drop)
      if dock.panes.changesPane == pane.id, let place = model.workPlace {
        DiffPanel(model: model.changes(in: place.cwd), threadID: place.thread).id(place.cwd)
      } else if let doc = dock.doc(pane.selected) {
        MarkdownDocumentPane(doc: doc, dock: dock, pane: pane.id, width: size.width).id(doc.id)
      } else {
        EditorEmptyState()
      }
    }
    .overlay {
      if let target = drop.target, target.id == pane.id {
        PaneDropPreview(
          zone: target.zone, moving: false, size: size, title: target.zone == .center ? "Move Here" : nil)
      }
    }
    .onDrop(of: [.walrusEditorTab], delegate: EditorTabDrop(dock: dock, pane: pane.id, size: size, preview: drop))
  }
}

/// The edge between two panes, dragged by an AppKit view like the chat's (`PanelResizeHandle`).
private struct EditorPaneDivider: View {
  let divider: WorkspaceGeometry.Divider
  let drag: (Double) -> Void
  let end: () -> Void
  let even: () -> Void
  @State private var lit = false

  var body: some View {
    let stacked = divider.axis == .vertical
    let second = divider.available - divider.first
    /// For a size asked of the pane after the edge, kept to what both can be.
    func fraction(_ asked: CGFloat) -> Double {
      let moved = second - asked
      return divider.fraction(after: CGSize(width: moved, height: moved))
    }
    return Rectangle()
      .fill(lit ? Theme.accent.opacity(0.85) : Theme.border)
      .frame(width: stacked ? nil : lit ? 2 : 1, height: stacked ? lit ? 2 : 1 : nil)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Theme.sidebar)
      .overlay {
        PanelDragArea(
          panelWidth: second, axis: stacked ? .vertical : .horizontal, lit: $lit, drag: { drag(fraction($0)) }, end: end, reset: even)
      }
      .help("Drag to resize. Double-click to make the panes even.")
      .accessibilityElement()
      .accessibilityLabel("Resize panes")
      .accessibilityAdjustableAction { direction in
        drag(fraction(second + (direction == .increment ? -24 : 24)))
        end()
      }
  }
}

/// Where there is room for one pane: a number for each, so the others are in sight and a click
/// away.
struct EditorPaneNumbers: View {
  let dock: MarkdownDock

  var body: some View {
    HStack(spacing: 1) {
      ForEach(Array(dock.panes.panes.enumerated()), id: \.element.id) { i, pane in
        let current = pane.id == dock.panes.focused
        let name = dock.panes.changesPane == pane.id ? "Changes" : dock.doc(pane.selected)?.title ?? "Empty"
        Button {
          dock.focusPane(pane.id)
          dock.takeKeyboard()
        } label: {
          Text("\(i + 1)")
            .font(Theme.ui(10.5, .semibold)).monospacedDigit()
            .foregroundStyle(current ? Theme.accent : Theme.textDim)
            .frame(width: 18, height: 18)
            .background(current ? Theme.bg : .clear, in: RoundedRectangle(cornerRadius: Theme.corner(4)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Pane \(i + 1): \(name). There is room for one at a time (⌃⌘→ steps through them).")
        .accessibilityLabel("Pane \(i + 1), \(name)")
        .accessibilityAddTraits(current ? .isSelected : [])
      }
    }
    .padding(1)
    .outlined(Theme.raised, radius: Theme.corner(5))
    .fixedSize()
  }
}

/// Splitting and closing, in a pane's own menu.
struct EditorPaneCommands: View {
  let dock: MarkdownDock
  let pane: UUID

  var body: some View {
    Button("Split Right (⌘\\)") { dock.split(.trailing, pane: pane) }.disabled(!dock.panes.canSplit)
    Button("Split Down") { dock.split(.bottom, pane: pane) }.disabled(!dock.panes.canSplit)
    if dock.panes.count > 1 {
      Divider()
      Button("Make Panes Even") { dock.evenPanes() }
      Button("Close Pane, Keep Its Files") { dock.dissolvePane(pane) }
    }
  }
}

/// The part of a tab's menu about panes. Splitting shows the file twice; moving takes the tab.
struct EditorTabPaneMenu: View {
  let dock: MarkdownDock
  let tab: UUID
  let pane: UUID

  var body: some View {
    let panes = dock.panes
    Button("Split Right") { dock.split(.trailing, pane: pane, tab: tab) }.disabled(!panes.canSplit)
    Button("Split Down") { dock.split(.bottom, pane: pane, tab: tab) }.disabled(!panes.canSplit)
    let others = panes.panes.enumerated().filter { $0.element.id != pane }
    if others.count == 1, let other = others.first?.element {
      Button("Move to Other Pane") { dock.move(tab, from: pane, to: other.id) }
    } else if !others.isEmpty {
      Menu("Move to Pane") {
        ForEach(Array(others), id: \.element.id) { i, other in
          Button("\(i + 1): \(dock.doc(other.selected)?.title ?? "Empty")") { dock.move(tab, from: pane, to: other.id) }
        }
      }
    }
  }
}

// MARK: - Dragging tabs

extension UTType {
  static let walrusEditorTab = UTType(exportedAs: "dev.jcmcode.walrus.editor-tab", conformingTo: .data)
}

/// Its own type, so neither the text it is dragged over nor a chat's message box takes it.
struct EditorTabDrag: Codable, Transferable {
  let tab: UUID
  let pane: UUID
  /// The drag in flight: a destination can't read what is dragged before the drop.
  @MainActor static var source: EditorTabDrag?
  static var transferRepresentation: some TransferRepresentation {
    CodableRepresentation(contentType: .walrusEditorTab).visibility(.ownProcess)
  }
}

struct EditorTabDragSource: ViewModifier {
  let tab: UUID
  let pane: UUID
  let title: String
  let drop: DragPreview<PaneDropZone>

  func body(content: Content) -> some View {
    content.draggable({
      let drag = EditorTabDrag(tab: tab, pane: pane)
      EditorTabDrag.source = drag
      return drag
    }()) {
      Text(title).font(Theme.ui(12)).padding(8)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
    }
  }
}

/// A tab over a pane: the middle and the tab bar move it there, an edge splits.
struct EditorTabDrop: DropDelegate {
  let dock: MarkdownDock
  let pane: UUID
  let size: CGSize
  let preview: DragPreview<PaneDropZone>

  /// Nil where letting go would change nothing, or make panes too small to see together.
  @MainActor func zone(at point: CGPoint) -> PaneDropZone? {
    guard let drag = EditorTabDrag.source, dock.doc(drag.tab) != nil else { return nil }
    let own = drag.pane == pane
    if case .edge(let edge)? = PaneDropZone.zone(at: point, in: size, header: MarkdownTabBar.height),
      dock.panes.canSplit, !own || (dock.panes.pane(pane)?.tabs.count ?? 0) > 1
    {
      let side = edge == .leading || edge == .trailing
      let least = EditorPanes.minimumPane, gap = WorkspaceGeometry.dividerWidth
      if side ? size.width >= least.width * 2 + gap : size.height >= least.height * 2 + gap { return .edge(edge) }
    }
    return own ? nil : .center
  }

  func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.walrusEditorTab]) }
  func dropEntered(info: DropInfo) { _ = dropUpdated(info: info) }
  func dropUpdated(info: DropInfo) -> DropProposal? {
    MainActor.assumeIsolated {
      let zone = zone(at: info.location)
      if zone != nil { preview.show(zone, on: pane) } else { preview.exit(pane) }
      return DropProposal(operation: zone == nil ? .forbidden : .move)
    }
  }
  func dropExited(info: DropInfo) { MainActor.assumeIsolated { preview.exit(pane) } }
  func performDrop(info: DropInfo) -> Bool {
    MainActor.assumeIsolated {
      let zone = zone(at: info.location)
      preview.clear()
      guard let zone, let drag = EditorTabDrag.source else { return false }
      EditorTabDrag.source = nil
      if case .edge(let edge) = zone {
        dock.move(drag.tab, from: drag.pane, to: pane, edge: edge)
      } else {
        dock.move(drag.tab, from: drag.pane, to: pane)
      }
      return true
    }
  }
}
