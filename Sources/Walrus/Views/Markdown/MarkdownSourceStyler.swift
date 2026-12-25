import AppKit
import SwiftUI

/// Light markdown coloring for the Code view: headings, fenced and inline code, links, list
/// markers, quotes and emphasis. It only changes attributes, never characters, so typing,
/// undo and the caret are unaffected. Restyles the whole text per edit, which is fast for
/// documents of a few thousand lines; very large ones stay plain.
@MainActor
enum MarkdownSourceStyler {
  static let maxLength = 300_000

  private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = [.anchorsMatchLines]) -> NSRegularExpression {
    // Patterns are literals; a typo should fail loudly in development.
    try! NSRegularExpression(pattern: pattern, options: options)
  }

  private static let fence = regex(#"^ {0,3}(```|~~~).*$"#)
  private static let heading = regex(#"^ {0,3}#{1,6}(?:[ \t].*)?$"#)
  private static let quote = regex(#"^ {0,3}>.*$"#)
  private static let listMarker = regex(#"^[ \t]*(?:[-*+]|\d{1,9}[.)])(?=[ \t])"#)
  private static let task = regex(#"^[ \t]*[-*+][ \t]+\[[ xX]\]"#)
  private static let rule = regex(#"^ {0,3}(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$"#)
  private static let inlineCode = regex(#"`[^`\n]+`"#, [])
  private static let link = regex(#"!?\[[^\]\n]*\]\([^)\n]*\)"#, [])
  private static let strong = regex(#"(\*\*|__)(?=\S)[^\n]*?\S\1"#, [])
  private static let emphasis = regex(#"(?<![*\w])([*_])(?=\S)[^*_\n]*?\S\1(?![*\w])"#, [])

  static func apply(to storage: NSTextStorage, font: NSFont) {
    let string = storage.string as NSString
    let full = NSRange(location: 0, length: string.length)
    let text = NSColor(Theme.text)
    storage.beginEditing()
    defer { storage.endEditing() }
    storage.addAttributes([.foregroundColor: text, .font: font], range: full)
    guard string.length <= maxLength else { return }

    let colors = SyntaxHighlight.Colors.current
    let accent = NSColor(Theme.accent)
    let muted = NSColor(Theme.textMuted)
    let code = NSColor(colors.string)
    let link = NSColor(Theme.blue)
    let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
    let italic = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
    let s = storage.string

    // Fenced code first: nothing inside a fence is styled as markdown.
    // A fence closes only on the same marker it opened with (``` or ~~~).
    var fenced: [NSRange] = []
    var open: (range: NSRange, marker: String)?
    for m in fence.matches(in: s, range: full) {
      let marker = string.substring(with: m.range(at: 1))
      if let start = open {
        guard marker == start.marker else { continue }
        fenced.append(NSRange(location: start.range.location, length: NSMaxRange(m.range) - start.range.location))
        open = nil
      } else {
        open = (m.range, marker)
      }
    }
    if let start = open {
      fenced.append(NSRange(location: start.range.location, length: full.length - start.range.location))
    }
    for r in fenced { storage.addAttribute(.foregroundColor, value: code, range: r) }

    func each(_ re: NSRegularExpression, _ body: (NSRange) -> Void) {
      // Both lists are in document order. Each fence is passed at most once per pattern.
      var remaining = fenced[...]
      for match in re.matches(in: s, range: full) {
        while let first = remaining.first, NSMaxRange(first) <= match.range.location { remaining = remaining.dropFirst() }
        if let first = remaining.first, NSIntersectionRange(first, match.range).length > 0 { continue }
        body(match.range)
      }
    }
    each(quote) { storage.addAttribute(.foregroundColor, value: muted, range: $0) }
    each(rule) { storage.addAttribute(.foregroundColor, value: muted, range: $0) }
    each(listMarker) { storage.addAttribute(.foregroundColor, value: accent, range: $0) }
    each(task) { storage.addAttribute(.foregroundColor, value: accent, range: $0) }
    each(strong) { storage.addAttribute(.font, value: bold, range: $0) }
    each(emphasis) { storage.addAttribute(.font, value: italic, range: $0) }
    each(self.link) { storage.addAttribute(.foregroundColor, value: link, range: $0) }
    each(inlineCode) { storage.addAttribute(.foregroundColor, value: code, range: $0) }
    each(heading) { storage.addAttributes([.foregroundColor: accent, .font: bold], range: $0) }
  }
}
