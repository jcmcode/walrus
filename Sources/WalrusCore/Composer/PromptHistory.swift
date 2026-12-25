import Foundation

/// Stepping through earlier prompts (⌘↑ / ⌘↓), like a shell's history.
///
/// The text being typed is stashed and comes back past the newest prompt, so recalling never costs
/// a draft. The list is frozen while stepping, so a prompt from another thread can't shift the
/// cursor.
package struct PromptHistory: Equatable, Sendable {
  /// 0 = newest; nil when the composer shows the user's own text.
  package private(set) var cursor: Int?
  private var entries: [String] = []
  private var stash = ""

  /// Bounds the work of building the list.
  package static let limit = 200

  package init() {}

  package mutating func reset() { self = PromptHistory() }

  /// The text to show after one step, or nil when nothing changes. `source` (newest first, see
  /// `entries`) is only asked when stepping starts.
  package mutating func step(older: Bool, current: String, source: () -> [String]) -> String? {
    // A recalled prompt the user then edited is their draft now.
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

  /// What to save as the draft while the composer shows `text`. An unedited recalled prompt is not
  /// the user's writing, so the stash stays the draft.
  package func draft(showing text: String) -> String {
    guard let c = cursor, entries.indices.contains(c), entries[c] == text else { return text }
    return stash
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
