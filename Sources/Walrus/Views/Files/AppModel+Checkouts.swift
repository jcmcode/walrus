import AppKit
import WalrusCore

extension AppModel {
  func isSwitchingCheckout(_ cwd: String) -> Bool {
    switchingCheckout.map { Git.inCheckout(cwd, root: $0) } ?? false
  }

  func checkoutLocked(_ cwd: String, thread: UUID?) -> Bool {
    if isSwitchingCheckout(cwd) { return true }
    if checkoutsBeingDeleted.contains(cwd) { return true }
    if let thread, worktreeUnavailable(thread) { return true }
    return worktreeWork.union(missingWorktrees).contains {
      guard let t = threadInfo(for: $0) else { return false }
      return t.effectiveWorktreePath == cwd || t.cwd == cwd
    }
  }

  /// The branch belongs to the whole checkout, including subagents working in subfolders
  /// and chats in other projects. Recompute on confirmation, never trust the menu's list.
  func checkoutUsers(_ root: String) -> [ThreadInfo] {
    threads.filter {
      Git.inCheckout($0.cwd, root: root)
        || ($0.isWorktree && Git.canonicalPath($0.effectiveWorktreePath) == Git.canonicalPath(root))
    }
  }

  func checkoutDocuments(_ root: String) -> [MarkdownDocument] {
    markdownDocks.values.flatMap(\.docs).filter { doc in
      doc.url.map { Git.inCheckout($0.path, root: root) } ?? false
    }
  }

  func branchBlocker(_ root: String, users: [ThreadInfo]) -> String? {
    checkoutBlocker(root, users: users) ?? worktreeOwnerBlocker(root, users: users)
  }

  /// A chat's worktree is recreated from its branch, so it has to stay on it.
  func worktreeOwnerBlocker(_ root: String, users: [ThreadInfo]) -> String? {
    let canonical = Git.canonicalPath(root)
    if let owner = users.first(where: { $0.isWorktree && Git.canonicalPath($0.effectiveWorktreePath) == canonical }) {
      return "“\(owner.title)” needs its branch for worktree recovery. Switch in the project folder or create a new worktree."
    }
    return nil
  }

  /// Why nothing may change the files in `root` now, whichever branch they end up on.
  /// `holding` is for the operation that has already taken `switchingCheckout`.
  func checkoutBlocker(
    _ root: String, users: [ThreadInfo], before action: String = "switching branches", holding: Bool = false
  ) -> String? {
    if sessionHostError != nil { return "Reconnect the session host to check which agents are working." }
    if (switchingCheckout != nil && !holding) || changeModels.contains(where: { $1.committing && Git.inCheckout($0, root: root) }) {
      return "Wait for the current Git operation to finish."
    }
    if users.contains(where: { worktreeUnavailable($0.id) })
      || checkoutsBeingDeleted.contains(where: { Git.path(root, isInside: $0) })
      || !FileManager.default.fileExists(atPath: root) {
      return "This worktree is missing or being removed. Reopen the switcher when it’s available."
    }
    if let terminal = users.first(where: { $0.terminalHandoff == true }) {
      return "“\(terminal.title)” is in Terminal UI. Return to Chat before \(action)."
    }
    if let busy = users.first(where: {
      guard let session = existingSession($0.id) else { return false }
      return session.hasWorkForUpdate || session.composerFileCheck != nil
    }) {
      return "“\(busy.title)” is working here. Wait for it to finish or stop it before \(action)."
    }
    return nil
  }

  private func checkoutNotice(_ message: String) {
    let alert = NSAlert()
    alert.messageText = "Couldn’t change checkout"
    alert.informativeText = message
    alert.run(on: mainWindow) { _ in }
  }

  /// Keep the reviewed HEAD even if the user moves to another checkout while naming it.
  private func offerNewBranch(_ message: String, cwd: String, reviewed: Git.Checkouts) {
    let alert = NSAlert()
    alert.messageText = "Keep the detached commit?"
    alert.informativeText = message
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
    field.placeholderString = "Branch name"
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    alert.addButton(withTitle: "New Branch…")
    alert.addButton(withTitle: "Cancel")
    alert.run(on: mainWindow) { [weak self] response in
      guard response == .alertFirstButtonReturn else { return }
      self?.requestBranch(field.stringValue, existing: nil, cwd: cwd, reviewed: reviewed)
    }
  }

  /// Idle chats keep their history but the files beneath them change. Save through the
  /// editor's conflict checks, then check the chats and buffers again after the sheet.
  func requestBranch(_ name: String, existing: Git.Branch?, cwd: String, reviewed: Git.Checkouts) {
    let root = reviewed.current.path
    let users = checkoutUsers(root)
    if let reason = branchBlocker(root, users: users) { return checkoutNotice(reason) }
    let dirty = checkoutDocuments(root).filter(\.isDirty)
    let alert = NSAlert()
    let action = existing == nil ? "Create and Switch" : "Switch"
    alert.messageText = existing == nil ? "Create branch “\(name)” here?" : "Switch to “\(name)”?"
    var info = "This changes the files in \(root)."
    if !users.isEmpty { info += "\n\nChats working here\n" + users.map { "“\($0.title)”" }.joined(separator: ", ") }
    if !dirty.isEmpty { info += "\n\nSave first — " + dirty.map(\.title).joined(separator: ", ") }
    alert.informativeText = info
    alert.addButton(withTitle: dirty.isEmpty ? action : "Save and " + action)
    alert.addButton(withTitle: "Cancel")
    alert.run(on: mainWindow) { [weak self] response in
      guard let self, response == .alertFirstButtonReturn else { return }
      Task {
        for doc in dirty {
          let saved = await withCheckedContinuation { done in
            MarkdownPanelActions.save(doc, in: self.mainWindow) { done.resume(returning: $0) }
          }
          if !saved { return }
        }
        let current = self.checkoutUsers(root)
        if let reason = self.branchBlocker(root, users: current) { return self.checkoutNotice(reason) }
        guard self.workPlace?.cwd == cwd, Set(current.map(\.id)) == Set(users.map(\.id)),
          !self.checkoutDocuments(root).contains(where: \.isDirty)
        else { return self.checkoutNotice("The checkout, chats or edits changed. Review them and try again.") }
        let projects = self.projects.map(\.path).filter { $0 != cwd && Git.inCheckout($0, root: root) }
        self.switchingCheckout = root
        defer {
          self.switchingCheckout = nil
          self.refreshAfterSwitch(cwd, root: root)
        }
        do {
          try await Task.detached(priority: .userInitiated) {
            if let existing {
              for folder in projects { try Git.requireProjectFolder(folder, root: root, on: existing) }
              try Git.switchBranch(cwd, to: existing, reviewed: reviewed)
            } else { try Git.createBranch(cwd, named: name, reviewed: reviewed) }
          }.value
        } catch let error as GitError where error.offersNewBranch {
          self.offerNewBranch(error.message, cwd: cwd, reviewed: reviewed)
        } catch { self.checkoutNotice((error as? GitError)?.message ?? error.localizedDescription) }
      }
    }
  }

  /// The rail's Pull. It moves this checkout to another commit, like a switch.
  func pull(_ git: ChromeGitMonitor) {
    guard git.busy == nil, let cwd = git.cwd else { return }
    let root = Git.checkoutRoot(containing: cwd) ?? cwd
    guard switchingCheckout == nil else { return checkoutNotice("Wait for the current Git operation to finish.") }
    switchingCheckout = root
    git.pull { [weak self] cwd in
      self?.switchingCheckout = nil
      self?.refreshAfterSwitch(cwd, root: root)
    }
  }

  func refreshAfterSwitch(_ cwd: String, root: String) {
    let visible = workPlace.flatMap { Git.inCheckout($0.cwd, root: root) ? $0.cwd : nil }
    switchedCheckout = (visible ?? cwd, UUID())
    if visible != nil { refreshProjectCommands() }
    for doc in checkoutDocuments(root) where doc.loaded && !doc.isDirty {
      doc.reloadFromDisk()
      if doc.showsCodeEditor { doc.editor.refreshMarks() }
    }
    for path in Set(fileIndex.keys).union([cwd, visible ?? cwd]) where Git.inCheckout(path, root: root) {
      Task { _ = await loadFileIndex(for: path, force: true) }
    }
    for (path, changes) in changeModels where changes.isOnScreen && Git.inCheckout(path, root: root) {
      Task { await changes.refresh(force: true) }
    }
  }

  /// The idle chat owns the setup receipt and its terminal. Selecting or connecting it
  /// here would start the agent and replace the chat beside the editor.
  func requestWorktree(_ name: String, existing: Git.Branch?, cwd: String, reviewed: Git.Checkouts) {
    guard let project = newThreadTarget else { return }
    let root = config.worktreeRoot
    let agent = preferredAgent(for: project)
    let source = reviewed.current.path
    func mustSkipSetup(_ model: AppModel) -> Bool {
      model.shouldWithholdSetup(from: source, currentBranch: reviewed.current.branch, targetBranch: name)
    }
    let withheld = mustSkipSetup(self)
    let alert = NSAlert()
    alert.messageText = "Create a worktree for “\(name)”?"
    let start = existing == nil ? "Start a new branch from \(reviewed.current.branch ?? "HEAD"). " : ""
    var info = start + "Walrus will add an idle chat for this worktree. No agent will start."
    if withheld { info += "\n\nProject setup will be skipped because this work comes from a fork." }
    else if let plan = worktreeSetup(forProject: project.id) {
      info += "\n\nThis runs the project’s worktree setup."
      if let command = plan.setup.normalized.command { info += "\n" + command }
      if !plan.setup.copy.isEmpty { info += "\nCopy " + plan.setup.copy.joined(separator: ", ") }
    }
    alert.informativeText = info
    alert.addButton(withTitle: "Create Worktree")
    alert.addButton(withTitle: "Cancel")
    alert.run(on: mainWindow) { [weak self] response in
      guard let self, response == .alertFirstButtonReturn else { return }
      guard workPlace?.cwd == cwd, newThreadTarget?.id == project.id, switchingCheckout == nil,
        !checkoutLocked(cwd, thread: workPlace?.thread), !agent.isEmpty
      else { return checkoutNotice("Check that the project, checkout and a chat agent are available.") }
      let skip = withheld || mustSkipSetup(self)
      switchingCheckout = source
      Task {
        defer {
          self.switchingCheckout = nil
          self.refreshAfterSwitch(cwd, root: source)
        }
        do {
          let made = try await Task.detached(priority: .userInitiated) {
            try Git.newWorktree(cwd, repo: project.path, root: root, name: name, existing: existing, reviewed: reviewed)
          }.value
          guard let current = self.projects.first(where: { $0.id == project.id && $0.path == project.path }),
            current.worktreeSetup?.command == project.worktreeSetup?.command,
            (current.worktreeSetup?.copy ?? []) == (project.worktreeSetup?.copy ?? [])
          else { return self.checkoutNotice("The project changed. The new worktree is at \(made.path). Setup was skipped.") }
          let withheld = skip || mustSkipSetup(self)
          let thread = self.createThread(
            in: project, agent: agent, cwd: made.path, branch: name, isWorktree: true, title: name,
            worktreeBaseSHA: made.start, freshWorktree: withheld ? nil : made.token, select: false)
          if withheld {
            let skipped = self.claimWithheldWorktree(made.token, at: made.path, in: project)
            self.withholdWorktreeSetup(from: thread, skipped: skipped, why: .derived)
          }
          if self.workPlace?.cwd == cwd, self.newThreadTarget?.id == project.id { self.chooseCheckout(made.path, from: source) }
        } catch { self.checkoutNotice((error as? GitError)?.message ?? error.localizedDescription) }
      }
    }
  }
}
