import Foundation

/// Keyboard thread navigation, kept pure so the ordering rules are tested without a window:
/// stepping through the sidebar order, and picking the next thread that wants the user.
package enum ThreadNavigation {
  /// Why a thread wants attention, most urgent first.
  package enum Attention: Int, Comparable, Sendable {
    /// Blocked on a permission decision: the agent can't continue without the user.
    case permission
    case error
    /// Finished (or otherwise notified) while the user was looking elsewhere.
    case unread

    package static func < (lhs: Attention, rhs: Attention) -> Bool { lhs.rawValue < rhs.rawValue }
  }

  /// One thread in sidebar order with the two facts attention ranking needs.
  package struct Candidate: Equatable, Sendable {
    package var id: UUID
    package var status: ThreadStatus
    package var unread: Bool

    package init(id: UUID, status: ThreadStatus, unread: Bool = false) {
      self.id = id
      self.status = status
      self.unread = unread
    }

    package var attention: Attention? {
      switch status {
      case .needsInput: return .permission
      case .error: return .error
      default: return unread ? .unread : nil
      }
    }
  }

  /// The thread `offset` rows from `current` in `order`, wrapping at both ends. A selection
  /// that isn't a listed thread (a terminal pane, nothing at all) enters at the first row
  /// going forward and the last going back. Nil when there is nowhere else to go.
  package static func step(from current: UUID?, in order: [UUID], by offset: Int) -> UUID? {
    guard !order.isEmpty, offset != 0 else { return nil }
    guard let current, let index = order.firstIndex(of: current) else {
      return offset > 0 ? order.first : order.last
    }
    let count = order.count
    let next = order[((index + offset) % count + count) % count]
    return next == current ? nil : next
  }

  private static func ranked(_ order: [Candidate]) -> [(index: Int, attention: Attention, id: UUID)] {
    order.enumerated()
      .compactMap { index, candidate in candidate.attention.map { (index, $0, candidate.id) } }
      .sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 < $1.0 }
  }

  /// Threads that want attention: permissions first, then errors, then unread, each in
  /// sidebar order.
  package static func attentionQueue(_ order: [Candidate]) -> [UUID] { ranked(order).map(\.id) }

  /// The next thread wanting attention after `current`. From a thread that is itself in the
  /// queue this walks on (and wraps), so repeated presses visit every waiting thread rather
  /// than bouncing between the first two. From anywhere else it starts at the most urgent.
  ///
  /// Opening an unread thread marks it read, which takes it out of the queue. `arrivedAs`
  /// is the reason the last jump landed on `current`: the walk then carries on from where
  /// that thread stood instead of starting over, or a second unread thread would only be
  /// reached after going round every permission and error again.
  package static func nextAttention(
    from current: UUID?, in order: [Candidate], arrivedAs: Attention? = nil
  ) -> UUID? {
    let queue = ranked(order)
    if let current, queue.contains(where: { $0.id == current }) {
      return step(from: current, in: queue.map(\.id), by: 1)
    }
    if let arrivedAs, let position = order.firstIndex(where: { $0.id == current }),
      let later = queue.first(where: {
        $0.attention != arrivedAs ? $0.attention > arrivedAs : $0.index > position
      })
    {
      return later.id
    }
    return queue.first?.id
  }
}
