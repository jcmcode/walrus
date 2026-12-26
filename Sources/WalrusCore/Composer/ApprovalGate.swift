import Foundation

/// What ⏎, ⎋ or ⌥⌘⏎ in an empty message box does to the approval card. The key is pressed without
/// looking at the card, so it only answers one the user has had the chance to see.
package enum ApprovalGate: Equatable, Sendable {
  case answer
  /// The card has only just appeared, perhaps in place of the one being answered.
  case wait
  /// The card is scrolled out of view: bring it back, and leave answering to the next press.
  case reveal

  /// Shorter than a deliberate second press, longer than an accidental one.
  package static let minimumView: TimeInterval = 0.3

  /// `card` and `viewport` are vertical extents in one coordinate space; nil when no card is drawn.
  /// At the bottom of the transcript (`following`) the end of the card, with its buttons, is enough:
  /// one taller than the pane never fits.
  package static func decide(
    following: Bool, card: ClosedRange<CGFloat>?, viewport: ClosedRange<CGFloat>, shownFor: TimeInterval
  ) -> ApprovalGate {
    guard let card else { return .reveal }
    // Rounding can leave an edge a point outside.
    let end = card.upperBound > viewport.lowerBound && card.upperBound <= viewport.upperBound + 2
    guard end, following || viewport.lowerBound <= card.lowerBound + 2 else { return .reveal }
    return shownFor < minimumView ? .wait : .answer
  }
}
