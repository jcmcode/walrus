import Foundation
import WalrusCore

// Removing a worktree while its threads stay, and recreating it.
//
// A thread owns its transcript and its branch; the worktree is only a checkout of that branch
// and can go and come back. "Remove Worktree…" and archiving free the disk space, and
// "Recreate Worktree" checks the branch out again at the same path with the uncommitted work
// that was there (`Git.removeWorktreeKeepingThreads`, `Git.recreateWorktree`). Deleting a
// thread is the only thing that removes a transcript.

extension AppModel {
  /// The worktree thread whose checkout `thread` runs in: itself, or for a subagent that
  /// inherited a folder, the thread that checkout was made for.
  func worktreeOwner(of thread: ThreadInfo) -> ThreadInfo? {
    if thread.isWorktree { return thread }
    return threads.first {
      $0.isWorktree && $0.projectID == thread.projectID && Git.path(thread.cwd, isInside: $0.effectiveWorktreePath)
    }
  }

  /// Whether to offer "Remove Worktree…": the thread has a worktree of its own on disk (a
  /// subagent working in its parent's folder doesn't offer to remove that) and nothing is
  /// being done to it. Cheap: menus and rows ask this, and only the action reads the disk.
  func offersWorktreeRemoval(_ thread: ThreadInfo) -> Bool {
    thread.isWorktree && !thread.isHidden && !missingWorktrees.contains(thread.id) && !worktreeWork.contains(thread.id)
  }

  /// What "Remove Worktree…" would remove for `thread`, with everyone working in it.
  func worktreeRelease(for thread: ThreadInfo) -> WorktreeRelease? {
    guard offersWorktreeRemoval(thread) else { return nil }
    return WorktreeRelease(thread: thread, in: threads, projects: projects)
  }

  /// True when Walrus made this checkout: it is in the folder Walrus keeps the project's
  /// worktrees in. One the user made elsewhere (a GitHub item assigned to an existing
  /// worktree) is only removed when they ask for that by name, never by archiving.
  func isManagedWorktree(_ thread: ThreadInfo) -> Bool {
    guard thread.isWorktree, let project = project(for: thread) else { return false }
    let folder = URL(fileURLWithPath: Git.worktreeFolder(repo: project.path, root: config.worktreeRoot)).standardizedFileURL.path
    return URL(fileURLWithPath: thread.effectiveWorktreePath).standardizedFileURL.path.hasPrefix(folder + "/")
  }

  /// Archiving this thread will also remove a worktree, its own or a subagent's: say so on
  /// the button. Cheap (no disk), so a checkout another listed thread shares, which archiving
  /// then keeps, still reads as removed.
  func archiveRemovesWorktree(of thread: ThreadInfo) -> Bool {
    config.archiveRemovesWorktree
      && ThreadInfo.subtree(rootedAt: thread.id, in: threads).contains { offersWorktreeRemoval($0) && isManagedWorktree($0) }
  }

  func archiveTitle(for thread: ThreadInfo) -> String {
    guard archiveRemovesWorktree(of: thread) else { return "Archive" }
    return offersWorktreeRemoval(thread) && isManagedWorktree(thread)
      ? "Archive and Remove Worktree" : "Archive and Remove Subagent Worktrees"
  }

  /// What "Remove Worktree…" asks before it goes: what stays, what is lost, who else stops.
  func worktreeRemovalMessage(for thread: ThreadInfo) -> String {
    guard let release = worktreeRelease(for: thread) else { return "This thread has no worktree that can be removed." }
    let others = release.users.filter { $0.id != thread.id }.map { "“\($0.title)”" }
    let named = others.prefix(3).joined(separator: ", ") + (others.count > 3 ? " and \(others.count - 3) more" : "")
    let shared = others.isEmpty ? "" : " Also used by \(named), which stop\(others.count == 1 ? "s" : "") too."
    return "The thread and its transcript stay"
      + (release.owner.branch.map { ", and so does the branch “\($0)”" } ?? "")
      + ". Uncommitted changes are saved to a recovery branch and put back when you recreate the worktree. "
      + "Ignored files (build output, dependencies, local config) are deleted, and terminals in it are closed."
      + shared + "\n\n" + release.root
  }

  /// False, with a notice, while a removal or recreation is working on one of these threads'
  /// checkouts: deleting then would race it for the same folder.
  func worktreeIdle(for deleting: [ThreadInfo]) -> Bool {
    guard let busy = deleting.first(where: { worktreeWork.contains($0.id) }) else { return true }
    postNotification(AppNotification(
      kind: .error, title: "“\(busy.title)” was not deleted",
      body: "Its worktree is being removed or recreated. Delete it once that has finished.",
      threadID: busy.id, agent: busy.agent))
    return false
  }

  /// Look at the disk again: an agent (`finish_agent_worktree remove`), another Walrus or
  /// the user in a terminal can remove or restore a worktree. Off the main thread.
  func refreshMissingWorktrees() {
    // Sample threads point at folders that were never there.
    guard !Snapshots.isIsolatedRun, !DemoData.isEnabled else { return }
    let candidates = threads.filter { !$0.isHidden && ($0.isWorktree || $0.isSubagent) }
    let worktrees = candidates.filter(\.isWorktree)
    let epoch = worktreeEpoch
    Task {
      let missing = await Task.detached(priority: .utility) {
        let fm = FileManager.default
        let gone = worktrees.filter { !fm.fileExists(atPath: $0.effectiveWorktreePath) }
        // A subagent in its parent's folder is missing it with the parent, and only then:
        // a folder gone for another reason has no worktree to recreate.
        let inherited = candidates.filter { child in
          !child.isWorktree && !fm.fileExists(atPath: child.cwd)
            && gone.contains { $0.projectID == child.projectID && Git.path(child.cwd, isInside: $0.effectiveWorktreePath) }
        }
        return Set((gone + inherited).map(\.id))
      }.value
      // A removal or recreation that finished meanwhile knows better than this scan, and
      // one still in flight reports its own result.
      guard epoch == worktreeEpoch else { return }
      let settled = missing.subtracting(worktreeWork).union(missingWorktrees.intersection(worktreeWork))
      if settled != missingWorktrees { missingWorktrees = settled }
    }
  }

  /// The user's "Remove Worktree…", after the confirmation. Refuses while an agent in the
  /// checkout is mid-turn: removing the folder under it would lose what it is writing.
  func removeWorktree(for thread: ThreadInfo) {
    guard let release = worktreeRelease(for: thread) else { return }
    if let busy = release.users.first(where: { existingSession($0.id)?.isBusy == true }) {
      postNotification(AppNotification(
        kind: .error, title: "Kept worktree for “\(release.owner.title)”",
        body: "“\(busy.title)” is still working in it. Stop it or wait for it to finish, then remove the worktree.",
        threadID: thread.id, agent: thread.agent))
      return
    }
    removeWorktree(release, quiet: false)
  }

  /// Stop everything running in the checkout, then remove it. `quiet` (archiving) reports
  /// only a failure.
  func removeWorktree(_ release: WorktreeRelease, quiet: Bool) {
    let ids = Set(release.users.map(\.id))
    guard worktreeWork.isDisjoint(with: ids) else { return }
    var terminalNames: Set<String> = []
    var tabPrefixes: [String] = []
    for user in release.users {
      existingSession(user.id)?.shutdown()
      // A checkout may still be preparing before its child session exists.
      if let sessionHost { sessionHost.cancelSubagentSpawns(user.id) }
      else { subagentCoordinator.noteSessionCancelled(user.id) }
      closeTerminalDrawer(user.id)
      // A Terminal UI started with a first prompt must not send it again when it comes back.
      OpenInTerminal.forgetInitialPrompt(user.id)
      guard !Snapshots.isIsolatedRun else { continue }
      // A shell left in a folder that is gone is no use, and keeps its files open.
      let base = terminalSessionName(user)
      let names = [base, OpenInTerminal.sessionName(user)] + TerminalTabStore.shared.removeAll(for: user.id)
      for name in names { TerminalCache.shared.remove(name) }
      terminalNames.formUnion(names)
      tabPrefixes.append(base + "-")
    }
    for entry in ScratchStore.shared.entries
    where entry.item.isTerminal && entry.ownerThread.map(ids.contains) == true {
      if !Snapshots.isIsolatedRun { terminalNames.insert(ScratchWindows.sessionName(entry.id)) }
      discardScratch(entry)
    }
    worktreeWork.formUnion(ids)
    let root = release.root
    Task.detached { [weak self, terminalNames, tabPrefixes] in
      await WorktreeSetupRuns.cancelAndWait(ids)
      var names = terminalNames
      if !tabPrefixes.isEmpty {
        for name in Tmux.sessions() where tabPrefixes.contains(where: name.hasPrefix) { names.insert(name) }
      }
      for name in names { Tmux.kill(name) }
      // Already gone (deleted by hand, or by the agent that owned it) is the result asked for.
      guard FileManager.default.fileExists(atPath: root) else {
        await self?.worktreeRemoved(release, .success(nil), quiet: quiet)
        return
      }
      // The agents were only told to stop, and the session host may run one this window
      // never opened. Nothing is removed while anything still runs in the folder: a late
      // write would leave files behind where the worktree has to come back.
      let result: Result<String?, GitError>
      if let running = await CheckoutProcesses.waitUntilEmpty(root) {
        result = .failure(GitError("\(running) Stop it, then choose Remove Worktree again."))
      } else {
        result = Git.removeWorktreeKeepingThreads(path: root)
      }
      await self?.worktreeRemoved(release, result, quiet: quiet)
    }
  }

  private func worktreeRemoved(_ release: WorktreeRelease, _ result: Result<String?, GitError>, quiet: Bool) {
    let ids = Set(release.users.map(\.id))
    worktreeWork.subtract(ids)
    worktreeEpoch += 1
    let owner = release.owner
    switch result {
    case .success(let saved):
      missingWorktrees.formUnion(ids.filter { threadInfo(for: $0) != nil })
      // Archiving says nothing about a clean checkout, but saved work is always named:
      // this may be the only time its branch is mentioned.
      guard !quiet || saved != nil else { return }
      let kept = owner.branch.map { "Branch “\($0)” is kept. " } ?? ""
      let work = saved.map { "Uncommitted changes were saved to branch \($0) and are put back with the worktree. " } ?? ""
      postNotification(AppNotification(
        kind: .finished, title: "Removed worktree for “\(owner.title)”",
        body: kept + work + "The thread and its transcript stay; use Recreate Worktree to continue it.",
        threadID: owner.id, agent: owner.agent))
    case .failure(let error):
      postNotification(AppNotification(
        kind: .error, title: "Kept worktree for “\(owner.title)”",
        body: "\(release.root)\n\(error.message)", threadID: owner.id, agent: owner.agent))
    }
  }

  /// Archiving frees the thread's worktree (Settings › General). The checkout stays when a
  /// thread that is still in the list uses it too.
  func removeWorktreesOnArchive(of root: UUID) {
    guard config.archiveRemovesWorktree else { return }
    // On disk: a sample thread's folder was never there, and must not read as removed.
    for release in WorktreeRelease.onArchive(of: root, in: threads, projects: projects)
    where !missingWorktrees.contains(release.owner.id) && isManagedWorktree(release.owner)
      && FileManager.default.fileExists(atPath: release.root) {
      removeWorktree(release, quiet: true)
    }
  }

  /// Check the branch out again where it was, put back the uncommitted work saved at
  /// removal, and run the project's new-worktree setup (the copied files and installed
  /// dependencies went with the old checkout). The thread reconnects once the folder is back.
  func recreateWorktree(for thread: ThreadInfo) {
    guard let owner = worktreeOwner(of: thread), let project = project(for: owner) else {
      postNotification(AppNotification(
        kind: .error, title: "Couldn’t recreate the worktree for “\(thread.title)”",
        body: "Walrus has no record of a worktree for \(thread.cwd).", threadID: thread.id, agent: thread.agent))
      return
    }
    guard !worktreeWork.contains(owner.id) else { return }
    let root = owner.effectiveWorktreePath
    let branch = owner.branch
    let ids = Set((WorktreeRelease(thread: owner, in: threads, projects: projects)?.users ?? [owner]).map(\.id))
      .union([thread.id])
    worktreeWork.formUnion(ids)
    Task {
      let result = await Task.detached {
        Git.recreateWorktree(repo: project.path, path: root, branch: branch).map { ($0, FreshWorktrees.note(root)) }
      }.value
      worktreeWork.subtract(ids)
      worktreeEpoch += 1
      switch result {
      case .success(let (info, token)):
        missingWorktrees.subtract(ids)
        // Walrus just made this checkout for this thread, so it gets setup like a new one
        // (a fork pull request's thread is still withheld inside).
        let folder = FreshWorktrees.claimedFolder(token, at: root)
        if let current = threadInfo(for: owner.id) { runWorktreeSetup(for: current, claimedFolder: folder) }
        var notes: [String] = []
        if info.recreatedBranch, let branch { notes.append("Branch “\(branch)” had been deleted and was created again at its last commit.") }
        if let recovery = info.recoveryBranch {
          notes.append(info.restoredChanges
            ? "Your uncommitted changes are back. A copy is also kept on branch \(recovery)."
            : "The worktree came back on a different commit than it was removed at, so what was saved then was not applied. It is on branch \(recovery).")
        }
        guard !notes.isEmpty else { return }
        postNotification(AppNotification(
          kind: .finished, title: "Recreated worktree for “\(owner.title)”", body: notes.joined(separator: " "),
          threadID: owner.id, agent: owner.agent))
      case .failure(let error):
        postNotification(AppNotification(
          kind: .error, title: "Couldn’t recreate the worktree for “\(owner.title)”",
          body: "\(root)\n\(error.message)", threadID: owner.id, agent: owner.agent))
      }
    }
  }
}
