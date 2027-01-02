import Foundation
import Observation

/// Each app instance has a private control socket. Its capability goes only to the next GUI, never
/// to agent-facing MCP credentials.
struct SessionHostEndpoint: Codable {
  let id: UUID
  let key: Data
  // A separate HMAC identity exposes only the installer request, never session controls.
  static let installer = UUID(uuidString: "48A73D93-D122-413F-A0E6-438993E54A91")!

  init() {
    id = UUID()
    key = SubagentBridgeServer.randomKey()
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
  /// How long busy agents keep running with no window. Nil means `SessionHost.defaultGrace`; tests
  /// shorten it.
  var grace: TimeInterval? = nil
  /// The window process to watch instead of the helper's parent. Tests only.
  var owner: Int32? = nil
  /// Tests only: advertised instead of `SessionHostFeature.all`. An empty list plays a host from
  /// before the list.
  var features: [String]? = nil
}

@MainActor
final class SessionHost: SubagentHost {
  var config: WalrusConfig
  let store: Store
  let coordinator: SubagentCoordinator
  let control: SubagentBridgeServer
  private let hostBuild: String?
  /// Browser calls wait here for the GUI, which hosts the pages.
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
  private var rowEdits: [UUID: RowEdits] = [:]
  /// Sessions with row edits not yet handed to the store.
  private var unsaved: Set<UUID> = []
  /// Subagent rows as the attached window was last sent them.
  private var delivered: [UUID: SentSubagents] = [:]
  private var notices: [SessionNotice] = [] {
    didSet { if !notices.isEmpty { wakeClient() } }
  }
  private var setupNotices: [WorktreeSetupNotice] = [] {
    didSet { if !setupNotices.isEmpty { wakeClient() } }
  }
  private var worktreeRemovedNotices: [WorktreeRemovedNotice] = [] {
    didSet { if !worktreeRemovedNotices.isEmpty { wakeClient() } }
  }
  /// Prompts on their way back to composers. Their bubbles have left the transcript, so each stays
  /// until a window answers that it saved it (`host/returned`). `sent` only says the attached
  /// window has been sent it once.
  ///
  /// They are the only copy of that text: every change is written to `returnsURL` at once, before
  /// the transcript without the bubbles is saved. The next host offers what is left there, so they
  /// never hold up retiring an idle host.
  private var returned: [(thread: ThreadInfo, prompt: ReturnedPrompt, sent: Bool)] = []
  private let returnsURL: URL
  private let features: [String]
  /// What the attached window listed. Empty for a window from before the list.
  private var windowFeatures: Set<String> = []
  private var takesPrompts: Bool { windowReads(.returnReceipts) }
  private func windowReads(_ feature: SessionHostFeature) -> Bool { windowFeatures.contains(feature.rawValue) }
  /// News other than returned prompts.
  private var hasNews: Bool {
    !dirty.isEmpty || !notices.isEmpty || installRequested
      || (windowReads(.worktreeSetupNotices) && !setupNotices.isEmpty)
      || (windowReads(.worktreeControl) && !worktreeRemovedNotices.isEmpty)
  }
  private var pending: SessionDelivery?
  private var sequence = 0
  private var ownerWatch: DispatchSourceProcess?
  private var owner: pid_t
  private var handingOff = false
  static let defaultGrace: TimeInterval = 10 * 60
  private let grace: TimeInterval
  /// Bumped whenever a window claims the host, so an older release timer does nothing.
  private var releaseGeneration = 0
  private var installRequested = false
  private var hasConfigured = false
  private(set) var finished = false
  /// Work a window asks after by ticket (`ticketed`), kept until it has collected the answer.
  private var tickets: [String: Task<JSON, Error>] = [:]
  private var ticketsRunning = 0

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
    // The journal is written before the transcript that drops the bubbles; a crash in between left
    // both. The journal's copy goes to a composer, so drop the bubbles before any window or session
    // sees them.
    var journaled: [UUID: Set<String>] = [:]
    for entry in returned { if let id = entry.prompt.id { journaled[entry.thread.id, default: []].insert(id) } }
    for (thread, ids) in journaled {
      if let kept = ReturnedPrompt.withoutReturned(store.loadTranscript(thread), receipts: ids) {
        store.saveTranscript(thread, kept)
      }
    }
    store.flush()
    coordinator.host = self
    coordinator.browser = browser
    try control.start()
    watchOwner(owner)
  }

  func threadInfo(for id: UUID) -> ThreadInfo? { threads[id] }
  /// The whole index, so ownership checks (`finish_agent_worktree remove`) see threads with no live
  /// session.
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
  func savedTranscript(_ id: UUID) async -> [ChatItem] {
    await Task.detached { [store] in store.loadTranscript(id) }.value
  }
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

  /// The session for a GUI action. A missing one is built from its cached transcript, decoded off
  /// the main actor so a long history doesn't stall other sessions. `fresh` says it was built here;
  /// `fingerprint` (only when `fingerprinting`) is of the rows the session shows.
  private func sessionForAction(_ info: ThreadInfo, fingerprinting: Bool)
    async -> (session: ThreadSession, fresh: Bool, fingerprint: TranscriptFingerprint?) {
    if let s = sessions[info.id] { return (s, false, nil) }
    let store = store, id = info.id
    let (cached, fingerprint) = await Task.detached(priority: .userInitiated) {
      var items = store.loadTranscript(id)
      guard fingerprinting else { return (items, nil as TranscriptFingerprint?) }
      // As the session's init does, so the digest is of the rows it shows.
      TranscriptReducer.stopSubagents(in: &items, includeAsync: true)
      if let settled = ThreadSession.settleOrphanedQueue(items) { items = settled }
      return (items, TranscriptFingerprint(items))
    }.value
    // Another request may have built it meanwhile.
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
      unsaved.insert(thread.id)
    }
    s.persistTranscript(in: store) { [weak self] in self?.unsaved.remove(thread.id) }
    s.onNeedsInput = { [weak self, weak s] info in
      if info.isHidden { s?.answerPlannerPermission() }
      else {
        // The observer marks the session dirty on a later turn. A drain right
        // now must carry the prompt alongside the notice, even without row edits.
        self?.dirty.insert(info.id)
        self?.notices.append(.permission(info))
      }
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
    s.onSettled = { [weak self] in self?.coordinator.noteSettled(thread.id) }
    s.returnsUnsentPrompts = takesPrompts
    s.onPromptsReturned = { [weak self, weak s] info, prompts in
      guard let self else { return }
      returned += prompts.map { (info, $0, false) }
      guard saveReturns() else {
        // Not on file: keep them in the transcript, marked unsent, rather than only in memory.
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

  /// The returns to put in a delivery, grouped by thread in the order made: the new ones, or with
  /// `all` (attach) every one without a receipt.
  private func returnsToSend(all: Bool) -> [PromptReturn] {
    let out = Self.grouped(returned.filter { all || !$0.sent })
    for i in returned.indices { returned[i].sent = true }
    return out
  }

  private static func grouped(_ entries: [(thread: ThreadInfo, prompt: ReturnedPrompt, sent: Bool)]) -> [PromptReturn] {
    var out: [PromptReturn] = []
    for entry in entries {
      if let last = out.indices.last, out[last].thread.id == entry.thread.id { out[last].prompts.append(entry.prompt) }
      else { out.append(PromptReturn(thread: entry.thread, prompts: [entry.prompt])) }
    }
    return out
  }

  /// The attached window can't take these: their bubbles go back to the transcripts, marked unsent.
  /// Each stays on file until its transcript is saved with it.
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

  /// False when the file couldn't be written or removed: it then holds what it held before.
  @discardableResult
  private func saveReturns() -> Bool {
    let out = Self.grouped(returned)
    do {
      if out.isEmpty {
        if FileManager.default.fileExists(atPath: returnsURL.path) { try FileManager.default.removeItem(at: returnsURL) }
      } else {
        try PrivateFile.write(JSONEncoder().encode(out), to: returnsURL)
      }
    } catch {
      NSLog("walrus: could not save returned prompts: %@", error.localizedDescription)
      return false
    }
    return true
  }

  /// Before a window attaches: let go of chats that are only being remembered, so every transcript
  /// opened since launch isn't packed and sent again. They are on disk, and `sessionForAction` and
  /// the window both reload them from there. Anything the window might not have, or only this host
  /// holds, keeps its session.
  private func releaseQuietSessions(after ack: Int) {
    var told = Set(notices.map(\.threadID)).union(returned.map(\.thread.id))
      .union(setupNotices.map(\.thread.id)).union(worktreeRemovedNotices.map(\.thread.id))
    if let last = pending, ack < last.sequence {
      told.formUnion(last.changes.map(\.state.thread.id))
      told.formUnion(last.notices.map(\.threadID))
    }
    func quiet(_ s: ThreadSession) -> Bool {
      let id = s.thread.id
      return !s.isConnected && s.agentPID == nil && s.status == .idle && s.permission == nil && s.lastError == nil
        && !s.approvesAll  // only this host holds it
        && s.retryItemID == nil && !s.isOffline && s.thread.remoteTurn != true && s.canRestartForUpdate
        && !dirty.contains(id) && !told.contains(id) && !unsaved.contains(id)
    }
    // A chat and its subagents go together: a parent still running can ask about any of them.
    func root(_ id: UUID) -> UUID {
      var id = id, seen: Set<UUID> = [id]
      while let parent = threads[id]?.parentThreadID, seen.insert(parent).inserted { id = parent }
      return id
    }
    let trees = Dictionary(grouping: sessions.values) { root($0.thread.id) }
    let candidates = trees.values.filter { $0.allSatisfy(quiet) }.flatMap { $0 }
    guard !candidates.isEmpty, !coordinator.hasActiveCalls else { return }
    store.flush()
    // The window reads the index, not this session, for a chat it isn't sent.
    guard let saved = store.loadIfReadable()?.threads else { return }
    let index = Dictionary(saved.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let known = Set(candidates.filter { s in
      index[s.thread.id].map { Store.savedForm(s.thread) == $0 } == true && store.transcriptSaved(s.thread.id) != false
    }.map(\.thread.id))
    for tree in trees.values where tree.allSatisfy({ known.contains($0.thread.id) }) {
      for id in tree.map(\.thread.id) {
        sessions[id] = nil
        rowEdits[id] = nil
        delivered[id] = nil
        observed.remove(id)
      }
    }
  }

  /// Only replayable changes belong here. A send adds its own result to the reply, even when it
  /// repeats an unacknowledged delivery.
  private func delivery(after ack: Int, restoring: Bool) -> SessionDelivery {
    if let last = pending, ack < last.sequence {
      // Returned prompts stay in `returned` until their receipts.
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
      delivered.removeAll()
      dirty.formUnion(sessions.keys)
    }
    let back = takesPrompts ? returnsToSend(all: restoring) : []
    let setup = windowReads(.worktreeSetupNotices) && !setupNotices.isEmpty ? setupNotices : nil
    let removed = windowReads(.worktreeControl) && !worktreeRemovedNotices.isEmpty ? worktreeRemovedNotices : nil
    sequence += 1
    let patching = windowReads(.subagentPatches) && features.contains(SessionHostFeature.subagentPatches.rawValue)
    let changes = dirty.compactMap { id -> SessionChange? in
      guard let s = sessions[id] else { return nil }
      let edits = rowEdits[id]
      var change = SessionChange(s, changedRows: edits?.all)
      if patching { delivered[id, default: SentSubagents()].pack(&change, edits, sequence: sequence) }
      rowEdits[id] = RowEdits()
      watch(s)
      return change
    }.sorted { ($0.state.thread.subagentDepth ?? 0) < ($1.state.thread.subagentDepth ?? 0) }
    dirty.removeAll()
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
      throw RPCError.invalid("No matching running Walrus installation")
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
        throw RPCError.invalid("Incompatible session host")
      }
      guard handingOff || owner == pid_t(pid) else {
        throw RPCError.invalid("Another Walrus window owns this host")
      }
      // A window from before the list gets the old behaviour.
      windowFeatures = Set(p["features"]?.array?.compactMap(\.string) ?? [])
      browser.supportsPageTools = windowReads(.browserPageTools)
      for s in sessions.values { s.returnsUnsentPrompts = takesPrompts }
      // Prompts handed back with no window attached, or to one that died before saving them, wait
      // for this one.
      if !takesPrompts, !returned.isEmpty { putBackReturns() }
      releaseQuietSessions(after: ack)
      // A new GUI can fail to decode a newer host: keep the handoff live until it has applied the
      // snapshot and claimed ownership.
      return try .packet(delivery(after: ack, restoring: true))
    case "host/claim":
      guard let pid = p["pid"]?.int, pid > 1, pid <= Int(Int32.max),
        handingOff || owner == pid_t(pid) else {
        throw RPCError.invalid("Session host ownership changed")
      }
      handingOff = false
      releaseGeneration += 1  // cancels the release timer
      watchOwner(pid_t(pid))
      return .null
    case "host/drain":
      for id in (try? p["resync"].required([UUID].self)) ?? [] where sessions[id] != nil {
        rowEdits[id] = nil
        dirty.insert(id)
      }
      return try .packet(delivery(after: ack, restoring: false))
    case "host/returned":
      // Saved in the window's draft: no longer the host's to keep.
      let ids = Set(p["ids"]?.array?.compactMap(\.string) ?? [])
      // Only once the transcripts without the bubbles are on disk: the journal entry is what
      // removes a bubble a crash left behind (see `init`).
      let owners = Set(returned.filter { $0.prompt.id.map(ids.contains) ?? false }.map(\.thread.id))
      // The newest save asked for by now postdates the bubbles' removal. Wait for that one: a
      // replacement save can sit behind a flush.
      let store = store
      let versions = owners.map { ($0, store.transcriptVersion($0)) }
      let landed = await Task.detached(priority: .utility) {
        versions.allSatisfy { $0.1 == 0 || store.waitForTranscript($0.0, version: $0.1) }
      }.value
      guard landed else {
        throw RPCError.failed("Could not save the transcript")
      }
      let before = returned
      returned.removeAll { $0.prompt.id.map(ids.contains) ?? false }
      guard saveReturns() else {
        // The file still offers them to the next host. Answering would make the window forget its
        // receipts and take them twice.
        returned = before
        throw RPCError.failed("Could not save returned prompts")
      }
      return .null
    case "host/wake":
      if hasNews || finished || (takesPrompts && returned.contains { !$0.sent }) { return true }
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
      // Hosted sessions and prewarm share one installer queue and in-flight map.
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
      // No cache from an older GUI, or one this can't decode: every row goes.
      let cache = try? p["cache"].required(TranscriptFingerprint.self)
      let (s, fresh, fingerprint) = await sessionForAction(info, fingerprinting: cache != nil)
      // The GUI already shows these rows: send only later edits. A missing entry sends them all.
      if fresh, let cache, let fingerprint, cache.matches(fingerprint) {
        rowEdits[info.id] = RowEdits()
      }
      var accepted: [String]?
      var submissionRefusal: String?
      switch action {
      case .connect:
        try requireEnabled(s)
        s.connect()
      case .send(let text, let files):
        try requireEnabled(s)
        let submission = features.contains(SessionHostFeature.submissionIDs.rawValue) ? p["submission"]?.string : nil
        let expected = p["ifHostStopCount"]?.int
        let thread = info.id
        var taken = true
        func journaled() -> Bool {
          returned.contains { $0.thread.id == thread && $0.prompt.id == submission }
        }
        if let submission {
          if journaled() {
            accepted = [submission]
          } else if let pending = s.submitNamed(text, attachments: files, id: submission, ifStopCount: expected) {
            // The writer may take the prompt, or Stop return it, during the wait for the
            // transcript. Resolve all copies of this action once.
            var saved = false
            if pending.accepted == nil {
              let version = store.transcriptVersion(thread), store = store
              saved = await Task.detached(priority: .userInitiated) {
                store.waitForTranscript(thread, version: version)
              }.value
            }
            if s.acceptsSubmission(pending, transcriptSaved: saved, returned: journaled()) {
              accepted = [submission]
            } else {
              submissionRefusal = ThreadSession.transcriptSaveRefusal
            }
          } else { taken = false }
        } else {
          taken = s.submit(text, attachments: files, id: nil, ifStopCount: expected)
        }
        if !taken, let expected, expected != s.stopCount {
          submissionRefusal = "Your message wasn’t sent because the thread was stopped."
        }
      case .cancel: s.cancelTurn()  // the requesting mirror already counted this Stop
      case .respond(let id, let choice): s.respond(promptID: id, optionID: choice)
      case .approveAll(let on): s.setApprovesAll(on)
      case .mode(let id): s.setMode(id)
      case .model(let id): s.setModel(id)
      case .setting(let id, let value): s.setSetting(id, value: value)
      case .shutdown: s.shutdown()
      case .retry(let errorID):
        try requireEnabled(s)
        // Only the error the window showed the button under: another prompt may have failed since.
        if let errorID, errorID == s.retryItemID { s.retry() }
      case .unqueue(let id, let edit): s.removeQueued(id, edit: edit)
      case .steer(let id): s.steerQueued(id)
      case .switchAgent(let id) where id == s.thread.agent:
        break  // a repeat of a switch already made
      case .switchAgent(let id):
        let spec = resolvedSpec(id)
        guard spec.enabled else { throw RPCError.invalid("Enable \(spec.name) in Settings before switching to it.") }
        guard s.switchAgent(to: spec) else {
          throw RPCError.invalid("Wait for the current turn to finish before switching agents.")
        }
      case .editThread(let original, let edit):
        // Preserve agent-assigned IDs and preferences changed since delivery.
        let merged = try ThreadInfo.mergingChanges(from: original, to: edit, into: s.thread)
        s.updateThread { $0 = merged }
      }
      dirty.insert(info.id)
      var reply = delivery(after: ack, restoring: false)
      reply.accepted = accepted
      reply.submissionRefusal = submissionRefusal
      return try .packet(reply)
    case "host/prepareWorktreeRemoval":
      // The window is about to remove a checkout its threads stay on. Needs `worktreeControl`.
      let ids = try p["ids"].required([UUID].self)
      let requireIdle = p["requireIdle"]?.bool ?? true
      return try await ticketed(p) { [self] in
        switch await coordinator.prepareWorktreeRemoval(ids: ids, requireIdle: requireIdle) {
        case .busy(let id): return .string(id.uuidString)
        case .ready, .unsupported:
          for id in ids where sessions[id] != nil { dirty.insert(id) }
          return .null
        }
      }
    case "host/cancelSpawns":
      coordinator.noteSessionCancelled(try p["id"].required(UUID.self))
      return .null
    case "host/delete":
      let id = try p["id"].required(UUID.self)
      return try await ticketed(p) { [self] in
        await delete(id)
        return .null
      }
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
      // Long poll; nil tells the GUI to poll again.
      let wait = min(max(p["wait"]?.double ?? 25, 1), 60)
      return try await browser.next(wait: wait).map { try .packet($0) } ?? .null
    case "host/browserReply":
      browser.reply(try p["id"].required(UUID.self), try p["reply"].required(BrowserReply.self))
      return .null
    case "host/offers", "host/lookUpOptions":
      // Only an enabled agent of the host's own config; the window sends no command to run.
      if method == "host/lookUpOptions", let id = p["agent"]?.string,
        let spec = config.availableAgents().first(where: { $0.id == id }) { await coordinator.lookUpOptions(for: spec) }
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
      // Includes anything still waiting for a receipt (the window skips what it had saved).
      guard p["returns"]?.bool == true, takesPrompts else { return try .packet(sessions.values.map(\.thread)) }
      // The file keeps them: this reply may never be read. The next host offers them again.
      let back = returnsToSend(all: true)
      return try .packet(SessionQuitReply(threads: sessions.values.map(\.thread), returned: back))
    default: throw RPCError(code: RPCError.methodNotFound, message: "Unknown session host method")
    }
  }

  /// Returns only once the agent has exited and nothing else of the thread's runs: the GUI removes
  /// the worktree next, and either could write into it.
  private func delete(_ id: UUID) async {
    let s = sessions.removeValue(forKey: id)
    // Nothing of a deleted thread is saved or reported again.
    s?.onItemsChange = nil
    s?.onRowEdits = nil
    s?.onNeedsInput = nil
    s?.onTurnEnd = nil
    s?.onError = nil
    s?.onPromptsReturned = nil
    coordinator.noteThreadDeleted(id)
    // Before any wait: the window may quit meanwhile, and this host with it.
    threads[id] = nil
    rowEdits[id] = nil
    delivered[id] = nil
    observed.remove(id)
    dirty.remove(id)
    unsaved.remove(id)
    notices.removeAll { $0.threadID == id }
    setupNotices.removeAll { $0.thread.id == id }
    worktreeRemovedNotices.removeAll { $0.thread.id == id }
    returned.removeAll { $0.thread.id == id }
    saveReturns()
    store.deleteTranscript(id)
    // A copy still running would write into the worktree or bring its terminal back.
    await WorktreeSetupRuns.cancelAndWait([id])
    await s?.terminate()
    // A `finish_agent_worktree remove` still running re-checks the thread after each wait and
    // stops, or finishes its git work before this goes on.
    await coordinator.waitForWorktreeRemovals(for: [id])
  }

  /// Runs `work` once per ticket and answers `pending` if it isn't done within a moment. The window
  /// sends one request at a time, so waiting here for a large checkout to be deleted would hold up
  /// every chat. A window that sends no ticket gets the answer when the work is done.
  private func ticketed(_ p: JSON, _ work: @escaping @MainActor () async throws -> JSON) async throws -> JSON {
    guard let ticket = p["ticket"]?.string else { return try await work() }
    let asked = tickets[ticket]
    if asked == nil { ticketsRunning += 1 }
    let task = asked ?? Task {
      defer { ticketsRunning -= 1 }
      return try await work()
    }
    tickets[ticket] = task
    let done = await withCheckedContinuation { (next: CheckedContinuation<Bool, Never>) in
      var waiting: CheckedContinuation<Bool, Never>? = next
      func answer(_ done: Bool) {
        waiting?.resume(returning: done)
        waiting = nil
      }
      Task { @MainActor in
        _ = await task.result
        answer(true)
      }
      // Only the first request waits: it covers nearly all of these.
      Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(asked == nil ? 1000 : 20))
        answer(false)
      }
    }
    guard done else { return ["pending": true] }
    tickets[ticket] = nil
    return try await task.value
  }

  private func requireEnabled(_ s: ThreadSession) throws {
    guard s.spec.enabled else { throw RPCError.invalid("Enable this agent in Settings before starting a turn.") }
  }

  /// Only the host can tell whether an adapter can reload or a bridge caller is waiting. Check and
  /// shut down in one main-actor turn so no work can start in between.
  private func canRetire(after ack: Int) -> Bool {
    !hasNews && (pending == nil || pending?.sequence == ack) && idleEnoughToStop
  }

  private func wakeClient() {
    waiting?.resume(returning: true)
    waiting = nil
  }

  /// Keep running with no window: the next Walrus to launch reclaims the host through the handoff
  /// record (`host/attach` + `host/claim`). If none does within `grace`, stop everything.
  private func release(_ browserMessage: String) {
    guard !finished else { return }
    handingOff = true
    // The window is going: fail its browser calls now rather than at their timeouts. The next one
    // re-polls.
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

  /// No window came back to receive the threads' final state, so merge it into the saved index
  /// (session IDs, new subagent threads). Never over an unreadable or missing index; for a partly
  /// readable one `loadMergeable` keeps a copy first, since saving drops what couldn't be read.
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

  /// No turn or queued prompt mid-flight, no subagent call waiting, and every connected adapter
  /// able to reload its conversation.
  private var idleEnoughToStop: Bool {
    !coordinator.hasActiveCalls && ticketsRunning == 0 && sessions.values.allSatisfy(\.canRestartForUpdate)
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

  /// The window died without a handoff (crash, force quit). Its agents keep working for `grace` so
  /// a relaunch picks them back up.
  private func ownerExited() {
    if idleEnoughToStop { shutdown() } else { release("The Walrus window closed. Try again once it is reopened.") }
  }

  private func shutdown() {
    guard !finished else { return }
    ownerWatch?.cancel()
    wakeClient()
    browser.detach()
    coordinator.bridge.stop()
    // Prompts never written are not left looking sent: for a window that takes them they join
    // `returned`, on file for the next composer. Otherwise they stay in the transcript, marked
    // unsent.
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
