import AppKit
import SwiftUI
import WalrusCore

/// Lays the active project's markdown panel over the workspace (see `MarkdownDockGeometry`):
/// over the right-hand column of a left/right split, or beside a single session. The
/// workspace keeps one structure either way, so its panes never remount when the panel
/// comes or goes.
struct MarkdownDockHost<Content: View>: View {
  @Environment(AppModel.self) private var model
  let root: WorkspaceNode?
  @ViewBuilder let content: Content
  /// The panel's width while its edge is dragged; committed when the drag ends.
  @State private var liveFraction: Double?

  var body: some View {
    GeometryReader { proxy in
      let dock = model.markdownDock
      let shown = dock?.isShown == true
      let zoomed = model.workspace.zoomed.map { root?.threadIDs.contains($0) == true } ?? false
      let placement = MarkdownDockGeometry.placement(
        root: root, viewport: proxy.size, zoomed: zoomed, expanded: dock?.expanded ?? false,
        widthFraction: liveFraction ?? dock?.widthFraction,
        minimum: { id in
          model.terminalThreads.contains(id) ? WorkspaceGeometry.minimumTerminalPane : WorkspaceGeometry.minimumPane
        })
      let covered = shown
        ? MarkdownDockGeometry.coveredPanes(root: root, viewport: proxy.size, placement: placement) { id in
          model.terminalThreads.contains(id) ? WorkspaceGeometry.minimumTerminalPane : WorkspaceGeometry.minimumPane
        } : []
      ZStack(alignment: .topLeading) {
        content
          .frame(width: shown ? placement.workspaceWidth(in: proxy.size.width) : proxy.size.width,
                 height: proxy.size.height)
        if shown, let dock {
          MarkdownPanel(
            dock: dock, mode: placement.mode, width: placement.width, viewport: proxy.size.width,
            liveFraction: $liveFraction)
            .frame(width: placement.width, height: proxy.size.height)
            .offset(x: proxy.size.width - placement.width)
            .transition(placement.mode == .cover
              ? .move(edge: .trailing)
              : .asymmetric(insertion: .opacity.combined(with: .offset(x: 36)), removal: .opacity))
            .zIndex(3)
        }
      }
      // Notifications treat a chat under the panel as out of view (`AppModel.watchedSessions`).
      // Reported with the layout it was measured on, so a project switch (whose panel may
      // cover the same panes, or none) is reported too, and nothing is settled before it is.
      .onChange(of: MarkdownCoverage(layout: model.markdownCoverageLayout, panes: covered), initial: true) { _, now in
        if model.markdownCoverage != now { model.markdownCoverage = now }
      }
      .onDisappear {
        // Only this host's own report: the host for the other branch may have reported already.
        if model.markdownCoverage.layout?.root == root { model.markdownCoverage = MarkdownCoverage() }
      }
      .onChange(of: model.selection) { old, id in
        // Picking a session the panel hides (from the sidebar or palette) brings it back.
        // Switching projects isn't picking one: each project keeps its own panel.
        guard let id, let old, model.paneProject(old) == model.paneProject(id),
          let dock, dock.isShown, placement.mode == .cover, let root, model.workspace.zoomed == nil
        else { return }
        let geometry = WorkspaceGeometry(root: root, viewport: proxy.size) { id in
          model.terminalThreads.contains(id) ? WorkspaceGeometry.minimumTerminalPane : WorkspaceGeometry.minimumPane
        }
        let edge = proxy.size.width - placement.width
        if let pane = geometry.panes.first(where: { $0.id == id }), pane.frame.minX >= edge - 1 {
          model.hideMarkdownPanel()
        }
      }
    }
  }
}

/// Tabs, the Preview / Split / Code switch, Save, and the document.
struct MarkdownPanel: View {
  @Environment(AppModel.self) private var model
  let dock: MarkdownDock
  let mode: MarkdownDockGeometry.Mode
  let width: CGFloat
  let viewport: CGFloat
  @Binding var liveFraction: Double?

  var body: some View {
    HStack(spacing: 0) {
      MarkdownPanelEdge(width: width, viewport: viewport, liveFraction: $liveFraction) { fraction in
        dock.widthFraction = fraction
      } reset: {
        dock.widthFraction = nil
      }
      VStack(spacing: 0) {
        MarkdownTabBar(dock: dock)
        if let doc = dock.selected {
          MarkdownDocumentPane(doc: doc, dock: dock, width: width)
            .id(doc.id)
        }
      }
      .themedSurface(.content)
    }
    .background(Theme.bg)
    .shadow(color: .black.opacity(mode == .cover ? 0.22 : 0), radius: 14, x: -4)
    .background { MarkdownPanelFocus(dock: dock) }
  }
}

/// The panel's leading edge: a hairline with a wide grab area. Drag to resize, double-click
/// to go back to following the layout.
private struct MarkdownPanelEdge: View {
  let width: CGFloat
  let viewport: CGFloat
  @Binding var liveFraction: Double?
  let commit: (Double) -> Void
  let reset: () -> Void
  @State private var start: CGFloat?
  @State private var hovered = false

  var body: some View {
    let lit = hovered || start != nil
    Rectangle()
      .fill(lit ? Theme.accent.opacity(0.85) : Theme.border)
      .frame(width: lit ? 2 : 1)
      .frame(maxHeight: .infinity)
      // The grab area lies inside the panel, so it never sits on a pane or split divider.
      .overlay(alignment: .leading) {
        Color.clear
          .frame(width: 8)
          .contentShape(Rectangle())
          .onContinuousHover { phase in
            switch phase {
            case .active:
              if !hovered { hovered = true }
              NSCursor.resizeLeftRight.set()
            case .ended:
              hovered = false
              if start == nil { NSCursor.arrow.set() }
            }
          }
          .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
              .onChanged { v in
                let s = start ?? width
                start = s
                NSCursor.resizeLeftRight.set()
                liveFraction = MarkdownDockGeometry.fraction(dragging: s, by: v.translation.width, viewport: viewport)
              }
              .onEnded { _ in
                if let liveFraction { commit(liveFraction) }
                liveFraction = nil
                start = nil
                if !hovered { NSCursor.arrow.set() }
              }
          )
          .onTapGesture(count: 2) { reset() }
      }
      .help("Drag to resize. Double-click to line up with the sessions again.")
      .accessibilityLabel("Resize document panel")
      .zIndex(1)
  }
}

// MARK: - Tabs

private struct MarkdownTabBar: View {
  @Environment(AppModel.self) private var model
  let dock: MarkdownDock

  static let height: CGFloat = 29

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 4) {
        ScrollView(.horizontal) {
          HStack(spacing: 2) {
            ForEach(dock.docs) { doc in
              MarkdownTab(doc: doc, dock: dock, selected: doc.id == dock.selected?.id)
            }
          }
          .padding(.leading, 6)
        }
        .scrollIndicators(.never)
        barButton("plus", help: "New markdown file") { model.newMarkdown() }
        Spacer(minLength: 0)
        barButton(dock.expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                  help: dock.expanded ? "Back to the side" : "Fill the workspace") {
          withAnimation(AppModel.markdownAnimation) { dock.expanded.toggle() }
        }
        barButton("sidebar.trailing", help: "Hide panel (⇧⌘M). Documents stay open.") {
          model.hideMarkdownPanel()
        }
        .padding(.trailing, 5)
      }
      .frame(height: Self.height - 1)
      .background(Theme.sidebar)
      .overlay(alignment: .top) {
        if dock.focused { Rectangle().fill(Theme.accent).frame(height: 2) }
      }
      Hairline()
    }
  }

  private func barButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(Theme.textMuted)
        .frame(width: 22, height: 20)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help)
    .accessibilityLabel(help)
  }
}

private struct MarkdownTab: View {
  @Environment(AppModel.self) private var model
  let doc: MarkdownDocument
  let dock: MarkdownDock
  let selected: Bool
  @State private var hovered = false
  @State private var closeHovered = false

  var body: some View {
    HStack(spacing: 5) {
      Group {
        if doc.isCSV {
          Image(systemName: "tablecells").font(.system(size: 11))
        } else {
          MarkdownGlyph().frame(width: 13, height: 8)
        }
      }
      .foregroundStyle(selected ? Theme.accent : Theme.textMuted)
      Text(doc.title)
        .font(Theme.ui(11.5, selected ? .semibold : .medium))
        .foregroundStyle(selected ? Theme.text : Theme.textDim)
        .lineLimit(1).truncationMode(.middle)
        .frame(maxWidth: 170)
      ZStack {
        // Unsaved: a dot, which turns into the close button on hover (like most editors).
        if doc.isDirty && !hovered {
          Circle().fill(Theme.textDim).frame(width: 6, height: 6)
        } else {
          Button { model.closeMarkdown(doc, in: dock) } label: {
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
    .onTapGesture { dock.selectedID = doc.id }
    .onHover { hovered = $0 }
    .help(doc.url.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "Not saved yet")
    .contextMenu {
      Button("Close") { model.closeMarkdown(doc, in: dock) }
      Button("Close Other Tabs") { model.closeOtherMarkdown(than: doc, in: dock) }
        .disabled(dock.docs.count < 2)
      if let url = doc.url {
        Divider()
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        Button("Copy Path") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(url.path, forType: .string)
        }
      }
    }
  }
}

// MARK: - Document

private struct MarkdownDocumentPane: View {
  @Environment(AppModel.self) private var model
  @Bindable var doc: MarkdownDocument
  let dock: MarkdownDock
  let width: CGFloat
  /// The preview trails typing slightly so long documents stay responsive.
  @State private var previewText: String

  init(doc: MarkdownDocument, dock: MarkdownDock, width: CGFloat) {
    self.doc = doc
    self.dock = dock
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
    .task(id: doc.missing) {
      // The watcher gives up on a file that stays missing: look for it while it's shown.
      while doc.missing, !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1.5))
        doc.recheckMissing()
      }
    }
    .task(id: doc.isCSV ? nil : doc.text) {
      guard !doc.isCSV, previewText != doc.text else { return }
      if doc.mode == .split { try? await Task.sleep(for: .milliseconds(150)) }
      if !Task.isCancelled { previewText = doc.text }
    }
    .background {
      // ⌘S and friends belong to the panel while the user is working in it.
      if dock.focused {
        Group {
          if doc.canSave {
            Button("Save") { save() }.keyboardShortcut("s", modifiers: .command)
            Button("Save As") { saveAs() }.keyboardShortcut("s", modifiers: [.command, .shift])
          }
          Button("Cycle View") { doc.mode = doc.mode.next }.keyboardShortcut("p", modifiers: [.command, .shift])
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
      }
    }
  }

  private func save() {
    MarkdownPanelActions.save(doc, in: model.mainWindow)
  }

  private func saveAs() {
    MarkdownPanelActions.saveAs(doc, in: model.mainWindow)
  }

  @ViewBuilder private var content: some View {
    if let error = doc.loadError {
      VStack(spacing: 8) {
        Image(systemName: "exclamationmark.triangle").font(.system(size: 18)).foregroundStyle(Theme.textMuted)
        Text(error).font(Theme.ui(12.5)).foregroundStyle(Theme.textMuted).multilineTextAlignment(.center)
        Button("Try Again") { doc.reloadFromDisk() }.font(Theme.ui(11.5))
      }
      .padding(20)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if !doc.loaded {
      // Read off the main thread; typing before it arrives would be overwritten.
      ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      HSplitView {
        if doc.mode != .preview {
          PlainTextEditor(
            text: $doc.text, reloads: doc.reloads, focus: dock.focused,
            csvRevision: doc.isCSV ? doc.textRevision : nil,
            markdownStyling: !doc.isCSV, lineJump: doc.lineJump)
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
                         threadID: doc.discussionThread ?? model.selectedThread?.id ?? model.companionOwner?.id,
                         hasUnsavedEdits: doc.isDirty,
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
      MarkdownDocumentView(text: previewText, directory: doc.baseDirectory, acceptsLine: true) { path in
        let target = FileReference.resolve(path, cwd: doc.baseDirectory)
        let abs = target?.absolutePath ?? path
        if FileReference.isMarkdown(abs) || CSVTable.isCSV(abs) {
          model.openPanelDocument(abs, line: target?.line, from: doc.discussionThread)
        } else {
          // Like a ⌘-clicked file link in chat: the configured editor, else the default app,
          // and never something that would run (`ExternalEditor.defaultOpen`).
          model.openInExternalEditor(URL(fileURLWithPath: abs), line: target?.line)
        }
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
    let alert = NSAlert()
    alert.messageText = "Reload \(doc.title) from disk?"
    alert.informativeText = "Your unsaved changes will be lost."
    alert.addButton(withTitle: "Cancel")
    let reload = alert.addButton(withTitle: "Reload")
    reload.hasDestructiveAction = true
    let doc = doc
    let handle: (NSApplication.ModalResponse) -> Void = { if $0 == .alertSecondButtonReturn { doc.reloadFromDisk() } }
    if let window = model.mainWindow, window.attachedSheet == nil {
      alert.beginSheetModal(for: window, completionHandler: handle)
    } else {
      handle(alert.runModal())
    }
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

  var body: some View {
    VStack(spacing: 0) {
      // The path truncates; the view switch drops its labels when the panel is narrow.
      row(labels: width >= 600, location: true)
      .padding(.horizontal, 10)
      .frame(height: 34)
      .background(Theme.panel)
      Hairline()
    }
  }

  private func row(labels: Bool, location: Bool) -> some View {
    HStack(spacing: 8) {
      if location { self.location } else { Spacer(minLength: 0) }
      modePicker(labels: labels)
      saveButton
      moreMenu
    }
  }

  @ViewBuilder private var location: some View {
    HStack(spacing: 6) {
      Text(status)
        .font(Theme.ui(10.5, .medium))
        .foregroundStyle(doc.isDirty ? Theme.amber : Theme.textFaint)
        .fixedSize()
      if let dir = doc.directory {
        Text((dir.path as NSString).abbreviatingWithTildeInPath)
          .font(Theme.mono(10.5))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1).truncationMode(.head)
          .frame(minWidth: 40, alignment: .leading)
          .help(doc.url?.path ?? "Saves to \(dir.path) by default")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var status: String {
    if doc.isUntitled { return doc.isDirty ? "Not saved" : "New" }
    return doc.isDirty ? "Edited" : "Saved"
  }

  private func modePicker(labels: Bool) -> some View {
    HStack(spacing: 2) {
      ForEach(EditorMode.markdownOrder, id: \.self) { m in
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
    .background(Theme.bg, in: RoundedRectangle(cornerRadius: Theme.corner(5)))
    .overlay(RoundedRectangle(cornerRadius: Theme.corner(5)).stroke(Theme.border, lineWidth: 1))
    .fixedSize()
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
      Button("Save As…", action: saveAs).disabled(!doc.canSave)
      if let url = doc.url {
        Divider()
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        Button("Open in Default App") { NSWorkspace.shared.open(url) }
        Button("Copy Path") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(url.path, forType: .string)
        }
        Divider()
        Button("Reload from Disk", action: reload)
      }
    } label: {
      Image(systemName: "ellipsis")
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(Theme.textMuted)
        .frame(width: 22, height: 20)
        .contentShape(Rectangle())
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("More")
  }
}

extension EditorMode {
  /// Preview first: the panel is mostly for reading what an agent wrote.
  static let markdownOrder: [EditorMode] = [.preview, .split, .edit]

  var next: EditorMode {
    let order = Self.markdownOrder
    return order[((order.firstIndex(of: self) ?? 0) + 1) % order.count]
  }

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

/// Tracks whether the user is working in the panel: a click inside focuses it, a click
/// elsewhere in the window doesn't. Also lets workspace panes ignore clicks that land on
/// the panel above them (`MarkdownPanelHitArea`).
private struct MarkdownPanelFocus: NSViewRepresentable {
  let dock: MarkdownDock

  func makeNSView(context: Context) -> FocusView { FocusView() }
  func updateNSView(_ view: FocusView, context: Context) {
    view.dock = dock
    view.takeFocus(dock.focusRequests)
  }

  final class FocusView: NSView {
    weak var dock: MarkdownDock?
    private var monitor: Any?
    private var focusRequests = 0

    override var acceptsFirstResponder: Bool { true }

    /// Move keyboard focus off a covered composer or terminal into the panel. A Code or
    /// Split view's editor focuses itself when it appears, so this leaves it be.
    func takeFocus(_ requests: Int) {
      guard requests != focusRequests else { return }
      focusRequests = requests
      DispatchQueue.main.async { [weak self] in
        guard let self, self.dock?.selected?.mode == .preview else { return }
        self.claimFocus()
      }
    }

    /// Make this the first responder unless something in the panel already is.
    private func claimFocus() {
      guard let window, !responderInside(window.firstResponder) else { return }
      window.makeFirstResponder(self)
    }

    /// Whether `responder` is a view within the panel's area (this view only spans it as a
    /// background, so the panel's own views aren't its descendants).
    fileprivate func responderInside(_ responder: NSResponder?) -> Bool {
      guard let view = responder as? NSView, view.window === window else { return false }
      if view === self { return true }
      let mine = convert(bounds, to: nil)
      let theirs = view.convert(view.visibleRect, to: nil)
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
        guard let self, event.window === self.window, let dock = self.dock else { return event }
        let inside = self.contains(event)
        if dock.focused != inside { dock.focused = inside }
        if inside {
          // A click on the tab bar, toolbar or preview doesn't move the keyboard; don't
          // leave it in a composer the panel covers. (After the click, which may have
          // focused the editor itself.)
          DispatchQueue.main.async { [weak self] in
            if self?.dock?.focused == true { self?.claimFocus() }
          }
        }
        return event
      }
    }

    func contains(_ event: NSEvent) -> Bool {
      // Sliding out, the panel is still in the window for a moment but no longer there.
      guard window != nil, event.window === window, !isHiddenOrHasHiddenAncestor, dock?.isShown == true
      else { return false }
      return visibleRect.contains(convert(event.locationInWindow, from: nil))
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

  /// The keyboard is really in the panel: it is on screen in `window` and that window's first
  /// responder lies within it. `MarkdownDock.focused` alone can be stale (a board unmounted the
  /// panel, or a drawer or new terminal took the keys without a click), and ⌘W must not close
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

/// The top bar's markdown button: opens a blank document (or shows the open ones), and
/// hides the panel when it's showing. Its menu always offers a new or existing file.
struct MarkdownChromeButton: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    let dock = model.markdownDock
    let shown = dock?.isShown ?? false
    let count = dock?.docs.count ?? 0
    ChromeIconButton(
      symbol: "doc.text",
      help: shown
        ? "Hide markdown panel (⇧⌘M)"
        : count > 0 ? "Show markdown panel (⇧⌘M)" : "New markdown file (⇧⌘M)",
      active: shown,
      badge: !shown && dock?.hasUnsaved == true ? "•" : "",
      badgeColor: Theme.amber,
      glyph: AnyView(MarkdownGlyph().frame(width: 17, height: 10.5))
    ) {
      model.toggleMarkdownPanel()
    }
    .disabled(model.projects.isEmpty)
    .contextMenu {
      Button("New Markdown File") { model.newMarkdown() }
      Button("Open Markdown File…") { model.choosePanelDocuments() }
      Button("Open CSV File…") { model.choosePanelDocuments(contentTypes: [.commaSeparatedText]) }
      if shown {
        Divider()
        Button("Hide Panel") { model.hideMarkdownPanel() }
      }
    }
    .accessibilityLabel("Markdown")
  }
}
