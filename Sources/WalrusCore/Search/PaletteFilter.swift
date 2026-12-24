import Foundation

/// Which commands, files, notes and GitHub items a query really names. The palette's fuzzy
/// score takes any text with the query's letters somewhere in order, which past two letters is
/// mostly chance, and hundreds of those would stand between the user and the messages found.
package enum PaletteFilter {
  /// Shorter queries are abbreviations ("nt"), and match as loosely as they always have.
  package static let minimum = 3

  /// Each word of the query is in `title` or `details`, or the query is spelled by the title's
  /// words, in order, each giving its start or a short form: "newch" for "New chat in walrus",
  /// "wrk" for "Remove Worktree", "cmdpal" for "CommandPalette.swift".
  package static func names(_ query: String, title: String, details: String = "") -> Bool {
    guard query.count >= minimum else { return true }
    let text = MessageSearch.fold(title + " " + details)
    let words = MessageSearch.fold(query).split(whereSeparator: \.isWhitespace)
    if words.allSatisfy({ text.contains($0) }) { return true }
    return spells(Array(words.joined()), with: starts(of: title))
  }

  /// "CommandPalette.swift" has three words.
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

  /// People shorten a word by dropping vowels and whatever else they like from inside it: trm,
  /// msg, cfg, idx. Three letters or more with no vowel after the first are read that way.
  /// "log" and "set" aren't, so they don't find every "longer" and "secret".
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

  /// The best files for a query typed among everything else. Looks well past `limit`, because
  /// files that merely have the letters can score higher than the ones named.
  package static func files(in paths: [String], query: String, limit: Int) -> [FileIndex.Match] {
    Array(FileIndex.matches(paths, query: query, limit: 400).filter { names(query, title: $0.path) }.prefix(limit))
  }

  private static func spells(_ query: [Character], with words: [[Character]]) -> Bool {
    // How far into the query the words so far can have got, and where one of them was given in
    // full or as a short form. Only there can a short form start: after a mere piece of a word
    // ("re" of "Restart", then "try" from "tray") it is chance again.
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
