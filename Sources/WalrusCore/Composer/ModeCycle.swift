import Foundation

/// ⇧Tab in the composer steps to the next permission mode, as the agents' own CLIs do.
package enum ModeCycle {
  /// The mode after `current` among `modes` (the session's offered modes, in the
  /// picker's order), wrapping around. Nil when there is nowhere else to go.
  ///
  /// Full-access modes are never a destination: one stray keypress must not turn off
  /// every permission prompt. That stays a deliberate choice in the mode picker. A
  /// session already in full access steps out of it, to the first other mode.
  package static func nextMode(after current: String?, in modes: [SessionChoice]) -> String? {
    let safe = cycle(modes)
    guard let first = safe.first else { return nil }
    guard let current, let i = safe.firstIndex(where: { $0.id == current }) else { return first.id }
    let next = safe[(i + 1) % safe.count].id
    return next == current ? nil : next
  }

  /// `modes` without any full-access mode. `fullAccessModeID` names one at a time, so
  /// it is asked until none is left.
  package static func cycle(_ modes: [SessionChoice]) -> [SessionChoice] {
    var rest = modes
    while let id = ThreadSession.fullAccessModeID(in: rest) { rest.removeAll { $0.id == id } }
    return rest
  }
}
