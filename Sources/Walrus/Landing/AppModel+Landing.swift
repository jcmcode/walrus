import AppKit
import WalrusCore

/// Checkouts with a merge being planned, confirmed or run, so a second click can't start
/// another. An extension can't hold stored state, and nothing needs to observe this.
@MainActor private var mergesInFlight: Set<String> = []

/// Landing an agent's work: which chats offer to merge their branch (the merge itself is
/// reviewed in `AppModel+GitOperations.swift`), and handing work to a chat's composer.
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

  /// "Bring Branch to This Mac…": fetches the branch of a chat on a device into this
  /// repository, then opens the same review any merge gets. Closing it keeps the branch.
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
      @MainActor func note(_ kind: AppNotification.Kind, _ title: String, _ body: String) {
        postNotification(AppNotification(kind: kind, title: title, body: body, threadID: thread.id, agent: thread.agent))
      }
      switch result {
      case .failure(let e): note(.error, "Couldn’t bring “\(wt.branch)” to this Mac", e.message)
      case .success(let found):
        let left = "Uncommitted changes on \(device.displayName) are not in it. Ask the agent to commit them, then bring it again."
        guard let base = found.base, base != wt.branch else {
          return note(.finished, "“\(wt.branch)” is now on this Mac",
            "Walrus couldn’t find a main branch to merge it into." + (found.dirty ? " " + left : ""))
        }
        if found.dirty { note(.finished, "“\(wt.branch)” is now on this Mac", left) }
        reviewGitOperation(.merge(GitBranchName(wt.branch), into: base, fastForward: false),
          project: thread.projectID, cwd: repo)
      }
    }
  }

  /// Puts `text` in the thread's composer and shows the thread. Nothing is sent: the
  /// composer picks the text up when it is (or becomes) visible, and the user sends it.
  func stageInComposer(_ text: String, thread: UUID) {
    insertIntoComposer(text, thread: thread)
    select(thread)
  }
}
