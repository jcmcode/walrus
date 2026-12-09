import Foundation

/// Stepping through earlier prompts in the composer (⌘↑ / ⌘↓), like a shell's history.
///
/// What was being typed is stashed when stepping starts and comes back when the user
/// steps past the newest prompt, so recalling a prompt never costs a draft. The list is
/// frozen while stepping, so a prompt arriving from another thread can't shift what the
/// cursor points at.
package struct PromptHistory: Equatable, Sendable {
  /// Index into the frozen list (0 = newest); nil when the composer shows the user's own text.
  package private(set) var cursor: Int?
  private var entries: [String] = []
  private var stash = ""

  /// More than anyone steps through; bounds the work of building the list.
  package static let limit = 200

  package init() {}

  /// Forget the cursor and the stash (a prompt was sent).
  package mutating func reset() { self = PromptHistory() }

  /// The text the composer should show after one step, or nil when nothing changes.
  /// `current` is what the composer holds now. `source` is only asked for the prompts
  /// (newest first, see `entries`) when stepping starts.
  package mutating func step(older: Bool, current: String, source: () -> [String]) -> String? {
    // A recalled prompt the user then edited is their draft now: don't step over it
    // as if it were still the history entry.
    if let c = cursor, !entries.indices.contains(c) || entries[c] != current { reset() }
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

  /// What to save as the thread's draft while the composer shows `text`. A recalled
  /// prompt that hasn't been edited is not the user's writing, so the stash stays the
  /// draft; once they change it (or step back out) the text is theirs.
  package func draft(showing text: String) -> String {
    guard let c = cursor, entries.indices.contains(c), entries[c] == text else { return text }
    return stash
  }

  /// The prompts to step through, newest first: this thread's own (`own`, in transcript
  /// order), then prompts from the project's other threads (`others`, newest first), so a
  /// fresh thread can recall something asked elsewhere. Blank prompts are skipped and a
  /// repeated prompt appears once, at its most recent position.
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
