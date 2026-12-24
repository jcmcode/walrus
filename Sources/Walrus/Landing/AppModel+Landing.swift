import AppKit
import WalrusCore

/// Landing an agent's work: which chats offer to merge their branch (the merge itself is
/// reviewed in `AppModel+GitOperations.swift`), and handing work to a chat's composer.
extension AppModel {
  /// Subagent worktrees branch off their parent's checkout and land through the parent
  /// (`finish_agent_worktree`), so only a user thread's own worktree is offered.
  func canMergeBranch(_ thread: ThreadInfo) -> Bool {
    // The merge is worked out in the thread's checkout, so it needs one.
    thread.isWorktree && thread.parentThreadID == nil
      && !missingWorktrees.contains(thread.id) && !worktreeWork.contains(thread.id)
  }

  /// Puts `text` in the thread's composer and shows the thread. Nothing is sent: the
  /// composer picks the text up when it is (or becomes) visible, and the user sends it.
  func stageInComposer(_ text: String, thread: UUID) {
    insertIntoComposer(text, thread: thread)
    select(thread)
  }
}
