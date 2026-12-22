import AppKit
import SwiftUI
import WalrusCore

/// A code file in the editor panel: the text, "Ask Agent" when it is open, and a status bar.
struct CodeEditorPane: View {
  let doc: MarkdownDocument
  let dock: MarkdownDock
  let width: CGFloat
  @Environment(AppModel.self) private var model
  @AppStorage("editorWraps") private var wraps = false
  @State private var goingToLine = false

  var body: some View {
    VStack(spacing: 0) {
      CodeEditorView(doc: doc, focus: dock.focused, focusRequests: dock.focusRequests, wraps: wraps)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      if doc.asking {
        EditorAskPanel(doc: doc) { close() }
      }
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

/// "What should the agent do with these lines?", docked under the text so the code being
/// asked about stays in view.
struct EditorAskPanel: View {
  @Environment(AppModel.self) private var model
  @Bindable var doc: MarkdownDocument
  let close: () -> Void
  /// Found once per opening and after a chat change: it looks at every chat's folder.
  @State private var chats: [ThreadInfo] = []
  /// The user's own pick; without one the first chat, so it follows the pane in front.
  @State private var picked: AppModel.EditorAskTarget?
  @State private var outcome: AppModel.EditorAskOutcome?
  @State private var working = false
  @FocusState private var focused: Bool

  private var target: AppModel.EditorAskTarget? {
    if let picked {
      if case .chat(let id) = picked, !chats.contains(where: { $0.id == id }) {} else { return picked }
    }
    return chats.first.map { .chat($0.id) } ?? model.availableAgents.first.map { .newChat(agent: $0.id) }
  }

  /// That chat's message box already holds something, so this joins it instead of being sent.
  private var joinsDraft: Bool {
    guard case .chat(let id)? = target else { return false }
    return model.drafts[id]?.isEmpty == false || model.draftAttachments[id]?.isEmpty == false
  }

  private var reference: String {
    guard doc.caret.selected else { return doc.title }
    return EditorSelection.reference(doc.title, doc.caret.lines)
  }

  var body: some View {
    let ready = !doc.askText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && target != nil && !working
    VStack(alignment: .leading, spacing: 8) {
      Hairline()
      HStack(spacing: 6) {
        HStack(spacing: 4) {
          Image(systemName: doc.caret.selected ? "text.line.first.and.arrowtriangle.forward" : "doc.text")
            .font(.system(size: 9.5))
          Text(verbatim: reference).font(Theme.mono(10.5, .medium)).lineLimit(1).truncationMode(.head)
        }
        .foregroundStyle(Theme.accent)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(Theme.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: Theme.radius))
        Image(systemName: "arrow.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.textFaint)
        targetMenu
        Spacer(minLength: 0)
        Button(action: close) {
          Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.textMuted)
            .frame(width: 18, height: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("Close (Esc)").accessibilityLabel("Close")
      }
      HStack(alignment: .bottom, spacing: 8) {
        TextField(
          doc.caret.selected ? "What should the agent do with these lines?" : "What should the agent do with this file?",
          text: $doc.askText, axis: .vertical)
          .textFieldStyle(.plain)
          .font(Theme.ui(12.5)).foregroundStyle(Theme.text)
          .lineLimit(1...6)
          .focused($focused)
          .onSubmit { if ready { hand(send: !joinsDraft) } }
          .padding(.horizontal, 9).padding(.vertical, 6)
          .outlined(Theme.raised, stroke: focused ? Theme.accent : Theme.border, radius: Theme.radius)
        if !joinsDraft {
          Button("Add to Chat") { hand(send: false) }
            .font(Theme.ui(11.5)).foregroundStyle(Theme.textDim)
            .buttonStyle(.plain).padding(.vertical, 6)
            .disabled(target == nil || working)
            .help("Put it in the message box to finish there. Nothing is sent.")
        }
        // What the label said when it was pressed: that draft can be sent during the save.
        Button { hand(send: !joinsDraft) } label: {
          Text(joinsDraft ? "Add to Chat" : "Send")
            .font(Theme.ui(11.5, .semibold))
            .foregroundStyle(ready ? Theme.onAccent : Theme.textMuted)
            .padding(.horizontal, 11).padding(.vertical, 6)
            .background(ready ? Theme.accent : Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
        }
        .buttonStyle(.plain).disabled(!ready).fixedSize()
      }
      if let note { Text(note.text).font(Theme.ui(10.5)).foregroundStyle(note.color).lineLimit(2) }
    }
    .padding(.horizontal, 10).padding(.bottom, 9)
    .background(Theme.panel)
    .onExitCommand(perform: close)
    .onAppear {
      chats = model.editorTargets(doc)
      focused = true
    }
    .onChange(of: doc.askRequests) {
      chats = model.editorTargets(doc)
      outcome = nil
      focused = true
    }
    .onChange(of: model.selection) { chats = model.editorTargets(doc) }
    .onChange(of: doc.url) { chats = model.editorTargets(doc) }
  }

  private var note: (text: String, color: Color)? {
    switch outcome {
    case .sent(let id): return ("Sent to “\(model.threadInfo(for: id)?.title ?? "the chat")”.", Theme.green)
    case .added(let id): return ("Added to the message box of “\(model.threadInfo(for: id)?.title ?? "the chat")”, not sent.", Theme.textMuted)
    case .failed(let why): return (why, Theme.red)
    case nil: break
    }
    if target == nil { return ("No agent is available. Turn one on in Settings.", Theme.amber) }
    if joinsDraft { return ("That chat has an unsent message; this is added to it.", Theme.textMuted) }
    return doc.isDirty ? ("The file is saved first, so the agent sees what you see.", Theme.textMuted) : nil
  }

  private var targetMenu: some View {
    Menu {
      if !chats.isEmpty {
        Section("Chats in this checkout") {
          ForEach(chats.prefix(12)) { chat in
            Button("\(chat.title) · \(model.config.agent(chat.agent)?.name ?? chat.agent)") { picked = .chat(chat.id) }
          }
        }
      }
      Section("New chat with") {
        ForEach(model.availableAgents) { agent in
          Button(agent.name) { picked = .newChat(agent: agent.id) }
        }
      }
    } label: {
      Text(targetTitle).font(Theme.ui(11.5, .medium)).lineLimit(1)
    }
    .menuStyle(.borderlessButton)
    .frame(maxWidth: 220, alignment: .leading)
    .fixedSize(horizontal: false, vertical: true)
    .help("Which agent gets it")
  }

  private var targetTitle: String {
    switch target {
    case .chat(let id): model.threadInfo(for: id)?.title ?? "Chat"
    case .newChat(let agent): "New \(model.config.agent(agent)?.name ?? agent) chat"
    case nil: "No agent"
    }
  }

  private func hand(send: Bool) {
    guard let target, !working else { return }
    working = true
    outcome = nil
    let asked = doc.askText
    model.askAgent(doc, instruction: asked, target: target, send: send) { result in
      working = false
      outcome = result
      if case .failed = result { return }
      // Kept until it has arrived somewhere; anything typed since stays.
      if doc.askText == asked { doc.askText = "" }
      // The next question goes to the same chat, not to another new one.
      if case .newChat = target {
        chats = model.editorTargets(doc)
        switch result {
        case .sent(let id), .added(let id): picked = .chat(id)
        case .failed: break
        }
      }
    }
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
      let name = doc.caret.selected ? EditorSelection.reference(doc.title, doc.caret.lines) : doc.title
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
