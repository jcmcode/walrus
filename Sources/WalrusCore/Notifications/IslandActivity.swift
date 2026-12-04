import Foundation

/// A projection of existing chat sessions. Looking at the island must never start an agent.
package struct IslandActivity: Equatable {
  package enum Phase {
    case needsInput, starting, working, finished, ready, failed
  }

  package struct Row: Identifiable, Equatable {
    package let thread: ThreadInfo
    package let phase: Phase
    package var id: UUID { thread.id }
    fileprivate let date: Date

    fileprivate var priority: Int {
      switch phase {
      case .needsInput: return 0
      case .starting, .working: return 1
      case .finished, .ready, .failed: return 2
      }
    }
  }

  /// Keep recent finishes available in the open list after the compact announcement retracts.
  package static let peekDuration: TimeInterval = 8
  package static let recentDuration: TimeInterval = 5 * 60
  package let rows: [Row]
  package let needsInput: Int
  package let running: Int
  package let peek: Row?

  package init(threads: [ThreadInfo], completions: [UUID: Date], replyingTo: UUID?,
    now: Date, status: (UUID) -> ThreadStatus?)
  {
    var seen: Set<UUID> = []
    rows = threads.compactMap { thread -> Row? in
      guard !thread.isHidden, !thread.archived, thread.terminalHandoff != true,
        let live = status(thread.id) else { return nil }
      let phase: Phase
      var date = thread.updated
      switch live {
      case .needsInput: phase = .needsInput
      case .starting: phase = .starting
      case .working: phase = .working
      case .idle:
        if let finish = completions[thread.id], now.timeIntervalSince(finish) < Self.recentDuration {
          phase = .finished
          date = finish
        } else if replyingTo == thread.id {
          phase = .ready
        } else { return nil }
      case .error:
        guard replyingTo == thread.id else { return nil }
        phase = .failed
      }
      guard seen.insert(thread.id).inserted, Self.owner(of: thread, in: threads) != nil else { return nil }
      return Row(thread: thread, phase: phase, date: date)
    }.sorted {
      if $0.priority != $1.priority { return $0.priority < $1.priority }
      if $0.date != $1.date { return $0.date > $1.date }
      return $0.id.uuidString < $1.id.uuidString
    }
    needsInput = rows.filter { $0.phase == .needsInput }.count
    running = rows.filter { $0.phase == .starting || $0.phase == .working }.count
    peek = needsInput == 0 ? rows.first { $0.phase == .finished && now.timeIntervalSince($0.date) < Self.peekDuration } : nil
  }

  package func visible(expanded: Bool, showWhenIdle: Bool) -> Bool {
    expanded || showWhenIdle || running > 0 || needsInput > 0 || peek != nil
  }

  /// Both chat and terminal panes own their root thread's subagent sheet.
  /// Archiving a root also retires its descendants.
  package static func owner(of thread: ThreadInfo, in threads: [ThreadInfo]) -> UUID? {
    guard !thread.isHidden, !thread.archived, thread.terminalHandoff != true else { return nil }
    var owner = thread
    var ancestors: Set<UUID> = []
    while let parent = owner.parentThreadID {
      guard ancestors.insert(parent).inserted,
        let next = threads.first(where: { $0.id == parent }), !next.archived, !next.isHidden
      else { return nil }
      owner = next
    }
    return owner.id
  }
}
