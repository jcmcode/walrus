import AppKit
import SwiftUI
import WalrusCore

/// Adds code keys (`CodeEditing`), the current line, and the "Ask" button beside a selection.
final class CodeTextView: ScratchTextView {
  weak var host: CodeEditorHost?
  /// A text view made on its own container doesn't keep the storage alive.
  var ownedStorage: NSTextStorage?
  var language = Language.plain
  var unit = "  "
  var tabWidth = 4
  var ending = "\n"
  var changes: [LineChange] = []
  var caretLine: Int? {
    didSet { if oldValue != caretLine { needsDisplay = true } }
  }
  var marksCaretLine = true
  private lazy var askButton = AskButton { [weak self] in self?.host?.askAgent() }

  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  /// One edit as one undo step, through the calls AppKit records.
  func apply(_ edit: CodeEdit?, name: String? = nil, scrolls: Bool = true) {
    guard let edit, shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
    breakUndoCoalescing()
    textStorage?.replaceCharacters(
      in: edit.range, with: NSAttributedString(string: edit.replacement, attributes: typingAttributes))
    didChangeText()
    setSelectedRange(edit.selection)
    if scrolls { scrollRangeToVisible(edit.selection) }
    if let name { undoManager?.setActionName(name) }
  }

  private var ns: NSString { string as NSString }

  /// While the input method has marked text, its candidate list owns the editing keys.
  override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
    host?.completion.dismiss()
    host?.hover.close()
    super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
  }

  override func insertNewline(_ sender: Any?) {
    guard !hasMarkedText() else { return super.insertNewline(sender) }
    if host?.completion.accept() == true { return }
    apply(CodeEditing.newline(in: ns, selection: selectedRange(), unit: unit, ending: ending, language: language))
  }

  override func insertTab(_ sender: Any?) {
    guard !hasMarkedText() else { return super.insertTab(sender) }
    if host?.completion.accept() == true { return }
    let range = selectedRange()
    if host?.doc?.isCSV == true {
      insertText("\t", replacementRange: range)
      return
    }
    if range.length > 0, ns.substring(with: range).contains(where: \.isNewline) {
      apply(CodeEditing.indent(in: ns, selection: range, unit: unit))
    } else {
      insertText(unit, replacementRange: range)
    }
  }

  override func insertBacktab(_ sender: Any?) {
    guard !hasMarkedText() else { return super.insertBacktab(sender) }
    apply(CodeEditing.outdent(in: ns, selection: selectedRange(), unit: unit, tabWidth: tabWidth))
  }

  override func insertText(_ string: Any, replacementRange: NSRange) {
    let marked = hasMarkedText()
    if !marked, let typed = string as? String,
      let edit = CodeEditing.closingBracket(typed, in: ns, selection: selectedRange(), unit: unit)
    {
      return apply(edit)
    }
    super.insertText(string, replacementRange: replacementRange)
    if !marked, let typed = string as? String, !hasMarkedText() { host?.completion.typed(typed) }
  }

  override func deleteBackward(_ sender: Any?) {
    super.deleteBackward(sender)
    host?.completion.deleted()
  }

  /// Esc (and F5) ask AppKit's own word list to complete. Esc closes ours, or nothing.
  override func complete(_ sender: Any?) {
    if host?.doc?.readOnly == true { return cancelOperation(sender) }
    host?.completion.dismiss()
  }
  override func cancelOperation(_ sender: Any?) {
    if host?.completion.shown == true { return host?.completion.dismiss() ?? () }
    // Picking other lines for a question leaves the keyboard here with the card open.
    if host?.ask.isOpen == true { return host?.ask.dismiss() ?? () }
    if host?.doc?.readOnly == true { return FileReaderMarker.pressEscape() }
    super.cancelOperation(sender)
  }

  override func becomeFirstResponder() -> Bool {
    guard super.becomeFirstResponder() else { return false }
    host?.onKeyboard?()
    return true
  }

  override func resignFirstResponder() -> Bool {
    host?.completion.dismiss()
    host?.hover.close()
    return super.resignFirstResponder()
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if window != nil, window !== newWindow {
      host?.completion.dismiss()
      host?.hover.close()
    }
    super.viewWillMove(toWindow: newWindow)
  }

  /// ⌘/ and ⌘[ ⌘] come here before the menu bar; ⌥↑ and ⌥↓ arrive as key presses.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard window?.firstResponder === self, event.type == .keyDown, !hasMarkedText()
    else { return super.performKeyEquivalent(with: event) }
    let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
    if flags == [.command, .control], event.charactersIgnoringModifiers == "j" {
      host?.goToDefinition()
      return true
    }
    if flags == [.command, .option], event.charactersIgnoringModifiers == "f" {
      host?.findAndReplace()
      return true
    }
    // "/" is typed with Shift on many keyboards.
    guard flags == .command || (flags == [.command, .shift] && event.charactersIgnoringModifiers == "/")
    else { return super.performKeyEquivalent(with: event) }
    switch event.charactersIgnoringModifiers {
    case "/": apply(CodeEditing.toggleComment(in: ns, selection: selectedRange(), language: language))
    case "]": apply(CodeEditing.indent(in: ns, selection: selectedRange(), unit: unit))
    case "[": apply(CodeEditing.outdent(in: ns, selection: selectedRange(), unit: unit, tabWidth: tabWidth))
    default: return super.performKeyEquivalent(with: event)
    }
    return true
  }

  override func keyDown(with event: NSEvent) {
    host?.hover.close()
    guard !hasMarkedText() else { return super.keyDown(with: event) }
    let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
    if flags.isEmpty, host?.completion.shown == true {
      if event.keyCode == 126 { return host!.completion.move(-1) }
      if event.keyCode == 125 { return host!.completion.move(1) }
    }
    if flags == .control, event.keyCode == 49 { return host?.completion.ask(explicit: true) ?? () }  // ⌃Space
    if flags.isEmpty, event.keyCode == 111 { return host?.goToDefinition() ?? () }  // F12
    if flags == .control, event.charactersIgnoringModifiers == "g" { return host?.onGoToLine?() ?? () }
    if flags == [.shift, .option], event.charactersIgnoringModifiers?.lowercased() == "f" { return host?.format() ?? () }
    if flags == .control, event.charactersIgnoringModifiers == "-" { return host?.goBack() ?? () }
    if flags == .option, event.keyCode == 126 || event.keyCode == 125 {
      return apply(CodeEditing.moveLines(in: ns, selection: selectedRange(), up: event.keyCode == 126))
    }
    super.keyDown(with: event)
  }

  // MARK: Mouse

  private var hoverArea: NSTrackingArea?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let hoverArea { removeTrackingArea(hoverArea) }
    let area = NSTrackingArea(
      rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
    addTrackingArea(area)
    hoverArea = area
  }

  override func mouseMoved(with event: NSEvent) {
    // The card over the text has its own cursors.
    if host?.ask.covers(event) == true { return host?.hover.moved(to: nil) ?? () }
    super.mouseMoved(with: event)
    host?.hover.moved(to: hovered(at: event.locationInWindow))
  }

  /// The pointer can rest over code while typing in a chat. A delayed popover belongs to the
  /// name still under it, and only when another text field isn't being edited.
  func hovered(at location: NSPoint) -> Int? {
    guard let window, let content = window.contentView, window.attachedSheet == nil,
      !hasMarkedText(), !isHiddenOrHasHiddenAncestor, host?.completion.shown != true else { return nil }
    if let text = window.firstResponder as? NSTextView, text !== self, text.isEditable { return nil }
    // A hit test takes a point in the superview's coordinates.
    let point = content.superview?.convert(location, from: nil) ?? location
    return content.hitTest(point) === self ? character(at: location) : nil
  }

  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    host?.hover.moved(to: nil)
  }

  /// Nil past the end of a line or the text.
  private func character(at location: NSPoint) -> Int? {
    guard let layoutManager, let textContainer, !string.isEmpty else { return nil }
    let point = convert(location, from: nil)
    guard visibleBounds.contains(point) else { return nil }
    let inside = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
    let glyph = layoutManager.glyphIndex(for: inside, in: textContainer)
    guard layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer).contains(inside)
    else { return nil }
    return layoutManager.characterIndexForGlyph(at: glyph)
  }

  override func mouseDown(with event: NSEvent) {
    host?.completion.dismiss()
    host?.hover.close()
    host?.ask.codeClicked()
    if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
      let at = character(at: event.locationInWindow)
    {
      window?.makeFirstResponder(self)
      setSelectedRange(NSRange(location: at, length: 0))
      return host?.goToDefinition() ?? ()
    }
    super.mouseDown(with: event)
  }

  /// What can be done with the code comes before AppKit's own items.
  override func menu(for event: NSEvent) -> NSMenu? {
    let menu = super.menu(for: event) ?? NSMenu()
    if host?.doc?.canAsk != true { return menu }
    func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
      let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
      item.target = self
      return item
    }
    let about = selectedRange().length > 0 ? "Ask Agent About Selection…" : "Ask Agent About This File…"
    var mine = [item(about, #selector(askAgent), key: "l")]
    mine += EditorQuickAsk.allCases.map { ask in
      let quick = item(ask.title, #selector(quickAsk))
      quick.representedObject = ask.rawValue
      return quick
    }
    mine += [item("Hand Off as New Task…", #selector(handOff)), .separator()]
    if host?.server != nil {
      mine += [item("Go to Definition", #selector(goToDefinition)), item("Format File", #selector(formatFile)), .separator()]
    }
    for item in mine.reversed() { menu.insertItem(item, at: 0) }
    return menu
  }

  @objc private func goToDefinition() { host?.goToDefinition() }
  @objc private func formatFile() { host?.format() }

  @objc private func askAgent() { host?.askAgent() }
  @objc private func handOff() { host?.handOff() }
  @objc private func quickAsk(_ item: NSMenuItem) {
    if let ask = (item.representedObject as? String).flatMap(EditorQuickAsk.init) { host?.quickAsk(ask) }
  }

  // MARK: Drawing

  /// In this view's coordinates, wrapped rows included.
  func lineFragments(_ range: NSRange, index: LineIndex) -> NSRect? {
    guard let layoutManager, index.length == textStorage?.length else { return nil }
    let origin = textContainerOrigin
    if range.location >= index.length {
      // The empty line after a final newline (or an empty file) has no glyph of its own.
      let extra = layoutManager.extraLineFragmentRect
      return extra.isEmpty ? nil : extra.offsetBy(dx: origin.x, dy: origin.y)
    }
    let glyphs = layoutManager.glyphRange(
      forCharacterRange: NSRange(location: range.location, length: max(1, range.length)), actualCharacterRange: nil)
    guard glyphs.length > 0 else { return nil }
    let top = layoutManager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
    let bottom = layoutManager.lineFragmentRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: nil)
    return top.union(bottom).offsetBy(dx: origin.x, dy: origin.y)
  }

  override func drawBackground(in rect: NSRect) {
    super.drawBackground(in: rect)
    guard marksCaretLine, let host, let caretLine, highlightedLine != caretLine, caretLine <= host.index.count,
      let line = lineFragments(host.index.range(ofLines: caretLine...caretLine), index: host.index)
    else { return }
    let band = NSRect(x: 0, y: line.minY, width: bounds.width, height: line.height)
    guard band.intersects(rect) else { return }
    NSColor(Theme.text).withAlphaComponent(0.045).setFill()
    band.fill()
  }

  func placeAskButton() {
    let range = selectedRange()
    guard let host, host.doc?.canAsk == true, range.length > 0, host.isSettled, !host.ask.isOpen,
      case let last = host.index.lines(in: range).upperBound,
      let line = lineFragments(host.index.range(ofLines: last...last), index: host.index)
    else {
      askButton.removeFromSuperview()
      return
    }
    if askButton.superview !== self { addSubview(askButton) }
    let size = askButton.fittingSize, shown = visibleBounds
    // Below the selection, so it covers neither the selected text nor the line being read.
    var y = line.maxY + 3, end = textEnd(ofLine: last + 1, lastRow: false)
    if y + size.height > shown.maxY {
      y = max(shown.minY, line.minY - size.height - 3)
      end = textEnd(ofLine: max(1, last - 1), lastRow: true)
    }
    // Near the code, where the pointer is, not at the far side of a wide window.
    let x = min(end + 18, shown.maxX - size.width - 14)
    askButton.frame = NSRect(x: max(shown.minX, x), y: y, width: size.width, height: size.height)
  }

  /// Where the text of 1-based `line` stops, on its first or last row when wrapped.
  private func textEnd(ofLine line: Int, lastRow: Bool) -> CGFloat {
    guard let host, let layoutManager, line <= host.index.count,
      case let range = host.index.range(ofLines: line...line), range.location < host.index.length
    else { return textContainerOrigin.x }
    let glyph = layoutManager.glyphIndexForCharacter(at: lastRow ? max(range.location, NSMaxRange(range) - 1) : range.location)
    guard glyph < layoutManager.numberOfGlyphs else { return textContainerOrigin.x }
    return layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).maxX + textContainerOrigin.x
  }
}

private final class AskButton: NSButton {
  private let run: () -> Void

  init(_ run: @escaping () -> Void) {
    self.run = run
    super.init(frame: .zero)
    image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
    title = "Ask Agent  ⌘L"
    imagePosition = .imageLeading
    imageHugsTitle = true
    isBordered = false
    controlSize = .small
    font = .systemFont(ofSize: 11, weight: .medium)
    refusesFirstResponder = true
    toolTip = "Hand these lines to an agent"
    target = self
    action = #selector(pressed)
  }

  required init?(coder: NSCoder) { nil }
  @objc private func pressed() { run() }
  override var intrinsicContentSize: NSSize {
    let size = super.intrinsicContentSize
    return NSSize(width: size.width + 16, height: size.height + 8)
  }

  // Opaque: it can lie over code, which a system bezel lets through.
  override func draw(_ dirtyRect: NSRect) {
    let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Theme.radius, yRadius: Theme.radius)
    NSColor(Theme.bg).withAlphaComponent(1).setFill()
    shape.fill()
    NSColor(Theme.raised).setFill()
    shape.fill()
    NSColor(Theme.borderStrong).setStroke()
    shape.stroke()
    super.draw(dirtyRect)
  }

  // The text view behind would otherwise show its I-beam here.
  override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
}

/// Clicking a number selects its line; clicking a mark shows what the line was.
final class CodeRuler: NSRulerView {
  weak var host: CodeEditorHost?
  var font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
  /// Off leaves a narrow strip for the change marks.
  var showsNumbers = true
  /// The editor's, so a number sits level with its line's text.
  var lineHeight: CGFloat = 1.2
  var textFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
  private static let markWidth: CGFloat = 3
  private var anchor: Int?

  override var isFlipped: Bool { true }

  func fit(lines: Int) {
    let digits = max(3, String(lines).count)
    let width = showsNumbers ? ("8" as NSString).size(withAttributes: [.font: font]).width * CGFloat(digits) + 22 : 12
    if abs(ruleThickness - width) > 0.5 { ruleThickness = width }
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    NSColor(Theme.bg).setFill()
    bounds.fill()
    drawHashMarksAndLabels(in: dirtyRect)
  }

  override func drawHashMarksAndLabels(in rect: NSRect) {
    guard let host, let layout = host.text.layoutManager, let container = host.text.textContainer, host.isSettled else { return }
    let text = host.text, index = host.index
    let shown = text.visibleBounds
    let glyphs = layout.glyphRange(
      forBoundingRectWithoutAdditionalLayout: shown.offsetBy(dx: -text.textContainerOrigin.x, dy: -text.textContainerOrigin.y),
      in: container)
    let chars = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    let first = index.line(at: min(chars.location, index.length)), last = index.line(at: min(NSMaxRange(chars), index.length))
    let caret = text.selectedRange().length > 0 || text.caretLine != nil ? index.lines(in: text.selectedRange()) : 0...0
    let row = layout.defaultLineHeight(for: textFont) * lineHeight
    for line in first...max(first, last) {
      guard let box = text.lineFragments(index.range(ofLines: line...line), index: index) else { continue }
      let y = convert(NSPoint(x: 0, y: box.minY), from: text).y
      let current = caret.contains(line)
      if showsNumbers {
        let label = "\(line)" as NSString
        let worst = host.problemLines[line]
        let ink = worst == .error ? Theme.red : worst == .warning ? Theme.amber : current ? Theme.textDim : Theme.textFaint
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(ink)]
        let size = label.size(withAttributes: attributes)
        // Level with the first row's text when the line wraps.
        label.draw(at: NSPoint(x: bounds.width - size.width - 12, y: y + (row - size.height) / 2 + 1), withAttributes: attributes)
      }
      guard let change = host.change(at: line) else { continue }
      let x = bounds.width - Self.markWidth - 2
      switch change.kind {
      case .added, .modified:
        NSColor(change.kind == .added ? Theme.green : Theme.blue).setFill()
        NSRect(x: x, y: y, width: Self.markWidth, height: box.height).fill()
      case .deleted:
        // Between two lines, where the text was.
        let atEnd = change.new.lowerBound >= line
        let edge = atEnd ? y + box.height : y
        let wedge = NSBezierPath()
        wedge.move(to: NSPoint(x: x - 2, y: edge - 4))
        wedge.line(to: NSPoint(x: x + 4, y: edge))
        wedge.line(to: NSPoint(x: x - 2, y: edge + 4))
        wedge.close()
        NSColor(Theme.red).setFill()
        wedge.fill()
      }
    }
  }

  private func line(at event: NSEvent) -> Int? {
    guard let host, let layout = host.text.layoutManager, let container = host.text.textContainer else { return nil }
    let point = host.text.convert(event.locationInWindow, from: nil)
    let y = point.y - host.text.textContainerOrigin.y
    if y > layout.usedRect(for: container).maxY { return host.index.count }
    let glyph = layout.glyphIndex(for: NSPoint(x: 0, y: y), in: container)
    return host.index.line(at: min(layout.characterIndexForGlyph(at: glyph), host.index.length))
  }

  override func mouseDown(with event: NSEvent) {
    guard let host, let line = line(at: event) else { return }
    host.takeKeyboard()
    let x = convert(event.locationInWindow, from: nil).x
    if x > bounds.width - 9, host.change(at: line) != nil,
      let box = host.text.lineFragments(host.index.range(ofLines: line...line), index: host.index)
    {
      let y = convert(NSPoint(x: 0, y: box.minY), from: host.text).y
      return host.showChange(at: line, from: NSRect(x: bounds.width - 6, y: y, width: 6, height: box.height))
    }
    anchor = line
    host.select(lines: line...line)
  }

  override func mouseDragged(with event: NSEvent) {
    guard let host, let anchor, let line = line(at: event) else { return }
    host.select(lines: min(anchor, line)...max(anchor, line))
  }

  override func mouseUp(with event: NSEvent) { anchor = nil }
}
