import AppKit
import WalrusCore

extension AppModel {
  /// The single-chat path already has its own confirmation and terminal shutdown. These
  /// two actions instead leave running terminals alone and refuse an uncertain checkout.
  func removeChatlessWorktree(_ row: WorktreeSummary, project: Project) {
    guard !Snapshots.isIsolatedRun, row.owner == nil else { return }
    Task {
      let preview = await Task.detached(priority: .utility) { Git.previewWorktreeRemoval(row.id) }.value
      let warning: String?
      switch preview {
      case .success(let detail): warning = detail
      case .failure(let error):
        postNotification(AppNotification(kind: .error, title: "Cannot remove “\(row.name)”", body: error.message))
        return
      }
      let alert = NSAlert()
      alert.messageText = "Remove the worktree for “\(row.name)”?"
      alert.informativeText = "The branch stays. Uncommitted changes and detached commits are saved to a recovery branch. "
        + "Ignored files (build output, dependencies, local config) are deleted.\n\n" + row.id
      if let warning { showWorktreeNames(warning, in: alert) }
      guard await confirmCleanup(alert, button: "Remove Worktree") else { return }
      let item = ListedWorktreeRemoval(row, repo: project.path, managedRoot: nil)
      if let reason = await removeListed(item, project: project) {
        postNotification(AppNotification(kind: .error, title: "Removal needs attention for “\(row.name)”", body: reason))
      }
    }
  }

  func removeMergedWorktrees(_ rows: [WorktreeSummary], project: Project) async {
    guard !Snapshots.isIsolatedRun else { return }
    let root = config.worktreeRoot
    let requests = rows.map { row in
      ListedWorktreeRemoval(row, repo: project.path, managedRoot: root, terminalNames: terminalNames(in: row))
    }
    let reasons = await Task.detached(priority: .utility) {
      let sessions = Tmux.checkedSessions()
      let processes = CheckoutProcesses.snapshot()
      return requests.map { item -> String? in
        if let reason = item.row.refusal(busy: false, terminal: false) { return reason }
        if !item.terminalNames.isEmpty {
          guard let sessions else { return "Couldn't check terminals." }
          guard let folderSessions = Tmux.checkedFolderSessions(in: item.row.id) else { return "Couldn't check folder terminals." }
          if item.hasTerminal(sessions) || !folderSessions.isEmpty { return "A terminal is running." }
        }
        guard let running = CheckoutProcesses.listing(
          processes, root: item.row.id, own: ProcessInfo.processInfo.processIdentifier
        ) else { return "Couldn't check running processes." }
        if let process = running.first { return "\(process.command) is running in the worktree." }
        do throws(GitError) { try item.check() } catch { return error.message }
        return nil
      }
    }.value
    var eligible: [ListedWorktreeRemoval] = []
    var skipped: [String] = []
    for (item, reason) in zip(requests, reasons) {
      if let reason = reason ?? listedRefusal(item, project: project) {
        skipped.append("\(item.row.name) — \(reason)")
      } else {
        eligible.append(item)
      }
    }
    let alert = NSAlert()
    let bytes = WorktreeSummary.totalBytes(eligible.map(\.row))
    let kept = skipped.isEmpty ? "" : "\n\nSkipped\n" + skipped.joined(separator: "\n")
    if eligible.isEmpty {
      alert.messageText = "No merged worktrees to remove"
      showWorktreeNames(skipped.joined(separator: "\n"), in: alert)
      if let mainWindow { _ = await alert.beginSheetModal(for: mainWindow) }
      return
    }
    alert.messageText = "Remove \(eligible.count) merged worktree\(eligible.count == 1 ? "" : "s")?"
    let estimate = bytes.map { "Free \(WorktreeSummary.space($0)) in \(project.name). APFS clones may share space. " }
    alert.informativeText = (estimate ?? "Space to free in \(project.name) is unknown. ")
      + "Chats and branches stay. Ignored files, including local config, are deleted."
    let names = eligible.map { $0.row.name + ($0.row.bytes == nil ? " (size unknown)" : "") }
    showWorktreeNames(names.joined(separator: "\n") + kept, in: alert)
    guard await confirmCleanup(alert, button: "Remove All Merged") else { return }
    var count = 0
    for item in eligible {
      if let reason = await removeListed(item, project: project) {
        skipped.append("\(item.row.name) — \(reason)")
      } else { count += 1 }
    }
    postNotification(AppNotification(
      kind: skipped.isEmpty ? .finished : .error, title: "Removed \(count) merged worktree\(count == 1 ? "" : "s")",
      body: skipped.isEmpty ? "Chats and branches kept." : "Skipped or incomplete\n" + skipped.joined(separator: "\n")))
  }

  /// A few dozen branches plus skip reasons can push the confirmation off a laptop screen.
  private func showWorktreeNames(_ text: String, in alert: NSAlert) {
    if text.count < 350 && text.split(separator: "\n").count < 10 {
      alert.informativeText += (alert.informativeText.isEmpty ? "" : "\n\n") + text
      return
    }
    let scroll = NSTextView.scrollableTextView()
    scroll.frame.size = NSSize(width: 340, height: 180)
    if let view = scroll.documentView as? NSTextView {
      view.isEditable = false
      view.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
      view.string = text
      alert.accessoryView = scroll
    } else { alert.informativeText += "\n\n" + text }
  }

  private func confirmCleanup(_ alert: NSAlert, button: String) async -> Bool {
    guard let mainWindow else { return false }
    alert.alertStyle = .warning
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: button).hasDestructiveAction = true
    return await alert.beginSheetModal(for: mainWindow) == .alertSecondButtonReturn
  }

  /// Include sessions even when their shell has changed directories or has no mounted view.
  func terminalNames(in row: WorktreeSummary) -> Set<String> {
    var names: Set<String> = [Tmux.folderSessionName(row.id)]
    for id in row.users {
      guard let thread = threadInfo(for: id) else { continue }
      names.insert(terminalSessionName(thread))
      names.insert(OpenInTerminal.sessionName(thread))
      names.formUnion(TerminalTabStore.shared.sessionNames(for: .thread(id)))
    }
    for entry in ScratchStore.shared.entries where entry.item.isTerminal && entry.ownerThread.map(row.users.contains) == true {
      names.insert(ScratchWindows.sessionName(entry.id))
    }
    return names
  }

  func listedRefusal(_ item: ListedWorktreeRemoval, project: Project, reserved: Bool = false) -> String? {
    let row = item.row
    if let reason = unsavedWorktreeMessage(row.id) { return reason }
    guard projects.contains(where: { $0.id == project.id && Git.checkoutKey($0.path) == Git.checkoutKey(item.repo) }),
      item.managedRoot == nil || item.managedRoot == config.worktreeRoot,
      !projects.contains(where: { Git.path($0.path, isInside: row.id) }),
      !checkoutsBeingDeleted.contains(where: { Git.path(row.id, isInside: $0) }),
      reserved || worktreeWork.isDisjoint(with: row.users)
    else { return "Project changed or checkout in use." }
    if row.users.contains(where: { existingSession($0)?.hasWorkForUpdate == true || WorktreeSetupRuns.isRunning($0) }) {
      return "An agent or setup is working."
    }
    if let id = row.owner {
      guard let thread = threadInfo(for: id), !missingWorktrees.contains(id),
        let release = WorktreeRelease(thread: thread, in: threads, projects: projects),
        Git.checkoutKey(release.root) == Git.checkoutKey(row.id), Set(release.users.map(\.id)) == Set(row.users),
        row.managed, terminalNames(in: row) == item.terminalNames
      else { return "The checkout, its chats or its terminals changed." }
    } else if let user = threads.first(where: { WorktreeRelease.uses($0, root: row.id) }) {
      return user.isHidden ? "A hidden helper thread is using this folder." : "A chat is using this folder."
    }
    return nil
  }

  /// Revalidate each confirmed name separately. The host may know about an agent this
  /// window has never loaded. Unlike single removal, no terminal is killed to make room.
  func removeListed(_ item: ListedWorktreeRemoval, project: Project) async -> String? {
    let row = item.row
    if let reason = listedRefusal(item, project: project) { return reason }
    let refusal = await Task.detached(priority: .utility) { () -> String? in
      do throws(GitError) { try item.preflight(); return nil } catch { return error.message }
    }.value
    if let reason = refusal ?? listedRefusal(item, project: project) { return reason }
    let ids = Set(row.users)
    let release = row.owner.flatMap(threadInfo(for:)).flatMap(worktreeRelease(for:))
    worktreeWork.formUnion(ids)
    defer { worktreeWork.subtract(ids) }
    if !ids.isEmpty {
      let prep: WorktreeRemovalPrep
      if let sessionHost {
        prep = await sessionHost.prepareWorktreeRemoval(ids: ids, requireIdle: true)
      } else {
        prep = await subagentCoordinator.prepareWorktreeRemoval(ids: Array(ids), requireIdle: true)
      }
      switch prep {
      case .ready: break
      case .busy: return "An agent is working."
      case .unsupported: return "Couldn't confirm that agents are idle."
      }
    }
    languageServers.stop(in: row.id)
    await waitForLanguageServers(in: row.id)
    if let reason = listedRefusal(item, project: project, reserved: true) { return reason }
    let result = await Task.detached(priority: .utility) { item.remove() }.value
    switch result {
    case .failure(let error):
      retryWorktreeRecovery()
      refreshMissingWorktrees()
      return error.message
    case .success(let saved):
      if let release {
        worktreeRemoved(release, result, quiet: true)
      } else {
        worktreeEpoch += 1
        worktreeChanges.refresh(project.id)
        projectSkills.refresh()
        TerminalTabStore.shared.forgetFolders(in: row.id)
        forgetCheckouts(removed: row.id)
        if item.managedRoot == nil {
          postNotification(AppNotification(
            kind: .finished, title: "Removed worktree “\(row.name)”",
            body: saved.map { "Saved work on recovery branch \($0)." } ?? "Branch kept."))
        }
      }
      return nil
    }
  }
}
