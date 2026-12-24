import Foundation

/// Which commands, files, notes and GitHub items a query really names. The palette's fuzzy
/// score takes any text with the query's letters somewhere in order, which past two letters is
/// mostly chance, and hundreds of those would stand between the user and the messages found.
package enum PaletteFilter {
  /// Shorter queries are abbreviations ("nt"), and match as loosely as they always have.
  package static let minimum = 3

  /// Each word of the query is in `title` or `details`, or the query is spelled by the starts
  /// of the title's words, in order: "newch" for "New chat in walrus".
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

  private static func spells(_ query: [Character], with words: [[Character]]) -> Bool {
    // How far into the query the words so far can have got.
    var reached: Set<Int> = [0]
    for word in words {
      for start in reached {
        var at = start
        for character in word {
          guard at < query.count, query[at] == character else { break }
          at += 1
          reached.insert(at)
        }
      }
      if reached.contains(query.count) { return true }
    }
    return false
  }
}
