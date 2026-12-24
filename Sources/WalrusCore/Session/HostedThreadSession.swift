import CryptoKit
import Foundation
import Observation

/// Presentation state travels across the update boundary. Agent objects, request IDs,
/// permission decisions and the actual prompt queue always stay in the session host.
struct SessionPresentation: Codable, Equatable {
  var thread: ThreadInfo
  var status: ThreadStatus
  var permission: PermissionPrompt?
  var error: String?
  var modes, models, commands: [SessionChoice]
  var currentMode, currentModel: String?
  var settings: [SessionSetting]
  var contextUsed, contextSize: Int?
  var connected, installing, modeRestoreFailed: Bool
  var version: String?
  var queued: [String]
  var pid: Int32?
  // Added after protocol v1. Optional both ways: an older host omits them (the mirror then
  // hides what depends on them) and an older window ignores them.
  /// One id per `queued` entry.
  var queuedIDs: [String]?
  var retryItemID: String?
  var turnStarted: Date?
  /// A prompt outside `queued` is still on its way: a Retry attempt, or a follow-up being
  /// steered into the running turn.
  var pendingRetry: Bool?
  /// Stops initiated on this host for this session. A window already counted its own Stop.
  var hostStopCount: Int?
  /// The queued ids "Send now" can steer into the running turn.
  var steerableIDs: [String]?
  var mcpLaunch: MCPLaunch?
  /// The connection to the thread's device is down for now.
  var offline: Bool?

  @MainActor init(_ s: ThreadSession) {
    thread = s.thread
    status = s.status
    permission = s.permission
    error = s.lastError
    modes = s.modes
    models = s.models
    commands = s.commands
    currentMode = s.currentMode
    currentModel = s.currentModel
    settings = s.settings
    contextUsed = s.contextUsed
    contextSize = s.contextSize
    connected = s.isConnected
    installing = s.installingAdapter
    modeRestoreFailed = s.modeRestoreFailed
    version = s.agentVersion
    mcpLaunch = s.mcpLaunch
    queued = s.queued
    pid = s.agentPID
    queuedIDs = s.queuedIDs
    retryItemID = s.retryItemID
    turnStarted = s.turnStarted
    pendingRetry = s.hasPendingPrompts && s.queued.isEmpty ? true : nil
    hostStopCount = s.stopCount
    steerableIDs = s.steerableIDs.isEmpty ? nil : s.steerableIDs
    offline = s.isOffline ? true : nil
  }
}

struct SessionChange: Codable {
  var state: SessionPresentation
  /// Only rows changed since the previous delivery cross the socket while streaming.
  var count: Int
  var edits: [Int: ChatItem]
  var full: Bool

  @MainActor init(_ s: ThreadSession, changedRows: IndexSet?) {
    state = SessionPresentation(s)
    let items = s.items
    count = items.count
    full = changedRows == nil
    edits = [:]
    for i in changedRows ?? IndexSet(integersIn: items.indices) {
      edits[i] = items[i]
    }
  }
}

/// What a mirror already shows of its transcript, sent with its connect. When the host has to
/// create the session for it, it loads the same cached file the GUI decoded; if the result is
/// identical, the first delivery leaves the rows out instead of packing, base64-ing and
/// reconciling every one of them on the main actor. Anything short of every field of every
/// row can accept a different transcript (an earlier tool row that finished in the file but
/// not on screen), so it is a digest of the whole encoding. `Hasher` is seeded per process,
/// so it is SHA-256 over sorted-key JSON, which both processes produce identically.
/// Hosts that predate it ignore the field; a cache without a digest resends every row.
package struct TranscriptFingerprint: Codable, Equatable, Sendable {
  package var count: Int
  package var digest: String

  /// Costs a full encode of the transcript: build it off the main actor.
  package init(_ items: [ChatItem]) {
    count = items.count
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    // An unencodable transcript gets no digest, which never matches.
    digest = (try? encoder.encode(items)).map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? ""
  }

  /// An empty transcript has nothing to skip.
  package func matches(_ other: TranscriptFingerprint) -> Bool {
    count > 0 && !digest.isEmpty && other == self
  }

  package func matches(_ items: [ChatItem]) -> Bool {
    matches(Self(items))
  }
}

enum SessionAction: Codable {
  case connect, send(String, [Attachment]), cancel, respond(String, String)
  case mode(String), model(String), setting(String, String), shutdown
  case editThread(ThreadInfo, ThreadInfo)
  // An older host can't decode these and fails the action. They are only sent to a host
  // that lists the matching `SessionHostFeature`.
  /// The error row Retry was shown under. The host resends only if that is still its
  /// current retryable error.
  case retry(String?)
  /// Queued prompt id, and whether its text goes back to the composer.
  case unqueue(String, Bool)
  /// Queued prompt id to send into the running turn now (`SessionHostFeature.steering`).
  case steer(String)
  /// Continue the thread with this agent id (`SessionHostFeature.agentSwitch`).
  case switchAgent(String)
}

enum SessionNotice: Codable {
  case ended(ThreadInfo, String?, String?), error(ThreadInfo, String), permission(ThreadInfo)

  var threadID: UUID {
    switch self {
    case .ended(let info, _, _), .error(let info, _), .permission(let info): return info.id
    }
  }
}

struct SessionDelivery: Codable {
  var sequence: Int
  var changes: [SessionChange]
  var notices: [SessionNotice]
  var installRequested: Bool?
  /// Only sent on attach. Protocol v1 hosts predating build identity omit it.
  var hostBuild: String?
  /// Only sent on attach: the host's `SessionHostFeature`s. Older hosts omit it.
  var features: [String]?
  /// Prompts going back to composers. Only sent to a window that listed `returnReceipts`,
  /// and sent again on its next attach until it answers `host/returned`.
  var returned: [PromptReturn]?
  /// Subagent worktree setup failures and fork-PR skips. Only sent to a window that listed
  /// `worktreeSetupNotices`.
  var setupNotices: [WorktreeSetupNotice]? = nil
  /// Worktrees `finish_agent_worktree remove` took away. Only sent to a window that listed
  /// `worktreeControl`.
  var worktreeRemovedNotices: [WorktreeRemovedNotice]? = nil
  /// The submission ids of sends this reply's action queued (`SessionHostFeature.submissionIDs`).
  var accepted: [String]? = nil
  /// Why this send was withdrawn. Older hosts can return the prompt without an explanation.
  var submissionRefusal: String? = nil
}

/// `host/quit`'s reply to a window that passed `returns`: the final thread index, and the
/// prompts of the queues it stopped. Other windows get the bare thread list.
struct SessionQuitReply: Codable {
  var threads: [ThreadInfo]
  var returned: [PromptReturn]?
}

extension JSON {
  /// Encode typed local IPC payloads once, preserving integer precision and arbitrary JSON fields.
  static func packet<T: Encodable>(_ value: T) throws -> JSON {
    .string(try JSONEncoder().encode(value).base64EncodedString())
  }

  func unpack<T: Decodable>(_ type: T.Type) throws -> T {
    guard let string, let data = Data(base64Encoded: string) else {
      throw RPCError(code: RPCError.invalidParams, message: "Invalid session host packet")
    }
    return try JSONDecoder().decode(type, from: data)
  }
}

/// The existing views bind to this ThreadSession just as they do to an in-process session.
@MainActor
final class HostedThreadSession: ThreadSession {
  private var client: SessionHostClient
  @Observable final class RemoteState {
    var queued: [String] = []
    var queuedIDs: [String]?
    var steerableIDs: [String] = []
    var pendingRetry = false
    var pid: Int32?
  }
  private let remote = RemoteState()
  override var queued: [String] { remote.queued }
  /// Nil (rows shown without controls) unless the host can take `unqueue`.
  override var queuedIDs: [String]? {
    client.supports(.queueEditing) && !thread.isSubagent ? remote.queuedIDs : nil
  }
  /// Empty unless the host can take `steer`.
  override var steerableIDs: [String] {
    client.supports(.steering) && !thread.isSubagent ? remote.steerableIDs : []
  }
  override func steerQueued(_ id: String) {
    guard !checkoutChanging(thread.cwd), steerableIDs.contains(id) else { return }
    // Once per click: the host's next presentation lists what is still steerable.
    remote.steerableIDs = []
    perform(.steer(id))
  }
  /// Until the delivery arrives, an empty mirror queue can hide a turn already
  /// submitted to the host. Don't let a checkout switch through that gap.
  private var pendingSends = 0
  override var hasPendingPrompts: Bool { pendingSends > 0 || !remote.queued.isEmpty || remote.pendingRetry }
  override var hasUniquePromptIDs: Bool { client.supports(.uniquePromptIDs) }
  override func hostLists(_ feature: SessionHostFeature) -> Bool { client.supports(feature) }
  override func returnsSaved(_ ids: [String], confirmed: @escaping @MainActor () -> Void) {
    client.acknowledgeReturns(ids, confirmed: confirmed)
  }
  /// No receipt goes to the host, which keeps them and sends them again on the next attach.
  override func returnsNotSaved(_ prompts: [ReturnedPrompt]) {}
  override var agentPID: Int32? { remote.pid }
  /// A connect is on its way: views call `connect()` on every appearance.
  private var connecting = false
  /// Edits shown optimistically whose reply hasn't arrived. Deliveries built before the
  /// host saw them would put the old thread back, so they leave `thread` alone meanwhile.
  private var pendingEdits = 0
  /// Prompts answered whose reply hasn't arrived. The prompt goes away at once, and a
  /// delivery built before the host saw the answer doesn't bring it back.
  private var answered: Set<String> = []
  /// The thread as the host last reported it (or as the index had it before any delivery).
  /// A failed edit goes back to this, not to whatever was on screen when it was made: with
  /// A→B→C where both fail, B is a value the host never accepted.
  private var confirmedThread: ThreadInfo
  /// Per host. The composer's stopCount also includes local Stops and survives host swaps.
  private var hostStopCount = 0
  /// Whether this mirror has had a delivery from the current host, which then has its
  /// session. Until then any action may be the one that builds the session there from the
  /// cached file, so each carries the rows shown for a fingerprint; after it, none does,
  /// sparing a whole-transcript encode on every reconnect of a thread the host already runs.
  private var hostHasSession = false

  init(thread: ThreadInfo, spec: AgentSpec, cached: [ChatItem], client: SessionHostClient) {
    self.client = client
    confirmedThread = thread
    // The host holds the queue, and may still be holding it: it settles rows it outlived.
    super.init(thread: thread, spec: spec, cachedItems: cached, holdsQueue: false)
  }

  /// Views retain this mirror across a host swap. Restore previously live adapters and
  /// leave preloaded transcripts and terminal handoffs dormant until opened again.
  func reconnect(to host: SessionHostClient) {
    if client !== host {
      hostStopCount = 0
      hostHasSession = false
      switchingAgent = false  // the retired host's reply never comes; the new one is asked afresh
      stopCount += 1  // a check begun against the retired host cannot send to its replacement
    }
    client = host
    // The failed prompt Retry would resend was the retired host's; the new one has none.
    if retryItemID != nil { retryItemID = nil }
    guard isConnected || isBusy || !queued.isEmpty else { return }
    // These belong to the retired process even if the first action on the new host fails.
    isConnected = false
    installingAdapter = false
    remote.pid = nil
    remote.queued = []
    remote.queuedIDs = nil
    remote.steerableIDs = []
    remote.pendingRetry = false
    turnStarted = nil
    permission = nil
    if spec.enabled && !handedOff && !thread.archived {
      // As `connect()` does, so a view appearing meanwhile doesn't send a second one.
      connecting = true
      perform(.connect, prepare: { [weak self] in self?.connecting = false })
    } else {
      perform(.shutdown)
    }
  }

  /// Controls go out in order behind the client's queue; the host's reply updates this
  /// mirror when it arrives instead of holding the main actor until it does.
  /// Until the host has delivered this session (`hostHasSession`), any action can be the one
  /// that creates it there, so each carries the rows for a fingerprint. The array is
  /// copy-on-write: capturing it here costs nothing, and the digest is computed on the
  /// control queue.
  /// `failed` may say what the failure means for the control (the error shown otherwise).
  private func perform(_ action: SessionAction, params: [String: JSON] = [:],
    prepare: @escaping @MainActor () -> Void = {},
    applied: @escaping @MainActor (SessionDelivery) -> Void = { _ in },
    failed: @escaping @MainActor (Error) -> String? = { _ in nil }) {
    // Known here already, and an older host might run a thread it can't place on this Mac.
    if case .unavailable(let reason) = route {
      switch action {
      case .connect, .send, .retry, .switchAgent:
        prepare()
        let error = HostControlChannel.NotSent(RemoteError(message: reason))
        let message = failed(error) ?? reason
        status = .error
        lastError = message
        onError?(thread, message)
        return
      default: break
      }
    }
    let shown = hostHasSession ? nil : items
    let sending: Bool
    switch action {
    case .send, .retry, .steer: sending = true
    default: sending = false
    }
    if sending { pendingSends += 1 }
    client.perform(action, thread: thread, shown: shown, params: params, prepare: { [weak self] in
      if sending { self?.pendingSends -= 1 }
      prepare()
    }, applied: applied) { [weak self] error in
      let message = failed(error) ?? error.localizedDescription
      guard let self else { return }
      status = .error
      lastError = message
      onError?(thread, message)
    }
  }

  override func connect() {
    guard !handedOff, !isConnected, !connecting else { return }
    connecting = true
    perform(.connect, prepare: { [weak self] in self?.connecting = false })
  }
  /// The composer has already let go of the prompt, so it is held here until the host
  /// takes it. One the host never got (or refused) goes back to the composer like any
  /// unsent prompt. One whose fate is unknown (written, then the link dropped) goes back
  /// too, but saying so: it may also be in the transcript once the host is back, and
  /// whether to send it again is the user's call. Nothing here resends it.
  override func send(_ text: String, attachments: [Attachment]) {
    if returnIfChangingCheckout(text, attachments) { return }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else { return }
    submissionNotice = nil
    perform(.send(text, attachments), params: attachmentCheck(attachments), applied: { [weak self] batch in
      if let reason = batch.submissionRefusal, let self {
        submissionNotice = reason
        onPromptsReturned?(thread, [ReturnedPrompt(text: text, attachments: attachments)])
      }
    }, failed: { [weak self] error in
      guard let self else { return nil }
      let reached = HostControlChannel.reachedHost(error)
      if reached == true { return nil }
      onPromptsReturned?(thread, [ReturnedPrompt(text: text, attachments: attachments)])
      return HostControlChannel.unsentNotice(error, reached: reached)
    })
  }

  override var namesSubmissions: Bool { client.supports(.submissionIDs) }

  /// The composer checks stopCount immediately before sending. The host may already have
  /// stopped this session while its delivery is still in flight. Older hosts ignore this.
  private func attachmentCheck(_ attachments: [Attachment]) -> [String: JSON] {
    attachments.isEmpty ? [:] : ["ifHostStopCount": .int(hostStopCount)]
  }

  /// As `send`, with the window's outbox in on it. The host names the bubble `submission`,
  /// so the prompt goes back to the composer under that id whatever happens: here when the
  /// host never got it or its reply was lost, and from the host if it queued it and later
  /// hands it back. Whichever comes second is skipped (`DraftStore.hasTakenReturn`), so the
  /// draft holds it once. A reply that lists it is the host's word that it is queued.
  override func send(_ text: String, attachments: [Attachment], submission: String) {
    if returnIfChangingCheckout(text, attachments, id: submission) { return }
    guard namesSubmissions else { return send(text, attachments: attachments) }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else {
      onSubmissionAccepted?(thread, submission)  // nothing to keep
      return
    }
    let back = [ReturnedPrompt(id: submission, text: text, attachments: attachments)]
    submissionNotice = nil
    var params = attachmentCheck(attachments)
    params["submission"] = .string(submission)
    perform(.send(text, attachments), params: params, applied: { [weak self] batch in
      guard let self else { return }
      if batch.accepted?.contains(submission) == true {
        onSubmissionAccepted?(thread, submission)
      } else {
        // Answered without queueing it (a Terminal UI thread says so in its transcript).
        onPromptsReturned?(thread, back)
        if let reason = batch.submissionRefusal { submissionNotice = reason }
      }
    }, failed: { [weak self] error in
      guard let self else { return nil }
      let reached = HostControlChannel.reachedHost(error)
      if reached == true {
        // Answered, but unreadably: it was taken as before, and the bubble will show.
        onSubmissionAccepted?(thread, submission)
        return nil
      }
      onPromptsReturned?(thread, back)
      return HostControlChannel.unsentNotice(error, reached: reached)
    })
  }
  override func cancel() {
    stopCount += 1
    perform(.cancel)
  }
  /// The host removes it and, for an edit, sends the text back in a delivery: a prompt that
  /// started meanwhile stays where it is instead of also landing in the composer.
  override func removeQueued(_ id: String, edit: Bool) {
    guard client.supports(.queueEditing) else { return }
    if edit { editsReturning += 1 }
    // The text arrives with the reply's delivery, applied right after `prepare`.
    perform(.unqueue(id, edit), prepare: { [weak self] in if edit { self?.editsReturning -= 1 } })
  }
  /// Edits asked for whose reply hasn't arrived.
  private var editsReturning = 0
  override var returningEdit: Bool { editsReturning > 0 }
  override func retry() {
    guard !checkoutChanging(thread.cwd), client.supports(.retry), spec.enabled, !thread.isSubagent, let shown = retryItemID else { return }
    retryItemID = nil  // a second click must not resend it twice
    perform(.retry(shown))
  }
  override func respond(promptID: String, optionID: String) {
    guard answered.insert(promptID).inserted else { return }  // a second click on the same prompt
    let hidden = permission?.id == promptID ? permission : nil
    if hidden != nil { permission = nil }
    perform(.respond(promptID, optionID), prepare: { [weak self] in
      self?.answered.remove(promptID)
    }, failed: { [weak self] _ in
      // The host never got the answer: put the question back so it can be answered again.
      if let self, let hidden, permission == nil { permission = hidden }
      return nil
    })
  }
  /// Only a host that can take the action offers the switch, and not while one is on its
  /// way: until the host's reply `thread.agent` still names the old agent, so a second
  /// pick would be judged against the wrong one.
  override var canSwitchAgent: Bool {
    client.supports(.agentSwitch) && !switchingAgent && super.canSwitchAgent
  }
  /// A switch was sent and the host hasn't answered yet.
  private var switchingAgent = false
  override var isSwitchingAgent: Bool { switchingAgent }
  /// The host stops the old agent, marks the transcript and starts the new one; its
  /// delivery brings the new thread back (and with it the new spec, see `AppModel`).
  @discardableResult
  override func switchAgent(to newSpec: AgentSpec) -> Bool {
    switchAgent(to: newSpec, thenModel: nil)
  }
  /// The model goes only after the host has applied the switch (the delivery is applied
  /// before `applied` runs, so `thread.agent` is the new one by then). Sent behind it on
  /// the same queue instead, it would still run if the host refused the switch, on the old
  /// agent. A file check still running for a prompt would send it to the new agent; it
  /// stops here, as the in-process switch's shutdown stops it.
  @discardableResult
  override func switchAgent(to newSpec: AgentSpec, thenModel model: String?) -> Bool {
    guard canSwitchAgent, newSpec.id != thread.agent else { return false }
    cancelComposerFileCheck()
    switchingAgent = true
    perform(
      .switchAgent(newSpec.id), prepare: { [weak self] in self?.switchingAgent = false },
      applied: { [weak self] _ in
        // `confirmedThread`, not `thread`: an edit queued behind the switch (a rename) keeps
        // `thread` at the window's copy until its own reply, which still names the old agent.
        guard let self, let model, confirmedThread.agent == newSpec.id else { return }
        setModel(model)
      })
    return true
  }
  override func setMode(_ id: String) { perform(.mode(id)) }
  override func setModel(_ id: String) { perform(.model(id)) }
  override func setSetting(_ id: String, value: String) { perform(.setting(id, value)) }
  override func shutdown() {
    cancelComposerFileCheck()
    perform(.shutdown)
  }
  /// Shown at once, as an in-process session does; the host merges it with changes the agent
  /// made meanwhile and the reply brings back the result.
  override func updateThread(_ change: (inout ThreadInfo) -> Void) {
    let original = thread
    var edited = original
    change(&edited)
    guard edited != original else { return }
    pendingEdits += 1
    thread = edited
    onThreadChange?(edited)
    perform(.editThread(original, edited), prepare: { [weak self] in
      self?.pendingEdits -= 1
    }, failed: { [weak self] _ in
      // Undo once no other edit is still on its way, and only if nothing newer replaced it.
      guard let self, pendingEdits == 0, thread == edited, thread != confirmedThread else { return nil }
      thread = confirmedThread
      onThreadChange?(thread)
      return nil
    })
  }

  func apply(_ change: SessionChange) {
    let s = change.state
    hostHasSession = true
    if let count = s.hostStopCount, count > hostStopCount {
      stopCount += count - hostStopCount
      hostStopCount = count
    }
    applyHostedRows(change)
    confirmedThread = s.thread
    if pendingEdits == 0, thread != s.thread { thread = s.thread; onThreadChange?(thread) }
    if status != s.status { status = s.status }
    let prompt = s.permission.flatMap { answered.contains($0.id) ? nil : $0 }
    if permission != prompt { permission = prompt }
    if lastError != s.error { lastError = s.error }
    if modes != s.modes { modes = s.modes }
    if models != s.models { models = s.models }
    if commands != s.commands { commands = s.commands }
    if settings != s.settings { settings = s.settings }
    if currentMode != s.currentMode { currentMode = s.currentMode }
    if currentModel != s.currentModel { currentModel = s.currentModel }
    if contextUsed != s.contextUsed { contextUsed = s.contextUsed }
    if contextSize != s.contextSize { contextSize = s.contextSize }
    if isConnected != s.connected { isConnected = s.connected }
    if installingAdapter != s.installing { installingAdapter = s.installing }
    if modeRestoreFailed != s.modeRestoreFailed { modeRestoreFailed = s.modeRestoreFailed }
    if mcpLaunch != s.mcpLaunch { mcpLaunch = s.mcpLaunch }
    if agentVersion != s.version { agentVersion = s.version }
    if remote.queued != s.queued { remote.queued = s.queued }
    if remote.queuedIDs != s.queuedIDs { remote.queuedIDs = s.queuedIDs }
    if remote.steerableIDs != (s.steerableIDs ?? []) { remote.steerableIDs = s.steerableIDs ?? [] }
    if isOffline != (s.offline == true) { isOffline = s.offline == true }
    if remote.pendingRetry != (s.pendingRetry == true) { remote.pendingRetry = s.pendingRetry == true }
    if remote.pid != s.pid { remote.pid = s.pid }
    let retryID = client.supports(.retry) ? s.retryItemID : nil
    if retryItemID != retryID { retryItemID = retryID }
    if turnStarted != s.turnStarted { turnStarted = s.turnStarted }
  }
}
