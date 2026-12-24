import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalrusCore

extension UTType {
  static let walrusEditorTab = UTType(exportedAs: "dev.jcmcode.walrus.editor-tab", conformingTo: .data)
  /// Rides along with the file URL of a row dragged from Walrus's own lists, to tell it from a
  /// file of another app: `EditorFileDrag.source` is about this drag and not an earlier one.
  static let walrusFile = UTType(exportedAs: "dev.jcmcode.walrus.file", conformingTo: .data)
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

/// A file of the Files list being dragged, as the editor would open it.
struct EditorFileDrag {
  let url: URL
  var line: Int?
  var thread: UUID?
  /// Nil for a folder, which the editor can't show.
  @MainActor static var source: EditorFileDrag?
}

/// Where a drag over the editor lands, and the landing: a tab, a file from the Files list or
/// another app, or a chat. One for the whole editor, so nothing in it is a dead spot. AppKit hands
/// a drag only to the frontmost view that takes its type; a text view takes files, to type their
/// path, so the editor's text views pass them on here (`ScratchTextView.fileDrop`).
@MainActor final class EditorDropTarget {
  enum Dragged {
    case tab(EditorTabDrag)
    case file(EditorFileDrag)
    /// From another app: what it is can only be read once it is dropped.
    case outside
    case chat(UUID)
  }

  /// What the preview shows.
  enum Shown: Equatable {
    case area(frame: CGRect, title: String, symbol: String)
    case line(frame: CGRect)
  }

  enum Destination: Hashable { case editor, text }

  static let types: [UTType] = [.walrusEditorTab, .walrusSession, .fileURL]
  nonisolated static let space = "editorDropSpace"

  let preview = DragPreview<Shown>()
  weak var model: AppModel?
  weak var dock: MarkdownDock?
  var size = CGSize.zero
  /// Spans the editor, to turn a place in the window into one here.
  weak var anchor: NSView?
  /// Tab frames and tab scroll bounds in `space`, kept outside observation so scrolling and
  /// dragging never trigger view re-renders.
  private var tabFrames: [UUID: [UUID: CGRect]] = [:]
  private var barFrames: [UUID: CGRect] = [:]
  private let id = UUID()

  func setTabFrame(_ frame: CGRect, for tab: UUID, in pane: UUID) {
    tabFrames[pane, default: [:]][tab] = frame
  }

  func removeTabFrame(_ tab: UUID, in pane: UUID) {
    tabFrames[pane]?[tab] = nil
    if tabFrames[pane]?.isEmpty == true { tabFrames[pane] = nil }
  }

  func setBarFrame(_ frame: CGRect, for pane: UUID) {
    barFrames[pane] = frame
  }

  func removePaneFrames(_ pane: UUID) {
    tabFrames[pane] = nil
    barFrames[pane] = nil
  }

  private func liveTabFrames(in pane: UUID, keeping tabs: [UUID]) -> [UUID: CGRect] {
    guard let stored = tabFrames[pane] else { return [:] }
    let live = Set(tabs)
    if stored.count != live.count || stored.keys.contains(where: { !live.contains($0) }) {
      let pruned = stored.filter { live.contains($0.key) }
      tabFrames[pane] = pruned.isEmpty ? nil : pruned
      return pruned
    }
    return stored
  }

  private func paneAt(_ point: CGPoint) -> UUID? {
    guard let dock else { return nil }
    let fits = dock.panes.fit(in: size)
    let frames = fits ? dock.panes.geometry(in: size).panes.map { ($0.id, $0.frame) } : [(dock.panes.focused, CGRect(origin: .zero, size: size))]
    func distance(_ frame: CGRect) -> CGFloat {
      hypot(max(frame.minX - point.x, 0, point.x - frame.maxX), max(frame.minY - point.y, 0, point.y - frame.maxY))
    }
    return frames.min(by: { distance($0.1) < distance($1.1) })?.0
  }

  func dragged(_ carries: (UTType) -> Bool) -> Dragged? {
    if carries(.walrusEditorTab) {
      return EditorTabDrag.source.flatMap { dock?.doc($0.tab) == nil ? nil : .tab($0) }
    }
    if carries(.walrusSession) { return SessionDrag.source.map { .chat($0) } }
    if carries(.walrusFile) { return EditorFileDrag.source.map { .file($0) } }
    return carries(.fileURL) ? .outside : nil
  }

  private func landing(_ dragged: Dragged, at point: CGPoint) -> EditorPanes.Landing? {
    guard let dock else { return nil }
    var tabID: UUID?
    var from: UUID?
    switch dragged {
    case .tab(let drag):
      tabID = drag.tab
      from = drag.pane
    case .file(let file):
      tabID = dock.docs.first { $0.url.map { AppModel.sameFile($0, file.url) } ?? false }?.id
    case .outside, .chat:
      break
    }
    let frames = paneAt(point).flatMap { id in
      dock.panes.pane(id).map { liveTabFrames(in: id, keeping: $0.tabs) }
    } ?? [:]
    return dock.panes.landing(at: point, in: size, header: MarkdownTabBar.height, tab: tabID, from: from, tabFrames: frames)
  }

  /// The chat isn't the one beside the code already.
  private func bringsChat(_ id: UUID) -> Bool {
    guard let model, model.canPlace(id) else { return false }
    return model.workspace.active != id || model.codeHidesPanes
  }

  private func shown(_ dragged: Dragged, at point: CGPoint) -> Shown? {
    if case .chat(let chat) = dragged {
      guard bringsChat(chat) else { return nil }
      // On the side the chat goes to, wherever in the editor it is let go.
      let side = PaneDropZone.outer(.trailing)
      return .area(frame: side.highlight(in: size, share: 1 / 3), title: "Show Beside Code", symbol: side.symbol(moving: false))
    }
    guard let dock, let landing = landing(dragged, at: point) else { return nil }
    if let index = landing.index, let tabs = dock.panes.pane(landing.pane)?.tabs {
      let frames = liveTabFrames(in: landing.pane, keeping: tabs)
      if let rawX = EditorPanes.tabInsertionX(for: index, in: tabs, frames: frames) {
        let clip = barFrames[landing.pane] ?? landing.frame
        let x = max(clip.minX + 1, min(clip.maxX - 1, rawX))
        let line = CGRect(x: x - 1, y: landing.frame.minY + 4, width: 2, height: max(0, MarkdownTabBar.height - 9))
        return .line(frame: line)
      }
    }
    var moving = false
    if case .tab = dragged { moving = true }
    let title = landing.zone == .center ? moving ? "Move Here" : "Open Here" : landing.zone.title(moving: moving)
    return .area(frame: landing.frame, title: title, symbol: landing.zone.symbol(moving: false))
  }

  /// Shows where a drag at `point` lands; false where it can't.
  func update(_ dragged: Dragged?, at point: CGPoint, from source: Destination) -> Bool {
    let shown = dragged.flatMap { self.shown($0, at: point) }
    if let shown { preview.show(shown, on: id, by: source) } else { preview.exit(id, by: source) }
    return shown != nil
  }

  func exit(from source: Destination) { preview.exit(id, by: source) }

  /// `files` reads what another app dragged in.
  func perform(_ dragged: Dragged?, at point: CGPoint, files: (@escaping @MainActor ([URL]) -> Void) -> Void) -> Bool {
    defer { preview.clear() }
    guard let dragged, let dock, let model else { return false }
    if case .chat(let chat) = dragged {
      guard bringsChat(chat) else { return false }
      model.bringForward(chat)
      return true
    }
    guard let landing = landing(dragged, at: point) else { return false }
    switch dragged {
    case .tab(let drag):
      EditorTabDrag.source = nil
      dock.move(drag.tab, from: drag.pane, to: landing.pane, at: landing.zone, index: landing.index)
    case .file(let file):
      model.openDropped([file], in: dock, at: landing.zone, of: landing.pane, index: landing.index)
    case .outside:
      let zone = landing.zone, pane = landing.pane, index = landing.index
      files { [weak model, weak dock] urls in
        guard let model, let dock else { return }
        var folder: ObjCBool = false
        let files = urls.filter { FileManager.default.fileExists(atPath: $0.path, isDirectory: &folder) && !folder.boolValue }
        model.openDropped(files.map { EditorFileDrag(url: $0) }, in: dock, at: zone, of: pane, index: index)
      }
    case .chat: break
    }
    return true
  }

  // MARK: From a text view

  func takes(_ info: NSDraggingInfo) -> Bool { info.draggingPasteboard.types?.contains(.fileURL) == true }

  private func place(_ info: NSDraggingInfo) -> (Dragged?, CGPoint)? {
    guard let anchor else { return nil }
    let types = info.draggingPasteboard.types ?? []
    return (dragged { types.contains(.init($0.identifier)) }, anchor.convert(info.draggingLocation, from: nil))
  }

  func update(_ info: NSDraggingInfo) -> NSDragOperation {
    guard let (dragged, point) = place(info), update(dragged, at: point, from: .text) else { return [] }
    // What the source allows: a file from another app is never moved, only opened.
    return info.draggingSourceOperationMask.contains(.copy) ? .copy : info.draggingSourceOperationMask.intersection([.generic, .link])
  }

  func perform(_ info: NSDraggingInfo) -> Bool {
    guard let (dragged, point) = place(info) else { return false }
    let board = info.draggingPasteboard
    return perform(dragged, at: point) { open in
      open(board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
    }
  }
}

struct EditorDrop: DropDelegate {
  let target: EditorDropTarget

  @MainActor private func dragged(_ info: DropInfo) -> EditorDropTarget.Dragged? {
    target.dragged { info.hasItemsConforming(to: [$0]) }
  }

  func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: EditorDropTarget.types) }
  func dropEntered(info: DropInfo) { _ = dropUpdated(info: info) }
  func dropUpdated(info: DropInfo) -> DropProposal? {
    MainActor.assumeIsolated {
      let dragged = dragged(info)
      guard target.update(dragged, at: info.location, from: .editor) else { return DropProposal(operation: .forbidden) }
      switch dragged {
      case .file, .outside: return DropProposal(operation: .copy)
      default: return DropProposal(operation: .move)
      }
    }
  }
  func dropExited(info: DropInfo) { MainActor.assumeIsolated { target.exit(from: .editor) } }
  func performDrop(info: DropInfo) -> Bool {
    let providers = info.itemProviders(for: [.fileURL])
    return MainActor.assumeIsolated {
      target.perform(dragged(info), at: info.location) { open in
        Task { @MainActor in
          var urls: [URL] = []
          for provider in providers {
            let url: URL? = await withCheckedContinuation { done in
              _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) }
            }
            if let url, url.isFileURL { urls.append(url) }
          }
          open(urls)
        }
      }
    }
  }
}

/// Its own view, so only it is drawn again as the drag moves. It slides from place to place.
struct EditorDropPreview: View {
  let preview: DragPreview<EditorDropTarget.Shown>
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let shown = preview.target?.zone
    ZStack(alignment: .topLeading) {
      switch shown {
      case .area(let frame, let title, let symbol):
        DropHighlight(frame: frame, title: title, symbol: symbol).transition(.opacity)
      case .line(let frame):
        Capsule()
          .fill(Theme.accent)
          .frame(width: frame.width, height: frame.height)
          .position(x: frame.midX, y: frame.midY)
          .transition(.opacity)
      case nil:
        EmptyView()
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: shown)
    .allowsHitTesting(false)
  }
}

struct EditorDropAnchor: NSViewRepresentable {
  let target: EditorDropTarget

  final class AnchorView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  func makeNSView(context: Context) -> AnchorView {
    let view = AnchorView()
    target.anchor = view
    return view
  }

  func updateNSView(_ view: AnchorView, context: Context) { target.anchor = view }
}

private struct EditorDropTargetKey: EnvironmentKey {
  static let defaultValue: EditorDropTarget? = nil
}

extension EnvironmentValues {
  /// For the text views in the editor; nil outside it, where a note keeps AppKit's own drops.
  var editorDropTarget: EditorDropTarget? {
    get { self[EditorDropTargetKey.self] }
    set { self[EditorDropTargetKey.self] = newValue }
  }
}
