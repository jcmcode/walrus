import Foundation

/// One place for a diff row's text, so the width reserved for a row is counted on the text it draws
/// (a tab is four columns there).
package enum DiffDisplay {
  package static let tabWidth = 4
  /// So one minified line can't make every row enormous.
  package static let maxLineChars = 1500

  /// Tabs expanded, then cut with an ellipsis past `maxLineChars`.
  package static func text(_ raw: String) -> String {
    var t = raw.prefix(maxLineChars + 1).replacingOccurrences(of: "\t", with: String(repeating: " ", count: tabWidth))
    if t.count > maxLineChars { t = String(t.prefix(maxLineChars)) + "…" }
    return t
  }

  /// In monospace.
  package static func columns(_ raw: String) -> Int { text(raw).count }
}
