import AppKit
import SwiftUI
import WalrusCore

/// The workspace as the agents' split, or in Code view as one chat with the editor on its left
/// (`MarkdownDockGeometry`). The workspace keeps one structure either way and is only moved
/// aside, so its panes never remount when the view changes.
struct MarkdownDockHost<Content: View>: View {
  @Environment(AppModel.self) private var model
  let root: WorkspaceNode?
  @ViewBuilder let content: Content
  /// The editor's share while the chat's edge is dragged; committed when the drag ends.
  @State private var liveFraction: Double?

  var body: some View {
    GeometryReader { proxy in
      let dock = model.markdownDock
      let shown = dock?.isShown == true
      let placement = MarkdownDockGeometry.placement(
        viewport: proxy.size.width, alone: dock?.alone ?? false, widthFraction: liveFraction ?? dock?.widthFraction,
        prose: dock?.isProse ?? false)
      let panes = root?.threadIDs ?? []
      let headed = shown && placement.mode == .push
      ZStack(alignment: .topLeading) {
        VStack(spacing: 0) {
          if headed { ChatSwitcher(panes: panes) }
          content.frame(maxHeight: .infinity)
        }
        .frame(width: shown ? placement.workspaceWidth(in: proxy.size.width) : proxy.size.width,
               height: proxy.size.height)
        .offset(x: shown && placement.mode == .push ? placement.width : 0)
        // Behind an editor that fills the window it would still take clicks and VoiceOver.
        .allowsHitTesting(!(shown && placement.mode == .cover))
        .accessibilityHidden(shown && placement.mode == .cover)
        .environment(\.workspaceCovered, shown && placement.mode == .cover || model.terminalFillsContent || model.readerFillsContent)
        if shown, let dock {
          MarkdownPanel(
            dock: dock, mode: placement.mode, width: placement.width, viewport: proxy.size.width,
            liveFraction: $liveFraction)
            .frame(width: placement.width, height: proxy.size.height)
            .transition(.opacity)
            .zIndex(3)
        }
      }
      // The chat went out of sight, or this came back (a board closed, a relaunch) with it so. A
      // keyboard left in it would type unseen, so it goes to the editor.
      .onChange(of: shown && placement.mode == .cover, initial: true) { _, alone in
        guard alone, let dock else { return }
        DispatchQueue.main.async {
          // Still so: the chat may have been asked for again since.
          guard model.codeHidesPanes, !model.terminalFillsContent, MarkdownPanelHitArea.paneHoldsKeyboard || MarkdownPanelHitArea.nothingHoldsKeyboard
          else { return }
          dock.takeKeyboard()
        }
      }
    }
  }
}

extension EnvironmentValues {
  /// The editor fills the window over the panes. They stay mounted, and a composer or terminal
  /// that had the keyboard would take it back on its next update, so they are told.
  var workspaceCovered: Bool {
    get { self[WorkspaceCoveredKey.self] }
    set { self[WorkspaceCoveredKey.self] = newValue }
  }
}

private struct WorkspaceCoveredKey: EnvironmentKey {
  static let defaultValue = false
}

/// The editor panel: its panes, or in too small an area the one in use, and the edge it shares
/// with the chat.
struct MarkdownPanel: View {
  let dock: MarkdownDock
  let mode: MarkdownDockGeometry.Mode
  let width: CGFloat
  let viewport: CGFloat
  @Binding var liveFraction: Double?

  var body: some View {
    HStack(spacing: 0) {
      EditorPanesView(dock: dock, handle: mode == .push ? PanelResizeHandle.width : 0).themedSurface(.content)
      // The chat's leading edge, so it asks for the chat's width; the editor's share is saved.
      if mode == .push {
        PanelResizeHandle(label: "Resize chat", panelWidth: viewport - width) { asked in
          liveFraction = MarkdownDockGeometry.fraction(width: viewport - asked, viewport: viewport)
        } end: {
          if let liveFraction { dock.widthFraction = liveFraction }
          liveFraction = nil
        } reset: {
          dock.widthFraction = nil
        }
      }
    }
    .background(Theme.bg)
  }
}

/// A pane with no file open.
struct EditorEmptyState: View {
  @Environment(AppModel.self) private var model
  /// Whether its pane is the one in use.
  let inUse: Bool

  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: "curlybraces").font(.system(size: 26, weight: .light)).foregroundStyle(Theme.textFaint)
      Text("Pick a file to read or edit").font(Theme.ui(13, .medium)).foregroundStyle(Theme.textDim)
      // Under each other in a narrow pane.
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) { actions }.fixedSize()
        VStack(spacing: 8) { actions }
      }
      .controlSize(.small)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Theme.bg)
  }

  @ViewBuilder private var actions: some View {
    // The palette and the side panel list a chat's checkout; without a chat there is none.
    if model.workPlace != nil {
      Button("Go to File…") { model.paletteScope = .files }.help("⌘P")
      if model.offersInspector { Button("Review Changes") { model.openChanges() }.help("⇧⌘D") }
      // The rail has the button for them, except when the editor covers it. Only the pane in use
      // shows it, so there are never two. The others keep its place: pressing the mouse in a pane
      // puts it in use, and the button being clicked must not move away.
      if model.editorMaximized {
        Button("Browse Files") { model.showFiles() }.help("⇧⌘E")
          .opacity(inUse ? 1 : 0).disabled(!inUse).accessibilityHidden(!inUse)
      }
    } else {
      Button("Open File…") { model.choosePanelDocuments(contentTypes: [.item]) }
      Button("New Markdown File") { model.newMarkdown() }
    }
  }
}

// MARK: - Tabs

/// One pane's tabs, with its buttons. Maximizing, which is for the whole editor, is on
/// the bar at the top right only.
struct MarkdownTabBar: View {
  @Environment(AppModel.self) private var model
  @Environment(\.editorDropTarget) private var dropTarget
  @Environment(ChromeGitMonitor.self) private var git: ChromeGitMonitor?
  let dock: MarkdownDock
  let pane: EditorPanes.Pane
  let width: CGFloat
  /// The one pane there is room for: the others are a click away at the start of the bar.
  let alone: Bool
  @State private var tabsWidth: CGFloat = 0

  static let height: CGFloat = 29
  /// The row under the tabs: a file's path or the branch of the changes. One height, so that
  /// panes side by side line up.
  static let headerHeight: CGFloat = 32

  var body: some View {
    let docs = pane.tabs.compactMap(dock.doc)
    // Told apart from the files of every pane: two named alike are often why there are two.
    let names = Dictionary(
      zip(dock.docs.map(\.id), EditorTabTitle.titles(dock.docs.map { $0.url?.path ?? $0.title })), uniquingKeysWith: { a, _ in a })
    let inUse = dock.panes.focused == pane.id
    let showsChanges = dock.panes.changesPane == pane.id && model.workPlace != nil
    // First in the first pane, and in the pane that has them on show.
    let hasChanges = dock.panes.ids.first == pane.id || showsChanges || alone
    VStack(spacing: 0) {
      HStack(spacing: 4) {
        if alone, dock.panes.count > 1 { EditorPaneNumbers(dock: dock).padding(.leading, 6) }
        if hasChanges, model.offersInspector, let thread = model.workPlace {
          // Outside the scrolling tabs, so it is always in the same place. The count is the
          // window's own git poll; before that has an answer there is none.
          ChangesTab(count: git?.cwd == thread.cwd ? git?.summary?.changed ?? 0 : 0, selected: showsChanges) {
            dock.focusPane(pane.id)
            dock.showsChanges = true
          }
          .padding(.leading, 6)
          if !docs.isEmpty { Rectangle().fill(Theme.border).frame(width: 1, height: 14) }
        }
        ScrollViewReader { scroller in
          ScrollView(.horizontal) {
            HStack(spacing: 2) {
              ForEach(docs) { doc in
                MarkdownTab(
                  doc: doc, dock: dock, pane: pane.id, title: names[doc.id] ?? doc.title,
                  selected: !showsChanges && doc.id == pane.selected, inUse: inUse).id(doc.id)
              }
              // What the tabs leave free, as wide as the bar has room for.
              Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { model.toggleMaximizedEditor() }
                .accessibilityHidden(true)
            }
            .padding(.horizontal, hasChanges && model.workPlace != nil && model.offersInspector ? 0 : 6)
            .frame(minWidth: tabsWidth)
          }
          .scrollIndicators(.never)
          .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { tabsWidth = $0 }
          .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(EditorDropTarget.space)) } action: { frame in
            dropTarget?.setBarFrame(frame, for: pane.id)
          }
          // The tab you are in is never the one cut off.
          .onChange(of: pane.selected, initial: true) { _, id in
            if let id { DispatchQueue.main.async { scroller.scrollTo(id) } }
          }
          .onChange(of: docs.count) { if let id = pane.selected { scroller.scrollTo(id) } }
        }
        openMenu
        if width >= 300 { splitMenu }
        if dock.panes.count > 1 {
          // In sight on every pane: an empty one has no tab to close.
          barButton("xmark", help: "Close Pane, Keep Its Files") { dock.dissolvePane(pane.id) }
        }
        if !alone, dock.panes.topTrailing != pane.id {
          Color.clear.frame(width: 1)
        } else if dock.maximized {
          // Leaving a maximized editor is always spelled out: everything else is off screen.
          restoreButton.padding(.trailing, 6)
        } else {
          barButton("arrow.up.left.and.arrow.down.right", help: "Maximize Editor", keys: "⇧⌘↩") {
            model.toggleMaximizedEditor()
          }
          .padding(.trailing, 5)
        }
      }
      .frame(height: Self.height - 1)
      .background(Theme.sidebar)
      .overlay(alignment: .top) {
        if dock.focused, inUse { Rectangle().fill(Theme.accent).frame(height: 2) }
      }
      Hairline()
    }
  }

  private var restoreButton: some View {
    Button { model.toggleMaximizedEditor() } label: {
      HStack(spacing: 5) {
        Image(systemName: "arrow.down.right.and.arrow.up.left").font(.system(size: 9.5, weight: .semibold))
        Text("Restore").font(Theme.ui(11, .semibold))
      }
      .foregroundStyle(Theme.text)
      .padding(.horizontal, 8)
      .frame(height: 21)
      .outlined(Theme.raised, radius: Theme.radius)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .fixedSize()
    .help("Bring back the chat and side panels (⇧⌘↩)")
    .accessibilityLabel("Restore Editor")
  }

  private var openMenu: some View {
    Menu {
      Button("Go to File… (⌘P)") {
        dock.focusPane(pane.id)
        model.paletteScope = .files
      }.disabled(model.workPlace == nil)
      Button("New Markdown File") {
        dock.focusPane(pane.id)
        model.newMarkdown()
      }
      if width < 300 {
        Divider()
        EditorPaneCommands(dock: dock, pane: pane.id)
      }
    } label: {
      paneBarIcon("plus")
    }
    .menuStyle(.button).buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("Open or make a file")
    .accessibilityLabel("Open or make a file")
  }

  private var splitMenu: some View {
    Menu { EditorPaneCommands(dock: dock, pane: pane.id) } label: {
      paneBarIcon("rectangle.split.2x1")
    }
    .menuStyle(.button).buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("Split the editor (⌘\\)")
    .accessibilityLabel("Split the editor")
  }

  private func barButton(
    _ symbol: String, help: String, keys: String? = nil, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      paneBarIcon(symbol)
    }
    .buttonStyle(.plain)
    .help(keys.map { "\(help) (\($0))" } ?? help)
    .accessibilityLabel(help)
  }
}

/// The first tab, always there beside a chat: what has changed in that chat's checkout.
private struct ChangesTab: View {
  let count: Int
  let selected: Bool
  let action: () -> Void
  @State private var hovered = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 5) {
        Image(systemName: "plusminus").font(.system(size: 10, weight: .medium))
          .foregroundStyle(selected ? Theme.accent : Theme.textMuted)
        Text("Changes")
          .font(Theme.ui(11.5, selected ? .semibold : .medium))
          .foregroundStyle(selected ? Theme.text : Theme.textDim)
        if count > 0 {
          Text("\(count)").font(Theme.mono(10)).foregroundStyle(Theme.amber)
        }
      }
      .padding(.horizontal, 8)
      .frame(height: 22)
      .background(
        selected ? Theme.bg : (hovered ? Theme.raised : .clear), in: RoundedRectangle(cornerRadius: Theme.radius))
      .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(selected ? Theme.border : .clear, lineWidth: 1))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .fixedSize()
    .onHover { hovered = $0 }
    .help("What has changed in this chat’s checkout (⇧⌘D)")
    .accessibilityLabel(count > 0 ? "Changes, \(count) files" : "Changes")
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

private struct MarkdownTab: View {
  @Environment(AppModel.self) private var model
  @Environment(\.editorDropTarget) private var dropTarget
  let doc: MarkdownDocument
  let dock: MarkdownDock
  let pane: UUID
  /// The file name, with a folder when another tab has the same one.
  let title: String
  let selected: Bool
  /// In the pane that has the user's attention; the colors of the others are quieter.
  let inUse: Bool
  @State private var hovered = false
  @State private var closeHovered = false

  var body: some View {
    HStack(spacing: 5) {
      Group {
        if doc.isCode || doc.isMedia, let url = doc.url {
          Image(systemName: FileIcon.symbol(for: url.path)).font(.system(size: 10.5))
            .foregroundStyle(FileIcon.color(for: url.path))
        } else if doc.isCSV {
          Image(systemName: "tablecells").font(.system(size: 11))
        } else {
          MarkdownGlyph().frame(width: 13, height: 8)
        }
      }
      .foregroundStyle(selected && inUse ? Theme.accent : Theme.textMuted)
      Text(title)
        .font(Theme.ui(11.5, selected ? .semibold : .medium))
        .foregroundStyle(selected ? Theme.text : Theme.textDim)
        .lineLimit(1).truncationMode(.middle)
        .frame(maxWidth: 170)
        .fixedSize()  // its own width: the bar's free space is a tab's neighbor, not its room
      ZStack {
        // Unsaved: a dot, which turns into the close button on hover (like most editors).
        if doc.isDirty && !hovered {
          Circle().fill(Theme.textDim).frame(width: 6, height: 6)
        } else {
          Button { model.closeMarkdown(doc, in: dock, pane: pane) } label: {
            Image(systemName: "xmark")
              .font(.system(size: 8, weight: .bold))
              .foregroundStyle(closeHovered ? Theme.text : Theme.textMuted)
              .frame(width: 15, height: 15)
              .background(closeHovered ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.corner(3)))
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .onHover { closeHovered = $0 }
          .opacity(hovered || selected ? 1 : 0)
          .help("Close")
          .accessibilityLabel("Close \(doc.title)")
        }
      }
      .frame(width: 15, height: 15)
    }
    .padding(.leading, 8).padding(.trailing, 4)
    .frame(height: 22)
    .background(
      selected ? Theme.bg : (hovered ? Theme.raised : .clear),
      in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay(
      RoundedRectangle(cornerRadius: Theme.radius)
        .stroke(selected ? Theme.border : .clear, lineWidth: 1))
    .contentShape(Rectangle())
    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(EditorDropTarget.space)) } action: { frame in
      dropTarget?.setTabFrame(frame, for: doc.id, in: pane)
    }
    .onTapGesture { dock.select(doc.id, in: pane) }
    .modifier(EditorTabDragSource(tab: doc.id, pane: pane, title: title))
    .onHover { hovered = $0 }
    .help(doc.url.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "Not saved yet")
    .contextMenu {
      Button("Close") { model.closeMarkdown(doc, in: dock, pane: pane) }
      Button("Close Other Tabs") { model.closeOtherMarkdown(than: doc, in: dock, pane: pane) }
        .disabled((dock.panes.pane(pane)?.tabs.count ?? 0) < 2)
      Divider()
      EditorTabPaneMenu(dock: dock, tab: doc.id, pane: pane)
      if let url = doc.url {
        Divider()
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        Button("Copy Path") { NSPasteboard.copyText(url.path) }
      }
    }
  }
}

// MARK: - Document

struct MarkdownDocumentPane: View {
  @Environment(AppModel.self) private var model
  @Bindable var doc: MarkdownDocument
  let dock: MarkdownDock
  let pane: UUID
  let width: CGFloat
  /// The preview trails typing slightly so long documents stay responsive.
  @State private var previewText: String

  /// This pane has the user's attention: its shortcuts answer, and its editor gets the keyboard.
  private var inUse: Bool { dock.focused && dock.panes.focused == pane }

  init(doc: MarkdownDocument, dock: MarkdownDock, pane: UUID, width: CGFloat) {
    self.doc = doc
    self.dock = dock
    self.pane = pane
    self.width = width
    _previewText = State(initialValue: doc.text)
  }

  var body: some View {
    VStack(spacing: 0) {
      MarkdownToolbar(doc: doc, width: width, save: save, saveAs: saveAs, reload: confirmReload)
      if doc.changedOnDisk { diskBanner }
      if let error = doc.saveError { errorBanner(error) }
      content
    }
    .onAppear { doc.load() }  // a tab restored from the last launch is read when first shown
    .onChange(of: doc.loadError) { _, error in
      if error != nil, doc.missing, doc.restored { model.removeMarkdown(doc, from: dock) }
    }
    .task(id: doc.missing) {
      // The watcher gives up on a file that stays missing: look for it while it's shown.
      while doc.missing, !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1.5))
        doc.recheckMissing()
      }
    }
    .task(id: doc.isCSV || doc.isCode || doc.isMedia ? nil : doc.text) {
      guard !doc.isCSV, !doc.isCode, !doc.isMedia, previewText != doc.text else { return }
      if doc.mode == .split { try? await Task.sleep(for: .milliseconds(150)) }
      if !Task.isCancelled { previewText = doc.text }
    }
    .background {
      // ⌘S and friends belong to the panel while the user is working in it.
      if inUse {
        Group {
          if doc.canSave {
            Button("Save") { save() }.keyboardShortcut("s", modifiers: .command)
            Button("Save As") { saveAs() }.keyboardShortcut("s", modifiers: [.command, .shift])
          }
          if !doc.modes.isEmpty {
            Button("Cycle View") { doc.mode = doc.nextMode }.keyboardShortcut("p", modifiers: [.command, .shift])
          }
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
      }
    }
  }

  /// The user is in the panel, with nothing over it that has the keyboard.
  private func takesKeyboard() -> Bool {
    inUse && model.peek == nil && !model.terminalFillsContent && !model.showPalette && model.mainWindow?.attachedSheet == nil
  }

  private func save() {
    MarkdownPanelActions.save(doc, in: model.mainWindow, tidy: true)
  }

  private func saveAs() {
    MarkdownPanelActions.saveAs(doc, in: model.mainWindow)
  }

  @ViewBuilder private var content: some View {
    if let error = doc.loadError {
      VStack(spacing: 8) {
        Image(systemName: "exclamationmark.triangle").font(.system(size: 18)).foregroundStyle(Theme.textMuted)
        Text(error).font(Theme.ui(12.5)).foregroundStyle(Theme.textMuted).multilineTextAlignment(.center)
        HStack(spacing: 8) {
          Button("Try Again") { doc.reloadFromDisk() }
          // Binary, too large, or another encoding: something else can show it.
          if let url = doc.url, !doc.missing { Button("Open Externally") { model.openInExternalEditor(url) } }
        }
        .font(Theme.ui(11.5))
      }
      .padding(20)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if !doc.loaded {
      // Read off the main thread; typing before it arrives would be overwritten.
      ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if doc.isMedia || doc.isSVG && doc.mode == .preview, !dock.panes.leads(pane, for: doc.id) {
      // One drawing, with its page and zoom: it is where the user is.
      Text("Shown in the other pane. Click to have it here.").font(Theme.ui(12.5)).foregroundStyle(Theme.textMuted)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if doc.isMedia {
      if let media = doc.media {
        MediaViewerView(viewer: media, wantsKeyboard: takesKeyboard)
      } else {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    } else if doc.isSVG, doc.mode == .preview {
      SVGPreview(doc: doc, wantsKeyboard: takesKeyboard)
    } else if doc.isCode {
      CodeEditorPane(doc: doc, dock: dock, pane: pane, width: width)
    } else {
      HSplitView {
        if doc.mode != .preview {
          PlainTextEditor(
            text: $doc.text, reloads: doc.reloads, focus: inUse,
            csvRevision: doc.isCSV ? doc.textRevision : nil,
            markdownStyling: !doc.isCSV, lineJump: doc.lineJump, followsJumps: dock.panes.leads(pane, for: doc.id),
            focusRequests: dock.focusRequests, settings: model.config.editor, onZoom: { model.zoomEditor($0) })
            .id(doc.isCSV)
            .frame(minWidth: 180, maxWidth: .infinity, maxHeight: .infinity)
        }
        if doc.mode != .edit {
          preview
            .frame(minWidth: 180, maxWidth: .infinity, maxHeight: .infinity)
        }
      }
    }
  }

  @ViewBuilder private var preview: some View {
    if doc.isCSV, let url = doc.url {
      CSVDocumentPreview(text: doc.text, revision: doc.textRevision, path: url.path, project: model.newThreadTarget,
                         threadID: nil, document: doc, hasUnsavedEdits: doc.isDirty,
                         onDiscuss: { doc.discussionThread = $0 })
    } else if previewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      VStack(spacing: 10) {
        MarkdownGlyph().frame(width: 34, height: 21).foregroundStyle(Theme.textFaint)
        Text(doc.isUntitled ? "A blank page" : "This file is empty")
          .font(Theme.ui(13, .medium)).foregroundStyle(Theme.textMuted)
        Button { doc.mode = .edit } label: {
          Text("Start writing in Code view").font(Theme.ui(11.5))
        }
        .buttonStyle(.link)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Theme.bg)
    } else {
      // `open` reads only this document (a class, so its thread is read at call time) and the
      // model, so one owner per document keeps the link context equal across passes.
      MarkdownDocumentView(
        text: previewText, directory: doc.baseDirectory, acceptsLine: true,
        linkOwner: "markdown-panel-\(ObjectIdentifier(doc).hashValue)"
      ) { path in
        model.openLink(path, in: doc)
      }
    }
  }

  private var diskBanner: some View {
    banner(symbol: "arrow.triangle.2.circlepath", tint: Theme.amber,
           text: doc.missing ? "This file was moved or deleted. Saving puts it back." : "This file changed on disk.") {
      Button("Keep Mine") { doc.keepMine() }
      Button("Reload") { confirmReload() }
        .disabled(doc.missing)
    }
  }

  /// Reload drops unsaved edits, so ask first when there are any.
  private func confirmReload() {
    guard doc.isDirty else { return doc.reloadFromDisk() }
    let doc = doc
    NSAlert(
      "Reload \(doc.title) from disk?", "Your unsaved changes will be lost.",
      buttons: ["Cancel", "Reload"], destructive: 1
    ).run(on: model.mainWindow) { if $0 == .alertSecondButtonReturn { doc.reloadFromDisk() } }
  }

  private func errorBanner(_ error: String) -> some View {
    banner(symbol: "exclamationmark.triangle.fill", tint: Theme.red, text: error) {
      Button("Save As…") { saveAs() }
    }
  }

  private func banner(symbol: String, tint: Color, text: String, @ViewBuilder actions: () -> some View) -> some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(tint)
        Text(text).font(Theme.ui(11.5)).foregroundStyle(Theme.text).lineLimit(2)
        Spacer(minLength: 6)
        actions().controlSize(.small).font(Theme.ui(11))
      }
      .padding(.horizontal, 12).padding(.vertical, 6)
      .background(tint.opacity(0.12))
      Hairline()
    }
  }
}

private struct MarkdownToolbar: View {
  @Environment(AppModel.self) private var model
  @Bindable var doc: MarkdownDocument
  let width: CGFloat
  let save: () -> Void
  let saveAs: () -> Void
  let reload: () -> Void
  @State private var place: EditorFilePlace?

  var body: some View {
    VStack(spacing: 0) {
      // The path truncates; the view switch drops its labels when the panel is narrow.
      HStack(spacing: 8) {
        location
        if let viewer = doc.shownViewer { MediaControls(viewer: viewer, width: width) }
        if doc.isMedia { mentionButton }
        if !doc.modes.isEmpty { modePicker(labels: width >= 600) }
        // Only when there is something to save: the rest of the time the row is just the path.
        if doc.isDirty || doc.isUntitled { saveButton }
        moreMenu
      }
      .padding(.horizontal, 10)
      .frame(height: MarkdownTabBar.headerHeight)
      .background(Theme.bg)
      Hairline()
    }
  }

  /// Where the file is, from its checkout down. A worktree says which, since the same file is
  /// often open from two.
  private var location: some View {
    HStack(spacing: 6) {
      if doc.isUntitled {
        Text(doc.isDirty ? "Not saved" : "New file").font(Theme.ui(11)).foregroundStyle(doc.isDirty ? Theme.amber : Theme.textMuted)
      } else {
        if let place, let chat = model.chromeThread, place.isOutside(chat) {
          ChromeChip(text: model.isRemote(chat) ? "On this Mac" : "Other checkout", symbol: "square.stack.3d.up", color: Theme.amber)
            .fixedSize()
            .help(
              model.deviceLabel(chat).map { "“\(chat.title)” runs on \($0). This file is on this Mac." }
                ?? "“\(chat.title)” works in another checkout than this file, which is in \(place.branch ?? "the project folder"): "
                + (place.root as NSString).abbreviatingWithTildeInPath)
        } else if let branch = place?.branch {
          ChromeChip(text: ThreadTitleCluster.middleTruncate(branch, 22), symbol: "square.stack.3d.up", mono: true, color: Theme.textDim)
            .fixedSize()
        }
        Text((place?.path ?? doc.directory.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "").replacingOccurrences(of: "/", with: " › "))
          .font(Theme.ui(11))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1).truncationMode(.head)
      }
    }
    .help(doc.url?.path ?? doc.directory.map { "Saves to \($0.path) by default" } ?? "")
    .frame(maxWidth: .infinity, alignment: .leading)
    // Looks at each chat's folder, so not in `body`.
    .task(id: doc.url) { place = doc.url.flatMap { model.editorPlace($0) } }
  }

  private func modePicker(labels: Bool) -> some View {
    HStack(spacing: 2) {
      ForEach(doc.modes, id: \.self) { m in
        Button {
          doc.mode = m
          if m == .preview { doc.lineJump = nil }
        } label: {
          HStack(spacing: 4) {
            Image(systemName: m.markdownSymbol).font(.system(size: 10, weight: .medium))
            if labels { Text(m.markdownLabel).font(Theme.ui(11, doc.mode == m ? .semibold : .medium)) }
          }
          .foregroundStyle(doc.mode == m ? Theme.text : Theme.textMuted)
          .padding(.horizontal, labels ? 8 : 6)
          .frame(height: 20)
          .background(doc.mode == m ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.corner(4)))
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(m.markdownLabel) (⇧⌘P cycles)")
        .accessibilityLabel(m.markdownLabel)
        .accessibilityAddTraits(doc.mode == m ? .isSelected : [])
      }
    }
    .padding(2)
    .outlined(Theme.bg, radius: Theme.corner(5))
    .fixedSize()
  }

  /// Name the file in the message box of the chat beside it.
  @ViewBuilder private var mentionButton: some View {
    if let chat = model.chromeThread, let url = doc.url {
      Button { model.insertIntoComposer("@\(model.editorPath(url, in: chat.cwd) ?? url.path) ", thread: chat.id) } label: {
        paneBarIcon("at", size: 11, color: Theme.accent)
      }
      .buttonStyle(.plain)
      .help("Mention in “\(chat.title)”")
      .accessibilityLabel("Mention in chat")
    }
  }

  private var saveButton: some View {
    let enabled = doc.isDirty || doc.isUntitled
    return Button(action: save) {
      HStack(spacing: 4) {
        Image(systemName: "square.and.arrow.down").font(.system(size: 10, weight: .semibold))
        Text(doc.isUntitled ? "Save…" : "Save").font(Theme.ui(11.5, .semibold))
      }
      .foregroundStyle(doc.isDirty ? Theme.onAccent : (enabled ? Theme.text : Theme.textFaint))
      .padding(.horizontal, 9)
      .frame(height: 22)
      .background(doc.isDirty ? Theme.accent : Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
      .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(doc.isDirty ? .clear : Theme.border, lineWidth: 1))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!enabled || !doc.canSave)
    .fixedSize()
    .help(doc.isUntitled ? "Choose where to save (⌘S)" : "Save (⌘S)")
  }

  private var moreMenu: some View {
    Menu {
      if doc.isMedia {
        if let media = doc.media, media.isPicture { Button("Copy Image") { media.copyPicture() } }
      } else {
        Button("Save As…", action: saveAs).disabled(!doc.canSave)
      }
      if let url = doc.url {
        Divider()
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        Button(doc.isMedia ? "Open in Its App" : "Open in External Editor") {
          model.openInExternalEditor(url, line: doc.isCode ? doc.caret.lines.lowerBound : nil)
        }
        Button("Copy Path") { NSPasteboard.copyText(url.path) }
        Divider()
        Button("Reload from Disk", action: reload)
      }
    } label: {
      paneBarIcon("ellipsis")
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("More")
  }
}

func paneBarIcon(_ symbol: String, size: CGFloat = 10.5, color: Color = Theme.textMuted) -> some View {
  Image(systemName: symbol)
    .font(.system(size: size, weight: .semibold))
    .foregroundStyle(color)
    .frame(width: 22, height: 20)
    .contentShape(Rectangle())
}

extension NSView {
  /// Reparents `child` to fill this view's bounds and resize with it.
  func fill(with child: NSView) {
    child.removeFromSuperview()
    child.frame = bounds
    child.autoresizingMask = [.width, .height]
    addSubview(child)
  }
}

extension MarkdownDocument {
  /// The ways this file can be looked at, when there is more than one.
  var modes: [EditorMode] { isSVG ? [.preview, .edit] : isCode || isMedia ? [] : EditorMode.markdownOrder }

  var nextMode: EditorMode {
    guard !modes.isEmpty else { return mode }
    return modes[((modes.firstIndex(of: mode) ?? 0) + 1) % modes.count]
  }
}

extension EditorMode {
  /// Preview first: the panel is mostly for reading what an agent wrote.
  static let markdownOrder: [EditorMode] = [.preview, .split, .edit]

  var markdownLabel: String {
    switch self {
    case .preview: "Preview"
    case .split: "Split"
    case .edit: "Code"
    }
  }

  var markdownSymbol: String {
    switch self {
    case .preview: "eye"
    case .split: "rectangle.split.2x1"
    case .edit: "chevron.left.forwardslash.chevron.right"
    }
  }
}

// MARK: - Focus

/// Tracks whether the user is working in the panel, and in which of its panes: a click inside
/// focuses the pane it lands in, a click elsewhere in the window doesn't. Also lets workspace
/// panes ignore clicks that land on the panel above them (`MarkdownPanelHitArea`).
struct MarkdownPanelFocus: NSViewRepresentable {
  /// A pane on screen, in the panel's own coordinates from its top left.
  struct Area: Equatable {
    var pane: UUID
    var frame: CGRect
    /// The file whose code editor it shows, if it does. That answers focus requests itself.
    var editor: UUID?
  }

  let dock: MarkdownDock
  let areas: [Area]
  /// The left column or Files lies over the panel (`peek`) and gets the clicks.
  let covered: Bool

  func makeNSView(context: Context) -> FocusView { FocusView() }
  func updateNSView(_ view: FocusView, context: Context) {
    view.dock = dock
    view.areas = areas
    view.covered = covered
    view.takeFocus(dock.focusRequests)
  }

  final class FocusView: NSView {
    weak var dock: MarkdownDock?
    var areas: [Area] = []
    var covered = false
    private var monitor: Any?
    private var focusRequests = 0

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// The pane in use.
    private var current: Area? { areas.first { $0.pane == dock?.panes.focused } }

    /// Move keyboard focus off a covered composer or terminal into the panel. A Code or
    /// Split view's editor focuses itself when it appears, so this leaves it be.
    func takeFocus(_ requests: Int) {
      guard requests != focusRequests else { return }
      focusRequests = requests
      DispatchQueue.main.async { [weak self] in
        // The code editor answers these requests itself; anything else, or nothing at all, is
        // held here, so the keyboard never stays in a chat that is out of sight.
        guard let self, let dock = self.dock, dock.isShown, self.current?.editor == nil else { return }
        // Asked for a chat in the meantime, beside the editor: it has the keyboard now.
        guard dock.focused || dock.alone else { return }
        self.claimFocus()
      }
    }

    /// Make this the first responder unless something in the pane in use already is.
    private func claimFocus() {
      guard let window, !TerminalPanelMarker.covers(self) else { return }
      // A picture or PDF scrolls and zooms from the keyboard, so it is given it rather than this.
      if let dock, !dock.showsChanges, let viewer = dock.selected?.shownViewer, viewer.view.window === window {
        let held = window.firstResponder as? NSView
        if held == nil || held === self || !responderInside(held, current?.frame) { viewer.takeKeyboard() }
        return
      }
      guard !responderInside(window.firstResponder, current?.frame) else { return }
      window.makeFirstResponder(self)
    }

    /// Whether `responder` is a view within the panel's area, or `part` of it (this view only
    /// spans it as a background, so the panel's own views aren't its descendants).
    fileprivate func responderInside(_ responder: NSResponder?, _ part: CGRect? = nil) -> Bool {
      guard let view = responder as? NSView, view.window === window else { return false }
      if view === self { return true }
      // Panes lie under an editor that fills the window, so where they are says nothing.
      if MarkdownPanelHitArea.isPane(view) { return false }
      // A file's editor on its way out: SwiftUI takes it away a moment after its tab is left.
      if let code = view as? CodeTextView,
        !areas.contains(where: { $0.pane == code.host?.pane && $0.editor == code.host?.doc?.id }) { return false }
      let mine = convert(part ?? bounds, to: nil)
      let theirs = view.convert(view.visibleBounds, to: nil)
      return !theirs.isEmpty && mine.contains(CGPoint(x: theirs.midX, y: theirs.midY))
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
      if MarkdownPanelHitArea.view === self, window == nil { MarkdownPanelHitArea.view = nil }
      guard window != nil else { return }
      MarkdownPanelHitArea.view = self
      takeFocus(dock?.focusRequests ?? 0)
      monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
        guard let self, !self.covered, event.window === self.window, let dock = self.dock else { return event }
        guard self.contains(event) else {
          if dock.focused { dock.focused = false }
          return event
        }
        // Resizing (the chat's edge, or one between panes) moves the keyboard neither into the
        // editor nor out of it.
        let point = self.convert(event.locationInWindow, from: nil)
        guard let area = self.areas.first(where: { $0.frame.contains(point) }) else { return event }
        if !dock.focused { dock.focused = true }
        dock.focusPane(area.pane)
        // A click on the tab bar, toolbar or preview doesn't move the keyboard; don't leave it
        // in a composer the panel covers, or in another pane. (After the click, which may have
        // focused the editor itself, closed the pane or picked another tab.)
        DispatchQueue.main.async { [weak self] in
          guard let self, let dock = self.dock, dock.focused, let current = self.current else { return }
          if current.editor == nil {
            self.claimFocus()
          } else if !self.responderInside(self.window?.firstResponder, current.frame) {
            dock.focusRequests += 1
          }
        }
        return event
      }
    }

    func contains(_ event: NSEvent) -> Bool {
      // Sliding out, the panel is still in the window for a moment but no longer there.
      guard window != nil, event.window === window, !isHiddenOrHasHiddenAncestor, dock?.isShown == true
      else { return false }
      return visibleBounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
  }
}

/// The panel's on-screen area, so panes underneath it don't treat a click on the panel
/// as a click on themselves.
@MainActor
enum MarkdownPanelHitArea {
  fileprivate static weak var view: MarkdownPanelFocus.FocusView?

  static func contains(_ event: NSEvent) -> Bool { view?.contains(event) ?? false }

  /// Snapshot checks only: what a click on the panel's own surface does.
  static func claimForCheck() { view.map { _ = $0.window?.makeFirstResponder($0) } }

  /// `view` belongs to a workspace pane: a chat's composer, a terminal, a note or a web page.
  static func isPane(_ view: NSView) -> Bool {
    if view is ComposerNSTextView || view is WalrusTerminalView { return true }
    if let note = view as? ScratchTextView { return note.paneID != nil }
    return String(describing: type(of: view)).hasPrefix("WK")
  }

  static var paneHoldsKeyboard: Bool {
    guard let responder = view?.window?.firstResponder as? NSView else { return false }
    return isPane(responder) && !TerminalPanelMarker.hasKeyboard
  }

  static var nothingHoldsKeyboard: Bool { view?.window.map { $0.firstResponder === $0 } ?? false }
  static var keyboardIsInside: Bool { view?.window.map(holdsKeyboard) ?? false }

  /// The keyboard is in the chat beside the editor: its message box or terminal, or
  /// anything else in the column right of the panel (selected text, a find field). Only
  /// meaningful while that chat is on screen; one the editor covers lies under it.
  static var chatHoldsKeyboard: Bool {
    if paneHoldsKeyboard { return true }
    if CodeFilesMarker.hasKeyboard { return false }
    guard let view, let window = view.window, let focused = FocusedRect.of(window) else { return false }
    let panel = view.convert(view.bounds, to: nil)
    return focused.midX > panel.maxX && focused.midY > panel.minY && focused.midY < panel.maxY
  }

  /// The keyboard is really in the panel: it is on screen in `window` and that window's first
  /// responder lies within it. `MarkdownDock.focused` alone can be stale (a board unmounted the
  /// panel, or a terminal took the keys without a click), and ⌘W must not close
  /// a document the user isn't in.
  @MainActor static func holdsKeyboard(in window: NSWindow) -> Bool {
    guard let view, view.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
    return view.responderInside(window.firstResponder)
  }
}

// MARK: - Mark

/// The Markdown mark (the "M↓" logo, public domain), filled with the foreground style.
struct MarkdownGlyph: View {
  private static let frame = SVGPath.parse(
    "M15 10h178a5 5 0 0 1 5 5v98a5 5 0 0 1-5 5H15a5 5 0 0 1-5-5V15a5 5 0 0 1 5-5z"
      + "M0 15v98a15 15 0 0 0 15 15h178a15 15 0 0 0 15-15V15A15 15 0 0 0 193 0H15A15 15 0 0 0 0 15z")
  private static let letters = SVGPath.parse(
    "M30 98V30h20l20 25 20-25h20v68H90V59L70 84 50 59v39zm125 0l-30-33h20V30h20v35h20z")

  var body: some View {
    Canvas { context, size in
      let scale = min(size.width / 208, size.height / 128)
      let dx = (size.width - 208 * scale) / 2, dy = (size.height - 128 * scale) / 2
      let t = CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scale, y: scale)
      var ring = Path()
      ring.addPath(Self.frame, transform: t)
      context.fill(ring, with: .foreground, style: FillStyle(eoFill: true))
      context.fill(Self.letters.applying(t), with: .foreground)
    }
    .accessibilityHidden(true)
  }
}
