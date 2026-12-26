import AppKit
import SwiftUI
import WalrusCore

/// Reading a file in Agents, beside the chats: opening one there must not move the user to Code.
/// One read-only file per project, apart from the editor's tabs.
extension AppModel {
  /// Only while Agents is what the window shows.
  var reader: MarkdownDocument? {
    guard markdownDock?.isShown != true, !coveredByBoard else { return nil }
    return markdownProjectID.flatMap { readers[$0] }
  }

  /// It lies over the chats, which stay mounted and laid out. They count as out of sight, like
  /// under a maximized editor: `codeHidesPanes`, `markdownCoveredPanes`.
  var readerFillsContent: Bool { readerExpanded && reader != nil }

  /// Always in the project on screen: going to the file's own could mean Code.
  func openReader(_ path: String, line: Int?, from thread: UUID?) {
    guard let project = markdownProjectID else { return }
    if coveredByBoard { leaveBoards() }
    peek = nil
    terminalFilled = false
    let url = URL(fileURLWithPath: path).standardizedFileURL
    if let open = readers[project], open.url.map({ Self.sameFile($0, url) }) == true {
      if let thread { open.discussionThread = thread }
      if let line { open.jumpTo(line: line) } else { open.lineJump = nil }
      if open.loadError != nil { open.reloadFromDisk() }
      return
    }
    let doc = makeReader(url, line: line, from: thread)
    let old = readers[project]
    withAnimation(Self.markdownAnimation) { readers[project] = doc }
    old?.close()
  }

  private func makeReader(_ url: URL, line: Int?, from thread: UUID?) -> MarkdownDocument {
    let doc = MarkdownDocument(url: url, mode: line == nil ? .preview : .edit)
    doc.readOnly = true
    doc.discussionThread = thread
    doc.editorActions = EditorActions(
      open: { _ in }, back: {}, zoom: { [weak self] in self?.zoomEditor($0) },
      settings: { [weak self] in self?.config.editor ?? EditorSettings() }, ask: { _, _ in }, handOff: { _ in })
    doc.load()
    if let line { doc.jumpTo(line: line) }
    return doc
  }

  /// - Parameter refocus: give the chats the keyboard back if the reader had it.
  func closeReader(refocus: Bool = true) {
    guard let project = markdownProjectID, let doc = readers[project] else { return }
    let inside = refocus && (readerFillsContent || FileReaderMarker.hasKeyboard)
    withAnimation(Self.markdownAnimation) {
      readers[project] = nil
      readerExpanded = false
    }
    doc.close()
    if inside { returnKeyboardFromReader() }
  }

  func toggleReaderExpanded() {
    guard let doc = reader else { return }
    withAnimation(Self.markdownAnimation) { readerExpanded.toggle() }
    if !readerExpanded {
      returnKeyboardFromReader()
    } else if doc.showsSource {
      doc.editor.takeKeyboard()
    } else {
      // Even from selected prose, which hands what is typed back to the chat it came from.
      FileReaderMarker.takeKeyboard(force: true)
    }
  }

  private func returnKeyboardFromReader() {
    if let project = newChatProject {
      focusComposer(project)  // a new chat answers to its project
    } else if let id = workspace.active {
      focusPaneContent(id)
    } else if let project = newThreadTarget?.id {
      focusComposer(project)
    }
  }

  /// In the text itself, which has a find bar.
  func findInReader() -> Bool {
    guard let doc = reader, !terminalFillsContent, readerExpanded || FileReaderMarker.hasKeyboard else { return false }
    guard !doc.isMedia, doc.loaded, doc.loadError == nil else {
      NSSound.beep()
      return true
    }
    doc.mode = .edit
    Task { @MainActor in
      // Coming from a preview, the text is yet to be mounted.
      for _ in 0..<25 where doc.editor.text.window == nil { try? await Task.sleep(for: .milliseconds(20)) }
      guard doc.editor.text.window != nil else { return }
      doc.editor.takeKeyboard()
      let item = NSMenuItem()
      item.tag = NSTextFinder.Action.showFindInterface.rawValue
      doc.editor.text.performTextFinderAction(item)
    }
    return true
  }

  /// Esc: one step back.
  func escapeReader() { if readerExpanded { toggleReaderExpanded() } else { closeReader() } }

  /// At the line being read.
  func openReaderInCode() {
    guard let doc = reader, let url = doc.url else { return }
    let line = doc.lineBeingRead
    let thread = doc.discussionThread
    closeReader(refocus: false)
    openPanelDocument(url.path, line: line, from: thread)
  }

  /// Readers of files in a folder that was just removed, or of a project that is going.
  func forgetReaders(where gone: (_ project: UUID, _ path: String) -> Bool) {
    for (project, doc) in readers where gone(project, doc.url?.path ?? "") {
      if project == markdownProjectID { readerExpanded = false }
      readers[project] = nil
      doc.close()
    }
  }

  /// The file has unsaved edits in Code, so what is read here isn't the latest.
  func hasUnsavedEdits(_ url: URL) -> Bool {
    markdownDock?.docs.contains { $0.isDirty && $0.url.map { Self.sameFile($0, url) } == true } == true
  }

  /// Follows a file being read to its new name, or closes it when that is nil (the Trash).
  func moveReaders(from old: URL, to new: URL?) {
    for (project, doc) in readers where doc.url.map({ Self.sameFile($0, old) || $0.path == old.standardizedFileURL.path }) == true {
      guard let new else {
        forgetReaders { id, _ in id == project }
        continue
      }
      // In place: it may not be on screen, and what is stays.
      readers[project] = makeReader(new, line: doc.lineBeingRead, from: doc.discussionThread)
      doc.close()
    }
  }

  func openLink(_ path: String, in doc: MarkdownDocument) {
    let target = FileReference.resolve(path, cwd: doc.baseDirectory)
    let file = target?.absolutePath ?? path
    if doc.readOnly {
      openDocument(file, project: nil, line: target?.line, from: doc.discussionThread)
    } else if let thread = doc.discussionThread, threadInfo(for: thread) != nil {
      openFile(target?.line.map { "\(file):\($0)" } ?? file, in: thread)
    } else {
      openFile(file, in: doc.baseDirectory, line: target?.line)
    }
  }
}

extension MarkdownDocument {
  /// The text itself is on screen, not a rendering of it.
  var showsSource: Bool { !isMedia && mode != .preview }
  /// Nil at the top, where it opens anyway.
  var lineBeingRead: Int? { showsSource && caret.lines.lowerBound > 1 ? caret.lines.lowerBound : lineJump?.line }
}

/// Puts the reader beside `content`, or over it when expanded. `content` keeps the width it has
/// beside a docked reader, so expanding lays no chat out again.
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
    .background { FileReaderMarker(expanded: expanded) }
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
      if let viewer = doc.shownViewer { MediaControls(viewer: viewer, width: width - 180).fixedSize() }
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
        Group {
          if width >= 360 { Text("Open in Code") } else { Image(systemName: "curlybraces") }
        }
          .font(Theme.ui(11, .medium)).foregroundStyle(Theme.textDim)
          .padding(.horizontal, 7).frame(height: 21)
          .outlined(Theme.raised, radius: Theme.radius)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .fixedSize()
      .help("Edit this file in Code")
      .accessibilityLabel("Open in Code")
      moreMenu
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

  private var moreMenu: some View {
    Menu {
      if let media = doc.media, media.isPicture {
        Button("Copy Image") { media.copyPicture() }
        Divider()
      }
      if let url = doc.url {
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        Button(doc.isMedia ? "Open in Its App" : "Open in External Editor") {
          model.openInExternalEditor(url, line: doc.showsSource ? doc.caret.lines.lowerBound : nil)
        }
        Button("Copy Path") { NSPasteboard.copyText(url.path) }
        Divider()
        Button("Reload from Disk") { doc.reloadFromDisk() }
      }
    } label: {
      paneBarIcon("ellipsis")
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("More")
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
        joinsLines: doc.url.map { FileReference.isMarkdown($0.path) } ?? true,
        linkOwner: "file-reader-\(ObjectIdentifier(doc).hashValue)",
        refreshToken: doc.reloads
      ) { model.openLink($0, in: doc) }
    }
  }
}

/// Behind the reader: tells by place whether the keyboard or a click is in it, and holds the
/// keyboard where nothing in it does, so Esc and ⌘W are the reader's after a click there.
struct FileReaderMarker: NSViewRepresentable {
  @Environment(AppModel.self) private var model
  let expanded: Bool
  @MainActor private static weak var current: MarkerView?

  func makeNSView(context: Context) -> MarkerView { MarkerView() }
  func updateNSView(_ view: MarkerView, context: Context) {
    view.model = model
    view.expanded = expanded
  }

  @MainActor static var hasKeyboard: Bool {
    guard let current, let window = current.window, let focused = FocusedRect.of(window) else { return false }
    // Chats lie under an expanded reader, so where they are says nothing.
    if let view = window.firstResponder as? NSView, MarkdownPanelHitArea.isPane(view) { return false }
    return FocusedRect.contains(current, focused)
  }

  @MainActor static func contains(_ event: NSEvent) -> Bool { current?.isUnder(event) ?? false }
  @MainActor static func pressEscape() { current?.model?.escapeReader() }

  @MainActor static func takeKeyboard(force: Bool = false) {
    guard let current, !current.covered, force || !hasKeyboard else { return }
    current.window?.makeFirstResponder(current)
  }

  final class MarkerView: EventMonitorView {
    weak var model: AppModel?
    var expanded = false
    /// The terminal panel or the palette lies over it and has the clicks and the keyboard.
    var covered: Bool { model.map { $0.terminalFillsContent || $0.showPalette } ?? true }

    override var observed: NSEvent.EventTypeMask { [.leftMouseDown, .keyDown] }
    override var acceptsFirstResponder: Bool { true }
    override func cancelOperation(_ sender: Any?) { model?.escapeReader() }
    override func keyDown(with event: NSEvent) {
      if event.keyCode == 53 { model?.escapeReader() } else { super.keyDown(with: event) }
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard window != nil else { return }
      FileReaderMarker.current = self
      // Mounted over the chats (another file, or back from Code): nothing else holds the keyboard.
      DispatchQueue.main.async { [weak self] in
        if self?.window != nil, self?.expanded == true { FileReaderMarker.takeKeyboard() }
      }
    }

    override func observe(_ event: NSEvent) -> NSEvent? {
      guard event.window === window, !covered else { return event }
      if event.type == .keyDown { return handlesEscape(event) ? nil : event }
      if isUnder(event) {
        // Once the click has landed: code and pictures take the keyboard themselves.
        DispatchQueue.main.async { [weak self] in
          if let self, self.window != nil, FileReaderMarker.current === self { FileReaderMarker.takeKeyboard() }
        }
      }
      return event
    }

    /// Pictures, tables and selected prose have no use for Esc of their own. A find field does.
    func handlesEscape(_ event: NSEvent) -> Bool {
      guard event.keyCode == 53, event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
        window?.attachedSheet == nil, expanded || FileReaderMarker.hasKeyboard,
        (window?.firstResponder as? NSTextView)?.isFieldEditor != true
      else { return false }
      model?.escapeReader()
      return true
    }
  }
}
