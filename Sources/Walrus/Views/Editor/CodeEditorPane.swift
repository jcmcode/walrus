import AppKit
import SwiftUI
import WalrusCore

/// A code file in the editor panel: the text, with "Ask Agent" over it when open, and a status bar.
struct CodeEditorPane: View {
  let doc: MarkdownDocument
  let dock: MarkdownDock
  let width: CGFloat
  @Environment(AppModel.self) private var model
  @AppStorage("editorWraps") private var wraps = false
  @State private var goingToLine = false

  var body: some View {
    VStack(spacing: 0) {
      CodeEditorView(doc: doc, focus: dock.focused, focusRequests: dock.focusRequests, wraps: wraps, closeAsk: close)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      Hairline()
      statusBar
    }
    // Attached while on screen; a server nobody looks at is stopped after a while.
    .task(id: LanguageKey(url: doc.url, on: model.usesLanguageServers, trusted: model.allowsIntelligence(doc))) { await model.attachLanguageServer(doc) }
    .onDisappear { model.languageServers.hidden(doc) }
    .onAppear { doc.editor.onGoToLine = { goingToLine = true } }
    .task {
      // Commits, checkouts and branch switches change what the marks compare with, and none
      // of them touch this file. The check is one `git rev-parse` unless HEAD's copy changed.
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(5))
        if !Task.isCancelled, AppActivity.shared.isForeground { doc.editor.refreshMarks() }
      }
    }
    .background {
      if dock.focused {
        Group {
          // `focused` can outlast the keyboard (a drawer opened over it). The editor's other
          // keys are the text view's own, so they never reach past it.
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
    doc.editor.takeKeyboard()
  }

  private var statusBar: some View {
    HStack(spacing: 10) {
      Button { goingToLine = true } label: { Text(position) }
        .help("Go to line (⌃G)")
        .popover(isPresented: $goingToLine, arrowEdge: .top) {
          GoToLine { line in
            goingToLine = false
            if let line {
              doc.editor.reveal(line: line)
              DispatchQueue.main.async { doc.editor.takeKeyboard() }
            }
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
      if width >= 380 {
        Button { wraps.toggle() } label: {
          Image(systemName: "text.word.spacing").foregroundStyle(wraps ? Theme.accent : Theme.textMuted)
        }
        .help(wraps ? "Stop wrapping long lines" : "Wrap long lines")
        .accessibilityLabel("Wrap long lines")
      }
      Spacer(minLength: 4)
      Button { if doc.asking { close() } else { doc.askRequests += 1 } } label: {
        HStack(spacing: 4) {
          Image(systemName: "sparkles").font(.system(size: 10, weight: .semibold))
          Text("Ask Agent").font(Theme.ui(11, .semibold))
          KeyHint("⌘L")
        }
        .foregroundStyle(Theme.accent)
      }
      .help("Hand this file, or the selected lines, to an agent")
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
    let errors = doc.problems.filter { $0.severity == .error }.count
    let warnings = doc.problems.filter { $0.severity == .warning }.count
    if errors + warnings > 0 {
      Button { doc.editor.nextProblem() } label: {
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
    Button { doc.editor.step(delta) } label: {
      Image(systemName: symbol).font(.system(size: 9, weight: .bold)).frame(width: 14, height: 16).contentShape(Rectangle())
    }
    .help(help).accessibilityLabel(help)
  }

  private var position: String {
    let caret = doc.caret
    guard caret.selected else { return "Line \(caret.lines.lowerBound)" }
    return caret.lines.count == 1 ? "Line \(caret.lines.lowerBound) selected" : "\(caret.lines.count) lines selected"
  }
}

private struct GoToLine: View {
  let go: (Int?) -> Void
  @State private var line = ""
  @FocusState private var focused: Bool

  var body: some View {
    TextField("Line number", text: $line)
      .textFieldStyle(.roundedBorder)
      .frame(width: 130)
      .focused($focused)
      .onSubmit { go(Int(line.trimmingCharacters(in: .whitespaces))) }
      .padding(10)
      .onAppear { focused = true }
  }
}

/// Above the message box while a file of this chat's checkout is open in the editor: a switch
/// that sends the file and lines along with every message. A view of its own, so moving the
/// caret redraws this chip and not the composer.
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
