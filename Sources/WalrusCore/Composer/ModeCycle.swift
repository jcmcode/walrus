import Foundation

/// ⇧Tab steps to the next permission mode, as in the agents' own CLIs.
package enum ModeCycle {
  /// The mode after `current` in picker order, wrapping around. Nil when there is nowhere to go.
  ///
  /// Full-access modes are never a destination: one stray keypress must not turn off every
  /// permission prompt. A session already in full access steps out to the first other mode.
  package static func nextMode(after current: String?, in modes: [SessionChoice]) -> String? {
    let safe = cycle(modes)
    guard let first = safe.first else { return nil }
    guard let current, let i = safe.firstIndex(where: { $0.id == current }) else { return first.id }
    let next = safe[(i + 1) % safe.count].id
    return next == current ? nil : next
  }

  /// `fullAccessModeID` names one mode at a time, so it is asked until none is left.
  package static func cycle(_ modes: [SessionChoice]) -> [SessionChoice] {
    var rest = modes
    while let id = ThreadSession.fullAccessModeID(in: rest) { rest.removeAll { $0.id == id } }
    return rest
  }
}
