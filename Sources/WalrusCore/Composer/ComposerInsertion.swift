import Foundation

/// Adds text to a composer draft from outside the composer: a file mention, a reused
/// prompt, a diff comment, terminal output, CI failures.
///
/// The separator is decided here and nowhere else. Callers hand over the text alone; a
/// caller that still leads with its own line breaks gets the same result.
package enum ComposerInsertion {
  /// The draft after `text` is added to its end.
  ///
  /// A block (anything with a line break in it) starts a new paragraph, so quoted output
  /// never runs on from a half-written sentence. Anything else is a word in the sentence
  /// being typed and is kept apart by a space.
  package static func merged(draft: String, inserting text: String) -> String {
    guard text.contains(where: \.isNewline) else {
      guard !text.isEmpty else { return draft }
      if draft.isEmpty || draft.last?.isWhitespace == true { return draft + text }
      return draft + " " + text
    }
    // The caller's own separator, if it sent one.
    let block = String(text.drop(while: \.isNewline))
    guard !block.isEmpty else { return draft }
    // Spaces left at the end of the last line (after a mention, say) would only dangle.
    var draft = draft
    while let last = draft.last, last == " " || last == "\t" { draft.removeLast() }
    guard !draft.isEmpty else { return block }
    let breaks = draft.reversed().prefix(while: \.isNewline).count
    return draft + String(repeating: "\n", count: max(0, 2 - breaks)) + block
  }
}
