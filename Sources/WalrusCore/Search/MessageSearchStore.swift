import Foundation
import Observation
import os

/// The app's message index: brought up to date in the background, searched off the main thread.
@MainActor
@Observable
package final class MessageSearchStore {
  /// Goes up when the index changed, so a search on screen can run again.
  package private(set) var revision = 0

  @ObservationIgnored private let index: MessageIndex?
  @ObservationIgnored private var pass: Task<Void, Never>?
  @ObservationIgnored private var stop = StopFlag()
  /// Asked for during a pass, with the chats there are now.
  @ObservationIgnored private var next: (dir: URL, chats: Set<UUID>, skipping: Set<UUID>)?

  private final class StopFlag: Sendable {
    private let raised = OSAllocatedUnfairLock(initialState: false)
    var isRaised: Bool { raised.withLock { $0 } }
    func raise() { raised.withLock { $0 = true } }
  }

  /// `url` nil: only open chats are searched.
  package init(url: URL?) { index = url.map { MessageIndex($0) } }

  /// Catch up with the transcripts in `dir`. Costs one `stat` per chat when nothing changed.
  /// Call it freely: one pass runs at a time. Another asked for meanwhile takes over after the
  /// transcript being read, and goes on from there without the chats deleted since.
  package func refresh(_ dir: URL, chats: Set<UUID>, skipping: Set<UUID> = []) {
    guard let index else { return }
    guard pass == nil else {
      next = (dir, chats, skipping)
      return stop.raise()
    }
    let stop = StopFlag()
    self.stop = stop
    pass = Task { [weak self] in
      let changed = await withCheckedContinuation { done in
        // A queue, not a task: a first pass reads for seconds and would hold one of the few
        // threads every task shares.
        DispatchQueue.global(qos: .utility).async {
          do { done.resume(returning: try index.sync(dir, chats: chats, skipping: skipping) { stop.isRaised }) } catch {
            index.report("could not update the message index", error)
            done.resume(returning: 0)
          }
        }
      }
      guard let self else { return }
      pass = nil
      if changed > 0 { revision += 1 }
      if let next {
        self.next = nil
        refresh(next.dir, chats: next.chats, skipping: next.skipping)
      }
    }
  }

  /// Nothing once the calling task is cancelled.
  package func search(_ query: String, chats: [MessageSearch.Chat], live: [UUID: [ChatItem]]) async -> [MessageSearch.Hit] {
    await Self.run(query, chats, index, live)
  }

  @concurrent private nonisolated static func run(
    _ query: String, _ chats: [MessageSearch.Chat], _ index: MessageIndex?, _ live: [UUID: [ChatItem]]
  ) async -> [MessageSearch.Hit] {
    MessageSearch.hits(query, chats: chats, index: index, live: live) { Task.isCancelled }
  }
}
