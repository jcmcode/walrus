import AppKit
import WalrusCore

/// Unified chats, beside agent sessions (`Project.unifiedThreads` records each thread's kind). A
/// new chat is a composer with no thread behind it; its first message starts an ordinary thread
/// through `startThread`, marked unified. Everything after that is the existing pipeline.
extension AppModel {
  /// A new chat covers the workspace: chrome about the selected thread checks this too.
  var showingNewChat: Bool { newChatProject != nil }

  /// Whether `thread` is a unified chat (model menu that switches agents, Walrus as its logo)
  /// rather than an agent session. Subagents and helpers never are.
  func isUnified(_ thread: ThreadInfo) -> Bool {
    !thread.isSubagent && !thread.isHidden && unifiedThreadIDs.contains(thread.id)
  }

  /// Turns a thread into a unified chat, or back into an agent session. History and agent stay;
  /// only how it is shown and what its model menu offers change.
  func setUnified(_ thread: ThreadInfo, _ unified: Bool) {
    editSidebar(in: thread.projectID) { $0.setUnified(thread, unified) }
    if !unified, agentSwitchRequest?.threadID == thread.id { dismissAgentSwitch() }
  }

  /// So every entry point names them the same way.
  static func newSessionTitle(unified: Bool) -> String { unified ? "New Chat" : "New Agent Session…" }

  /// nil follows Settings (`unifiedByDefault`), true is a unified chat, false the New Thread sheet.
  func openNewSession(in project: Project, unified: Bool? = nil) {
    if unified ?? config.unifiedByDefault {
      openNewChat(in: project)
    } else {
      openNewThreadSheet(project)
    }
  }

  /// Its composer takes the detail area; the thread is made when the first message is sent.
  func openNewChat(in project: Project) {
    guard projects.contains(where: { $0.id == project.id }) else { return }
    if project.id != spaces.active { switchProject(project.id) }
    if newChatProject != project.id {
      leaveBoards()
      newChatProject = project.id
    }
    revealPanes()
    focusComposer(project.id)
    showMainWindow()
  }

  /// Even when new sessions are unified by default; it also offers a branch name and Terminal UI.
  func openNewThreadSheet(_ project: Project) {
    guard projects.contains(where: { $0.id == project.id }) else { return }
    newThreadSheetForced = true
    newThreadProject = project
  }

  /// Opened explicitly, or as an empty project's workspace.
  func isShowingNewChat(for projectID: UUID) -> Bool {
    guard isMainWindowVisible, projects.contains(where: { $0.id == projectID }) else { return false }
    if newChatProject == projectID { return true }
    return config.unifiedByDefault && showingWorkspace && workspace.root == nil && newThreadTarget?.id == projectID
  }

  /// The project picker moves the message being shown, including a recalled prompt,
  /// and the entire saved tray. A picker or drop may have added files since the last frame.
  func moveNewChatDraft(from source: UUID, showing text: String, to destination: UUID) -> Bool {
    guard source != destination, project(source) != nil, project(destination) != nil,
      !newChatStarting.contains(source), !newChatStarting.contains(destination) else { return false }
    if !text.isEmpty {
      let existing = newChatDrafts[destination] ?? ""
      let merged = existing.isEmpty ? text : existing + "\n\n" + text
      newChatDrafts[destination] = merged
      promptRecall.rewritten(destination, to: merged)
      newChatDrafts[source] = promptRecall.sent(source, showing: text)?.draft
    }
    if let tray = newChatAttachments[source], !tray.isEmpty {
      // Publish the destination first so removing the source doesn't delete a staged image.
      newChatAttachments[destination] = AttachmentStaging.merge(newChatAttachments[destination] ?? [], tray)
      newChatAttachments[source] = nil
    }
    // A drop can finish before SwiftUI retires the old page.
    composerPeers[newChat: source] = nil
    return true
  }

  /// Staging outlived the page. Only the saved draft is current and nothing needs focus.
  func addToSavedNewChat(_ dropped: DroppedContent, in project: Project) {
    let id = project.id
    if !dropped.attachments.isEmpty {
      newChatAttachments[id] = AttachmentStaging.merge(newChatAttachments[id] ?? [], dropped.attachments)
    }
    guard !project.isRemote, !dropped.folders.isEmpty else { return }
    let merged = ComposerInsertion.merged(draft: newChatDrafts[id] ?? "",
      inserting: AttachmentStaging.folderMentions(dropped.folders, cwd: project.path))
    newChatDrafts[id] = merged
    promptRecall.rewritten(id, to: merged)
  }

  /// From the message's first line, else an attachment's name, else `thread-<fallbackID>`; unique.
  nonisolated static func newChatBranchName(
    text: String, attachments: [Attachment], existing: [String], fallbackID: String
  ) -> String {
    if let firstLine = text
      .split(whereSeparator: \.isNewline).lazy
      .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
      .first(where: { !$0.isEmpty }),
      let derived = NewThreadBranch.derived(from: firstLine, existing: existing)
    {
      return derived
    }
    if let firstAttachment = attachments.lazy
      .map({ $0.name.trimmingCharacters(in: .whitespacesAndNewlines) })
      .first(where: { !$0.isEmpty }),
      let derived = NewThreadBranch.derived(from: firstAttachment, existing: existing)
    {
      return derived
    }
    return NewThreadBranch.derived(from: "thread-\(fallbackID)", existing: existing) ?? "thread-\(fallbackID)"
  }

  /// `live` contributes its session's own list, the freshest, for its agent.
  func unifiedModelGroups(live: ThreadSession?) -> [UnifiedModelCatalog.Group] {
    // From the live session: a thread whose agent was turned off still lists itself, and an
    // unlisted current model still gets a checked row.
    UnifiedModelCatalog.groups(
      agents: (live.map { availableAgents(for: $0.thread) } ?? availableAgents).map { (id: $0.id, name: $0.name) },
      // What agents offer on this Mac says nothing about a device's.
      offers: live.map { isRemote($0.thread) } == true ? [] : cachedAgentOffers,
      liveSession: live.map {
        .init(
          agent: $0.thread.agent, agentName: $0.spec.name, models: $0.models,
          isConnected: $0.isConnected, currentModel: $0.currentModel)
      })
  }

  /// A model of the same agent switches in place; another agent's continues this chat there at once
  /// (`switchAgent`): a fresh session, whose next message carries a text record of the chat.
  func applyUnifiedPick(_ entry: UnifiedModelCatalog.Entry, in session: ThreadSession) {
    let thread = session.thread
    switch UnifiedModelCatalog.action(for: entry, threadAgent: thread.agent, currentModel: session.currentModel) {
    case .none: break
    case .setModel(let id): session.setModel(id)
    case .switchAgent(let agent, let model):
      // The menu normally prevents this: a race lost between opening it and picking.
      if let error = switchAgent(thread, to: agent, model: model) {
        NSLog("walrus: agent switch refused: %@", error)
        if !Snapshots.isIsolatedRun { NSSound.beep() }
      }
    }
  }

  /// Starts the thread a new chat describes and sends its first message. Attachments are probed
  /// before any worktree or thread is created. Returns an error when nothing was started (and posts
  /// a notification if the user left). `target` runs it on a device, in a new worktree of the
  /// project's copy there; `includingEdits` takes this checkout's uncommitted work along.
  func startNewChat(
    in project: Project, agent: String, launch: ThreadLaunchOptions, text: String,
    attachments: [Attachment], newWorktree: Bool, startBranch: String? = nil, target: DeviceCopy? = nil,
    includingEdits: Bool = false, rememberLaunch remember: Bool
  ) async -> String? {
    let projectID = project.id
    let newWorktree = newWorktree && !project.isRemote && target == nil
    guard !newChatStarting.contains(projectID) else { return nil }
    guard projects.contains(where: { $0.id == projectID }) else { return "The project was removed." }
    guard resolvedSpec(agent).enabled else {
      return unavailableAgentMessage(for: ThreadInfo(projectID: projectID, agent: agent, cwd: project.path))
        ?? "\(agentName(agent)) is turned off or isn’t installed."
    }

    newChatStarting.insert(projectID)
    var preparing = false
    defer {
      if preparing { preparingThreadWorkspaces -= 1 }
      newChatStarting.remove(projectID)
      newChatSending[projectID] = nil
    }

    // Take ownership before any suspension point, so a concurrent navigation or project removal
    // can't double-send or delete staged files we're about to send.
    newChatSending[projectID] = .init(text: text, attachments: attachments)
    // The draft a recalled prompt had set aside waits for the project's next new chat.
    let recall = promptRecall.sent(projectID, showing: text)
    newChatDrafts[projectID] = recall?.draft
    let taken = takeNewChatAttachments(for: projectID)
    let ownedPaths = Set(attachments.map(\.path))
    discardUnreferenced(taken.filter { !ownedPaths.contains($0.path) })

    func discardUnreferenced(_ files: [Attachment]) {
      guard !files.isEmpty else { return }
      let referenced = Set(
        newChatAttachments.values.flatMap { $0.map(\.path) }
          + draftAttachments.values.flatMap { $0.map(\.path) })
      let toDiscard = files.filter { !referenced.contains($0.path) }
      if !toDiscard.isEmpty {
        Task.detached(priority: .utility) { for a in toDiscard { AttachmentStaging.discard(a) } }
      }
    }

    func fail(_ message: String) -> String {
      let stillExists = projects.contains { $0.id == projectID }
      let hasNewerDraft =
        (newChatDrafts[projectID] ?? "") != (recall?.draft ?? "") || !(newChatAttachments[projectID] ?? []).isEmpty
      if stillExists && !hasNewerDraft {
        if !text.isEmpty { newChatDrafts[projectID] = text }
        if let recall { promptRecall.unsent(projectID, recall.history, text: text) }
        if !attachments.isEmpty { newChatAttachments[projectID] = attachments }
      } else {
        discardUnreferenced(attachments)
      }
      if !isShowingNewChat(for: projectID) {
        postNotification(AppNotification(
          kind: .error,
          title: "Couldn’t start chat in \(project.name)",
          body: message,
          agent: agent))
      }
      return message
    }

    // Before creating a worktree or thread.
    if !attachments.isEmpty {
      let found = await probeComposerFiles(attachments)
      let missing = found?.filter { !$0 }.count ?? attachments.count
      if missing > 0 {
        if !Snapshots.isIsolatedRun { NSSound.beep() }
        return fail(
          missing == 1
            ? "Not sent: an attachment can't be found. Reconnect its volume, or remove it to send without it."
            : "Not sent: \(missing) attachments can't be found. Reconnect their volume, or remove them to send without it.")
      }
      guard projects.contains(where: { $0.id == projectID }) else {
        return fail("The project was removed.")
      }
    }

    let repoPath = project.path
    var placement: DevicePlacement?
    if let target {
      preparing = true
      preparingThreadWorkspaces += 1
      let fallbackID = String(UUID().uuidString.prefix(6)).lowercased()
      let taken = deviceBranches(of: project)
      let branch = await Task.detached {
        Self.newChatBranchName(
          text: text, attachments: attachments, existing: Git.branches(repoPath) + taken, fallbackID: fallbackID)
      }.value
      switch await placeOnDevice(
        target, project: project, branch: branch, spare: "\(branch)-\(fallbackID)", includingEdits: includingEdits)
      {
      case .success(let made): placement = made
      case .failure(let e): return fail(e.message)
      }
    }
    var checkout: (path: String, branch: String, start: String?, token: FreshWorktrees.Token?)?
    if newWorktree {
      let root = config.worktreeRoot
      let fallbackID = String(UUID().uuidString.prefix(6)).lowercased()
      preparing = true
      preparingThreadWorkspaces += 1
      let (branch, result) = await Task.detached {
        () -> (String, Result<(path: String, start: String?, freshToken: FreshWorktrees.Token?), GitError>) in
        let b = Self.newChatBranchName(
          text: text, attachments: attachments, existing: Git.branches(repoPath), fallbackID: fallbackID)
        return (b, Git.addWorktreeRecordingStart(repo: repoPath, branch: b, root: root, startRef: startBranch))
      }.value
      switch result {
      case .success(let made): checkout = (made.path, branch, made.start, made.freshToken)
      case .failure(let e): return fail(e.message)
      }
    }

    var withheld = false
    if let checkout {
      withheld = await shouldWithholdDerivedSetup(branch: checkout.branch, source: repoPath, startCommit: checkout.start)
    }

    guard let currentProject = projects.first(where: { $0.id == projectID }) else {
      var message = "The project was removed."
      if let checkout {
        let rollback = await Task.detached(priority: .utility) {
          Git.rollbackNewWorktree(
            repo: repoPath, path: checkout.path, branch: checkout.branch, start: checkout.start,
            freshToken: checkout.token)
        }.value
        if case .failure(let error) = rollback {
          message = "The project was removed. \(error.message)"
        }
      }
      if let target, let placement, let problem = await discard(placement, on: target) {
        message += " Its worktree was left on \(target.device.displayName): \(problem)"
      }
      return fail(message)
    }

    let skipped = withheld && checkout != nil
      ? claimWithheldWorktree(checkout!.token, at: checkout!.path, in: currentProject) : false
    let freshToken = withheld ? nil : checkout?.token

    if remember, placement == nil, !project.isRemote { rememberLaunch(launch, agent: agent, in: projectID) }
    // Only take focus if the user is still looking at this project's new chat.
    let stillHere = isShowingNewChat(for: projectID)
    let thread: ThreadInfo
    // If the agent was turned off meanwhile, the thread is still made with the message left in its
    // composer: sent now, a disabled session would drop it.
    let enabled = resolvedSpec(agent).enabled
    // The thread keeps the message from here on.
    newChatSending[projectID] = nil
    if enabled && attachments.isEmpty {
      thread = startThread(
        in: currentProject, agent: agent, cwd: checkout?.path, branch: checkout?.branch, isWorktree: checkout != nil,
        firstMessage: text, launch: launch, worktreeBaseSHA: checkout?.start, freshWorktree: freshToken,
        placement: placement, select: stillHere)
    } else {
      thread = createThread(
        in: currentProject, agent: agent, cwd: checkout?.path, branch: checkout?.branch, isWorktree: checkout != nil,
        launch: launch, worktreeBaseSHA: checkout?.start, freshWorktree: freshToken,
        placement: placement, select: stillHere)
      drafts[thread.id] = text.isEmpty ? nil : text
      if !attachments.isEmpty { setComposerAttachments(attachments, for: thread.id) }
      draftRestores[thread.id, default: 0] += 1
      // The composer's own send records the submission like any other prompt.
      if enabled { submitComposerDraft(text, in: session(for: thread, cachedItems: [])) }
    }
    if withheld { withholdWorktreeSetup(from: thread, skipped: skipped, why: .derived) }
    // In the same update that shows the thread, so it is unified from its first frame.
    setUnified(thread, true)
    if stillHere { focusComposer(thread.id) }
    return nil
  }
}
