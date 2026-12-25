import SwiftUI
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
      if let session = existingSession(chat.id) { live[chat.id] = session.deliveredItems }
    }
    return await messageSearch.search(query, chats: chats, live: live)
  }

  /// Show a found message in its chat, with the find bar open on the query and holding the
  /// keyboard, so Return there steps through matches and can't send a draft. A subagent's
  /// opens over the chat it works for, as from its notification.
  func openMessage(_ hit: MessageSearch.Hit, query: String) {
    guard let root = threadInfo(for: hit.chat.root), let thread = threadInfo(for: hit.chat.id) else { return }
    if thread.terminalHandoff == true || root.terminalHandoff == true {
      // Selecting the thread would mount a terminal instead of a transcript.
      // Leave the workspace, tmux session and archive state alone.
      TranscriptCommands.shared.show(hit.item, query: query, in: thread.id, over: selection ?? root.id, mounted: false)
      savedTranscript = thread
      return
    }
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

private extension ThreadSession {
  /// Without follow-ups still waiting, which are in the composer, not in the transcript.
  var deliveredItems: [ChatItem] {
    let waiting = hiddenQueuedIDs
    return waiting.isEmpty ? items : items.filter { !waiting.contains($0.id) }
  }
}

/// Use the normal transcript and find bar, without a composer, host connection
/// or persistence callbacks. The agent may still be writing to its own history.
struct SavedTranscriptView: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let thread: ThreadInfo
  @State private var copy: ThreadSession?

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("Saved transcript").font(Theme.ui(13, .semibold))
        Text(thread.title).lineLimit(1).foregroundStyle(Theme.textMuted)
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      .padding(12)
      Hairline()
      if let copy {
        TranscriptView(session: copy)
      } else {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .frame(width: 740, height: 580)
    .background(Theme.bg)
    .task(id: thread.id) {
      let items: [ChatItem]
      if let live = model.existingSession(thread.id) {
        items = live.deliveredItems
      } else {
        items = await Task.detached(priority: .userInitiated) { [store = model.store, id = thread.id] in
          store.loadTranscript(id)
        }.value
      }
      guard !Task.isCancelled else { return }
      copy = ThreadSession(thread: thread, spec: model.resolvedSpec(thread.agent), cachedItems: items)
    }
  }
}
