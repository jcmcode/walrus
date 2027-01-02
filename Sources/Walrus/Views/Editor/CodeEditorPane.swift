import AppKit
import SwiftUI
import WalrusCore

/// A code file in the editor panel, with "Ask Agent" over it when open, and a status bar.
struct CodeEditorPane: View {
  let doc: MarkdownDocument
  let dock: MarkdownDock
  let pane: UUID
  let width: CGFloat
  @Environment(AppModel.self) private var model
  @State private var goingToLine = false

  /// This pane's own view of the file.
  private var host: CodeEditorHost { doc.editor(in: pane) }
  private var inUse: Bool { dock.focused && dock.panes.focused == pane }

  /// In the pane it was asked in while that has the file, then in the one that acts for it.
  private var asksHere: Bool {
    let holders = dock.panes.panes(holding: doc.id)
    if let asked = doc.askPane, holders.contains(asked) { return asked == pane }
    return dock.panes.leads(pane, for: doc.id)
  }

  var body: some View {
    // A pane can redraw once on its way out. Its document may already have
    // given the editor (and the question over it) to the surviving pane.
    if dock.panes.pane(pane)?.selected == doc.id { content }
  }

  private var content: some View {
    let host = host, leads = dock.panes.leads(pane, for: doc.id)
    return VStack(spacing: 0) {
      CodeEditorView(
        host: host, focus: inUse, focusRequests: dock.focusRequests,
        wantsKeyboard: { [dock, pane, model, doc] in
          dock.isShown && dock.focused && dock.panes.focused == pane && dock.selectedID == doc.id
            && !dock.showsChanges && !model.editorCovered && model.mainWindow?.attachedSheet == nil
        }, leads: leads,
        settings: model.config.editor, asking: doc.asking && asksHere, closeAsk: close)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      Hairline()
      statusBar
    }
    // Attached while on screen; a server nobody looks at is stopped after a while.
    .task(id: LanguageKey(url: doc.url, on: model.usesLanguageServers, trusted: model.allowsIntelligence(doc))) { await model.attachLanguageServer(doc) }
    .onDisappear {
      doc.mounts -= 1
      if doc.mounts <= 0 { model.languageServers.hidden(doc) }
    }
    .onAppear {
      doc.mounts += 1
      host.onGoToLine = { goingToLine = true }
      host.onKeyboard = { [weak dock, pane] in
        if let dock, dock.panes.focused != pane { dock.focusPane(pane) }
      }
    }
    .task {
      // Commits, checkouts and branch switches change what the marks compare with without touching
      // this file. The check is one `git rev-parse` unless HEAD's copy changed.
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(5))
        if !Task.isCancelled, AppActivity.shared.isForeground, dock.panes.leads(pane, for: doc.id) { host.refreshMarks() }
      }
    }
    .background {
      if inUse, doc.canAsk {
        Group {
          // `focused` can outlast the keyboard. The other keys are the text view's own.
          Button("Ask Agent") {
            if let window = model.mainWindow, MarkdownPanelHitArea.holdsKeyboard(in: window) { doc.askRequests += 1 }
          }
          .keyboardShortcut("l", modifiers: .command)
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
      }
    }
  }

  private func close() {
    doc.asking = false
    doc.askError = nil
    dock.focused = true
    host.takeKeyboard()
  }

  private var statusBar: some View {
    HStack(spacing: 10) {
      Button { goingToLine = true } label: { Text(position) }
        .help("Go to line (⌃G)")
        .popover(isPresented: $goingToLine, arrowEdge: .top) {
          GoToLine(lineCount: host.index.count) { target in
            goingToLine = false
            if let target {
              host.reveal(line: target.line, column: target.column)
            }
            DispatchQueue.main.async { host.takeKeyboard() }
          }
        }
      if !doc.changes.isEmpty {
        HStack(spacing: 4) {
          Text("\(doc.changes.count) change\(doc.changes.count == 1 ? "" : "s")").foregroundStyle(Theme.blue)
          step("chevron.up", "Previous change", -1)
          step("chevron.down", "Next change", 1)
        }
        .help("Changes since the last commit. Click a mark beside the line numbers to see what was there.")
      }
      problemCount
      if width >= 460 { EditorLanguageLabel(doc: doc) }
      if width >= 420, host.shown.ending == "\r\n" {
        Text("CRLF").help("Windows line endings (CRLF)")
      }
      if width >= 460, !doc.isCSV {
        Text(indentLabel).help("Indentation used when pressing Tab")
      }
      EditorTextMenu(alwaysWraps: !doc.isCode)
      Spacer(minLength: 4)
      if doc.canAsk {
        Button { if doc.asking, asksHere { close() } else { doc.askRequests += 1 } } label: {
          HStack(spacing: 4) {
            Image(systemName: "sparkles").font(.system(size: 10, weight: .semibold))
            if width >= 300 { Text("Ask Agent").font(Theme.ui(11, .semibold)) }
            if width >= 380 { KeyHint("⌘L") }
          }
          .foregroundStyle(Theme.accent)
        }
        .help("Hand this file, or the selected lines, to an agent (⌘L)")
        .accessibilityLabel("Ask Agent")
      }
    }
    .buttonStyle(.plain)
    .font(Theme.ui(11))
    .foregroundStyle(Theme.textMuted)
    .lineLimit(1)
    .padding(.horizontal, 10)
    .frame(height: 26)
    .background(Theme.panel)
  }

  private struct LanguageKey: Equatable {
    let url: URL?
    let on: Bool
    let trusted: Bool
  }

  @ViewBuilder private var problemCount: some View {
    let errors = doc.problems.count { $0.severity == .error }
    let warnings = doc.problems.count { $0.severity == .warning }
    if errors + warnings > 0 {
      Button { host.nextProblem() } label: {
        HStack(spacing: 6) {
          if errors > 0 { Label("\(errors)", systemImage: "xmark.octagon.fill").foregroundStyle(Theme.red) }
          if warnings > 0 { Label("\(warnings)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber) }
        }
        .labelStyle(TightLabel())
      }
      .help("Go to the next problem")
      .accessibilityLabel("\(errors) errors, \(warnings) warnings. Go to the next one")
    }
  }

  private func step(_ symbol: String, _ help: String, _ delta: Int) -> some View {
    Button { host.step(delta) } label: {
      Image(systemName: symbol).font(.system(size: 9, weight: .bold)).frame(width: 14, height: 16).contentShape(Rectangle())
    }
    .help(help).accessibilityLabel(help)
  }

  private var indentLabel: String {
    let unit = host.shown.indentUnit
    return unit == "\t" ? "Tabs" : "\(unit.count) sp"
  }

  private var position: String {
    let caret = host.shown.caret
    guard caret.selected else { return "Line \(caret.lines.lowerBound)" }
    return caret.lines.count == 1 ? "Line \(caret.lines.lowerBound) selected" : "\(caret.lines.count) lines selected"
  }
}

private struct EditorTextMenu: View {
  let alwaysWraps: Bool
  @Environment(AppModel.self) private var model
  @Environment(\.openSettings) private var openSettings
  @AppStorage(SettingsTab.selectionKey) private var settingsTab = SettingsTab.general

  var body: some View {
    let settings = model.config.editor
    Menu {
      Section("Text: \(EditorSettingsPage.points(settings.fontSize))") {
        Button("Larger (⌘+)") { model.zoomEditor(1) }.disabled(settings.fontSize >= EditorSettings.sizes.upperBound)
        Button("Smaller (⌘−)") { model.zoomEditor(-1) }.disabled(settings.fontSize <= EditorSettings.sizes.lowerBound)
        Button("Default Size (⌘0)") { model.zoomEditor(nil) }.disabled(settings.fontSize == EditorSettings.defaultSize)
      }
      Toggle("Wrap Long Lines", isOn: Binding(
        get: { alwaysWraps || model.config.editor.wraps },
        set: { on in if !alwaysWraps { model.changeEditor { $0.wraps = on } } }))
        .disabled(alwaysWraps)
      Divider()
      Button("Editor Settings…") {
        settingsTab = .editor
        openSettings()
      }
    } label: {
      Text("Aa").font(Theme.ui(11, .medium)).foregroundStyle(Theme.textMuted)
        .frame(height: 20).contentShape(Rectangle())
    }
    .menuStyle(.button).buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("Text size and wrapping")
    .accessibilityLabel("Text size and wrapping")
  }
}

private struct GoToLine: View {
  let lineCount: Int
  let go: ((line: Int, column: Int?)?) -> Void
  @State private var input = ""
  @State private var invalid = false
  @FocusState private var focused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      TextField("Line (1–\(max(1, lineCount)))", text: $input)
        .textFieldStyle(.roundedBorder)
        .frame(width: 150)
        .focused($focused)
        .onChange(of: input) { if invalid { invalid = false } }
        .onSubmit {
          if input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            go(nil)
          } else if let target = CodeEditing.parseLineTarget(input) {
            go(target)
          } else {
            invalid = true
            NSSound.beep()
          }
        }
      if invalid {
        Text("Try 42 or 42:10")
          .font(Theme.ui(10.5))
          .foregroundStyle(Theme.red)
      }
    }
    .padding(10)
    .onAppear { focused = true }
    .onExitCommand { go(nil) }
  }
}

/// Sends the open file and lines along with every message. Its own view, so moving the caret
/// doesn't redraw the composer.
struct EditorContextChip: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo

  var body: some View {
    if let doc = model.editorDocument(for: thread) {
      let on = model.sendsEditorContext
      let name = doc.showsCodeEditor && doc.caret.selected ? EditorSelection.reference(doc.title, doc.caret.lines) : doc.title
      Button { model.sendsEditorContext.toggle() } label: {
        HStack(spacing: 5) {
          Image(systemName: on ? "eye" : "eye.slash").font(.system(size: 9.5, weight: .medium))
          Text(verbatim: name).font(Theme.mono(10.5, .medium)).lineLimit(1).truncationMode(.middle)
        }
        .foregroundStyle(on ? Theme.accent : Theme.textMuted)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(on ? Theme.accent.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(on ? .clear : Theme.border, lineWidth: 1))
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .frame(maxWidth: .infinity, alignment: .leading)
      .help(on
        ? "The agent is told which file and lines you have open with each message. Click to stop."
        : "Click to tell the agent which file and lines you have open with each message.")
      .accessibilityLabel("Send the open file with messages: \(name)")
      .accessibilityAddTraits(on ? .isSelected : [])
    }
  }
}
