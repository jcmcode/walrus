import AppKit
import WalrusCore

/// Checkouts with a merge being planned, confirmed or run, so a second click can't start
/// another. An extension can't hold stored state, and nothing needs to observe this.
@MainActor private var mergesInFlight: Set<String> = []

/// Landing an agent's work: merging a thread's worktree branch into its base, and handing a
/// failing CI run to the thread's agent. Every action here starts from a click, shows what
/// it will do first, and never pushes.
extension AppModel {
  /// Subagent worktrees branch off their parent's checkout and land through the parent
  /// (`finish_agent_worktree`), so only a user thread's own worktree is offered.
  func canMergeBranch(_ thread: ThreadInfo) -> Bool {
    // The merge is worked out in the thread's checkout, so it needs one.
    thread.isWorktree && thread.parentThreadID == nil
      && (mergesInFlight.isEmpty || !mergesInFlight.contains(resolvedForWording(thread.effectiveWorktreePath)))
      && !missingWorktrees.contains(thread.id) && !worktreeWork.contains(thread.id)
  }

  /// Sidebar › "Merge Branch into Base…". Reads the repository off the main thread, asks,
  /// then merges in the main checkout. `Git.mergeIntoBase` keeps its refusals: the main
  /// checkout must already be on the base, clean and not mid-operation, a conflict is
  /// refused before it starts, and no branch is ever switched. What is merged is the commit
  /// the alert described, onto the commit it described: if either (or anything else the
  /// alert said) changed while it was open, the alert comes back with the new facts
  /// instead. The outcome goes to the notification feed.
  func mergeThreadBranch(_ thread: ThreadInfo) {
    guard canMergeBranch(thread), !Snapshots.isIsolatedRun else { return }
    mergeWorktree(at: thread.effectiveWorktreePath, projectID: thread.projectID, thread: thread)
  }

  func reserveMerge(_ cwd: String) -> String? {
    let key = Git.checkoutKey(cwd)
    return mergesInFlight.insert(key).inserted ? key : nil
  }

  func finishMerge(_ key: String) { mergesInFlight.remove(key) }

  func mergeWorktree(at cwd: String, projectID: UUID, thread: ThreadInfo? = nil) {
    guard !Snapshots.isIsolatedRun, let key = reserveMerge(cwd) else { return }
    let title = thread?.title ?? (cwd as NSString).lastPathComponent
    Task {
      defer { finishMerge(key) }
      let read = { await Task.detached(priority: .userInitiated) { Git.mergePlan(worktree: cwd) }.value }
      var plan = await read()
      var changed = false
      while true {
        guard await confirmMerge(plan, changed: changed, thread: thread) else { return }
        let confirmed = plan
        plan = await read()
        changed = true
        guard plan.sameConfirmation(as: confirmed) else { continue }
        let result = await Task.detached(priority: .userInitiated) {
          Git.mergeIntoBase(
            mainRepo: confirmed.mainRepo, branch: confirmed.branch, base: confirmed.base, tip: confirmed.tip,
            baseTip: confirmed.baseTip)
        }.value
        worktreeChanges.refresh(projectID)
        switch result {
        case .success:
          postNotification(
            AppNotification(
              kind: .finished, title: title, body: confirmed.successSummary, threadID: thread?.id,
              agent: thread?.agent))
        case .failure(let e) where e.sourceMoved || e.baseMoved:
          // A commit landed on the branch or on the base between the re-read and the merge.
          plan = await read()
          continue
        case .failure(let e) where e.landed:
          // Merged as confirmed; only bringing the main checkout along went wrong.
          postNotification(
            AppNotification(
              kind: .error, title: title, body: Self.brief(e.message), threadID: thread?.id, agent: thread?.agent))
        case .failure(let e):
          let state = e.nothingChanged ? ", nothing changed" : ""
          postNotification(
            AppNotification(
              kind: .error, title: title,
              body: "Not merged into '\(confirmed.base)'\(state): \(Self.brief(e.message))",
              threadID: thread?.id, agent: thread?.agent))
        }
        return
      }
    }
  }

  /// Conflicts offer an editable draft. `changed` marks a second asking.
  private func confirmMerge(_ plan: MergePlan, changed: Bool, thread: ThreadInfo?) async -> Bool {
    let alert = Self.mergeAlert(plan, changed: changed, hasChat: thread != nil)
    let response: NSApplication.ModalResponse
    if let window = mainWindow, window.isVisible {
      response = await alert.beginSheetModal(for: window)
    } else {
      response = alert.runModal()
    }
    guard response == .alertFirstButtonReturn else { return false }
    if let thread, let prompt = plan.resolutionRequest {
      openWorktreeChat(thread.id, inserting: prompt)
    }
    return plan.canMerge
  }

  static func mergeAlert(_ plan: MergePlan, changed: Bool, hasChat: Bool) -> NSAlert {
    let alert = NSAlert()
    alert.messageText = plan.title
    alert.informativeText =
      (changed ? "The branch or the main checkout changed while this was open. Nothing was merged.\n\n" : "")
      + plan.message
    alert.alertStyle = plan.canMerge && !plan.worktreeDirty && !changed ? .informational : .warning
    if let action = plan.action(hasChat: hasChat) {
      alert.addButton(withTitle: action)
      alert.addButton(withTitle: "Cancel")
    } else {
      alert.addButton(withTitle: "OK")
    }
    return alert
  }

  /// A stale menu can outlive the conflict. Explain that click locally and leave
  /// the draft alone if the new plan no longer offers a resolution request.
  func resolveWorktreeConflict(_ plan: MergePlan, chat: UUID) -> String? {
    guard let prompt = plan.resolutionRequest else {
      return plan.refusal ?? "Git no longer reports conflicts with \(plan.base)."
    }
    guard threadInfo(for: chat)?.isHidden == false else { return "This chat is no longer available." }
    openWorktreeChat(chat, inserting: prompt)
    return nil
  }

  func openWorktreeChat(_ id: UUID, inserting text: String? = nil) {
    guard let thread = threadInfo(for: id), !thread.isHidden else { return }
    var owner = thread
    var seen = Set<UUID>()
    while let parent = owner.parentThreadID, seen.insert(owner.id).inserted,
      let next = threadInfo(for: parent) {
      if owner.archived { unarchiveThread(owner) }
      owner = next
    }
    if owner.archived { unarchiveThread(owner) }
    if let text { insertIntoComposer(text, thread: id) }
    selection = owner.id
    revealPanes()
    if thread.isSubagent { SubagentNavigator.shared.open(.session(threadID: id), owner: owner.id) }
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
