import Foundation

/// Beyond two letters, incidental fuzzy matches can bury message results.
package enum PaletteFilter {
  /// Shorter queries are abbreviations ("nt"), and match as loosely as they always have.
  package static let minimum = 3

  /// Match each word in title or details, or combine ordered title prefixes and abbreviations.
  package static func names(_ query: String, title: String, details: String = "") -> Bool {
    guard query.count >= minimum else { return true }
    let text = MessageSearch.fold(title + " " + details)
    let words = MessageSearch.fold(query).split(whereSeparator: \.isWhitespace)
    if words.allSatisfy({ text.contains($0) }) { return true }
    return spells(Array(words.joined()), with: starts(of: title))
  }

  private static func starts(of title: String) -> [[Character]] {
    var words: [[Character]] = []
    var previous: Character = " "
    for character in title {
      defer { previous = character }
      guard character.isLetter || character.isNumber else { continue }
      let begins = !(previous.isLetter || previous.isNumber) || (character.isUppercase && previous.isLowercase)
      if begins || words.isEmpty { words.append([]) }
      words[words.count - 1] += MessageSearch.fold(String(character))
    }
    return words
  }

  /// Allow skipped letters only in abbreviations of three or more letters with no vowel after the
  /// first.
  private static func shortForms(of word: [Character], in query: [Character], from start: Int) -> [Int] {
    guard let first = word.first, start < query.count, query[start] == first else { return [] }
    var ends: [Int] = []
    var at = start + 1
    for character in word.dropFirst() where at < query.count && query[at] == character && !"aeiou".contains(character) {
      at += 1
      if at - start >= 3 { ends.append(at) }
    }
    return ends
  }

  /// Search past the limit because fuzzy matches can outrank exact names.
  package static func files(in paths: [String], query: String, limit: Int) -> [FileIndex.Match] {
    Array(FileIndex.matches(paths, query: query, limit: 400).filter { names(query, title: $0.path) }.prefix(limit))
  }

  private static func spells(_ query: [Character], with words: [[Character]]) -> Bool {
    // Allow abbreviations only after complete words or abbreviations to avoid accidental matches.
    var reached: Set<Int> = [0]
    var whole: Set<Int> = [0]
    for word in words {
      for start in whole {
        let ends = shortForms(of: word, in: query, from: start)
        reached.formUnion(ends)
        whole.formUnion(ends)
      }
      for start in reached {
        var at = start
        for (offset, character) in word.enumerated() {
          guard at < query.count, query[at] == character else { break }
          at += 1
          reached.insert(at)
          if offset == word.count - 1 { whole.insert(at) }
        }
      }
      if reached.contains(query.count) { return true }
    }
    return false
  }
}
