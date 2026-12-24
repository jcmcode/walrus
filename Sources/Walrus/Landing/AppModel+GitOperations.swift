import AppKit
import WalrusCore

/// A Git operation waiting for the user's review. One sheet, whoever asked: the branch graph,
/// the palette or a branch label.
struct GitOperationRequest: Identifiable, Equatable {
  let id = UUID()
  let project: UUID
  /// The folder the user was looking at.
  let cwd: String
  let operation: GitOperation
}

/// What the last operation did, shown over the graph until it is dismissed or replaced.
struct GitOperationOutcome: Identifiable {
  let id = UUID()
  let project: UUID
  let plan: GitOperationPlan
  let result: GitOperationResult
  /// Where the Branch view of the chats in that folder starts now, and what undo puts back.
  var reviewStarts: [ReviewStartEdit] = []
}

enum GitOperationRunResult {
  case done
  /// Nothing ran because something moved. The sheet shows this new plan and asks again.
  case changed(GitOperationPlan)
  case failed(String)
}

/// Folders resolved through symlinks for the review sheet, which asks on every redraw: that
/// reads the disk for every chat. Running an operation always resolves afresh.
@MainActor private var resolvedFolders: [String: String] = [:]

@MainActor private func remembered(_ path: String) -> String {
  if let known = resolvedFolders[path] { return known }
  let resolved = Git.checkoutKey(path)
  resolvedFolders[path] = resolved
  return resolved
}

extension AppModel {
  /// Previews and checks share the user's Mac: only `GitOperationsLiveCheck`, in its own
  /// throwaway repository, may change one.
  private var canRunGitOperations: Bool { !Snapshots.isIsolatedRun || GitOperationsLiveCheck.isRunning }

  /// Opens the review sheet. `cwd` is the folder being looked at.
  func reviewGitOperation(_ operation: GitOperation, project: UUID, cwd: String) {
    resolvedFolders = [:]
    // A chat's own worktree goes with its agents, terminals and "recreate" promise, which that
    // confirmation handles.
    if case .removeWorktree(let path) = operation {
      let root = Git.checkoutKey(path)
      let owners = threads.filter { $0.isWorktree && Git.checkoutKey($0.effectiveWorktreePath) == root }
      if let owner = owners.sorted(by: { !$0.isSubagent && $1.isSubagent }).first(where: { worktreeRelease(for: $0) != nil }) {
        worktreeRemovalRequest = owner.id
        return
      }
    }
    gitOperationRequest = GitOperationRequest(project: project, cwd: cwd, operation: operation)
  }

  // MARK: - What the sheet asks

  /// Chats whose files the plan changes.
  func gitOperationChats(_ plan: GitOperationPlan) -> [ThreadInfo] {
    gitOperationUsers(plan, resolve: remembered).filter { !$0.isHidden && !$0.archived }
  }

  /// Why Walrus itself won't run the plan now (an agent is working there, and so on).
  func gitOperationBlocker(_ plan: GitOperationPlan) -> String? {
    gitOperationBlocker(plan, resolve: remembered)
  }

  /// Unsaved editor files the run will save first.
  func gitOperationUnsaved(_ plan: GitOperationPlan) -> [String] {
    needsCleanFolder(plan) ? [] : unsavedDocuments(plan).map(\.title)
  }

  /// Saving first would only dirty the folder and stop the very operation it was for.
  private func needsCleanFolder(_ plan: GitOperationPlan) -> Bool {
    switch plan.operation {
    case .merge, .rebase: true
    default: false
    }
  }

  private func unsavedBlocker(_ plan: GitOperationPlan) -> String? {
    let titles = needsCleanFolder(plan) ? unsavedDocuments(plan).map(\.title) : []
    guard let first = titles.first else { return nil }
    let what = titles.count == 1 ? "\(first) has" : "\(first) and \(titles.count - 1) more have"
    return what + " unsaved edits. Save and commit them, or undo them, first."
  }

  /// What Walrus does besides Git: a new worktree gets an idle chat and the project's setup.
  func gitOperationNote(_ request: GitOperationRequest) -> String? {
    guard case .newWorktree(let branch, _) = request.operation else { return nil }
    let start = "Walrus adds an idle chat for this folder. No agent starts."
    if withholdsSetup(branch: branch, source: request.cwd) {
      return start + " Project setup is skipped because this work comes from a fork."
    }
    guard let setup = worktreeSetup(forProject: request.project)?.setup.normalized else { return start }
    var steps: [String] = []
    if !setup.copy.isEmpty { steps.append("copies " + setup.copy.joined(separator: ", ")) }
    if let command = setup.command { steps.append("runs " + command) }
    return steps.isEmpty ? start : start + " Project setup " + steps.joined(separator: " and ") + "."
  }

  private func gitOperationUsers(
    _ plan: GitOperationPlan, resolve: (String) -> String = Git.checkoutKey
  ) -> [ThreadInfo] {
    // A worktree of its own takes nothing from the folders that exist.
    if case .newWorktree = plan.operation { return [] }
    return checkoutUsers(of: affectedFolder(plan), resolve: resolve)
  }

  /// The folder whose files change. A folder is removed from another one's Git.
  private func affectedFolder(_ plan: GitOperationPlan) -> String {
    if case .removeWorktree(let path) = plan.operation { return path }
    return plan.checkout
  }

  /// `checkoutUsers`, without chats whose own worktree merely sits inside this folder: their
  /// files belong to another checkout.
  private func checkoutUsers(of checkout: String, resolve: (String) -> String = Git.checkoutKey) -> [ThreadInfo] {
    let root = resolve(checkout)
    return threads.filter { thread in
      guard WorktreeRelease.uses(thread, root: root, resolve: resolve) else { return false }
      guard thread.isWorktree else { return true }
      let own = resolve(thread.effectiveWorktreePath)
      return !own.hasPrefix(root + "/") || !(resolve(thread.cwd) + "/").hasPrefix(own + "/")
    }
  }

  private func gitOperationBlocker(
    _ plan: GitOperationPlan, resolve: (String) -> String = Git.checkoutKey, holding: Bool = false
  ) -> String? {
    let users = gitOperationUsers(plan, resolve: resolve)
    let busy = "Wait for the current Git operation to finish."
    // Push, pull and fetch from the window's rail.
    if let git = ChromeGitMonitor.shown, git.busy != nil, let cwd = git.cwd, Git.path(cwd, isInside: plan.checkout) {
      return busy
    }
    switch plan.operation {
    case .newWorktree:
      if switchingCheckout != nil && !holding { return busy }
      if let id = gitOperationRequest?.project, let project = projects.first(where: { $0.id == id }),
        preferredAgent(for: project).isEmpty
      { return "Set up a chat agent in Settings first. The new folder gets a chat of its own." }
      return nil
    case .removeWorktree(let path):
      if let reason = unsavedWorktreeMessage(path) { return reason }
      if let project = projects.first(where: { Git.path($0.path, isInside: path) }) {
        return "This folder is open as the project “\(project.name)”. Remove the project from Walrus first."
      }
      // One of them would be left pointing at nothing.
      if let user = WorktreeRelease.firstUser(of: path, in: threads, resolve: resolve) {
        return "“\(user.title)” works in this folder. Remove its worktree from the chat’s menu, or delete the chat."
      }
      return checkoutBlocker(path, users: users, before: "removing this folder", holding: holding)
    case .merge:
      return checkoutBlocker(plan.checkout, users: users, before: "merging", holding: holding) ?? unsavedBlocker(plan)
    case .rebase:
      return checkoutBlocker(plan.checkout, users: users, before: "rebasing", holding: holding) ?? unsavedBlocker(plan)
    case .switchBranch, .checkoutCommit, .newBranch:
      return checkoutBlocker(plan.checkout, users: users, holding: holding)
        ?? worktreeOwnerBlocker(plan.checkout, users: users)
    }
  }

  private func unsavedDocuments(_ plan: GitOperationPlan) -> [MarkdownDocument] {
    if case .newWorktree = plan.operation { return [] }
    if case .removeWorktree = plan.operation { return [] }
    return checkoutDocuments(affectedFolder(plan)).filter(\.isDirty)
  }

  // MARK: - Running

  func runGitOperation(_ plan: GitOperationPlan, request: GitOperationRequest) async -> GitOperationRunResult {
    guard canRunGitOperations else { return .failed("Git operations don’t run in a preview.") }
    guard let project = projects.first(where: { $0.id == request.project }) else {
      return .failed("The project was removed from Walrus.")
    }
    let operation = plan.operation, cwd = request.cwd
    if let reason = gitOperationBlocker(plan, resolve: Git.checkoutKey) { return .failed(reason) }
    if let reason = await save(unsavedDocuments(plan)) { return .failed(reason) }
    // Saving can wait on a question. An agent may have started, or more been typed, since.
    if let reason = gitOperationBlocker(plan, resolve: Git.checkoutKey) { return .failed(reason) }
    guard unsavedDocuments(plan).isEmpty else { return .failed("More was typed in the editor. Nothing ran. Try again.") }

    if case .newWorktree = operation { switchingCheckout = cwd } else { switchingCheckout = affectedFolder(plan) }
    defer { switchingCheckout = nil }
    let root = config.worktreeRoot
    let replan = {
      await Task.detached(priority: .userInitiated) {
        Git.planOperation(operation, cwd: cwd, repo: project.path, worktreeRoot: root)
      }.value
    }
    let fresh = await replan()
    // Saving the editor's files can also have made the folder dirty: the new plan says so.
    guard fresh == plan else { return .changed(fresh) }
    guard plan.canRun else {
      return .failed(plan.blocker?.message ?? "These branches conflict. Resolve that first.")
    }
    /// Planning and waiting take a moment, in which an agent can start or more be typed.
    func stillClear() -> String? {
      gitOperationBlocker(plan, resolve: Git.checkoutKey, holding: true)
        ?? (unsavedDocuments(plan).isEmpty ? nil : "More was typed in the editor. Nothing ran. Try again.")
    }
    if let reason = stillClear() { return .failed(reason) }

    if case .removeWorktree(let path) = operation {
      languageServers.stop(in: path)
      // Its own terminals, opened while no chat worked there, would keep it from going. Only
      // those at a prompt: something running in one refuses the removal below, by name.
      await Task.detached {
        for name in Tmux.folderSessions(in: path) where Tmux.foregroundCommand(name).map(Tmux.isShell) == true {
          Tmux.kill(name)
        }
      }.value
      await waitForLanguageServers(in: path)
      if let running = await CheckoutProcesses.waitUntilEmpty(path) { return .failed(running) }
      if let reason = stillClear() { return .failed(reason) }
    }
    let agent = preferredAgent(for: project)
    var withheld = false
    if case .newWorktree(let branch, let start) = operation {
      withheld = withholdsSetup(branch: branch, source: cwd)
      let forks = threads.filter(isWorktreeSetupWithheld).compactMap(\.branch)
      if !withheld, !forks.isEmpty {
        let commit = start ?? GitBranchName(branch).fullRef
        withheld = await Task.detached(priority: .userInitiated) {
          Set(forks).contains { Git.sharesUnlandedWork(cwd, commit: commit, with: $0) }
        }.value
      }
    }

    var changed = plan.checkout
    if case .removeWorktree(let path) = operation, Git.path(changed, isInside: path) { changed = project.path }
    let folders = projects.map(\.path)
    let result = await Task.detached(priority: .userInitiated) {
      Git.runOperation(plan, repo: project.path, root: root, projects: folders)
    }.value
    switch result {
    case .failure(.changed):
      return .changed(await replan())
    case .failure(.failed(let message)):
      if case .removeWorktree = operation { retryWorktreeRecovery() }
      refreshAfterGitOperation(in: changed)
      return .failed(message)
    case .success(var done):
      let starts = ReviewStartEdit.edits(after: plan, threads: threads)
      moveReviewStarts(starts, undo: false)
      switch operation {
      case .removeWorktree(let path): folderRemoved(path)
      case .newWorktree(let branch, _):
        if let made = done.worktree,
          let warning = adoptWorktree(made, branch: branch, request: request, project: project, agent: agent, withheld: withheld)
        { done.warning = [done.warning, warning].compactMap { $0 }.joined(separator: " ") }
      default: break
      }
      gitOperationOutcome = GitOperationOutcome(project: project.id, plan: plan, result: done, reviewStarts: starts)
      // The graph shows this over the commits, with Undo. Asked for from elsewhere, say it there.
      if gitGraphProject != project.id {
        ChromeGitMonitor.shown?.show(
          done.warning ?? done.message + (done.undo == nil ? "" : " Undo is in the branch graph (⇧⌘Y)."),
          isError: done.warning != nil)
      }
      refreshAfterGitOperation(in: changed)
      return .done
    }
  }

  /// Undo what `gitOperationOutcome` did. Returns why not, or nil when it worked.
  func undoGitOperation() async -> String? {
    guard canRunGitOperations else { return "Git operations don’t run in a preview." }
    guard let outcome = gitOperationOutcome, let undo = outcome.result.undo else { return "There is nothing to undo." }
    func blocker(holding: Bool = false) -> String? {
      let users = checkoutUsers(of: undo.checkout)
      let reason = checkoutBlocker(undo.checkout, users: users, before: "undoing", holding: holding)
      guard reason == nil, case .switchBack = undo.kind else { return reason }
      return worktreeOwnerBlocker(undo.checkout, users: users)
    }
    func unsaved() -> [MarkdownDocument] { checkoutDocuments(undo.checkout).filter(\.isDirty) }
    if let reason = blocker() { return reason }
    if let reason = await save(unsaved()) { return reason }
    if let reason = blocker() { return reason }
    guard unsaved().isEmpty else { return "More was typed in the editor. Nothing was undone. Try again." }
    guard gitOperationOutcome?.id == outcome.id else { return "Another Git operation ran since." }
    switchingCheckout = undo.checkout
    defer { switchingCheckout = nil }
    let failure = await Task.detached(priority: .userInitiated) { () -> String? in
      if let reason = Git.undoBlocker(undo) { return reason }
      if case .failure(let error) = Git.undoOperation(undo) { return error.message }
      return nil
    }.value
    if failure == nil {
      moveReviewStarts(outcome.reviewStarts, undo: true)
      if gitOperationOutcome?.id == outcome.id { gitOperationOutcome = nil }
    }
    refreshAfterGitOperation(in: undo.checkout)
    return failure
  }

  /// Saves through the editor's own check for a newer version on disk. Returns why it stopped.
  private func save(_ documents: [MarkdownDocument]) async -> String? {
    for document in documents {
      let saved = await withCheckedContinuation { done in
        MarkdownPanelActions.save(document, in: mainWindow) { done.resume(returning: $0) }
      }
      if !saved { return "“\(document.title)” wasn’t saved, so nothing ran." }
    }
    return nil
  }

  private func moveReviewStarts(_ edits: [ReviewStartEdit], undo: Bool) {
    for edit in edits {
      func change(_ thread: inout ThreadInfo) { if undo { edit.revert(&thread) } else { edit.apply(to: &thread) } }
      guard let i = threads.firstIndex(where: { $0.id == edit.thread }) else { continue }
      // An open Changes panel read its start when it appeared.
      let (old, new) = undo ? (edit.after.base, edit.before.base) : (edit.before.base, edit.after.base)
      let applies = threads[i].worktreeBaseSHA == old
      for (cwd, changes) in changeModels where applies && changes.pinnedBase == old && Git.path(cwd, isInside: threads[i].effectiveWorktreePath) {
        changes.pinnedBase = new
      }
      // A live session's copy, here or in the session host, is the one that lasts.
      if let session = existingSession(edit.thread) {
        session.updateThread(change)
      } else {
        change(&threads[i])
        persist()
      }
    }
  }

  private func refreshAfterGitOperation(in checkout: String) {
    for project in projects { worktreeChanges.refresh(project.id) }
    // The spelling of the folder that the views use, so they notice (`/tmp` is `/private/tmp`).
    let shown = workPlace.map(\.cwd).flatMap { Git.path($0, isInside: checkout) ? $0 : nil } ?? checkout
    refreshAfterSwitch(shown, root: checkout)
    // Other worktrees too: their Branch view compares with the branch that may have moved.
    for (cwd, changes) in changeModels where cwd != shown && changes.isOnScreen {
      Task { await changes.refresh(force: true) }
    }
    for cwd in fileIndex.keys where cwd != shown && Git.path(cwd, isInside: checkout) {
      Task { _ = await loadFileIndex(for: cwd, force: true) }
    }
    gitRevision = UUID()
  }

  // MARK: - Worktrees

  /// Someone else's code gets no setup in a folder made from it either.
  private func withholdsSetup(branch: String, source: String) -> Bool {
    shouldWithholdSetup(from: source, currentBranch: nil, targetBranch: branch) || threads.contains {
      isWorktreeSetupWithheld($0)
        && ($0.branch == branch || Git.path($0.cwd, isInside: source) || Git.path(source, isInside: $0.cwd))
    }
  }

  /// The idle chat that owns a new worktree, as `requestWorktree` makes it. Returns a warning
  /// when the folder was made but couldn't be set up.
  private func adoptWorktree(
    _ made: (path: String, start: String?, token: FreshWorktrees.Token?), branch: String,
    request: GitOperationRequest, project: Project, agent: String, withheld: Bool
  ) -> String? {
    guard projects.contains(where: {
      $0.id == project.id && $0.path == project.path && $0.worktreeSetup == project.worktreeSetup
    }) else { return "The project changed meanwhile, so the new folder has no chat and setup was skipped." }
    let thread = createThread(
      in: project, agent: agent, cwd: made.path, branch: branch, isWorktree: true, title: branch,
      worktreeBaseSHA: made.start, freshWorktree: withheld ? nil : made.token, select: false)
    if withheld {
      let skipped = claimWithheldWorktree(made.token, at: made.path, in: project)
      withholdWorktreeSetup(from: thread, skipped: skipped, why: .derived)
    }
    // Asked for from the branch graph, it stays there and draws the new folder.
    if gitGraphProject == nil, workPlace?.cwd == request.cwd, newThreadTarget?.id == project.id {
      chooseCheckout(made.path, from: request.cwd)
    }
    return nil
  }

  private func folderRemoved(_ path: String) {
    TerminalTabStore.shared.forgetFolders(in: path)
    for dock in markdownDocks.values where dock.checkout.map({ Git.path($0, isInside: path) }) == true {
      dock.checkout = nil
    }
    if let cwd = gitGraphCWD, Git.path(cwd, isInside: path) {
      gitGraphCWD = projects.first { $0.id == gitGraphProject }?.path
    }
    forgetCheckouts(removed: path)
  }

  // MARK: - Terminal

  /// Opens a new terminal in `cwd` with `command` typed and not run.
  func openTerminal(in cwd: String, typing command: String) {
    guard FileManager.default.fileExists(atPath: cwd) else {
      ChromeGitMonitor.shown?.show("That folder isn’t there anymore", isError: true)
      return
    }
    let name = ScratchWindows.sessionName(openTerminal(in: cwd))
    guard !Snapshots.isIsolatedRun else { return }  // no shell starts there, and the pasteboard is the user's
    Task {
      let typed = await Task.detached(priority: .userInitiated) { Tmux.type(command, into: name) }.value
      guard !typed else { return }
      NSPasteboard.copyText(command)
      ChromeGitMonitor.shown?.show("Couldn’t type the command, so it was copied", isError: true)
    }
  }

  // MARK: - Conflicts

  /// Chats that could resolve the conflicts: those working in the branch being changed.
  func conflictResolvers(_ plan: GitOperationPlan) -> [ThreadInfo] {
    guard let request = ConflictRequest(plan) else { return [] }
    let project = gitOperationRequest?.project ?? projects.first { remembered($0.path) == remembered(plan.checkout) }?.id
    let there = request.branch == plan.branch
      ? gitOperationUsers(plan, resolve: remembered)
      // Only a chat's own worktree is known to still be on its branch.
      : threads.filter { $0.projectID == project && $0.isWorktree && $0.branch == request.branch }
    return there
      .filter {
        !$0.archived && !$0.isHidden && !$0.isSubagent && $0.terminalHandoff != true && !worktreeUnavailable($0.id)
      }
      .sorted { $0.updated > $1.updated }
  }

  /// Puts a request to resolve the plan's conflicts in the chat's composer. Never sends it.
  func askAgentToResolve(_ plan: GitOperationPlan, thread: UUID) {
    guard let request = ConflictRequest(plan), let chat = threadInfo(for: thread) else { return }
    Task {
      // "In this checkout" has to be true: the folder can have changed branch since.
      let branch = await Task.detached(priority: .userInitiated) { Git.currentBranch(chat.cwd) }.value
      guard branch == request.branch else {
        return gitNotice("“\(chat.title)” is no longer on \(request.branch)", "Nothing was added to its message.")
      }
      gitOperationRequest = nil
      stageInComposer(request.text, thread: thread)
    }
  }

  // MARK: - Entry points

  /// Sidebar › "Merge Branch into Base…". The branch and its base are read off the main thread.
  func reviewMerge(of thread: ThreadInfo) {
    guard canMergeBranch(thread) else { return }
    reviewMerge(at: thread.effectiveWorktreePath, project: thread.projectID)
  }

  func reviewMerge(at cwd: String, project: UUID) {
    guard let reservation = reserveMerge(cwd) else { return }
    Task {
      defer { finishMerge(reservation) }
      let (branch, base) = await Task.detached(priority: .userInitiated) {
        (Git.currentBranch(cwd), Git.baseBranch(cwd))
      }.value
      guard let branch, let base, branch != base else {
        return gitNotice(
          "This chat’s branch can’t be merged",
          branch == nil ? "Its worktree isn’t on a branch."
            : base == nil ? "Walrus couldn’t find a main branch in this repository." : "It is already on \(base ?? "main").")
      }
      reviewGitOperation(
        .merge(GitBranchName(branch), into: base, fastForward: false), project: project, cwd: cwd)
    }
  }

  /// Palette › "New Branch…" and "New Worktree…", from the commit being worked on. The review
  /// sheet asks for the name.
  func reviewNewBranch(worktree: Bool) {
    guard let project = newThreadTarget, let cwd = workPlace?.cwd else { return }
    Task {
      guard let head = await Task.detached(priority: .userInitiated, operation: { Git.resolveCommit(cwd) }).value else {
        return gitNotice(
          "There is no commit to start from",
          "This folder has no Git repository, or no commits yet. Make a first commit, then try again.")
      }
      reviewGitOperation(
        worktree ? .newWorktree(branch: "", start: head) : .newBranch(name: "", start: head),
        project: project.id, cwd: cwd)
    }
  }

  private func gitNotice(_ title: String, _ detail: String) {
    guard !Snapshots.isIsolatedRun else { return }
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = detail
    alert.run(on: mainWindow) { _ in }
  }
}
