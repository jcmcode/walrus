import AppKit
import SwiftUI
import WalrusCore

/// Where the caret is. A selection has `selected` lines of text.
struct EditorCaret: Equatable {
  var lines: ClosedRange<Int> = 1...1
  var selected = false
}

/// The code editor: line numbers, syntax colors, change marks and code keys around an
/// `NSTextView`. The view itself belongs to the document (`MarkdownDocument.editor(in:)`).
struct CodeEditorView: NSViewRepresentable {
  let host: CodeEditorHost
  /// Take the keyboard when shown, and again whenever `focusRequests` changes.
  let focus: Bool
  let focusRequests: Int
  /// Still so when the keyboard is handed over, a moment later: another pane may have been
  /// picked in between, and its keyboard must not be taken back.
  let wantsKeyboard: @MainActor () -> Bool
  /// A line that was asked for is scrolled to here, not in another pane showing the file.
  let leads: Bool
  let settings: EditorSettings
  /// "Ask Agent" is open here.
  let asking: Bool
  /// Closes it and gives the code the keyboard again.
  let closeAsk: () -> Void
  @Environment(AppModel.self) private var model

  private func take(in container: Container) {
    DispatchQueue.main.async { [weak container] in
      guard wantsKeyboard() else { return }
      // Not in the window yet: when it is.
      if host.text.window == nil { container?.arrived = { take(in: $0) } } else { host.takeKeyboardWhenShown() }
    }
  }

  /// Holds the editor for one mount.
  final class Container: NSView {
    weak var host: CodeEditorHost?
    var arrived: ((Container) -> Void)?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      // Gone with the editor in it: a mount still on screen gets it back, for nothing updates
      // that one now.
      guard window != nil else { return host?.leave(self) ?? () }
      // The mount this one replaces can take the editor back while this is on its way in, and
      // nothing updates either of them afterwards: the last to arrive has it.
      if let host, host.scroll.superview !== self { host.move(into: self) }
      if let arrived {
        self.arrived = nil
        arrived(self)
      }
    }
  }

  func makeNSView(context: Context) -> Container {
    // A container per mount: SwiftUI removes the view it was given after the next mount may
    // already have taken the editor, which must not pull it out of its new place.
    let container = Container()
    // A question longer than a short editor must not draw over the status bar.
    container.clipsToBounds = true
    container.host = host
    host.mounts.add(container)
    host.move(into: container)
    host.focusRequests = focusRequests
    if focus { take(in: container) }
    return container
  }

  func updateNSView(_ view: Container, context: Context) {
    // Another mount had the editor and is gone: without this the panel would stay blank.
    if host.scroll.superview !== view, view.window != nil, host.scroll.window == nil {
      host.move(into: view)
    }
    // Runs under Observation tracking, so a theme switch, a reload or a new jump lands here.
    host.update(settings, leads: leads)
    host.ask.update(open: asking, model: model, close: closeAsk)
    if host.focusRequests != focusRequests {
      host.focusRequests = focusRequests
      if focus { take(in: view) }
    }
  }
}

/// Keeps the start of the lines in view through a resize. The line numbers lie over the left of
/// the scrolled area, so its left edge is a negative offset, and AppKit goes back to zero when
/// the view is squeezed or moved to another window: the code then starts under the numbers.
final class CodeScrollView: NSScrollView {
  /// Its size changed, or the find bar came or went.
  var onTile: (() -> Void)?
  /// The offset at which a line's first character is just clear of the line numbers.
  var leftEdge: CGFloat {
    contentView.constrainBoundsRect(NSRect(origin: NSPoint(x: -10_000, y: contentView.bounds.minY), size: contentView.bounds.size)).minX
  }
  var isAtLeft: Bool { contentView.bounds.minX <= leftEdge + 0.5 }

  func scrollToLeft() {
    guard contentView.bounds.minX != leftEdge else { return }
    contentView.scroll(to: NSPoint(x: leftEdge, y: contentView.bounds.minY))
    reflectScrolledClipView(contentView)
  }

  override func tile() {
    let left = isAtLeft
    super.tile()
    if left { scrollToLeft() }
    onTile?()
  }

  override func setFrameSize(_ size: NSSize) {
    let left = isAtLeft
    super.setFrameSize(size)
    if left { scrollToLeft() }
  }
}

/// What the editors of one document share: the text itself, its undo history, and everything
/// worked out from the text. Each pane has a view of its own on it (`CodeEditorHost`), so an
/// edit in one is in the others at once, with one history between them.
@MainActor
final class CodeEditorText {
  let storage = NSTextStorage()
  let undo = UndoManager()
  /// The document revision the storage holds.
  var revision = -1
  var index = LineIndex()
  var tokens: [SyntaxToken] = []
  /// The indent the file itself uses.
  var detectedUnit = "  "
  /// HEAD's version of the file, and the blob it came from.
  var base: GitFileBase = .none
  var pendingBaseRead = false
  var highlightTask: Task<Void, Never>?
  var marksTask: Task<Void, Never>?
  /// What the text is styled for. Font and spacing are attributes of the text, so all its views
  /// change together.
  var look: Look?

  struct Look: Equatable {
    var palette: String
    var accent: NSColor
    var text: NSColor
    var font: String?
    var settings: EditorSettings
  }
}

/// A host's own part of the status bar: panes on the same file have a caret each.
@MainActor
@Observable
final class EditorPlaceOnScreen {
  var caret = EditorCaret()
}

/// One pane's view of a document's text and what drives it. Highlighting and change marks are
/// computed off the main thread for one revision of the text and dropped if it has moved on.
@MainActor
final class CodeEditorHost: NSObject, NSTextViewDelegate {
  let scroll = CodeScrollView()
  let text: CodeTextView
  let shared: CodeEditorText
  /// The pane it is for; nil while none has it.
  var pane: UUID?
  /// Where it is or was mounted. A moment can have two: the old on its way out, or a second window.
  let mounts = NSHashTable<NSView>.weakObjects()
  let shown = EditorPlaceOnScreen()
  var focusRequests = 0
  private(set) weak var doc: MarkdownDocument?
  var index: LineIndex { shared.index }
  var tokens: [SyntaxToken] { shared.tokens }
  var server: LanguageServerClient? { doc?.server }
  var onGoToLine: (() -> Void)?
  /// The keyboard came here, by a click or otherwise.
  var onKeyboard: (() -> Void)?
  var definitionTask: Task<Void, Never>?
  private(set) lazy var completion = CompletionController(self)
  private(set) lazy var hover = HoverController(self)
  private(set) lazy var ask = EditorAskController(self)
  /// The worst problem on each line, for the gutter.
  private(set) var problemLines: [Int: LSPDiagnostic.Severity] = [:]
  private var shownProblems: [EditorProblem] = []
  private let ruler: CodeRuler
  private var lastJump: UUID?
  /// Where to start, taken from the pane it was split from, once there is a size to scroll in.
  private var start: Anchor?
  /// Colors past this size would lag behind typing; the text stays plain.
  static let maxHighlighted = 600_000

  /// - Parameter other: another view of the same document, to share its text and start where
  ///   it is.
  init(_ doc: MarkdownDocument, beside other: CodeEditorHost? = nil) {
    self.doc = doc
    shared = other?.shared ?? CodeEditorText()
    // TextKit 1: the gutter, line jumps and colors all work through the layout manager. Each
    // view has one of its own on the shared storage, so colors, selection and scroll are its own.
    let storage = shared.storage, layout = NSLayoutManager()
    let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
    storage.addLayoutManager(layout)
    layout.addTextContainer(container)
    // Lay out what is on screen first: a long file opens at once.
    layout.allowsNonContiguousLayout = true
    text = CodeTextView(frame: .zero, textContainer: container)
    ruler = CodeRuler(scrollView: scroll, orientation: .verticalRuler)
    super.init()
    text.ownedStorage = storage
    text.host = self
    text.delegate = self
    text.language = doc.language
    configure()
    if let other, let look = shared.look {
      dress(look)
      text.unit = other.text.unit
      text.ending = other.text.ending
      text.setSelectedRange(other.text.selectedRange())
      shown.caret = other.shown.caret
      start = other.anchor()
      lastJump = other.lastJump  // a line asked for before the split has been shown
      ruler.fit(lines: index.count)
    }
  }

  /// Every view of this text, this one included.
  private var views: [CodeEditorHost] {
    guard let doc, doc.editors.count > 1 else { return [self] }
    return doc.editors
  }

  private func configure() {
    scroll.hasVerticalScroller = true
    scroll.scrollerStyle = .overlay
    scroll.autohidesScrollers = true
    scroll.drawsBackground = true
    scroll.documentView = text
    scroll.onTile = { [weak self] in self?.ask.placeSoon() }
    text.minSize = .zero
    text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
    text.isVerticallyResizable = true
    text.textContainerInset = NSSize(width: 4, height: 8)
    text.onZoom = { [weak self] in self?.doc?.editorActions?.zoom($0) }
    text.isRichText = false
    text.importsGraphics = false
    text.allowsUndo = true
    text.usesFindBar = true
    text.isIncrementalSearchingEnabled = true
    text.isAutomaticQuoteSubstitutionEnabled = false
    text.isAutomaticDashSubstitutionEnabled = false
    text.isAutomaticTextReplacementEnabled = false
    text.isAutomaticSpellingCorrectionEnabled = false
    text.isContinuousSpellCheckingEnabled = false
    text.isAutomaticLinkDetectionEnabled = false
    text.isAutomaticTextCompletionEnabled = false
    text.smartInsertDeleteEnabled = false
    ruler.host = self
    ruler.clientView = text
    // Since macOS 14 views draw past their bounds unless told not to; an unclipped ruler
    // paints its background over the text.
    ruler.clipsToBounds = true
    scroll.verticalRulerView = ruler
    scroll.hasVerticalRuler = true
    scroll.rulersVisible = true
    scroll.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    text.postsFrameChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(scrolled), name: NSView.frameDidChangeNotification, object: text)
  }

  func close() {
    shared.highlightTask?.cancel()
    shared.marksTask?.cancel()
    completion.dismiss()
    hover.close()
    ask.remove()
    onGoToLine = nil  // it holds the pane, which holds the document
    onKeyboard = nil
    definitionTask?.cancel()
    shared.undo.removeAllActions()
  }

  func move(into container: NSView) {
    completion.dismiss()
    let left = scroll.isAtLeft
    scroll.removeFromSuperview()
    scroll.frame = container.bounds
    scroll.autoresizingMask = [.width, .height]
    container.addSubview(scroll)
    ask.move(into: container)
    if left { scroll.scrollToLeft() }
  }

  func leave(_ container: NSView) {
    guard scroll.superview === container || scroll.window == nil,
      let other = mounts.allObjects.first(where: { $0 !== container && $0.window != nil })
    else { return }
    move(into: other)
  }

  /// The panel got the keyboard: it goes to a question open here, or typing would go into the
  /// file under it.
  func takeKeyboardWhenShown() {
    guard text.window != nil else { return }
    if ask.isOpen { doc?.askRequests += 1 } else { takeKeyboard() }
  }

  func takeKeyboard() {
    guard let window = text.window, window.firstResponder !== text, !TerminalPanelMarker.covers(text) else { return }
    window.makeFirstResponder(text)
  }

  // MARK: Document -> view

  func update(_ settings: EditorSettings, leads: Bool = true) {
    guard let doc else { return }
    let look = CodeEditorText.Look(
      palette: Theme.palette.id, accent: NSColor(Theme.accent), text: NSColor(Theme.text),
      font: Self.fontName(settings), settings: settings)
    if shared.look != look { restyle(look) }
    // Save As gave it another kind of name.
    if text.language != doc.language {
      for view in views { view.text.language = doc.language }
      if shared.revision >= 0 { textChanged(doc.text, highlightNow: true) }
    }
    if shared.revision != doc.textRevision { install(doc.text, revision: doc.textRevision) }
    if start != nil { goToStart(tries: 5) }
    if shownProblems != doc.problems {
      shownProblems = doc.problems
      problemLines = doc.problems.reduce(into: [:]) { lines, p in
        lines[p.range.start.line + 1] = min(lines[p.range.start.line + 1] ?? .hint, p.severity)
      }
      colorVisible()
      ruler.needsDisplay = true
    }
    if text.changes != doc.changes {
      text.changes = doc.changes
      ruler.needsDisplay = true
    }
    if doc.lineJump == nil {
      lastJump = nil
      text.highlightedLine = nil
    } else if let jump = doc.lineJump, jump.id != lastJump {
      lastJump = jump.id
      guard leads else { return }
      // After layout: an editor that was just mounted has no height to scroll in yet.
      show(jump, tries: 5)
    }
  }

  private func show(_ jump: MarkdownLineJump, tries: Int) {
    DispatchQueue.main.asyncAfter(deadline: .now() + (tries == 5 ? 0 : 0.05)) { [weak self] in
      guard let self, self.lastJump == jump.id else { return }
      if self.reveal(line: jump.line) {
        self.text.highlightedLine = jump.line
      } else if tries > 0 {
        self.show(jump, tries: tries - 1)
      }
    }
  }

  /// Put the caret on 1-based `line` and scroll it to the upper part of the view.
  @discardableResult
  func reveal(line: Int) -> Bool {
    let clip = scroll.contentView
    guard clip.bounds.height > 0, let layout = text.layoutManager else { return false }
    start = nil
    let line = min(max(1, line), index.count)
    let range = index.range(ofLines: line...line)
    text.setSelectedRange(NSRange(location: range.location, length: 0))
    // Everything above it: with non-contiguous layout its position is an estimate until then.
    layout.ensureLayout(forCharacterRange: NSRange(location: 0, length: NSMaxRange(range)))
    guard let rect = text.lineFragments(range, index: index) else { return false }
    text.layoutSubtreeIfNeeded()
    let y = max(0, min(rect.minY - clip.bounds.height * 0.35, max(0, text.frame.height - clip.bounds.height)))
    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
    scroll.reflectScrolledClipView(clip)
    return true
  }

  /// The minimal range in `old` and matching slice of `next` that differ, kept off
  /// UTF-16 surrogate pair boundaries.
  static func changedRange(from old: NSString, to next: NSString) -> (range: NSRange, replacement: String) {
    let common = min(old.length, next.length)
    var start = 0
    while start < common, old.character(at: start) == next.character(at: start) { start += 1 }
    // Not between the halves of a character outside the basic plane.
    if start > 0, UTF16.isLeadSurrogate(old.character(at: start - 1)) { start -= 1 }
    var tail = 0
    while tail < common - start, old.character(at: old.length - 1 - tail) == next.character(at: next.length - 1 - tail) {
      tail += 1
    }
    if tail > 0, UTF16.isTrailSurrogate(next.character(at: next.length - tail)) { tail -= 1 }
    let range = NSRange(location: start, length: old.length - start - tail)
    let replacement = next.substring(with: NSRange(location: start, length: next.length - start - tail))
    return (range, replacement)
  }

  /// Replaces only what differs, so when an agent rewrites part of a file the user is
  /// reading, the caret and the scroll position stay where they were.
  private func install(_ new: String, revision: Int) {
    let first = shared.revision < 0
    let views = views
    for view in views {
      view.completion.dismiss()
      view.hover.close()
    }
    shared.revision = revision
    let old = text.string as NSString
    let (range, replacement) = first
      ? (NSRange(location: 0, length: old.length), new)
      : Self.changedRange(from: old, to: new as NSString)
    let places = views.map { (selection: $0.text.selectedRange(), origin: $0.scroll.contentView.bounds.origin) }
    shared.storage.replaceCharacters(
      in: range, with: NSAttributedString(string: replacement, attributes: text.typingAttributes))
    // Undo steps recorded against the old text would now edit the wrong places.
    shared.undo.removeAllActions()
    for view in views { view.text.breakUndoCoalescing() }
    textChanged(new, highlightNow: first)
    // Read again on a rewrite: a formatter may have changed either.
    shared.detectedUnit = CodeEditing.indentUnit(of: new, language: text.language)
    let ending = CodeEditing.lineEnding(of: new)
    for view in views {
      view.text.unit = shared.look?.settings.unit(detected: shared.detectedUnit) ?? shared.detectedUnit
      view.text.ending = ending
    }
    if first {
      for view in views { view.text.setSelectedRange(NSRange(location: 0, length: 0)) }
    } else {
      let delta = (replacement as NSString).length - range.length
      func moved(_ at: Int) -> Int {
        at <= range.location ? at : at >= NSMaxRange(range) ? at + delta : min(at, range.location + max(0, range.length + delta))
      }
      for (view, place) in zip(views, places) {
        let from = moved(place.selection.location), to = moved(NSMaxRange(place.selection))
        view.text.setSelectedRange(NSRange(location: from, length: max(0, to - from)))
        view.scroll.contentView.scroll(to: place.origin)
        view.scroll.reflectScrolledClipView(view.scroll.contentView)
      }
    }
    for view in views { view.caretMoved() }
    refreshMarks()
  }

  private func setWraps(_ on: Bool) {
    guard let container = text.textContainer else { return }
    scroll.hasHorizontalScroller = !on
    text.isHorizontallyResizable = !on
    text.autoresizingMask = on ? [.width] : []
    container.widthTracksTextView = on
    if on {
      text.setFrameSize(NSSize(width: scroll.contentSize.width, height: text.frame.height))
      container.size = NSSize(width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
      scroll.scrollToLeft()
    } else {
      container.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
      text.sizeToFit()
    }
  }

  // MARK: Looks

  /// The editor's own font when one is set, else the app's code font.
  static func fontName(_ settings: EditorSettings) -> String? {
    settings.fontFamily.isEmpty
      ? ThemeState.shared.resolvedMonoFontName
      : ThemeState.resolvePostScriptName(settings.fontFamily) ?? ThemeState.shared.resolvedMonoFontName
  }

  static func font(_ settings: EditorSettings) -> NSFont {
    fontName(settings).flatMap { NSFont(name: $0, size: settings.fontSize) }
      ?? .monospacedSystemFont(ofSize: settings.fontSize, weight: .regular)
  }

  /// A place in the text to come back to: the first character of the top row, and how far
  /// that row is scrolled out.
  private struct Anchor {
    var character: Int
    var offset: CGFloat
  }

  private func anchor() -> Anchor? {
    let clip = scroll.contentView.bounds
    guard clip.height > 0, clip.minY > 1, index.length > 0, let layout = text.layoutManager, let container = text.textContainer
    else { return nil }
    let y = clip.minY - text.textContainerOrigin.y
    let glyph = layout.glyphIndex(for: NSPoint(x: 0, y: y), in: container)
    let row = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
    return Anchor(character: layout.characterIndexForGlyph(at: glyph), offset: y - row.minY)
  }

  /// Once there is a height to scroll in, and unless a line was asked for first.
  private func goToStart(tries: Int) {
    guard let start else { return }
    if scroll.contentView.bounds.height > 0 {
      self.start = nil
      restore(start)
    } else if tries > 0 {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in self?.goToStart(tries: tries - 1) }
    }
  }

  private func restore(_ anchor: Anchor) {
    let clip = scroll.contentView
    guard clip.bounds.height > 0, let layout = text.layoutManager, anchor.character < index.length else { return }
    // Everything above it: with non-contiguous layout its position is an estimate until then.
    layout.ensureLayout(forCharacterRange: NSRange(location: 0, length: anchor.character + 1))
    let row = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: anchor.character), effectiveRange: nil)
    // Never further than a row in: rows may be smaller now.
    let y = row.minY + text.textContainerOrigin.y + min(anchor.offset, row.height)
    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: max(0, y)))
    scroll.reflectScrolledClipView(clip)
  }

  private static func attributes(_ look: CodeEditorText.Look) -> [NSAttributedString.Key: Any] {
    let font = font(look.settings)
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineHeightMultiple = look.settings.lineHeight
    paragraph.tabStops = []
    paragraph.defaultTabInterval = (" " as NSString).size(withAttributes: [.font: font]).width * CGFloat(look.settings.tabWidth)
    return [.font: font, .paragraphStyle: paragraph, .foregroundColor: look.text]
  }

  /// Font and spacing belong to the text, so every view of it changes at once, each staying on
  /// the lines it was showing.
  private func restyle(_ look: CodeEditorText.Look) {
    let views = views
    let anchors = views.map { $0.anchor() }
    shared.look = look
    shared.storage.setAttributes(
      Self.attributes(look), range: NSRange(location: 0, length: shared.storage.length))
    for (view, anchor) in zip(views, anchors) {
      view.dress(look)
      if let anchor { view.restore(anchor) }
      view.text.placeAskButton()
    }
  }

  /// This view's own part of the look.
  private func dress(_ look: CodeEditorText.Look) {
    let attributes = Self.attributes(look), settings = look.settings
    let left = scroll.isAtLeft
    completion.dismiss()
    text.defaultParagraphStyle = attributes[.paragraphStyle] as? NSParagraphStyle
    text.typingAttributes = attributes
    text.marksCaretLine = settings.highlightsLine
    text.unit = settings.unit(detected: shared.detectedUnit)
    text.tabWidth = settings.tabWidth
    scroll.backgroundColor = NSColor(Theme.bg)
    text.backgroundColor = NSColor(Theme.bg)
    text.insertionPointColor = NSColor(Theme.accent)
    text.selectedTextAttributes = [.backgroundColor: NSColor(Theme.accent).withAlphaComponent(0.28)]
    // A little smaller than the code, as it always was beside the default size.
    ruler.font = NSFont.monospacedDigitSystemFont(ofSize: max(8, settings.fontSize - 2), weight: .regular)
    ruler.showsNumbers = settings.lineNumbers
    ruler.lineHeight = settings.lineHeight
    ruler.textFont = Self.font(settings)
    ruler.fit(lines: index.count)
    setWraps(settings.wraps)
    if left { scroll.scrollToLeft() }
    colorVisible()
    text.needsDisplay = true
    ruler.needsDisplay = true
  }

  /// Settings > Editor's part of a save, as one undo step.
  func tidy() {
    guard let doc, let settings = doc.editorActions?.settings(), settings.trimsOnSave || settings.endsWithNewline else { return }
    // Changed without this view on screen: it has to hold that text before it can edit it.
    if shared.revision != doc.textRevision { install(doc.text, revision: doc.textRevision) }
    guard isSettled, !text.hasMarkedText() else { return }
    let edit = CodeEditing.tidied(
      text.string as NSString, selection: text.selectedRange(), trim: settings.trimsOnSave,
      newline: settings.endsWithNewline, ending: text.ending)
    text.apply(edit, name: "Clean Up on Save", scrolls: false)
  }

  // MARK: View -> document

  func undoManager(for view: NSTextView) -> UndoManager? { shared.undo }

  func textDidChange(_ notification: Notification) {
    guard let doc else { return }
    // A native copy: comparing and measuring a bridged one goes character by character.
    var now = text.string
    now.makeContiguousUTF8()
    text.highlightedLine = nil
    doc.text = now
    shared.revision = doc.textRevision
    textChanged(now, highlightNow: false)
    caretMoved()
    completion.textChanged()
    scheduleMarks()
    let others = views.filter { $0 !== self }
    guard !others.isEmpty else { return }
    for other in others {
      other.text.highlightedLine = nil
      other.completion.dismiss()
      other.hover.close()
      // Typing there again is a new step: the old one's place has moved.
      other.text.breakUndoCoalescing()
      other.caretMoved()
    }
    // Undo works in the view the step was typed in. Show it where the user is.
    if shared.undo.isUndoing || shared.undo.isRedoing, !doc.uses(self) {
      DispatchQueue.main.async { [weak self, weak doc] in
        guard let self, let used = doc?.editor, used !== self, self.isSettled else { return }
        used.text.setSelectedRange(self.text.selectedRange())
        used.text.scrollRangeToVisible(self.text.selectedRange())
      }
    }
  }

  func textViewDidChangeSelection(_ notification: Notification) {
    completion.caretMoved()
    caretMoved()
  }

  func caretMoved() {
    let range = text.selectedRange()
    guard isSettled else { return }  // mid-edit: the index follows
    let now = EditorCaret(lines: index.lines(in: range), selected: range.length > 0)
    text.caretLine = range.length > 0 ? nil : now.lines.lowerBound
    if shown.caret != now {
      shown.caret = now
      ruler.needsDisplay = true
    }
    if let doc, doc.uses(self), doc.caret != now { doc.caret = now }
    text.placeAskButton()
    ask.place()
  }

  /// The line index describes the text as it is now. In the middle of an edit (an undo moves
  /// the selection first) it is still the old one, and its offsets may not exist.
  var isSettled: Bool { index.length == shared.storage.length }

  /// The text of whole selected lines: half a line is little use to an agent.
  func selectedLines(_ lines: ClosedRange<Int>) -> String {
    (text.string as NSString).substring(with: index.range(ofLines: lines))
  }

  /// Exactly what is selected.
  var selectedText: String { (text.string as NSString).substring(with: text.selectedRange()) }

  @objc private func scrolled() {
    ask.place()
    completion.place()
    hover.close()
    colorVisible()
    ruler.needsDisplay = true
    text.placeAskButton()
  }

  // MARK: Colors

  private func textChanged(_ now: String, highlightNow: Bool) {
    shared.index = LineIndex(now)
    if let url = doc?.url { server?.change(url, text: now) }
    for view in views { view.ruler.fit(lines: index.count) }
    shared.highlightTask?.cancel()
    shared.tokens = []
    let language = text.language
    guard language != .plain, index.length <= Self.maxHighlighted else {
      for view in views {
        view.text.layoutManager?.removeTemporaryAttribute(
          .foregroundColor, forCharacterRange: NSRange(location: 0, length: index.length))
      }
      return
    }
    let revision = shared.revision
    // The first screen is colored before it is drawn when the file is small enough to be instant.
    if highlightNow, index.length < 60_000 || Snapshots.requested != nil {
      shared.tokens = Syntax.tokenize(now, language: language)
      for view in views { view.colorVisible() }
      return
    }
    shared.highlightTask = Task { [weak self] in
      // Typing fast colors once per pause, not once per key.
      if !highlightNow { try? await Task.sleep(for: .milliseconds(40)) }
      guard !Task.isCancelled else { return }
      let found = await Task.detached(priority: .userInitiated) { Syntax.tokenize(now, language: language) }.value
      guard let self, !Task.isCancelled, self.shared.revision == revision else { return }
      self.shared.tokens = found
      for view in self.views { view.colorVisible() }
    }
  }

  /// Colors are temporary attributes on what is on screen: they never touch the text, its
  /// layout or undo, and a long file costs no more than a short one.
  private func colorVisible() {
    guard let layout = text.layoutManager, let container = text.textContainer else { return }
    let area = text.visibleBounds.insetBy(dx: 0, dy: -200).offsetBy(dx: -text.textContainerOrigin.x, dy: -text.textContainerOrigin.y)
    let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: area, in: container)
    let shown = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    guard shown.length > 0, NSMaxRange(shown) <= index.length else { return }
    guard isSettled else { return }
    drawProblems(in: shown, layout)
    // Just typed: the old colors stay until the new ones are ready, instead of flashing plain.
    guard !tokens.isEmpty else { return }
    layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: shown)
    let palette = SyntaxHighlight.Colors.current
    // Tokens are sorted and never overlap: find the first one that reaches the screen.
    var lo = 0, hi = tokens.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if NSMaxRange(tokens[mid].range) <= shown.location { lo = mid + 1 } else { hi = mid }
    }
    var colors: [SyntaxKind: NSColor] = [:]
    for token in tokens[lo...] {
      guard token.range.location < NSMaxRange(shown) else { break }
      let color = colors[token.kind] ?? NSColor(palette.color(token.kind))
      colors[token.kind] = color
      layout.addTemporaryAttribute(
        .foregroundColor, value: color, forCharacterRange: NSIntersectionRange(token.range, shown))
    }
  }

  private func drawProblems(in shown: NSRange, _ layout: NSLayoutManager) {
    layout.removeTemporaryAttribute(.underlineStyle, forCharacterRange: shown)
    layout.removeTemporaryAttribute(.underlineColor, forCharacterRange: shown)
    // Worst last, so an error's line is the one seen where two overlap.
    for problem in shownProblems.sorted(by: { $0.severity > $1.severity }) where problem.severity <= .information {
      var range = index.range(of: problem.range)
      // An empty range (a missing token) still needs something to see.
      if range.length == 0 { range = NSRange(location: max(0, min(range.location, index.length - 1)), length: min(1, index.length)) }
      let part = NSIntersectionRange(range, shown)
      guard part.length > 0 else { continue }
      let color: Color = problem.severity == .error ? Theme.red : problem.severity == .warning ? Theme.amber : Theme.blue
      layout.addTemporaryAttributes(
        [.underlineStyle: NSUnderlineStyle.thick.rawValue, .underlineColor: NSColor(color)], forCharacterRange: part)
    }
  }

  // MARK: Change marks

  /// Compare with HEAD again. Cheap to call often: HEAD's text is read only when its blob changed.
  func refreshMarks() { scheduleMarks(rereadBase: true, after: .zero) }

  private func scheduleMarks(rereadBase: Bool = false, after delay: Duration = .milliseconds(250)) {
    guard let doc, let url = doc.url else { return }
    // A typing pass must not cancel a pending read of HEAD: it takes the read over.
    let reread = rereadBase || shared.pendingBaseRead
    shared.pendingBaseRead = reread
    shared.marksTask?.cancel()
    let now = doc.text, revision = doc.textRevision, base = shared.base
    shared.marksTask = Task { [weak self] in
      if delay > .zero { try? await Task.sleep(for: delay) }
      guard !Task.isCancelled else { return }
      let (fresh, changes) = await Task.detached(priority: .utility) { () -> (GitFileBase, [LineChange]) in
        var base = base
        if reread {
          var known: String?
          if case .text(_, let blob) = base { known = blob }
          base = GitFileBase.read(url, known: known) ?? base
        }
        switch base {
        case .none: return (base, [])
        case .new: return (base, LineChanges.between("", now))
        case .text(let old, _): return (base, LineChanges.between(old, now))
        }
      }.value
      guard let self, !Task.isCancelled, let doc = self.doc, doc.textRevision == revision, doc.url == url else { return }
      self.shared.pendingBaseRead = false
      self.shared.base = fresh
      doc.changesRevision = revision
      if doc.changes != changes { doc.changes = changes }
    }
  }

  /// The committed lines a change replaced.
  func committed(_ change: LineChange) -> String {
    guard case .text(let old, _) = shared.base else { return "" }
    let lines = LineChanges.split(old)
    guard change.old.upperBound <= lines.count else { return "" }
    return lines[change.old].map { String($0) ?? "" }.joined()
  }

  /// Put the committed lines back, as an edit ⌘Z undoes. Nothing is written until Save.
  func revert(_ change: LineChange) {
    // The marks trail typing slightly; only a change still on screen as it was is reverted.
    guard let doc, doc.changes.contains(change), change.new.upperBound <= index.count, shared.revision == doc.textRevision,
      doc.changesRevision == shared.revision
    else { return NSSound.beep() }
    let start = change.new.lowerBound < index.count ? index.starts[change.new.lowerBound] : index.length
    let end = change.new.upperBound < index.count ? index.starts[change.new.upperBound] : index.length
    var old = committed(change)
    // Putting lines back after a last line that has no ending: start a new line first.
    if start == index.length, start > 0, change.new.isEmpty, !text.string.hasSuffix("\n") { old = text.ending + old }
    text.apply(CodeEdit(
      range: NSRange(location: start, length: end - start), replacement: old,
      selection: NSRange(location: start, length: 0)), name: "Revert Change")
  }

  /// The change after (or before) the caret, wrapping around.
  func step(_ delta: Int) {
    guard let doc, !doc.changes.isEmpty else { return }
    let at = shown.caret.lines.lowerBound
    let lines = doc.changes.map { $0.line(of: index.count) }
    let next = delta > 0 ? lines.first { $0 > at } ?? lines[0] : lines.last { $0 < at } ?? lines[lines.count - 1]
    reveal(line: next)
    takeKeyboard()
  }

  func change(at line: Int) -> LineChange? {
    doc?.changes.first { $0.kind == .deleted ? $0.line(of: index.count) == line : $0.new.contains(line - 1) }
  }

  func askAgent() {
    onKeyboard?()  // a problem's card can be clicked over a pane that isn't in use
    doc?.askRequests += 1
  }
  func quickAsk(_ ask: EditorQuickAsk) { doc?.editorActions?.ask(ask.instruction(selection: text.selectedRange().length > 0), self) }
  func handOff() { doc?.editorActions?.handOff(self) }

  func select(lines: ClosedRange<Int>) { text.setSelectedRange(index.range(ofLines: lines)) }

  /// The committed text of the change on `line`, in a popover on its mark.
  func showChange(at line: Int, from rect: NSRect) {
    guard let doc, doc.changesRevision == doc.textRevision, let change = change(at: line) else { return }
    let popover = NSPopover()
    popover.behavior = .transient
    popover.contentViewController = NSHostingController(rootView: ChangePopover(
      change: change, old: committed(change),
      revert: { [weak self, weak popover] in
        popover?.close()
        self?.revert(change)
      },
      ask: { [weak self, weak popover] in
        popover?.close()
        guard let self else { return }
        if !change.new.isEmpty { self.select(lines: change.new.lowerBound + 1...change.new.upperBound) }
        self.askAgent()
      }))
    popover.show(relativeTo: rect, of: ruler, preferredEdge: .maxX)
  }
}

extension SyntaxHighlight.Colors {
  func color(_ kind: SyntaxKind) -> Color {
    switch kind {
    case .keyword: keyword
    case .string: string
    case .comment: comment
    case .number: number
    case .type: type
    case .function: attr
    case .key: key
    }
  }
}

private struct ChangePopover: View {
  let change: LineChange
  let old: String
  let revert: () -> Void
  let ask: () -> Void

  private var title: String {
    switch change.kind {
    case .added: change.new.count == 1 ? "New line" : "\(change.new.count) new lines"
    case .modified: "Changed since the last commit. It was:"
    case .deleted: change.old.count == 1 ? "Deleted line" : "\(change.old.count) deleted lines"
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title).font(Theme.ui(11.5, .medium)).foregroundStyle(Theme.textDim)
      if !old.isEmpty {
        ScrollView([.vertical, .horizontal]) {
          Text(verbatim: String(old.prefix(20_000)))
            .font(Theme.mono(11)).foregroundStyle(Theme.text)
            .textSelection(.enabled)
            .fixedSize()
            .padding(8)
        }
        .frame(width: 440, height: min(220, CGFloat(change.old.count) * 15 + 20))
        .background(Theme.diffDelBg, in: RoundedRectangle(cornerRadius: Theme.radius))
      }
      HStack(spacing: 8) {
        Button("Ask Agent…", action: ask)
        Button(change.kind == .added ? "Remove" : "Revert", action: revert)
          .help("Puts back the committed lines. ⌘Z undoes it; nothing is written until you save.")
      }
      .controlSize(.small)
    }
    .padding(12)
    .background(Theme.panel)
  }
}
