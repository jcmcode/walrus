import AppKit
import SwiftUI
import WalrusCore

// MARK: - Segments

/// A message split into what can share one text view and what can't.
///
/// SwiftUI's `.textSelection(.enabled)` makes every `Text` its own selection island: a drag
/// stops at the end of a paragraph, a list item's bullet is never copied with its text, and
/// ⌘A selects one block. So consecutive paragraphs, headings, lists and quotes render in a
/// single read-only `NSTextView` (`SelectableProse`), where a drag runs through all of them.
/// Code blocks, tables and rules keep their own views (horizontal scrolling, Copy button).
enum ProseSegment {
  case prose([MDBlock])
  case block(MDBlock)

  static func split(_ blocks: [MDBlock]) -> [ProseSegment] {
    var out: [ProseSegment] = []
    var run: [MDBlock] = []
    for block in blocks {
      if block.isProse {
        run.append(block)
      } else {
        if !run.isEmpty { out.append(.prose(run)) }
        run = []
        out.append(.block(block))
      }
    }
    if !run.isEmpty { out.append(.prose(run)) }
    return out
  }

  /// Content identity of a run, computed once per `MarkdownView` body rather than on
  /// every sizing pass (it walks every character).
  static func key(_ run: [MDBlock]) -> Int {
    var h = Hasher()
    for block in run { block.combine(into: &h) }
    return h.finalize()
  }

  /// TextKit ignores spacing before the first paragraph; a heading opening a run gets
  /// the top padding it had as a SwiftUI view.
  static func leadingPadding(_ run: [MDBlock]) -> CGFloat {
    guard case .heading(let level, _) = run.first else { return 0 }
    return level <= 2 ? 8 : 3
  }
}

extension MDBlock {
  /// Text that a single `NSTextView` can lay out as well as SwiftUI did.
  var isProse: Bool {
    switch self {
    case .paragraph, .heading, .list: true
    case .quote(let inner): inner.allSatisfy(\.isProse)
    case .code, .table, .rule: false
    }
  }

  func combine(into h: inout Hasher) {
    switch self {
    case .paragraph(let a): h.combine(0); h.combine(a)
    case .heading(let level, let a): h.combine(1); h.combine(level); h.combine(a)
    case .list(let items):
      h.combine(2)
      for item in items {
        h.combine(item.indent); h.combine(item.marker); h.combine(item.text)
      }
    case .quote(let inner):
      h.combine(3)
      for block in inner { block.combine(into: &h) }
      h.combine(-3)
    case .code(let lang, let text, _): h.combine(4); h.combine(lang); h.combine(text)
    case .table: h.combine(5)
    case .rule: h.combine(6)
    }
  }
}

// MARK: - Attributed string

extension NSAttributedString.Key {
  /// What a copy writes instead of the characters it covers: a list marker and its tabs
  /// copy as markdown ("  - ", "1. ") so a pasted list keeps its shape.
  fileprivate static let walrusCopy = NSAttributedString.Key("walrusCopy")
  /// Quote nesting depth; `ProseTextView` draws one bar per level beside these ranges.
  fileprivate static let walrusQuote = NSAttributedString.Key("walrusQuote")
}

/// Builds the attributed string for a run of prose blocks with the same metrics the SwiftUI
/// renderer used (block spacing 10, list rows 5, 16 pt per list level, 13 pt per quote level).
@MainActor
private struct ProseBuilder {
  let base: CGFloat
  let fileMap: [String: String]

  static let blockGap: CGFloat = 10
  static let quoteStep: CGFloat = 13  // 3 pt bar + 10 pt gap
  /// Inside a paragraph a newline is a line break, not a new paragraph (which would get
  /// paragraph spacing). Copy turns it back into "\n".
  static let lineBreak = "\u{2028}"

  private struct Paragraph {
    var text: NSMutableAttributedString
    var style: NSMutableParagraphStyle
    var spacingAfter: CGFloat
    /// Last paragraph of a block (not a list item followed by another): copies with a
    /// blank line after it, so pasted markdown keeps its paragraphs and lists apart.
    var endsBlock = true
  }

  func build(_ blocks: [MDBlock]) -> NSAttributedString {
    var paragraphs: [Paragraph] = []
    append(blocks, depth: 0, into: &paragraphs)
    let out = NSMutableAttributedString()
    for (i, p) in paragraphs.enumerated() {
      let last = i == paragraphs.count - 1
      // TextKit also adds line spacing under a paragraph's last line, which SwiftUI's
      // `lineSpacing` doesn't, so it comes out of the gap. Nothing goes under the last one.
      p.style.paragraphSpacing = last ? 0 : max(0, p.spacingAfter - p.style.lineSpacing)
      if !last {
        p.text.append(NSAttributedString(string: "\n", attributes: p.endsBlock ? [.walrusCopy: "\n\n"] : [:]))
      }
      p.text.addAttribute(.paragraphStyle, value: p.style, range: NSRange(location: 0, length: p.text.length))
      out.append(p.text)
    }
    return out
  }

  private var textColor: NSColor { NSColor(Theme.text) }
  private var bodyFont: NSFont { .systemFont(ofSize: base) }

  private func append(_ blocks: [MDBlock], depth: Int, into out: inout [Paragraph]) {
    let indent = CGFloat(depth) * Self.quoteStep
    let color = depth > 0 ? NSColor(Theme.textDim) : textColor
    for block in blocks {
      let start = out.count
      switch block {
      case .paragraph(let a):
        let style = paragraphStyle(indent: indent, lineSpacing: 3.5)
        out.append(Paragraph(text: inline(a, font: bodyFont, color: color), style: style, spacingAfter: Self.blockGap))
      case .heading(let level, let a):
        let style = paragraphStyle(indent: indent, lineSpacing: 0)
        style.paragraphSpacingBefore = level <= 2 ? 8 : 3
        let font = NSFont.systemFont(ofSize: headingSize(level), weight: .semibold)
        out.append(Paragraph(text: inline(a, font: font, color: color), style: style, spacingAfter: Self.blockGap))
      case .list(let items):
        for (i, item) in items.enumerated() {
          out.append(listItem(item, indent: indent, color: color, last: i == items.count - 1))
        }
      case .quote(let inner):
        var nested: [Paragraph] = []
        append(inner, depth: depth + 1, into: &nested)
        for (i, var p) in nested.enumerated() {
          // Paragraphs of a nested quote already carry their deeper level.
          if p.text.length > 0, p.text.attribute(.walrusQuote, at: 0, effectiveRange: nil) == nil {
            p.text.addAttribute(.walrusQuote, value: depth + 1, range: NSRange(location: 0, length: p.text.length))
          }
          if i == nested.count - 1 { p.spacingAfter = Self.blockGap }
          out.append(p)
        }
      case .code, .table, .rule:
        break  // never in a prose segment
      }
      // Blocks in a quote were 8 apart rather than 10.
      if depth > 0, out.count > start { out[out.count - 1].spacingAfter = 8 }
    }
  }

  private func listItem(_ item: MDListItem, indent: CGFloat, color: NSColor, last: Bool) -> Paragraph {
    let left = indent + CGFloat(item.indent) * 16
    let style = paragraphStyle(indent: left + 23, lineSpacing: 2.5)
    style.firstLineHeadIndent = left
    // Marker right-aligned in a 16 pt column, text 7 pt after it, wrapped lines aligned to the text.
    style.tabStops = [
      NSTextTab(textAlignment: .right, location: left + 16),
      NSTextTab(textAlignment: .left, location: left + 23),
    ]
    let markerColor = item.marker == "☑" ? NSColor(Theme.green) : NSColor(Theme.textMuted)
    let text = NSMutableAttributedString(
      string: "\t\(item.marker)\t",
      attributes: [.font: bodyFont, .foregroundColor: markerColor, .walrusCopy: copyMarker(item)])
    text.append(inline(item.text, font: bodyFont, color: color))
    return Paragraph(text: text, style: style, spacingAfter: last ? Self.blockGap : 5, endsBlock: last)
  }

  private func copyMarker(_ item: MDListItem) -> String {
    let pad = String(repeating: "  ", count: item.indent)
    switch item.marker {
    case "•": return pad + "- "
    case "☐": return pad + "- [ ] "
    case "☑": return pad + "- [x] "
    default: return pad + item.marker + " "
    }
  }

  private func paragraphStyle(indent: CGFloat, lineSpacing: CGFloat) -> NSMutableParagraphStyle {
    let style = NSMutableParagraphStyle()
    style.lineSpacing = lineSpacing
    style.firstLineHeadIndent = indent
    style.headIndent = indent
    style.lineBreakMode = .byWordWrapping
    return style
  }

  private func headingSize(_ level: Int) -> CGFloat {
    switch level {
    case 1: (base * 1.38).rounded()
    case 2: (base * 1.18).rounded()
    case 3: base * 1.06
    default: base
    }
  }

  /// Inline markdown (bold, italic, code, links, strikethrough) as AppKit attributes.
  private func inline(_ source: AttributedString, font: NSFont, color: NSColor) -> NSMutableAttributedString {
    let a = FileLinkRewriter.apply(source, map: fileMap)
    let out = NSMutableAttributedString()
    let codeColor = NSColor(SyntaxHighlight.Colors.current.inlineCode)
    let codeBackground = NSColor(Theme.raised)
    let linkColor = NSColor(Theme.blue)
    for run in a.runs {
      let text = String(a[run.range].characters).replacingOccurrences(of: "\n", with: Self.lineBreak)
      let intent = run.inlinePresentationIntent ?? []
      var runFont = font
      var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: color]
      if intent.contains(.code) {
        runFont = Self.mono(size: font.pointSize * 0.92)
        attrs[.foregroundColor] = codeColor
        attrs[.backgroundColor] = codeBackground
      }
      var traits: NSFontDescriptor.SymbolicTraits = []
      if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
      if intent.contains(.emphasized) { traits.insert(.italic) }
      if !traits.isEmpty {
        let descriptor = runFont.fontDescriptor.withSymbolicTraits(runFont.fontDescriptor.symbolicTraits.union(traits))
        runFont = NSFont(descriptor: descriptor, size: runFont.pointSize) ?? runFont
      }
      if intent.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
      if let link = run.link {
        attrs[.link] = link
        attrs[.foregroundColor] = linkColor
        if link.scheme == FileLinkRewriter.scheme { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
      }
      attrs[.font] = runFont
      out.append(NSAttributedString(string: text, attributes: attrs))
    }
    return out
  }

  static func mono(size: CGFloat) -> NSFont {
    if let name = ThemeState.shared.resolvedMonoFontName, let font = NSFont(name: name, size: size) {
      return font
    }
    return .monospacedSystemFont(ofSize: size, weight: .regular)
  }
}

// MARK: - View

/// Work counters for the debug checks in ChatSnapshots: a settled transcript must do none.
@MainActor
enum ProseStats {
  static var builds = 0
  static var measures = 0
  static var focusReturns = 0
}

/// A run of markdown prose in one read-only, selectable `NSTextView`.
///
/// Layout is deterministic for a width, so it can't feed the lazy-stack height loops
/// described in AGENTS.md: the height comes from `sizeThatFits` (measured once per width
/// and cached) and the view never resizes itself. The text is only rebuilt when the
/// blocks, theme, font size or resolved file links change, and the selection is carried
/// across rebuilds so a streaming message doesn't drop what the reader is selecting.
struct SelectableProse: NSViewRepresentable {
  let blocks: [MDBlock]
  /// `ProseSegment.key(blocks)`.
  let contentKey: Int
  /// The whole message's markdown, for the context menu's "Copy Entire Message".
  var messageText: String?

  @Environment(\.chatFontSize) private var base
  @Environment(\.fileLinkMap) private var fileMap

  /// Identifies the built string; equal keys mean identical attributed text.
  private var key: Int {
    var h = Hasher()
    h.combine(contentKey)
    h.combine(base)
    h.combine(fileMap)
    h.combine(Theme.palette.colorCacheKey)
    h.combine(ThemeState.shared.resolvedMonoFontName)
    return h.finalize()
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> ProseTextView {
    let view = ProseTextView.make()
    view.setAccessibilityIdentifier("chat.prose")
    return view
  }

  func updateNSView(_ view: ProseTextView, context: Context) {
    let coordinator = context.coordinator
    coordinator.sync(self)
    view.messageText = messageText
    view.openURL = context.environment.openURL
    view.show(coordinator.content, version: coordinator.version)
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: ProseTextView, context: Context) -> CGSize? {
    let coordinator = context.coordinator
    coordinator.sync(self)
    if let width = proposal.width, width.isFinite {
      // Never narrower than the width it was measured at, so text can't wrap past its frame.
      let width = max(width, Coordinator.minWidth)
      return CGSize(width: width, height: coordinator.height(forWidth: width))
    }
    return coordinator.naturalSize()
  }

  @MainActor
  final class Coordinator {
    private(set) var content = NSAttributedString()
    /// Bumped on every rebuild so the view knows to swap its text.
    private(set) var version = 0
    private var key: Int?
    private var heights: [CGFloat: CGFloat] = [:]
    private let storage = NSTextStorage()
    private let layout = NSLayoutManager()
    private let container = NSTextContainer()

    init() {
      container.lineFragmentPadding = 0
      layout.addTextContainer(container)
      storage.addLayoutManager(layout)
    }

    func sync(_ prose: SelectableProse) {
      let key = prose.key
      guard key != self.key else { return }
      self.key = key
      let previous = content
      content = ProseBuilder(base: prose.base, fileMap: prose.fileMap).build(prose.blocks)
      version += 1
      ProseStats.builds += 1
      ProseTextView.update(storage, from: previous, to: content)
      heights.removeAll()
      natural = nil
    }

    /// A zero or tiny probe would lay out one glyph per line.
    static let minWidth: CGFloat = 40

    /// Same TextKit 1 setup as `ProseTextView` (no padding, no insets), so the measured
    /// height is the height the view lays out at that width.
    func height(forWidth width: CGFloat) -> CGFloat {
      let width = max(width, Self.minWidth)
      if let cached = heights[width] { return cached }
      if heights.count > 24 { heights.removeAll() }  // live resize walks through many widths
      let height = measure(width: width).height
      heights[width] = height
      return height
    }

    private var natural: CGSize?

    func naturalSize() -> CGSize {
      if let natural { return natural }
      let size = measure(width: 100_000)
      natural = size
      return size
    }

    private func measure(width: CGFloat) -> CGSize {
      guard storage.length > 0 else { return .zero }
      ProseStats.measures += 1
      container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
      layout.ensureLayout(for: container)
      let used = layout.usedRect(for: container)
      return CGSize(width: ceil(used.width), height: ceil(used.height))
    }
  }
}

/// The text view behind `SelectableProse`: read-only, transparent, no scroll view of its own
/// (wheel events go on to the transcript), plain-text copy, and a short context menu.
final class ProseTextView: NSTextView {
  var messageText: String?
  var openURL: OpenURLAction?
  private var version = -1
  private var pending: (NSAttributedString, Int)?
  /// The string last applied, which `update` diffs against.
  private var shown: NSAttributedString?
  /// Inside `super.mouseDown`'s tracking loop (a click or drag selecting here).
  private var tracking = false

  static func make() -> ProseTextView {
    let storage = NSTextStorage()
    let layout = NSLayoutManager()
    layout.allowsNonContiguousLayout = false
    let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    container.widthTracksTextView = true
    layout.addTextContainer(container)
    storage.addLayoutManager(layout)
    let view = ProseTextView(frame: .zero, textContainer: container)
    view.isEditable = false
    view.isSelectable = true
    view.isRichText = true
    view.importsGraphics = false
    view.allowsUndo = false
    view.drawsBackground = false
    view.textContainerInset = .zero
    view.isVerticallyResizable = false
    view.isHorizontallyResizable = false
    view.usesFontPanel = false
    view.usesFindBar = false
    view.isAutomaticLinkDetectionEnabled = false
    view.displaysLinkToolTips = false
    view.linkTextAttributes = [.cursor: NSCursor.pointingHand]
    view.clipsToBounds = true
    return view
  }

  /// Replace only from the paragraph where `new` starts to differ. A streamed token then
  /// re-lays out the last paragraph instead of the whole run; TextKit keeps the lines above.
  ///
  /// `previous` is the string last built for this storage. The comparison is against it, not
  /// the storage, because layout swaps fallback fonts (emoji, CJK) into the storage.
  static func update(_ storage: NSTextStorage, from previous: NSAttributedString?, to new: NSAttributedString) {
    let old = storage.string as NSString
    let prefix = (old.commonPrefix(with: new.string, options: .literal) as NSString).length
    let start = old.length == 0 ? 0 : old.paragraphRange(for: NSRange(location: min(prefix, old.length), length: 0)).location
    let head = NSRange(location: 0, length: start)
    storage.beginEditing()
    if let previous, previous.length == old.length, previous.string == storage.string,
      start > 0, start <= new.length,
      previous.attributedSubstring(from: head).isEqual(to: new.attributedSubstring(from: head))
    {
      storage.replaceCharacters(
        in: NSRange(location: start, length: old.length - start),
        with: new.attributedSubstring(from: NSRange(location: start, length: new.length - start)))
    } else {
      storage.setAttributedString(new)
    }
    storage.endEditing()
  }

  /// Swap in rebuilt text, keeping the reader's selection where it still fits.
  func show(_ content: NSAttributedString, version: Int) {
    guard version != self.version, let storage = textStorage else { return }
    // Not under a drag that is selecting here: the tracking loop holds its anchor index.
    if tracking {
      pending = (content, version)
      return
    }
    pending = nil
    self.version = version
    let selection = selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
    // A copy: `storage.string` is the storage's live string and would read as the new text.
    let old = selection.isEmpty ? "" : NSString(string: storage.string)
    Self.update(storage, from: shown, to: content)
    shown = content
    let new = storage.string as NSString
    // Kept only where the text up to its end is unchanged: a stream that appends keeps it,
    // but closing `**bold**` or a line becoming a list item shifts what an offset points at.
    let kept = selection.compactMap { r -> NSValue? in
      let upTo = NSRange(location: 0, length: NSMaxRange(r))
      guard NSMaxRange(r) <= new.length, new.substring(with: upTo) == old.substring(with: upTo) else { return nil }
      return NSValue(range: r)
    }
    if !kept.isEmpty { selectedRanges = kept }
  }

  override var intrinsicContentSize: NSSize {
    NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
  }

  /// Only the keyboard should scroll the transcript to a selection; restoring a selection
  /// after a rebuild, or a click, must never move what the reader is looking at.
  override func scrollRangeToVisible(_ range: NSRange) {
    guard NSApp.currentEvent?.type == .keyDown else { return }
    super.scrollRangeToVisible(range)
  }

  // MARK: Focus

  /// Where keyboard focus was before a click here (normally the composer). A message is
  /// for reading: a click that selects nothing gives focus straight back, and typing or
  /// Escape after selecting returns it, so text still goes into the composer.
  private weak var returnFocus: NSResponder?

  /// AppKit asks this while the old responder still has focus, then makes this view first
  /// responder before `mouseDown` runs, so this is where the click's previous focus is seen.
  /// Remembering it on any other query is harmless: it is only where focus goes back to.
  override var acceptsFirstResponder: Bool {
    if let previous = window?.firstResponder, previous !== self {
      if let other = previous as? ProseTextView {
        // One selection at a time, so what's highlighted is what ⌘C copies.
        other.setSelectedRange(NSRange(location: 0, length: 0))
        returnFocus = other.returnFocus
      } else {
        returnFocus = previous
      }
    }
    return super.acceptsFirstResponder
  }

  override func mouseDown(with event: NSEvent) {
    tracking = true
    super.mouseDown(with: event)
    tracking = false
    if let pending { show(pending.0, version: pending.1) }
    if selectedRange().length == 0 { restoreFocus() }
  }

  @discardableResult
  private func restoreFocus() -> NSResponder? {
    guard let window, window.firstResponder === self, let target = returnFocus,
      (target as? NSView)?.window === window
    else { return nil }
    guard window.makeFirstResponder(target) else { return nil }
    ProseStats.focusReturns += 1
    return target
  }

  override func keyDown(with event: NSEvent) {
    let modifiers = event.modifierFlags.intersection([.command, .control, .option])
    if modifiers.isEmpty, let scalar = event.characters?.unicodeScalars.first,
      scalar.value >= 0x20, scalar.value != 0x7F, !(0xF700...0xF8FF).contains(scalar.value),
      let target = restoreFocus()
    {
      target.keyDown(with: event)
      return
    }
    super.keyDown(with: event)
  }

  /// Escape clears the selection and hands focus back.
  override func cancelOperation(_ sender: Any?) {
    if selectedRange().length > 0 {
      setSelectedRange(NSRange(location: selectedRange().location, length: 0))
    }
    if restoreFocus() == nil {
      nextResponder?.tryToPerform(#selector(cancelOperation(_:)), with: sender)
    }
  }

  override func clicked(onLink link: Any, at charIndex: Int) {
    let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
    guard let url else { return }
    if let openURL { openURL(url) } else { NSWorkspace.shared.open(url) }
  }

  // MARK: Copy

  /// Plain text only: rich text would paste this theme's colors (light text) into documents.
  override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

  override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
    guard type == .string else { return false }
    let text = selectedPlainText
    guard !text.isEmpty else { return false }
    return pboard.setString(text, forType: .string)
  }

  var selectedPlainText: String {
    selectedRanges.map(\.rangeValue).filter { $0.length > 0 }.map(plainText).joined(separator: "\n")
  }

  func plainText(_ range: NSRange) -> String {
    guard let storage = textStorage, range.length > 0 else { return "" }
    let ns = storage.string as NSString
    var out = ""
    storage.enumerateAttribute(.walrusCopy, in: range) { value, r, _ in
      if let marker = value as? String {
        out += marker
      } else {
        out += ns.substring(with: r)
      }
    }
    return out.replacingOccurrences(of: ProseBuilder.lineBreak, with: "\n")
  }

  /// AppKit's own menu (Copy, Look Up, Translate, Share, Services) plus Copy Entire Message.
  override func menu(for event: NSEvent) -> NSMenu? {
    let menu = super.menu(for: event) ?? NSMenu()
    if messageText?.isEmpty == false {
      let all = NSMenuItem(title: "Copy Entire Message", action: #selector(copyMessage(_:)), keyEquivalent: "")
      all.target = self
      let after = menu.items.firstIndex { $0.action == #selector(copy(_:)) }.map { $0 + 1 } ?? 0
      menu.insertItem(all, at: after)
    }
    return menu
  }

  @objc private func copyMessage(_ sender: Any?) {
    guard let messageText else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(messageText, forType: .string)
  }

  override func validateMenuItem(_ item: NSMenuItem) -> Bool {
    if item.action == #selector(copy(_:)) { return selectedRanges.contains { $0.rangeValue.length > 0 } }
    return super.validateMenuItem(item)
  }

  // MARK: Quote bars

  override func drawBackground(in rect: NSRect) {
    super.drawBackground(in: rect)
    guard let storage = textStorage, let layout = layoutManager, storage.length > 0 else { return }
    // Vertical extents per bar level, merged so a quote's paragraphs share one bar (and a
    // translucent color isn't drawn twice where neighbours meet).
    var spans: [Int: [ClosedRange<CGFloat>]] = [:]
    storage.enumerateAttribute(.walrusQuote, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
      guard let depth = value as? Int, depth > 0 else { return }
      let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
      var top = CGFloat.greatestFiniteMagnitude
      var bottom = -CGFloat.greatestFiniteMagnitude
      layout.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, _ in
        top = min(top, used.minY)
        bottom = max(bottom, used.maxY)
      }
      guard top < bottom else { return }
      for level in 0..<depth { spans[level, default: []].append((top - 2)...(bottom + 2)) }
    }
    guard !spans.isEmpty else { return }
    NSColor(Theme.borderStrong).setFill()
    let origin = textContainerOrigin
    for (level, ranges) in spans {
      var merged: [ClosedRange<CGFloat>] = []
      for r in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
        // Paragraphs of one quote are a paragraph gap apart; bridge that, not a whole block.
        if let last = merged.last, r.lowerBound <= last.upperBound + 6 {
          merged[merged.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
        } else {
          merged.append(r)
        }
      }
      for r in merged {
        let bar = NSRect(
          x: origin.x + CGFloat(level) * ProseBuilder.quoteStep, y: origin.y + r.lowerBound,
          width: 3, height: r.upperBound - r.lowerBound)
        if bar.intersects(rect) { NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill() }
      }
    }
  }
}
