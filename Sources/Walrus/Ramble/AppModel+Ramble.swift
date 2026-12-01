import Foundation
import WalrusCore

/// Rambles: the user rambles, a hidden read-only planner session turns it into proposed
/// agent tasks, and approved tasks start as ordinary threads in their own worktrees
/// (dependents wait for their dependencies, then branch from them). Once every task has
/// started, the ramble deletes itself; its sessions keep its title as a label.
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

  func plannerSession(for ramble: Ramble) -> ThreadSession? {
    guard let id = ramble.plannerThreadID, let t = threadInfo(for: id) else { return nil }
    return existingSession(id) ?? session(for: t)
  }

  /// Agents that can run tasks, with whatever models/efforts their sessions advertised.
  var rambleAgentOffers: [AgentOffer] {
    config.agents.filter(\.enabled).map { subagentCoordinator.offer(for: $0) }
  }

  /// The planner agent: the configured one when enabled, else the default agent.
  var plannerAgentSpec: AgentSpec? {
    let enabled = config.agents.filter(\.enabled)
    return enabled.first { $0.id == config.planner.agent }
      ?? enabled.first { $0.id == config.defaultAgent } ?? enabled.first
  }

  // MARK: - Lifecycle

  @discardableResult
  func newRamble(in project: Project) -> Ramble {
    if project.id != spaces.active { switchProject(project.id) }
    // Reuse an untouched ramble instead of piling up empty ones.
    if let empty = rambles(in: project.id).first(where: { $0.entries.isEmpty && $0.tasks.isEmpty }) {
      openRambleID = empty.id
      return empty
    }
    let d = Ramble(projectID: project.id)
    rambles.append(d)
    openRambleID = d.id
    githubProject = nil
    persist()
    return d
  }

  func openRamble(_ id: UUID) {
    guard let d = ramble(id) else { return }
    if d.projectID != spaces.active { switchProject(d.projectID) }
    githubProject = nil
    openRambleID = id
    showMainWindow()
  }

  func closeRamble() { openRambleID = nil }

  /// Top-bar button: close the open ramble, else reopen this project's latest one, else start one.
  func toggleRamble() {
    if openRambleID != nil { return closeRamble() }
    guard let p = newThreadTarget else { return }
    if let latest = rambles(in: p.id).first { openRamble(latest.id) } else { newRamble(in: p) }
  }

  func updateRamble(_ id: UUID, _ change: (inout Ramble) -> Void) {
    guard let i = rambles.firstIndex(where: { $0.id == id }) else { return }
    var d = rambles[i]
    change(&d)
    d.updated = Date()
    guard d != rambles[i] else { return }
    rambles[i] = d
    persist()
  }

  func updateTask(_ key: String, in id: UUID, _ change: (inout RambleTask) -> Void) {
    updateRamble(id) { d in
      guard let i = d.tasks.firstIndex(where: { $0.key == key }) else { return }
      change(&d.tasks[i])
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
      let agents = rambleAgentOffers
      let defaultAgent = config.agent(config.defaultAgent)?.enabled == true ? config.defaultAgent : spec.id
      let (name, path) = (project.name, project.path)
      let plannerID = t.id
      ramblePreparing.insert(id)
      Task {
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

  /// The planner is read-only: let it read the project (outside its own folder), refuse
  /// anything else, including leaving plan mode.
  func answerPlannerPermission(_ session: ThreadSession) {
    guard let p = session.permission else { return }
    let readOnly = ["read", "search"].contains(p.tool?.kind ?? "")
    let pick =
      readOnly
      ? p.options.first { $0.kind == "allow_once" } ?? p.options.first { $0.kind.hasPrefix("allow") }
      : p.options.first { $0.kind == "reject_once" } ?? p.options.first { $0.kind.hasPrefix("reject") }
    if let pick {
      session.respond(promptID: p.id, optionID: pick.id)
    } else {
      session.cancel()  // nothing safe to choose: stop the turn rather than leave it waiting
    }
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

  func rambleTurnEnded(_ info: ThreadInfo, stopReason: String?) {
    guard let id = info.rambleID, ramble(id) != nil else { return }
    if info.isRamblePlanner == true {
      applyPlannerReply(id, stopReason: stopReason)
    } else if let key = info.rambleTaskKey {
      let done = RambleScheduler.countsAsCompletion(stopReason: stopReason)
      updateTask(key, in: id) {
        $0.dispatched = true  // a turn ended, so the prompt went out
        if done { $0.completed = true }
      }
      reconcileRamble(id)
    }
  }

  /// Fold the planner's latest reply into the board.
  private func applyPlannerReply(_ id: UUID, stopReason: String?) {
    guard let d = ramble(id), let s = plannerSession(for: d) else { return }
    guard stopReason != "cancelled" else {
      updateRamble(id) { $0.pendingRevision = false }  // the user stopped it on purpose
      reconcileRamble(id)
      return
    }
    let reply = Self.lastReply(in: s.items)
    guard let proposal = RamblePlanner.parse(reply) else {
      rambleNotices[id] = "The planner replied without a plan. Ask it to “send the full plan”."
      return
    }
    rambleNotices[id] = nil
    let agents = config.agents.filter(\.enabled).map(\.id)
    updateRamble(id) {
      RamblePlanner.apply(proposal, to: &$0, agents: agents, defaultAgent: config.defaultAgent)
      $0.pendingRevision = false
    }
    if let pid = d.plannerThreadID, let title = ramble(id)?.title {
      existingSession(pid)?.updateThread { $0.title = "Planner: \(title)" }
    }
    reconcileRamble(id)  // a revision can drop a queued task's last blocker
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

  /// The assistant text after the last user message (a reply may be split by tool calls).
  static func lastReply(in items: [ChatItem]) -> String {
    let start = (items.lastIndex { $0.kind == .user } ?? -1) + 1
    guard start < items.count else { return "" }
    return items[start...].filter { $0.kind == .assistant }.map(\.text).joined(separator: "\n\n")
  }

  // MARK: - Tasks

  /// Approve a task (and the proposed tasks it depends on), then start whatever is ready.
  func approveTask(_ key: String, in id: UUID) {
    guard let d = ramble(id) else { return }
    let keys = Set(RambleScheduler.approvalSet(for: key, in: d))
    updateRamble(id) { d in
      for i in d.tasks.indices where keys.contains(d.tasks[i].key) {
        d.tasks[i].status = .queued
        d.tasks[i].launchError = nil
      }
    }
    reconcileRamble(id)
  }

  func approveAll(in id: UUID) {
    updateRamble(id) { d in
      for i in d.tasks.indices where d.tasks[i].status == .proposed {
        d.tasks[i].status = .queued
        d.tasks[i].launchError = nil
      }
    }
    reconcileRamble(id)
  }

  func dismissTask(_ key: String, in id: UUID) {
    updateTask(key, in: id) { if $0.status == .proposed || $0.status == .queued { $0.status = .dismissed } }
    reconcileRamble(id)  // a dismissed dependency no longer blocks; the last proposal may be gone
  }

  func restoreTask(_ key: String, in id: UUID) {
    updateTask(key, in: id) { if $0.status == .dismissed { $0.status = .proposed } }
  }

  /// Back from queued to proposed (only before it launches).
  func unqueueTask(_ key: String, in id: UUID) {
    updateTask(key, in: id) { if $0.status == .queued { $0.status = .proposed } }
  }

  /// Start a queued task now, ignoring unfinished dependencies.
  func startTaskNow(_ key: String, in id: UUID) {
    updateTask(key, in: id) { if $0.status == .proposed { $0.status = .queued } }
    launchRambleTask(key, in: id)
  }

  /// Let dependents of a running task start without waiting for its turn to end.
  func markTaskDone(_ key: String, in id: UUID) {
    updateTask(key, in: id) { $0.completed = true }
    reconcileRamble(id)
  }

  func scheduleRamble(_ id: UUID) {
    guard let d = ramble(id) else { return }
    for t in RambleScheduler.ready(in: d) { launchRambleTask(t.key, in: id) }
  }

  /// Create the task's worktree (from its first dependency's branch, else the project HEAD)
  /// and start it as a normal thread in the agent's auto mode.
  private func launchRambleTask(_ key: String, in id: UUID) {
    guard let d = ramble(id), let task = d.task(key), task.status == .queued,
      let project = projects.first(where: { $0.id == d.projectID })
    else { return }
    // Never swap in another provider: a disabled agent sends the card back for reassignment.
    guard config.agent(task.agent)?.enabled == true else {
      updateTask(key, in: id) {
        $0.status = .proposed
        $0.launchError = "\(config.agent(task.agent)?.name ?? task.agent) isn't enabled. Pick another agent."
      }
      return
    }
    let byID = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let plan = RambleScheduler.launchPlan(for: task, in: d, projectPath: project.path, threads: byID)
    updateTask(key, in: id) {
      $0.status = .launching
      $0.launchError = nil
      // Saved before git runs, so a quit mid-launch retries the same branch and reuses the
      // checkout it may already have made.
      $0.branch = plan.branch
    }
    let root = config.worktreeRoot
    Task {
      let made = await Task.detached {
        Git.addOrReuseWorktree(from: plan.baseCWD, newBranch: plan.branch, root: root, base: plan.baseRef)
      }.value
      let created = made.map(\.worktree)
      let reused = (try? made.get().reused) ?? false
      // The ramble may have been deleted, or the task dismissed, while git ran.
      guard self.ramble(id)?.task(key)?.status == .launching else {
        if case .success(let wt) = created, !reused { _ = await Task.detached { Git.discardUnusedWorktree(wt) }.value }
        return
      }
      // Disabled while git ran: don't start it on an inert agent; hand the card back.
      if case .success(let wt) = created, config.agent(task.agent)?.enabled != true {
        if !reused { _ = await Task.detached { Git.discardUnusedWorktree(wt) }.value }
        updateTask(key, in: id) {
          $0.status = .proposed
          $0.branch = nil
          $0.launchError = "\(config.agent(task.agent)?.name ?? task.agent) was disabled. Pick another agent."
        }
        return
      }
      switch created {
      case .success(let wt):
        var t = ThreadInfo(
          projectID: project.id, agent: task.agent, title: task.title, cwd: wt.path,
          branch: wt.branch, isWorktree: true)
        t.model = task.model
        t.settings = task.effort.map { ["effort": $0] }
        t.rambleID = id
        t.rambleTaskKey = key
        t.rambleTitle = self.ramble(id)?.title
        threads.append(t)
        updateTask(key, in: id) {
          $0.status = .started
          $0.threadID = t.id
          $0.branch = wt.branch
          $0.sentPrompt = plan.prompt
        }
        persist()
        session(for: t, cachedItems: []).send(plan.prompt)
        reconcileRamble(id)
      case .failure(let e):
        updateTask(key, in: id) {
          $0.status = .proposed
          $0.launchError = e.message
        }
      }
    }
  }

  /// Launch whatever became ready, note sessions that took their first prompt, then delete
  /// the ramble if it's done. Run after every board transition and on each activity tick.
  func reconcileRamble(_ id: UUID) {
    scheduleRamble(id)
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
    s.send(t.sentPrompt ?? t.prompt)
  }

  func reconcileRambles() {
    for r in rambles { reconcileRamble(r.id) }
  }

  /// Status of a started task's thread, for the board.
  func taskThread(_ task: RambleTask) -> ThreadInfo? {
    task.threadID.flatMap { threadInfo(for: $0) }
  }
}
