import AppKit
import SwiftUI
import WalrusCore

/// How much room the card has. A pane can be split until only a few lines show.
@MainActor
@Observable
final class EditorAskRoom {
  /// Only the question and who gets it.
  var short = false
}

/// Keeps the "Ask Agent" card under the selected lines of one pane. Not a popover, whose window
/// would close at the first click in the code being asked about.
@MainActor
final class EditorAskController {
  private weak var host: CodeEditorHost?
  private var card: CardView?
  /// Measured by the card: it grows with the question.
  private var height: CGFloat = 132
  private let room = EditorAskRoom()
  /// The least height that takes the whole card with a line of question.
  static let wholeHeight: CGFloat = 150
  var isOpen: Bool { card != nil }
  /// Where it is in the editor's own area.
  var frame: NSRect { card?.frame ?? .zero }
  var onCommandReturn: (() -> Void)?
  static let maxWidth: CGFloat = 480

  init(_ host: CodeEditorHost) { self.host = host }

  func update(open: Bool, model: AppModel, close: @escaping () -> Void) {
    guard open, let host, let doc = host.doc, let container = host.scroll.superview else { return remove() }
    if card == nil {
      let content = EditorAskCard(doc: doc, host: host, room: room, close: close)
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
    guard let card, let host, host.isSettled, let container = host.scroll.superview else { return }
    let last = host.index.count, caret = host.shown.caret
    let lines = min(caret.lines.lowerBound, last)...min(caret.lines.upperBound, last)
    // The two ends only: a range would lay out everything between them, on every scroll.
    func row(_ line: Int) -> NSRect? { host.text.lineFragments(host.index.range(ofLines: line...line), index: host.index) }
    let ends = [row(lines.lowerBound), row(lines.upperBound)].compactMap { $0 }
    // An empty file that hasn't been laid out has no rows yet.
    let rect = ends.dropFirst().reduce(ends.first ?? NSRect(origin: host.text.textContainerOrigin, size: NSSize(width: 1, height: 18))) { $0.union($1) }
    let size = container.bounds.size
    func fromTop(_ rect: NSRect) -> CGFloat { container.isFlipped ? rect.minY : size.height - rect.maxY }
    // The code's own area, which is shorter while the find bar is open.
    let area = container.convert(host.scroll.contentView.frame, from: host.scroll)
    let short = area.height > 0 && area.height < Self.wholeHeight
    if room.short != short { room.short = short }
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

  /// Closes an empty card. With a question in it, it stays, so other lines can be picked.
  func codeClicked() {
    guard isOpen, let doc = host?.doc, !doc.askWorking,
      doc.askText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return }
    dismiss()
  }

  /// What was typed stays with the document.
  func dismiss() {
    host?.doc?.asking = false
    host?.doc?.askError = nil
  }

  var cardHasKeyboard: Bool {
    guard let card, let view = card.window?.firstResponder as? NSView else { return false }
    return view.isDescendant(of: card)
  }

  /// The field's input method can still be deciding which text belongs in the question.
  var composing: Bool {
    (card?.window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
  }

  /// It is on screen, and nothing else took the keyboard while a question was on its way. The field
  /// gives it up meanwhile, to the window or, after a click on Send, to the panel.
  func isAttended(in model: AppModel) -> Bool {
    guard card != nil, let container = host?.scroll.superview, let window = container.window else { return false }
    if let view = window.firstResponder as? NSView, view.isDescendant(of: container) { return true }
    // Another pane of the editor is another place.
    guard let pane = host?.pane, model.markdownDock?.panes.focused == pane else { return false }
    return window.firstResponder is NSView ? MarkdownPanelHitArea.holdsKeyboard(in: window) : model.markdownPanelFocused
  }

  private final class CardView: NSHostingView<AnyView> {
    weak var controller: EditorAskController?

    /// ⌘⏎, only while the card has the keyboard: typed in the chat beside it, it is not about this
    /// card. Not a SwiftUI shortcut, whose idea of the focus can trail the window's.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      if event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76,
        event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
        let controller, controller.cardHasKeyboard, !controller.composing, let run = controller.onCommandReturn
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
/// where it goes: the file and lines, their branch, and the chat.
struct EditorAskCard: View {
  @Environment(AppModel.self) private var model
  @Bindable var doc: MarkdownDocument
  /// The pane whose selection is sent, whichever pane is in use.
  let host: CodeEditorHost
  var room = EditorAskRoom()
  let close: () -> Void
  /// Found once per opening and after a chat change: it looks at every chat's folder.
  @State private var chats: [ThreadInfo] = []
  @State private var branch: String?
  @FocusState private var focused: Bool

  private var caret: EditorCaret { host.shown.caret }
  private var newChat: AppModel.EditorAskTarget? { model.newAskTarget(doc) }

  /// What ⌘⏎ starts: the agent picked in the menu, else the project's usual one.
  private var anotherChat: AppModel.EditorAskTarget? {
    if case .newChat? = target { return target }
    return newChat
  }

  private var target: AppModel.EditorAskTarget? { model.askTarget(doc, chats: chats) }

  /// Cheap, and changes when the picked chat is archived or its worktree goes.
  private var pickedIsUsable: Bool {
    guard case .chat(let id)? = doc.askTarget else { return true }
    return model.threadInfo(for: id)?.archived == false && !model.worktreeUnavailable(id)
  }

  /// That chat's message box already holds something, so this joins it instead of being sent.
  private var joinsDraft: Bool {
    guard case .chat(let id)? = target else { return false }
    return model.drafts[id]?.isEmpty == false || model.draftAttachments[id]?.isEmpty == false
  }

  private var reference: String {
    guard caret.selected else { return doc.title }
    return EditorSelection.reference(doc.title, caret.lines)
  }

  private var ready: Bool {
    !doc.askText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && target != nil && !doc.askWorking
  }

  var body: some View {
    VStack(alignment: .leading, spacing: room.short ? 4 : 9) {
      if !room.short { context }
      TextField(room.short ? "Ask an agent…" : "Ask a question or describe a change…", text: $doc.askText, axis: .vertical)
        .textFieldStyle(.plain)
        .font(Theme.ui(13)).foregroundStyle(Theme.text)
        .lineLimit(1...(room.short ? 1 : 8))
        .focused($focused)
        // What arrives is what was there when it was sent.
        .disabled(doc.askWorking)
        .onSubmit { if !host.ask.composing { hand(to: target) } }
        .onKeyPress(keys: [.return], phases: .down) { press in
          guard press.modifiers == .shift, !host.ask.composing else { return .ignored }
          let field = host.text.window?.firstResponder
          return field?.tryToPerform(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), with: nil) == true
            ? .handled : .ignored
        }
        .padding(.horizontal, 2)
      if !room.short { quickAsks }
      actions
      if let note, !room.short || doc.askError != nil { Text(note.text).font(Theme.ui(10.5)).foregroundStyle(note.color).lineLimit(3) }
    }
    .padding(.horizontal, 10).padding(.vertical, room.short ? 5 : 10)
    .outlined(SurfaceRole.popover.fill, stroke: focused ? Theme.accent.opacity(0.6) : Theme.borderStrong, radius: Theme.radiusLarge)
    .onExitCommand(perform: close)
    .onAppear {
      chats = model.editorTargets(doc)
      host.ask.onCommandReturn = { hand(to: anotherChat) }
      if doc.askRequests != doc.askServed { takeKeyboard() }
    }
    .onChange(of: doc.askRequests) {
      chats = model.editorTargets(doc)
      takeKeyboard()
    }
    .onChange(of: doc.askWorking) { _, working in
      guard !working, doc.asking, doc.askError != nil else { return }
      if host.ask.isAttended(in: model) { takeKeyboard() }
    }
    .onChange(of: pickedIsUsable) { chats = model.editorTargets(doc) }
    .onChange(of: model.selection) { chats = model.editorTargets(doc) }
    .onChange(of: doc.url) { chats = model.editorTargets(doc) }
    .task(id: BranchKey(url: doc.url, revision: model.switchedCheckout?.revision)) {
      // Asked of Git, not of a chat: whoever last switched branches there may not be one.
      guard let folder = doc.directory?.path else { return }
      let now = await Task.detached(priority: .userInitiated) { Git.currentBranch(folder) }.value
      if !Task.isCancelled { branch = now }
    }
  }

  private struct BranchKey: Hashable {
    let url: URL?
    /// Another branch was checked out from here.
    let revision: UUID?
  }

  private var context: some View {
    HStack(spacing: 8) {
      HStack(spacing: 4) {
        Image(systemName: caret.selected ? "text.line.first.and.arrowtriangle.forward" : "doc.text")
          .font(.system(size: 9.5))
        Text(verbatim: reference).font(Theme.mono(10.5, .medium)).lineLimit(1).truncationMode(.head)
      }
      .foregroundStyle(Theme.accent)
      .padding(.horizontal, 7).padding(.vertical, 3)
      .background(Theme.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: Theme.radius))
      .layoutPriority(1)
      .help(caret.selected ? "These lines go with your message" : "This file goes with your message")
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
    // In a narrow pane ⌘⏎ is left to those who know it, and to the menu.
    ViewThatFits(in: .horizontal) {
      actionRow(offersNew: true)
      actionRow(offersNew: false)
    }
  }

  private func actionRow(offersNew: Bool) -> some View {
    HStack(spacing: 10) {
      targetMenu.frame(minWidth: offersNew ? 120 : 60, alignment: .leading)
      Spacer(minLength: 0)
      if offersNew, case .chat? = target, let newChat {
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

  /// Sent as they are: what is typed above stays there.
  private var quickAsks: some View {
    ViewThatFits(in: .horizontal) {
      quickRow(EditorQuickAsk.allCases, handOff: "Hand Off as New Task…")
      quickRow(EditorQuickAsk.allCases, handOff: "New Task…")
      quickRow([.explain, .review, .fix], handOff: nil)
    }
    .font(Theme.ui(11, .medium))
    .foregroundStyle(Theme.textDim)
    .buttonStyle(.plain)
    .padding(.horizontal, 2)
  }

  private func quickRow(_ asks: [EditorQuickAsk], handOff title: String?) -> some View {
    HStack(spacing: 13) {
      ForEach(asks, id: \.self) { ask in
        Button(ask.title) { hand(to: target, quick: ask) }
          .disabled(target == nil || doc.askWorking)
          .help(ask.instruction(selection: caret.selected))
      }
      .fixedSize()
      Spacer(minLength: 0)
      if let title {
        Button(title, action: handOff).fixedSize().help(Self.handOffHelp)
      } else {
        Menu {
          ForEach(EditorQuickAsk.allCases.filter { !asks.contains($0) }, id: \.self) { ask in
            Button(ask.title) { hand(to: target, quick: ask) }.disabled(target == nil || doc.askWorking)
          }
          Button("Hand Off as New Task…", action: handOff)
        } label: {
          Image(systemName: "ellipsis").frame(width: 18, height: 16).contentShape(Rectangle())
        }
        .menuStyle(.button).menuIndicator(.hidden).fixedSize()
        .help("Write tests, or hand off as a new task").accessibilityLabel("More")
      }
    }
  }

  private static let handOffHelp = "Start a new chat on this, with the agent and checkout you pick"

  private func handOff() {
    let asked = doc.askText
    model.openEditorTask(doc, instruction: asked, in: host) { [doc] in if doc.askText == asked { doc.askText = "" } }
  }

  /// A pane switch or an overlay can land between the request and either focus step.
  private var canFocusQuestion: Bool {
    guard doc.asking, doc.uses(host), let window = host.text.window, window.attachedSheet == nil,
      !model.editorCovered, !TerminalPanelMarker.covers(host.text), let dock = model.markdownDock
    else { return false }
    return dock.isShown && dock.focused && !dock.showsChanges && dock.selectedID == doc.id && dock.panes.focused == host.pane
  }

  /// Only when asked for, in the pane in use. Deferred: the view isn't in the window yet.
  private func takeKeyboard() {
    doc.askServed = doc.askRequests
    DispatchQueue.main.async {
      guard canFocusQuestion, !host.ask.cardHasKeyboard else { return }
      // Still set after the editor was mounted somewhere else, which took the keyboard away.
      if focused { focused = false }
      DispatchQueue.main.async {
        guard canFocusQuestion else { return }
        focused = true
        // A field that gets the keyboard selects its text, and the next key would replace a
        // question that was kept or filled in. Go on after it instead.
        DispatchQueue.main.async {
          guard canFocusQuestion, host.ask.cardHasKeyboard, let field = host.text.window?.firstResponder as? NSTextView,
            !field.hasMarkedText() else { return }
          field.setSelectedRange(NSRange(location: (field.string as NSString).length, length: 0))
        }
      }
    }
  }

  private var note: (text: String, color: Color)? {
    if let error = doc.askError { return (error, Theme.red) }
    if target == nil { return (model.noAskTarget(doc), Theme.amber) }
    if joinsDraft { return ("That chat has an unsent message; this is added to it.", Theme.textMuted) }
    return doc.isDirty ? ("The file is saved first, so the agent sees what you see.", Theme.textMuted) : nil
  }

  private var targetMenu: some View {
    Menu {
      if !chats.isEmpty {
        Section("Chats in this checkout") {
          ForEach(chats.prefix(12)) { chat in
            Button("\(chat.title) · \(model.config.agent(chat.agent)?.name ?? chat.agent)") { pick(.chat(chat.id)) }
          }
        }
      }
      Section("New chat with") {
        ForEach(model.availableAgents) { agent in
          Button(agent.name) { pick(.newChat(agent: agent.id)) }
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
    case nil: doc.askTarget == nil ? "No agent" : "Pick a chat"
    }
  }

  private func pick(_ target: AppModel.EditorAskTarget) {
    doc.askTarget = target
    doc.askError = nil
  }

  private func hand(to target: AppModel.EditorAskTarget?, send: Bool = true, quick: EditorQuickAsk? = nil) {
    guard let target, !doc.askWorking, ready || !send || quick != nil else { return }
    // What the button said when it was pressed: that draft can be sent during the save.
    let send = send && !(target == self.target && joinsDraft)
    doc.askWorking = true
    doc.askError = nil
    let asked = doc.askText
    let question = quick?.instruction(selection: caret.selected) ?? asked
    model.askAgent(doc, instruction: question, target: target, send: send, in: host) { [doc, host, close, model] result in
      doc.askWorking = false
      if case .failed(let why) = result {
        doc.askError = why
        chats = model.editorTargets(doc)  // the one picked may be what's gone
        doc.asking = true  // closed meanwhile: the user still has to hear of it
        return
      }
      // Kept until it has arrived somewhere; a quick ask was never the question typed there.
      if quick == nil, doc.askText == asked { doc.askText = "" }
      // Sent: back to the code, with the answer coming in beside it, unless the user has gone
      // elsewhere. In a message box: the keyboard is there, to finish it.
      if case .sent = result, doc.asking, host.ask.isAttended(in: model) { close() } else { doc.asking = false }
    }
  }
}
