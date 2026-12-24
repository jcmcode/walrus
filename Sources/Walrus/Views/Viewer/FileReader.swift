import AppKit
import SwiftUI
import WalrusCore

/// Reading a file in Agents, beside the chats. Opening one there must not move the user to Code:
/// it comes up in a panel on the right, to read and not to edit, and Code is a button away. One
/// file per project, apart from the editor's tabs, so reading leaves nothing open in Code.
extension AppModel {
  /// The file being read, while Agents is what the window shows.
  var reader: MarkdownDocument? {
    guard markdownDock?.isShown != true, !coveredByBoard else { return nil }
    return markdownProjectID.flatMap { readers[$0] }
  }

  /// It lies over the chats, which stay mounted and laid out as they were. They count as out of
  /// sight, like under a maximized editor: `codeHidesPanes`, `markdownCoveredPanes`.
  var readerFillsContent: Bool { readerExpanded && reader != nil }

  func openReader(_ path: String, project: UUID, line: Int?, from thread: UUID?) {
    if project != activeProjectID, projects.contains(where: { $0.id == project }) { switchProject(project) }
    if coveredByBoard { leaveBoards() }
    peek = nil
    terminalFilled = false
    let url = URL(fileURLWithPath: path).standardizedFileURL
    if let open = readers[project], open.url.map({ Self.sameFile($0, url) }) == true {
      if let line { open.jumpTo(line: line) } else { open.lineJump = nil }
      if open.loadError != nil { open.reloadFromDisk() }
      return
    }
    let doc = MarkdownDocument(url: url, mode: line == nil ? .preview : .edit)
    doc.readOnly = true
    doc.discussionThread = thread
    doc.editorActions = EditorActions(
      open: { _ in }, back: {}, zoom: { [weak self] in self?.zoomEditor($0) },
      settings: { [weak self] in self?.config.editor ?? EditorSettings() }, ask: { _, _ in }, handOff: { _ in })
    doc.load()
    if let line { doc.jumpTo(line: line) }
    let old = readers[project]
    withAnimation(Self.markdownAnimation) { readers[project] = doc }
    old?.close()
  }

  func closeReader() {
    guard let project = markdownProjectID, let doc = readers[project] else { return }
    let inside = readerFillsContent || FileReaderMarker.hasKeyboard
    withAnimation(Self.markdownAnimation) {
      readers[project] = nil
      readerExpanded = false
    }
    doc.close()
    if inside, let id = selection { focusComposer(id) }
  }

  /// Over the chats, and back beside them.
  func toggleReaderExpanded() {
    guard reader != nil else { return }
    withAnimation(Self.markdownAnimation) { readerExpanded.toggle() }
    if readerExpanded { FileReaderMarker.takeKeyboard() } else if let id = selection { focusComposer(id) }
  }

  /// Esc: one step back.
  func escapeReader() { if readerExpanded { toggleReaderExpanded() } else { closeReader() } }

  /// The same file in the editor, at the line being read.
  func openReaderInCode() {
    guard let doc = reader, let url = doc.url else { return }
    let line = doc.showsSource && doc.caret.lines.lowerBound > 1 ? doc.caret.lines.lowerBound : doc.lineJump?.line
    let thread = doc.discussionThread
    closeReader()
    openPanelDocument(url.path, line: line, from: thread)
  }

  /// Readers of files in a folder that was just removed, or of a project that is going.
  func forgetReaders(where gone: (_ project: UUID, _ path: String) -> Bool) {
    for (project, doc) in readers where gone(project, doc.url?.path ?? "") {
      readers[project] = nil
      doc.close()
    }
  }

  /// The file has edits in Code that aren't on disk, so what is read here isn't the latest.
  func hasUnsavedEdits(_ url: URL) -> Bool {
    markdownDock?.docs.contains { $0.isDirty && $0.url.map { Self.sameFile($0, url) } == true } == true
  }

  /// A link to a local file, clicked in `doc`'s preview.
  func openLink(_ path: String, in doc: MarkdownDocument) {
    let target = FileReference.resolve(path, cwd: doc.baseDirectory)
    let file = target?.absolutePath ?? path
    if let thread = doc.discussionThread, threadInfo(for: thread) != nil {
      openFile(target?.line.map { "\(file):\($0)" } ?? file, in: thread)
    } else {
      openFile(file, in: doc.baseDirectory, line: target?.line)
    }
  }
}

extension MarkdownDocument {
  /// The text itself is on screen, not a rendering of it.
  var showsSource: Bool { !isMedia && mode != .preview }
}

/// Puts the reader beside `content`, or over it when expanded. Either way `content` keeps the
/// width it has beside a docked reader, so expanding lays no chat out again.
struct FileReaderHost<Content: View>: View {
  @Environment(AppModel.self) private var model
  @AppStorage("readerWidth") private var stored: Double = 0
  @State private var live: CGFloat?
  @ViewBuilder let content: Content
  private static var defaultWidth: CGFloat { 420 }

  var body: some View {
    GeometryReader { proxy in
      let doc = model.reader, full = proxy.size.width, expanded = model.readerFillsContent
      let width = InspectorGeometry.clamp(live ?? (stored > 0 ? CGFloat(stored) : Self.defaultWidth), viewport: full)
      let taken = doc == nil ? 0 : width + PanelResizeHandle.width
      ZStack(alignment: .topLeading) {
        content
          .frame(width: max(0, full - taken), height: proxy.size.height)
          .allowsHitTesting(!expanded)
          .accessibilityHidden(expanded)
          .environment(\.workspaceCovered, expanded)
        if let doc {
          HStack(spacing: 0) {
            if !expanded {
              PanelResizeHandle(label: "Resize file", panelWidth: width) { live = $0 } end: {
                if live != nil { stored = Double(width) }
                live = nil
              } reset: {
                stored = 0
              }
            }
            FileReaderPanel(doc: doc, expanded: expanded, width: expanded ? full : width).id(doc.id)
          }
          .frame(width: expanded ? full : taken, height: proxy.size.height)
          .offset(x: expanded ? 0 : full - taken)
          .transition(.move(edge: .trailing))
          .zIndex(1)
        }
      }
    }
    .clipped()
  }
}

private struct FileReaderPanel: View {
  @Environment(AppModel.self) private var model
  @Bindable var doc: MarkdownDocument
  let expanded: Bool
  let width: CGFloat

  var body: some View {
    VStack(spacing: 0) {
      header
      Hairline()
      if doc.loaded, doc.missing { note("This file was moved or deleted.") }
      if let url = doc.url, model.hasUnsavedEdits(url) { note("You have unsaved edits to this file in Code.") }
      content.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .background(Theme.bg)
    .background { FileReaderMarker(escape: { model.escapeReader() }) }
    .task(id: doc.missing) {
      // The watcher gives up on a file that stays missing.
      while doc.missing, !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1.5))
        doc.recheckMissing()
      }
    }
  }

  private var header: some View {
    HStack(spacing: 6) {
      if let path = doc.url?.path {
        Image(systemName: FileIcon.symbol(for: path)).font(.system(size: 11)).foregroundStyle(FileIcon.color(for: path))
      }
      Text(doc.title).font(Theme.ui(12, .semibold)).foregroundStyle(Theme.text)
        .lineLimit(1).truncationMode(.middle)
        .help(doc.url.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "")
      Spacer(minLength: 4)
      if let viewer = doc.shownViewer { MediaControls(viewer: viewer, width: width - 220) }
      if !doc.modes.isEmpty {
        let source = doc.showsSource
        ChromeIconButton(
          symbol: source ? EditorMode.preview.markdownSymbol : EditorMode.edit.markdownSymbol,
          help: source ? "Show the preview" : "Show the source", size: 22, iconSize: 10.5
        ) {
          doc.mode = source ? .preview : .edit
        }
      }
      Button { model.openReaderInCode() } label: {
        Text("Open in Code").font(Theme.ui(11, .medium)).foregroundStyle(Theme.textDim)
          .padding(.horizontal, 7).frame(height: 21)
          .outlined(Theme.raised, radius: Theme.radius)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .fixedSize()
      .help("Edit this file in Code")
      ChromeIconButton(
        symbol: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
        help: expanded ? "Back beside the chat" : "Expand over the chat", size: 22, iconSize: 10.5
      ) { model.toggleReaderExpanded() }
      ChromeIconButton(symbol: "xmark", help: "Close file", size: 22, iconSize: 10) { model.closeReader() }
    }
    .padding(.leading, 12).padding(.trailing, 6)
    .frame(height: 34)
    .background(Theme.sidebar)
  }

  private func note(_ text: String) -> some View {
    VStack(spacing: 0) {
      Text(text).font(Theme.ui(11.5)).foregroundStyle(Theme.text)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Theme.amber.opacity(0.12))
      Hairline()
    }
  }

  @ViewBuilder private var content: some View {
    if let error = doc.loadError {
      VStack(spacing: 8) {
        Image(systemName: "exclamationmark.triangle").font(.system(size: 18))
        Text(error).font(Theme.ui(12.5)).multilineTextAlignment(.center)
        HStack(spacing: 8) {
          Button("Try Again") { doc.reloadFromDisk() }
          if let url = doc.url, !doc.missing { Button("Open Externally") { model.openInExternalEditor(url) } }
        }
        .font(Theme.ui(11.5))
      }
      .foregroundStyle(Theme.textMuted)
      .padding(20)
    } else if !doc.loaded || doc.isMedia && doc.media == nil {
      ProgressView().controlSize(.small)
    } else if let media = doc.media {
      MediaViewerView(viewer: media, wantsKeyboard: { false })
    } else if doc.showsSource {
      CodeEditorView(
        host: doc.editor, focus: false, focusRequests: 0, wantsKeyboard: { false }, leads: true,
        settings: model.config.editor, asking: false, closeAsk: {})
    } else if doc.isSVG {
      SVGPreview(doc: doc, wantsKeyboard: { false })
    } else if doc.isCSV, let url = doc.url {
      CSVDocumentPreview(
        text: doc.text, revision: doc.textRevision, path: url.path, project: model.newThreadTarget, threadID: nil,
        document: doc, onDiscuss: { doc.discussionThread = $0 })
    } else {
      MarkdownDocumentView(
        text: doc.text, directory: doc.baseDirectory, acceptsLine: true,
        linkOwner: "file-reader-\(ObjectIdentifier(doc).hashValue)"
      ) { model.openLink($0, in: doc) }
    }
  }
}

/// Behind the reader: tells by place whether the keyboard or a click is in it, and holds the
/// keyboard where nothing in it does, so that Esc and ⌘W are the reader's after a click there.
struct FileReaderMarker: NSViewRepresentable {
  let escape: () -> Void
  @MainActor private static weak var current: MarkerView?

  func makeNSView(context: Context) -> MarkerView { MarkerView() }
  func updateNSView(_ view: MarkerView, context: Context) { view.escape = escape }

  @MainActor static var hasKeyboard: Bool {
    guard let current, let window = current.window, let focused = FocusedRect.of(window) else { return false }
    // Chats lie under an expanded reader, so where they are says nothing.
    if let view = window.firstResponder as? NSView, MarkdownPanelHitArea.isPane(view) { return false }
    return FocusedRect.contains(current, focused)
  }

  @MainActor static func contains(_ event: NSEvent) -> Bool { current?.contains(event) ?? false }
  @MainActor static func pressEscape() { current?.escape?() }

  @MainActor static func takeKeyboard() {
    guard let current, !hasKeyboard else { return }
    current.window?.makeFirstResponder(current)
  }

  final class MarkerView: NSView {
    var escape: (() -> Void)?
    private var monitor: Any?

    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func cancelOperation(_ sender: Any?) { escape?() }
    override func keyDown(with event: NSEvent) {
      if event.keyCode == 53 { escape?() } else { super.keyDown(with: event) }
    }

    func contains(_ event: NSEvent) -> Bool {
      event.window === window && !isHiddenOrHasHiddenAncestor && visibleBounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
      guard window != nil else { return }
      FileReaderMarker.current = self
      monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
        guard let self, self.contains(event) else { return event }
        // Once the click has landed: code and pictures take the keyboard themselves.
        DispatchQueue.main.async { [weak self] in
          guard let self, self.window != nil, FileReaderMarker.current === self else { return }
          FileReaderMarker.takeKeyboard()
        }
        return event
      }
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
  }
}
