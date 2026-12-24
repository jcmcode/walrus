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
  struct Shown: Equatable {
    var frame: CGRect
    var title: String
    var symbol: String
  }

  enum Destination: Hashable { case editor, text }

  static let types: [UTType] = [.walrusEditorTab, .walrusSession, .fileURL]

  let preview = DragPreview<Shown>()
  weak var model: AppModel?
  weak var dock: MarkdownDock?
  var size = CGSize.zero
  /// Spans the editor, to turn a place in the window into one here.
  weak var anchor: NSView?
  private let id = UUID()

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
    var tab: EditorTabDrag?
    if case .tab(let drag) = dragged { tab = drag }
    return dock.panes.landing(at: point, in: size, header: MarkdownTabBar.height, tab: tab?.tab, from: tab?.pane)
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
      return Shown(frame: side.highlight(in: size, share: 1 / 3), title: "Show Beside Code", symbol: side.symbol(moving: false))
    }
    guard let landing = landing(dragged, at: point) else { return nil }
    var moving = false
    if case .tab = dragged { moving = true }
    let title = landing.zone == .center ? moving ? "Move Here" : "Open Here" : landing.zone.title(moving: moving)
    return Shown(frame: landing.frame, title: title, symbol: landing.zone.symbol(moving: false))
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
      dock.move(drag.tab, from: drag.pane, to: landing.pane, at: landing.zone)
    case .file(let file):
      model.openDropped([file], in: dock, at: landing.zone, of: landing.pane)
    case .outside:
      files { [weak model, weak dock] urls in
        guard let model, let dock else { return }
        var folder: ObjCBool = false
        let files = urls.filter { FileManager.default.fileExists(atPath: $0.path, isDirectory: &folder) && !folder.boolValue }
        model.openDropped(files.map { EditorFileDrag(url: $0) }, in: dock, at: landing.zone, of: landing.pane)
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
      if let shown {
        DropHighlight(frame: shown.frame, title: shown.title, symbol: shown.symbol).transition(.opacity)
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
