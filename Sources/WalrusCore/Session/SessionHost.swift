import Foundation
import Observation

/// Each app instance has a private control socket. Only a planned update publishes its
/// capability to the next GUI. Agent-facing MCP credentials never grant access to it.
struct SessionHostEndpoint: Codable {
  let id: UUID
  let key: Data
  // A separate HMAC identity exposes only the installer request, never session controls.
  static let installer = UUID(uuidString: "48A73D93-D122-413F-A0E6-438993E54A91")!

  init() {
    id = UUID()
    var rng = SystemRandomNumberGenerator()
    key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
  }

  var socket: String { "/tmp/walrus-session-\(id.uuidString).sock" }
  func server() -> SubagentBridgeServer { SubagentBridgeServer(socketPath: socket, secretKey: key) }
}

struct SessionHostBootstrap: Codable {
  let endpoint: SessionHostEndpoint
  let stateURL: URL
  let threadsDir: URL
  let bridgePath: String?
  let hostBuild: String?
  /// How long the host keeps busy agents running once no window owns it. Absent (older
  /// GUIs, and every real launch) means `SessionHost.defaultGrace`; tests shorten it.
  var grace: TimeInterval? = nil
  /// The window process to watch instead of the helper's parent. Tests only.
  var owner: Int32? = nil
  /// The features to advertise instead of `SessionHostFeature.all`. Tests only: an empty
  /// list plays a host from before the list existed.
  var features: [String]? = nil
}

@MainActor
final class SessionHost: SubagentHost {
  var config: WalrusConfig
  let store: Store
  let coordinator: SubagentCoordinator
  let control: SubagentBridgeServer
  private let hostBuild: String?
  /// Browser calls wait here for the GUI, which hosts the pages (see `BrowserRelay`).
  let browser = BrowserRelay()
  var threads: [UUID: ThreadInfo]
  var projects: [UUID: Project]
  private var sessions: [UUID: ThreadSession] = [:]
  private var waiting: CheckedContinuation<JSON, Never>?
  private var dirty: Set<UUID> = [] {
    didSet { if !dirty.isEmpty { wakeClient() } }
  }
  private var observed: Set<UUID> = []
  /// A missing entry means the next delivery includes the whole transcript.
  private var rowEdits: [UUID: IndexSet] = [:]
  private var notices: [SessionNotice] = [] {
    didSet { if !notices.isEmpty { wakeClient() } }
  }
  private var setupNotices: [WorktreeSetupNotice] = [] {
    didSet { if !setupNotices.isEmpty { wakeClient() } }
  }
  private var worktreeRemovedNotices: [WorktreeRemovedNotice] = [] {
    didSet { if !worktreeRemovedNotices.isEmpty { wakeClient() } }
  }
  /// Prompts on their way back to composers. Their bubbles have left the transcript, so one
  /// stays here until a window answers that it saved it (`host/returned`): delivering it is
  /// not enough, the window can die between reading a delivery and writing the draft.
  /// `sent` only says the attached window has been sent it once.
  ///
  /// They are also the only copy of that text, so every change is written to
  /// `returnsURL` at once, before the transcript without the bubbles is saved. A host that
  /// stops with some outstanding (retired, Quit, no window within the grace period, a
  /// crash) leaves the file, and the next host offers its prompts again; a window skips
  /// those it had saved. So they never hold up retiring an idle host.
  private var returned: [(thread: ThreadInfo, prompt: ReturnedPrompt, sent: Bool)] = []
  private let returnsURL: URL
  private let features: [String]
  /// What the attached window listed. Empty for a window from before the list.
  private var windowFeatures: Set<String> = []
  /// Whether the attached window takes prompts back, with a receipt for each.
  private var takesPrompts: Bool { windowFeatures.contains(SessionHostFeature.returnReceipts.rawValue) }
  /// Whether the attached window reads `SessionDelivery.setupNotices`.
  private var takesSetupNotices: Bool { windowFeatures.contains(SessionHostFeature.worktreeSetupNotices.rawValue) }
  /// Whether the attached window reads `SessionDelivery.worktreeRemovedNotices`.
  private var takesWorktreeNotices: Bool { windowFeatures.contains(SessionHostFeature.worktreeControl.rawValue) }
  private var pending: SessionDelivery?
  private var sequence = 0
  private var ownerWatch: DispatchSourceProcess?
  private var owner: pid_t
  private var handingOff = false
  /// Keeping agents alive with no window is for finishing work and reattaching, not forever.
  static let defaultGrace: TimeInterval = 10 * 60
  private let grace: TimeInterval
  /// Bumped whenever a window claims the host, so an older release timer does nothing.
  private var releaseGeneration = 0
  private var installRequested = false
  private var hasConfigured = false
  private(set) var finished = false

  init(_ boot: SessionHostBootstrap, owner: pid_t) throws {
    self.owner = owner
    hostBuild = boot.hostBuild
    features = boot.features ?? SessionHostFeature.all
    grace = max(1, boot.grace ?? Self.defaultGrace)
    store = Store(stateURL: boot.stateURL, threadsDir: boot.threadsDir)
    let index = store.load()
    threads = Dictionary(index.threads.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    projects = Dictionary(index.projects.map { ($0.id, RemoteAnchor.recover($0)) }, uniquingKeysWith: { a, _ in a })
    config = WalrusConfig.load()
    let dir = boot.stateURL.deletingLastPathComponent()
    returnsURL = dir.appendingPathComponent("session-returns.json")
    let bridge = SubagentBridgeServer(socketPath: boot.bridgePath, keyFileURL: dir.appendingPathComponent("bridge.key"))
    coordinator = SubagentCoordinator(
      bridge: bridge, catalogURL: dir.appendingPathComponent("agent-catalog.json"),
      stagingBaseDir: dir.appendingPathComponent("bridge-sessions"))
    if features.contains(SessionHostFeature.sharedMCP.rawValue) {
      coordinator.sharedMCP = SharedMCPStore(directory: dir)
    }
    if features.contains(SessionHostFeature.projectSkills.rawValue) {
      coordinator.skillStore = SkillStore(directory: dir)
    }
    control = boot.endpoint.server()
    control.register(threadID: boot.endpoint.id, depth: 0)
    control.register(threadID: SessionHostEndpoint.installer, depth: 0)
    control.handler = { [weak self] caller, method, params in
      guard let self else { throw SubagentBridgeServer.BridgeError.closed }
      if caller.threadID == SessionHostEndpoint.installer {
        return try await self.requestInstall(method, pid: params["pid"]?.int)
      }
      return try await self.handle(method, params)
    }
    if let data = try? Data(contentsOf: returnsURL),
      let saved = try? JSONDecoder().decode([PromptReturn].self, from: data) {
      // A thread deleted since has no composer or transcript to go back to.
      for back in saved where threads[back.thread.id] != nil {
        returned += back.prompts.map { (threads[back.thread.id] ?? back.thread, $0, false) }
      }
    }
    // The journal is written before the transcript that drops the bubbles; a host that died
    // in between left both. The journal is the copy that goes back to a composer, so the
    // bubbles go now, before any window or session sees them.
    var journaled: [UUID: Set<String>] = [:]
    for entry in returned { if let id = entry.prompt.id { journaled[entry.thread.id, default: []].insert(id) } }
    for (thread, ids) in journaled {
      let items = store.loadTranscript(thread)
      let kept = items.filter { !($0.kind == .user && ids.contains($0.id)) }
      if kept.count != items.count { store.saveTranscript(thread, kept) }
    }
    store.flush()
    coordinator.host = self
    coordinator.browser = browser
    try control.start()
    watchOwner(owner)
  }

  func threadInfo(for id: UUID) -> ThreadInfo? { threads[id] }
  /// The whole index (loaded at boot, kept current by the GUI), so ownership checks such
  /// as `finish_agent_worktree remove` see threads that have no live session here.
  func allThreads() -> [ThreadInfo] { Array(threads.values) }
  func projectPaths() -> [String] { projects.values.map(\.path) }

  func worktreeSetup(forProject id: UUID) -> (setup: WorktreeSetup, source: String)? {
    guard let project = projects[id], let setup = project.worktreeSetup, !setup.isEmpty else { return nil }
    return (setup, project.path)
  }

  func reportWorktreeSetup(_ notice: WorktreeSetupNotice) {
    guard threads[notice.thread.id] != nil else { return }
    setupNotices.append(notice)
  }

  func noteWorktreeRemoved(_ notice: WorktreeRemovedNotice) {
    guard threads[notice.thread.id] != nil else { return }
    worktreeRemovedNotices.append(notice)
  }
  func existingSession(_ id: UUID) -> ThreadSession? { sessions[id] }
  func childThreads(of parentID: UUID) -> [ThreadInfo] {
    threads.values.filter { $0.parentThreadID == parentID }.sorted { $0.created < $1.created }
  }

  func subagentProjects() -> [Project] { Array(projects.values) }
  func storeRemoteSubagent(_ thread: ThreadInfo) {
    threads[thread.id] = thread
  }

  func createSubagentThread(parent: ThreadInfo, agent: String, title: String, role: String?, cwd: String,
    branch: String?, isWorktree: Bool, worktreePath: String?, worktreeBaseSHA: String?,
    worktreeBaselineSHA: String?, model: String?, mode: String?, settings: [String: String]?) -> ThreadInfo {
    var child = ThreadInfo(projectID: parent.projectID, agent: agent, title: title, cwd: cwd,
      branch: branch, isWorktree: isWorktree, worktreePath: worktreePath,
      worktreeBaseSHA: worktreeBaseSHA, worktreeBaselineSHA: worktreeBaselineSHA,
      parentThreadID: parent.id, subagentDepth: (parent.subagentDepth ?? 0) + 1, subagentRole: role)
    child.model = model
    child.mode = mode
    child.settings = settings
    threads[child.id] = child
    return child
  }

  func sessionForSubagent(_ thread: ThreadInfo) -> ThreadSession {
    if let s = sessions[thread.id] { return s }
    return makeSession(thread, cached: store.loadTranscript(thread.id))
  }

  /// The session for a GUI action. A missing one is built from its cached transcript, read
  /// and decoded off the main actor so a long history doesn't stall every other session's
  /// streaming. `fresh` says it was built here, from that file; `fingerprint` (only when
  /// `fingerprinting`) is that file's, as the session shows it, computed off the main actor too.
  private func sessionForAction(_ info: ThreadInfo, fingerprinting: Bool)
    async -> (session: ThreadSession, fresh: Bool, fingerprint: TranscriptFingerprint?) {
    if let s = sessions[info.id] { return (s, false, nil) }
    let store = store, id = info.id
    let (cached, fingerprint) = await Task.detached(priority: .userInitiated) {
      var items = store.loadTranscript(id)
      guard fingerprinting else { return (items, nil as TranscriptFingerprint?) }
      // What the session's init will make of it, so the digest is of the rows it shows: a
      // window that still shows a dead queue's prompts as waiting gets the settled rows.
      TranscriptReducer.stopSubagents(in: &items, includeAsync: true)
      if let settled = ThreadSession.settleOrphanedQueue(items) { items = settled }
      return (items, TranscriptFingerprint(items))
    }.value
    // Another request (a subagent spawn, an older GUI's overlapping control) may have built it meanwhile.
    if let s = sessions[info.id] { return (s, false, nil) }
    return (makeSession(threads[info.id] ?? info, cached: cached), true, fingerprint)
  }

  private func makeSession(_ thread: ThreadInfo, cached: [ChatItem]) -> ThreadSession {
    let spec = resolvedSpec(thread.agent)
    let s = ThreadSession(thread: thread, spec: spec, cachedItems: cached)
    sessions[thread.id] = s
    threads[thread.id] = thread
    configure(s)
    coordinator.attachMCP(to: s)
    s.onOptionsChange = { [weak self] in self?.coordinator.noteOptions(from: $0) }
    s.onThreadChange = { [weak self] in self?.threads[$0.id] = $0 }
    s.onRowEdits = { [weak self] edits in
      guard let self else { return }
      if let edits { rowEdits[thread.id]?.formUnion(edits) }
      else { rowEdits[thread.id] = nil }
      dirty.insert(thread.id)
    }
    s.persistTranscript(in: store)
    s.onNeedsInput = { [weak self, weak s] info in
      if info.isHidden { s?.answerPlannerPermission() }
      else { self?.notices.append(.permission(info)) }
      self?.coordinator.noteNeedsInput(info.id)
    }
    s.onTurnEnd = { [weak self, weak s] info, reason in
      self?.coordinator.noteTurnFinished(info.id, stopReason: reason)
      let reply = info.isHidden ? s?.latestAssistantReply : nil
      self?.notices.append(.ended(info, reason, reply))
    }
    s.onError = { [weak self] info, error in
      self?.coordinator.noteTurnError(info.id, message: error)
      self?.notices.append(.error(info, error))
    }
    s.onCancel = { [weak self] in self?.coordinator.noteSessionCancelled(thread.id) }
    s.returnsUnsentPrompts = takesPrompts
    s.onPromptsReturned = { [weak self, weak s] info, prompts in
      guard let self else { return }
      returned += prompts.map { (info, $0, false) }
      guard saveReturns() else {
        // Not on file, so the host is not their only keeper: they stay in the transcript,
        // marked unsent, rather than live only in memory until a window takes them.
        let ids = Set(prompts.compactMap(\.id))
        returned.removeAll { $0.thread.id == info.id && $0.prompt.id.map(ids.contains) ?? false }
        s?.putBack(prompts)
        return
      }
      wakeClient()
    }
    dirty.insert(thread.id)
    return s
  }

  private func resolvedSpec(_ id: String) -> AgentSpec {
    if let spec = config.agent(id), spec.enabled { return spec }
    return AgentSpec(id: id, name: id, command: [], enabled: false)
  }

  private func configure(_ s: ThreadSession) {
    let t = s.thread
    s.updateSpec(resolvedSpec(t.agent))
    s.projectSkills = t.isRemote ? nil : coordinator.skillStore.flatMap { store in projects[t.projectID].map { (store, $0) } }
    s.configurePermissions(config: config, project: projects[t.projectID])
  }

  private func watch(_ s: ThreadSession) {
    let id = s.thread.id
    guard observed.insert(id).inserted else { return }
    withObservationTracking {
      _ = SessionPresentation(s)
    } onChange: { [weak self] in
      Task { @MainActor in
        self?.observed.remove(id)
        if self?.sessions[id] != nil { self?.dirty.insert(id) }
      }
    }
  }

  /// The returns to put in a delivery, grouped by thread in the order they were made: the
  /// new ones, or on attach (`all`) every one still without a receipt. The window skips
  /// those it had already saved.
  private func returnsToSend(all: Bool) -> [PromptReturn] {
    var out: [PromptReturn] = []
    for i in returned.indices where all || !returned[i].sent {
      returned[i].sent = true
      if let last = out.indices.last, out[last].thread.id == returned[i].thread.id {
        out[last].prompts.append(returned[i].prompt)
      } else {
        out.append(PromptReturn(thread: returned[i].thread, prompts: [returned[i].prompt]))
      }
    }
    return out
  }

  /// The attached window can't take these back: their bubbles return to the transcripts,
  /// marked unsent (once: a transcript saved before the return still has them). One read
  /// from the file after a restart may have no session yet. Each stays on file until its
  /// transcript is saved with it.
  private func putBackReturns() {
    var threadsPutBack: Set<UUID> = []
    for back in returnsToSend(all: true) {
      let s = sessions[back.thread.id]
        ?? threads[back.thread.id].map { makeSession($0, cached: store.loadTranscript($0.id)) }
      s?.putBack(back.prompts)
      if s != nil { threadsPutBack.insert(back.thread.id) }
    }
    store.flush()
    returned.removeAll { r in
      threadsPutBack.contains(r.thread.id) ? store.transcriptSaved(r.thread.id) != false : threads[r.thread.id] == nil
    }
    saveReturns()
  }

  /// Write what is still waiting for a receipt (see `returned`). False when the file
  /// could not be written or removed: it then still holds what it held before.
  @discardableResult
  private func saveReturns() -> Bool {
    var out: [PromptReturn] = []
    for entry in returned {
      if let last = out.indices.last, out[last].thread.id == entry.thread.id { out[last].prompts.append(entry.prompt) }
      else { out.append(PromptReturn(thread: entry.thread, prompts: [entry.prompt])) }
    }
    do {
      if out.isEmpty {
        if FileManager.default.fileExists(atPath: returnsURL.path) { try FileManager.default.removeItem(at: returnsURL) }
      } else {
        try JSONEncoder().encode(out).write(to: returnsURL, options: .atomic)
      }
    } catch {
      NSLog("walrus: could not save returned prompts: %@", error.localizedDescription)
      return false
    }
    return true
  }

  /// Only replayable changes belong here. A send adds its own result to the reply,
  /// even when it repeats a delivery the window hasn't acknowledged yet.
  private func delivery(after ack: Int, restoring: Bool) -> SessionDelivery {
    if let last = pending, ack < last.sequence {
      // Its returned prompts are still in `returned`, waiting for their receipts.
      if restoring {
        notices = last.notices + notices
        if let prev = last.setupNotices { setupNotices = prev + setupNotices }
        if let prev = last.worktreeRemovedNotices { worktreeRemovedNotices = prev + worktreeRemovedNotices }
      } else {
        return last
      }
    }
    if restoring {
      rowEdits.removeAll()
      dirty.formUnion(sessions.keys)
    }
    let back = takesPrompts ? returnsToSend(all: restoring) : []
    let setup = takesSetupNotices && !setupNotices.isEmpty ? setupNotices : nil
    let removed = takesWorktreeNotices && !worktreeRemovedNotices.isEmpty ? worktreeRemovedNotices : nil
    let changes = dirty.compactMap { id -> SessionChange? in
      guard let s = sessions[id] else { return nil }
      let change = SessionChange(s, changedRows: rowEdits[id])
      rowEdits[id] = []
      watch(s)
      return change
    }.sorted { ($0.state.thread.subagentDepth ?? 0) < ($1.state.thread.subagentDepth ?? 0) }
    dirty.removeAll()
    sequence += 1
    var batch = SessionDelivery(sequence: sequence, changes: changes, notices: notices,
      installRequested: installRequested && !restoring ? true : nil, hostBuild: restoring ? hostBuild : nil,
      features: restoring ? features : nil, returned: back.isEmpty ? nil : back, setupNotices: setup)
    batch.worktreeRemovedNotices = removed
    installRequested = false
    pending = batch
    notices.removeAll()
    setupNotices.removeAll()
    worktreeRemovedNotices.removeAll()
    return batch
  }

  private func requestInstall(_ method: String, pid: Int?) throws -> JSON {
    guard method == "installer/update", pid == Int(owner), !handingOff, !finished else {
      throw RPCError(code: RPCError.invalidParams, message: "No matching running Walrus installation")
    }
    installRequested = true
    wakeClient()
    return .null
  }

  private func handle(_ method: String, _ p: JSON) async throws -> JSON {
    guard !finished else { throw SubagentBridgeServer.BridgeError.closed }
    let ack = p["after"]?.int ?? 0
    switch method {
    case "host/attach":
      guard p["version"]?.int == 1, let pid = p["pid"]?.int, pid > 1, pid <= Int(Int32.max) else {
        throw RPCError(code: RPCError.invalidParams, message: "Incompatible session host")
      }
      guard handingOff || owner == pid_t(pid) else {
        throw RPCError(code: RPCError.invalidParams, message: "Another Walrus window owns this host")
      }
      // Each window says what it reads. One from before the list gets the old behaviour.
      windowFeatures = Set(p["features"]?.array?.compactMap(\.string) ?? [])
      browser.supportsPageTools = windowFeatures.contains(SessionHostFeature.browserPageTools.rawValue)
      for s in sessions.values { s.returnsUnsentPrompts = takesPrompts }
      // Prompts handed back while no window was attached, or to one that died before it
      // saved them, wait for this one. A window that can't take them gets the bubbles back.
      if !takesPrompts, !returned.isEmpty { putBackReturns() }
      // A new GUI can fail to decode a newer host. Keep the update handoff live
      // until it has successfully applied the snapshot and claimed ownership.
      return try .packet(delivery(after: ack, restoring: true))
    case "host/claim":
      guard let pid = p["pid"]?.int, pid > 1, pid <= Int(Int32.max),
        handingOff || owner == pid_t(pid) else {
        throw RPCError(code: RPCError.invalidParams, message: "Session host ownership changed")
      }
      handingOff = false
      releaseGeneration += 1  // cancels the release timer
      watchOwner(pid_t(pid))
      return .null
    case "host/drain": return try .packet(delivery(after: ack, restoring: false))
    case "host/returned":
      // The window has these in a saved draft: only now are they no longer the host's to keep.
      let ids = Set(p["ids"]?.array?.compactMap(\.string) ?? [])
      // Only once the transcripts without their bubbles are on disk: the journal entry is
      // what removes a bubble a crash left behind (see `init`).
      let owners = Set(returned.filter { $0.prompt.id.map(ids.contains) ?? false }.map(\.thread.id))
      // The newest save of each asked for now postdates the bubbles' removal; wait for that
      // one, not just for whatever was queued (a replacement save can sit behind a flush).
      let store = store
      let versions = owners.map { ($0, store.transcriptVersion($0)) }
      let landed = await Task.detached(priority: .utility) {
        versions.allSatisfy { $0.1 == 0 || store.waitForTranscript($0.0, version: $0.1) }
      }.value
      guard landed else {
        throw RPCError(code: RPCError.internalError, message: "Could not save the transcript")
      }
      let before = returned
      returned.removeAll { $0.prompt.id.map(ids.contains) ?? false }
      guard saveReturns() else {
        // The file still offers them to the next host. Answering would have the window
        // forget its receipts, and then take them a second time.
        returned = before
        throw RPCError(code: RPCError.internalError, message: "Could not save returned prompts")
      }
      return .null
    case "host/wake":
      if !dirty.isEmpty || !notices.isEmpty || (takesSetupNotices && !setupNotices.isEmpty)
        || (takesWorktreeNotices && !worktreeRemovedNotices.isEmpty)
        || (takesPrompts && returned.contains { !$0.sent }) || installRequested || finished { return true }
      // A reattached GUI supersedes an outstanding wait from the previous connection.
      return await withCheckedContinuation { next in
        waiting?.resume(returning: false)
        waiting = next
      }
    case "host/config":
      let previous = config
      let next = try p["config"].required(WalrusConfig.self)
      let list = try p["projects"].required([Project].self)
      config = next
      // Hosted sessions and prewarm share the same installer queue and in-flight map.
      AdapterInstaller.prewarm(next.agents, replacing: hasConfigured ? previous.agents : [])
      hasConfigured = true
      projects = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
      for spec in config.agents where previous.agent(spec.id) != spec { coordinator.forgetOptions(agent: spec.id) }
      for s in sessions.values { configure(s) }
      if config.bridgeEnabled {
        try coordinator.bridge.start()
        coordinator.registerExistingThreads(Array(threads.values))
      } else { coordinator.bridge.stop() }
      return .string(coordinator.bridge.isRunning ? coordinator.bridge.socketPath : "")
    case "host/action":
      let info = try p["thread"].required(ThreadInfo.self)
      let action = try p["action"].required(SessionAction.self)
      // A GUI from before digests sends no cache, or one this can't decode: every row goes.
      let cache = try? p["cache"].required(TranscriptFingerprint.self)
      let (s, fresh, fingerprint) = await sessionForAction(info, fingerprinting: cache != nil)
      // The GUI already shows these rows (it decoded the same file): send none of them in
      // the first delivery, only later edits. Without a match, a missing entry sends them all.
      if fresh, let cache, let fingerprint, cache.matches(fingerprint) {
        rowEdits[info.id] = []
      }
      var accepted: [String]?
      var submissionRefusal: String?
      switch action {
      case .connect, .send:
        guard s.spec.enabled else {
          throw RPCError(code: RPCError.invalidParams, message: "Enable this agent in Settings before starting a turn.")
        }
        if case .send(let text, let files) = action {
          // A window that keeps an outbox names the prompt; the reply says it is queued.
          let submission = features.contains(SessionHostFeature.submissionIDs.rawValue) ? p["submission"]?.string : nil
          let expected = p["ifHostStopCount"]?.int
          let thread = info.id
          if let submission {
            func journaled() -> Bool {
              returned.contains { $0.thread.id == thread && $0.prompt.id == submission }
            }
            if journaled() {
              accepted = [submission]
            } else if let pending = s.submitNamed(text, attachments: files, id: submission, ifStopCount: expected) {
              // The writer may take the prompt or Stop may return it while the wait
              // for the transcript is outstanding. Resolve all copies of this action once.
              let saved: Bool
              if pending.accepted == nil {
                let version = store.transcriptVersion(thread), store = store
                saved = await Task.detached(priority: .userInitiated) {
                  store.waitForTranscript(thread, version: version)
                }.value
              } else { saved = false }
              if s.acceptsSubmission(pending, transcriptSaved: saved, returned: journaled()) {
                accepted = [submission]
              } else {
                submissionRefusal = ThreadSession.transcriptSaveRefusal
              }
            } else if let expected, expected != s.stopCount {
              submissionRefusal = "Your message wasn’t sent because the thread was stopped."
            }
          } else if !s.submit(text, attachments: files, id: nil, ifStopCount: expected),
            let expected, expected != s.stopCount {
            submissionRefusal = "Your message wasn’t sent because the thread was stopped."
          }
        } else { s.connect() }
      case .cancel: s.cancelTurn()  // the requesting mirror already counted this Stop
      case .respond(let id, let choice): s.respond(promptID: id, optionID: choice)
      case .mode(let id): s.setMode(id)
      case .model(let id): s.setModel(id)
      case .setting(let id, let value): s.setSetting(id, value: value)
      case .shutdown: s.shutdown()
      case .retry(let errorID):
        guard s.spec.enabled else {
          throw RPCError(code: RPCError.invalidParams, message: "Enable this agent in Settings before starting a turn.")
        }
        // Only the error the window showed the button under: if that turn was superseded
        // while the click travelled, a different prompt has failed since and is not resent.
        if let errorID, errorID == s.retryItemID { s.retry() }
      case .unqueue(let id, let edit): s.removeQueued(id, edit: edit)
      case .steer(let id): s.steerQueued(id)
      case .switchAgent(let id) where id == s.thread.agent:
        break  // a repeat of a switch already made
      case .switchAgent(let id):
        let spec = resolvedSpec(id)
        guard spec.enabled else {
          throw RPCError(code: RPCError.invalidParams, message: "Enable \(spec.name) in Settings before switching to it.")
        }
        guard s.switchAgent(to: spec) else {
          throw RPCError(code: RPCError.invalidParams, message: "Wait for the current turn to finish before switching agents.")
        }
      case .editThread(let original, let edit):
        // A GUI edit must preserve agent-assigned IDs and preferences changed since delivery.
        let merged = try ThreadInfo.mergingChanges(from: original, to: edit, into: s.thread)
        s.updateThread { $0 = merged }
      }
      dirty.insert(info.id)
      var reply = delivery(after: ack, restoring: false)
      reply.accepted = accepted
      reply.submissionRefusal = submissionRefusal
      return try .packet(reply)
    case "host/prepareWorktreeRemoval":
      // The window is about to remove a checkout its threads stay on (Remove Worktree,
      // archiving). Only a window that saw `worktreeControl` in the attach reply sends it.
      let ids = try p["ids"].required([UUID].self)
      let requireIdle = p["requireIdle"]?.bool ?? true
      switch await coordinator.prepareWorktreeRemoval(ids: ids, requireIdle: requireIdle) {
      case .busy(let id): return .string(id.uuidString)
      case .ready, .unsupported:
        for id in ids where sessions[id] != nil { dirty.insert(id) }
        return .null
      }
    case "host/cancelSpawns":
      coordinator.noteSessionCancelled(try p["id"].required(UUID.self))
      return .null
    case "host/delete":
      let id = try p["id"].required(UUID.self)
      let s = sessions.removeValue(forKey: id)
      // Nothing of a deleted thread is saved or reported again.
      s?.onItemsChange = nil
      s?.onRowEdits = nil
      s?.onNeedsInput = nil
      s?.onTurnEnd = nil
      s?.onError = nil
      s?.onPromptsReturned = nil
      coordinator.noteThreadDeleted(id)
      // This host's own setup for the thread (a subagent's new worktree) is stopped and has
      // ended before the reply: the GUI removes the worktree next, and a copy still running
      // would write into it or bring its terminal back.
      await WorktreeSetupRuns.cancelAndWait([id])
      // Nor while a `finish_agent_worktree remove` of it still runs: that one re-checks the
      // thread after each wait and stops, or finishes its git work before this goes on.
      threads[id] = nil
      await coordinator.waitForWorktreeRemovals(for: [id])
      rowEdits[id] = nil
      observed.remove(id)
      dirty.remove(id)
      notices.removeAll { $0.threadID == id }
      setupNotices.removeAll { $0.thread.id == id }
      worktreeRemovedNotices.removeAll { $0.thread.id == id }
      returned.removeAll { $0.thread.id == id }
      saveReturns()
      store.deleteTranscript(id)
      // Reply only once the agent has exited: the GUI removes the thread's worktree after
      // this, and an agent still running could write into it. This request runs in its own
      // task, so other sessions keep streaming meanwhile.
      await s?.terminate()
      return .null
    case "host/index":
      for t in try p["threads"].required([ThreadInfo].self) where sessions[t.id] == nil { threads[t.id] = t }
      return .null
    case "host/tui":
      var thread = try p["thread"].required(ThreadInfo.self)
      let base = p["command"]?.string ?? ""
      guard !thread.isRemote else { return .string(base) }
      if p["requireExisting"]?.bool == true {
        // An asynchronous launch can arrive after its thread was deleted or archived.
        guard let current = threads[thread.id], !current.archived else { return .string(base) }
        thread = current
      } else {
        threads[thread.id] = sessions[thread.id]?.thread ?? thread
      }
      var launch: MCPLaunch?
      let command = coordinator.tuiLaunchCommand(baseCommand: base, spec: resolvedSpec(thread.agent), thread: thread) {
        launch = $0
      }
      guard p["reportMCP"]?.bool == true, let launch else { return .string(command) }
      return ["command": .string(command), "mcp": try .packet(launch)]
    case "host/browserNext":
      // The GUI long-polls for browser calls; nil tells it to poll again.
      let wait = min(max(p["wait"]?.double ?? 25, 1), 60)
      return try await browser.next(wait: wait).map { try .packet($0) } ?? .null
    case "host/browserReply":
      browser.reply(try p["id"].required(UUID.self), try p["reply"].required(BrowserReply.self))
      return .null
    case "host/offers":
      return try .packet(config.availableAgents().map { coordinator.offer(for: $0) })
    case "host/lookUpOptions":
      // Only an enabled agent of the host's own config; the window sends no command to run.
      let id = p["agent"]?.string
      if let spec = config.availableAgents().first(where: { $0.id == id }) { await coordinator.lookUpOptions(for: spec) }
      return try .packet(config.availableAgents().map { coordinator.offer(for: $0) })
    case "host/retireIfIdle":
      guard canRetire(after: ack) else { return false }
      shutdown()
      return true
    case "host/handoff":
      // An update relaunch, or a plain Quit that leaves busy agents running.
      if canRetire(after: ack) {
        shutdown()
        return false
      }
      release("Walrus is restarting or quitting. Try again in a moment.")
      return true
    case "host/quit":
      shutdown()
      // A window that asks for them gets the queues it is stopping back in the reply, with
      // anything still waiting for a receipt (it skips what it had saved).
      guard p["returns"]?.bool == true, takesPrompts else { return try .packet(sessions.values.map(\.thread)) }
      // The file keeps them: this reply may never be read. The next host offers them
      // again and that window's receipt, or its skipping them, settles it.
      let back = returnsToSend(all: true)
      return try .packet(SessionQuitReply(threads: sessions.values.map(\.thread), returned: back))
    default: throw RPCError(code: RPCError.methodNotFound, message: "Unknown session host method")
    }
  }

  /// Only the host can tell whether an adapter can reload or a bridge caller is still waiting.
  /// Check and shut down in one main-actor turn so no new work can start between them.
  private func canRetire(after ack: Int) -> Bool {
    dirty.isEmpty && notices.isEmpty && (!takesSetupNotices || setupNotices.isEmpty)
      && (!takesWorktreeNotices || worktreeRemovedNotices.isEmpty) && !installRequested
      && (pending == nil || pending?.sequence == ack) && idleEnoughToStop
  }

  private func wakeClient() {
    waiting?.resume(returning: true)
    waiting = nil
  }

  /// Keep running with no window: the next Walrus to launch reclaims the host through the
  /// handoff record (`host/attach` + `host/claim`) and finds every agent where it was. If
  /// none does within `grace`, stop everything as Quit used to.
  private func release(_ browserMessage: String) {
    guard !finished else { return }
    handingOff = true
    // The window is gone or going: fail its browser calls now rather than at their
    // timeouts, and stop handing new ones to a poll nobody will answer. The next window re-polls.
    browser.detach(browserMessage)
    ownerWatch?.cancel()
    wakeClient()
    store.flush()
    releaseGeneration += 1
    let generation = releaseGeneration
    DispatchQueue.main.asyncAfter(deadline: .now() + grace) { [weak self] in
      guard let self, handingOff, releaseGeneration == generation else { return }
      saveIndexForNextLaunch()
      shutdown()
    }
  }

  /// No window came back, so nobody will receive the threads' final state the way Quit
  /// delivers it. Merge it into the saved index for the next launch: the session IDs that let
  /// a thread resume, and subagent threads spawned since the window left (with any worktree).
  /// Only into an index that decoded, never over an unreadable or missing one. A partly readable
  /// one is merged too, because the sessions' state matters more, but only after `loadMergeable`
  /// keeps a copy of the file, since saving rewrites it without what couldn't be read.
  private func saveIndexForNextLaunch() {
    guard var index = store.loadMergeable() else { return }
    let projectIDs = Set(index.projects.map(\.id))
    var changed = false
    for thread in sessions.values.map(\.thread) {
      if let i = index.threads.firstIndex(where: { $0.id == thread.id }) {
        if index.threads[i] != thread { index.threads[i] = thread; changed = true }
      } else if thread.isSubagent, projectIDs.contains(thread.projectID) {
        index.threads.append(thread)
        changed = true
      }
    }
    if changed { store.save(index) }
  }

  /// Whether stopping now loses anything: no turn or queued prompt mid-flight, no subagent
  /// call waiting, and every connected adapter able to reload its conversation later.
  private var idleEnoughToStop: Bool {
    !coordinator.hasActiveCalls && sessions.values.allSatisfy(\.canRestartForUpdate)
  }

  private func watchOwner(_ pid: pid_t) {
    ownerWatch?.cancel()
    owner = pid
    let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
    source.setEventHandler { [weak self] in
      guard let self, !handingOff, owner == pid else { return }
      ownerExited()
    }
    ownerWatch = source
    source.resume()
    if kill(pid, 0) == -1 && errno == ESRCH { ownerExited() }
  }

  /// The window died without a handoff: a crash, a force quit, or a hang the user killed.
  /// Its agents keep working for `grace` so relaunching (or updating) picks them back up.
  private func ownerExited() {
    if idleEnoughToStop { shutdown() } else { release("The Walrus window closed. Try again once it is reopened.") }
  }

  private func shutdown() {
    guard !finished else { return }
    ownerWatch?.cancel()
    wakeClient()
    browser.detach()
    coordinator.bridge.stop()
    // The queues stopped here, and a prompt that was never written, are not left looking
    // sent. For a window that takes prompts back they join `returned`, on file for the
    // next window's composer even when none is attached now (the grace period ran out).
    // Otherwise they stay in the transcript under a line saying the agent did not get them.
    for s in sessions.values { s.marksUnsentPrompts = true }
    for s in sessions.values { s.terminateNow() }
    coordinator.stopLookups()
    store.flush()
    coordinator.flushCatalog()
    finished = true
  }
}

private extension Optional where Wrapped == JSON {
  func required<T: Decodable>(_ type: T.Type) throws -> T {
    try (self ?? .null).unpack(type)
  }
}

extension ThreadInfo {
  static func mergingChanges(from old: Self, to new: Self, into current: Self) throws -> Self {
    func fields(_ info: Self) throws -> [String: JSON] {
      try JSONDecoder().decode([String: JSON].self, from: JSONEncoder().encode(info))
    }
    let before = try fields(old), after = try fields(new)
    var result = try fields(current)
    for key in Set(before.keys).union(after.keys) where before[key] != after[key] { result[key] = after[key] }
    return try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(result))
  }
}
