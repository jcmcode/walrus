import Foundation
import WalrusCore

/// Rambles: the user rambles, a hidden read-only planner session turns it into proposed
/// agent tasks, and each approved task starts right away as an ordinary thread in its own
/// worktree. Tasks never wait on each other (ordered work is one task with steps). Once
/// every task has started, the ramble deletes itself; its sessions keep its title as a label.
extension AppModel {
  // MARK: - Queries

  func ramble(_ id: UUID?) -> Ramble? {
    guard let id else { return nil }
    return rambles.first { $0.id == id }
  }

  /// A project's rambles, newest first.
  func rambles(in projectID: UUID) -> [Ramble] {
    rambles.filter { $0.projectID == projectID && !$0.archived }.sorted { $0.created > $1.created }
  }

  var openRamble: Ramble? { ramble(openRambleID) }

  /// The planner's session if it is already live. Cheap and safe for a view's `body`, unlike
  /// `plannerSession(for:)`, which reads the planner's transcript from disk on first use.
  func livePlannerSession(for ramble: Ramble) -> ThreadSession? {
    ramble.plannerThreadID.flatMap { existingSession($0) }
  }

  /// Bring the planner's session up with its transcript read off the main thread
  /// (`loadSession`); a view calls it from `.task` and then sees `livePlannerSession`.
  func loadPlannerSession(for ramble: Ramble) async {
    guard let id = ramble.plannerThreadID, existingSession(id) == nil,
      let thread = threadInfo(for: id) else { return }
    _ = await loadSession(for: thread)
  }

  func plannerSession(for ramble: Ramble) -> ThreadSession? {
    guard let id = ramble.plannerThreadID, let t = threadInfo(for: id) else { return nil }
    return existingSession(id) ?? session(for: t)
  }

  /// Agents that can run tasks, with whatever models/efforts their sessions advertised.
  /// Asks the session host synchronously (up to a second): never read it from a view's
  /// `body`, which re-runs on every redraw. Views read `cachedAgentOffers`.
  var rambleAgentOffers: [AgentOffer] {
    if let host = sessionHost, let offers = try? host.offers() { return offers }
    return localAgentOffers
  }

  private var localAgentOffers: [AgentOffer] {
    availableAgents.map { subagentCoordinator.offer(for: $0) }
  }

  /// For pickers: the host's offers fetched in the background (`refreshStatusOffers`, which
  /// the view calls on appear), else the local catalog. Never blocks on the session host.
  var cachedAgentOffers: [AgentOffer] { statusOffers ?? localAgentOffers }

  /// The planner agent: the configured one when enabled, else the default agent, else
  /// any installed one.
  var plannerAgentSpec: AgentSpec? {
    let available = availableAgents
    return config.agents.first { $0.id == config.planner.agent && $0.enabled }
      ?? available.first { $0.id == config.defaultAgent } ?? available.first
  }

  // MARK: - Lifecycle

  /// Nil when the project is on another device (see `rambleTarget`).
  @discardableResult
  func newRamble(in project: Project) -> Ramble? {
    if refusesRemote(project.isRemote) { return nil }
    if project.id != spaces.active { switchProject(project.id) }
    leaveBoards()
    // Reuse an untouched ramble instead of piling up empty ones.
    if let empty = rambles(in: project.id).first(where: { $0.entries.isEmpty && $0.tasks.isEmpty }) {
      openRambleID = empty.id
      return empty
    }
    let d = Ramble(projectID: project.id)
    rambles.append(d)
    openRambleID = d.id
    persist()
    return d
  }

  /// Header picker: aim an untouched ramble at another project (see `Ramble.canRetarget`).
  /// Retargets in place (same id, so an unsent draft survives). The ramble lives in its project's
  /// workspace, so the view follows it there, keeping each layout to its own project's panes.
  func retargetRamble(_ id: UUID, to projectID: UUID) {
    guard var d = ramble(id), d.projectID != projectID,
      localProjects.contains(where: { $0.id == projectID })
    else { return }
    guard d.retarget(to: projectID) else { return }
    updateRamble(id) { $0 = d }
    switchProject(projectID)  // closes a ramble that isn't the new project's...
    openRambleID = id  // ...so reopen it
  }

  func openRamble(_ id: UUID) {
    guard let d = ramble(id) else { return }
    if refusesRemote(projects.first { $0.id == d.projectID }?.isRemote == true) { return }
    if d.projectID != spaces.active { switchProject(d.projectID) }
    leaveBoards()
    openRambleID = id
    showMainWindow()
  }

  func closeRamble() { openRambleID = nil }

  /// Top-bar button: close the open ramble, else reopen this project's latest one, else start one.
  func toggleRamble() {
    if openRambleID != nil { return closeRamble() }
    guard let p = rambleTarget else { return }
    if let latest = rambles(in: p.id).first { openRamble(latest.id) } else { newRamble(in: p) }
  }

  func updateRamble(_ id: UUID, _ change: (inout Ramble) -> Void) {
    guard let i = rambles.firstIndex(where: { $0.id == id }) else { return }
    var d = rambles[i]
    change(&d)
    // Compare before stamping the date: a fresh `updated` always differs, which made every
    // no-op call rewrite `rambles` (re-rendering the board) and persist.
    guard d != rambles[i] else { return }
    discardRambleReceipts(in: rambles[i], keeping: d)
    d.updated = Date()
    rambles[i] = d
    persist()
  }

  func updateTask(_ key: String, in id: UUID, _ change: (inout RambleTask) -> Void) {
    updateRamble(id) { d in
      guard let i = d.tasks.firstIndex(where: { $0.key == key }) else { return }
      change(&d.tasks[i])
    }
  }

  /// A card that finishes, fails or disappears releases its claim even if the checkout stays.
  func discardRambleReceipts(in old: Ramble, keeping new: Ramble? = nil) {
    for task in old.tasks {
      guard let id = task.worktreeLaunchID, new?.task(task.key)?.worktreeLaunchID != id else { continue }
      FreshWorktrees.Recovery(launchID: id, stateURL: store.stateURL).discard()
    }
  }

  /// Delete the ramble and its planner. Sessions it launched stay as normal threads
  /// (they keep `rambleTitle`).
  func deleteRamble(_ id: UUID) {
    guard let d = ramble(id) else { return }
    if let pid = d.plannerThreadID, let t = threadInfo(for: pid) { deleteThread(t) }
    for t in threads where t.rambleID == id {
      existingSession(t.id)?.updateThread { $0.rambleID = nil; $0.rambleTaskKey = nil }
      if let i = threads.firstIndex(where: { $0.id == t.id }) {
        threads[i].rambleID = nil
        threads[i].rambleTaskKey = nil
      }
    }
    discardRambleReceipts(in: d)
    rambles.removeAll { $0.id == id }
    rambleNotices[id] = nil
    if openRambleID == id { openRambleID = nil }
    persist()
  }

  // MARK: - Planner

  /// Send new ramble text to the planner (starting it on the first submission).
  /// False when nothing was sent, so the composer keeps the text.
  @discardableResult
  func submitRamble(_ id: UUID, text raw: String) -> Bool {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, !ramblePreparing.contains(id), var d = ramble(id),
      let project = projects.first(where: { $0.id == d.projectID })
    else { return false }
    rambleNotices[id] = nil
    // A planner that never got its brief (quit mid-prep) can't take a follow-up: restart it.
    if let pid = d.plannerThreadID, !d.plannerBriefed {
      if let t = threadInfo(for: pid) { deleteThread(t) }
      d.plannerThreadID = nil
    }
    d.entries.append(RambleEntry(text: text))
    d.draft = nil
    d.pendingRevision = true

    let planner: ThreadSession
    let message: String
    if let s = plannerSession(for: d) {
      planner = s
      message = RamblePlanner.followUpMessage(ramble: text, board: d)
    } else {
      guard let spec = plannerAgentSpec else {
        rambleNotices[id] = "Enable an agent in Settings to organize rambles."
        return false
      }
      // Walrus's own folder, not the project: planner sessions stay out of the project's
      // agent history and don't load its AGENTS.md. The brief says where the project is.
      try? FileManager.default.createDirectory(at: Paths.rambleDir, withIntermediateDirectories: true)
      var t = ThreadInfo(
        projectID: project.id, agent: spec.id, title: "Planner: \(d.title)", cwd: Paths.rambleDir.path)
      t.isRamblePlanner = true
      t.rambleID = id
      if spec.id == config.planner.agent {
        t.model = config.planner.model
        t.settings = config.planner.effort.map { ["effort": $0] }
      }
      threads.append(t)
      d.plannerThreadID = t.id
      let session = session(for: t, cachedItems: [])
      updateRamble(id) { $0 = d }
      // Everything rambled so far, so a restarted planner starts with the full picture.
      let all = d.entries.map(\.text).joined(separator: "\n\n")
      let host = sessionHost
      let localAgents = localAgentOffers
      let defaultAgent = preferredAgent(for: project)
      let (name, path) = (project.name, project.path)
      let plannerID = t.id
      ramblePreparing.insert(id)
      Task {
        // Asked in the background (as `rambleAgentOffers` would, without blocking the submit).
        let agents = (try? await host?.fetchOffers()) ?? localAgents
        let brief = await Task.detached(priority: .userInitiated) {
          let files = FileIndex.list(cwd: path, limit: 20000)
          let instructions = ["AGENTS.md", "CLAUDE.md", "GEMINI.md"].filter {
            FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent($0))
          }
          return RambleProjectBrief(name: name, path: path, files: files, instructionFiles: instructions)
        }.value
        // Restarted, stopped or deleted while the brief was being built: this planner is gone.
        guard ramblePreparing.remove(id) != nil, self.ramble(id)?.plannerThreadID == plannerID else { return }
        updateRamble(id) { $0.plannerBriefed = true }
        session.send(
          RamblePlanner.initialMessage(ramble: all, project: brief, agents: agents, defaultAgent: defaultAgent))
      }
      return true
    }
    updateRamble(id) { $0 = d }
    planner.send(message)
    return true
  }

  /// Stop button: cancel the planner's turn, or abandon a planner still being prepared
  /// (the next submission starts a fresh one with every entry).
  func stopPlanner(_ id: UUID) {
    if ramblePreparing.remove(id) != nil {
      resetPlanner(id)
    } else if let d = ramble(id), let s = plannerSession(for: d) {
      s.cancel()
    }
    updateRamble(id) { $0.pendingRevision = false }
  }

  /// Forget the planner session (e.g. to switch it to another agent). The next submission
  /// starts a fresh planner with every entry so far.
  func resetPlanner(_ id: UUID) {
    guard let d = ramble(id), let pid = d.plannerThreadID else { return }
    if let t = threadInfo(for: pid) { deleteThread(t) }
    updateRamble(id) {
      $0.plannerThreadID = nil
      $0.plannerBriefed = false
    }
  }

  func rambleTurnEnded(_ info: ThreadInfo, stopReason: String?, reply: String? = nil) {
    guard let id = info.rambleID, ramble(id) != nil else { return }
    if info.isRamblePlanner == true {
      applyPlannerReply(id, stopReason: stopReason, reply: reply)
    } else if let key = info.rambleTaskKey {
      // A turn that ended normally means the prompt went out; a cancel may have beaten it.
      if stopReason != "cancelled" { updateTask(key, in: id) { $0.dispatched = true } }
      reconcileRamble(id)
    }
  }

  /// Fold the planner's latest reply into the board.
  private func applyPlannerReply(_ id: UUID, stopReason: String?, reply: String?) {
    guard let d = ramble(id), let s = plannerSession(for: d) else { return }
    guard stopReason != "cancelled" else {
      updateRamble(id) { $0.pendingRevision = false }  // the user stopped it on purpose
      reconcileRamble(id)
      return
    }
    let reply = reply ?? s.latestAssistantReply
    guard let proposal = RamblePlanner.parse(reply) else {
      rambleNotices[id] = "The planner replied without a plan. Ask it to “send the full plan”."
      return
    }
    rambleNotices[id] = nil
    let agents = availableAgents.map(\.id)
    let defaultAgent = projects.first { $0.id == d.projectID }.map { preferredAgent(for: $0) }
      ?? config.defaultAgent
    updateRamble(id) {
      RamblePlanner.apply(proposal, to: &$0, agents: agents, defaultAgent: defaultAgent)
      $0.pendingRevision = false
    }
    if let pid = d.plannerThreadID, let title = ramble(id)?.title {
      existingSession(pid)?.updateThread { $0.title = "Planner: \(title)" }
    }
    reconcileRamble(id)  // a revision that drops the last proposal finishes the ramble
  }

  /// A ramble is a means to an end: once every task it kept has started (and the planner
  /// isn't mid-revision), delete it and show one of its sessions.
  func finishRambleIfDone(_ id: UUID) {
    guard let d = ramble(id), RambleScheduler.isFinished(d), !ramblePreparing.contains(id) else { return }
    if let pid = d.plannerThreadID, let s = existingSession(pid), s.isBusy || !s.queued.isEmpty { return }

    let wasOpen = openRambleID == id
    let first = d.tasks.compactMap(\.threadID).first { threadInfo(for: $0) != nil }
    deleteRamble(id)
    if wasOpen, let first { selection = first }
  }

  // MARK: - Tasks

  func approveAll(in id: UUID) {
    for t in ramble(id)?.tasks ?? [] where t.status == .proposed { approveTask(t.key, in: id) }
  }

  func dismissTask(_ key: String, in id: UUID) {
    updateTask(key, in: id) {
      guard $0.status == .proposed else { return }
      $0.status = .dismissed
      $0.worktreeLaunchID = nil
    }
    reconcileRamble(id)  // dismissing the last proposal can finish the ramble
  }

  func restoreTask(_ key: String, in id: UUID) {
    updateTask(key, in: id) { if $0.status == .dismissed { $0.status = .proposed } }
  }

  /// Start a proposed task now, in its own worktree.
  func approveTask(_ key: String, in id: UUID) {
    guard let d = ramble(id), let task = d.task(key), task.status == .proposed,
      let project = projects.first(where: { $0.id == d.projectID })
    else { return }
    let launchID = task.worktreeLaunchID ?? UUID()
    let recovery = FreshWorktrees.Recovery(launchID: launchID, stateURL: store.stateURL)
    // Never swap in another provider: a disabled agent sends the card back for reassignment.
    guard config.agent(task.agent)?.enabled == true else {
      updateTask(key, in: id) {
        $0.status = .proposed
        $0.worktreeLaunchID = nil
        $0.launchError = "\(agentName(task.agent)) isn't enabled. Pick another agent."
      }
      return
    }
    let plan = RambleScheduler.launchPlan(for: task)
    updateTask(key, in: id) {
      $0.status = .launching
      $0.launchError = nil
      // A retry needs the branch to find the checkout and the launch ID to find its receipt.
      $0.branch = plan.branch
      $0.worktreeLaunchID = launchID
    }
    let root = config.worktreeRoot
    let store = self.store
    Task {
      let savedLaunch = await Task.detached {
        store.withSavedRambleLaunch(launchID, task: key, in: id, branch: plan.branch, project: project) {
          Git.addOrReuseWorktree(from: project.path, newBranch: plan.branch, root: root, recovery: recovery)
        }
      }.value
      guard let made = savedLaunch else {
        updateTask(key, in: id) { $0.retryUnsavedLaunch(launchID, branch: plan.branch) }
        return
      }
      var created = made.map(\.worktree)
      let reused = (try? made.get().reused) ?? false
      // Only reuse a checkout nobody runs in: two cards given the same branch must not share one.
      if reused, case .success(let wt) = created, threads.contains(where: { $0.cwd == wt.path }) {
        created = .failure(GitError("Branch “\(plan.branch)” is already used by another session. Pick another branch."))
      }
      // The ramble may have been deleted, or the task dismissed, while git ran.
      guard let current = self.ramble(id)?.task(key), current.status == .launching,
        current.worktreeLaunchID == launchID
      else {
        // The card could have disappeared before git wrote its receipt.
        recovery.discard()
        if case .success(let wt) = created, !reused { _ = await Task.detached { [skills = projectSkills.store] in Git.discardUnusedWorktree(wt, skills: skills) }.value }
        return
      }
      // Disabled while git ran: don't start it on an inert agent; hand the card back.
      if case .success(let wt) = created, config.agent(task.agent)?.enabled != true {
        if !reused { _ = await Task.detached { [skills = projectSkills.store] in Git.discardUnusedWorktree(wt, skills: skills) }.value }
        updateTask(key, in: id) {
          $0.status = .proposed
          $0.branch = nil
          $0.worktreeLaunchID = nil
          $0.launchError = "\(agentName(task.agent)) was disabled. Pick another agent."
        }
        return
      }
      switch created {
      case .success(let wt):
        var t = ThreadInfo(
          projectID: project.id, agent: task.agent, title: task.title, cwd: wt.path,
          branch: wt.branch, isWorktree: true, worktreeBaseSHA: reused ? nil : wt.head)
        t.model = task.model
        t.settings = task.effort.map { ["effort": $0] }
        t.rambleID = id
        t.rambleTaskKey = key
        t.rambleTitle = self.ramble(id)?.title
        // Consume the claim before releasing the launch ID. Setup carries this identity
        // through the copy and command, even if the checkout moves after the claim.
        let folder = FreshWorktrees.claimedFolder(wt.freshToken, at: wt.path)
        threads.append(t)
        updateTask(key, in: id) {
          $0.status = .started
          $0.threadID = t.id
          $0.branch = wt.branch
          $0.worktreeLaunchID = nil
        }
        runWorktreeSetup(for: t, claimedFolder: folder)
        if folder == nil { noteWorktreeSetupNotRun(for: t) }
        session(for: t, cachedItems: []).send(plan.prompt)
        reconcileRamble(id)
      case .failure(let e):
        updateTask(key, in: id) {
          $0.status = .proposed
          $0.worktreeLaunchID = nil
          $0.launchError = e.message
        }
      }
    }
  }

  /// Note sessions that took their first prompt, then delete the ramble if it's done.
  /// Run after board transitions and on each activity tick.
  func reconcileRamble(_ id: UUID) {
    if let d = ramble(id) {
      let sent = d.tasks.filter { t in
        guard t.status == .started, !t.dispatched, let tid = t.threadID else { return false }
        // Deleted by the user: nothing left to protect.
        guard threadInfo(for: tid) != nil else { return true }
        let status = existingSession(tid)?.status
        return status == .working || status == .needsInput
      }.map(\.key)
      if !sent.isEmpty {
        updateRamble(id) { r in
          for i in r.tasks.indices where sent.contains(r.tasks[i].key) { r.tasks[i].dispatched = true }
        }
      }
    }
    finishRambleIfDone(id)
  }

  /// Send a started task's first prompt again (it never went out: the app quit or the
  /// agent failed to start).
  func resendTaskPrompt(_ key: String, in id: UUID) {
    guard let t = ramble(id)?.task(key), t.status == .started, !t.dispatched,
      let tid = t.threadID, let info = threadInfo(for: tid)
    else { return }
    let s = session(for: info)
    guard !s.isBusy, s.queued.isEmpty else { return }
    s.send(RambleScheduler.launchPlan(for: t).prompt)
  }

  func reconcileRambles() {
    for r in rambles { reconcileRamble(r.id) }
  }

  /// Status of a started task's thread, for the board.
  func taskThread(_ task: RambleTask) -> ThreadInfo? {
    task.threadID.flatMap { threadInfo(for: $0) }
  }
}
