import AppKit
import WalrusCore

/// Threads with a merge being planned, confirmed or run, so a second click can't start
/// another. An extension can't hold stored state, and nothing needs to observe this.
@MainActor private var mergesInFlight: Set<UUID> = []

/// Landing an agent's work: merging a thread's worktree branch into its base, and handing a
/// failing CI run to the thread's agent. Every action here starts from a click, shows what
/// it will do first, and never pushes.
extension AppModel {
  /// Subagent worktrees branch off their parent's checkout and land through the parent
  /// (`finish_agent_worktree`), so only a user thread's own worktree is offered.
  func canMergeBranch(_ thread: ThreadInfo) -> Bool {
    thread.isWorktree && thread.parentThreadID == nil && !mergesInFlight.contains(thread.id)
  }

  /// Sidebar › "Merge Branch into Base…". Reads the repository off the main thread, asks,
  /// then merges in the main checkout. `Git.mergeIntoBase` keeps its refusals: the main
  /// checkout must already be on the base and clean, a conflict is aborted, and no branch
  /// is ever switched. The outcome goes to the notification feed.
  func mergeThreadBranch(_ thread: ThreadInfo) {
    guard canMergeBranch(thread), !Snapshots.isIsolatedRun else { return }
    mergesInFlight.insert(thread.id)
    let cwd = thread.worktreePath ?? thread.cwd
    Task {
      defer { mergesInFlight.remove(thread.id) }
      let plan = await Task.detached(priority: .userInitiated) { Git.mergePlan(worktree: cwd) }.value
      guard await confirmMerge(plan) else { return }
      let result = await Task.detached(priority: .userInitiated) {
        Git.mergeIntoBase(mainRepo: plan.mainRepo, branch: plan.branch, base: plan.base)
      }.value
      switch result {
      case .success:
        postNotification(
          AppNotification(
            kind: .finished, title: thread.title, body: plan.successSummary, threadID: thread.id,
            agent: thread.agent))
      case .failure(let e):
        postNotification(
          AppNotification(
            kind: .error, title: thread.title,
            body: "Not merged into '\(plan.base)', nothing changed: \(Self.brief(e.message))",
            threadID: thread.id, agent: thread.agent))
      }
    }
  }

  /// The plan as a sheet on the main window. A plan that can't run only has OK, so the
  /// reason is read before anything is tried.
  private func confirmMerge(_ plan: MergePlan) async -> Bool {
    let alert = NSAlert()
    alert.messageText = plan.title
    alert.informativeText = plan.message
    alert.alertStyle = plan.canMerge && !plan.worktreeDirty ? .informational : .warning
    if plan.canMerge {
      alert.addButton(withTitle: "Merge")
      alert.addButton(withTitle: "Cancel")
    } else {
      alert.addButton(withTitle: "OK")
    }
    let response: NSApplication.ModalResponse
    if let window = mainWindow, window.isVisible {
      response = await alert.beginSheetModal(for: window)
    } else {
      response = alert.runModal()
    }
    return plan.canMerge && response == .alertFirstButtonReturn
  }

  /// Git's conflict output runs to many lines; the feed shows the first few.
  private static func brief(_ message: String) -> String {
    let lines = message.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    let text = lines.prefix(3).joined(separator: " ")
    return text.count > 300 ? String(text.prefix(300)) + "…" : text
  }

  /// Puts `text` in the thread's composer and shows the thread. Nothing is sent: the
  /// composer picks the text up when it is (or becomes) visible, and the user sends it.
  func stageInComposer(_ text: String, thread: UUID) {
    insertIntoComposer(text, thread: thread)
    select(thread)
  }
}
