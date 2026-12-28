import AppKit
import Foundation
import WalrusBrowser
import WalrusCore

// Worktree setup, and sending terminal or browser content to a chat, never on its own.

extension AppModel {
  // MARK: New-worktree setup

  /// Saves the files and command. The withheld list isn't the sheet's to change.
  func setWorktreeSetup(_ setup: WorktreeSetup?, for project: Project) {
    guard let i = projects.firstIndex(where: { $0.id == project.id }) else { return }
    var cleaned = (setup ?? WorktreeSetup()).normalized
    cleaned.withheld = projects[i].worktreeSetup?.withheld
    storeWorktreeSetup(cleaned, at: i)
  }

  private func storeWorktreeSetup(_ setup: WorktreeSetup, at i: Int) {
    let cleaned = setup.normalized
    projects[i].worktreeSetup = cleaned.isBlank ? nil : cleaned
    persist()
    // The session host creates subagent worktrees, so it needs the setup too.
    syncSubagentBridge()
  }

  /// `SubagentHost`: what a subagent's new worktree in this project gets.
  func worktreeSetup(forProject id: UUID) -> (setup: WorktreeSetup, source: String)? {
    guard !Snapshots.isIsolatedRun, let project = project(id), !project.isRemote,
      let setup = project.worktreeSetup, !setup.isEmpty
    else { return nil }
    return (setup, project.path)
  }

  /// If Walrus just created this worktree (not merely reused it), copies the project's files into
  /// it and starts its setup command in the terminal panel (⌘J). Nothing waits for it.
  func runWorktreeSetup(for thread: ThreadInfo, claimedFolder: FreshWorktrees.Folder?) {
    projectSkills.refresh()
    let path = thread.effectiveWorktreePath
    // A thread joining a checkout setup was withheld from works on the same code.
    if !isWorktreeSetupWithheld(thread), threads.contains(where: {
      $0.id != thread.id && $0.projectID == thread.projectID && $0.isWorktree
        && $0.effectiveWorktreePath == path && isWorktreeSetupWithheld($0)
    }) {
      withholdWorktreeSetup(from: thread, skipped: false, why: .derived)
    }
    guard let folder = claimedFolder, let plan = worktreeSetup(forProject: thread.projectID) else { return }
    guard !isWorktreeSetupWithheld(thread) else {
      postWorktreeSetupSkipped(thread, why: .derived)
      return
    }
    let title = worktreeSetupTitle(thread)
    let id = thread.id
    // Tracked per thread: `deleteThreads` stops it.
    WorktreeSetupRuns.start(
      thread: id, setup: plan.setup, from: plan.source, to: path, folder: folder, session: terminalSessionName(thread),
      skillDirectory: projectSkills.store?.directory
    ) { [weak self] update in
      await self?.worktreeSetupReported(title, update, thread: id)
    }
  }

  /// An interrupted launch's checkout, whose setup can't be claimed: don't let it look set up.
  func noteWorktreeSetupNotRun(for thread: ThreadInfo) {
    guard let plan = worktreeSetup(forProject: thread.projectID), !isWorktreeSetupWithheld(thread) else { return }
    var steps: [String] = []
    if !plan.setup.normalized.copy.isEmpty {
      steps.append("copy \(plan.setup.normalized.copy.joined(separator: ", ")) from the project folder")
    }
    if let command = plan.setup.normalized.command { steps.append("run `\(command)` in the thread's terminal (⌘J)") }
    postNotification(AppNotification(
      kind: .error, title: worktreeSetupTitle(thread),
      body: "Not run: Walrus couldn't verify that it created this worktree for this task. "
        + "To set it up, \(steps.joined(separator: ", then ")).",
      threadID: thread.id))
  }

  /// Shows a subagent's setup failure (or fork-PR skip) in the feed under its owning thread.
  func reportWorktreeSetup(_ notice: WorktreeSetupNotice) {
    let child = notice.thread
    guard threadInfo(for: child.id) != nil,
      let ownerID = IslandActivity.owner(of: child, in: threads),
      let owner = threadInfo(for: ownerID)
    else { return }
    let label = child.title.isEmpty ? agentName(child.agent) : child.title
    let title = "\(worktreeSetupTitle(owner)) · \(label)"
    let source = child.id == ownerID ? nil : child.id
    if notice.isForkSkip {
      postNotification(AppNotification(
        kind: .github, title: title,
        body: "Skipped for subagent “\(label)”: this thread continues work on a pull request from a fork. "
          + "The setup would copy your local files next to the contributor's code and run it. "
          + "If you trust the changes, copy the files and run the command yourself.",
        threadID: ownerID, agent: child.agent, sessionID: source))
    } else if let lines = notice.lines, !lines.isEmpty {
      postNotification(AppNotification(
        kind: notice.isFailure ? .error : .finished, title: title, body: Self.firstLines(lines),
        threadID: ownerID, agent: child.agent, sessionID: source))
    }
  }

  private static func firstLines(_ lines: [String]) -> String {
    lines.prefix(4).joined(separator: "\n") + (lines.count > 4 ? "\n… and \(lines.count - 4) more" : "")
  }

  private func worktreeSetupTitle(_ thread: ThreadInfo) -> String {
    "Worktree setup · \(project(for: thread)?.name ?? thread.title)"
  }

  private func worktreeSetupReported(_ title: String, _ update: WorktreeSetupRuns.Update, thread: UUID) {
    // The thread may be gone by the time a long command fails.
    guard threadInfo(for: thread) != nil else { return }
    postNotification(AppNotification(
      kind: update.isFailure ? .error : .finished, title: title, body: Self.firstLines(update.lines), threadID: thread))
  }

  // MARK: Withholding setup from fork code

  enum WorktreeSetupWithheld {
    case fork
    /// A pull request cached without its origin.
    case unknownOrigin
    /// Cut from, or sharing the checkout of, a thread that had setup withheld.
    case derived
  }

  /// Setup in a fork's pull request would copy local files (`.env`) next to its contributor's code
  /// and run that code in the user's shell, outside any agent's permission prompts. Call before the
  /// thread is created: it takes the checkout's claim so nothing runs. When true, call
  /// `withholdWorktreeSetup(from:)`.
  func claimWithheldWorktree(_ token: FreshWorktrees.Token?, at path: String, in project: Project) -> Bool {
    FreshWorktrees.claim(token, at: path) && worktreeSetup(forProject: project.id) != nil
  }

  /// True when `thread`, or a thread it descends from, had setup withheld.
  func isWorktreeSetupWithheld(_ thread: ThreadInfo) -> Bool {
    project(for: thread)?.worktreeSetup?.isWithheld(for: thread) { threadInfo(for: $0) } ?? false
  }

  /// A fork can be open elsewhere, and its recorded branch checked out elsewhere: keep both checks.
  func shouldWithholdSetup(from cwd: String, currentBranch: String?, targetBranch: String? = nil) -> Bool {
    let root = Git.checkoutRoot(containing: cwd) ?? Git.canonicalPath(cwd)
    return threads.contains { thread in
      guard isWorktreeSetupWithheld(thread) else { return false }
      if let branch = thread.branch, branch == currentBranch || branch == targetBranch { return true }
      return Git.inCheckout(thread.cwd, root: root)
        || (thread.isWorktree && Git.canonicalPath(thread.effectiveWorktreePath) == root)
    }
  }

  /// Synchronous check for whether a branch or source folder carries withheld fork setup.
  func withholdsSetup(branch: String, source: String) -> Bool {
    shouldWithholdSetup(from: source, currentBranch: nil, targetBranch: branch) || threads.contains {
      isWorktreeSetupWithheld($0)
        && ($0.branch == branch || Git.path($0.cwd, isInside: source) || Git.path(source, isInside: $0.cwd))
    }
  }

  /// True when a new worktree cut from `startCommit` (or `branch` in `source`) carries unlanded
  /// work from any thread whose setup was withheld (e.g. a fork's pull request).
  func shouldWithholdDerivedSetup(branch: String, source: String, startCommit: String?) async -> Bool {
    if withholdsSetup(branch: branch, source: source) { return true }
    let forkBranches = Set(threads.filter(isWorktreeSetupWithheld).compactMap(\.branch))
    guard !forkBranches.isEmpty else { return false }
    let commit = startCommit ?? "refs/heads/\(branch)"
    return await Task.detached(priority: .userInitiated) {
      forkBranches.contains { Git.sharesUnlandedWork(source, commit: commit, with: $0) }
    }.value
  }

  /// Records that `thread` runs someone else's code, so no worktree derived from it (a subagent's,
  /// a handoff's) is set up either, here or in the session host.
  func withholdWorktreeSetup(from thread: ThreadInfo, skipped: Bool, why: WorktreeSetupWithheld) {
    if let i = projects.firstIndex(where: { $0.id == thread.projectID }) {
      var setup = projects[i].worktreeSetup ?? WorktreeSetup()
      setup.withhold(thread.id) { threadInfo(for: $0) != nil }
      storeWorktreeSetup(setup, at: i)
    }
    if skipped { postWorktreeSetupSkipped(thread, why: why) }
  }

  private func postWorktreeSetupSkipped(_ thread: ThreadInfo, why: WorktreeSetupWithheld) {
    let reason: String
    switch why {
    case .fork: reason = "this pull request comes from a fork"
    case .unknownOrigin: reason = "Walrus couldn't confirm that this pull request comes from this repository, so it is treated as a fork's"
    case .derived: reason = "this thread continues work on a pull request from a fork"
    }
    postNotification(AppNotification(
      kind: .github, title: worktreeSetupTitle(thread),
      body: "Skipped: \(reason). The setup would copy your local files next to the "
        + "contributor's code and run it. If you trust the changes, copy the files and run the command yourself.",
      threadID: thread.id))
  }

  // MARK: Sending pane contents to the composer

  /// The chat "Insert Terminal Output" writes to: the selected thread, or the one the selected
  /// terminal belongs to. A chat on a device has no terminals here.
  var terminalOutputTarget: ThreadInfo? { chromeThread.flatMap { isRemote($0) ? nil : $0 } }

  /// The terminal the user is in, then the panel while it shows this chat's, then one beside the
  /// chat, and last the panel's tab even when closed (a new worktree's setup runs there).
  func terminalOutputSource(for thread: ThreadInfo) -> (session: String, title: String) {
    // Only terminals in view, by `WorkspaceLayout.watchedPane`'s rules. That holds for the focused
    // one too: the keyboard can stay on a pane the user can no longer see.
    let layout = spaces.layout(for: thread.projectID)
    let covered = spaces.active == thread.projectID ? markdownCoveredPanes : []
    let inCode = spaces.active == thread.projectID && codeViewPane != nil
    let shown = visibleTerminals(of: thread).filter { pane in
      (inCode || layout.zoomed.map { $0 == pane } ?? true) && !covered.contains(pane)
    }
    let place = TerminalPlace(thread)
    let tab = TerminalTabStore.shared.activeTab(for: place)
    let inPanel = showTerminal && terminalPlace == place
    // The chat stays the active pane while the user types in the panel.
    if inPanel, TerminalCache.shared.lastFocused == tab.sessionName { return (tab.sessionName, tab.displayTitle) }
    if spaces.active == thread.projectID, let active = workspace.active, shown.contains(active) {
      return paneOutputSource(active)
    }
    if !inPanel, let beside = shown.last { return paneOutputSource(beside) }
    return (tab.sessionName, tab.displayTitle)
  }

  private func paneOutputSource(_ pane: UUID) -> (session: String, title: String) {
    let title = ScratchStore.shared.title(pane)
    return (ScratchWindows.sessionName(pane), title.isEmpty ? "Terminal" : title)
  }

  /// Puts the recent output of `terminalOutputSource` into the thread's composer.
  func sendTerminalOutput(of thread: ThreadInfo) {
    if refusesRemote(isRemote(thread)) { return }
    let source = terminalOutputSource(for: thread)
    insertTerminalOutput(session: source.session, title: source.title, into: thread.id)
  }

  /// Puts the terminal pane's recent output into the composer of the chat it belongs to.
  func sendTerminalOutput(ofPane pane: UUID, question: String? = nil) {
    guard let owner = ScratchStore.shared.entry(pane)?.ownerThread, threadInfo(for: owner) != nil else {
      return NSSound.beep()
    }
    let source = paneOutputSource(pane)
    insertTerminalOutput(session: source.session, title: source.title, into: owner, question: question)
  }

  /// Brings the chat into view so the draft is seen. `question` goes under the output.
  func insertTerminalOutput(session: String, title: String, into thread: UUID, question: String? = nil) {
    Task {
      let text = await Task.detached(priority: .userInitiated) {
        Tmux.capture(session, lines: ComposerSnippet.terminalLines).flatMap { ComposerSnippet.terminal($0, name: title) }
      }.value
      // The terminal was never opened, or it is empty.
      guard let text else { return NSSound.beep() }
      if codeHidesPanes || !workspace.threadIDs.contains(thread) { selection = thread }
      insertIntoComposer(text + (question ?? ""), thread: thread)
    }
  }

  /// Puts the page's errors (or what `filter` shows), with its address, into its thread's composer.
  func sendConsole(of page: BrowserPage, filter: BrowserLogFilter = .errors) {
    page.flushLog()
    guard let text = ComposerSnippet.browserLog(page.logBook.lines(filter), filter: filter, url: page.url?.absoluteString)
    else { return }
    insertIntoComposer(text, thread: page.thread.id)
  }

  /// Puts a reference to, and a picture of, the clicked element into its thread's composer.
  func insertElement(of page: BrowserPage, at point: CGPoint) {
    let thread = page.thread.id
    Task {
      guard let picked = await page.pick(at: point) else { return page.pickFailed() }
      if let file = picked.screenshot {
        attach(await Task.detached(priority: .userInitiated) { AttachmentStaging.attachments(for: [file]) }.value, to: thread)
      }
      insertIntoComposer(ComposerSnippet.element(picked.element), thread: thread)
    }
  }

  func attachScreenshot(of page: BrowserPage) {
    let thread = page.thread.id
    Task {
      guard let file = try? await page.userScreenshot() else { return NSSound.beep() }
      // Staging copies the image out of the browser's temporary folder, so it outlives the page.
      let staged = await Task.detached(priority: .userInitiated) { AttachmentStaging.attachments(for: [file]) }.value
      guard !staged.isEmpty else { return NSSound.beep() }
      attach(staged, to: thread)
    }
  }
}
