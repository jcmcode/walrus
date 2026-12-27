import AppKit
import WalrusCore

// Removing a worktree while its threads stay, and recreating it. A thread owns its transcript and
// branch; the worktree is only a checkout. Only deleting a thread removes a transcript.

/// A closed section observes only its count; an open one also paths from other projects' chats.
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
    // A merge or removal from a sibling project changes both views of the repo.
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
  /// A host can die while the app stays open. Coalesces overlapping activation and reconnect
  /// events, but never loses a retry just as the old lock is released.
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
      let (notices, waited) = await Task.detached(priority: .utility) {
        let waited = checkouts.contains(where: Git.removalPending)
        return (Git.recoverWorktreeRemovals(projects: paths, root: root, checkouts: checkouts), waited)
      }.value
      let previous = worktreeChanges.pending
      worktreeChanges.pending = notices.filter { $0.reveal != nil }
      if !notices.isEmpty || !previous.isEmpty {
        worktreeEpoch += 1
        refreshMissingWorktrees()
        for project in projects { worktreeChanges.refresh(project.id) }
        for notice in notices where !previous.contains(notice) {
          postNotification(notice.reveal == nil ? .finished : .error, "Interrupted worktree removal", notice.message)
        }
      }
      // Skills stay out of a checkout until its recovery is done.
      if waited || !notices.isEmpty { projectSkills.refresh() }
      worktreeChanges.recovering = false
      if worktreeChanges.retryRequested {
        worktreeChanges.retryRequested = false
        retryWorktreeRecovery()
      }
    }
  }

  /// Only the record is dismissed; files are never touched here.
  func dismissWorktreeRecovery(_ notice: Git.RemovalNotice, givingUpDisk: Bool = false) {
    guard !Snapshots.isIsolatedRun, !DemoData.isEnabled else { return }
    Task {
      let result = await Task.detached(priority: .utility) { Git.dismissRemoval(notice, givingUpDisk: givingUpDisk) }.value
      if case .failure(let error) = result {
        postNotification(.error, "Couldn’t dismiss the removal", error.message)
      }
      retryWorktreeRecovery()
    }
  }

  /// Connecting the disk is the normal way on, so this asks first.
  func giveUpOnDisk(_ notice: Git.RemovalNotice) {
    guard !Snapshots.isIsolatedRun, !DemoData.isEnabled else { return }
    Task {
      let alert = NSAlert(
        "Is the disk with “\((notice.path as NSString).lastPathComponent)” gone for good?",
        "If it is only disconnected, cancel, connect it and choose Try Again. If it was erased, replaced or lost, "
          + "Walrus can stop asking. No files are changed. If the disk does come back, so does this removal.\n\n" + notice.path)
      guard await confirmCleanup(alert, button: "Stop Asking") else { return }
      dismissWorktreeRecovery(notice, givingUpDisk: true)
    }
  }

  /// Hidden tabs in another project can hold the only copy of an edit.
  func unsavedWorktreeMessage(_ path: String) -> String? {
    let unsaved = markdownDocks.values.contains { dock in
      dock.docs.contains { doc in doc.isDirty && doc.url.map { Git.path($0.path, isInside: path) } == true }
    }
    return unsaved ? "An open editor tab has unsaved changes. Save the file or close the tab first." : nil
  }

  /// `thread` itself, or for a subagent that inherited a folder, the thread it was made for.
  func worktreeOwner(of thread: ThreadInfo) -> ThreadInfo? {
    if thread.isWorktree { return thread }
    return threads.first {
      $0.isWorktree && $0.projectID == thread.projectID && Git.path(thread.cwd, isInside: $0.effectiveWorktreePath)
    }
  }

  /// Missing, or being removed or recreated: no terminal, agent or file write may start in it.
  func worktreeUnavailable(_ id: UUID) -> Bool {
    missingWorktrees.contains(id) || worktreeWork.contains(id)
  }

  /// Refused (with a beep) while the checkout is missing or being removed or recreated.
  func newThreadInSameFolder(as thread: ThreadInfo, in project: Project) {
    guard !worktreeUnavailable(thread.id) else { return NSSound.beep() }
    createThread(
      in: project, agent: thread.agent, cwd: thread.cwd, branch: thread.branch,
      isWorktree: thread.isWorktree, worktreePath: thread.worktreePath, placement: DevicePlacement(sharing: thread))
  }

  /// The thread has its own worktree on disk, no open project lives inside it (as `WorktreeRelease`
  /// refuses), and nothing is being done to it. Cheap: menus and rows ask this.
  func offersWorktreeRemoval(_ thread: ThreadInfo) -> Bool {
    thread.isWorktree && !thread.isHidden && !worktreeUnavailable(thread.id) && !isRemote(thread)
      && !projects.contains(where: {
        Git.containsCheckoutKey(resolvedForWording(thread.effectiveWorktreePath), resolvedForWording($0.path))
      })
  }

  /// What "Remove Worktree…" would remove, with everyone working in it.
  func worktreeRelease(for thread: ThreadInfo) -> WorktreeRelease? {
    guard offersWorktreeRemoval(thread) else { return nil }
    return WorktreeRelease(thread: thread, in: threads, projects: projects)
  }

  /// In the folder Walrus keeps the project's worktrees in. One the user made elsewhere is never
  /// removed by archiving. Both paths must be resolved through symlinks (`/tmp` is `/private/tmp`)
  /// before comparing, without running git: menus ask this.
  func isManagedWorktree(_ thread: ThreadInfo, resolve: (String) -> String = Git.checkoutKey) -> Bool {
    guard thread.isWorktree, !isRemote(thread), let project = project(for: thread) else { return false }
    // Only a spawn records a base, so Walrus made it, wherever Settings now puts worktrees.
    if thread.isSubagent, thread.worktreeBaseSHA != nil { return true }
    let folder = resolve(Git.worktreeFolder(repo: project.path, root: config.worktreeRoot))
    let path = resolve(thread.effectiveWorktreePath)
    return Git.isManagedWorktree(path: path, folder: folder)
  }

  /// The checkouts archiving `thread` would free, as `removeWorktreesOnArchive` decides: not one
  /// shared with another listed thread or holding an open project.
  private func worktreesRemovedOnArchive(of thread: ThreadInfo) -> [WorktreeRelease] {
    guard config.archiveRemovesWorktree, !DemoData.isEnabled else { return [] }
    // Menus ask this for every row: resolve paths only when the subtree has a candidate.
    let subtree = ThreadInfo.subtree(rootedAt: thread.id, in: threads)
    guard subtree.contains(where: { $0.isWorktree && !$0.isHidden && !worktreeUnavailable($0.id) }) else { return [] }
    return WorktreeRelease.onArchive(of: thread.id, in: threads, projects: projects, resolve: resolvedForWording)
      .filter { !worktreeUnavailable($0.owner.id) && isManagedWorktree($0.owner, resolve: resolvedForWording) }
  }

  /// `Git.checkoutKey`, cached: SwiftUI re-evaluates a closed menu's view whenever any thread
  /// changes, so its wording must not resolve every folder. Archiving itself never uses this.
  func resolvedForWording(_ path: String) -> String {
    if let known = wordingPaths[path] { return known }
    let resolved = Git.checkoutKey(path)
    wordingPaths[path] = resolved
    return resolved
  }

  /// For the wording of every Archive button.
  enum ArchiveWorktreeEffect { case none, own, subagents }

  func archiveWorktreeEffect(of thread: ThreadInfo) -> ArchiveWorktreeEffect {
    let removed = worktreesRemovedOnArchive(of: thread)
    if removed.isEmpty { return .none }
    return removed.contains { $0.users.contains { $0.id == thread.id } } ? .own : .subagents
  }

  /// `verb` is the button's own wording ("Archive Thread", "Archive Instead").
  func archiveTitle(for thread: ThreadInfo, verb: String = "Archive") -> String {
    switch archiveWorktreeEffect(of: thread) {
    case .none: verb
    case .own: verb + " and Remove Worktree"
    case .subagents: verb + " and Remove Subagent Worktrees"
    }
  }

  /// What "Remove Worktree…" asks first: what stays, what is lost, who else stops.
  func worktreeRemovalMessage(for thread: ThreadInfo) -> String {
    guard let release = worktreeRelease(for: thread) else { return "This thread has no worktree that can be removed." }
    let others = release.users.filter { $0.id != thread.id }.map { "“\($0.title)”" }
    let named = others.prefix(3).joined(separator: ", ") + (others.count > 3 ? " and \(others.count - 3) more" : "")
    let shared = others.isEmpty ? "" : " Also used by \(named), which stop\(others.count == 1 ? "s" : "") too."
    let unsaved = checkoutDocuments(release.root).filter(\.isDirty).map { "“\($0.title)”" }
    let typed = unsaved.isEmpty ? "" : " Edits in the editor aren’t saved with it: save \(unsaved.joined(separator: ", ")) first to keep them."
    return "The thread and its transcript stay"
      + (release.owner.branch.map { ", and so does the branch “\($0)”" } ?? "")
      + ". Uncommitted changes are saved to a recovery branch and put back when you recreate the worktree. "
      + "Ignored files (build output, dependencies, local config) are deleted, and terminals in it are closed."
      + shared + typed + "\n\n" + release.root
  }

  /// False while one of these checkouts is being removed or recreated: deleting would race it.
  func worktreeIdle(for deleting: [ThreadInfo]) -> Bool {
    guard let busy = deleting.first(where: { worktreeWork.contains($0.id) }) else { return true }
    postNotification(
      .error, "“\(busy.title)” was not deleted",
      "Its worktree is being removed or recreated. Delete it once that has finished.", thread: busy)
    return false
  }

  /// Off the main thread. An agent, another Walrus or a terminal can remove or restore a worktree.
  func refreshMissingWorktrees() {
    wordingPaths = [:]
    // Sample threads point at folders that were never there.
    guard !Snapshots.isIsolatedRun, !DemoData.isEnabled else { return }
    let candidates = threads.filter { !$0.isHidden && ($0.isWorktree || $0.isSubagent) && !isRemote($0) }
    let epoch = worktreeEpoch
    Task {
      let missing = await Task.detached(priority: .utility) {
        let fm = FileManager.default
        let gone = candidates.filter {
          $0.isWorktree && (!fm.fileExists(atPath: $0.effectiveWorktreePath) || Git.removalPending($0.effectiveWorktreePath))
        }
        // Missing only with the parent's: a folder gone for another reason can't be recreated.
        let inherited = candidates.filter { child in
          !child.isWorktree && !fm.fileExists(atPath: child.cwd)
            && gone.contains { $0.projectID == child.projectID && Git.path(child.cwd, isInside: $0.effectiveWorktreePath) }
        }
        return Set((gone + inherited).map(\.id))
      }.value
      // A removal or recreation that finished meanwhile knows better than this scan.
      guard epoch == worktreeEpoch else { return }
      let settled = missing.subtracting(worktreeWork).union(missingWorktrees.intersection(worktreeWork))
      if settled != missingWorktrees { missingWorktrees = settled }
    }
  }

  /// Refuses while an agent in the checkout is mid-turn: it would lose what it is writing.
  func removeWorktree(for thread: ThreadInfo) {
    guard let release = worktreeRelease(for: thread) else { return }
    if let busy = release.users.first(where: { existingSession($0.id)?.isBusy == true }) {
      return noteWorktreeInUse(release, by: busy.title, thread: thread)
    }
    removeWorktree(release, quiet: false, requireIdle: true)
  }

  private func noteWorktreeInUse(_ release: WorktreeRelease, by user: String, thread: ThreadInfo) {
    postNotification(
      .error, "Kept worktree for “\(release.owner.title)”",
      "“\(user)” is still working in it. Stop it or wait for it to finish, then remove the worktree.", thread: thread)
  }

  /// Stops everything running in the checkout, then removes it. `quiet` (archiving) reports only a
  /// failure. `archiveRoot` is the thread being archived: restoring it before the checkout is
  /// removed calls the removal off. `requireIdle` asks the session host to refuse, stopping
  /// nothing, if any session (even one with no GUI mirror) is mid-turn or starting.
  ///
  /// Terminals and Terminal UI state are only stopped here, and forgotten in `worktreeRemoved` once
  /// the folder is really gone: a refused removal leaves them in place, with new shells.
  func removeWorktree(
    _ release: WorktreeRelease, quiet: Bool, archiveRoot: UUID? = nil, requireIdle: Bool = false
  ) {
    let ids = Set(release.users.map(\.id))
    guard worktreeWork.isDisjoint(with: ids) else { return }
    if let reason = unsavedWorktreeMessage(release.root) {
      return postNotification(.error, "Kept worktree for “\(release.owner.title)”", reason, thread: release.owner)
    }
    worktreeWork.formUnion(ids)
    TerminalTabStore.shared.cancelRestores(in: release.root, threads: ids)
    if let archiveRoot { archivesUnderWay[archiveRoot, default: (0, [])].steps += 1 }
    Task {
      let path = release.root
      let repo = archiveRoot != nil && release.owner.isSubagent ? project(for: release.owner)?.path : nil
      let refusal = await Task.detached(priority: .utility) { () -> String? in
        if Git.removalPending(path) { return "Worktree removal is unfinished. Check Worktrees for recovery options." }
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        if let repo, !Git.isSubagentCheckout(repo: repo, thread: release.owner) {
          return "This isn’t the worktree Walrus made for the subagent any more."
        }
        if case .failure(let error) = Git.previewWorktreeRemoval(path) { return error.message }
        return nil
      }.value
      if let archiveRoot, !archiveStillReleases(release, root: archiveRoot) {
        worktreeWork.subtract(ids)
        return archiveStepDone(archiveRoot)
      }
      if let reason = refusal ?? unsavedWorktreeMessage(path) {
        worktreeRemoved(release, .failure(GitError(reason)), quiet: quiet)
        return archiveStepDone(archiveRoot)
      }
      stopForWorktreeRemoval(release, ids: ids, quiet: quiet, archiveRoot: archiveRoot, requireIdle: requireIdle)
    }
  }

  private func stopForWorktreeRemoval(
    _ release: WorktreeRelease, ids: Set<UUID>, quiet: Bool, archiveRoot: UUID?, requireIdle: Bool
  ) {
    languageServers.stop(in: release.owner.effectiveWorktreePath)
    if let sessionHost {
      Task {
        switch await sessionHost.prepareWorktreeRemoval(ids: ids, requireIdle: requireIdle) {
        case .busy(let busyID):
          worktreeWork.subtract(ids)
          archiveStepDone(archiveRoot)
          let name = release.users.first(where: { $0.id == busyID })?.title
            ?? threadInfo(for: busyID)?.title ?? "Another thread"
          return noteWorktreeInUse(release, by: name, thread: release.owner)
        case .unsupported:
          for user in release.users {
            existingSession(user.id)?.shutdown()
            sessionHost.cancelSubagentSpawns(user.id)
          }
        case .ready:
          break
        }
        if let archiveRoot, !archiveStillReleases(release, root: archiveRoot) {
          worktreeWork.subtract(ids)
          return archiveStepDone(archiveRoot)
        }
        finishWorktreeRemoval(release, ids: ids, quiet: quiet, archiveRoot: archiveRoot, waitedOnHost: true)
      }
      return
    }
    for user in release.users {
      existingSession(user.id)?.shutdown()
      subagentCoordinator.dropPendingSpawns(of: user.id)
    }
    finishWorktreeRemoval(release, ids: ids, quiet: quiet, archiveRoot: archiveRoot, waitedOnHost: false)
  }

  private func finishWorktreeRemoval(
    _ release: WorktreeRelease, ids: Set<UUID>, quiet: Bool, archiveRoot: UUID?, waitedOnHost: Bool
  ) {
    var terminalNames: Set<String> = []
    var tabPrefixes: [String] = []
    for user in release.users {
      let tui = OpenInTerminal.sessionName(user)
      // A Terminal UI that already launched has sent its first prompt: a remount must not send it
      // again, whatever the removal's outcome. One still waiting to launch keeps it.
      if TerminalCache.shared.states[tui] != nil || TerminalCache.shared.ended.contains(tui) {
        OpenInTerminal.forgetInitialPrompt(user.id)
      }
      guard !Snapshots.isIsolatedRun else { continue }
      // A shell in a removed folder keeps its files open. The TUI's surface goes first, so its end
      // doesn't read as leaving Terminal UI; the panel's tabs stay stored until the removal
      // succeeds.
      TerminalCache.shared.remove(tui)
      terminalNames.formUnion(terminalSessionNames(of: user))
      tabPrefixes.append(terminalSessionName(user) + "-")
    }
    if !Snapshots.isIsolatedRun {
      terminalNames.formUnion(companionTerminals(of: ids).map { ScratchWindows.sessionName($0.id) })
    }
    let root = release.root
    // Archiving removes a subagent's worktree without naming it: check it is still that one.
    let repo = archiveRoot != nil && release.owner.isSubagent ? project(for: release.owner)?.path : nil
    Task.detached { [weak self, terminalNames, tabPrefixes] in
      await WorktreeSetupRuns.cancelAndWait(ids)
      if !waitedOnHost { await self?.subagentCoordinator.waitForWorktreeRemovals(for: ids) }
      Self.endTerminals(terminalNames, prefixes: tabPrefixes, in: [root])
      // A subagent's branch goes with an archived chat when nothing on it would be lost. Done
      // before the thread is reported idle, so a recreate can't meet it half way.
      func cleanUpBranch() async {
        if let archiveRoot { await self?.cleanUpBranch(of: release, root: archiveRoot) }
      }
      // Already gone is the result asked for. Checked here, off the main thread.
      if Git.removalPending(root) {
        await self?.worktreeRemoved(release, .failure(GitError("Worktree removal is already in progress or needs recovery.")), quiet: quiet)
        await self?.archiveStepDone(archiveRoot)
        return
      }
      guard FileManager.default.fileExists(atPath: root) else {
        await cleanUpBranch()
        await self?.worktreeRemoved(release, .success(nil), quiet: quiet)
        await self?.archiveStepDone(archiveRoot)
        return
      }
      // The agents were only told to stop, and an older host may run one this window never opened.
      // Nothing is removed while anything runs there: a late write would leave files in the way.
      await self?.waitForLanguageServers(in: root)
      let result: Result<String?, GitError>
      if let running = await self?.clearLeftovers(in: root, name: release.owner.title, ask: !quiet) {
        result = .failure(GitError("\(running) Choose Remove Worktree… to stop it and try again."))
      } else if let archiveRoot, await self?.archiveStillReleases(release, root: archiveRoot) != true {
        // Restored while its agents were stopping. Nothing was removed, so nothing is said.
        await self?.worktreeWorkEnded(ids)
        await self?.archiveStepDone(archiveRoot)
        return
      } else if let repo, !Git.isSubagentCheckout(repo: repo, thread: release.owner) {
        // Nobody named this folder, so a worktree that took its place is left alone.
        result = .failure(GitError("This worktree isn’t the one Walrus made for the subagent any more."))
      } else if let reason = await self?.unsavedWorktreeMessage(root) {
        result = .failure(GitError(reason))
      } else {
        result = Git.removeWorktreeKeepingThreads(path: root)
        if case .success = result { await cleanUpBranch() }
      }
      await self?.worktreeRemoved(release, result, quiet: quiet)
      await self?.archiveStepDone(archiveRoot)
    }
  }

  /// Waits for stopped agents to exit. An agent can leave a server or script running that no window
  /// shows, so the user is offered to stop whatever is left. Without `ask` (archiving) it is only
  /// named. Nil once nothing runs in the checkout, otherwise why it must stay.
  func clearLeftovers(in root: String, name: String, ask: Bool) async -> String? {
    let remaining = await Task.detached { await CheckoutProcesses.remaining(in: root) }.value
    guard case .some(let running) = remaining, ask, !Snapshots.isIsolatedRun else {
      return CheckoutProcesses.message(for: remaining)
    }
    let left = await Task.detached { CheckoutProcesses.leftovers(running) }.value
    if !left.isEmpty {
      let lines = left.prefix(5).map { process in
        let args = process.arguments
        return "\(args.count > 160 ? args.prefix(160) + "…" : args) (\(process.pid))"
      }
      let alert = NSAlert(
        "Stop what is still running in “\(name)”?",
        "The worktree can’t be removed while \(left.count == 1 ? "this process runs" : "these processes run") in it. "
          + "Anything not saved there is lost.\n\n" + lines.joined(separator: "\n")
          + (left.count > 5 ? "\nand \(left.count - 5) more" : ""))
      guard await confirmCleanup(alert, button: "Stop and Remove") else {
        return CheckoutProcesses.message(for: remaining)
      }
    }
    return await Task.detached { await CheckoutProcesses.stop(left, in: root) }.value
  }

  /// `SubagentHost` and `SessionHostClient`: an agent used `finish_agent_worktree remove`.
  /// Refreshes the missing set and announces any recovery branch holding uncommitted work.
  func noteWorktreeRemoved(_ notice: WorktreeRemovedNotice) {
    worktreeEpoch += 1
    worktreeChanges.refresh(notice.thread.projectID)
    projectSkills.refresh()  // shows skill files the removal saved
    languageServers.stop(in: notice.thread.effectiveWorktreePath)
    refreshMissingWorktrees()
    forgetCheckouts(removed: notice.thread.effectiveWorktreePath)
    guard let saved = notice.savedBranch else { return }
    let owner = threadInfo(for: notice.thread.id) ?? notice.thread
    let kept = owner.branch.map { "Branch “\($0)” is kept. " } ?? ""
    postNotification(
      .finished, "Removed worktree for “\(owner.title)”",
      kept + "Uncommitted changes were saved to branch \(saved) and are put back with the worktree. "
        + "The thread and its transcript stay; use Recreate Worktree to continue it.",
      thread: owner)
  }

  /// By `WorktreeRelease.onArchive`'s rule: `root` is still archived, and every thread using the
  /// checkout is in its subtree, archived or gone.
  private func archiveStillReleases(_ release: WorktreeRelease, root: UUID) -> Bool {
    guard threadInfo(for: root)?.archived != false else { return false }
    let leaving = Set(ThreadInfo.subtree(rootedAt: root, in: threads).map(\.id))
    return release.users.allSatisfy { leaving.contains($0.id) || threadInfo(for: $0.id)?.archived != false }
  }

  /// Nil when the thread was restored meanwhile, or isn't a subagent.
  private func branchCleanup(for release: WorktreeRelease, root: UUID) -> (repo: String, landedIn: [String])? {
    guard release.owner.isSubagent, !Git.removalPending(release.root), archiveStillReleases(release, root: root),
      let project = project(for: release.owner)
    else { return nil }
    return (project.path, release.owner.ancestorBranches(in: threads))
  }

  /// For subagents' worktrees removed earlier, whose branches were kept.
  private func cleanUpBranches(of releases: [WorktreeRelease], root: UUID) {
    let jobs = releases.filter { $0.owner.isSubagent && worktreeWork.isDisjoint(with: $0.users.map(\.id)) }
    guard !jobs.isEmpty else { return }
    // Held like a removal, so the worktree isn't recreated while its branch is examined.
    let ids = Set(jobs.flatMap(\.users).map(\.id))
    worktreeWork.formUnion(ids)
    archivesUnderWay[root, default: (0, [])].steps += 1
    Task.detached(priority: .utility) { [weak self] in
      for release in jobs { await self?.cleanUpBranch(of: release, root: root) }
      await self?.worktreeWorkEnded(ids)
      await self?.archiveStepDone(root)
    }
  }

  /// Off the main actor except for the bookkeeping around the Git call.
  private nonisolated func cleanUpBranch(of release: WorktreeRelease, root: UUID) async {
    guard let job = await branchCleanup(for: release, root: root) else { return }
    let outcome = Git.cleanUpSubagentBranch(
      repo: job.repo, thread: release.owner, landedIn: job.landedIn, requireNote: true)
    if case .kept = outcome, let branch = release.owner.branch { await noteKeptBranch(branch, archivedWith: root) }
  }

  private func noteKeptBranch(_ branch: String, archivedWith root: UUID) {
    archivesUnderWay[root]?.kept.append(branch)
  }

  /// One worktree (or batch of leftover branches) of an archived chat is dealt with. After the
  /// last, say once which subagent work never landed: the archived chat still leads to it.
  private func archiveStepDone(_ root: UUID?) {
    guard let root, var archive = archivesUnderWay[root] else { return }
    archive.steps -= 1
    archivesUnderWay[root] = archive.steps > 0 ? archive : nil
    guard archive.steps <= 0, !archive.kept.isEmpty, let chat = threadInfo(for: root), chat.archived else { return }
    var seen: Set<String> = []  // archived again before the first time had finished
    postNotification(
      .finished, "Unmerged subagent work in “\(chat.title)”",
      "Kept \(UnmergedSubagentWork.branchList(archive.kept.filter { seen.insert($0).inserted })). Restore the chat to merge it.",
      thread: chat)
  }

  /// Subagent work that deleting these threads would leave on branches nothing in Walrus names. Nil
  /// when git took too long: a confirmation can't wait on a slow disk.
  func unmergedSubagentWork(deleting ids: [UUID]) async -> [UnmergedSubagentWork]? {
    guard !Snapshots.isIsolatedRun, !DemoData.isEnabled else { return [] }
    // Children first, as `deleteThreads` goes.
    let doomed = ThreadDeletion(deletingThreads: ids, from: threads, projects: projects).worktrees()
      .filter(\.isSubagent).reversed()
    guard !doomed.isEmpty else { return [] }
    let landedIn = Dictionary(
      doomed.map { ($0.id, $0.ancestorBranches(in: threads)) }, uniquingKeysWith: { first, _ in first })
    let byRepo = projects.compactMap { project in
      let own = doomed.filter { $0.projectID == project.id }
      return own.isEmpty ? nil : (project.path, own)
    }
    return await withCheckedContinuation { reply in
      let once = FirstAnswer(reply)
      Task.detached {
        var found: [UnmergedSubagentWork] = []
        for (repo, threads) in byRepo {
          guard let work = Git.unmergedSubagentWork(repo: repo, threads: threads, landedIn: landedIn) else {
            return once.give(nil)
          }
          found += work
        }
        once.give(found)
      }
      Task.detached {
        try? await Task.sleep(for: .seconds(3))
        once.give(nil)
      }
    }
  }

  private func worktreeWorkEnded(_ ids: Set<UUID>) { worktreeWork.subtract(ids) }

  func worktreeRemoved(_ release: WorktreeRelease, _ result: Result<String?, GitError>, quiet: Bool) {
    let ids = Set(release.users.map(\.id))
    worktreeWork.subtract(ids)
    worktreeEpoch += 1
    for project in Set(release.users.map(\.projectID)) { worktreeChanges.refresh(project) }
    let owner = release.owner
    switch result {
    case .success(let saved):
      projectSkills.refresh()  // shows skill files the removal saved
      missingWorktrees.formUnion(ids.filter { threadInfo(for: $0) != nil })
      forgetTerminals(of: release)
      forgetCheckouts(removed: owner.effectiveWorktreePath)
      // Archiving is silent about a clean or missing checkout, but always names saved work.
      guard !quiet || saved != nil else { return }
      // Archiving may just have cleaned up a subagent's branch.
      let kept = (quiet ? owner.keptBranch : owner.branch).map { "Branch “\($0)” is kept. " } ?? ""
      let work = saved.map { "Uncommitted changes were saved to branch \($0) and are put back with the worktree. " } ?? ""
      postNotification(
        .finished, "Removed worktree for “\(owner.title)”",
        kept + work + "The thread and its transcript stay; use Recreate Worktree to continue it.", thread: owner)
    case .failure(let error):
      retryWorktreeRecovery()
      refreshMissingWorktrees()
      postNotification(
        .error, "Removal needs attention for “\(owner.title)”", "\(release.root)\n\(error.message)", thread: owner)
    }
  }

  func terminalSessionName(_ thread: ThreadInfo) -> String { Tmux.threadSessionName(thread.id) }

  /// The tmux sessions of the panel's tabs and the agent's Terminal UI.
  func terminalSessionNames(of thread: ThreadInfo) -> [String] {
    [terminalSessionName(thread), OpenInTerminal.sessionName(thread)]
      + TerminalTabStore.shared.sessionNames(for: .thread(thread.id))
  }

  /// Terminals opened beside these chats (⌘T).
  func companionTerminals(of threads: Set<UUID>) -> [ScratchEntry] {
    ScratchStore.shared.entries.filter { $0.item.isTerminal && $0.ownerThread.map(threads.contains) == true }
  }

  /// Also ends every session starting with one of `prefixes`, and folder sessions under `roots`,
  /// which may have been opened while no chat worked there. Not on the main thread.
  nonisolated static func endTerminals(_ names: Set<String>, prefixes: [String], in roots: Set<String>) {
    var names = names
    if !prefixes.isEmpty {
      names.formUnion(Tmux.sessions().filter { name in prefixes.contains(where: name.hasPrefix) })
    }
    for root in roots { names.formUnion(Tmux.folderSessions(in: root)) }
    for name in names { Tmux.kill(name) }
  }

  /// A checkout picked by hand keeps the files and terminal panel on it. This one is going.
  func unpinCheckouts(in root: String) {
    for dock in markdownDocks.values where dock.checkout.map({ Git.path($0, isInside: root) }) == true {
      dock.checkout = nil
    }
  }

  /// Their tmux sessions were already killed; a recreated worktree starts fresh.
  private func forgetTerminals(of release: WorktreeRelease) {
    for user in release.users {
      OpenInTerminal.forgetTUIState(user.id)
      // The tabs first: a restore under way must not mount a surface again.
      let names = [terminalSessionName(user), OpenInTerminal.sessionName(user)]
        + TerminalTabStore.shared.removeAll(for: .thread(user.id))
      for name in names { TerminalCache.shared.remove(name) }
    }
    for entry in companionTerminals(of: Set(release.users.map(\.id))) { discardScratch(entry) }
  }

  /// Frees the thread's worktree (Settings › General) unless a thread still in the list uses it.
  /// Whether the folder exists is checked by the removal itself, off the main thread.
  func removeWorktreesOnArchive(of root: UUID) {
    // A sample thread's folder was never there, and must not read as removed.
    guard config.archiveRemovesWorktree, !DemoData.isEnabled else { return }
    let releases = WorktreeRelease.onArchive(of: root, in: threads, projects: projects)
      .filter { isManagedWorktree($0.owner) }
    for release in releases where !missingWorktrees.contains(release.owner.id) {
      removeWorktree(release, quiet: true, archiveRoot: root)
    }
    cleanUpBranches(of: releases.filter { missingWorktrees.contains($0.owner.id) }, root: root)
  }

  /// Checks the branch out again where it was, puts back the uncommitted work saved at removal, and
  /// runs the project's worktree setup. The thread reconnects once the folder is back.
  func recreateWorktree(for thread: ThreadInfo) {
    if refusesRemote(isRemote(thread)) { return }
    guard let owner = worktreeOwner(of: thread), let project = project(for: owner) else {
      return postNotification(
        .error, "Couldn’t recreate the worktree for “\(thread.title)”",
        "Walrus has no record of a worktree for \(thread.cwd).", thread: thread)
    }
    guard !worktreeWork.contains(owner.id) else { return }
    let root = owner.effectiveWorktreePath
    let branch = owner.branch
    let ids = Set((WorktreeRelease(thread: owner, in: threads, projects: projects)?.users ?? [owner]).map(\.id))
      .union([thread.id])
    worktreeWork.formUnion(ids)
    // A checkout lost outside Walrus may still have a panel lookup in flight.
    TerminalTabStore.shared.cancelRestores(in: root, threads: ids)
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
        // A new checkout, so it gets setup (withheld inside for a fork pull request's thread).
        let folder = FreshWorktrees.claimedFolder(token, at: root)
        if let current = threadInfo(for: owner.id) { runWorktreeSetup(for: current, claimedFolder: folder) }
        var notes: [String] = []
        if info.recreatedBranch, let branch { notes.append("Branch “\(branch)” had been deleted and was created again at its last commit.") }
        if !info.unrestored.isEmpty {
          notes.append(Git.unrestoredMessage(info.unrestored, branch: info.recoveryBranch, commit: info.savedCommit))
        } else if let recovery = info.recoveryBranch {
          if info.restoredChanges {
            notes.append("Your uncommitted changes are back. A copy is also kept on branch \(recovery).")
          } else if info.restoreFailed {
            notes.append("Walrus couldn’t apply the saved uncommitted changes cleanly. They are still on branch \(recovery).")
          } else {
            notes.append("The worktree came back on a different commit than it was removed at, so what was saved then was not applied. It is on branch \(recovery).")
          }
        }
        if info.unrestored.isEmpty, info.restoreFailed, info.recoveryBranch == nil, let commit = info.savedCommit {
          notes.append("Files there changed since, so the saved changes were not put back. They are in commit \(commit).")
        }
        if let lock = info.leftoverLock { notes.append(Git.lockMessage(lock)) }
        if !info.keptFolders.isEmpty { notes.append(Git.keptMessage(info.keptFolders)) }
        if let error = info.hookError { notes.append("The repository’s post-checkout hook failed: \(error)") }
        if !info.earlierBranches.isEmpty {
          notes.append("Changes saved before that were never put back. They are on \(info.earlierBranches.joined(separator: ", ")).")
        }
        guard !notes.isEmpty else { return }
        postNotification(
          .finished, "Recreated worktree for “\(owner.title)”", notes.joined(separator: " "), thread: owner)
      case .failure(let error):
        postNotification(
          .error, "Couldn’t recreate the worktree for “\(owner.title)”", "\(root)\n\(error.message)", thread: owner)
      }
    }
  }
}

/// Resumes a continuation with whichever answer comes first.
private final class FirstAnswer<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var reply: CheckedContinuation<Value?, Never>?
  init(_ reply: CheckedContinuation<Value?, Never>) { self.reply = reply }
  func give(_ value: Value?) {
    lock.lock()
    let waiting = reply
    reply = nil
    lock.unlock()
    waiting?.resume(returning: value)
  }
}
