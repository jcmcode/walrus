import AppKit
import SwiftUI
import WalrusCore

// Autocomplete, hover, definitions and formatting for `CodeEditorHost`. Every answer is
// checked against the text it was asked about and dropped if that has changed.

extension CodeEditorHost {
  private var place: (server: LanguageServerClient, url: URL)? {
    guard let server, let url = doc?.url else { return nil }
    return (server, url)
  }

  func goToDefinition() {
    guard let (server, url) = place else { return NSSound.beep() }
    let at = index.position(at: text.selectedRange().location)
    let revision = doc?.textRevision, caret = text.selectedRange()
    // The last place asked about is the one that is wanted.
    definitionTask?.cancel()
    definitionTask = Task { [weak self] in
      let found = await server.definition(url, at: at)
      guard let self, !Task.isCancelled, self.doc?.textRevision == revision, self.text.window != nil,
        self.text.selectedRange() == caret
      else { return }
      guard let found else { return NSSound.beep() }
      self.doc?.editorActions?.open(found)
    }
  }

  func goBack() { doc?.editorActions?.back() }

  func format() {
    guard let (server, url) = place, server.can("documentFormattingProvider"), let doc else { return NSSound.beep() }
    let revision = doc.textRevision, before = doc.text
    let tabs = text.unit == "\t", width = shared.look?.settings.tabWidth ?? 4
    Task { [weak self] in
      let edits = await server.format(url, tabSize: tabs ? width : self?.text.unit.count ?? 2, spaces: !tabs)
      guard let self, doc.textRevision == revision else { return }
      guard let edits, let after = LSPTextEdit.apply(edits, to: before) else { return NSSound.beep() }
      self.replaceAll(with: after, name: "Format File")
    }
  }

  /// One undoable edit covering only what differs, so the view stays where it is.
  private func replaceAll(with new: String, name: String) {
    let old = text.string as NSString, next = new as NSString
    guard !old.isEqual(to: new) else { return }
    let shared = min(old.length, next.length)
    var start = 0, tail = 0
    while start < shared, old.character(at: start) == next.character(at: start) { start += 1 }
    if start > 0, UTF16.isLeadSurrogate(old.character(at: start - 1)) { start -= 1 }
    while tail < shared - start, old.character(at: old.length - 1 - tail) == next.character(at: next.length - 1 - tail) { tail += 1 }
    if tail > 0, UTF16.isTrailSurrogate(next.character(at: next.length - tail)) { tail -= 1 }
    // The caret keeps its line and column, which formatting mostly leaves meaningful.
    let caret = index.position(at: text.selectedRange().location)
    text.apply(
      CodeEdit(
        range: NSRange(location: start, length: old.length - start - tail),
        replacement: next.substring(with: NSRange(location: start, length: next.length - start - tail)),
        selection: NSRange(location: LineIndex(new).offset(of: caret), length: 0)), name: name)
  }

  func findAndReplace() {
    takeKeyboard()
    let item = NSMenuItem()
    item.tag = NSTextFinder.Action.showReplaceInterface.rawValue
    text.performTextFinderAction(item)
  }

  /// The error after the caret, then the warnings once there are no errors; wraps around.
  func nextProblem() {
    guard let doc else { return }
    let errors = doc.problems.filter { $0.severity == .error }
    let all = errors.isEmpty ? doc.problems.filter { $0.severity == .warning } : errors
    let at = index.position(at: text.selectedRange().location)
    guard let next = all.first(where: { $0.range.start > at }) ?? all.first else { return }
    reveal(line: next.range.start.line + 1)
    let range = index.range(of: next.range)
    text.setSelectedRange(NSRange(location: range.location, length: 0))
    takeKeyboard()
    hover.show(at: range.location, asking: false)
  }

  private func select(_ problem: EditorProblem) {
    hover.close()
    let last = min(max(problem.range.end.line, problem.range.start.line), index.count - 1)
    select(lines: min(problem.range.start.line, last) + 1...last + 1)
  }

  /// Sent at once, unlike a fix: it only reads.
  func explainWithAgent(_ problem: EditorProblem) {
    select(problem)
    doc?.editorActions?.ask(EditorHandoff.explain(problem: problem.message, isError: problem.severity == .error), self)
  }

  /// Hand a problem to an agent: its lines selected, the question filled in, not sent.
  func fixWithAgent(_ problem: EditorProblem) {
    guard let doc else { return }
    select(problem)
    let ask = "Fix this \(problem.severity == .error ? "error" : "warning"): \(problem.message)"
    // Something typed there before is kept.
    doc.askText = doc.askText.isEmpty ? ask : doc.askText + "\n" + ask
    askAgent()
  }
}

extension MarkdownDocument {
  /// Without making a text view for a document that has none.
  var editorIfCode: CodeEditorHost? { isCode ? editor : nil }
}

// MARK: - Autocomplete

@MainActor
@Observable
final class CompletionController {
  @ObservationIgnored private weak var host: CodeEditorHost?
  private(set) var items: [LSPCompletion] = []
  private(set) var picked = 0
  @ObservationIgnored private var all: [LSPCompletion] = []
  @ObservationIgnored private var incomplete = false
  /// Where the word being completed starts.
  @ObservationIgnored private var start = 0
  /// Where the caret was when the list was last narrowed.
  @ObservationIgnored private var caret = 0
  @ObservationIgnored private var task: Task<Void, Never>?
  @ObservationIgnored private var popup: NSView?
  static let rowHeight: CGFloat = 22
  static let rows = 8

  init(_ host: CodeEditorHost) { self.host = host }

  var shown: Bool { popup != nil }

  private func isWord(_ c: unichar) -> Bool {
    guard let scalar = UnicodeScalar(c) else { return true }  // half of a pair: part of a name
    return CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "$"
  }

  /// The word up to the caret.
  private func word(in host: CodeEditorHost) -> NSRange {
    let ns = host.text.string as NSString, caret = host.text.selectedRange().location
    var at = caret
    while at > 0, isWord(ns.character(at: at - 1)) { at -= 1 }
    return NSRange(location: at, length: caret - at)
  }

  func typed(_ s: String) {
    guard let host, let server = host.server, host.text.selectedRange().length == 0 else { return }
    guard let last = s.utf16.last, (s as NSString).length == 1 else { return dismiss() }
    if isWord(last) {
      // The list already on screen only needs narrowing.
      if shown, !incomplete { return narrow() }
      // A number isn't the start of a name.
      let word = word(in: host)
      let first = (host.text.string as NSString).character(at: word.location)
      if let scalar = UnicodeScalar(first), CharacterSet.decimalDigits.contains(scalar) { return dismiss() }
      ask()
    } else if server.completionTriggers.contains(s), s != "(", s != " " {
      dismiss()
      ask()
    } else {
      dismiss()
    }
  }

  func deleted() { if shown { narrow() } }

  /// Undo, paste and the like change the word without typing it.
  func textChanged() { if shown { narrow() } }

  /// The list belongs to one word. With the caret anywhere else, Return and Tab are the editor's.
  func caretMoved() {
    guard shown, let host else { return }
    let selection = host.text.selectedRange()
    // Typing moves the caret too, but then the text has changed and `textChanged` follows.
    if selection.length > 0 || word(in: host).location != start || (host.isSettled && selection.location != caret) { dismiss() }
  }

  /// `explicit`: ⌃Space, which asks anywhere; typing doesn't offer names inside prose.
  func ask(explicit: Bool = false) {
    guard let host, let server = host.server, let doc = host.doc, let url = doc.url else {
      if explicit { NSSound.beep() }
      return
    }
    task?.cancel()
    let word = word(in: host), caret = NSMaxRange(word), revision = doc.textRevision
    let position = host.index.position(at: caret)
    // What the answer is about: this line up to the caret. More may be typed after it.
    let line = host.index.starts[position.line]
    let asked = (host.text.string as NSString).substring(with: NSRange(location: line, length: caret - line))
    task = Task { [weak self] in
      if !explicit { try? await Task.sleep(for: .milliseconds(90)) }
      guard !Task.isCancelled, let reply = await server.completions(url, at: position) else { return }
      guard let self, !Task.isCancelled, let host = self.host, doc.textRevision >= revision,
        host.text.window?.firstResponder === host.text
      else { return }
      // Typed on meanwhile: still the same word, so the answer still applies.
      let now = self.word(in: host)
      let text = host.text.string as NSString
      guard now.location == word.location, NSMaxRange(now) >= caret, host.text.selectedRange().length == 0,
        text.substring(with: NSRange(location: line, length: caret - line)) == asked
      else { return }
      if !explicit, self.inProse(host, at: caret - 1) { return }
      (self.all, self.incomplete, self.start) = (reply.items, reply.incomplete, word.location)
      self.narrow()
    }
  }

  /// In a comment or a string, where Return must stay Return.
  private func inProse(_ host: CodeEditorHost, at offset: Int) -> Bool {
    let line = host.index.range(ofLines: host.index.line(at: max(0, offset))...host.index.line(at: max(0, offset)))
    // The colors when they are up to date, else just this line.
    let tokens = host.tokens.isEmpty
      ? Syntax.tokenize(host.text.string, language: host.text.language, range: line) : host.tokens
    return tokens.contains { ($0.kind == .comment || $0.kind == .string) && NSLocationInRange(offset, $0.range) }
  }

  private func narrow() {
    guard let host else { return }
    let word = word(in: host)
    guard word.location == start else { return dismiss() }
    let typed = (host.text.string as NSString).substring(with: word)
    let found = LSPCompletion.matching(typed, in: all)
    // Nothing left to complete: Return should just be Return.
    if found.isEmpty || (found.count == 1 && found[0].insert == typed) { return dismiss() }
    items = found
    picked = 0
    caret = NSMaxRange(word)
    show()
  }

  func move(_ delta: Int) {
    picked = min(max(0, picked + delta), items.count - 1)
    // The keyboard stays in the text, so VoiceOver wouldn't read the row by itself.
    guard let host, items.indices.contains(picked) else { return }
    NSAccessibility.post(element: host.text, notification: .announcementRequested, userInfo: [
      .announcement: items[picked].label, .priority: NSAccessibilityPriorityLevel.high.rawValue,
    ])
  }

  func pick(_ i: Int) {
    picked = i
    _ = accept()
  }

  /// Insert the picked item. False when there is no list, and the key does its usual thing.
  func accept() -> Bool {
    guard shown, let host, items.indices.contains(picked) else { return false }
    let item = items[picked], word = word(in: host)
    guard host.text.selectedRange().length == 0, word.location == start else {
      dismiss()
      return false
    }
    var range = word
    // The server's own range can start before the word (a leading "."), and was given for the
    // caret as it was then: what was typed since is replaced too.
    if let own = item.range, own.start.line == host.index.line(at: word.location) - 1 {
      let from = host.index.offset(of: own.start)
      if from <= word.location { range = NSRange(location: from, length: NSMaxRange(word) - from) }
    }
    // Between a call's brackets when it takes something, else after it.
    var caret = range.location + (item.insert as NSString).length
    let open = (item.insert as NSString).range(of: "(")
    if open.location != NSNotFound, item.insert.hasSuffix(")"), !item.insert.hasSuffix("()") {
      caret = range.location + open.location + 1
    }
    dismiss()
    host.text.apply(CodeEdit(range: range, replacement: item.insert, selection: NSRange(location: caret, length: 0)))
    return true
  }

  func dismiss() {
    task?.cancel()
    popup?.removeFromSuperview()
    popup = nil
    if !items.isEmpty { items = [] }
    all = []
  }

  // MARK: Popup

  /// A view over the editor, not a window: nothing here can take the keyboard or bring
  /// Walrus forward.
  private func show() {
    guard let host, let container = host.scroll.superview else { return }
    if popup == nil {
      let view = PopupView(rootView: CompletionList(controller: self))
      container.addSubview(view)
      popup = view
    }
    place()
  }

  func place() {
    guard let popup, let host, let container = host.scroll.superview,
      let line = host.text.lineFragments(NSRange(location: start, length: 0), index: host.index),
      let layout = host.text.layoutManager, let text = host.text.textContainer
    else { return }
    let glyph = layout.glyphIndexForCharacter(at: min(start, max(0, host.index.length - 1)))
    let left = start < host.index.length
      ? layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: text).minX + host.text.textContainerOrigin.x
      : line.minX
    // In the container's own coordinates, whichever way up it is.
    let spot = container.convert(NSRect(x: left, y: line.minY, width: 1, height: line.height), from: host.text)
    let size = NSSize(
      width: min(420, max(200, container.bounds.width - 16)),
      height: CGFloat(min(items.count, Self.rows)) * Self.rowHeight + 8)
    let x = min(max(4, spot.minX - 26), max(4, container.bounds.width - size.width - 8))
    let below = container.isFlipped ? spot.maxY + 2 : spot.minY - size.height - 2
    let above = container.isFlipped ? spot.minY - size.height - 2 : spot.maxY + 2
    let fits = container.isFlipped ? below + size.height <= container.bounds.height : below >= 0
    popup.frame = NSRect(x: x, y: fits ? below : above, width: size.width, height: size.height)
  }
}

/// Clicks in it work at once and leave the keyboard in the editor, whose losing it would
/// close the list before the click arrived.
private final class PopupView: NSHostingView<CompletionList> {
  override var acceptsFirstResponder: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct CompletionList: View {
  let controller: CompletionController

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 0) {
          ForEach(Array(controller.items.enumerated()), id: \.element.id) { i, item in
            Button { controller.pick(i) } label: { row(item, picked: i == controller.picked) }
              .buttonStyle(.plain)
              .focusable(false)
              .id(i)
              .accessibilityLabel(item.label)
              .accessibilityAddTraits(i == controller.picked ? .isSelected : [])
          }
        }
      }
      .scrollIndicators(.never)
      .onChange(of: controller.picked) { _, i in proxy.scrollTo(i) }
      .onChange(of: controller.items) { proxy.scrollTo(0) }
    }
    .padding(4)
    .outlined(SurfaceRole.popover.fill, stroke: Theme.borderStrong, radius: Theme.radiusLarge)
  }

  private func row(_ item: LSPCompletion, picked: Bool) -> some View {
    HStack(spacing: 7) {
      Image(systemName: Self.symbol(item.kind)).font(.system(size: 9.5))
        .foregroundStyle(picked ? Theme.accent : Theme.textMuted).frame(width: 14)
      Text(verbatim: item.label).font(Theme.mono(11.5)).foregroundStyle(Theme.text).lineLimit(1).layoutPriority(1)
      Spacer(minLength: 4)
      Text(verbatim: item.detail).font(Theme.mono(10.5)).foregroundStyle(Theme.textMuted).lineLimit(1)
    }
    .padding(.horizontal, 6)
    .frame(height: CompletionController.rowHeight)
    .background(picked ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
    .contentShape(Rectangle())
  }

  /// The protocol's item kinds.
  private static func symbol(_ kind: Int?) -> String {
    switch kind {
    case 2, 3, 4: "function"
    case 5, 6, 10: "circle.fill"
    case 7, 8, 13, 22, 25: "cube"
    case 9, 17, 19: "folder"
    case 14: "textformat"
    case 20, 21: "number"
    default: "circle"
    }
  }
}

// MARK: - Hover

/// What is under the pointer after it rests there: problems first, then what the server
/// knows about the name.
@MainActor
final class HoverController {
  private weak var host: CodeEditorHost?
  private var popover: NSPopover?
  private var task: Task<Void, Never>?
  private var at: Int?

  init(_ host: CodeEditorHost) { self.host = host }

  func moved(to character: Int?) {
    guard character != at else { return }
    at = character
    task?.cancel()
    // Leaving the word closes it, after a moment to reach the card and its button.
    let delay: Duration = popover == nil ? .milliseconds(450) : .milliseconds(350)
    task = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard let self, !Task.isCancelled else { return }
      if self.popover?.contentViewController?.view.window?.frame.contains(NSEvent.mouseLocation) == true { return }
      // Not `close()`, which forgets the character this is about to answer for.
      self.popover?.close()
      self.popover = nil
      if let character { self.show(at: character, asking: true) }
    }
  }

  func close() {
    task?.cancel()
    at = nil
    popover?.close()
    popover = nil
  }

  func show(at character: Int, asking: Bool) {
    guard let host, let doc = host.doc, let url = doc.url, host.text.window != nil else { return }
    let place = host.index.position(at: character), revision = doc.textRevision
    let problems = doc.problems.filter { $0.range.start <= place && (place < $0.range.end || $0.range.start == place) }
    let server = asking ? host.server : nil
    task?.cancel()
    task = Task { [weak self] in
      let text = await server?.hover(url, at: place)
      guard let self, !Task.isCancelled, doc.textRevision == revision, text != nil || !problems.isEmpty else { return }
      self.present(problems, text, at: character)
    }
  }

  private func present(_ problems: [EditorProblem], _ text: String?, at character: Int) {
    guard let host, let window = host.text.window, window.isKeyWindow || Snapshots.isIsolatedRun,
      let layout = host.text.layoutManager, let container = host.text.textContainer, character < host.index.length
    else { return }
    let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: character, length: 1), actualCharacterRange: nil)
    let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
      .offsetBy(dx: host.text.textContainerOrigin.x, dy: host.text.textContainerOrigin.y)
    guard rect.intersects(host.text.visibleBounds), !Snapshots.isIsolatedRun else { return }
    self.popover?.close()
    let popover = NSPopover()
    popover.behavior = .semitransient
    popover.animates = false
    popover.contentViewController = NSHostingController(rootView: HoverCard(
      problems: problems, text: text, fix: { [weak host] in host?.fixWithAgent($0) },
      explain: { [weak host] in host?.explainWithAgent($0) }))
    popover.show(relativeTo: rect, of: host.text, preferredEdge: .minY)
    self.popover = popover
  }
}

struct HoverCard: View {
  let problems: [EditorProblem]
  let text: String?
  let fix: (EditorProblem) -> Void
  var explain: (EditorProblem) -> Void = { _ in }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(Array(problems.prefix(4).enumerated()), id: \.offset) { _, problem in
        HStack(alignment: .firstTextBaseline, spacing: 7) {
          Image(systemName: problem.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
            .font(.system(size: 10))
            .foregroundStyle(problem.severity == .error ? Theme.red : Theme.amber)
          Text(verbatim: String(problem.message.prefix(600)))
            .font(Theme.ui(12)).foregroundStyle(Theme.text)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 6)
          Button("Explain") { explain(problem) }.controlSize(.small)
          Button("Fix with Agent…") { fix(problem) }.controlSize(.small)
        }
      }
      if !problems.isEmpty, text != nil { Hairline() }
      if let text {
        ScrollView { MarkdownView(text: String(text.prefix(6_000))).frame(maxWidth: .infinity, alignment: .leading) }
          .frame(maxHeight: 220)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(11)
    .frame(width: 440, alignment: .leading)
    .background(Theme.panel)
  }
}
