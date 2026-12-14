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

  /// One thread in sidebar order with the facts attention ranking needs.
  package struct Candidate: Equatable, Sendable {
    package var id: UUID
    package var status: ThreadStatus
    package var unread: Bool
    /// One of its subagents is blocked on a permission. The subagent has no sidebar row of
    /// its own, so its owner stands in for it: the agent tree can't continue without the
    /// user, whatever the owner's own status says and whether or not it was read.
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
  ///
  /// `currentHasMore`: the current thread still has something to show that isn't on screen
  /// (a subagent waiting on a permission, not yet opened). When it is the only thread in
  /// the queue it is then its own destination, instead of there being nowhere to go.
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

/// When a thread navigation action may run. The menu items, the key monitor and the
/// command palette all ask this one question, so a shortcut can't act where its menu item
/// is disabled, or the other way round. (Pane commands, ⌥⌘←/→ and ⌘W, have their own rules
/// in `AppModel.cyclePane` and `performCloseCommand`.)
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

  /// What has the keyboard inside the main window.
  package enum Focus: Sendable {
    /// A thread's composer. ⌃Tab switching threads from here is the main use of the key.
    case composer
    /// Any other editable text: an inline rename field, a find field, the sidebar filter.
    case otherText
    /// A transcript, a terminal, a web page, nothing.
    case other
  }

  /// What the window is doing right now.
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

  /// `possible` is whether the action would do anything (another thread to step to, one
  /// waiting): a key that would do nothing is left for whatever has focus. A shortcut also
  /// needs the main window to hold the keyboard with nothing over it: not a sheet, not the
  /// palette, not another window. And ⌃Tab is left to an editable text field that has the
  /// keyboard, except the composer.
  package static func allows(_ action: Action, possible: Bool, from source: Source, state: State) -> Bool {
    allows(action, from: source, state: state) { possible }
  }

  /// The same rule with `possible` worked out only when the window state would allow the
  /// action at all. Working it out walks every thread, and a menu item asks on each
  /// validation pass, usually while another window has the keyboard and the answer is no.
  package static func allows(
    _ action: Action, from source: Source, state: State, possible: () -> Bool
  ) -> Bool {
    guard windowAllows(action, from: source, state: state) else { return false }
    return possible()
  }

  /// The window half of the rule: who has the keyboard and what is over it.
  package static func windowAllows(_ action: Action, from source: Source, state: State) -> Bool {
    switch source {
    case .palette: return true
    case .shortcut:
      guard state.mainWindowKey, !state.sheetAttached, !state.paletteOpen else { return false }
      return !(action == .cycleThreads && state.focus == .otherText)
    }
  }
}
