import Foundation

/// How a diff row's text is shown, in one place so the width the viewer reserves for a row
/// is counted on the same text the row draws (a tab is four columns there, not one).
package enum DiffDisplay {
  package static let tabWidth = 4
  /// Longer lines are cut so one minified line can't make every row enormous.
  package static let maxLineChars = 1500

  /// The row text as drawn: tabs expanded, then cut with an ellipsis past `maxLineChars`.
  package static func text(_ raw: String) -> String {
    var t = raw.prefix(maxLineChars + 1).replacingOccurrences(of: "\t", with: String(repeating: " ", count: tabWidth))
    if t.count > maxLineChars { t = String(t.prefix(maxLineChars)) + "…" }
    return t
  }

  /// Monospace columns the drawn text takes.
  package static func columns(_ raw: String) -> Int { text(raw).count }
}
