import Foundation
import WalrusCore

/// Finding what was said, from the command palette (`MessageSearchStore`).
extension AppModel {
  /// For a check with its own throwaway store.
  static var indexesIsolatedRun = false

  /// Every minute and when the palette opens. That is often enough because open chats are
  /// searched as they are.
  func refreshMessageIndex() {
    guard !Snapshots.isIsolatedRun || Self.indexesIsolatedRun, !DemoData.isEnabled else { return }
    let chats = MessageSearch.chats(in: threads, project: nil).map(\.id)
    // A running chat is saved over and over. It is read once, when it is done.
    messageSearch.refresh(
      store.threadsDir, chats: Set(chats), skipping: Set(chats.filter { existingSession($0)?.isBusy == true }))
  }

  func searchMessages(_ query: String) async -> [MessageSearch.Hit] {
    let chats = MessageSearch.chats(in: threads, project: activeProjectID)
    var live: [UUID: [ChatItem]] = [:]
    for chat in chats {
      guard let session = existingSession(chat.id) else { continue }
      // Follow-ups still waiting are in the composer, not in the transcript.
      let waiting = session.hiddenQueuedIDs
      live[chat.id] = waiting.isEmpty ? session.items : session.items.filter { !waiting.contains($0.id) }
    }
    return await messageSearch.search(query, chats: chats, live: live)
  }

  /// Show a found message in its chat, with the find bar open on the query and holding the
  /// keyboard, so Return there steps through matches and can't send a draft. A subagent's
  /// opens over the chat it works for, as from its notification.
  func openMessage(_ hit: MessageSearch.Hit, query: String) {
    guard let root = threadInfo(for: hit.chat.root), let thread = threadInfo(for: hit.chat.id) else { return }
    TranscriptCommands.shared.opening { show(hit, of: thread, over: root, query: query) }
  }

  private func show(_ hit: MessageSearch.Hit, of thread: ThreadInfo, over root: ThreadInfo, query: String) {
    let isRoot = thread.id == root.id
    let sheet = SubagentTarget.session(threadID: thread.id)
    let alreadyInSheet = !isRoot && SubagentNavigator.shared.path.last == sheet
    if !alreadyInSheet { SubagentNavigator.shared.close() }
    TranscriptCommands.shared.show(
      hit.item, query: query, in: thread.id, over: root.id, mounted: isRoot || alreadyInSheet)
    if !isRoot, thread.archived { restoreThread(thread) }
    if root.archived { restoreThread(root) }
    selection = root.id
    if !isRoot, !alreadyInSheet { SubagentNavigator.shared.open(sheet, owner: root.id) }
  }
}
