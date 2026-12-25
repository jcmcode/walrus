import Foundation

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

  /// One thread in sidebar order with the facts attention ranking needs.
  package struct Candidate: Equatable, Sendable {
    package var id: UUID
    package var status: ThreadStatus
    package var unread: Bool
    /// Blocked subagents lack sidebar rows. Surface permissions through the owner regardless of its
    /// status or read state.
    package var subagentWaiting: Bool

    package init(id: UUID, status: ThreadStatus, unread: Bool = false, subagentWaiting: Bool = false) {
      self.id = id
      self.status = status
      self.unread = unread
      self.subagentWaiting = subagentWaiting
    }

    package var attention: Attention? {
      if subagentWaiting { return .permission }
      switch status {
      case .needsInput: return .permission
      case .error: return .error
      default: return unread ? .unread : nil
      }
    }
  }

  /// Wrap in sidebar order. Unlisted selections enter from the first or last row by direction. Nil
  /// means no alternative.
  package static func step(from current: UUID?, in order: [UUID], by offset: Int) -> UUID? {
    guard offset != 0 else { return nil }
    let next = ProjectSpaces.cycle(from: current, order: order, by: offset)
    return next == current ? nil : next
  }

  private static func ranked(_ order: [Candidate]) -> [(index: Int, attention: Attention, id: UUID)] {
    order.enumerated()
      .compactMap { index, candidate in candidate.attention.map { (index, $0, candidate.id) } }
      .sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 < $1.0 }
  }

  /// Preserve sidebar order within permission, error and unread tiers.
  package static func attentionQueue(_ order: [Candidate]) -> [UUID] { ranked(order).map(\.id) }

  /// Cycle from the current queue position or start at highest urgency. Reading removes unread
  /// entries, so retain arrivedAs to resume at the same rank. Allow a sole thread to target itself
  /// when currentHasMore indicates a hidden subagent prompt.
  package static func nextAttention(
    from current: UUID?, in order: [Candidate], arrivedAs: Attention? = nil, currentHasMore: Bool = false
  ) -> UUID? {
    let queue = ranked(order)
    if let current, queue.contains(where: { $0.id == current }) {
      return step(from: current, in: queue.map(\.id), by: 1) ?? (currentHasMore ? current : nil)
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

/// Share eligibility across menus, shortcuts and palette. Pane commands have separate rules.
package enum NavigationGate {
  package enum Source: Sendable {
    /// A key chord or its menu item: acts on whatever window has the keyboard.
    case shortcut
    /// An entry chosen in the command palette, which is itself part of the main window.
    case palette
  }

  package enum Action: Sendable {
    /// ⌃Tab / ⌃⇧Tab, which are also how a text field moves the keyboard on.
    case cycleThreads
    case attention
  }

  package enum Focus: Sendable {
    /// A thread's composer. ⌃Tab switching threads from here is the main use of the key.
    case composer
    /// Any other editable text: an inline rename field, a find field, the sidebar filter.
    case otherText
    /// A transcript, a terminal, a web page, nothing.
    case other
  }

  package struct State: Equatable, Sendable {
    package var mainWindowKey: Bool
    package var sheetAttached: Bool
    package var paletteOpen: Bool
    package var focus: Focus

    package init(
      mainWindowKey: Bool, sheetAttached: Bool = false, paletteOpen: Bool = false, focus: Focus = .other
    ) {
      self.mainWindowKey = mainWindowKey
      self.sheetAttached = sheetAttached
      self.paletteOpen = paletteOpen
      self.focus = focus
    }
  }

  /// Leave ineffective keys to the focused control and ⌃Tab to editable fields outside composers.
  /// Shortcuts require an unobstructed key main window. Check that first because possible scans all
  /// threads on menu validation.
  package static func allows(
    _ action: Action, from source: Source, state: State, possible: () -> Bool
  ) -> Bool {
    if source == .shortcut {
      guard state.mainWindowKey, !state.sheetAttached, !state.paletteOpen else { return false }
      if action == .cycleThreads && state.focus == .otherText { return false }
    }
    return possible()
  }
}
