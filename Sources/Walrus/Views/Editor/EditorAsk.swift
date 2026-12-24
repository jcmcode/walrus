import AppKit
import SwiftUI
import WalrusCore

/// Keeps the "Ask Agent" card at the selected lines: under them, following a scroll or a new
/// selection. A view over the editor like the autocomplete list, and not a popover, whose window
/// would close at the first click in the code being asked about.
@MainActor
final class EditorAskController {
  private weak var host: CodeEditorHost?
  private var card: CardView?
  /// Measured by the card: it grows with the question.
  private var height: CGFloat = 108
  var onCommandReturn: (() -> Void)?
  static let maxWidth: CGFloat = 480

  init(_ host: CodeEditorHost) { self.host = host }

  func update(open: Bool, model: AppModel, close: @escaping () -> Void) {
    guard open, let host, let doc = host.doc, let container = host.scroll.superview else { return remove() }
    if card == nil {
      let content = EditorAskCard(doc: doc, close: close)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self] in
          self?.height = $0
          self?.place()
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .environment(model)
      let view = CardView(rootView: AnyView(content))
      // Sized by `place`; its own constraints would fight that.
      view.sizingOptions = []
      view.controller = self
      card = view
      container.addSubview(view)
      host.text.placeAskButton()  // the card takes over from the button
    }
    place()
  }

  func remove() {
    guard let card else { return }
    card.removeFromSuperview()
    self.card = nil
    onCommandReturn = nil  // it holds the document
    host?.text.placeAskButton()
  }

  /// The editor was mounted somewhere else, which puts it on top.
  func move(into container: NSView) {
    guard let card else { return }
    container.addSubview(card)
    place()
  }

  /// For a view in the middle of its own layout: measuring lines there would start another.
  func placeSoon() {
    guard card != nil, !placing else { return }
    placing = true
    DispatchQueue.main.async { [weak self] in
      self?.placing = false
      self?.place()
    }
  }
  private var placing = false

  func place() {
    guard let card, let host, host.isSettled, let doc = host.doc, let container = host.scroll.superview else { return }
    let last = host.index.count
    let lines = min(doc.caret.lines.lowerBound, last)...min(doc.caret.lines.upperBound, last)
    // The two ends only: a range would lay out everything between them, on every scroll.
    func row(_ line: Int) -> NSRect? { host.text.lineFragments(host.index.range(ofLines: line...line), index: host.index) }
    let ends = [row(lines.lowerBound), row(lines.upperBound)].compactMap { $0 }
    // An empty file that hasn't been laid out has no rows yet.
    let rect = ends.dropFirst().reduce(ends.first ?? NSRect(origin: host.text.textContainerOrigin, size: NSSize(width: 1, height: 18))) { $0.union($1) }
    let size = container.bounds.size
    func fromTop(_ rect: NSRect) -> CGFloat { container.isFlipped ? rect.minY : size.height - rect.maxY }
    // The code's own area, which is shorter while the find bar is open.
    let area = container.convert(host.scroll.contentView.frame, from: host.scroll)
    let spot = container.convert(rect, from: host.text)
    let top = fromTop(spot) - fromTop(area)
    let y = fromTop(area)
      + EditorAskPlacement.top(selection: top...(top + spot.height), card: height, viewport: area.height)
    // Clear of the line numbers when there is room, so they can still be clicked.
    let gutter = (host.scroll.verticalRulerView?.frame.width ?? 0) + 6
    let left = size.width - gutter - 12 >= 300 ? gutter : 8
    let width = max(0, min(Self.maxWidth, size.width - left - 12))
    let frame = NSRect(x: left, y: container.isFlipped ? y : size.height - y - height, width: width, height: height)
    if card.frame != frame { card.frame = frame }
  }

  func covers(_ event: NSEvent) -> Bool {
    guard let card, let holder = card.superview else { return false }
    return card.frame.contains(holder.convert(event.locationInWindow, from: nil))
  }

  /// Back to the code with nothing typed: the card has served its purpose. With a question in
  /// it, it stays, so other lines can be picked for that question.
  func codeClicked() {
    guard let doc = host?.doc, doc.asking, !doc.askWorking,
      doc.askText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return }
    dismiss()
  }

  /// Put it away. What was typed stays with the document.
  func dismiss() {
    host?.doc?.asking = false
    host?.doc?.askError = nil
  }

  var cardHasKeyboard: Bool {
    guard let card, let view = card.window?.firstResponder as? NSView else { return false }
    return view.isDescendant(of: card)
  }

  /// The user is still at this editor: it is on screen, and nothing else took the keyboard
  /// while a question was on its way. The field gives it up meanwhile, to the window or, after a
  /// click on Send, to the panel.
  func isAttended(in model: AppModel) -> Bool {
    guard card != nil, let container = host?.scroll.superview, let window = container.window else { return false }
    guard let view = window.firstResponder as? NSView else { return model.markdownPanelFocused }
    return view.isDescendant(of: container) || MarkdownPanelHitArea.holdsKeyboard(in: window)
  }

  private final class CardView: NSHostingView<AnyView> {
    weak var controller: EditorAskController?

    /// ⌘⏎, only while the card has the keyboard: typed in the chat beside it, it is not about
    /// this card. Not a SwiftUI shortcut, whose idea of the focus can trail the window's.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      if event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76,
        event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
        let controller, controller.cardHasKeyboard, let run = controller.onCommandReturn
      {
        run()
        return true
      }
      return super.performKeyEquivalent(with: event)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  }
}

/// "What should the agent do with these lines?", at those lines. It says what will be sent and
/// where it goes: the file and lines, the branch they are on, and the chat.
struct EditorAskCard: View {
  @Environment(AppModel.self) private var model
  @Bindable var doc: MarkdownDocument
  let close: () -> Void
  /// Found once per opening and after a chat change: it looks at every chat's folder.
  @State private var chats: [ThreadInfo] = []
  /// The user's own pick; without one the first chat, so it follows the pane in front.
  @State private var picked: AppModel.EditorAskTarget?
  @State private var branch: String?
  @FocusState private var focused: Bool

  private var newChat: AppModel.EditorAskTarget? {
    let agent = model.activeProject.map { model.preferredAgent(for: $0) } ?? ""
    let known = model.availableAgents.contains { $0.id == agent } ? agent : model.availableAgents.first?.id
    return known.map { .newChat(agent: $0) }
  }

  /// What ⌘⏎ starts: the agent picked in the menu, else the project's usual one.
  private var anotherChat: AppModel.EditorAskTarget? {
    if case .newChat? = target { return target }
    return newChat
  }

  private var target: AppModel.EditorAskTarget? {
    if let picked {
      if case .chat(let id) = picked, !chats.contains(where: { $0.id == id }) {} else { return picked }
    }
    return chats.first.map { .chat($0.id) } ?? newChat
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

  private var ready: Bool {
    !doc.askText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && target != nil && !doc.askWorking
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      context
      TextField("Ask a question or describe a change…", text: $doc.askText, axis: .vertical)
        .textFieldStyle(.plain)
        .font(Theme.ui(13)).foregroundStyle(Theme.text)
        .lineLimit(1...8)
        .focused($focused)
        // What arrives is what was there when it was sent.
        .disabled(doc.askWorking)
        .onSubmit { hand(to: target) }
        .onKeyPress(keys: [.return], phases: .down) { press in
          guard press.modifiers == .shift else { return .ignored }
          let field = doc.editor.text.window?.firstResponder
          return field?.tryToPerform(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), with: nil) == true
            ? .handled : .ignored
        }
        .padding(.horizontal, 2)
      actions
      if let note { Text(note.text).font(Theme.ui(10.5)).foregroundStyle(note.color).lineLimit(3) }
    }
    .padding(10)
    .outlined(SurfaceRole.popover.fill, stroke: focused ? Theme.accent.opacity(0.6) : Theme.borderStrong, radius: Theme.radiusLarge)
    .onExitCommand(perform: close)
    .onAppear {
      chats = model.editorTargets(doc)
      doc.editor.ask.onCommandReturn = { hand(to: anotherChat) }
      takeKeyboard()
    }
    .onChange(of: doc.askRequests) {
      chats = model.editorTargets(doc)
      takeKeyboard()
    }
    .onChange(of: doc.askWorking) { _, working in
      guard !working, doc.asking, doc.askError != nil else { return }
      if doc.editor.ask.isAttended(in: model) { takeKeyboard() }
    }
    .onChange(of: model.selection) { chats = model.editorTargets(doc) }
    .onChange(of: doc.url) { chats = model.editorTargets(doc) }
    .task(id: doc.url) {
      // Asked of Git, not of a chat: whoever last switched branches there may not be one.
      guard let folder = doc.directory?.path else { return }
      let now = await Task.detached(priority: .userInitiated) { Git.currentBranch(folder) }.value
      if !Task.isCancelled { branch = now }
    }
  }

  private var context: some View {
    HStack(spacing: 8) {
      HStack(spacing: 4) {
        Image(systemName: doc.caret.selected ? "text.line.first.and.arrowtriangle.forward" : "doc.text")
          .font(.system(size: 9.5))
        Text(verbatim: reference).font(Theme.mono(10.5, .medium)).lineLimit(1).truncationMode(.head)
      }
      .foregroundStyle(Theme.accent)
      .padding(.horizontal, 7).padding(.vertical, 3)
      .background(Theme.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: Theme.radius))
      .layoutPriority(1)
      .help(doc.caret.selected ? "These lines go with your message" : "This file goes with your message")
      if let branch {
        HStack(spacing: 4) {
          Image(systemName: "arrow.triangle.branch").font(.system(size: 9.5))
          Text(verbatim: branch).font(Theme.mono(10.5)).lineLimit(1).truncationMode(.middle)
        }
        .foregroundStyle(Theme.textMuted)
        .help("The agent works in this file's checkout, on this branch")
      }
      Spacer(minLength: 0)
      Button(action: close) {
        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.textMuted)
          .frame(width: 18, height: 18).contentShape(Rectangle())
      }
      .buttonStyle(.plain).help("Close (Esc)").accessibilityLabel("Close")
    }
  }

  private var actions: some View {
    HStack(spacing: 10) {
      targetMenu
      Spacer(minLength: 0)
      if case .chat? = target, let newChat {
        Button { hand(to: newChat) } label: {
          HStack(spacing: 5) {
            Text("New Chat").font(Theme.ui(11.5)).foregroundStyle(ready ? Theme.textDim : Theme.textFaint)
            KeyHint("⌘⏎")
          }
        }
        .buttonStyle(.plain).disabled(!ready).fixedSize()
        .help("Start another agent on this, in the same checkout")
      }
      Button { hand(to: target) } label: {
        HStack(spacing: 5) {
          if doc.askWorking { ProgressView().controlSize(.mini) }
          Text(joinsDraft ? "Add to Chat" : "Send").font(Theme.ui(11.5, .semibold))
          if !doc.askWorking { Image(systemName: "return").font(.system(size: 9, weight: .bold)) }
        }
        .foregroundStyle(ready ? Theme.onAccent : Theme.textMuted)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(ready ? Theme.accent : Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
      }
      .buttonStyle(.plain).disabled(!ready).fixedSize()
    }
  }

  /// After this update: the view is not in the window while it first appears.
  private func takeKeyboard() {
    DispatchQueue.main.async {
      guard !doc.editor.ask.cardHasKeyboard else { return }
      // Still set after the editor was mounted somewhere else, which took the keyboard away.
      if focused { focused = false }
      DispatchQueue.main.async {
        focused = true
        // A field that gets the keyboard selects its text, and the next key would replace a
        // question that was kept or filled in. Go on after it instead.
        DispatchQueue.main.async {
          guard doc.editor.ask.cardHasKeyboard, let field = doc.editor.text.window?.firstResponder as? NSTextView else { return }
          field.setSelectedRange(NSRange(location: (field.string as NSString).length, length: 0))
        }
      }
    }
  }

  private var note: (text: String, color: Color)? {
    if let error = doc.askError { return (error, Theme.red) }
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
      Divider()
      Button("Put in Message Box Without Sending") { hand(to: target, send: false) }
        .disabled(target == nil || doc.askWorking)
    } label: {
      Text(targetTitle).font(Theme.ui(11.5, .medium)).lineLimit(1)
    }
    .menuStyle(.borderlessButton)
    .frame(maxWidth: 230, alignment: .leading)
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

  private func hand(to target: AppModel.EditorAskTarget?, send: Bool = true) {
    guard let target, !doc.askWorking, ready || !send else { return }
    // What the button said when it was pressed: that draft can be sent during the save.
    let send = send && !(target == self.target && joinsDraft)
    doc.askWorking = true
    doc.askError = nil
    let asked = doc.askText
    model.askAgent(doc, instruction: asked, target: target, send: send) { [doc, close, model] result in
      doc.askWorking = false
      if case .failed(let why) = result {
        doc.askError = why
        chats = model.editorTargets(doc)  // the one picked may be what's gone
        doc.asking = true  // closed meanwhile: the user still has to hear of it
        return
      }
      // Kept until it has arrived somewhere.
      if doc.askText == asked { doc.askText = "" }
      // Sent: back to the code, with the answer coming in beside it, unless the user has gone
      // elsewhere. In a message box: the keyboard is there, to finish it.
      if case .sent = result, doc.asking, doc.editor.ask.isAttended(in: model) { close() } else { doc.asking = false }
    }
  }
}
