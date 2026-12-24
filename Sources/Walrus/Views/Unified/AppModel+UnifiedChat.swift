import AppKit
import WalrusCore

/// Unified chats, beside agent sessions (Settings › General › New Sessions picks which kind
/// ⌘N makes; each thread keeps its own, `Project.unifiedThreads`). A new chat is a composer
/// with no thread behind it; its first message starts an ordinary thread through
/// `startThread` with the agent, model and checkout picked in the chat, marked unified.
/// Everything after that (the session host, drafts, prompt returns, subagents and their
/// walrus MCP tools) is the existing pipeline.
extension AppModel {
  /// A new chat covers the workspace (`newChatProject`). Chrome that is about the selected
  /// thread (title, inspector, activity rail) checks this alongside the older boards.
  var showingNewChat: Bool { newChatProject != nil }

  /// Whether `thread` is a unified chat (unified layout, model menu that switches agents,
  /// Walrus as its logo) rather than an agent session. Subagents and helpers never are.
  func isUnified(_ thread: ThreadInfo) -> Bool {
    !thread.isSubagent && !thread.isHidden && unifiedThreadIDs.contains(thread.id)
  }

  /// Turn an existing thread into a unified chat, or back into an agent session. Its history
  /// and agent stay as they are; only how it is shown and what its model menu offers change.
  func setUnified(_ thread: ThreadInfo, _ unified: Bool) {
    editSidebar(in: thread.projectID) { $0.setUnified(thread, unified) }
    if !unified, agentSwitchRequest?.threadID == thread.id { dismissAgentSwitch() }
  }

  /// Menu titles for each kind, so every entry point names them the same way.
  static func newSessionTitle(unified: Bool) -> String { unified ? "New Chat" : "New Agent Session…" }

  /// New Thread in the kind the user asked for: nil follows Settings (`unifiedByDefault`),
  /// true is a unified chat, false the agent session flow (the New Thread sheet).
  func openNewSession(in project: Project, unified: Bool? = nil) {
    if unified ?? config.unifiedByDefault {
      openNewChat(in: project)
    } else {
      openNewThreadSheet(project)
    }
  }

  /// A new unified chat: its composer takes the detail area, and the thread is made (and
  /// marked unified) when the first message is sent.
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

  /// The New Thread sheet (an agent session), even when new sessions are unified chats by
  /// default; also for what the new chat doesn't offer (a branch name of your own, Terminal UI).
  func openNewThreadSheet(_ project: Project) {
    guard projects.contains(where: { $0.id == project.id }) else { return }
    newThreadSheetForced = true
    newThreadProject = project
  }

  /// Whether `projectID`'s new-chat composer is currently what the main window's detail area
  /// shows (either opened explicitly or as an empty project's workspace).
  func isShowingNewChat(for projectID: UUID) -> Bool {
    guard isMainWindowVisible, projects.contains(where: { $0.id == projectID }) else { return false }
    if newChatProject == projectID { return true }
    return config.unifiedByDefault && showingWorkspace && workspace.root == nil && newThreadTarget?.id == projectID
  }

  /// Derive a worktree branch name from the message's first non-blank line, else the first
  /// attachment's name, else `thread-<fallbackID>`, uniqued against `existing`.
  nonisolated static func newChatBranchName(
    text: String, attachments: [Attachment], existing: [String], fallbackID: String
  ) -> String {
    if let firstLine = text
      .split(whereSeparator: \.isNewline)
      .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
      .first(where: { !$0.isEmpty }),
      let derived = NewThreadBranch.derived(from: firstLine, existing: existing)
    {
      return derived
    }
    if let firstAttachment = attachments
      .map({ $0.name.trimmingCharacters(in: .whitespacesAndNewlines) })
      .first(where: { !$0.isEmpty }),
      let derived = NewThreadBranch.derived(from: firstAttachment, existing: existing)
    {
      return derived
    }
    return NewThreadBranch.derived(from: "thread-\(fallbackID)", existing: existing) ?? "thread-\(fallbackID)"
  }

  /// Every available agent with its known models; `live` contributes its session's own
  /// list (the freshest) for its agent.
  func unifiedModelGroups(live: ThreadSession? = nil) -> [UnifiedModelCatalog.Group] {
    // The live session's name, connection and current model: a thread whose agent was
    // turned off still lists itself, a session that hasn't connected yet shows the agent's
    // last advertised models, and an unlisted current model still gets a checked row.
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

  /// Apply a pick from a running thread's model menu. A model of the same agent switches in
  /// place; another agent's continues this same chat on that agent at once, with that model
  /// (`switchAgent`): the new agent starts a fresh session and the next message carries a
  /// text record of the chat. The menu disables other agents while that can't happen.
  func applyUnifiedPick(_ entry: UnifiedModelCatalog.Entry, in session: ThreadSession) {
    let thread = session.thread
    switch UnifiedModelCatalog.action(for: entry, threadAgent: thread.agent, currentModel: session.currentModel) {
    case .none: break
    case .setModel(let id): session.setModel(id)
    case .switchAgent(let agent, let model):
      // The menu disables other agents while a switch can't happen; this is a race lost
      // between opening the menu and picking (a turn started, the agent was turned off).
      if let error = switchAgent(thread, to: agent, model: model) {
        NSLog("walrus: agent switch refused: %@", error)
        if !Snapshots.isIsolatedRun { NSSound.beep() }
      }
    }
  }

  /// Start the thread a new chat describes and send its first message. Attachments are probed
  /// before any worktree or thread is created; in a new worktree the branch is named from the
  /// message or first attachment, settled against the branches that exist now. Returns an
  /// error message when nothing was started (and posts a notification if the user left).
  /// `target` runs it on a device, in a new worktree of the project's copy there;
  /// `includingEdits` takes this checkout's uncommitted work along.
  func startNewChat(
    in project: Project, agent: String, launch: ThreadLaunchOptions, text: String,
    attachments: [Attachment], newWorktree: Bool, target: DeviceCopy? = nil, includingEdits: Bool = false,
    rememberLaunch remember: Bool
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
    }

    // Take ownership of the draft and attachments before any suspension point so a concurrent
    // navigation or project removal can't double-send or delete staged files we're about to send.
    newChatDrafts[projectID] = nil
    let taken = takeNewChatAttachments(for: projectID)
    let ownedPaths = Set(attachments.map(\.path))
    let leftover = taken.filter { !ownedPaths.contains($0.path) }
    if !leftover.isEmpty {
      let referenced = Set(
        newChatAttachments.values.flatMap { $0.map(\.path) }
          + draftAttachments.values.flatMap { $0.map(\.path) })
      let toDiscard = leftover.filter { !referenced.contains($0.path) }
      if !toDiscard.isEmpty {
        Task.detached(priority: .utility) { for a in toDiscard { AttachmentStaging.discard(a) } }
      }
    }

    func fail(_ message: String) -> String {
      let stillExists = projects.contains { $0.id == projectID }
      let hasNewerDraft =
        !(newChatDrafts[projectID] ?? "").isEmpty || !(newChatAttachments[projectID] ?? []).isEmpty
      if stillExists && !hasNewerDraft {
        if !text.isEmpty { newChatDrafts[projectID] = text }
        if !attachments.isEmpty { newChatAttachments[projectID] = attachments }
      } else if !attachments.isEmpty {
        let referenced = Set(
          newChatAttachments.values.flatMap { $0.map(\.path) }
            + draftAttachments.values.flatMap { $0.map(\.path) })
        let toDiscard = attachments.filter { !referenced.contains($0.path) }
        if !toDiscard.isEmpty {
          Task.detached(priority: .utility) { for a in toDiscard { AttachmentStaging.discard(a) } }
        }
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

    // Verify attached files are readable before creating a worktree or thread.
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
        return (b, Git.addWorktreeRecordingStart(repo: repoPath, branch: b, root: root))
      }.value
      switch result {
      case .success(let made): checkout = (made.path, branch, made.start, made.freshToken)
      case .failure(let e): return fail(e.message)
      }
    }

    guard let currentProject = projects.first(where: { $0.id == projectID }) else {
      var message = "The project was removed."
      if let checkout {
        let rollback = await Task.detached(priority: .utility) {
          FreshWorktrees.forget(checkout.path, token: checkout.token)
          return Git.removeWorktreeAndBranch(repo: repoPath, path: checkout.path, branch: checkout.branch, force: false)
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

    if remember, placement == nil, !project.isRemote { rememberLaunch(launch, agent: agent, in: projectID) }
    // Only take focus/selection if the user is still looking at this project's new chat.
    let stillHere = isShowingNewChat(for: projectID)
    let thread: ThreadInfo
    // The agent can be turned off (or the session host lost) while files were checked or the
    // worktree cut. Its thread is still made, with the message left in its composer under
    // the "agent unavailable" banner: sent now, a disabled session would drop it.
    if !resolvedSpec(agent).enabled {
      thread = createThread(
        in: currentProject, agent: agent, cwd: checkout?.path, branch: checkout?.branch, isWorktree: checkout != nil,
        launch: launch, worktreeBaseSHA: checkout?.start, freshWorktree: checkout?.token,
        placement: placement, select: stillHere)
      drafts[thread.id] = text.isEmpty ? nil : text
      if !attachments.isEmpty { setComposerAttachments(attachments, for: thread.id) }
      draftRestores[thread.id, default: 0] += 1
    } else if attachments.isEmpty {
      thread = startThread(
        in: currentProject, agent: agent, cwd: checkout?.path, branch: checkout?.branch, isWorktree: checkout != nil,
        firstMessage: text, launch: launch, worktreeBaseSHA: checkout?.start, freshWorktree: checkout?.token,
        placement: placement, select: stillHere)
    } else {
      // Attachments go through the composer's own send, which records the submission like any other prompt.
      thread = createThread(
        in: currentProject, agent: agent, cwd: checkout?.path, branch: checkout?.branch, isWorktree: checkout != nil,
        launch: launch, worktreeBaseSHA: checkout?.start, freshWorktree: checkout?.token,
        placement: placement, select: stillHere)
      drafts[thread.id] = text.isEmpty ? nil : text
      setComposerAttachments(attachments, for: thread.id)
      draftRestores[thread.id, default: 0] += 1
      submitComposerDraft(text, in: session(for: thread, cachedItems: []))
    }
    // A chat started here is a unified chat from its first frame on: the thread view reads
    // this in the same update that shows it.
    setUnified(thread, true)
    if stillHere { focusComposer(thread.id) }
    return nil
  }
}
