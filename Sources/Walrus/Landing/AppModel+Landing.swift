import AppKit
import WalrusCore

/// Checkouts with a merge being planned, confirmed or run, so a second click can't start another.
/// An extension can't hold stored state, and nothing observes this.
@MainActor private var mergesInFlight: Set<String> = []

/// Merging itself is reviewed in `AppModel+GitOperations.swift`.
extension AppModel {
  /// Subagent worktrees branch off their parent's checkout and land through the parent
  /// (`finish_agent_worktree`), so only a user thread's own worktree is offered.
  func canMergeBranch(_ thread: ThreadInfo) -> Bool {
    // The merge is worked out in the thread's checkout, so it needs one.
    thread.isWorktree && thread.parentThreadID == nil && !isRemote(thread)
      && (mergesInFlight.isEmpty || !mergesInFlight.contains(resolvedForWording(thread.effectiveWorktreePath)))
      && !missingWorktrees.contains(thread.id) && !worktreeWork.contains(thread.id)
  }

  func reserveMerge(_ cwd: String) -> String? {
    let key = Git.checkoutKey(cwd)
    return mergesInFlight.insert(key).inserted ? key : nil
  }

  func finishMerge(_ key: String) { mergesInFlight.remove(key) }

  /// A stale menu can outlive the conflict: say so and leave the draft alone.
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

  /// Then opens the same review any merge gets. Closing it keeps the branch.
  func bringBranchHere(_ thread: ThreadInfo) {
    guard canBringBranchHere(thread), let (wt, device) = deviceWorktree(of: thread),
      let repo = project(for: thread)?.path, !Snapshots.isIsolatedRun else { return }
    bringingBranch.insert(thread.id)
    Task {
      defer { bringingBranch.remove(thread.id) }
      let result = await Task.detached(priority: .userInitiated) {
        RemoteGit.fetch(branch: wt.branch, from: device, copy: wt.copy, into: repo).flatMap { _ in
          RemoteGit.status(of: wt, on: device).map { (dirty: $0.isDirty, base: Git.baseBranch(repo)) }
        }
      }.value
      switch result {
      case .failure(let e): postNotification(.error, "Couldn’t bring “\(wt.branch)” to this Mac", e.message, thread: thread)
      case .success(let found):
        let left = "Uncommitted changes on \(device.displayName) are not in it. Ask the agent to commit them, then bring it again."
        guard let base = found.base, base != wt.branch else {
          return postNotification(
            .finished, "“\(wt.branch)” is now on this Mac",
            "Walrus couldn’t find a main branch to merge it into." + (found.dirty ? " " + left : ""), thread: thread)
        }
        if found.dirty { postNotification(.finished, "“\(wt.branch)” is now on this Mac", left, thread: thread) }
        reviewGitOperation(.merge(GitBranchName(wt.branch), into: base, fastForward: false),
          project: thread.projectID, cwd: repo)
      }
    }
  }

  /// Puts `text` in the thread's composer and shows the thread. Nothing is sent.
  func stageInComposer(_ text: String, thread: UUID) {
    insertIntoComposer(text, thread: thread)
    select(thread)
  }
}
