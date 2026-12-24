import Foundation

/// The command palette's message matches, kept with the query they are for.
package struct MessageResults: Equatable, Sendable {
  package private(set) var query = ""
  package private(set) var hits: [MessageSearch.Hit] = []

  package init() {}

  /// While the next search runs, the rows that still match stay, so typing on doesn't make
  /// the list blink.
  package func shown(for current: String?) -> [MessageSearch.Hit] {
    guard let current else { return [] }
    return query == current ? hits : hits.compactMap { $0.matching(current) }
  }

  /// Results of a search. One repeated because the index caught up leaves the rows that still
  /// match where they are: the user may be about to press Return on one.
  package mutating func take(_ found: [MessageSearch.Hit], for query: String, limit: Int = 8) {
    guard query == self.query else {
      self.query = query
      hits = found
      return
    }
    let fresh = Dictionary(found.map { ($0.chat.id, $0) }, uniquingKeysWith: { first, _ in first })
    let shown = Set(hits.map(\.chat.id))
    hits = Array((hits.compactMap { fresh[$0.chat.id] } + found.filter { !shown.contains($0.chat.id) }).prefix(limit))
  }
}
