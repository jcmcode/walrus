import CryptoKit
import Foundation
import Observation

/// Presentation state crosses the update boundary. Agent objects, request IDs, permission decisions
/// and the prompt queue stay in the session host.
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
  // Added after protocol v1. Optional both ways: an older host omits them, an older window ignores them.
  /// One id per `queued` entry.
  var queuedIDs: [String]?
  var retryItemID: String?
  var turnStarted: Date?
  /// A prompt outside `queued` is on its way: a Retry, or a follow-up being steered in.
  var pendingRetry: Bool?
  /// Stops initiated on this host for this session. A window already counted its own Stop.
  var hostStopCount: Int?
  /// The queued ids "Send now" can steer into the running turn.
  var steerableIDs: [String]?
  var mcpLaunch: MCPLaunch?
  /// The connection to the thread's device is down for now.
  var offline: Bool?
  /// The next Stop ends the agent (`ThreadSession.canForceStop`).
  var forceStop: Bool?
  var approvesAll: Bool?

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
    forceStop = s.canForceStop ? true : nil
    approvesAll = s.approvesAll ? true : nil
  }
}

struct SessionChange: Codable {
  var state: SessionPresentation
  /// Only rows changed since the previous delivery cross the socket.
  var count: Int
  var edits: [Int: ChatItem]
  var full: Bool
  /// Subagent rows sent without the children the window has. Only for a window that listed
  /// `subagentPatches`; these rows are not in `edits`.
  var patches: [Int: SubagentPatch]? = nil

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

/// What a mirror already shows, sent with its connect: if the host's cached rows are identical, the
/// first delivery leaves them out. A digest of the whole encoding (SHA-256 over sorted-key JSON,
/// since `Hasher` is seeded per process), because comparing less could accept a different
/// transcript. Hosts that predate it ignore the field; a cache without a digest resends every row.
package struct TranscriptFingerprint: Codable, Equatable, Sendable {
  package var count: Int
  package var digest: String

  /// Costs a full encode of the transcript: build it off the main actor.
  package init(_ items: [ChatItem]) {
    count = items.count
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    // An unencodable transcript gets no digest, which never matches.
    digest = (try? TranscriptRows.encode(items, with: encoder)).map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? ""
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
  // An older host can't decode these: only sent to one listing the matching `SessionHostFeature`.
  /// The error row Retry was shown under. The host resends only if that is still current.
  case retry(String?)
  /// Queued prompt id, and whether its text goes back to the composer.
  case unqueue(String, Bool)
  /// Queued prompt id to send into the running turn now (`SessionHostFeature.steering`).
  case steer(String)
  /// Continue the thread with this agent id (`SessionHostFeature.agentSwitch`).
  case switchAgent(String)
  /// Turn "Approve all for this session" on or off (`SessionHostFeature.approveAll`).
  case approveAll(Bool)

  /// The case alone. What it carries (prompts, answers) must never reach a log.
  var name: String { Mirror(reflecting: self).children.first?.label ?? "\(self)" }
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
  /// Only sent on attach. Older hosts omit it.
  var hostBuild: String?
  /// Only sent on attach. Older hosts omit it.
  var features: [String]?
  /// Only sent to a window that listed `returnReceipts`, and again on each attach until it answers
  /// `host/returned`.
  var returned: [PromptReturn]?
  /// Only sent to a window that listed `worktreeSetupNotices`.
  var setupNotices: [WorktreeSetupNotice]? = nil
  /// Only sent to a window that listed `worktreeControl`.
  var worktreeRemovedNotices: [WorktreeRemovedNotice]? = nil
  /// Submission ids this reply's action queued (`SessionHostFeature.submissionIDs`).
  var accepted: [String]? = nil
  /// Why this send was withdrawn. Older hosts omit it.
  var submissionRefusal: String? = nil
}

/// `host/quit`'s reply to a window that passed `returns`: the final thread index and the stopped
/// queues' prompts. Other windows get the bare thread list.
struct SessionQuitReply: Codable {
  var threads: [ThreadInfo]
  var returned: [PromptReturn]?
}

extension JSON {
  /// Encodes once, preserving integer precision and arbitrary JSON fields.
  static func packet<T: Encodable>(_ value: T) throws -> JSON {
    .string(try JSONEncoder().encode(value).base64EncodedString())
  }

  func unpack<T: Decodable>(_ type: T.Type) throws -> T {
    guard let string, let data = Data(base64Encoded: string) else {
      throw RPCError.invalid("Invalid session host packet")
    }
    return try JSONDecoder().decode(type, from: data)
  }
}

/// A mirror of a session in the host; views bind to it as to an in-process one.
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
  /// Until the delivery arrives, an empty mirror queue can hide a submitted turn. Keeps a checkout
  /// switch from slipping through that gap.
  private var pendingSends = 0
  override var hasPendingPrompts: Bool { pendingSends > 0 || !remote.queued.isEmpty || remote.pendingRetry }
  override var hasUniquePromptIDs: Bool { client.supports(.uniquePromptIDs) }
  override func returnsSaved(_ ids: [String], confirmed: @escaping @MainActor () -> Void) {
    client.acknowledgeReturns(ids, confirmed: confirmed)
  }
  /// The host keeps them and sends them again on the next attach.
  override func returnsNotSaved(_ prompts: [ReturnedPrompt]) {}
  override var agentPID: Int32? { remote.pid }
  /// Views call `connect()` on every appearance.
  private var connecting = false
  /// Optimistic edits awaiting a reply. Deliveries built before the host saw them leave `thread`
  /// alone.
  private var pendingEdits = 0
  /// Prompts answered but unconfirmed, so a delivery built before the answer doesn't bring them
  /// back.
  private var answered: Set<String> = []
  /// "Approve all" as the host last reported it, and changes to it still on their way there.
  private var confirmedApprovesAll = false
  private var approvesAllChanges = 0
  /// The thread as the host last reported it. A failed edit goes back to this, not to what was on
  /// screen: with A→B→C where both fail, the host never accepted B.
  private var confirmedThread: ThreadInfo
  /// Per host. The composer's stopCount also includes local Stops and survives host swaps.
  private var hostStopCount = 0
  /// Whether the current host has delivered to this mirror, and so has its session. Until then any
  /// action may build the session there from the cached file, so each carries a fingerprint of the
  /// rows shown, which costs a whole-transcript encode.
  private var hostHasSession = false
  private var delivered = AppliedSubagents()

  init(thread: ThreadInfo, spec: AgentSpec, cached: [ChatItem], client: SessionHostClient) {
    self.client = client
    confirmedThread = thread
    // The host may still hold the queue: it settles rows it outlived.
    super.init(thread: thread, spec: spec, cachedItems: cached, holdsQueue: false)
  }

  /// The link to the host went while this agent was running. `reconnect` settles it.
  private var lostLink = false
  /// The error shown is only that a control didn't get through. A new link settles it.
  private var controlFailed = false
  func linkLost(_ message: String) {
    lostLink = true
    status = .error
    lastError = message
  }

  /// From here on `host` is asked and believed. What only the last client knew is dropped.
  func move(to host: SessionHostClient) {
    guard client !== host else { return }
    client = host
    hostStopCount = 0
    hostHasSession = false
    delivered = AppliedSubagents()  // sequences start again
    switchingAgent = false  // the retired host's reply never comes
    connecting = false
    answered.removeAll()  // it says itself what is still asked
    approvesAll = false  // granted to the retired host; the new one asks again
    confirmedApprovesAll = false
    approvesAllChanges = 0
    stopOverdue = false  // that host's Stop
    stopCount += 1  // a check begun against the retired host can't send to its replacement
  }

  /// Views retain this mirror across a host swap. Restores previously live adapters; preloaded
  /// transcripts and terminal handoffs stay dormant until opened.
  func reconnect(to host: SessionHostClient) {
    // Back on a host that kept running: its attach already brought this mirror up to date.
    let current = host.reattached && client === host && hostHasSession
    move(to: host)
    let lost = lostLink
    lostLink = false
    if current, !lost || isConnected || status != .idle { return }
    // The new host has no failed prompt for Retry to resend.
    if retryItemID != nil { retryItemID = nil }
    if remote.pendingRetry { remote.pendingRetry = false }
    if controlFailed, status == .error {
      status = .idle
      lastError = nil
    }
    controlFailed = false
    guard isConnected || isBusy || !queued.isEmpty || lost else { return }
    // These belong to the retired process, even if the first action on the new host fails.
    isConnected = false
    installingAdapter = false
    remote.pid = nil
    remote.queued = []
    remote.queuedIDs = nil
    remote.steerableIDs = []
    isOffline = false
    stopOverdue = false
    turnStarted = nil
    permission = nil
    if spec.enabled && !handedOff && !thread.archived {
      // So a view appearing meanwhile doesn't send a second one.
      connecting = true
      perform(.connect, prepare: { [weak self] in self?.connecting = false })
    } else {
      perform(.shutdown)
    }
  }

  /// Goes out in order behind the client's queue without holding the main actor. `failed` may say
  /// what the failure means for the control.
  private func perform(_ action: SessionAction, params: [String: JSON] = [:],
    prepare: @escaping @MainActor () -> Void = {},
    applied: @escaping @MainActor (SessionDelivery) -> Void = { _ in },
    failed: @escaping @MainActor (Error) -> String? = { _ in nil }) {
    // An older host might run a thread it can't place on this Mac.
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
    let asked = client
    client.perform(action, thread: thread, shown: shown, params: params, prepare: { [weak self] in
      if sending { self?.pendingSends -= 1 }
      prepare()
    }, applied: applied) { [weak self] error in
      let message = failed(error) ?? error.localizedDescription
      guard let self else { return }
      // Late, from a host this mirror has left: the new one's state isn't this failure's to change.
      guard client === asked else {
        if sending { submissionNotice = message }
        return
      }
      // A failed send's error says where the message is: keep that.
      controlFailed = !sending && !(error is RPCError)
      status = .error
      lastError = message
      onError?(thread, message)
    }
  }

  override func connect() {
    guard !handedOff, !isConnected, !connecting else { return }
    connecting = true
    let asked = client
    perform(.connect, prepare: { [weak self] in if self?.client === asked { self?.connecting = false } })
  }
  override var namesSubmissions: Bool { client.supports(.submissionIDs) }

  override func send(_ text: String, attachments: [Attachment]) { send(text, attachments, named: nil) }
  override func send(_ text: String, attachments: [Attachment], submission: String) {
    // Goes back under its id even when the host doesn't name submissions.
    if returnIfChangingCheckout(text, attachments, id: submission) { return }
    send(text, attachments, named: namesSubmissions ? submission : nil)
  }

  /// Holds the prompt until the host takes it. One it never got or refused goes back to the
  /// composer; so does one whose fate is unknown (written, then the link dropped), with a note that
  /// it may also be in the transcript. Nothing here resends it.
  ///
  /// With `submission`, the host names the bubble after it, so the prompt returns under that id
  /// from here or from the host, and whichever comes second is skipped
  /// (`DraftStore.hasTakenReturn`). A reply that lists the id means it is queued.
  private func send(_ text: String, _ attachments: [Attachment], named submission: String?) {
    if returnIfChangingCheckout(text, attachments, id: submission) { return }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else {
      if let submission { onSubmissionAccepted?(thread, submission) }
      return
    }
    let back = [ReturnedPrompt(id: submission, text: text, attachments: attachments)]
    submissionNotice = nil
    // The host may already have stopped this session with its delivery still in flight. Older hosts
    // ignore this.
    var params: [String: JSON] = attachments.isEmpty ? [:] : ["ifHostStopCount": .int(hostStopCount)]
    params["submission"] = submission.map(JSON.string)
    perform(.send(text, attachments), params: params, applied: { [weak self] batch in
      guard let self else { return }
      if let submission, batch.accepted?.contains(submission) == true {
        onSubmissionAccepted?(thread, submission)
      } else if submission != nil {
        // Answered without queueing it (a Terminal UI thread). A named prompt is back before its
        // notice shows; an unnamed one after.
        onPromptsReturned?(thread, back)
        if let reason = batch.submissionRefusal { submissionNotice = reason }
      } else if let reason = batch.submissionRefusal {
        submissionNotice = reason
        onPromptsReturned?(thread, back)
      }
    }, failed: { [weak self] error in
      guard let self else { return nil }
      let reached = HostControlChannel.reachedHost(error)
      if reached == true {
        // Answered, but unreadably: it was taken, and the bubble will show.
        if let submission { onSubmissionAccepted?(thread, submission) }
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
  /// For an edit the host sends the text back in a delivery, so a prompt that started meanwhile
  /// doesn't also land in the composer.
  override func removeQueued(_ id: String, edit: Bool) {
    guard client.supports(.queueEditing) else { return }
    if edit { editsReturning += 1 }
    // The text arrives with the reply's delivery, right after `prepare`.
    perform(.unqueue(id, edit), prepare: { [weak self] in if edit { self?.editsReturning -= 1 } })
  }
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
    let asked = client
    perform(.respond(promptID, optionID), prepare: { [weak self] in
      self?.answered.remove(promptID)
    }, failed: { [weak self] _ in
      // The host never got the answer: put the question back.
      if let self, client === asked, let hidden, permission == nil { permission = hidden }
      return nil
    })
  }
  override var canApproveAll: Bool { client.supports(.approveAll) && super.canApproveAll }
  override func setApprovesAll(_ on: Bool) {
    guard canApproveAll, approvesAll != on else { return }
    approvesAll = on
    approvesAllChanges += 1
    // As `respond`: the card goes at once, and a delivery already on its way doesn't bring it back.
    let hidden = on ? permission.flatMap { Self.approveAllOption(for: $0) == nil ? nil : $0 } : nil
    if let hidden {
      answered.insert(hidden.id)
      permission = nil
    }
    let asked = client
    perform(.approveAll(on), prepare: { [weak self] in
      guard let self, client === asked else { return }
      approvesAllChanges -= 1
      if let hidden { answered.remove(hidden.id) }
    }, failed: { [weak self] _ in
      guard let self, client === asked else { return nil }
      if approvesAllChanges == 0 { approvesAll = confirmedApprovesAll }
      if let hidden, permission == nil { permission = hidden }
      return nil
    })
  }
  /// Not while a switch is on its way: until the reply `thread.agent` names the old agent, and a
  /// second pick would be judged against it.
  override var canSwitchAgent: Bool {
    client.supports(.agentSwitch) && !switchingAgent && super.canSwitchAgent
  }
  private var switchingAgent = false
  override var isSwitchingAgent: Bool { switchingAgent }
  /// The host's delivery brings the new thread back, and with it the new spec (see `AppModel`).
  @discardableResult
  override func switchAgent(to newSpec: AgentSpec) -> Bool {
    switchAgent(to: newSpec, thenModel: nil)
  }
  /// The model goes only after the host has applied the switch: queued behind it, it would run on
  /// the old agent if the host refused. Also stops a pending file check, which would send its
  /// prompt to the new agent.
  @discardableResult
  override func switchAgent(to newSpec: AgentSpec, thenModel model: String?) -> Bool {
    guard canSwitchAgent, newSpec.id != thread.agent else { return false }
    cancelComposerFileCheck()
    switchingAgent = true
    let asked = client
    perform(
      .switchAgent(newSpec.id), prepare: { [weak self] in if self?.client === asked { self?.switchingAgent = false } },
      applied: { [weak self] _ in
        // `confirmedThread`, not `thread`: a rename queued behind the switch keeps `thread` at the
        // window's copy, which still names the old agent.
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
  /// Optimistic; the host merges it with changes the agent made meanwhile.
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
      // Undo only if no other edit is on its way and nothing newer replaced it.
      guard let self, pendingEdits == 0, thread == edited, thread != confirmedThread else { return nil }
      thread = confirmedThread
      onThreadChange?(thread)
      return nil
    })
  }

  /// False when this mirror is missing rows (it is newer than the host's last full delivery): the
  /// host has to send them all.
  func apply(_ change: SessionChange, sequence: Int) -> Bool {
    var change = change
    let complete = delivered.unpack(&change, onto: rows.count, sequence: sequence)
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
    confirmedApprovesAll = s.approvesAll == true
    if approvesAllChanges == 0, approvesAll != confirmedApprovesAll { approvesAll = confirmedApprovesAll }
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
    if stopOverdue != (s.forceStop == true) { stopOverdue = s.forceStop == true }
    if remote.pendingRetry != (s.pendingRetry == true) { remote.pendingRetry = s.pendingRetry == true }
    if remote.pid != s.pid { remote.pid = s.pid }
    let retryID = client.supports(.retry) ? s.retryItemID : nil
    if retryItemID != retryID { retryItemID = retryID }
    if turnStarted != s.turnStarted { turnStarted = s.turnStarted }
    return complete
  }
}
