import Foundation
import WalrusCore

/// One Status run in flight for a project.
struct StatusRun {
  let id = UUID()
  let started: Date
  let agentName: String
  let requestedModel: String?
  /// From the run's settings, fixed when it starts.
  let timeout: TimeInterval

  init(agentName: String, requestedModel: String?, timeout: TimeInterval, started: Date = Date()) {
    self.agentName = agentName
    self.requestedModel = requestedModel
    self.timeout = timeout
    self.started = started
  }
  var digestTask: Task<StatusDigest.CacheRead?, Never>?
  var coverageKnown = false
  var corruptCaches: [UUID: StatusDigest.CacheVersion] = [:]
  var unreadableTranscripts = 0
  var transcriptWarning: String? {
    guard unreadableTranscripts > 0 else { return nil }
    return "Couldn't read \(unreadableTranscripts) saved transcript\(unreadableTranscripts == 1 ? "" : "s")."
  }
  /// The hidden read-only thread, once the digest is built.
  var threadID: UUID?
  var refs: [String: StatusDigest.ThreadRef] = [:]
  var threadCount = 0
  var eligibleCount = 0
  var latestActivity: Date?
}

/// Status reads cached transcripts and live permission state to report what needs a decision,
/// needs work, or is blocked. A disposable read-only session writes the report.
extension AppModel {
  static let statusTickInterval: TimeInterval = 20

  // MARK: - Queries

  /// The master switch (Settings › Status). Off hides the feature everywhere but Settings.
  var statusFeatureOn: Bool { config.status.enabled }

  func statusSettings(for project: Project) -> StatusSettings { project.status?.settings ?? config.status.defaults }

  /// Master switch and the project's own switch.
  func isStatusOn(for project: Project) -> Bool { config.status.enabled && project.status?.isOn != false }

  func statusReport(for projectID: UUID) -> ProjectStatus? { projects.first { $0.id == projectID }?.status }

  /// Newest activity across a project's open threads, judged without reading transcripts:
  /// the index entry or the transcript cache, whichever changed last. Compare at the
  /// same Unix timestamp precision as the persisted watermark.
  func statusLatestActivity(in projectID: UUID, onlyWhenActive: Bool) throws -> Date? {
    try Self.latestActivity(
      StatusDigest.openThreads(threads, in: projectID),
      ignoring: statusIgnoredCaches(projectID, onlyWhenActive: onlyWhenActive), store: store)
  }

  private nonisolated static func latestActivity(
    _ open: [ThreadInfo], ignoring: [UUID: StatusDigest.CacheVersion], store: Store
  ) throws -> Date? {
    try StatusDigest.latestActivity(of: open, ignoring: ignoring, modified: store.transcriptModified)
      .map { Date(timeIntervalSince1970: $0.timeIntervalSince1970) }
  }

  /// Only an "only when active" schedule skips caches it already found corrupt.
  private func statusIgnoredCaches(_ projectID: UUID, onlyWhenActive: Bool) -> [UUID: StatusDigest.CacheVersion] {
    onlyWhenActive ? statusCorruptCaches[projectID] ?? [:] : [:]
  }

  func isStatusRunning(_ projectID: UUID) -> Bool { statusRuns[projectID] != nil }

  /// What a run in flight is doing, for the popover: "Reading 12 threads" while the digest is
  /// built, then "Claude · sonnet is writing the report". Nil when nothing is running.
  func statusRunProgress(_ projectID: UUID) -> (phase: String, started: Date)? {
    guard let run = statusRuns[projectID] else { return nil }
    guard run.threadID != nil else { return ("Reading saved transcripts", run.started) }
    let who = [run.agentName, run.requestedModel].compactMap { $0 }.joined(separator: " · ")
    let threads = run.threadCount == 1 ? "1 thread" : "\(run.threadCount) threads"
    return ("\(who) is reviewing \(threads)", run.started)
  }

  /// The thread changed after the report read it: same activity signal as the scheduler (index
  /// entry or transcript cache, whichever is newer), so a plain reply counts too. The cache
  /// times come from `statusTranscriptsChanged`, which stats off the main thread; a view's
  /// `body` must not stat files.
  func statusThreadChanged(_ info: ThreadInfo, since report: StatusReport, changedTranscripts: Set<UUID>) -> Bool {
    info.updated > (report.readAt ?? report.generated) || changedTranscripts.contains(info.id)
  }

  /// The threads whose transcript cache was written after `report` read them.
  func statusTranscriptsChanged(_ ids: [UUID], since report: StatusReport) async -> Set<UUID> {
    let read = report.readAt ?? report.generated
    let store = self.store
    return await Task.detached(priority: .utility) {
      Set(ids.filter { id in ((try? store.transcriptModified(id)) ?? nil).map { $0 > read } ?? false })
    }.value
  }

  /// The top-bar badge: threads in the last report that still have something open. A thread
  /// archived or deleted since the run no longer counts (the popover still lists it, dimmed).
  func statusOpenCount(for project: Project) -> Int {
    guard let report = project.status?.report else { return 0 }
    return report.threads.filter { entry in entry.threadID.map(isAvailable) ?? true }.count
  }

  /// The configured agent when enabled, else the default agent.
  func statusAgentSpec(_ settings: StatusSettings) -> AgentSpec? {
    let enabled = config.agents.filter(\.enabled)
    return enabled.first { $0.id == settings.agent }
      ?? enabled.first { $0.id == config.defaultAgent } ?? enabled.first
  }

  /// Why the chosen agent can't run Status as configured, for an inline warning.
  func statusAgentWarning(_ settings: StatusSettings) -> String? {
    StatusAgentCheck.warning(
      agent: settings.agent, agents: config.agents, fallback: statusAgentSpec(settings),
      knownModes: knownAgentModes)
  }

  /// Bundled sessions report their modes to the host. Its latest catalog takes precedence
  /// over the copy the GUI loaded at launch, including when the host has no modes on record.
  func knownAgentModes(_ id: String) -> [SessionChoice]? {
    if let offer = statusOffers?.first(where: { $0.id == id }) {
      return offer.modes.isEmpty ? nil : offer.modes
    }
    return subagentCoordinator.knownModes(agent: id)
  }

  /// Whether an "only when active" schedule is idle: nothing changed since the last run it
  /// covered. The transcripts are stat-ed off the main thread, so the settings view fills this
  /// in from `.task` and shows the schedule without it until then.
  func statusWaitingForActivity(for project: Project) async -> Bool {
    let settings = statusSettings(for: project)
    guard settings.onlyWhenActive, settings.intervalMinutes != nil else { return false }
    let open = StatusDigest.openThreads(threads, in: project.id)
    let ignored = statusIgnoredCaches(project.id, onlyWhenActive: true)
    let store = self.store
    let watermark = project.status?.activityWatermark ?? .distantPast
    let latest = await Task.detached(priority: .utility) { () -> Date?? in
      do { return .some(try Self.latestActivity(open, ignoring: ignored, store: store)) } catch { return nil }
    }.value
    // An unknown mtime requires another scan when the interval elapses.
    guard let latest else { return false }
    return latest.map { $0 <= watermark } ?? true
  }

  // MARK: - Settings

  /// Advertised models/efforts for the pickers. Starts from the local catalog straight away and
  /// asks the session host in the background; views render whatever is cached.
  func refreshStatusOffers() {
    let local = config.agents.filter(\.enabled).map { subagentCoordinator.offer(for: $0) }
    guard let host = sessionHost else {
      statusOffers = local
      return
    }
    if statusOffers == nil { statusOffers = local }
    // One request at a time: a stalled host leaves the local offers in place.
    guard statusOffersTask == nil else { return }
    let generation = statusOffersGeneration
    statusOffersTask = Task { [weak self] in
      let offers = try? await host.fetchOffers()
      guard let self, statusOffersGeneration == generation else { return }
      statusOffersTask = nil
      if let offers { statusOffers = offers }
    }
  }

  /// Agents were edited in Settings. Untouched ones keep what is known about them, which an
  /// open new chat is showing; the rest is fetched once the session host has the new config
  /// (it is sent after a short delay).
  func refreshOffersAfterEdit(from old: [AgentSpec]) {
    if let offers = statusOffers {
      statusOffers = config.agents.filter(\.enabled).map { spec in
        (old.contains(spec) ? offers.first { $0.id == spec.id } : nil) ?? subagentCoordinator.offer(for: spec)
      }
    }
    guard !Snapshots.isIsolatedRun else { return }
    let generation = statusOffersGeneration
    Task { [weak self] in
      try? await Task.sleep(nanoseconds: 1_000_000_000)
      guard let self, statusOffersGeneration == generation else { return }
      refreshStatusOffers()
      await statusOffersTask?.value
      agentOffersRevision += 1
    }
  }

  /// An agent was picked in a new chat: when none of its sessions has said what it offers yet,
  /// have it start once to find out, so its settings show before the first message.
  func lookUpAgentOptions(_ agent: String) {
    guard !Snapshots.isIsolatedRun, !agentOptionLookups.contains(agent), needsOptionsLookup(agent) != nil else { return }
    if let sessionHost, !sessionHost.supports(.optionsLookup) { return }
    agentOptionLookups.insert(agent)
    Task { [weak self] in
      // The model it starts on is known seconds before the last one is: show that meanwhile.
      let early = Task { [weak self] in
        for _ in 0..<5 {
          try await Task.sleep(nanoseconds: 2_000_000_000)
          self?.refreshStatusOffers()
        }
      }
      // While its adapter is being installed nothing can start: keep asking for two minutes.
      for _ in 0..<24 {
        guard let self, let spec = needsOptionsLookup(agent) else { break }
        let installing = await Task.detached(priority: .utility) { AdapterInstaller.needsInstall(spec) }.value
        await askForOptions(spec)
        guard installing, needsOptionsLookup(agent) != nil else { break }
        try? await Task.sleep(nanoseconds: 5_000_000_000)
      }
      early.cancel()
      self?.agentOptionLookups.remove(agent)
    }
  }

  /// `agent`'s spec when a lookup could add to what is known about it.
  private func needsOptionsLookup(_ agent: String) -> AgentSpec? {
    guard let spec = availableAgents.first(where: { $0.id == agent }) else { return nil }
    guard let offer = cachedAgentOffers.first(where: { $0.id == agent }) else { return spec }
    return SubagentCoordinator.needsLookup(offer, of: spec) ? spec : nil
  }

  private func askForOptions(_ spec: AgentSpec) async {
    let generation = statusOffersGeneration
    guard let host = sessionHost else {
      await subagentCoordinator.lookUpOptions(for: spec)
      return refreshStatusOffers()
    }
    // Another agent's lookup finished meanwhile, the agents were edited, or the host doesn't
    // have this one yet (just turned on): ask for the current list rather than show this one.
    guard let offers = try? await host.lookUpOptions(agent: spec.id), statusOffersGeneration == generation,
      offers.contains(where: { $0.id == spec.id })
    else {
      refreshStatusOffers()
      await statusOffersTask?.value
      return
    }
    // A plain refresh asked for earlier would bring back the older list.
    statusOffersTask?.cancel()
    statusOffersTask = nil
    statusOffersGeneration = UUID()
    statusOffers = offers
  }

  /// A project's own switch. Turning it off cancels its run; the saved report stays.
  func setStatusOn(_ on: Bool, for projectID: UUID) {
    updateProjectStatus(projectID) { $0.enabled = on ? nil : false }
    if !on { cancelStatus(projectID) }
  }

  /// Forget the last report and run state (the project shows its first-run setup again).
  func clearStatusResult(_ projectID: UUID) {
    cancelStatus(projectID)
    statusCorruptCaches[projectID] = nil
    updateProjectStatus(projectID) {
      $0.report = nil
      $0.lastError = nil
      $0.lastRun = nil
      $0.activityWatermark = nil
    }
  }

  /// From `config`'s didSet. The master switch going off stops everything in flight.
  func statusConfigChanged(from old: StatusConfig) {
    guard old.enabled, !config.status.enabled else { return }
    showStatus = false
    for id in Array(statusRuns.keys) { cancelStatus(id) }
  }

  func updateProjectStatus(_ projectID: UUID, _ change: (inout ProjectStatus) -> Void) {
    guard let i = projects.firstIndex(where: { $0.id == projectID }) else { return }
    var s = projects[i].status ?? ProjectStatus()
    let before = s
    change(&s)
    guard s != before else { return }
    projects[i].status = s
    persist()
  }

  /// Top-bar button / palette: show this project's status. A project that has never run shows
  /// its first-run setup (schedule + Run) rather than spending a run on being opened.
  func openStatus() {
    guard statusFeatureOn else { return }
    showStatus = true
  }

  // MARK: - Running

  /// Start a run now (manual, or from the schedule). Nothing happens when one is already
  /// running, Status is off (globally or for the project), or an update is preparing.
  func runStatus(_ projectID: UUID) {
    guard let project = projects.first(where: { $0.id == projectID }), statusRuns[projectID] == nil,
      isStatusOn(for: project), !statusUpdatePending
    else { return }
    let settings = statusSettings(for: project)
    guard let spec = statusAgentSpec(settings) else {
      updateProjectStatus(projectID) { $0.lastError = "Enable an agent in Settings to run \(StatusFeature.name)." }
      return
    }
    let run = StatusRun(
      agentName: spec.name,
      requestedModel: spec.id == settings.agent ? StatusAgentCheck.effectiveModel(settings.model, agent: spec.id) : nil,
      timeout: settings.timeout)
    statusRuns[projectID] = run
    updateProjectStatus(projectID) {
      $0.lastRun = run.started
      $0.lastError = nil
    }

    // Capture live state without opening a session. Read the transcript caches off the main thread.
    let infos = StatusDigest.openThreads(threads, in: projectID)
    var live: [UUID: StatusDigest.LiveState] = [:]
    for info in infos {
      guard let session = existingSession(info.id), session.thread.projectID == projectID,
        !session.thread.isHidden, !session.thread.isSubagent else { continue }
      let permission = session.permission
      live[info.id] = (permission == nil ? session.status : .needsInput, permission?.tool?.title)
    }
    let store = self.store
    let place = project.isRemote ? displayPlace(project) : project.path
    let read = Task.detached(priority: .utility) { [live] in
      StatusDigest.readCaches(projectName: project.name, projectPath: place, threads: infos, live: live,
        limit: settings.maxThreads, modified: store.transcriptModified, load: store.loadTranscriptIfPresent,
        isCancelled: { Task.isCancelled })
    }
    statusRuns[projectID]?.digestTask = read
    Task {
      guard let result = await read.value, statusRuns[projectID]?.id == run.id,
        let project = projects.first(where: { $0.id == projectID })
      else { return }
      let digest = result.digest
      statusRuns[projectID]?.digestTask = nil
      statusRuns[projectID]?.coverageKnown = result.coverageKnown
      statusRuns[projectID]?.corruptCaches = result.corruptCaches
      statusRuns[projectID]?.unreadableTranscripts = result.unreadable
      statusRuns[projectID]?.latestActivity = result.latestActivity
      statusRuns[projectID]?.refs = digest.refs
      statusRuns[projectID]?.threadCount = digest.threadCount
      statusRuns[projectID]?.eligibleCount = digest.eligibleCount
      if digest.isEmpty && result.unreadable > 0 {
        if result.coverageKnown {
          statusCorruptCaches[projectID] = result.corruptCaches
          if !result.reachedReadLimit, digest.eligibleCount == result.unreadable {
            // The other threads have empty or absent caches. Cover their index activity so
            // it doesn't wake the scheduler to read the same malformed files again.
            updateProjectStatus(projectID) { $0.activityWatermark = result.latestActivity }
          }
        }
        return finishStatus(projectID, report: nil)
      }
      if digest.eligibleCount == 0 {
        return finishStatus(projectID, report: StatusReport(summary: "No open threads with activity yet."))
      }
      if digest.isEmpty && result.reachedReadLimit {
        return finishStatus(projectID, report: nil, error: "Only empty transcripts were found before the read limit.")
      }
      guard !digest.isEmpty else {
        return finishStatus(
          projectID, report: nil,
          error: "None of the \(digest.eligibleCount) open threads fit in \(StatusFeature.name)'s digest.")
      }
      startStatusSession(projectID, project: project, spec: spec, settings: settings, digest: digest.text)
    }
  }

  private func startStatusSession(
    _ projectID: UUID, project: Project, spec: AgentSpec, settings: StatusSettings, digest: String
  ) {
    // Walrus's own folder, not the project: the run stays out of the project's agent history
    // and doesn't load its AGENTS.md. The project is readable (read-only) to check a claim.
    try? FileManager.default.createDirectory(at: statusWorkDir, withIntermediateDirectories: true)
    var t = ThreadInfo(
      projectID: projectID, agent: spec.id, title: "\(StatusFeature.name): \(project.name)",
      cwd: statusWorkDir.path)
    t.isStatusAgent = true
    if spec.id == settings.agent {
      t.model = StatusAgentCheck.effectiveModel(settings.model, agent: spec.id)
      t.settings = settings.effort.map { ["effort": $0] }
    }
    guard !threads.contains(where: { $0.id == t.id }), existingSession(t.id) == nil else {
      return finishStatus(projectID, report: nil, error: "Couldn't allocate a unique Status thread.")
    }
    threads.append(t)
    statusRuns[projectID]?.threadID = t.id
    persist()
    session(for: t, cachedItems: []).send(StatusPrompt.message(projectName: project.name, digest: digest))
  }

  func cancelStatus(_ projectID: UUID) {
    finishStatus(projectID, report: nil)
  }

  /// A status session's turn ended: parse its reply and clean up.
  func statusTurnEnded(_ info: ThreadInfo, stopReason: String?) {
    let projectID = info.projectID
    guard let run = statusRuns[projectID], run.threadID == info.id else { return }
    if stopReason == "cancelled" {
      return finishStatus(projectID, report: nil, error: "The agent stopped before finishing.")
    }
    let session = existingSession(info.id)
    let text = session?.latestAssistantReply ?? ""
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return finishStatus(projectID, report: nil, error: "\(StatusFeature.name) replied with nothing.")
    }
    let source = [run.agentName, session?.currentModel ?? run.requestedModel].compactMap { $0 }.joined(separator: " · ")
    var report = StatusParser.parse(
      text, refs: run.refs, threadCount: run.threadCount, eligibleCount: run.eligibleCount, source: source)
    report.readAt = run.started
    // A thread's title can change after the run; show what it is called now.
    for i in report.items.indices {
      if let id = report.items[i].threadID, let t = threadInfo(for: id) { report.items[i].threadTitle = t.title }
    }
    finishStatus(projectID, report: report)
  }

  func statusFailed(_ info: ThreadInfo, message: String) {
    guard statusRuns[info.projectID]?.threadID == info.id else { return }
    finishStatus(info.projectID, report: nil, error: message.isEmpty ? "The agent hit an error." : message)
  }

  private func finishStatus(_ projectID: UUID, report: StatusReport?, error: String? = nil) {
    guard let run = statusRuns.removeValue(forKey: projectID) else { return }
    run.digestTask?.cancel()
    if let id = run.threadID, let thread = threads.first(where: {
      $0.id == id && $0.projectID == projectID && $0.isStatusHelper(in: statusWorkDir)
    }) {
      removeStatusThread(thread, trackedID: id)
      persist()
    }
    updateProjectStatus(projectID) {
      if var report {
        if let warning = run.transcriptWarning {
          report.fallbackText = [report.fallbackText, warning].compactMap { $0 }.joined(separator: "\n\n")
        }
        $0.report = report
        if run.coverageKnown {
          $0.activityWatermark = run.latestActivity
          statusCorruptCaches[projectID] = run.corruptCaches
        }
        $0.lastError = nil
      } else {
        let errors = [error, run.transcriptWarning].compactMap { $0 }
        $0.lastError = errors.isEmpty ? nil : errors.joined(separator: " ")
      }
    }
  }

  // MARK: - Schedule

  /// Called from the activity timer. Sweeps leftovers once, times out stuck runs, and starts
  /// runs that are due.
  func tickStatus(now: Date = Date()) {
    guard now.timeIntervalSince(lastStatusTick) >= Self.statusTickInterval else { return }
    lastStatusTick = now
    if !statusSwept {
      statusSwept = true
      // A run left behind by a quit: nothing tracks it any more. A run started since launch is
      // tracked and must be left alone. Only threads in the Status folder are deleted: a
      // garbled flag (decoded as hidden) on anything else is left alone.
      let cleanup = StatusHelperCleanup(threads)
      var removed = false
      for t in threads where statusRuns[t.projectID]?.threadID != t.id {
        if removeStatusThread(t, cleanup: cleanup) { removed = true }
      }
      if removed { persist() }
    }
    expireStatusRuns(now: now)
    guard statusFeatureOn, !statusUpdatePending else { return }
    for project in projects
    where statusRuns[project.id] == nil && !statusActivityChecks.contains(project.id) && isStatusOn(for: project) {
      let settings = statusSettings(for: project)
      // The interval first: it is free, while activity stats every open thread's transcript.
      guard StatusSchedule.intervalElapsed(settings, lastRun: project.status?.lastRun, now: now) else { continue }
      checkStatusActivity(project.id, onlyWhenActive: settings.onlyWhenActive)
    }
  }

  /// Stats the project's open transcripts off the main thread (once its interval is up, an
  /// "only when active" schedule re-checks on every tick), then starts the run if still due.
  private func checkStatusActivity(_ projectID: UUID, onlyWhenActive: Bool) {
    statusActivityChecks.insert(projectID)
    let open = StatusDigest.openThreads(threads, in: projectID)
    let ignoring = statusIgnoredCaches(projectID, onlyWhenActive: onlyWhenActive)
    let store = store
    Task {
      let latest = await Task.detached(priority: .utility) {
        Result { try Self.latestActivity(open, ignoring: ignoring, store: store) }
      }.value
      statusActivityChecks.remove(projectID)
      // The switches, an update or a manual run may have changed while the stats ran.
      guard statusFeatureOn, !statusUpdatePending, statusRuns[projectID] == nil,
        let project = projects.first(where: { $0.id == projectID }), isStatusOn(for: project)
      else { return }
      let settings = statusSettings(for: project)
      // The stats describe the threads as they were. If one was archived or deleted, or the
      // corrupt-cache filter changed meanwhile, the result may rest on a thread that no
      // longer counts: check again rather than start a run (or move `lastRun`) on it.
      let openNow = StatusDigest.openThreads(threads, in: projectID)
      let ignoringNow = statusIgnoredCaches(projectID, onlyWhenActive: settings.onlyWhenActive)
      guard settings.onlyWhenActive == onlyWhenActive, ignoringNow == ignoring,
        Set(openNow.map(\.id)) == Set(open.map(\.id))
      else {
        checkStatusActivity(projectID, onlyWhenActive: settings.onlyWhenActive)
        return
      }
      let now = Date()
      if case .success(let latestActivity) = latest {
        guard StatusSchedule.isDue(
          settings, lastRun: project.status?.lastRun, latestActivity: latestActivity,
          coveredActivity: project.status?.activityWatermark, now: now) else { return }
      } else {
        // A cached watermark cannot tell us whether an inaccessible transcript changed.
        guard StatusSchedule.intervalElapsed(settings, lastRun: project.status?.lastRun, now: now) else { return }
      }
      runStatus(projectID)
    }
  }

  /// End runs past their time limit or whose session errored.
  func expireStatusRuns(now: Date = Date()) {
    for (projectID, run) in statusRuns {
      if now.timeIntervalSince(run.started) > run.timeout {
        finishStatus(projectID, report: nil, error: "Timed out after \(Int(run.timeout / 60)) minutes.")
      } else if let id = run.threadID, let s = existingSession(id), s.status == .error {
        finishStatus(projectID, report: nil, error: s.lastError ?? "The agent hit an error.")
      }
    }
  }

  /// The installer has 20 seconds for the entire handoff. Release only Status work once
  /// its grace period expires so the host has time to preserve the user's turns.
  func stopStatusForUpdate() {
    for id in Array(statusRuns.keys) {
      finishStatus(id, report: nil, error: "Stopped for an app update.")
    }
  }
}
