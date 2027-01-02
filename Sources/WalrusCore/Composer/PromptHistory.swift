import Foundation

/// Stepping through earlier prompts (⌘↑ / ⌘↓), like a shell's history.
///
/// The text being typed is stashed and comes back past the newest prompt, so recalling never costs
/// a draft, even when the recalled prompt is edited or sent (`aside`). There is one per thread, or
/// project for its new chat (`PromptRecall`), told of every edit. The list is frozen while
/// stepping, so a prompt from another thread can't shift the cursor.
package struct PromptHistory: Equatable, Sendable {
  /// 0 = newest; nil when the composer shows the user's own text.
  package private(set) var cursor: Int?
  private var entries: [String] = []
  private var stash = ""
  /// Recalled prompts the user changed while a draft was stashed: their writing too.
  private var edited: Set<Int> = []

  /// Bounds the work of building the list.
  package static let limit = 200

  package init() {}

  package mutating func reset() { self = PromptHistory() }

  /// The text to show after one step, or nil when nothing changes. `source` (newest first, see
  /// `entries`) is only asked when stepping starts.
  package mutating func step(older: Bool, current: String, source: () -> [String]) -> String? {
    if showsDraft(current) { reset() }
    guard let c = cursor else {
      guard older else { return nil }
      let key = Self.key(current)
      // Recalling the text already in the box would look like a dead key.
      let list = source().filter { Self.key($0) != key }
      guard let first = list.first else { return nil }
      entries = list
      stash = current
      cursor = 0
      return first
    }
    if older {
      guard c + 1 < entries.count else { return nil }
      cursor = c + 1
      return entries[c + 1]
    }
    if c > 0 {
      cursor = c - 1
      return entries[c - 1]
    }
    let draft = stash
    reset()
    return draft
  }

  /// The box went from `shown` to `text`; returns what to save as the draft. A recalled prompt nobody
  /// edited is not the user's writing, and neither is an empty box left of one: the draft set aside
  /// stays the saved one.
  package mutating func edit(from shown: String, to text: String) -> String {
    guard let c = cursor else { return text }
    if ComposerText.matches(text, entries[c]), !edited.contains(c) { return stash }
    // The draft itself is in the box, or was: a second message box can show it meanwhile.
    if ComposerText.matches(text, stash) || showsDraft(shown) || aside == nil {
      reset()
      return text
    }
    if Self.key(text).isEmpty {
      edited.remove(c)
      return stash
    }
    entries[c] = text
    edited.insert(c)
    return text
  }

  /// The draft a recalled prompt replaced, nil when there is none (or it was blank).
  package var aside: String? { cursor == nil || Self.key(stash).isEmpty ? nil : stash }

  /// `shown` is the draft set aside, not the recalled prompt.
  private func showsDraft(_ shown: String) -> Bool {
    guard let c = cursor, !edited.contains(c) else { return false }
    return ComposerText.matches(shown, stash) && !ComposerText.matches(shown, entries[c])
  }

  /// `shown` was sent, which ends the recall: the draft it had replaced is the draft again.
  package func draft(afterSending shown: String) -> String? { showsDraft(shown) ? nil : aside }

  /// The saved draft was rewritten outside the box (text inserted, prompts returned). If that was
  /// the one set aside, it holds everything and the recall is over.
  package mutating func rewritten(to draft: String) {
    guard let c = cursor, edited.contains(c), aside != nil, !Self.key(draft).isEmpty else { return reset() }
    entries[c] = draft
  }

  /// `text` couldn't be sent and is back in the box, with the draft it had replaced still aside.
  package mutating func unsent(_ text: String) {
    guard let c = cursor, aside != nil, !Self.key(text).isEmpty else { return reset() }
    entries[c] = text
    edited.insert(c)
  }

  /// Newest first: this thread's prompts (`own`, in transcript order), then the project's other
  /// threads' (`others`, newest first). Blanks are skipped and a repeat appears once, at its most
  /// recent position.
  package static func entries(own: [String], others: [String], limit: Int = limit) -> [String] {
    var seen: Set<String> = []
    var out: [String] = []
    for text in own.reversed() + others {
      guard out.count < limit else { break }
      let key = key(text)
      guard !key.isEmpty, seen.insert(key).inserted else { continue }
      out.append(text)
    }
    return out
  }

  private static func key(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}
