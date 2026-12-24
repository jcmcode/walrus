import AppKit
import WalrusCore

// Removing a worktree while its threads stay, and recreating it.
//
// A thread owns its transcript and its branch; the worktree is only a checkout of that branch
// and can go and come back. "Remove Worktree…" and archiving free the disk space, and
// "Recreate Worktree" checks the branch out again at the same path with the uncommitted work
// that was there (`Git.removeWorktreeKeepingThreads`, `Git.recreateWorktree`). Deleting a
// thread is the only thing that removes a transcript.

/// A closed section observes only its own count. An open one also needs path changes
/// from other projects, since a chat anywhere can share a checkout.
@MainActor @Observable final class WorktreeChanges {
  @ObservationIgnored private var counts: [UUID: Int] = [:]
  @ObservationIgnored var repositories: [UUID: String] = [:]
  private(set) var membership = 0
  var pending = [Git.RemovalNotice]()
  var recovering = false
  @ObservationIgnored var retryRequested = false

  subscript(project id: UUID) -> Int {
    access(keyPath: \Self.[project: id])
    return counts[id, default: 0]
  }

  func refresh(_ project: UUID) {
    func bump(_ id: UUID) {
      withMutation(keyPath: \Self.[project: id]) { counts[id, default: 0] += 1 }
    }
    bump(project)
    // A merge or removal from a sibling project changes both views of the same repo.
    guard let repo = repositories[project] else { return }
    for (id, other) in repositories where id != project && other == repo { bump(id) }
  }

  func note(old: ThreadInfo?, new: ThreadInfo?) {
    guard old?.projectID != new?.projectID || old?.cwd != new?.cwd || old?.worktreePath != new?.worktreePath
      || old?.isWorktree != new?.isWorktree || old?.isHidden != new?.isHidden else { return }
    membership += 1
    if let old, old.isWorktree { refresh(old.projectID) }
    if let new, new.isWorktree, old?.projectID != new.projectID || old?.isWorktree != true { refresh(new.projectID) }
  }
}

extension AppModel {
  /// A host can die while the app stays open. Coalesce overlapping activation
  /// and reconnect events, but never lose a retry just as the old lock is released.
  func retryWorktreeRecovery() {
    guard !Snapshots.isIsolatedRun && !DemoData.isEnabled || WorktreeLiveCheck.recovering === self else { return }
    if worktreeChanges.recovering {
      worktreeChanges.retryRequested = true
      return
    }
    worktreeChanges.recovering = true
    let paths = projects.map(\.path)
    let root = config.worktreeRoot
    let checkouts = threads.filter(\.isWorktree).map(\.effectiveWorktreePath)
    Task {
      let notices = await Task.detached(priority: .utility) {
        Git.recoverWorktreeRemovals(projects: paths, root: root, checkouts: checkouts)
      }.value
      let previous = worktreeChanges.pending
      worktreeChanges.pending = notices.filter { $0.reveal != nil }
      if !notices.isEmpty || !previous.isEmpty {
        worktreeEpoch += 1
        refreshMissingWorktrees()
        for project in projects { worktreeChanges.refresh(project.id) }
        for notice in notices where !previous.contains(notice) {
          postNotification(AppNotification(kind: notice.reveal == nil ? .finished : .error,
            title: "Interrupted worktree removal", body: notice.message))
        }
      }
      worktreeChanges.recovering = false
      if worktreeChanges.retryRequested {
        worktreeChanges.retryRequested = false
        retryWorktreeRecovery()
      }
    }
  }

  /// Hidden tabs in another project can hold the only copy of an edit.
  func unsavedWorktreeMessage(_ path: String) -> String? {
    for dock in markdownDocks.values {
      for doc in dock.docs where doc.isDirty {
        if let file = doc.url?.path, Git.path(file, isInside: path) {
          return "An open editor tab has unsaved changes. Save the file or close the tab first."
        }
      }
    }
    return nil
  }

  /// The worktree thread whose checkout `thread` runs in: itself, or for a subagent that
  /// inherited a folder, the thread that checkout was made for.
  func worktreeOwner(of thread: ThreadInfo) -> ThreadInfo? {
    if thread.isWorktree { return thread }
    return threads.first {
      $0.isWorktree && $0.projectID == thread.projectID && Git.path(thread.cwd, isInside: $0.effectiveWorktreePath)
    }
  }

  /// The thread's checkout is missing, or being removed or recreated: no terminal, agent or
  /// file write may start in it.
  func worktreeUnavailable(_ id: UUID) -> Bool {
    missingWorktrees.contains(id) || worktreeWork.contains(id)
  }

  /// "New Thread in Same Folder": a new thread sharing `thread`'s checkout. Refused (with a
  /// beep) while that checkout is missing or being removed or recreated.
  func newThreadInSameFolder(as thread: ThreadInfo, in project: Project) {
    guard !worktreeUnavailable(thread.id) else { return NSSound.beep() }
    createThread(
      in: project, agent: thread.agent, cwd: thread.cwd, branch: thread.branch,
      isWorktree: thread.isWorktree, worktreePath: thread.worktreePath)
  }

  /// Whether to offer "Remove Worktree…": the thread has a worktree of its own on disk (a
  /// subagent working in its parent's folder doesn't offer to remove that), no open project
  /// lives inside it (as `WorktreeRelease` refuses), and nothing is being done to it. Cheap:
  /// menus and rows ask this, and only the action reads the disk.
  func offersWorktreeRemoval(_ thread: ThreadInfo) -> Bool {
    thread.isWorktree && !thread.isHidden && !missingWorktrees.contains(thread.id) && !worktreeWork.contains(thread.id)
      && !projects.contains(where: {
        Git.containsCheckoutKey(resolvedForWording(thread.effectiveWorktreePath), resolvedForWording($0.path))
      })
  }

  /// What "Remove Worktree…" would remove for `thread`, with everyone working in it.
  func worktreeRelease(for thread: ThreadInfo) -> WorktreeRelease? {
    guard offersWorktreeRemoval(thread) else { return nil }
    return WorktreeRelease(thread: thread, in: threads, projects: projects)
  }

  /// True when Walrus made this checkout: it is in the folder Walrus keeps the project's
  /// worktrees in. One the user made elsewhere (a GitHub item assigned to an existing
  /// worktree) is only removed when they ask for that by name, never by archiving. Both
  /// paths are resolved through symlinks (`/tmp` is `/private/tmp`), without running git:
  /// menus ask this.
  func isManagedWorktree(_ thread: ThreadInfo, resolve: (String) -> String = Git.checkoutKey) -> Bool {
    guard thread.isWorktree, let project = project(for: thread) else { return false }
    let folder = resolve(Git.worktreeFolder(repo: project.path, root: config.worktreeRoot))
    let path = resolve(thread.effectiveWorktreePath)
    return Git.isManagedWorktree(path: path, folder: folder)
  }

  /// The checkouts archiving `thread` would free: as `removeWorktreesOnArchive` decides, so a
  /// checkout another listed thread shares, or one an open project lives in, isn't counted.
  private func worktreesRemovedOnArchive(of thread: ThreadInfo) -> [WorktreeRelease] {
    guard config.archiveRemovesWorktree, !DemoData.isEnabled else { return [] }
    // Menus ask this for every row: resolve paths only when the subtree has a candidate.
    let subtree = ThreadInfo.subtree(rootedAt: thread.id, in: threads)
    guard subtree.contains(where: { $0.isWorktree && !$0.isHidden && !worktreeUnavailable($0.id) }) else { return [] }
    return WorktreeRelease.onArchive(of: thread.id, in: threads, projects: projects, resolve: resolvedForWording)
      .filter {
        !missingWorktrees.contains($0.owner.id) && !worktreeWork.contains($0.owner.id)
          && isManagedWorktree($0.owner, resolve: resolvedForWording)
      }
  }

  /// `Git.checkoutKey`, remembered until the next `refreshMissingWorktrees`. SwiftUI keeps a
  /// menu's view after the menu closes and evaluates it whenever any thread changes, so wording
  /// it must not resolve every thread's folder each time. Archiving itself never uses this.
  func resolvedForWording(_ path: String) -> String {
    if let known = wordingPaths[path] { return known }
    let resolved = Git.checkoutKey(path)
    wordingPaths[path] = resolved
    return resolved
  }

  /// What archiving `thread` does to worktrees, for the wording of every Archive button.
  enum ArchiveWorktreeEffect { case none, own, subagents }

  func archiveWorktreeEffect(of thread: ThreadInfo) -> ArchiveWorktreeEffect {
    let removed = worktreesRemovedOnArchive(of: thread)
    if removed.isEmpty { return .none }
    return removed.contains { $0.users.contains { $0.id == thread.id } } ? .own : .subagents
  }

  /// Archiving this thread will also remove a worktree, its own or a subagent's: say so on
  /// the button.
  func archiveRemovesWorktree(of thread: ThreadInfo) -> Bool {
    archiveWorktreeEffect(of: thread) != .none
  }

  /// "Archive", then what it removes. `verb` is the button's own wording ("Archive Thread",
  /// "Archive Instead"), so the sidebar, its menus and the palette say the same thing.
  func archiveTitle(for thread: ThreadInfo, verb: String = "Archive") -> String {
    switch archiveWorktreeEffect(of: thread) {
    case .none: verb
    case .own: verb + " and Remove Worktree"
    case .subagents: verb + " and Remove Subagent Worktrees"
    }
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
    wordingPaths = [:]
    // Sample threads point at folders that were never there.
    guard !Snapshots.isIsolatedRun, !DemoData.isEnabled else { return }
    let candidates = threads.filter { !$0.isHidden && ($0.isWorktree || $0.isSubagent) }
    let worktrees = candidates.filter(\.isWorktree)
    let epoch = worktreeEpoch
    Task {
      let missing = await Task.detached(priority: .utility) {
        let fm = FileManager.default
        let gone = worktrees.filter {
          !fm.fileExists(atPath: $0.effectiveWorktreePath) || Git.removalPending($0.effectiveWorktreePath)
        }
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
    removeWorktree(release, quiet: false, requireIdle: true)
  }

  /// Stop everything running in the checkout, then remove it. `quiet` (archiving) reports
  /// only a failure. `archiveRoot`, for archiving, is the thread that was archived: restoring
  /// it before the checkout is removed calls the removal off. `requireIdle` asks the session
  /// host to refuse without stopping anything if any session (even one with no GUI mirror) is
  /// mid-turn or still starting.
  ///
  /// Stopping is not forgetting: drawer tabs, ⌘T terminals and Terminal UI state are only
  /// stopped here (their tmux sessions killed so nothing keeps running in the folder), and
  /// forgotten in `worktreeRemoved` once the folder is really gone. A removal that is refused
  /// (something still running, `lsof` failing, a locked worktree) leaves them all in place,
  /// showing "ended" with a Restart.
  func removeWorktree(
    _ release: WorktreeRelease, quiet: Bool, archiveRoot: UUID? = nil, requireIdle: Bool = false
  ) {
    let ids = Set(release.users.map(\.id))
    guard worktreeWork.isDisjoint(with: ids) else { return }
    if let reason = unsavedWorktreeMessage(release.root) {
      postNotification(AppNotification(kind: .error, title: "Kept worktree for “\(release.owner.title)”",
                                       body: reason, threadID: release.owner.id, agent: release.owner.agent))
      return
    }
    worktreeWork.formUnion(ids)
    languageServers.stop(in: release.owner.effectiveWorktreePath)
    if let sessionHost {
      Task {
        let prep = await sessionHost.prepareWorktreeRemoval(ids: ids, requireIdle: requireIdle)
        switch prep {
        case .busy(let busyID):
          worktreeWork.subtract(ids)
          let name = release.users.first(where: { $0.id == busyID })?.title
            ?? threadInfo(for: busyID)?.title ?? "Another thread"
          postNotification(AppNotification(
            kind: .error, title: "Kept worktree for “\(release.owner.title)”",
            body: "“\(name)” is still working in it. Stop it or wait for it to finish, then remove the worktree.",
            threadID: release.owner.id, agent: release.owner.agent))
          return
        case .unsupported:
          for user in release.users {
            existingSession(user.id)?.shutdown()
            sessionHost.cancelSubagentSpawns(user.id)
          }
        case .ready:
          break
        }
        if let archiveRoot, !archiveStillReleases(release, root: archiveRoot) {
          worktreeRemovalAbandoned(release)
          return
        }
        finishWorktreeRemoval(release, ids: ids, quiet: quiet, archiveRoot: archiveRoot, waitedOnHost: true)
      }
      return
    }
    for user in release.users {
      existingSession(user.id)?.shutdown()
      subagentCoordinator.noteSessionCancelled(user.id)
    }
    finishWorktreeRemoval(release, ids: ids, quiet: quiet, archiveRoot: archiveRoot, waitedOnHost: false)
  }

  private func finishWorktreeRemoval(
    _ release: WorktreeRelease, ids: Set<UUID>, quiet: Bool, archiveRoot: UUID?, waitedOnHost: Bool
  ) {
    var terminalNames: Set<String> = []
    var tabPrefixes: [String] = []
    for user in release.users {
      closeTerminalDrawer(user.id)
      let tui = OpenInTerminal.sessionName(user)
      // A Terminal UI that already launched has sent its first prompt: killing it below must
      // not let a remount send it a second time, whatever the removal's outcome. One still
      // waiting to launch keeps it.
      if TerminalCache.shared.states[tui] != nil || TerminalCache.shared.ended.contains(tui) {
        OpenInTerminal.forgetInitialPrompt(user.id)
      }
      guard !Snapshots.isIsolatedRun else { continue }
      // A shell left in a folder that is gone is no use, and keeps its files open. The TUI's
      // surface goes now, so its end doesn't read as the user leaving Terminal UI; the
      // drawer's tabs stay registered and show "ended" until the removal has succeeded.
      TerminalCache.shared.remove(tui)
      let base = terminalSessionName(user)
      terminalNames.formUnion([base, tui] + TerminalTabStore.shared.sessionNames(for: user.id))
      tabPrefixes.append(base + "-")
    }
    if !Snapshots.isIsolatedRun {
      for entry in ScratchStore.shared.entries
      where entry.item.isTerminal && entry.ownerThread.map(ids.contains) == true {
        terminalNames.insert(ScratchWindows.sessionName(entry.id))
      }
    }
    let root = release.root
    Task.detached { [weak self, terminalNames, tabPrefixes] in
      await WorktreeSetupRuns.cancelAndWait(ids)
      if !waitedOnHost { await self?.subagentCoordinator.waitForWorktreeRemovals(for: ids) }
      var names = terminalNames
      if !tabPrefixes.isEmpty {
        for name in Tmux.sessions() where tabPrefixes.contains(where: name.hasPrefix) { names.insert(name) }
      }
      for name in names { Tmux.kill(name) }
      // Already gone (deleted by hand, or by the agent that owned it) is the result asked for.
      // Checked here, off the main thread; archiving says nothing about it.
      if Git.removalPending(root) {
        await self?.worktreeRemoved(release, .failure(GitError("Worktree removal is already in progress or needs recovery.")), quiet: quiet)
        return
      }
      guard FileManager.default.fileExists(atPath: root) else {
        await self?.worktreeRemoved(release, .success(nil), quiet: quiet)
        return
      }
      // The agents were only told to stop, and an older session host may run one this window
      // never opened. Nothing is removed while anything still runs in the folder: a late
      // write would leave files behind where the worktree has to come back.
      await self?.waitForLanguageServers(in: root)
      let result: Result<String?, GitError>
      if let running = await CheckoutProcesses.waitUntilEmpty(root) {
        result = .failure(GitError("\(running) Stop it, then choose Remove Worktree again."))
      } else if let archiveRoot, await self?.archiveStillReleases(release, root: archiveRoot) != true {
        // Restored while its agents were stopping: the user wants the thread back, with its
        // checkout. Nothing was removed, so nothing is said.
        await self?.worktreeRemovalAbandoned(release)
        return
      } else if let reason = await self?.unsavedWorktreeMessage(root) {
        result = .failure(GitError(reason))
      } else {
        result = Git.removeWorktreeKeepingThreads(path: root)
      }
      await self?.worktreeRemoved(release, result, quiet: quiet)
    }
  }

  /// `SubagentHost` and `SessionHostClient`: an agent removed a subagent's worktree through
  /// `finish_agent_worktree remove`. Refresh the missing-worktree set right away and announce
  /// any recovery branch where uncommitted work was saved.
  func noteWorktreeRemoved(_ notice: WorktreeRemovedNotice) {
    worktreeEpoch += 1
    worktreeChanges.refresh(notice.thread.projectID)
    languageServers.stop(in: notice.thread.effectiveWorktreePath)
    refreshMissingWorktrees()
    forgetCheckouts(removed: notice.thread.effectiveWorktreePath)
    guard let saved = notice.savedBranch else { return }
    let owner = threadInfo(for: notice.thread.id) ?? notice.thread
    let kept = owner.branch.map { "Branch “\($0)” is kept. " } ?? ""
    postNotification(AppNotification(
      kind: .finished, title: "Removed worktree for “\(owner.title)”",
      body: kept
        + "Uncommitted changes were saved to branch \(saved) and are put back with the worktree. "
        + "The thread and its transcript stay; use Recreate Worktree to continue it.",
      threadID: owner.id, agent: owner.agent))
  }

  /// True while archiving `root` still frees this checkout, by `WorktreeRelease.onArchive`'s
  /// rule: `root` is still archived, and every thread using the checkout is in its subtree or
  /// archived itself (or gone).
  private func archiveStillReleases(_ release: WorktreeRelease, root: UUID) -> Bool {
    guard threadInfo(for: root)?.archived != false else { return false }
    let leaving = Set(ThreadInfo.subtree(rootedAt: root, in: threads).map(\.id))
    return release.users.allSatisfy { leaving.contains($0.id) || threadInfo(for: $0.id)?.archived != false }
  }

  private func worktreeRemovalAbandoned(_ release: WorktreeRelease) {
    worktreeWork.subtract(release.users.map(\.id))
  }

  func worktreeRemoved(_ release: WorktreeRelease, _ result: Result<String?, GitError>, quiet: Bool) {
    let ids = Set(release.users.map(\.id))
    worktreeWork.subtract(ids)
    worktreeEpoch += 1
    for project in Set(release.users.map(\.projectID)) { worktreeChanges.refresh(project) }
    let owner = release.owner
    switch result {
    case .success(let saved):
      missingWorktrees.formUnion(ids.filter { threadInfo(for: $0) != nil })
      forgetTerminals(of: release)
      forgetCheckouts(removed: owner.effectiveWorktreePath)
      // Archiving says nothing about a clean (or already missing) checkout, but saved work is
      // always named: this may be the only time its branch is mentioned.
      guard !quiet || saved != nil else { return }
      let kept = owner.branch.map { "Branch “\($0)” is kept. " } ?? ""
      let work = saved.map { "Saved work is on branch \($0). " } ?? ""
      postNotification(AppNotification(
        kind: .finished, title: "Removed worktree for “\(owner.title)”",
        body: kept + work + "The thread and its transcript stay; use Recreate Worktree to continue it.",
        threadID: owner.id, agent: owner.agent))
    case .failure(let error):
      retryWorktreeRecovery()
      refreshMissingWorktrees()
      postNotification(AppNotification(
        kind: .error, title: "Removal needs attention for “\(owner.title)”",
        body: "\(release.root)\n\(error.message)", threadID: owner.id, agent: owner.agent))
    }
  }

  /// The folder is gone: forget the terminals and Terminal UI state that lived in it. Their
  /// tmux sessions were already killed; a recreated worktree starts them fresh.
  private func forgetTerminals(of release: WorktreeRelease) {
    let ids = Set(release.users.map(\.id))
    for user in release.users {
      OpenInTerminal.forgetTUIState(user.id)
      let names = [terminalSessionName(user), OpenInTerminal.sessionName(user)]
        + TerminalTabStore.shared.removeAll(for: user.id)
      for name in names { TerminalCache.shared.remove(name) }
    }
    for entry in ScratchStore.shared.entries
    where entry.item.isTerminal && entry.ownerThread.map(ids.contains) == true {
      discardScratch(entry)
    }
  }

  /// Archiving frees the thread's worktree (Settings › General). The checkout stays when a
  /// thread that is still in the list uses it too. Whether the folder is still there is
  /// checked by the removal itself, off the main thread.
  func removeWorktreesOnArchive(of root: UUID) {
    // A sample thread's folder was never there, and must not read as removed.
    guard config.archiveRemovesWorktree, !DemoData.isEnabled else { return }
    for release in WorktreeRelease.onArchive(of: root, in: threads, projects: projects)
    where !missingWorktrees.contains(release.owner.id) && isManagedWorktree(release.owner) {
      removeWorktree(release, quiet: true, archiveRoot: root)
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
      worktreeChanges.refresh(project.id)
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
          if info.restoredChanges {
            notes.append("Your uncommitted changes are back. A copy is also kept on branch \(recovery).")
          } else if info.restoreFailed {
            notes.append("Walrus couldn’t apply the saved uncommitted changes cleanly. They are still on branch \(recovery).")
          } else {
            notes.append("The worktree came back on a different commit than it was removed at, so what was saved then was not applied. It is on branch \(recovery).")
          }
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
