import Foundation

package enum ComposerText {
  /// AppKit's selections count UTF-16 units. Two canonically equal strings can have different
  /// offsets, and changing only the spelling of a pasted file name is still a draft edit.
  package static func matches(_ lhs: String?, _ rhs: String?) -> Bool {
    guard var lhs, var rhs else { return lhs == nil && rhs == nil }
    // This runs several times per keystroke. A byte-at-a-time comparison stalls on pasted logs.
    return lhs.withUTF8 { left in
      rhs.withUTF8 { right in
        guard left.count == right.count else { return false }
        guard let a = left.baseAddress, let b = right.baseAddress else { return left.isEmpty }
        return a == b || memcmp(a, b, left.count) == 0
      }
    }
  }
}

/// Adds text to a draft from outside the composer (a file mention, a diff comment, terminal
/// output). The separator is decided only here: callers' own leading line breaks make no
/// difference.
package enum ComposerInsertion {
  /// A block (anything with a line break) starts a new paragraph, so quoted output never runs on
  /// from a half-written sentence. Anything else is kept apart by a space.
  package static func merged(draft: String, inserting text: String) -> String {
    guard text.contains(where: \.isNewline) else {
      guard !text.isEmpty else { return draft }
      if draft.isEmpty || draft.last?.isWhitespace == true { return draft + text }
      return draft + " " + text
    }
    let block = String(text.drop(while: \.isNewline))
    guard !block.isEmpty else { return draft }
    // Spaces left after a mention, say, would only dangle.
    var draft = draft
    while let last = draft.last, last == " " || last == "\t" { draft.removeLast() }
    guard !draft.isEmpty else { return block }
    let breaks = draft.reversed().prefix(while: \.isNewline).count
    return draft + String(repeating: "\n", count: max(0, 2 - breaks)) + block
  }
}
