import Foundation
import Observation

/// Stable presentation identity. A streaming edit invalidates observers of this row only.
@MainActor
@Observable
public final class TranscriptRow: Identifiable {
  public let id: String
  public let previousKind: ChatItem.Kind?
  public fileprivate(set) var item: ChatItem

  fileprivate init(_ item: ChatItem, previousKind: ChatItem.Kind?) {
    id = item.id
    self.item = item
    self.previousKind = previousKind
  }

  public static func rows(for items: [ChatItem]) -> [TranscriptRow] {
    items.indices.map { TranscriptRow(items[$0], previousKind: $0 > 0 ? items[$0 - 1].kind : nil) }
  }

  /// Reuses `old` rows whose identity (id + previous kind) matches, so only changed rows invalidate
  /// their observers.
  static func reconcile(_ old: [TranscriptRow], with items: [ChatItem]) -> [TranscriptRow] {
    var byID: [String: TranscriptRow] = [:]
    byID.reserveCapacity(old.count)
    for r in old { byID[r.id] = r }
    return items.indices.map { i in
      let prev = i > 0 ? items[i - 1].kind : nil
      if let r = byID.removeValue(forKey: items[i].id), r.previousKind == prev {
        if r.item != items[i] { r.item = items[i] }
        return r
      }
      return TranscriptRow(items[i], previousKind: prev)
    }
  }
}

/// Live state + controls for one thread's agent. The UI binds to this.
///
/// `currentMode` / `currentModel` show what the agent confirmed, so a failed change reverts the
/// picker. `onItemsChange` fires after each turn and, every `saveDelay`, while streaming.
@MainActor
@Observable
public class ThreadSession {
  public internal(set) var thread: ThreadInfo
  /// Changes via `updateSpec` take effect on the next connect.
  public private(set) var spec: AgentSpec

  public private(set) var rows: [TranscriptRow]
  public var items: [ChatItem] {
    get {
      access(keyPath: \.items)
      return reducer.items
    }
    set {
      flushStream()
      withMutation(keyPath: \.items) {
        reducer.items = newValue  // keeps merge / subagent-fold state
        rows = TranscriptRow.reconcile(rows, with: newValue)
        rebuildSubagentRows()
        publishSummary()
      }
      onRowEdits?(nil)
    }
  }
  /// Unlike `items`, changes only when a count or preview does, not on every streaming flush.
  public private(set) var summary = TranscriptSummary()
  public var status: ThreadStatus = .idle { didSet { noteIfSettled() } }
  public var permission: PermissionPrompt?
  /// "Approve all for this session": requests are allowed once each without asking. Kept in memory
  /// only, so a grant this broad never outlives the process that runs the agent.
  public package(set) var approvesAll = false
  public var lastError: String?
  /// Shown beside a prompt restored by the host until the next send.
  public package(set) var submissionNotice: String?
  package static let transcriptSaveRefusal =
    "Message not sent. Walrus couldn’t confirm the transcript was saved. Try sending again."

  public var modes: [SessionChoice] = []
  public var currentMode: String?
  public var models: [SessionChoice] = []
  public var currentModel: String?
  public var settings: [SessionSetting] = []  // e.g. reasoning effort
  public var commands: [SessionChoice] = []  // slash commands advertised by the agent

  public var contextUsed: Int?
  public var contextSize: Int?
  public var contextPercent: Double? {
    guard let u = contextUsed, let s = contextSize, s > 0 else { return nil }
    return min(100, Double(u) / Double(s) * 100)
  }

  /// An agent session exists and the process is alive.
  public internal(set) var isConnected = false
  /// Messages waiting to be sent. A waiting Retry is not one: its bubble is history, not a
  /// follow-up that can be edited or removed.
  public var queued: [String] {
    _ = queueRevision
    return followUps.map(\.text)
  }
  private var followUps: [QueuedMessage] { queue.filter { !$0.isRetry } }
  @ObservationIgnored private var queue: [QueuedMessage] = [] {
    didSet {
      queueRevision += 1
      reducer.waitingIDs = Set(followUps.map(\.id))
      noteIfSettled()
    }
  }
  /// Bumps with `queue` so observers of `queued` update.
  private var queueRevision = 0
  private struct QueuedMessage {
    /// The id of this prompt's bubble.
    var id: String
    var text: String
    var attachments: [Attachment]
    /// A Retry's bubble already has the failed attempt's output under it, so dropping the attempt
    /// never removes the bubble or hands the text back.
    var isRetry = false
    /// Written to the agent, which may have recorded the turn.
    var sent = false

    /// The bubble's id names the return: a bubble leaves the transcript once, so the window can
    /// tell a repeat delivery from a new prompt.
    var returned: ReturnedPrompt { ReturnedPrompt(id: id, text: text, attachments: attachments) }
  }
  /// A queued follow-up, or a held Retry (which `queued` leaves out). A session that has one is not
  /// idle, whatever its status says.
  public var hasPendingPrompts: Bool {
    _ = queueRevision
    return !queue.isEmpty || steering != nil
  }
  /// One id per `queued` entry. Nil when the queue can only be shown: an older session host, or a
  /// subagent, whose parent may be waiting on the very prompt a removal would take away.
  public var queuedIDs: [String]? {
    _ = queueRevision
    return thread.isSubagent ? nil : followUps.map(\.id)
  }
  /// The `queuedIDs` that "Send now" can steer in: none until the turn's own prompt is written, nor
  /// while another steer is on its way.
  public var steerableIDs: [String] {
    _ = queueRevision
    guard steeringSupported, steering == nil, turnActive, promptSent, !thread.isSubagent, !thread.isHidden
    else { return [] }
    return followUps.map(\.id)
  }
  /// Follow-ups behind the running turn, shown in the composer's queued bar instead of the
  /// transcript. Each moves to where the agent reads it (`moveToEnd`), or below the reply when the
  /// turn ends.
  public var hiddenQueuedIDs: Set<String> {
    guard turnStarted != nil, let ids = queuedIDs, !ids.isEmpty else { return [] }
    return Set(ids)
  }
  /// The connected agent takes `_session/steering` (`ACPAgent.supportsSteering`).
  public private(set) var steeringSupported = false
  /// The follow-up being steered in. Out of the queue but not yet known to be the agent's: a Stop
  /// or a lost connection before it is written puts it back (`dropQueue`, `resetConnection`).
  private var steering: QueuedMessage? {
    didSet {
      guard steering == nil else { return }
      (steerWritten, steerReceived) = (false, false)
      noteIfSettled()
    }
  }
  /// `steering` is on the writer, so the agent may have it whatever happens next.
  @ObservationIgnored private var steerWritten = false
  /// Bumped by every Stop applied in this process (`cancelTurn`), including the session host's,
  /// which doesn't touch `stopCount` here, and by a refused turn that gives its queue back (`fail`).
  /// A steer handed back after one is returned, not run.
  @ObservationIgnored private var cancels = 0

  /// Prompts the agent never received, for the composer, after their bubbles have left the
  /// transcript.
  @ObservationIgnored public var onPromptsReturned: ((ThreadInfo, [ReturnedPrompt]) -> Void)?
  /// Off for a window that can't take prompts back (an older GUI): a dropped queue keeps its
  /// bubbles.
  @ObservationIgnored package var returnsUnsentPrompts = true
  /// With nothing to take prompts back, a dropped queue stays in the transcript marked as never
  /// sent (`putBack`).
  @ObservationIgnored package var marksUnsentPrompts = false
  /// The window saved these in a draft; `confirmed` runs once their ids need not be remembered.
  /// In-process that is after the transcript without their bubbles is on disk: until then the ids
  /// let a relaunch drop bubbles the draft already holds (`ReturnedPrompt.withoutReturned`).
  public func returnsSaved(_ ids: [String], confirmed: @escaping @MainActor () -> Void) {
    flushItems()
    confirmed()
  }
  /// The window could not save these. In-process they go back in the transcript, marked unsent; a
  /// session host keeps them and offers them again.
  public func returnsNotSaved(_ prompts: [ReturnedPrompt]) { putBack(prompts) }
  /// Prompt ids are unique (see `PermissionPrompt.id`), so an answer held outside the session is
  /// safe to deliver late. False only for an older session host.
  public var hasUniquePromptIDs: Bool { true }
  /// Nobody reads a subagent's or a hidden helper's composer.
  private var returnsPrompts: Bool { returnsUnsentPrompts && !thread.isSubagent && !thread.isHidden }
  /// The prompt of the turn in flight (written to the agent or not yet).
  @ObservationIgnored private var activeMessage: QueuedMessage?
  /// The prompt of a turn that provably never reached the agent (attachments still being prepared).
  private var unsentActive: QueuedMessage? { turnActive && !promptSent ? activeMessage : nil }
  /// The prompt a device's link hasn't confirmed, and what to note when it does. Always nil for a
  /// local agent, whose pipe is delivery enough.
  @ObservationIgnored private var awaitingReceipt: (id: String, delivered: () -> Void)?
  @ObservationIgnored private var steerReceived = false
  /// The device's agent was told to end while unreachable. `thread.remoteTurn` stays, in case the
  /// turn is found running after all, but nobody has to wait for it.
  @ObservationIgnored package private(set) var endRequested = false
  /// Kept for `retry()`; its bubble stays in the transcript.
  @ObservationIgnored private var failedPrompt: QueuedMessage? {
    didSet { if failedPrompt == nil, retryItemID != nil { retryItemID = nil } }
  }
  /// The error row `retry()` answers, offered while it is the last row. Always nil from an older
  /// session host.
  public internal(set) var retryItemID: String?
  public var turnStarted: Date?
  /// From `initialize`, e.g. "@agentclientprotocol/claude-agent-acp 0.113.0".
  public internal(set) var agentVersion: String?
  /// Shown in the empty state rather than the transcript, so a fresh thread still opens on the
  /// agent's welcome screen.
  public internal(set) var installingAdapter = false
  /// Tests avoid installing into the user's folder.
  @ObservationIgnored package var adapterInstallDir = Paths.adaptersDir
  /// Re-applying the saved mode failed: queued messages are held, so they can't run in a less
  /// restrictive mode, until the user picks one the agent accepts.
  public internal(set) var modeRestoreFailed = false
  /// The connection to the thread's device is being made again. The agent works on.
  public internal(set) var isOffline = false
  /// Snapshots only.
  public func previewOffline(_ offline: Bool) { isOffline = offline }
  /// A subagent's requested model or option wasn't available, so its queued task was dropped and
  /// reported (see `reapplyPreferences`).
  @ObservationIgnored private var preferencesFailed = false

  /// The conversation continues in the agent's own TUI. The agent isn't started here until
  /// `resumeHere()`; the next connect then reloads the session.
  public var handedOff: Bool {
    get { thread.terminalHandoff == true }
    set {
      guard newValue != handedOff else { return }
      if newValue { shutdown() }
      updateThread { $0.terminalHandoff = newValue ? true : nil }
    }
  }

  @ObservationIgnored public var onThreadChange: ((ThreadInfo) -> Void)?
  /// Exact row edits for the GUI mirror. Nil requires a full snapshot.
  @ObservationIgnored var onRowEdits: ((RowEdits?) -> Void)?
  @ObservationIgnored public var onItemsChange: (([ChatItem]) -> Void)?
  @ObservationIgnored public var onTurnEnd: ((ThreadInfo, String?) -> Void)?  // stopReason
  /// Fires when a (new) permission prompt becomes the visible one.
  @ObservationIgnored public var onNeedsInput: ((ThreadInfo) -> Void)?
  /// Observers see the error before the next queued turn starts.
  @ObservationIgnored public var onError: ((ThreadInfo, String) -> Void)?
  /// Every raw `session/update` payload (debugging, acp-smoke).
  @ObservationIgnored public var onUpdate: ((JSON) -> Void)?
  /// Raw JSON-RPC lines (`true` = from agent). Set before connecting.
  @ObservationIgnored public var onTrace: ((Bool, String) -> Void)?
  /// On connect and later changes, so the subagent tools can tell callers what each agent offers.
  @ObservationIgnored public var onOptionsChange: ((ThreadSession) -> Void)?
  /// What a new chat with this agent starts with, before any saved pick was applied. Empty for a
  /// restored session, which reports the thread's own values.
  @ObservationIgnored public internal(set) var newSessionSettings: [String: String] = [:]
  /// Likewise; nil for a restored session.
  @ObservationIgnored public internal(set) var newSessionModel: String?
  @ObservationIgnored public var onCancel: (() -> Void)?
  /// Nothing is running, connecting or queued any more, however that came about: a Stop or shutdown
  /// while connecting ends no turn and reports no error. May repeat.
  @ObservationIgnored public var onSettled: (() -> Void)?
  @ObservationIgnored private var settling = false
  @ObservationIgnored package var projectSkills: (store: SkillStore, project: Project)?
  package internal(set) var mcpLaunch: MCPLaunch?
  var mcpCapabilities: JSON? { agent?.capabilities?["mcpCapabilities"] }

  /// Evaluated on each connect.
  @ObservationIgnored public var mcpServersProvider: (() -> [JSON])?
  /// Auto-approve permission requests in permissive modes for autonomous subagents.
  @ObservationIgnored public var autoApprovePermissions = false
  /// Auto-approve permission prompts for Walrus's own MCP bridge tools (`mcp_walrus_*`, etc.).
  @ObservationIgnored public var autoApproveWalrusTools = true
  /// When no mode is saved (every session but the ramble planner).
  @ObservationIgnored public var preferAutoMode = false
  /// When no mode is saved (ramble planners).
  @ObservationIgnored public var preferReadOnlyMode = false
  /// A direct, disposable helper. The session host owns adapter installation.
  @ObservationIgnored package var isHandoffSummarizer = false
  /// Directories outside the cwd readable through client `fs/*` (a planner reads the project from
  /// Walrus's own folder). Read-only sessions also lose client writes.
  @ObservationIgnored public var extraReadRoots: [String] = []

  /// Where the agent runs. Unknown for a remote thread until `configurePermissions`.
  @ObservationIgnored public private(set) lazy var route = SessionRoute.resolve(thread, project: nil, config: WalrusConfig())

  @ObservationIgnored private var agent: ACPAgent?
  @ObservationIgnored private var sessionID: String?
  @ObservationIgnored private var connectTask: Task<Void, Never>?
  /// Bumped whenever the connection is torn down or replaced; async work from an older generation
  /// is ignored.
  @ObservationIgnored private var generation = 0
  /// Observed: `steerableIDs` reads it.
  private var turnActive = false {
    didSet {
      guard !turnActive else { return }
      stopAsked = false
      disarmForceStop()
    }
  }
  /// The turn was asked to stop.
  @ObservationIgnored private var stopAsked = false
  /// A Stop has gone unanswered for `forceStopDelay`.
  var stopOverdue = false
  @ObservationIgnored private var stopTimer: Task<Void, Never>? { didSet { oldValue?.cancel() } }
  /// Tests shorten it.
  @ObservationIgnored package var forceStopDelay: Duration = .seconds(5)
  /// The next Stop ends the agent's process instead of asking again.
  public var canForceStop: Bool { stopOverdue }
  /// Not while its device is out of reach: the Stop only gets there once it is back, and the agent
  /// has its time to answer from then on.
  private func armForceStop() {
    guard stopAsked, stopTimer == nil, !isOffline else { return }
    stopTimer = Task { [weak self, forceStopDelay] in
      try? await Task.sleep(for: forceStopDelay)
      if !Task.isCancelled { self?.stopOverdue = true }
    }
  }
  private func disarmForceStop() {
    stopTimer = nil
    if stopOverdue { stopOverdue = false }
  }
  /// The turn's session/prompt has been written. Observed: `steerableIDs` reads it.
  private var promptSent = false
  package var promptWritten: Bool { turnActive && promptSent }
  /// cancel() arrived before the prompt went out: drop it instead.
  @ObservationIgnored private var turnDropped = false
  /// session/set_mode requests in flight; prompts wait for them.
  @ObservationIgnored private var modeChanges = 0
  @ObservationIgnored private var pendingOptions = 0
  @ObservationIgnored private var reducer = TranscriptReducer()
  @ObservationIgnored private var pendingUpdates: [(TranscriptReducer.ContentUpdate, JSON, Date)] = []
  @ObservationIgnored private var streamTask: Task<Void, Never>?
  /// Non-nil while `session/load` replays history.
  @ObservationIgnored private var replay: TranscriptReducer?
  @ObservationIgnored private var options = SessionOptions()
  @ObservationIgnored private var permissions: [(id: RPCID, prompt: PermissionPrompt)] = []
  @ObservationIgnored private var saveTask: Task<Void, Never>?
  /// Items from before connecting (the cache); newer ones are kept after a load replay.
  @ObservationIgnored private var preConnectIDs: Set<String> = []

  /// `holdsQueue`: this session runs the prompt queue, so a cached `awaitingSend` row was left by a
  /// process that died (see `settleOrphanedQueue`). False for a mirror, whose host may still hold
  /// it.
  public init(thread: ThreadInfo, spec: AgentSpec, cachedItems: [ChatItem] = [], holdsQueue: Bool = true) {
    self.thread = thread
    self.spec = spec
    var cached = cachedItems
    // No agent is running yet: subagents cached as running can't still be.
    TranscriptReducer.stopSubagents(in: &cached, includeAsync: true)
    if holdsQueue, let settled = Self.settleOrphanedQueue(cached) { cached = settled }
    self.reducer = TranscriptReducer(items: cached)
    self.rows = TranscriptRow.rows(for: cached)
    self.currentModel = thread.model
    self.currentMode = thread.mode
    rebuildSubagentRows()
    publishSummary()
  }

  /// Bundled host and direct sessions must enforce the same planner and subagent policy. Also sets
  /// `route`: until this is called a remote thread has nowhere to run.
  public func configurePermissions(config: WalrusConfig, project: Project?) {
    let route = SessionRoute.resolve(thread, project: project, config: config)
    let moved = !route.sameEndpoint(as: self.route)
    self.route = route
    // Never keep talking to a machine the user has pointed the device away from.
    if moved {
      if approvesAll { approvesAll = false }  // granted for the other machine
      cancelComposerFileCheck()  // nor send it what was meant for the other one
      if agent != nil || connectTask != nil {
        if turnActive { appendInfo("Stopped: this chat’s device was changed or turned off.") }
        if case .unavailable = route { shutdown(deferred: false) } else { shutdown() }
      }
    }
    preferAutoMode = !thread.isHidden
    autoApprovePermissions = thread.isSubagent && config.subagentAutoApprove && !hasRestrictiveMode
    preferReadOnlyMode = thread.isHidden
    autoApproveWalrusTools = !preferReadOnlyMode
    extraReadRoots = preferReadOnlyMode ? project.map { [$0.path] } ?? [] : []
  }

  // MARK: - Subagents

  /// The strip observes only these cards, so a token in an ordinary row doesn't invalidate it or
  /// make it search the transcript.
  private var subagentRows: [(index: Int, row: TranscriptRow)] = []
  private var lastUserIndex = -1
  @ObservationIgnored private var lastToolIndex = -1
  /// `publishSummary` assigns this only when it differs, so unchanged previews don't invalidate
  /// readers.
  @ObservationIgnored private var summaryDraft = TranscriptSummary()

  private func rebuildSubagentRows() {
    subagentRows = rows.enumerated().compactMap { i, row in
      row.item.tool?.subagent == nil ? nil : (i, row)
    }
    lastUserIndex = reducer.items.lastIndex { $0.kind == .user } ?? -1
    lastToolIndex = reducer.items.lastIndex { $0.kind == .tool } ?? -1
    summaryDraft.recount(reducer.items)
  }

  /// `previousKind`: the row's kind before an in-place edit (nil when appended).
  private func indexSubagentRow(
    _ row: TranscriptRow, at i: Int, wasSubagent: Bool = false, previousKind: ChatItem.Kind? = nil
  ) {
    if row.item.kind == .user, i > lastUserIndex { lastUserIndex = i }
    if let previousKind { summaryDraft.count(previousKind, by: -1) }
    summaryDraft.count(row.item.kind, by: 1)
    if row.item.kind == .tool {
      if i > lastToolIndex { lastToolIndex = i }
    } else if i == lastToolIndex {
      lastToolIndex = rows[..<i].lastIndex { $0.item.kind == .tool } ?? -1
    }
    let isSubagent = row.item.tool?.subagent != nil
    guard isSubagent != wasSubagent else { return }
    if isSubagent {
      // A later tool update can reveal that an earlier row launched a subagent.
      let insertion = subagentRows.firstIndex { $0.index > i } ?? subagentRows.count
      subagentRows.insert((i, row), at: insertion)
    } else {
      subagentRows.removeAll { $0.index == i }
    }
  }

  private func updateRow(_ item: ChatItem, at i: Int) {
    let row = rows[i]
    let wasSubagent = row.item.tool?.subagent != nil
    let previousKind = row.item.kind
    row.item = item
    indexSubagentRow(row, at: i, wasSubagent: wasSubagent, previousKind: previousKind)
  }

  /// Nested ones included, in launch order.
  public var subagents: [SubagentEntry] {
    TranscriptReducer.subagents(in: subagentRows.map { $0.row.item })
  }
  /// Running subagents plus those launched since the last user message.
  public var recentSubagents: [SubagentEntry] {
    let start = subagentRows.firstIndex { $0.index > lastUserIndex } ?? subagentRows.count
    return TranscriptReducer.recentSubagents(in: subagentRows.map { $0.row.item }, startingAt: start)
  }
  public func subagentTool(_ toolID: String) -> ToolInfo? {
    TranscriptReducer.findTool(toolID, in: items)
  }

  private func stopSubagents(includeAsync: Bool) {
    guard !subagentRows.isEmpty else { return }
    var copy = items
    if TranscriptReducer.stopSubagents(in: &copy, includeAsync: includeAsync) { items = copy }
  }

  public var isBusy: Bool { status == .working || status == .starting || status == .needsInput }

  /// Checked once the current step is over: `pump` empties the queue just before it starts the turn.
  private func noteIfSettled() {
    guard onSettled != nil, !settling, !isBusy, !hasPendingPrompts else { return }
    settling = true
    Task {
      settling = false
      if !isBusy, !hasPendingPrompts { onSettled?() }
    }
  }

  /// Ending the agent now would lose work: a turn, a waiting prompt, or a background subagent that
  /// outlived its turn. Only the host can also check pending ACP requests and the adapter's ability
  /// to load history.
  package var hasWorkForUpdate: Bool {
    isBusy || hasPendingPrompts || subagents.contains { $0.info.isRunning }
  }

  var canRestartForUpdate: Bool {
    modeChanges == 0 && pendingOptions == 0 && !turnActive && queue.isEmpty
      && (!isConnected || agent?.supportsLoad == true) && !hasWorkForUpdate
  }

  /// The picker can change optimistically while the agent still enforces its last confirmed mode.
  public var hasRestrictiveMode: Bool {
    Self.isRestrictiveMode(currentMode) || Self.isRestrictiveMode(thread.mode)
      || (isConnected && Self.isRestrictiveMode(options.currentMode))
  }
  public var agentPID: Int32? { agent?.pid }

  // MARK: - Public controls

  /// Starts the agent lazily; messages sent while connecting or mid-turn are queued in order.
  public func send(_ text: String, attachments: [Attachment] = []) { submit(text, attachments: attachments, id: nil) }

  /// Whether to use `send(_:attachments:submission:)`, which keeps the prompt in the window's
  /// outbox (`DraftStore`) until the session host has queued it. Only for a mirror of a host that
  /// names submissions.
  public var namesSubmissions: Bool { false }

  /// The window keeps the text in its outbox under `submission` until `onSubmissionAccepted`.
  /// In-process it is queued at once.
  public func send(_ text: String, attachments: [Attachment], submission: String) {
    send(text, attachments: attachments)
  }

  /// Invalidates a composer's pending file check. A mirror also counts Stops initiated on the host.
  public internal(set) var stopCount = 0 {
    didSet { cancelComposerFileCheck() }
  }
  /// A submit can outlive the editor that started it: all editors of this session share one check,
  /// and tearing down the session invalidates its result.
  @ObservationIgnored package var composerFileCheck: Task<Void, Never>?
  /// A window can be changing the files under an idle session. Checked again at dispatch, since a
  /// prompt can outlive the view that sent it.
  @ObservationIgnored package var checkoutChanging: (String) -> Bool = { _ in false }

  func returnIfChangingCheckout(_ text: String, _ attachments: [Attachment], id: String? = nil) -> Bool {
    guard checkoutChanging(thread.cwd) else { return false }
    onPromptsReturned?(thread, [ReturnedPrompt(id: id, text: text, attachments: attachments)])
    return true
  }

  package func resumeAfterCheckoutChange() { pump() }
  package func cancelComposerFileCheck() {
    composerFileCheck?.cancel()
    composerFileCheck = nil
  }
  /// Kept here so a failed check is still visible on return.
  package var missingComposerFiles = 0

  /// In Terminal UI mode `send` only explains.
  public var acceptsSends: Bool { spec.enabled && !thread.archived && !handedOff }

  /// An edited queued prompt's text hasn't come back yet; only a mirror waits for it.
  public var returningEdit: Bool { false }

  @ObservationIgnored public var onSubmissionAccepted: ((ThreadInfo, String) -> Void)?

  /// `send`, with the bubble named `id` when given, so a later return carries it. Returns whether
  /// the prompt is queued: false for an empty one, a Terminal UI thread or a check overtaken by a
  /// Stop. An id already in the transcript is a repeat.
  @discardableResult
  package func submit(_ text: String, attachments: [Attachment], id: String?, ifStopCount expected: Int? = nil) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty || !attachments.isEmpty else { return false }
    if handedOff {
      appendInfo("This conversation is open in the terminal — close it there first or click Continue here.")
      flushItems()
      return false
    }
    let id = id.flatMap { $0.isEmpty || $0.utf8.count > 128 ? nil : $0 }
    if let id, items.contains(where: { $0.id == id }) { return true }
    // A repeat still acknowledges the original submission. Only a new prompt must pass the window's
    // check before anything is connected or queued.
    if let expected, expected != stopCount { return false }
    if returnIfChangingCheckout(text, attachments, id: id) { return false }
    let needsConnect = agent == nil && connectTask == nil
    if needsConnect { connect() }  // before appending, so a load replay keeps this message
    // Retry would run the failed prompt after this one, out of order.
    failedPrompt = nil
    var bubble = ChatItem(id: id ?? UUID().uuidString, kind: .user, text: trimmed,
      attachments: attachments.isEmpty ? nil : attachments)
    bubble.awaitingSend = true
    // Before its bubble, so the reducer knows the row waits and merges a streaming reply past it.
    queue.append(QueuedMessage(id: bubble.id, text: trimmed, attachments: attachments))
    appendItem(bubble)
    updateThread {
      if $0.title == "New thread" {
        let t = trimmed.isEmpty ? (attachments.first?.name ?? trimmed) : trimmed
        $0.title = Self.title(from: t)
      }
    }
    flushItems()
    if !needsConnect { pump() }
    return true
  }

  /// Take back a prompt the agent hasn't been sent, bubble and all, without handing it to the
  /// composer: the caller tells the window it wasn't queued.
  @discardableResult
  package func withdraw(_ id: String) -> Bool {
    func dropped(_ msg: QueuedMessage) -> Bool {
      removeBubbles([msg])
      flushItems()
      return true
    }
    // A failed dispatch save may already have returned this submission; if its journal failed too,
    // `putBack` left only an unsent row in memory. Hand ownership to the window's outbox in that
    // case too.
    flushStream()
    if let i = items.firstIndex(where: { $0.id == id && $0.unsent == true && $0.dispatched != true }) {
      var kept = items
      kept.remove(at: i)
      if i > 0, kept[i - 1].kind == .info, kept[i - 1].text == Self.notSentHeader,
        i == kept.count || kept[i].unsent != true {
        kept.remove(at: i - 1)
      }
      items = kept
      flushItems()
      return true
    }
    if let i = queue.firstIndex(where: { $0.id == id && !$0.sent }) {
      return dropped(queue.remove(at: i))
    }
    // Its task finds `steering` gone and stops.
    if let s = steering, s.id == id, !steerWritten {
      steering = nil
      defer { pump() }
      return dropped(s)
    }
    if let failed = failedPrompt, failed.id == id, !failed.sent {
      failedPrompt = nil
      return dropped(failed)
    }
    guard turnActive, !promptSent, let active = activeMessage, active.id == id, !active.sent else { return false }
    turnDropped = true  // its turn ends, unsent, at its next step
    activeMessage = nil
    return dropped(active)
  }

  /// Concurrent host actions for one outbox entry share the same delivery evidence, released once
  /// the host knows whether the window can drop its copy.
  package final class NamedSubmission {
    fileprivate let id: String
    fileprivate var written = false
    package fileprivate(set) var accepted: Bool?

    fileprivate init(_ id: String, accepted: Bool? = nil) {
      self.id = id
      self.accepted = accepted
    }
  }

  @ObservationIgnored private var pendingSubmissions: [String: NamedSubmission] = [:]

  package func submitNamed(_ text: String, attachments: [Attachment], id: String,
    ifStopCount expected: Int? = nil) -> NamedSubmission? {
    guard !id.isEmpty, id.utf8.count <= 128 else { return nil }
    if let pending = pendingSubmissions[id] { return pending }
    // A bubble outside an outstanding action already belongs to the session (or its cache). Never
    // withdraw it for a duplicate.
    if items.contains(where: { $0.kind == .user && $0.id == id }) { return NamedSubmission(id, accepted: true) }
    guard submit(text, attachments: attachments, id: id, ifStopCount: expected) else { return nil }
    let submission = NamedSubmission(id)
    pendingSubmissions[id] = submission
    return submission
  }

  /// A failed or stalled save cannot take back a message the writer accepted. Every waiter for this
  /// submission gets the same answer, even after a later retry.
  package func acceptsSubmission(_ submission: NamedSubmission, transcriptSaved: Bool, returned: Bool = false) -> Bool {
    if let accepted = submission.accepted { return accepted }
    let id = submission.id
    let present = items.contains { $0.kind == .user && $0.id == id }
    let accepted = submission.written || returned || (transcriptSaved && present)
    if !accepted, !withdraw(id), present {
      // A subagent or an older window keeps a dropped prompt's bubble. The outbox takes it back,
      // since the writer never took it, even if its turn already ended.
      items = items.filter { !($0.kind == .user && $0.id == id) }
      flushItems()
    }
    submission.accepted = accepted
    pendingSubmissions.removeValue(forKey: id)
    return accepted
  }

  /// `edit` hands the text and attachments back to the composer. No-op once the prompt has started.
  public func removeQueued(_ id: String, edit: Bool) {
    guard !thread.isSubagent, let i = queue.firstIndex(where: { $0.id == id && !$0.isRetry }) else { return }
    let msg = queue.remove(at: i)
    removeBubbles([msg])
    if edit { onPromptsReturned?(thread, [msg.returned]) }
    flushItems()
  }

  /// Steer a waiting follow-up into the running turn (`_session/steering`), whose `session/prompt`
  /// reply then covers it too.
  ///
  /// The agent has it only once it answers `injected`. If the turn ended (`promptRequired`) or the
  /// agent refused, it goes first in the queue as an ordinary turn; a Stop before the answer
  /// returns it to the composer.
  public func steerQueued(_ id: String) {
    guard !checkoutChanging(thread.cwd), steerableIDs.contains(id), let a = agent, let sid = sessionID,
      let i = queue.firstIndex(where: { $0.id == id && !$0.isRetry })
    else { return }
    let msg = queue.remove(at: i)
    steering = msg
    // Placed where the agent will read it in the same step, never shown back where it was queued.
    moveToEnd(msg.id)
    let gen = generation
    let stops = cancels
    Task {
      /// No Stop, withdrawal, reconnect or crash took this steer over.
      @MainActor func current() -> Bool { self.isLive(gen, a) && self.steering?.id == msg.id }
      guard let encoder = a.promptEncoder else { return self.unsteer(msg, stops) }
      // A file that is gone (or a mount that doesn't answer) is never sent as a dead link. Checked
      // again just before the write.
      var missing = await self.missingFiles(msg)
      guard current() else { return }
      if !missing.isEmpty { return self.unsteer(msg, stops, note: "an attachment can't be found") }
      let (request, digests, linked) = await self.prepare(msg, for: a) { encoder.encodeSteer(sid, blocks: $0, item: msg.id) }
      guard current() else { return }
      if case .remote(let device, _) = a.route, !linked.isEmpty {
        // It can't go later either: back to the composer alone, and the queue stays.
        self.appendInfo("Not sent: " + Self.unsendable(linked, to: device.displayName))
        return self.unsteer(msg, -1)
      }
      // Below anything streamed meanwhile, then on disk as being handed over before it is.
      self.moveToEnd(msg.id)
      if self.markDispatched(msg.id, true, digests: digests), let saved = self.itemsSaved {
        let written = await saved()
        guard current() else { return }
        guard written else { return self.unsteer(msg, stops, note: "the transcript couldn't be saved") }
      }
      missing = await self.missingFiles(msg)
      guard current() else { return }
      if !missing.isEmpty { return self.unsteer(msg, stops, note: "an attachment can't be found") }
      let sent = a.send(request)
      guard sent.accepted else { return self.unsteer(msg, stops) }
      self.steerWritten = true
      self.pendingSubmissions[msg.id]?.written = true
      do {
        let outcome = try await sent.steerOutcome()
        guard current() else { return }
        switch outcome {
        case .injected:
          self.steering = nil
          self.markWritten(msg.id)
          self.reducer.breakMerge()
          self.pump()
        case .promptRequired:
          self.unsteer(msg, stops)
        case .other(let o):
          // `failed`, or an adapter that ignored `promptRequired` and ran it as its own turn: not
          // known to be in this one, so it goes again as an ordinary turn.
          self.unsteer(msg, stops, note: o == "failed" || o.isEmpty ? "the agent couldn't take it" : "the agent answered “\(o)”")
        }
      } catch let error as RPCError {
        guard current() else { return }
        self.unsteer(msg, stops, note: error.message)
      } catch {
        // The connection failed after the write: shown as sent.
        guard current() else { return }
        self.steering = nil
        self.markWritten(msg.id)
      }
    }
  }

  /// `msg`'s unreadable files, checked off the main actor and bounded, so a stalled mount can't
  /// freeze the sessions. A check that doesn't answer counts them all.
  private func missingFiles(_ msg: QueuedMessage) async -> [Attachment] {
    guard !msg.attachments.isEmpty else { return [] }  // without leaving the main actor
    guard let found = await DraftStore.probeAvailable(msg.attachments) else { return msg.attachments }
    return zip(msg.attachments, found).filter { !$0.1 }.map(\.0)
  }

  /// The request `encode` makes of `msg`'s blocks, its attachments' fingerprints, and the names of
  /// any only linked, which a device can't open. Reads off the main thread, so the caller must
  /// check for a Stop.
  private func prepare(
    _ msg: QueuedMessage, for a: ACPAgent, encode: @escaping @Sendable ([JSON]) -> RPCConnection.PreparedRequest
  ) async -> (RPCConnection.PreparedRequest, digests: [Data]?, linked: [String]) {
    if msg.attachments.isEmpty { return (encode([["type": "text", "text": .string(msg.text)]]), nil, []) }
    let caps = a.promptCapabilities
    let name = a.agentInfo?["name"]?.string
    let elsewhere = a.route != .local
    return await Task.detached(priority: .userInitiated) {
      let blocks = PromptBuilder.blocks(text: msg.text, attachments: msg.attachments, caps: caps, elsewhere: elsewhere)
      return (encode(blocks), PromptReplay.digests(blocks, agentName: name), PromptBuilder.linkedNames(blocks))
    }.value
  }

  /// A steer the agent didn't take. After a Stop (`stops` is out of date) it goes back to the
  /// composer alone: anything queued by then was sent after that Stop. Otherwise it is first in the
  /// queue again.
  private func unsteer(_ msg: QueuedMessage, _ stops: Int, note: String? = nil) {
    guard steering?.id == msg.id else { return }
    steering = nil
    markDispatched(msg.id, false)
    if stops != cancels {
      let after = queue
      queue = []
      dropQueue(first: msg)
      queue = after
      flushItems()
      pump()
      return
    }
    queue.insert(msg, at: 0)
    if let note {
      let when = turnActive ? "it will be sent when this turn ends" : "it will be sent next"
      appendInfo("Couldn't send “\(Self.title(from: msg.text))” into the running turn (\(note)), so \(when).")
      flushItems()
    }
    pump()
  }

  /// Puts the bubble `id` where the agent is about to read it: below the reply it waited behind,
  /// above the follow-ups still queued.
  private func moveToEnd(_ id: String) {
    moveToTail([id])
    reducer.breakMerge()
    reducer.endPlan()
  }

  /// Moves the bubbles `ids` (in that order) below every row that isn't a queued bubble, in one
  /// transcript replacement.
  private func moveToTail(_ ids: [String]) {
    flushStream()
    let moving = Set(ids)
    let waiting = reducer.waitingIDs.union(moving)
    let all = reducer.items
    // Unqueued rows keep their order; then the moved ones, then the rest of the queue.
    let kept = all.filter { !($0.kind == .user && moving.contains($0.id)) }
    let byID = Dictionary(all.filter { $0.kind == .user && moving.contains($0.id) }.map { ($0.id, $0) },
      uniquingKeysWith: { a, _ in a })
    let split = (kept.lastIndex { !($0.kind == .user && waiting.contains($0.id)) } ?? -1) + 1
    let reordered = Array(kept[..<split]) + ids.compactMap { byID[$0] } + kept[split...]
    if reordered.map(\.id) != all.map(\.id) { items = reordered }
  }

  /// Prompts whose window went away for good go back in the transcript, marked unsent. At most once
  /// by row id: a transcript saved before the return still has the original bubble.
  package func putBack(_ prompts: [ReturnedPrompt]) {
    let present = Set(items.map(\.id))
    let prompts = prompts.filter { p in p.id.map { !present.contains($0) } ?? true }
    guard !prompts.isEmpty else { return }
    appendInfo(Self.notSentHeader)
    for p in prompts {
      var row = ChatItem(id: p.id ?? UUID().uuidString, kind: .user, text: p.text,
        attachments: p.attachments.isEmpty ? nil : p.attachments)
      row.unsent = true
      appendItem(row)
    }
    flushItems()
  }

  package nonisolated static let notSentHeader = "Not sent to the agent:"

  /// Rows still `awaitingSend` after the process holding their queue died stay in place, marked
  /// `unsent` under the "Not sent to the agent:" line. Nil when there are none. The line's id
  /// follows the row's, so every read of the file gives the same result.
  package nonisolated static func settleOrphanedQueue(_ items: [ChatItem]) -> [ChatItem]? {
    guard items.contains(where: { $0.awaitingSend == true }) else { return nil }
    var out: [ChatItem] = []
    out.reserveCapacity(items.count + 1)
    for item in items {
      guard item.awaitingSend == true else {
        out.append(item)
        continue
      }
      var row = item
      row.awaitingSend = nil
      if row.kind == .user {
        row.unsent = true
        let headed = out.last.map {
          ($0.kind == .info && $0.text == notSentHeader) || ($0.kind == .user && $0.unsent == true)
        } ?? false
        if !headed { out.append(ChatItem(id: "unsent-" + row.id, kind: .info, text: notSentHeader, date: row.date)) }
      }
      out.append(row)
    }
    return out
  }

  /// The prompt `id` is on its way to the agent. Saved at once, so a crash doesn't show it as never
  /// sent.
  private func markWritten(_ id: String) {
    editWaitingRow(id) {
      $0.awaitingSend = nil
      $0.dispatched = nil
    }
  }

  /// `id` is about to be handed to the agent (`dispatching`), or was refused before anything was
  /// written. False when it isn't waiting (a Retry of a prompt the agent already had).
  @discardableResult
  private func markDispatched(_ id: String, _ dispatching: Bool, digests: [Data]? = nil) -> Bool {
    editWaitingRow(id) {
      $0.dispatched = dispatching ? true : nil
      $0.promptDigests = digests
    }
  }

  @discardableResult
  private func editWaitingRow(_ id: String, _ change: (inout ChatItem) -> Void) -> Bool {
    flushStream()
    guard let i = reducer.items.lastIndex(where: { $0.id == id && $0.awaitingSend == true }) else { return false }
    if editRow(at: i, change) { flushItems() }
    return true
  }

  /// Returns whether the row changed.
  @discardableResult
  private func editRow(at i: Int, _ change: (inout ChatItem) -> Void) -> Bool {
    var item = reducer.items[i]
    change(&item)
    guard item != reducer.items[i] else { return false }
    replaceRow(item, at: i)
    return true
  }

  /// A mirror gets that row, not a snapshot.
  private func replaceRow(_ item: ChatItem, at i: Int) {
    withMutation(keyPath: \.items) {
      reducer.replacePresentationItem(item, at: i)
      updateRow(item, at: i)
    }
    onRowEdits?(RowEdits(rows: [i]))
  }

  /// Returns once what `onItemsChange` was last handed is on disk. A prompt is marked `dispatched`
  /// and saved through this before it is written to the agent, so a crash can't leave a delivered
  /// prompt looking unsent.
  @ObservationIgnored package var itemsSaved: (@MainActor () async -> Bool)?
  /// Seconds the last save took.
  @ObservationIgnored package var saveCost: (() -> TimeInterval)?

  /// Captures the marked save's version on the session actor. If a follow-up supersedes that write,
  /// its replacement must reach disk first.
  package func persistTranscript(in store: Store, didChange: (() -> Void)? = nil) {
    let id = thread.id
    onItemsChange = { items in
      store.saveTranscript(id, items)
      didChange?()
    }
    saveCost = { store.transcriptSaveCost(id) }
    itemsSaved = {
      let version = store.transcriptVersion(id)
      return await Task.detached(priority: .userInitiated) {
        store.waitForTranscript(id, version: version)
      }.value
    }
  }

  /// The connection went before the device confirmed `id`. Shown as not sent, and marked so the
  /// next `session/load` decides (`replayAlignment`). Back in the composer it could be there twice.
  private func settleUncertain(_ id: String) {
    flushStream()
    guard let i = items.lastIndex(where: { $0.id == id && $0.awaitingSend == true }) else { return }
    var row = items[i]
    row.dispatched = true
    items = Array(items[..<i]) + (Self.settleOrphanedQueue([row]) ?? [row]) + items[(i + 1)...]
  }

  /// Snapshots only.
  package func stageForSnapshot(queued texts: [String], failed: (prompt: String, error: String)? = nil) {
    if let failed {
      let bubble = ChatItem(kind: .user, text: failed.prompt)
      appendItem(bubble)
      status = .error
      showError(failed.error, retrying: QueuedMessage(id: bubble.id, text: failed.prompt, attachments: []))
    }
    for text in texts {
      let bubble = ChatItem(kind: .user, text: text)
      appendItem(bubble)
      queue.append(QueuedMessage(id: bubble.id, text: text, attachments: []))
    }
  }

  /// No-op if `errorID` is no longer the error Retry answers.
  public func retry(errorID: String) {
    guard retryItemID == errorID else { return }
    retry()
  }

  /// Send the interrupted prompt again without a second bubble. The agent runs it from the start:
  /// anything the failed turn already did may happen twice.
  public func retry() {
    // Not with the agent switched off, and never in a subagent: its parent owns what it is asked.
    guard var msg = failedPrompt, spec.enabled, !thread.isSubagent, !handedOff, !modeRestoreFailed,
      !checkoutChanging(thread.cwd)
    else { return }
    failedPrompt = nil
    let needsConnect = agent == nil && connectTask == nil
    if needsConnect { connect() }
    msg.isRetry = true
    queue.insert(msg, at: 0)
    if !needsConnect { pump() }
  }

  /// In a thread the user drives, the prompts go back to the composer and their bubbles leave the
  /// transcript. `first` is the prompt of a turn that was never written to the agent.
  private func dropQueue(first: QueuedMessage? = nil) {
    // A steer not yet written goes back too, ahead of the follow-ups queued after it.
    var steered: [QueuedMessage] = []
    if let s = steering, !steerWritten {
      steering = nil
      markDispatched(s.id, false)
      steered = [s]
    }
    // A Retry is only dropped: its bubble stays where the failed attempt left it.
    let unsent = ((first.map { [$0] } ?? []) + steered + queue).filter { !$0.isRetry }
    queue.removeAll()
    guard !unsent.isEmpty else { return }
    if returnsPrompts {
      removeBubbles(unsent)
      onPromptsReturned?(thread, unsent.map(\.returned))
    } else if marksUnsentPrompts, !thread.isSubagent, !thread.isHidden {
      removeBubbles(unsent)
      putBack(unsent.map(\.returned))
    } else {
      // Bubbles kept, as cancelled, and no longer waiting.
      for msg in unsent { markWritten(msg.id) }
    }
  }

  /// Not an in-place edit: the `items` setter re-syncs every row and a mirror takes a snapshot.
  private func removeBubbles(_ messages: [QueuedMessage]) {
    // Before filtering: the setter's own flush would put the older copy back over the flushed rows.
    flushStream()
    let ids = Set(messages.map(\.id))
    let kept = items.filter { !($0.kind == .user && ids.contains($0.id)) }
    if kept.count != items.count { items = kept }
  }

  /// Keep the interrupted prompt for `retry()` and give the rest of the queue back. A connection
  /// that failed before any turn interrupts the first one waiting.
  private func holdForRetry(_ active: QueuedMessage?, clearingQueue: Bool) -> QueuedMessage? {
    if let active, !active.sent { markDispatched(active.id, false) }
    var failed = active
    failedPrompt = nil
    if clearingQueue {
      if failed == nil, returnsPrompts, !queue.isEmpty { failed = queue.removeFirst() }
      dropQueue()
    }
    // A subagent's failure goes to its parent, which decides what to ask next.
    return thread.isHidden || thread.isSubagent ? nil : failed
  }

  /// Also drops anything queued.
  public func cancel() {
    stopCount += 1
    cancelTurn()
  }

  /// The host also calls this for a Stop its window already counted. Busy children stopped by
  /// `onCancel` go through their own `cancel()`, so their mirrors hear of it.
  func cancelTurn() {
    cancels += 1
    onCancel?()
    declinePermissions()
    if turnActive, canForceStop {
      shutdown()
      appendInfo("Stopped the agent. Your next message reconnects.")
      flushItems()
      onTurnEnd?(thread, "cancelled")
    } else if turnActive {
      stopAsked = true
      armForceStop()
      if promptSent, let a = agent, let sid = sessionID {
        dropQueue()
        // Written while its device was out of reach: take it back rather than send it later.
        if isOffline {
          if let waiting = awaitingReceipt { a.withdraw(waiting.id) }
          if let s = steering, steerWritten, !steerReceived { a.withdraw(s.id) }
        }
        a.cancel(sid)
      } else {
        turnDropped = true  // not sent yet: never send it
        // The agent never got this one either.
        dropQueue(first: returnsPrompts ? activeMessage : nil)
        // Nothing takes it back: kept as a cancelled bubble.
        if !returnsPrompts, let kept = activeMessage { markWritten(kept.id) }
        activeMessage = nil
      }
      // The turn can run on after Stop: save now, or a crash meanwhile brings the returned bubbles
      // back beside the draft.
      flushItems()
      setStatus(.working)
    } else if connectTask != nil {
      // Starting has no time limit, so a hung agent would never get out of it.
      let returned = queue.isEmpty || (returnsPrompts && !queue.contains { $0.isRetry })
      shutdown()
      if !returned {
        appendInfo("Cancelled.")
        flushItems()
      }
    } else if !queue.isEmpty || (steering != nil && !steerWritten) {
      let returned = returnsPrompts && !queue.contains { $0.isRetry }
      dropQueue()
      // With the prompts back in the composer, nothing in the transcript was cancelled.
      if !returned { appendInfo("Cancelled.") }
      flushItems()
      if status != .error { setStatus(.idle) }
    }
  }

  public func respond(optionID: String) {
    guard let head = permission else { return }
    respond(promptID: head.id, optionID: optionID)
  }

  /// Ignored if the prompt is no longer pending or doesn't have `optionID`.
  public func respond(promptID: String, optionID: String) {
    guard let i = permissions.firstIndex(where: { $0.prompt.id == promptID }),
      permissions[i].prompt.options.contains(where: { $0.id == optionID })
    else { return }
    let p = permissions.remove(at: i)
    agent?.respondPermission(p.id, optionID: optionID)
    if i == 0 { showNextPermission() }
  }

  /// False on a mirror whose host is too old for it, and for helpers that answer by policy.
  public var canApproveAll: Bool { !thread.isHidden }

  /// What "Approve all" answers `prompt` with, nil to keep asking. Never a lasting option: that
  /// could write a rule to the agent's own config. A plan is a decision to read, not a permission,
  /// and accepting it can also change the mode.
  nonisolated public static func approveAllOption(for prompt: PermissionPrompt) -> PermissionOption? {
    guard prompt.tool?.kind != "switch_mode" else { return nil }
    return prompt.options.first { $0.kind == "allow_once" }
  }

  /// On: allows what is waiting now, then every later request until turned off.
  public func setApprovesAll(_ on: Bool) {
    guard canApproveAll, approvesAll != on else { return }
    approvesAll = on
    guard on else { return }
    let head = permissions.first?.prompt.id
    permissions.removeAll { p in
      guard let pick = Self.approveAllOption(for: p.prompt) else { return false }
      agent?.respondPermission(p.id, optionID: pick.id)
      return true
    }
    if permissions.first?.prompt.id != head { showNextPermission() }
  }

  /// The one on show was answered.
  private func showNextPermission() {
    permission = permissions.first?.prompt
    if permission == nil {
      setStatus(turnActive ? .working : .idle)
    } else {
      onNeedsInput?(thread)
    }
  }

  public func setMode(_ id: String) {
    // Asking for read-only takes back "Approve all", which would let edits through anyway.
    if approvesAll, modes.contains(where: { $0.id == id && Self.isReadOnlyMode($0) }) { approvesAll = false }
    guard let a = agent, let sid = sessionID, isConnected else {
      // Not connected: applied (and confirmed) on connect.
      currentMode = id
      setThread(\.mode, id)
      return
    }
    let gen = generation
    currentMode = id  // optimistic; reverted on failure
    // Counted now, not inside the Task, so a send() right after this waits for the mode instead of
    // running in the old one.
    modeChanges += 1
    Task { await self.applyMode(id, agent: a, session: sid, gen: gen, counted: true) }
  }

  /// `counted`: the caller already bumped `modeChanges` for this change.
  @discardableResult
  private func applyMode(
    _ id: String, agent a: ACPAgent, session sid: String, gen: Int, counted: Bool = false
  ) async -> Bool {
    guard isLive(gen, a) else { return false }  // its count was already reset
    if !counted { modeChanges += 1 }
    defer {
      // resetConnection() zeroes the count; a stale change must not decrement the new connection's
      // (pump() would never run again).
      if isLive(gen, a) {
        modeChanges -= 1
        pump()
      }
    }
    do {
      try await a.setMode(sid, id)
      guard isLive(gen, a) else { return false }
      options.currentMode = id
      currentMode = id
      setThread(\.mode, id)
      clearModeRestoreFailure()
      return true
    } catch {
      guard isLive(gen, a) else { return false }
      currentMode = options.currentMode
      reportSetterError("mode", error)
      return false
    }
  }

  public func setModel(_ id: String) {
    guard let a = agent, let sid = sessionID, isConnected else {
      currentModel = id
      setThread(\.model, id)
      return
    }
    currentModel = id  // optimistic
    let gen = generation
    pendingOptions += 1
    Task {
      defer { self.pendingOptions -= 1 }
      await self.applyModel(id, agent: a, session: sid, gen: gen)
    }
  }

  public func setSetting(_ id: String, value: String) {
    if let i = settings.firstIndex(where: { $0.id == id }) { settings[i].current = value }
    guard let a = agent, let sid = sessionID, isConnected else {
      // Not connected: applied (and validated) on connect.
      rememberSetting(id, value)
      return
    }
    let gen = generation
    pendingOptions += 1
    Task {
      defer { self.pendingOptions -= 1 }
      await self.applySetting(id, value: value, agent: a, session: sid, gen: gen)
    }
  }

  @discardableResult
  private func applySetting(
    _ id: String, value: String, agent a: ACPAgent, session sid: String, gen: Int
  ) async -> Bool {
    do {
      let r = try await a.setConfigOption(sid, id, value)
      guard isLive(gen, a) else { return false }
      if let i = options.settings.firstIndex(where: { $0.id == id }) { options.settings[i].current = value }
      applyConfigOptions(r["configOptions"])
      publishOptions()
      rememberSetting(id, value)
      return true
    } catch {
      guard isLive(gen, a) else { return false }
      publishOptions()  // back to the value the agent confirmed
      reportSetterError(id, error)
      return false
    }
  }

  /// A model change may move a setting to another value: save what the agent uses, so the next
  /// reconnect doesn't ask for one that no longer exists.
  private func reconcileSavedSettings() {
    for (key, value) in thread.settings ?? [:] {
      guard let s = Self.matchSetting(key, in: options.settings) else { continue }
      if Self.matchChoice(value, in: s.choices) == nil { rememberSetting(key, s.current) }
    }
  }

  private func rememberSetting(_ id: String, _ value: String?) {
    guard thread.settings?[id] != value else { return }
    updateThread {
      var s = $0.settings ?? [:]
      s[id] = value
      $0.settings = s.isEmpty ? nil : s
    }
  }

  /// Change options on behalf of a caller that can't see the pickers (the subagent tools), and wait
  /// for the agent to confirm.
  ///
  /// Values match by id or name (`matchChoice`, `matchSetting`). Everything is validated before
  /// anything is applied (except settings that depend on a new model), and a mismatch throws with
  /// the values on offer. With no agent running the request is saved and applied on connect.
  public func applyRequestedOptions(
    model: String? = nil, mode: String? = nil, settings requested: [String: String] = [:]
  ) async throws {
    await waitForConnection()
    var requested = requested
    guard let a = agent, let sid = sessionID, isConnected else {
      // Validated by reapplyPreferences once the agent is running.
      if let model {
        // An old Cursor id brings its own values, replacing the ones saved before it.
        for (key, value) in Self.modelParameters(model) {
          for (old, saved) in thread.settings ?? [:]
          where old == key || (Self.namesEffort(key, value: value) && Self.namesEffort(old, value: saved)) {
            rememberSetting(old, nil)
          }
        }
        currentModel = model
        updateThread { $0.model = model }
      }
      if let mode {
        currentMode = mode
        updateThread { $0.mode = mode }
      }
      for (k, v) in requested { rememberRequestedSetting(k, v) }
      return
    }

    var problems: [String] = []
    let modelID = model.flatMap { Self.matchModel($0, in: models) }
    if let model, let modelID, modelID != model {
      for (key, value) in Self.modelParameters(model)
      where !requested.contains(where: {
        $0.key == key || (Self.namesEffort($0.key, value: $0.value) && Self.namesEffort(key, value: value))
      }) {
        requested[key] = value
      }
    }
    if let model, modelID == nil { problems.append(Self.unavailable("model", model, offered: models)) }
    // Applied after validation, so a refused request changes nothing.
    let defaultAuto = mode.map { Self.isDefaultAutoRequest($0, modes: options.modes) } ?? false
    let modeID = defaultAuto ? nil : mode.flatMap { Self.matchMode($0, in: modes) }
    if let mode, !defaultAuto, modeID == nil { problems.append(Self.unavailable("mode", mode, offered: modes)) }
    // Levels on offer differ per model, so values are checked again once the new model is in.
    let modelChanging = modelID != nil && modelID != options.currentModel
    if !modelChanging { problems += matchRequestedSettings(requested).problems }
    if !problems.isEmpty { throw OptionsError(problems.joined(separator: " ")) }

    let gen = generation
    let previousModel = options.currentModel
    let previousSettings = options.settings
    if let modelID, modelID != options.currentModel {
      guard await applyModel(modelID, agent: a, session: sid, gen: gen) else {
        throw failure("Couldn't change model.", gen, a)
      }
    } else if let modelID {
      setThread(\.model, modelID)
    }
    // If the new model lacks a setting, put the old model back so a refused request changes
    // nothing.
    let (settingsToApply, settingProblems) = matchRequestedSettings(requested)
    if !settingProblems.isEmpty {
      if modelChanging, let previousModel, isLive(gen, a),
        await applyModel(previousModel, agent: a, session: sid, gen: gen)
      {
        // The agent may have moved settings for the new model (e.g. lowered effort).
        for old in previousSettings {
          guard let value = old.current, isLive(gen, a),
            let now = options.settings.first(where: { $0.id == old.id }), now.current != value,
            now.choices.contains(where: { $0.id == value })
          else { continue }
          await applySetting(old.id, value: value, agent: a, session: sid, gen: gen)
        }
      }
      throw OptionsError(settingProblems.joined(separator: " "))
    }
    for (s, v) in settingsToApply {
      guard isLive(gen, a) else { throw OptionsError("\(spec.name) disconnected.") }
      if v == options.settings.first(where: { $0.id == s.id })?.current {
        rememberSetting(s.id, v)
        continue
      }
      guard await applySetting(s.id, value: v, agent: a, session: sid, gen: gen) else {
        throw failure("Couldn't change \(s.name).", gen, a)
      }
    }
    // Re-sent even when it's current, so a failed restore can be cleared.
    if let modeID, modeID != options.currentMode || modeRestoreFailed {
      guard isLive(gen, a) else { throw OptionsError("\(spec.name) disconnected.") }
      currentMode = modeID
      guard await applyMode(modeID, agent: a, session: sid, gen: gen) else {
        throw failure("Couldn't change mode.", gen, a)
      }
    } else if let modeID {
      setThread(\.mode, modeID)
    }
    if defaultAuto {
      // Already the agent's only behaviour: forget the older pick and, like a successful applyMode,
      // release prompts held by a failed one.
      setThread(\.mode, nil)
      currentMode = options.currentMode
      if clearModeRestoreFailure() { pump() }
    }
  }

  /// In key order; each resolved, or why it can't be.
  private func matchRequestedSettings(
    _ requested: [String: String]
  ) -> (matched: [(SessionSetting, String)], problems: [String]) {
    var matched: [(SessionSetting, String)] = []
    var problems: [String] = []
    for (key, value) in requested.sorted(by: { $0.key < $1.key }) {
      guard let s = Self.matchSetting(key, in: settings) else {
        problems.append(Self.unknownSetting(key, in: settings))
        continue
      }
      guard let v = Self.matchChoice(value, in: s.choices) else {
        problems.append(Self.unavailable(s.name, value, offered: s.choices))
        continue
      }
      matched.append((s, v))
    }
    return (matched, problems)
  }

  /// Store a value while disconnected under the option's real id when known, replacing any other
  /// key naming the same option ("effort" vs a saved "reasoning_effort"), so the newer request
  /// wins.
  private func rememberRequestedSetting(_ key: String, _ value: String) {
    let target = Self.matchSetting(key, in: settings)
    // Cursor's on/off Thinking sits beside its effort option; it isn't another name for it.
    func namesEffort(_ key: String, _ option: SessionSetting?, _ value: String?) -> Bool {
      if let option { return option.category == "thought_level" && !option.isToggle }
      return Self.namesEffort(key, value: value)
    }
    let isEffort = namesEffort(key, target, value)
    for old in (thread.settings ?? [:]).keys where old != (target?.id ?? key) {
      let oldTarget = Self.matchSetting(old, in: settings)
      let same =
        (target != nil && oldTarget?.id == target?.id)
        || (isEffort && namesEffort(old, oldTarget, thread.settings?[old]))
      if same { rememberSetting(old, nil) }
    }
    rememberSetting(target?.id ?? key, value)
    if let t = target, let i = settings.firstIndex(where: { $0.id == t.id }),
      let v = Self.matchChoice(value, in: t.choices)
    {
      settings[i].current = v
    }
  }

  /// Error for a setter that returned false: a disconnect, or the agent's refusal.
  private func failure(_ fallback: String, _ gen: Int, _ a: ACPAgent) -> OptionsError {
    isLive(gen, a) ? OptionsError(lastError ?? fallback) : OptionsError("\(spec.name) disconnected.")
  }

  public struct OptionsError: LocalizedError {
    public let message: String
    init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
  }

  public var effortSetting: SessionSetting? { Self.matchSetting("effort", in: settings) }

  /// Start the agent without sending anything (to populate the pickers).
  public func connect() {
    guard agent == nil, connectTask == nil, !handedOff else { return }
    generation += 1
    let gen = generation
    preConnectIDs = Set(items.map(\.id))
    lastError = nil
    endRequested = false
    setStatus(.starting)
    connectTask = Task { await self.establish(gen) }
  }

  /// Doesn't start a stopped session.
  func waitForConnection() async {
    while let task = connectTask { await task.value }
  }

  /// Non-blocking: SIGTERM now, SIGKILL later if needed.
  public func shutdown() { shutdown(deferred: true) }

  /// `deferred`: see `ACPAgent.stop`.
  private func shutdown(deferred: Bool) {
    for p in permissions { agent?.respondPermission(p.id, optionID: nil) }
    let a = agent
    // A turn still preparing its attachments never reached the agent: it goes back with the queue.
    let unsent = unsentActive
    // Ended there with it. Offline that isn't known yet.
    let ended = !isOffline, uncertain = awaitingReceipt?.id
    resetConnection()
    if let uncertain { settleUncertain(uncertain) }
    a?.stop(deferred: deferred)
    if let a, a.route != .local { noteRemoteEnd(ended) }
    settleShutdown(unsent)
  }

  private func noteRemoteEnd(_ ended: Bool) {
    if ended { clearRemoteTurn() } else { endRequested = true }
  }

  /// A saved `false` is left alone, so the thread isn't restamped.
  private func clearRemoteTurn() {
    if thread.remoteTurn == true { updateThread { $0.remoteTurn = nil } }
  }

  private func settleShutdown(_ unsent: QueuedMessage?) {
    dropQueue(first: unsent)
    failedPrompt = nil
    if status != .error { setStatus(.idle) }
    flushItems()
  }

  /// `shutdown`, then return once the agent has exited (or was killed after `grace`). Unlike
  /// `terminate`, the queue goes back, since the thread stays (its worktree is about to be
  /// removed). False when a device didn't confirm the end: the agent may still write there.
  @discardableResult
  package func shutdownAndWait(grace: TimeInterval = 1.5) async -> Bool {
    let a = agent
    if let a, a.route != .local {
      // `shutdown` would close the link before its answer could be waited for.
      let unsent = unsentActive, uncertain = awaitingReceipt?.id
      resetConnection()
      if let uncertain { settleUncertain(uncertain) }
      let ended = await a.terminate(grace: grace)
      noteRemoteEnd(ended)
      settleShutdown(unsent)
      return ended
    }
    shutdown()
    await a?.terminate(grace: grace)
    return !endRequested
  }

  /// SIGTERM, wait up to `grace` seconds, then SIGKILL. Blocks the main thread: for
  /// `applicationWillTerminate`, where async cleanup would never run.
  public func terminateNow(grace: TimeInterval = 1.5) {
    let a = agent
    let unsent = unsentActive  // one a device may have stays marked, for the next launch
    resetConnection()
    // Back to the composer when something takes them (`onPromptsReturned` saves the draft before it
    // returns); otherwise the bubbles stay.
    dropQueue(first: unsent)
    a?.terminateNow(grace: grace)
    if status != .error { setStatus(.idle) }
    flushItems()
  }

  /// `terminateNow` without blocking: returns once the process has exited, for callers that must
  /// not touch its checkout before then.
  public func terminate(grace: TimeInterval = 1.5) async {
    let a = agent
    resetConnection()
    queue.removeAll()
    if status != .error { setStatus(.idle) }
    flushItems()
    await a?.terminate(grace: grace)
  }

  /// From the next connect on; a running agent keeps going.
  public func updateSpec(_ spec: AgentSpec) {
    if !spec.enabled { cancelComposerFileCheck() }
    self.spec = spec
  }

  /// The next connect reloads the conversation from the terminal.
  public func resumeHere() {
    handedOff = false
    if agent != nil && !turnActive { shutdown() }  // its view of the session is stale
  }

  // MARK: - Switching agents

  /// Not mid-turn, with prompts waiting (written for the current agent), in Terminal UI mode (the
  /// TUI owns the session), or for subagents and hidden helpers.
  public var canSwitchAgent: Bool {
    !handedOff && !thread.isSubagent && !thread.isHidden && status != .working
      && status != .needsInput && !hasPendingPrompts
      // A device's running turn is only found out about while connecting.
      && !(thread.isRemote && (status == .starting || isOffline || thread.remoteTurn == true))
  }

  /// Continue this thread with another agent: a fresh ACP session, whose next prompt carries a text
  /// record of the conversation (`AgentHandoff`). Model, mode and settings were the old agent's
  /// ids, so they reset. False when a switch isn't possible right now.
  @discardableResult
  public func switchAgent(to newSpec: AgentSpec) -> Bool {
    guard canSwitchAgent, newSpec.id != thread.agent else { return false }
    let from = spec
    shutdown()
    var note = AgentSwitchNote(from: from.id, fromName: from.name, to: newSpec.id, toName: newSpec.name)
    // Switching again before anything was sent: the newest switch counts, and the context still
    // runs up to the first one.
    let earlier = thread.pendingAgentHandoff.flatMap { id in items.lastIndex { $0.id == id } }
    if let earlier, let first = items[earlier].agentSwitch {
      note.from = first.from
      note.fromName = first.fromName
    }
    var marker = ChatItem(kind: .info, text: AgentHandoff.noticeText(note))
    marker.agentSwitch = note
    if let earlier, earlier == items.count - 1 {
      marker.id = items[earlier].id
      replaceRow(marker, at: earlier)
    } else {
      if let earlier {
        editRow(at: earlier) {
          $0.agentSwitch?.superseded = true
          // A lost session's row: the record goes with this switch instead.
          $0.text = $0.text.replacingOccurrences(of: " " + AgentHandoff.restartPending, with: "")
        }
      }
      appendItem(marker)
    }
    flushItems()
    spec = newSpec
    options = SessionOptions()
    modes = []
    models = []
    settings = []
    commands = []
    currentMode = nil
    currentModel = nil
    contextUsed = nil
    contextSize = nil
    agentVersion = nil
    modeRestoreFailed = false
    preferencesFailed = false
    lastError = nil
    if status == .error { setStatus(.idle) }
    // No `onOptionsChange` here: empty options would make the subagent catalog forget an agent's
    // models. The new connection publishes its own.
    updateThread {
      $0.agent = newSpec.id
      $0.acpSessionID = nil
      $0.model = nil
      $0.mode = nil
      $0.settings = nil
      $0.terminalHandoff = nil
      $0.pendingAgentHandoff = marker.id
    }
    if newSpec.enabled { connect() }
    return true
  }

  /// A session host hasn't answered a switch yet (always false in process).
  public var isSwitchingAgent: Bool { false }

  /// The model is saved on the thread and applied on connect (nil: the default). A mirror sends it
  /// only once the host has made the switch, so a refused switch can't set it on the old agent.
  @discardableResult
  public func switchAgent(to newSpec: AgentSpec, thenModel model: String?) -> Bool {
    guard switchAgent(to: newSpec) else { return false }
    if let model { setModel(model) }
    return true
  }

  /// What the next prompt hands the new agent: the rows before the marker (or, if an older build
  /// dropped the marker, everything before `prompt`). `from` is nil when the marker is
  /// `noteLostSession`'s: the same agent, in a new session.
  private func handoffSource(before prompt: String) -> (marker: String, items: [ChatItem], from: String?)? {
    guard let marker = thread.pendingAgentHandoff else { return nil }
    let all = reducer.items
    guard let i = all.firstIndex(where: { $0.id == marker }) else {
      return (marker, Array(all[..<(all.firstIndex { $0.id == prompt } ?? all.count)]), "another agent")
    }
    return (marker, Array(all[..<i]), all[i].agentSwitch?.fromName)
  }

  /// A new session that doesn't know this chat gets a text record of it with the next prompt, as
  /// after an agent switch. Returns the row marking it, for `pendingAgentHandoff`.
  private func noteLostSession(_ failure: String?) -> String? {
    // One is waiting already, and nothing has been said since.
    guard thread.pendingAgentHandoff == nil else { return nil }
    let known = items.contains {
      $0.kind == .assistant || ($0.kind == .user && $0.unsent != true && $0.awaitingSend != true)
    }
    guard known, !thread.isHidden else {
      if let failure { appendInfo(failure + " Started a new one.") }
      return nil
    }
    // Without an id, a crash came before the index was saved.
    let reason = failure ?? (thread.acpSessionID == nil
      ? "The previous \(spec.name) session wasn't saved." : "\(spec.name) can't reopen its previous session.")
    let marker = ChatItem(kind: .info, text: reason + " Started a new one. " + AgentHandoff.restartPending)
    appendItem(marker)
    return marker.id
  }

  private func handoffContext(_ handoff: (marker: String, items: [ChatItem], from: String?), for a: ACPAgent)
    async -> AgentHandoff.Context? {
    var thread = self.thread
    if case .remote(_, let path) = a.route { thread.cwd = path }  // the folder the handoff names
    let toName = spec.name
    // Bounded, but it walks the whole transcript.
    return await Task.detached(priority: .userInitiated) { [thread] in
      AgentHandoff.context(items: handoff.items, thread: thread, from: handoff.from, to: toName)
    }.value
  }

  /// Clear the handoff and say on the marker what it carried.
  private func handoffDelivered(_ marker: String, _ context: AgentHandoff.Context?) {
    if thread.pendingAgentHandoff == marker { updateThread { $0.pendingAgentHandoff = nil } }
    flushStream()
    guard let i = reducer.items.lastIndex(where: { $0.id == marker }) else { return }
    editRow(at: i) {
      if $0.agentSwitch == nil {
        $0.text = $0.text.replacingOccurrences(of: AgentHandoff.restartPending, with: AgentHandoff.restartDelivered(context))
      } else if let context {
        $0.agentSwitch?.sentRows = context.keptRows
        $0.agentSwitch?.totalRows = context.totalRows
      } else {
        $0.agentSwitch?.empty = true
      }
    }
    flushItems()
  }

  public func updateThread(_ change: (inout ThreadInfo) -> Void) {
    change(&thread)
    thread.updated = Date()
    onThreadChange?(thread)
  }

  /// Only when it changes: every `updateThread` stamps and saves the thread.
  private func setThread<Value: Equatable>(_ field: WritableKeyPath<ThreadInfo, Value>, _ value: Value) {
    if thread[keyPath: field] != value { updateThread { $0[keyPath: field] = value } }
  }

  public static func title(from text: String) -> String {
    let line = text.split(separator: "\n").first.map(String.init) ?? text
    return line.count > 60 ? String(line.prefix(57)) + "…" : line
  }

  // MARK: - Connection

  private func isLive(_ gen: Int, _ a: ACPAgent?) -> Bool {
    gen == generation && agent === a && agent != nil
  }

  /// Also invalidates in-flight work.
  private func resetConnection() {
    cancelComposerFileCheck()
    flushStream()
    generation += 1
    connectTask?.cancel()
    connectTask = nil
    agent = nil
    sessionID = nil
    isConnected = false
    steeringSupported = false
    if let s = steering {
      let (written, received) = (steerWritten, steerReceived)
      steering = nil
      if written, route != .local, !received {
        settleUncertain(s.id)
      } else if written {
        // The agent may have taken it before the connection went: shown as sent.
        markWritten(s.id)
      } else {
        markDispatched(s.id, false)
        queue.insert(s, at: 0)
      }
    }
    installingAdapter = false
    if isOffline { isOffline = false }
    replay = nil
    turnActive = false
    promptSent = false
    awaitingReceipt = nil
    turnDropped = false
    activeMessage = nil
    if turnStarted != nil { turnStarted = nil }
    modeChanges = 0
    permissions.removeAll()
    permission = nil
    stopSubagents(includeAsync: true)  // the agent is gone
  }

  private func establish(_ gen: Int) async {
    let spec = self.spec
    let route = self.route
    var started: ACPAgent?
    func stale() -> Bool { gen != generation || Task.isCancelled }
    do {
      guard !stale() else { return }
      // Before any adapter install, which takes minutes only to end in the same refusal.
      if case .unavailable(let reason) = route { throw RemoteError(message: reason) }
      // Another device's folder and adapter are checked there, by the launch script.
      let isLocal = route == .local
      if isLocal, let missing = thread.missingFolderMessage { throw OptionsError(missing) }
      let dir = adapterInstallDir
      let needsInstall = !isLocal ? false : await Task.detached { AdapterInstaller.needsInstall(spec, dir: dir) }.value
      guard !stale() else { return }
      if needsInstall {
        // Direct sessions share adapters with the host and must not race its installer.
        if isHandoffSummarizer {
          throw AdapterInstaller.InstallError(description:
            "\(spec.name)’s adapter is missing. Open a thread with it once, then prepare the handoff again.")
        }
        if thread.isStatusAgent == true {
          throw AdapterInstaller.InstallError(description:
            "\(spec.name)'s adapter isn't installed yet. Open a thread with it once, then run \(StatusFeature.name).")
        }
        installingAdapter = true
        defer { if gen == generation { installingAdapter = false } }
        try await AdapterInstaller.ensure(spec, dir: dir)
        guard !stale() else { return }
      }

      // Again: the folder can go while the adapter installs, and the process then fails with "The
      // file doesn't exist".
      if isLocal, let missing = thread.missingFolderMessage { throw OptionsError(missing) }
      if isLocal, let (store, project) = projectSkills, !thread.isHidden {
        let info = thread
        await store.prepareLaunch(info, project: project)
        guard !stale() else { return }
        if let missing = thread.missingFolderMessage { throw OptionsError(missing) }
      }
      let a = ACPAgent(spec: spec, cwd: thread.cwd, route: route)
      a.slot = thread.id.uuidString
      a.onOffline = { [weak self] off in
        guard let self, gen == self.generation, self.isOffline != off else { return }
        self.isOffline = off
        if off { self.disarmForceStop() } else { self.armForceStop() }
      }
      a.onReceived = { [weak self, weak a] item in
        guard let self, let a, self.agent === a else { return }
        if self.steering?.id == item { self.steerReceived = true }
        guard let waiting = self.awaitingReceipt, waiting.id == item else { return }
        self.awaitingReceipt = nil
        waiting.delivered()
        self.updateThread { $0.remoteTurn = true }
      }
      a.onWithdrawn = { [weak self, weak a] item in
        guard let self, let a, self.agent === a else { return }
        if let s = self.steering, s.id == item {
          self.steerWritten = false
          return self.unsteer(s, -1)  // back to the composer; the turn goes on to its Stop
        }
        guard self.turnActive, self.awaitingReceipt?.id == item,
          let msg = self.activeMessage else { return }
        self.awaitingReceipt = nil
        self.turnActive = false
        self.promptSent = false
        self.activeMessage = nil
        self.turnStarted = nil
        self.markDispatched(msg.id, false)
        self.dropQueue(first: msg)
        self.flushItems()
        self.setStatus(.idle)
        self.pump()
      }
      a.onAdoptedTurnEnd = { [weak self, weak a] result in
        guard let self, let a, self.agent === a, self.turnActive else { return }
        switch result {
        case .success(let r): self.turnEnded(r.stopReason)
        case .failure(let error):
          self.turnActive = false
          self.promptSent = false
          self.fail(error, fatal: false)
        }
      }
      a.onInstalling = { [weak self] on in
        guard let self, gen == self.generation, self.installingAdapter != on else { return }
        self.installingAdapter = on
      }
      a.allowWrites = !preferReadOnlyMode
      a.extraReadRoots = extraReadRoots
      a.onTrace = onTrace
      a.onUpdate = { [weak self, weak a] sid, update in
        guard let self, let a, self.agent === a else { return }
        self.handleUpdate(sid, update)
      }
      a.onPermission = { [weak self, weak a] id, params in
        guard let self, let a, self.agent === a else {
          a?.respondPermission(id, optionID: nil)
          return
        }
        self.handlePermission(id, params)
      }
      a.onExit = { [weak self, weak a] status, tail in
        guard let self, let a, self.agent === a else { return }
        self.handleExit(status, tail)
      }
      guard !stale() else { return }
      agent = a
      started = a
      try await a.start()
      guard !stale() else { return a.stop() }
      // HTTP support is known only after initialize. Hidden helpers never receive user tools, even
      // if a provider was attached.
      mcpLaunch = nil
      // The servers are programs and private files on this Mac, so an agent on a device gets none.
      if isLocal, !thread.isHidden, !isHandoffSummarizer { a.mcpServers = mcpServersProvider?() ?? [] }
      steeringSupported = a.supportsSteering
      agentVersion = [a.agentInfo?["name"]?.string, a.agentInfo?["version"]?.string]
        .compactMap { $0 }.joined(separator: " ")

      var setup: ACPSessionSetup
      var isNew = false
      var loadFailure: String?
      var hasPrompt = false
      // A turn was running on the device when Walrus last had the connection.
      let wasAway = !isLocal && thread.remoteTurn == true
      if let sid = thread.acpSessionID, a.supportsLoad {
        do {
          let copyNotice: String?
          (setup, copyNotice) = try await restoreSession(sid, agent: a, gen: gen)
          guard !stale() else { return a.stop() }
          let replayed = replay?.items ?? []
          hasPrompt = setup.runningTurn != nil || replayed.contains { $0.kind == .user }
          replay = nil
          let sampled = items.filter { preConnectIDs.contains($0.id) }
          // Quadratic in long histories, so off the main actor. The cache is read again afterwards,
          // and the result used only if its rows are unchanged. Updates meanwhile take the live
          // path: a chunk must not merge into the last cached row.
          reducer.breakMerge()
          var aligned = await Task.detached(priority: .userInitiated) {
            Self.replayAlignment(cache: sampled, replay: replayed)
          }.value
          guard !stale() else { return a.stop() }
          // The `items =` below would drop chunks still buffered.
          flushStream()
          var cache = items.filter { preConnectIDs.contains($0.id) }
          if cache != sampled { aligned = Self.replayAlignment(cache: cache, replay: replayed) }
          // It ended meanwhile. The cache has its beginning and the replay all of it.
          if wasAway, setup.runningTurn == nil, let open = Self.reopeningLastTurn(cache) {
            let whole = Self.replayAlignment(cache: open.items, replay: replayed)
            if whole.sent.contains(open.id) {
              cache = open.items
              // Below the completed reply, what was never sent.
              aligned = (whole.tail + open.unsent.filter { row in
                // Unless it was: one the device never confirmed can be in the replay.
                row.kind != .user || row.dispatched != true || !whole.tail.contains {
                  $0.kind == .user && $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    == row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
              }, whole.sent)
              if aligned.tail.last.map({ $0.kind == .info && $0.text == Self.notSentHeader }) == true { aligned.tail.removeLast() }
            }
          }
          let tail = items.filter { !preConnectIDs.contains($0.id) }
          let (extra, sent) = aligned
          if !extra.isEmpty || !sent.isEmpty {
            items = Self.confirmingSent(sent, in: cache) + extra + tail
            reducer.breakMerge()
          }
          if let copyNotice { appendInfo(copyNotice) }
        } catch {
          // A session that is only in use still has its memory: keep its id for the next try rather
          // than replace it with an empty one.
          guard !stale(), agent === a, a.isRunning, !(error is SessionInUse) else { throw error }
          replay = nil
          sessionID = nil
          loadFailure = "Couldn't restore the previous \(spec.name) session (\(errorText(error)))."
          setup = try await a.newSession()
          isNew = true
        }
      } else {
        setup = try await a.newSession()
        isNew = true
      }
      guard !stale() else { return a.stop() }
      sessionID = setup.sessionID
      // Saved together: the new session's id alone would hide that it knows nothing.
      if isNew, let marker = noteLostSession(loadFailure) {
        flushItems()
        updateThread {
          $0.acpSessionID = setup.sessionID
          $0.pendingAgentHandoff = marker
        }
      } else {
        setThread(\.acpSessionID, setup.sessionID)
      }
      // The first prompt of a session that needs the record carries it, so one with a prompt has it:
      // we went before that was saved, or before a device confirmed it.
      if hasPrompt, let handoff = handoffSource(before: "") {
        let context = await handoffContext(handoff, for: a)
        guard !stale() else { return a.stop() }
        handoffDelivered(handoff.marker, context)
      }
      options = SessionOptions(modes: setup.modes, models: setup.models, configOptions: setup.configOptions)
      newSessionModel = nil
      newSessionSettings = [:]
      if isNew { noteStartValues() }
      publishOptions(refreshCatalog: true)
      isConnected = true
      let statusRequest = thread.isStatusAgent == true ? thread : nil
      // First: an agent mid-turn may not answer about settings until it ends.
      if let running = setup.runningTurn { adopt(running, on: a) }
      await reapplyPreferences(agent: a, session: setup.sessionID, gen: gen)
      guard !stale() else { return a.stop() }
      if let statusRequest { try verifyStatusPreferences(statusRequest) }
      connectTask = nil
      if turnActive {
        flushItems()  // an adopted turn, whose end does the rest
      } else if modeRestoreFailed || preferencesFailed {
        clearRemoteTurn()  // it ended, whatever else is wrong
        // A follow-up sent while the preferences were being applied would sit in the queue and hang
        // the parent's wait; a user thread's queue is deliberately held until a mode is picked.
        if thread.isSubagent { queue.removeAll() }
        setStatus(.error)
        flushItems()
        onError?(thread, lastError ?? "")
      } else {
        setStatus(.idle)
        if wasAway, setup.runningTurn == nil {
          updateThread { $0.remoteTurn = nil }
          flushItems()
          if !isNew { onTurnEnd?(thread, "end_turn") }
        }
        flushItems()
        pump()
      }
    } catch {
      guard !stale() else {
        started?.stop()
        return
      }
      connectTask = nil
      fail(error, fatal: true)
    }
  }

  /// Rows of a cached transcript that aren't part of the turn above them.
  private nonisolated static func standsAlone(_ item: ChatItem) -> Bool {
    item.awaitingSend == true || item.unsent == true || (item.kind == .info && item.text == notSentHeader)
  }

  /// `items` with the last turn cut back to its prompt, whose fate the replay then decides
  /// (`replayAlignment`). `unsent` are rows below it that were never part of a turn.
  package nonisolated static func reopeningLastTurn(_ items: [ChatItem])
    -> (items: [ChatItem], id: String, unsent: [ChatItem])? {
    guard let i = items.lastIndex(where: { $0.kind == .user && !standsAlone($0) }) else { return nil }
    var out = Array(items[...i])
    out[i].unsent = true
    out[i].dispatched = true
    return (out, items[i].id, items[(i + 1)...].filter(standsAlone))
  }

  /// Rows never sent that were above the adopted turn's output while it ran.
  @ObservationIgnored private var belowAdoptedTurn: [String] = []

  /// Joins a turn that ran on the device without us: the transcript goes back to its prompt, and
  /// the device sends everything since.
  private func adopt(_ running: ACPSessionSetup.RunningTurn, on a: ACPAgent) {
    flushStream()
    if let id = running.item, let i = items.lastIndex(where: { $0.id == id }) {
      var kept = Array(items[...i])
      kept[i].awaitingSend = nil
      // The device tells the steered ones again, as part of the turn.
      let alone = items[(i + 1)...].filter { Self.standsAlone($0) && !running.steers.contains($0.id) }
      items = Self.confirmingSent([id], in: kept) + alone
      belowAdoptedTurn = alone.map(\.id)
    }
    reducer.breakMerge()
    turnActive = true
    promptSent = true
    turnDropped = false
    turnStarted = running.started ?? Date()
    lastError = nil
    setStatus(.working)
    flushItems()
    setThread(\.remoteTurn, true)
    a.resumeRunningTurn()
  }

  private struct SessionInUse: LocalizedError {
    let agent: String, reason: String
    var errorDescription: String? {
      "This chat's \(agent) session is open in another app and couldn't be copied (\(reason)). Nothing was lost. Try again, or close it there first."
    }
  }

  /// Leaves the history in `replay`. A session another client holds open is copied and the copy
  /// loaded (with a `copyNotice`), so the chat keeps its history and the other client the original.
  private func restoreSession(_ sid: String, agent a: ACPAgent, gen: Int) async throws
    -> (setup: ACPSessionSetup, copyNotice: String?) {
    func load(_ id: String) async throws -> ACPSessionSetup {
      sessionID = id
      replay = TranscriptReducer()
      return try await a.loadSession(id)
    }
    func copy() async throws -> ACPSessionSetup {
      do {
        let made = try await a.forkSession(sid)
        guard isLive(gen, a) else { throw CancellationError() }
        return made
      } catch {
        guard isLive(gen, a), a.isRunning else { throw error }
        throw SessionInUse(agent: spec.name, reason: errorText(error))
      }
    }
    // The holder may be this chat's own previous process on its way out, so wait before copying.
    for delay in [500, 1000, nil] {
      do { return (try await load(sid), nil) } catch {
        guard isLive(gen, a), ACPAgent.isSessionInUse(error) else { throw error }
        guard let delay else {
          guard a.supportsFork else { throw SessionInUse(agent: spec.name, reason: errorText(error)) }
          break
        }
        try await Task.sleep(for: .milliseconds(delay))
        guard isLive(gen, a) else { throw CancellationError() }
      }
    }
    let notice = "This chat's \(spec.name) session is open in another app. Walrus continued in a copy with its full history."
    // Copying doesn't replay. Loading the copy brings in turns added in the other app.
    let made = try await copy()
    do { return (try await load(made.sessionID), notice) } catch {
      guard isLive(gen, a), a.isRunning else { throw error }
      // The adapter closes a session it failed to replay. A new copy has the same memory; only the
      // rows from the other app are missing.
      replay = TranscriptReducer()
      return (try await copy(), notice + " Messages added in the other app aren't shown here.")
    }
  }

  /// A preference or read-only mode the task depends on couldn't be applied.
  private func failReadOnly(_ msg: String) {
    preferencesFailed = true
    queue.removeAll()
    showError(msg)
  }

  /// Check the cost choices before releasing a scheduled prompt: applying one option can change an
  /// earlier one, and the restore logic can discard a stale preference.
  private func verifyStatusPreferences(_ requested: ThreadInfo) throws {
    func require(_ setting: String, _ value: String, choices: [SessionChoice], current: String?) throws {
      let match = setting == "model" ? Self.matchModel(value, in: choices) : Self.matchChoice(value, in: choices)
      guard let id = match, id == current else {
        updateThread {
          $0.model = requested.model
          $0.settings = requested.settings
        }
        throw OptionsError(
          "The \(setting) '\(value)' isn't available for \(spec.name). Pick another in Settings › \(StatusFeature.name).")
      }
    }
    if let model = requested.model {
      try require("model", model, choices: options.models, current: options.currentModel)
    }
    for (key, value) in requested.settings ?? [:] {
      let setting = Self.matchSetting(key, in: options.settings)
      try require(key, value, choices: setting?.choices ?? [], current: setting?.current)
    }
  }

  /// A mode that can't be restored holds queued prompts (`modeRestoreFailed`).
  private func reapplyPreferences(agent a: ACPAgent, session sid: String, gen: Int) async {
    modeRestoreFailed = false
    preferencesFailed = false
    // Nobody is watching a subagent fall back to defaults, so a value the agent doesn't offer fails
    // the task.
    var problems: [String] = []
    var savedParameters: [String: String] = [:]
    if let m = thread.model {
      if let hit = Self.matchModel(m, in: models) {
        if hit != m { savedParameters = Self.modelParameters(m) }
        setThread(\.model, hit)
        if hit != options.currentModel,
          !(await applyModel(hit, agent: a, session: sid, gen: gen)), thread.isSubagent
        {
          guard isLive(gen, a) else { return }
          problems.append(lastError ?? "Couldn't change model.")
          updateThread { $0.model = nil }
        }
      } else {
        // Stale preference; show what the agent uses.
        if options.currentModel != nil { currentModel = options.currentModel }
        if thread.isSubagent {
          problems.append(Self.unavailable("model", m, offered: models))
          updateThread { $0.model = nil }
        }
      }
    }
    guard isLive(gen, a) else { return }
    // A Cursor model saved with settings in its id keeps them, unless they were picked since.
    for (key, value) in savedParameters {
      guard let s = Self.matchSetting(key, in: options.settings), Self.matchChoice(value, in: s.choices) != nil,
        !(thread.settings ?? [:]).keys.contains(where: { Self.matchSetting($0, in: options.settings)?.id == s.id })
      else { continue }
      rememberSetting(s.id, value)
    }
    for (key, value) in (thread.settings ?? [:]).sorted(by: { $0.key < $1.key }) {
      guard let s = Self.matchSetting(key, in: options.settings) else {
        if thread.isSubagent { problems.append(Self.unknownSetting(key, in: options.settings)) }
        rememberSetting(key, nil)
        continue
      }
      guard let v = Self.matchChoice(value, in: s.choices) else {
        if thread.isSubagent { problems.append(Self.unavailable(s.name, value, offered: s.choices)) }
        rememberSetting(key, nil)
        continue
      }
      if key != s.id { rememberSetting(key, nil) }  // e.g. "effort" → "reasoning_effort"
      if v == s.current {
        rememberSetting(s.id, v)
      } else if !(await applySetting(s.id, value: v, agent: a, session: sid, gen: gen)) {
        guard isLive(gen, a) else { return }
        rememberSetting(s.id, nil)  // don't fail the same way on every reconnect
        if thread.isSubagent { problems.append(lastError ?? "Couldn't change \(s.name).") }
      }
      guard isLive(gen, a) else { return }
    }
    if !problems.isEmpty {
      failReadOnly(problems.joined(separator: " ")
        + " The task wasn't started; the unavailable choices were cleared, so a follow-up runs on \(spec.name)'s current setting.")
    }
    // A read-only session never runs a prompt in a mode that can edit: with no such mode, or a
    // failed switch, the turn stops.
    if preferReadOnlyMode {
      guard let ro = Self.preferredReadOnlyModeID(in: modes) else {
        if isHandoffSummarizer {
          return failReadOnly("\(spec.name) has no read-only mode. Choose another summarizer.")
        }
        return failReadOnly(
          thread.isStatusAgent == true
            ? "\(spec.name) doesn't offer a plan or read-only mode, so it can't run \(StatusFeature.name). Pick another agent in Settings › \(StatusFeature.name)."
            : "\(spec.name) doesn't offer a plan or read-only mode, so it can't plan rambles. Pick another planner agent in Settings › Ramble.")
      }
      if ro != options.currentMode {
        do {
          try await a.setMode(sid, ro)
          guard isLive(gen, a) else { return }
          options.currentMode = ro
        } catch {
          guard isLive(gen, a) else { return }
          return failReadOnly("Couldn't switch \(spec.name) to its read-only mode: \(errorText(error))")
        }
      }
      currentMode = ro
      setThread(\.mode, ro)
      return
    }
    // A saved mode subagents no longer get falls back to auto instead of holding the task.
    if let m = thread.mode, Self.matchMode(m, in: modes) == nil,
      Self.matchChoice(m, in: options.modes) != nil
    {
      updateThread { $0.mode = nil }
    }
    // An agent with no modes (Grok) already runs as its default, which is what a generic "auto"
    // asks for; a specific or full-access request has nothing to map to.
    if let m = thread.mode, Self.isDefaultAutoRequest(m, modes: options.modes) {
      updateThread { $0.mode = nil }
      currentMode = options.currentMode
    }
    let preferredID = preferAutoMode ? Self.preferredAutoModeID(in: modes) : nil
    if thread.mode == nil, let autoID = preferredID, autoID != options.currentMode {
      do {
        try await a.setMode(sid, autoID)
        guard isLive(gen, a) else { return }
        options.currentMode = autoID
        currentMode = autoID
        updateThread { $0.mode = autoID }
      } catch {
        guard isLive(gen, a) else { return }
        currentMode = options.currentMode
      }
      return
    }
    // A caller can use the display name before the exact mode id is known.
    if let m = thread.mode, !modes.contains(where: { $0.id == m }),
      let hit = Self.matchMode(m, in: modes)
    {
      updateThread { $0.mode = hit }
    }
    if let m = thread.mode, m != options.currentMode {
      var failure: String?
      if modes.contains(where: { $0.id == m }) {
        do {
          try await a.setMode(sid, m)
          guard isLive(gen, a) else { return }
          options.currentMode = m
        } catch {
          guard isLive(gen, a) else { return }
          failure = errorText(error)
        }
      } else {
        failure = "the agent no longer offers it"
      }
      currentMode = options.currentMode
      if let failure {
        modeRestoreFailed = true
        let name = modes.first { $0.id == m }?.name ?? m
        let msg: String
        if thread.isSubagent {
          // Nobody is watching to pick a mode, and a less restrictive one isn't safe: drop the task
          // and report back so the caller's wait returns.
          queue.removeAll()
          let offered = modes.map(\.id).joined(separator: ", ")
          msg =
            "Couldn't use mode “\(name)” (\(failure)); the task wasn't started. \(spec.name) offers: \(offered)."
        } else {
          msg = "Couldn't restore mode “\(name)” (\(failure)). Messages are on hold: pick a mode to continue."
        }
        // Keep an earlier model/effort failure visible too.
        lastError = preferencesFailed ? [lastError, msg].compactMap { $0 }.joined(separator: " ") : msg
        appendItem(ChatItem(kind: .error, text: msg))
      }
    }
  }

  @discardableResult
  private func applyModel(_ id: String, agent a: ACPAgent, session sid: String, gen: Int) async -> Bool {
    do {
      let result: JSON
      if let configID = options.modelConfigID {
        result = try await a.setConfigOption(sid, configID, id)
      } else {
        result = try await a.setModel(sid, id)
      }
      guard isLive(gen, a) else { return false }
      applyConfigOptions(result["configOptions"], fallbackModel: id)
      guard options.currentModel == id else {
        reportSetterError("model", OptionsError(
          "\(spec.name) reported “\(options.currentModel ?? "unknown")” after selecting “\(id)”."))
        return false
      }
      setThread(\.model, id)
      reconcileSavedSettings()
      return true
    } catch {
      guard isLive(gen, a) else { return false }
      currentModel = options.currentModel
      reportSetterError("model", error)
      return false
    }
  }

  /// The current model and settings are what a new session of this agent starts with.
  private func noteStartValues() {
    newSessionModel = options.currentModel
    newSessionSettings = Dictionary(options.settings.compactMap { s in s.current.map { (s.id, $0) } }) { a, _ in a }
  }

  /// From an agent that can say so without selecting each model.
  func listModelSettings() async -> [String: [SessionSetting]]? {
    guard let a = agent, isConnected else { return nil }
    let gen = generation
    let listed = await a.cursorModelSettings()
    return isLive(gen, a) ? listed : nil
  }

  /// Select each offered model in turn so `onOptionsChange` reports what each one has. Only for a
  /// session made for that, of an agent that keeps the choice to the session.
  func visitModels() async {
    guard let a = agent, let sid = sessionID, isConnected else { return }
    let gen = generation
    for id in options.models.map(\.id) where id != options.currentModel {
      let applied = await applyModel(id, agent: a, session: sid, gen: gen)
      guard isLive(gen, a) else { return }
      if applied { publishOptions(refreshCatalog: true) }
    }
  }

  // MARK: - Turns

  private var inReadOnlyMode: Bool {
    guard let id = options.currentMode, let mode = modes.first(where: { $0.id == id }) else { return false }
    return Self.isReadOnlyMode(mode)
  }

  private func pump() {
    guard !turnActive, connectTask == nil, let a = agent, let sid = sessionID, isConnected,
      !modeRestoreFailed, modeChanges == 0, !queue.isEmpty, steering == nil, !checkoutChanging(thread.cwd)
    else { return }
    // A read-only session prompts only while the agent reports a read-only mode.
    if preferReadOnlyMode && !inReadOnlyMode { return }
    let msg = queue.removeFirst()
    // A Retry's bubble already has the failed attempt's output under it.
    if !msg.isRetry { moveToEnd(msg.id) }
    turnActive = true
    promptSent = false
    turnDropped = false
    activeMessage = msg
    failedPrompt = nil
    turnStarted = Date()
    lastError = nil
    flushStream()
    reducer.breakMerge()
    setStatus(.working)
    let gen = generation
    // For a Retry too: its prompt may have reached only a session that is gone.
    let handoff = handoffSource(before: msg.id)
    Task {
      if self.turnStopped(gen, a) { return }
      do {
        if await self.filesGone(msg, gen, a) { return }
        guard let encoder = a.promptEncoder else { throw RPCConnection.Failure.notRunning }
        var context: AgentHandoff.Context?
        if let handoff {
          context = await self.handoffContext(handoff, for: a)
          if self.turnStopped(gen, a) { return }
        }
        // Its own block ahead of the user's. Replays strip it (`AgentHandoff.strip`), so
        // fingerprints cover only the user's blocks.
        let lead: [JSON] = context.map { [["type": "text", "text": .string($0.text + "\n\n")]] } ?? []
        let (request, digests, linked) = await self.prepare(msg, for: a) {
          encoder.encode(sid, blocks: lead + $0, item: msg.id)
        }
        if self.turnStopped(gen, a) { return }
        if case .remote(let device, _) = a.route, !linked.isEmpty {
          return self.refuseBeforeSend(msg, reason: Self.unsendable(linked, to: device.displayName))
        }
        // On disk before it is handed over: a crash from here leaves a row a later replay can
        // confirm, not one that says the agent never got it.
        if self.markDispatched(msg.id, true, digests: digests), let saved = self.itemsSaved {
          let written = await saved()
          if self.turnStopped(gen, a) { return }
          guard written else {
            self.refuseBeforeSend(msg, reason: "The transcript couldn't be saved.")
            return
          }
        }
        // A file can go while it is read or the mark is saved (a volume ejected): checked last, so
        // it is never sent as a dead link.
        if await self.filesGone(msg, gen, a) { return }
        // Queued on the writer in the same main-actor step that marks it sent, so a cancel is never
        // written ahead of the prompt.
        let sent = a.send(request)
        // Refused before anything was written: neither sent nor resent. `reply()` fails with the
        // reason.
        if sent.accepted {
          self.pendingSubmissions[msg.id]?.written = true
          self.promptSent = true
          let delivered = {
            self.activeMessage?.sent = true
            self.markWritten(msg.id)
            if msg.isRetry, msg.sent { self.noteResent(msg.id, digests: digests) }
            if let handoff { self.handoffDelivered(handoff.marker, context) }
          }
          // Until a device confirms it, the row stays marked as being handed over, so after a quit
          // the next launch asks the agent's history.
          if a.route == .local { delivered() } else { self.awaitingReceipt = (msg.id, delivered) }
        } else {
          self.markDispatched(msg.id, false)
        }
        let r = try await sent.reply()
        guard self.isLive(gen, a) else { return }
        self.turnEnded(r.stopReason)
      } catch {
        guard self.isLive(gen, a) else { return }
        self.turnActive = false
        self.promptSent = false
        let canContinue = error is RPCError && a.isRunning
        self.fail(error, fatal: !canContinue)
      }
    }
  }

  /// After a suspension before the prompt is written: true when the connection was replaced or a
  /// Stop dropped the turn (which ends it here).
  private func turnStopped(_ gen: Int, _ a: ACPAgent) -> Bool {
    guard isLive(gen, a) else { return true }
    guard turnDropped else { return false }
    turnEnded("cancelled")
    return true
  }

  /// True when the turn stops here: files are missing (see `refuseBeforeSend`), it was stopped, or
  /// the connection was replaced.
  private func filesGone(_ msg: QueuedMessage, _ gen: Int, _ a: ACPAgent) async -> Bool {
    let missing = await missingFiles(msg)
    if turnStopped(gen, a) { return true }
    guard !missing.isEmpty else { return false }
    let names = missing.map(\.name).joined(separator: ", ")
    refuseBeforeSend(msg, reason: "\(names) can't be found. Reconnect its volume, or remove it to send without it.")
    return true
  }

  /// The writer never took the prompt: return it with the queue in submission order. A Retry keeps
  /// its bubble and can be tried again.
  private func refuseBeforeSend(_ msg: QueuedMessage, reason: String) {
    markDispatched(msg.id, false)
    turnActive = false
    activeMessage = nil
    if turnStarted != nil { turnStarted = nil }
    let back = returnsPrompts && !msg.isRetry
    let note = "Not sent: " + reason + (back ? " Your message is back in the composer." : "")
    if msg.isRetry {
      dropQueue()
      var again = msg
      again.isRetry = false
      showError(note, retrying: thread.isHidden || thread.isSubagent ? nil : again)
    } else {
      dropQueue(first: msg)
      showError(note)
    }
    flushItems()
    setStatus(.error)
    onError?(thread, note)
  }

  private func turnEnded(_ stopReason: String) {
    flushStream()
    turnActive = false
    promptSent = false
    turnDropped = false
    activeMessage = nil
    if let started = turnStarted {
      turnStarted = nil
      recordWorked(Date().timeIntervalSince(started), since: started)
    }
    declinePermissions()
    // Foreground subagents end with their turn; background ones may keep going.
    stopSubagents(includeAsync: false)
    switch stopReason {
    case "end_turn": break
    case "cancelled": appendInfo("Cancelled.")
    case "max_tokens": appendInfo("Stopped: output token limit reached.")
    case "max_turn_requests":
      appendInfo("Stopped: too many model requests in one turn.")
    case "refusal": appendInfo("The agent refused to continue.")
    default: appendInfo("Stopped: \(stopReason).")
    }
    // Follow-ups hidden while it ran go below its reply, in queue order.
    if !belowAdoptedTurn.isEmpty {
      let below = Set(belowAdoptedTurn)
      belowAdoptedTurn = []
      items = items.filter { !below.contains($0.id) } + items.filter { below.contains($0.id) }
    }
    let waiting = followUps.map(\.id)
    if !waiting.isEmpty { moveToTail(waiting) }
    reducer.breakMerge()
    flushItems()
    // At turn boundaries, so session lists needn't watch streaming rows.
    if !thread.isHidden { updateThread { $0.remoteTurn = nil } }
    setStatus(.idle)
    onTurnEnd?(thread, stopReason)
    pump()
  }

  /// The turn's last reply is found by when it began: follow-ups queued meanwhile put bubbles after
  /// it. Edited in place, so a mirror gets one row, not a snapshot.
  private func recordWorked(_ seconds: TimeInterval, since started: Date) {
    guard seconds >= 1, let i = reducer.items.lastIndex(where: { $0.kind == .assistant }),
      reducer.items[i].date >= started
    else { return }
    editRow(at: i) { $0.worked = seconds }
  }

  /// The agent's history may now hold this turn twice under one bubble. The count lets a later
  /// `session/load` line up instead of appending the second attempt.
  private func noteResent(_ id: String, digests: [Data]?) {
    flushStream()
    guard let i = reducer.items.lastIndex(where: { $0.kind == .user && $0.id == id }) else { return }
    editRow(at: i) {
      $0.resent = ($0.resent ?? 0) + 1
      guard let digests else { return }
      let previous = $0.promptDigests ?? []
      $0.promptDigests = previous + digests.filter { !previous.contains($0) }
    }
  }

  /// What a `session/load` replay adds after the cache: turns continued in the agent's own TUI.
  package nonisolated static func replayTail(cache: [ChatItem], replay: [ChatItem]) -> [ChatItem] {
    replayAlignment(cache: cache, replay: replay).tail
  }

  /// How a `session/load` replay lines up with the cache: `tail` is what it adds after it, `sent`
  /// the rows shown as never sent that the agent did get.
  ///
  /// The cache is authoritative; turns line up by user-message text. An unsent row is not a turn,
  /// unless it was `dispatched` (its process died handing it over): then it is one exactly when the
  /// replay has it. A retried prompt (`resent`) takes one copy plus up to that many more.
  ///
  /// Every alignment of the whole cache is weighed: going turn by turn would let a retried
  /// "continue" swallow a later, real one. A replay prompt whose reply is found in its turn's
  /// cached replies, after the previous copy's, counts for the pairing; one whose reply isn't
  /// counts against; no reply on either side is neutral. Ties go to more confirmed dispatched rows,
  /// then to keeping more replay turns: a prompt shown twice beats a real turn hidden.
  package nonisolated static func replayAlignment(cache: [ChatItem], replay: [ChatItem])
    -> (tail: [ChatItem], sent: Set<String>) {
    if cache.isEmpty { return (replay, []) }
    func norm(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    func maybeSent(_ item: ChatItem) -> Bool { item.unsent == true && item.dispatched == true }
    let turnIndices = cache.indices.filter {
      cache[$0].kind == .user && cache[$0].awaitingSend != true && (cache[$0].unsent != true || maybeSent(cache[$0]))
    }
    let turns = turnIndices.map { cache[$0] }
    let required = turns.filter { !maybeSent($0) }
    let at = replay.indices.filter { replay[$0].kind == .user }
    let said = at.map { norm(replay[$0].text) }
    guard said.count > required.count else { return ([], []) }
    if turns.isEmpty { return (replay, []) }  // the cache held only notices
    func from(_ next: Int) -> [ChatItem] { next < at.count ? Array(replay[at[next]...]) : [] }
    let digests = turns.map { turn -> Set<Data>? in
      guard let files = turn.attachments, !files.isEmpty else { return nil }
      return Set(turn.promptDigests ?? PromptReplay.legacyDigests(turn, attachments: files))
    }
    let replayDigests = digests.contains { $0 != nil } ? at.map { PromptReplay.digest(replay[$0].text) } : []
    let captions = turns.map { norm($0.text) }
    func says(_ i: Int, _ j: Int) -> Bool {
      if let forms = digests[i] {
        if forms.contains(replayDigests[j]) { return true }
        // Some agents replay only the caption. It can anchor a delivered turn, but doesn't prove an
        // interrupted attachment was delivered.
        guard !maybeSent(turns[i]), !captions[i].isEmpty else { return false }
      }
      return captions[i] == said[j]
    }

    // The replies after a prompt, up to the next one, without whitespace.
    func replies(_ items: [ChatItem], after start: Int) -> String {
      var out = ""
      for item in items[(start + 1)...] {
        if item.kind == .user { break }
        if item.kind == .assistant {
          out.unicodeScalars.append(contentsOf: item.text.unicodeScalars.lazy.filter { !$0.properties.isWhitespace })
        }
      }
      return out
    }
    let cached = turnIndices.map { replies(cache, after: $0) }
    let replayed = at.map { replies(replay, after: $0) }
    /// The weight of `turn` taking replay prompt `prompt`, its reply looked for from `cursor` on; a
    /// match moves `cursor` past it.
    func weight(_ turn: Int, _ prompt: Int, _ cursor: inout String.Index) -> Int {
      let c = cached[turn], r = replayed[prompt]
      if c.isEmpty || r.isEmpty { return 0 }
      guard let found = c.range(of: r, range: cursor..<c.endIndex) else { return -1 }
      cursor = found.upperBound
      return 1
    }

    struct Path {
      var score = 0
      var sent: [String] = []
      /// The replay prompt a dispatched row took last, if no turn followed it.
      var lastDispatched: (prompt: Int, turn: Int)?
      func beats(_ other: Path) -> Bool { (score, sent.count) > (other.score, other.sent.count) }
    }
    // The best alignment of the first `i` turns ending before replay prompt `j`, for every
    // reachable `j` (rolled over `i`).
    var reached: [Int: Path] = [0: Path()]
    var unrecognizedAttachment: Int?
    for (i, turn) in turns.enumerated() {
      var next: [Int: Path] = [:]
      func offer(_ end: Int, _ path: Path) {
        if next[end].map({ path.beats($0) }) ?? true { next[end] = path }
      }
      if maybeSent(turn) {
        for (j, path) in reached {
          offer(j, path)  // never reached the agent
          guard j < said.count, says(i, j) else { continue }
          var taken = path
          taken.sent.append(turn.id)
          taken.lastDispatched = (j, i)
          offer(j + 1, taken)
        }
      } else {
        let extra = min(max(turn.resent ?? 0, 0), said.count)
        for (j, path) in reached where j < said.count {
          // Old caches lack the embedded bytes. For a required turn in its original position, the
          // recorded reply can corroborate the surviving blocks. Retry copies and interrupted sends
          // still need a prompt match.
          guard says(i, j) || (!cached[i].isEmpty && cached[i] == replayed[j]
            && PromptReplay.matchesLegacyEmbedded(turn, text: replay[at[j]].text)) else { continue }
          var cursor = cached[i].startIndex
          var taken = path
          taken.lastDispatched = nil
          taken.score += weight(i, j, &cursor)
          var end = j + 1
          var again = 0
          while true {
            offer(end, taken)
            guard again < extra, end < said.count, says(i, end) else { break }
            taken.score += weight(i, end, &cursor)
            end += 1
            again += 1
          }
        }
      }
      if next.isEmpty, digests[i] != nil, let j = reached.keys.min(), j < at.count,
        j > 0 || (!cached[i].isEmpty && cached[i] == replayed[j]) {
        // An overlap whose attachment can't be verified (an old embedded file). Keep that part
        // visible if no later cached turn aligns.
        unrecognizedAttachment = j
      }
      reached = next
      if reached.isEmpty { break }
    }
    guard let best = reached.min(by: { a, b in
      a.value.beats(b.value) || (!b.value.beats(a.value) && a.key < b.key)
    }) else {
      // Not the same history from the start: continue after the last cached turn, if the replay has
      // it.
      guard let last = turns.lastIndex(where: { !maybeSent($0) }) else { return (replay, []) }
      if let j = said.indices.last(where: { says(last, $0) }) { return (from(j + 1), []) }
      return (unrecognizedAttachment.map(from) ?? [], [])
    }
    // The last dispatched row reached the agent but its process died before the reply: the replay's
    // reply follows it.
    if let (prompt, turn) = best.value.lastDispatched, cached[turn].isEmpty {
      let start = at[prompt] + 1
      return (start < replay.count ? Array(replay[start...]) : [], Set(best.value.sent))
    }
    return (from(best.key), Set(best.value.sent))
  }

  /// `items` with the rows in `ids` shown as sent after all, and any "Not sent to the agent:" line
  /// left with nothing under it removed.
  package nonisolated static func confirmingSent(_ ids: Set<String>, in items: [ChatItem]) -> [ChatItem] {
    guard !ids.isEmpty else { return items }
    var out: [ChatItem] = []
    var header: ChatItem?
    for var item in items {
      if item.kind == .info, item.text == notSentHeader {
        header = item
        continue
      }
      if ids.contains(item.id) {
        item.unsent = nil
        item.dispatched = nil
      } else if item.unsent == true {
        if out.last?.unsent != true {
          out.append(header ?? ChatItem(id: "unsent-" + item.id, kind: .info, text: notSentHeader, date: item.date))
        }
        header = nil
      } else {
        header = nil
      }
      out.append(item)
    }
    return out
  }

  // MARK: - Incoming

  package func handleUpdate(_ sid: String, _ update: JSON) {
    if let mine = sessionID, !sid.isEmpty, sid != mine { return }
    onUpdate?(update)
    if replay != nil {
      for effect in replay!.apply(update) { apply(effect) }
    } else if let name = update["sessionUpdate"]?.string,
      let kind = TranscriptReducer.ContentUpdate(rawValue: name)
    {
      pendingUpdates.append((kind, update, Date()))
      guard streamTask == nil else { return }
      streamTask = Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(24))
        guard !Task.isCancelled else { return }
        self?.flushStream()
      }
    } else {
      for effect in reducer.apply(update) {
        if case .title = effect { flushStream() }  // the title depends on the first user row
        apply(effect)
      }
    }
  }

  package func flushStream() {
    guard !pendingUpdates.isEmpty else { return }
    streamTask?.cancel()
    streamTask = nil
    withMutation(keyPath: \.items) {
      var edited = Set<Int>()
      var changed = RowEdits()
      var rebuild = false
      let oldCount = rows.count
      for (kind, update, date) in pendingUpdates {
        switch reducer.apply(kind, update, now: date) {
        case .none: break
        case .row(let i) where i < oldCount:
          edited.insert(i)
          changed.formUnion(RowEdits(rows: [i]))
        case .tool(let i, let child) where i < oldCount:
          edited.insert(i)
          changed.formUnion(RowEdits(children: [i: child.map { [$0] } ?? []]))
        case .row, .tool: break  // appended, added below
        case .unknown: rebuild = true
        }
      }
      pendingUpdates.removeAll(keepingCapacity: true)
      let items = reducer.items
      // Row diffing assumes in-place edits + appends. Anything else re-syncs every row.
      if !rebuild, items.count >= oldCount,
        edited.allSatisfy({ rows[$0].id == items[$0].id }),
        oldCount == 0 || rows[oldCount - 1].id == items[oldCount - 1].id
      {
        for i in edited { updateRow(items[i], at: i) }
        if oldCount < items.count {
          rows.append(contentsOf: (oldCount..<items.count).map { i in
            // Spaced after the last row on screen, not a hidden queued follow-up.
            let row = TranscriptRow(items[i], previousKind: items[..<i].last { !isWaiting($0) }?.kind)
            indexSubagentRow(row, at: i)
            return row
          })
        }
        changed.formUnion(RowEdits(rows: IndexSet(integersIn: oldCount..<items.count)))
        if !changed.isEmpty { onRowEdits?(changed) }
      } else {
        rows = TranscriptRow.reconcile(rows, with: items)
        rebuildSubagentRows()
        onRowEdits?(nil)
      }
      publishSummary()
    }
    scheduleSave()
  }

  private func apply(_ e: SessionEffect) {
    switch e {
    case .mode(let m):
      options.currentMode = m
      if currentMode != m { currentMode = m }
      checkHandoffMode()
    case .configOptions(let o):
      applyConfigOptions(o)
      checkHandoffMode()
    case .commands(let c):
      if commands != c { commands = c }
    case .usage(let used, let size):
      if let used, contextUsed != used { contextUsed = used }
      if let size, contextSize != size { contextSize = size }
    case .rateLimits(let gauges):
      // The account signed in on another device can be a different one.
      if route == .local { for g in gauges { UsageHub.shared.report(agent: spec.id, gauge: g) } }
    case .title(let t):
      // Never replace a title the user typed.
      let title = Self.title(from: t)
      let auto = items.first { $0.kind == .user }.map { Self.title(from: $0.text) }
      if title != thread.title, thread.title == "New thread" || thread.title == auto {
        updateThread { $0.title = title }
      }
    }
  }

  /// Some adapters publish a mode change mid-turn. A disposable read-only helper must stop as soon
  /// as it reports an editing mode.
  private func checkHandoffMode() {
    if isHandoffSummarizer, turnActive, !inReadOnlyMode {
      fail(OptionsError("The summarizer left read-only mode before finishing."), fatal: true)
    }
  }

  /// Missing or non-string kinds become `"unknown"`, so ambiguous options are never mistaken for
  /// one-time approvals.
  nonisolated package static func parsePermissionOptions(from params: JSON) -> [PermissionOption] {
    (params["options"]?.array ?? []).compactMap { o in
      guard let oid = o["optionId"]?.string else { return nil }
      let rawKind = o["kind"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
      let kind = (rawKind?.isEmpty == false) ? rawKind! : "unknown"
      return PermissionOption(id: oid, name: o["name"]?.string ?? oid, kind: kind)
    }
  }

  package func handlePermission(_ id: RPCID, _ params: JSON) {
    var tool: ToolInfo?
    if var call = params["toolCall"], call["toolCallId"] != nil {
      tool = TranscriptReducer.tool(from: call)
      // This may be the first we hear of the tool call.
      if case .object(var o) = call {
        o["sessionUpdate"] = "tool_call_update"
        call = .object(o)
        pendingUpdates.append((.toolUpdate, call, Date()))
      }
    }
    // The prompt's tool row must exist before the prompt shows.
    flushStream()
    let opts = Self.parsePermissionOptions(from: params)
    // A restrictive mode blocks blanket auto-approval. Walrus's own bridge tools stay approved in
    // the user's threads, but not for a restricted subagent, which could spawn an unrestricted one.
    let bridgeTool = autoApproveWalrusTools && Self.isWalrusBridgePermission(tool: tool, params: params)
    if (autoApprovePermissions && !hasRestrictiveMode)
      || (bridgeTool && !(thread.isSubagent && hasRestrictiveMode)),
      let pick = opts.first(where: { $0.kind == "allow_always" })
        ?? opts.first(where: { $0.kind == "allow_once" })
        ?? opts.first(where: { $0.kind.hasPrefix("allow") })
    {
      agent?.respondPermission(id, optionID: pick.id)
      flushItems()
      return
    }
    // Not the adapter's request id (kept for the reply): that starts over after a reconnect, where
    // an answer still held for an old prompt would match a new one.
    let prompt = PermissionPrompt(id: UUID().uuidString, tool: tool, options: opts)
    if approvesAll, let pick = Self.approveAllOption(for: prompt) {
      agent?.respondPermission(id, optionID: pick.id)
      flushItems()
      return
    }
    permissions.append((id, prompt))
    flushItems()
    guard permission == nil else { return }  // queued behind the visible prompt
    permission = prompt
    setStatus(.needsInput)
    onNeedsInput?(thread)
  }

  private func handleExit(_ status: Int32, _ tail: [String]) {
    // Invalidates the in-flight prompt/connect/setters, so this is the one error report.
    let active = activeMessage
    let wasConnected = isConnected
    resetConnection()
    let failed = holdForRetry(active, clearingQueue: true)
    var msg = exitMessage(status, tail)
    if case .remote(let device, _) = route {
      msg = RemoteError.explain(status: status, stderr: tail, device: device).message
      if wasConnected, !msg.contains("another Walrus") { msg += "\nYour next message reconnects and picks up the conversation." }
    }
    showError(msg, retrying: failed)
    flushItems()
    setStatus(.error)
    onError?(thread, msg)
  }

  // MARK: - Helpers

  /// One wording, whichever path notices the exit first.
  private func exitMessage(_ status: Int32, _ tail: [String]) -> String {
    let t = tail.suffix(6).joined(separator: "\n")
    return "\(spec.name) exited unexpectedly (status \(status))." + (t.isEmpty ? "" : "\n" + t)
  }

  private func applyConfigOptions(_ o: JSON?, fallbackModel: String? = nil) {
    guard o?.array != nil || fallbackModel != nil else { return }
    let previousModes = options.modes
    let previousModel = options.currentModel
    if let fallbackModel { options.currentModel = fallbackModel }
    options.apply(configOptions: o)
    // Cursor saves each change as the user's default, so the next session starts with it.
    if ACPAgent.isCursor(spec) { noteStartValues() }
    publishOptions(refreshCatalog: options.modes != previousModes || options.currentModel != previousModel
      || ACPAgent.isCursor(spec))
  }

  /// Before any subagent narrowing.
  public var advertisedModes: [SessionChoice] { Self.presentedModes(options.modes) }

  private func publishOptions(refreshCatalog: Bool = false) {
    var changed = false
    let all = Self.presentedModes(options.modes)
    let offered = preferReadOnlyMode ? all : Self.offeredModes(all, subagent: thread.isSubagent)
    if modes != offered { modes = offered; changed = true }
    if let m = options.currentMode, currentMode != m { currentMode = m }
    if models != options.models { models = options.models; changed = true }
    if currentModel != options.currentModel { currentModel = options.currentModel }
    if settings != options.settings { settings = options.settings; changed = true }
    // A new connection, a hidden mode, or the same effort list on a different model can supersede
    // the catalog with the displayed choices unchanged.
    if changed || refreshCatalog { onOptionsChange?(self) }
  }

  private func fail(_ error: Error, fatal: Bool) {
    var msg = explainingSignIn(errorText(error))
    let tail = agent?.stderrTail ?? []
    if case RPCConnection.Failure.exited(let status, let stderr) = error {
      msg = explainingSignIn(exitMessage(status, stderr))  // includes stderr
    } else if !tail.isEmpty, !(error is RemoteError) {
      msg += "\n" + tail.suffix(5).joined(separator: "\n")
    }
    declinePermissions()
    let active = activeMessage
    activeMessage = nil
    if turnStarted != nil { turnStarted = nil }
    if !fatal {
      clearRemoteTurn()
      // As when a turn ends: a foreground subagent went with it.
      flushStream()
      stopSubagents(includeAsync: false)
    }
    if fatal {
      let a = agent
      resetConnection()
      if isHandoffSummarizer { a?.terminateNow(grace: 0.1) } else { a?.stop() }
    }
    // What waited was written for this turn's result, and would mostly fail the same way (a usage
    // limit, an expired sign-in): it goes back as after a crash. A subagent's parent decides.
    let givesBack = !fatal && !thread.isSubagent && !thread.isHidden
    if givesBack {
      cancels += 1
      if active == nil { dropQueue() }  // an adopted turn, whose prompt isn't held here
    }
    let failed = holdForRetry(active, clearingQueue: fatal || givesBack)
    showError(msg, retrying: failed)
    flushItems()
    setStatus(.error)
    onError?(thread, msg)
    if !fatal { pump() }
  }

  /// With a refusal, as a turn ends or stops.
  private func declinePermissions() {
    for p in permissions { agent?.respondPermission(p.id, optionID: nil) }
    permissions.removeAll()
    permission = nil
  }

  /// `failed` is the interrupted prompt Retry would resend, offered under this error row.
  private func showError(_ msg: String, retrying failed: QueuedMessage? = nil) {
    let item = ChatItem(kind: .error, text: msg)
    lastError = msg
    appendItem(item)
    if let failed {
      failedPrompt = failed
      retryItemID = item.id
    }
  }

  /// Releases prompts held by a failed restore, once the agent accepted a mode. Returns whether any
  /// were.
  @discardableResult
  private func clearModeRestoreFailure() -> Bool {
    guard modeRestoreFailed else { return false }
    modeRestoreFailed = false
    lastError = nil
    if status == .error { setStatus(.idle) }
    return true
  }

  package static func unsendable(_ names: [String], to device: String) -> String {
    "\(names.joined(separator: ", ")) can't be sent to \(device). Only images and text files go with a message to another device."
  }

  private func reportSetterError(_ what: String, _ error: Error) {
    showError("Couldn't change \(what): \(errorText(error))")
    flushItems()
  }

  /// Adds what to do when an agent on a device isn't signed in there.
  private func explainingSignIn(_ message: String) -> String {
    guard case .remote(let device, _) = route,
      message.range(of: #"auth[a-z_ ]*(required|failed|error)|not (logged|signed) in|log ?in|unauthorized|api key"#,
        options: [.regularExpression, .caseInsensitive]) != nil
    else { return message }
    let cli = CommandLine.split(spec.tuiCommand ?? spec.id).first ?? spec.id
    let login = (device.port.map { "-p \($0) " } ?? "") + device.destination
    return message + "\n\(spec.name) may not be signed in on \(device.displayName). In Terminal, run: ssh -t \(login) \(cli)\nSign in there, then try again."
  }

  private func appendInfo(_ text: String) { appendItem(ChatItem(kind: .info, text: text)) }

  private func appendItem(_ item: ChatItem) {
    flushStream()
    withMutation(keyPath: \.items) {
      appendRow(item)
      // A queued follow-up isn't where the turn's output ends.
      if !isWaiting(item) { reducer.breakMerge() }
      publishSummary()
    }
    onRowEdits?(RowEdits(rows: [rows.count - 1]))
  }

  /// Keeps row identities and avoids rescanning the whole transcript on each token batch.
  func applyHostedRows(_ change: SessionChange) {
    if change.full {
      items = (0..<change.count).compactMap { change.edits[$0] }
      return
    }
    guard !change.edits.isEmpty else { return }
    withMutation(keyPath: \.items) {
      for (i, item) in change.edits.sorted(by: { $0.key < $1.key }) {
        if i < rows.count {
          reducer.replacePresentationItem(item, at: i)
          updateRow(item, at: i)
        } else if i == rows.count {
          appendRow(item)
        }
      }
      publishSummary()
    }
  }

  private func isWaiting(_ item: ChatItem) -> Bool { item.kind == .user && reducer.waitingIDs.contains(item.id) }

  /// Callers wrap this in `withMutation(keyPath: \.items)`.
  private func appendRow(_ item: ChatItem) {
    // Spaced after the last row on screen, not a hidden queued follow-up.
    let row = TranscriptRow(item, previousKind: reducer.items.last { !isWaiting($0) }?.kind)
    indexSubagentRow(row, at: rows.count)
    rows.append(row)
    reducer.append(item)
  }

  /// Test entry to the mirror path.
  package func applyHostedRows(from source: ThreadSession, changedRows: IndexSet?) {
    applyHostedRows(SessionChange(source, changedRows: changedRows))
  }

  private func publishSummary() {
    summaryDraft.refreshTail(reducer.items, lastUserIndex: lastUserIndex, lastToolIndex: lastToolIndex)
    if summaryDraft != summary { summary = summaryDraft }
  }

  private func setStatus(_ s: ThreadStatus) {
    if status != s { status = s }
  }

  /// A save rewrites the whole transcript, so a long one is saved less often while it streams: about
  /// a twentieth of the time goes on it. Capped, since a crash loses what was streamed since.
  package nonisolated static func saveDelay(cost: TimeInterval) -> TimeInterval { min(15, max(1, cost * 20)) }

  private func scheduleSave() {
    guard saveTask == nil else { return }
    let delay = Self.saveDelay(cost: saveCost?() ?? 0)
    saveTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard let self, !Task.isCancelled else { return }
      self.saveTask = nil
      self.onItemsChange?(self.items)
    }
  }

  private func flushItems() {
    flushStream()
    saveTask?.cancel()
    saveTask = nil
    onItemsChange?(items)
  }

  /// Deliberately few synonyms: one agent's "plan" doesn't enforce another's "read-only", and a
  /// match that would change `isRestrictiveMode` (which drives auto-approval) is refused. Only the
  /// generic `auto` and `full-access` resolve to the agent's own (Codex: `agent`,
  /// `agent-full-access`).
  nonisolated public static func matchMode(_ requested: String, in modes: [SessionChoice]) -> String? {
    if let id = matchChoice(requested, in: modes) {
      return isRestrictiveMode(id) == isRestrictiveMode(requested) ? id : nil
    }
    let want = norm(requested)
    if autoModeAliases.contains(want) { return preferredAutoModeID(in: modes) }
    if fullAccessModeAliases.contains(want) { return fullAccessModeID(in: modes) }
    return nil
  }

  /// A generic "auto" for an agent with no modes (Grok), which already runs as its default.
  /// Full-access has nothing to map to.
  nonisolated static func isDefaultAutoRequest(_ requested: String, modes: [SessionChoice]) -> Bool {
    modes.isEmpty && autoModeAliases.contains(norm(requested))
  }

  nonisolated static let autoModeAliases: Set<String> = ["auto", "automode", "autoreview", "approveforme"]
  nonisolated static let fullAccessModeAliases: Set<String> = [
    "fullaccess", "bypass", "bypasspermissions", "yolo", "dangerouslyskippermissions", "nopermissions",
  ]

  /// Ignores case and punctuation, so "Accept Edits" and "accept-edits" compare equal.
  private nonisolated static func norm(_ s: String) -> String {
    s.lowercased().filter { $0.isLetter || $0.isNumber }
  }

  /// Exact id first, then id or name ignoring case and punctuation.
  public nonisolated static func matchChoice(_ requested: String, in choices: [SessionChoice]) -> String? {
    if let exact = choices.first(where: { $0.id == requested }) { return exact.id }
    let want = norm(requested)
    guard !want.isEmpty else { return nil }
    return choices.first { norm($0.id) == want || norm($0.name) == want }?.id
  }

  /// `matchChoice`, also finding a Cursor model saved with settings in its id
  /// (`grok-4.7[effort=high,fast=true]`, now `grok-4.7`).
  public nonisolated static func matchModel(_ requested: String, in models: [SessionChoice]) -> String? {
    matchChoice(requested, in: models) ?? modelWithoutParameters(requested).flatMap { matchChoice($0, in: models) }
  }

  /// `id` without a trailing `[key=value,…]` or `[]`; nil when it has none. Claude's `opus[1m]` is
  /// a different model, so it is left alone.
  nonisolated static func modelWithoutParameters(_ id: String) -> String? {
    guard id.hasSuffix("]"), let open = id.lastIndex(of: "["), open != id.startIndex,
      id[open...].contains("=") || id[open...] == "[]"
    else { return nil }
    return String(id[..<open])
  }

  /// The settings in such an id: `["effort": "high", "fast": "true"]`.
  nonisolated static func modelParameters(_ id: String) -> [String: String] {
    guard let bare = modelWithoutParameters(id) else { return [:] }
    let pairs = id.dropFirst(bare.count + 1).dropLast().split(separator: ",").compactMap { part -> (String, String)? in
      let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
      return kv.count == 2 ? (kv[0], kv[1]) : nil
    }
    return Dictionary(pairs) { a, _ in a }
  }

  /// By id, name or category. `"effort"` (`"reasoning"`, `"thinking"`) names the `thought_level`
  /// option, which agents id differently (claude `effort`, codex `reasoning_effort`, agy
  /// `thought_level`).
  public nonisolated static func matchSetting(_ key: String, in settings: [SessionSetting]) -> SessionSetting? {
    let want = norm(key)
    guard !want.isEmpty else { return nil }
    return settings.first { norm($0.id) == want || norm($0.name) == want }
      ?? settings.first { $0.category.map(norm) == want }
      // Not an on/off "Thinking" (Cursor), which has no levels.
      ?? (isEffortKey(key) ? settings.first { $0.category == "thought_level" && !$0.isToggle } : nil)
  }

  /// Names callers use for the reasoning-effort option across agents.
  nonisolated static func isEffortKey(_ key: String) -> Bool {
    ["effort", "reasoningeffort", "reasoning", "thinking", "thoughtlevel"].contains(norm(key))
  }

  /// With the value: an on/off "thinking" is Cursor's Thinking, not a level.
  nonisolated static func namesEffort(_ key: String, value: String?) -> Bool {
    isEffortKey(key) && !["true", "false", "on", "off"].contains(value?.lowercased())
  }

  nonisolated static func unavailable(_ what: String, _ requested: String, offered: [SessionChoice]) -> String {
    let list = offered.map(\.id).joined(separator: ", ")
    return offered.isEmpty
      ? "This agent doesn't offer a \(what.lowercased()) choice (asked for “\(requested)”)."
      : "\(what) “\(requested)” isn't available; offered: \(list)."
  }

  nonisolated static func unknownSetting(_ key: String, in settings: [SessionSetting]) -> String {
    let list = settings.map(\.id).joined(separator: ", ")
    return settings.isEmpty
      ? "This agent doesn't offer a “\(key)” setting."
      : "This agent doesn't offer a “\(key)” setting; it offers: \(list)."
  }

  /// Modes that shouldn't run with subagent permission auto-approval.
  nonisolated public static func isRestrictiveMode(_ mode: String?) -> Bool {
    guard let m = mode?.lowercased() else { return false }
    return m.contains("read") || m == "plan" || m == "default" || m.contains("manual")
  }

  /// Claude and agy `auto`, Codex `agent` ("Approve for me"). Falls back to accept-edits for other
  /// agents; nil keeps the agent's default.
  nonisolated public static func preferredAutoModeID(in modes: [SessionChoice]) -> String? {
    func labels(_ mode: SessionChoice) -> [String] { [mode.id, mode.name].map(norm) }
    let eligible = modes.filter { mode in
      !isRestrictiveMode(mode.id) && !isRestrictiveMode(mode.name)
        && !labels(mode).contains { $0.contains("bypass") || $0.contains("fullaccess") }
    }
    return eligible.first { $0.id.lowercased() == "auto" }?.id
      ?? eligible.first { $0.id.lowercased() == "agent" }?.id
      ?? eligible.first { labels($0).contains { $0.contains("auto") } }?.id
      ?? eligible.first { labels($0).contains { $0.contains("acceptedits") } }?.id
  }

  /// Skips permission prompts entirely (Claude `bypassPermissions`, Codex `agent-full-access`). Nil
  /// when the agent has none (agy).
  nonisolated public static func fullAccessModeID(in modes: [SessionChoice]) -> String? {
    modes.first { mode in
      [mode.id, mode.name].map(norm).contains { l in
        l.contains("bypass") || l.contains("fullaccess") || l.contains("yolo") || l.contains("dangerous")
      }
    }?.id
  }

  /// codex-acp's preset names differ from Codex's own `/permissions` menu ("Auto review" is
  /// "Approve for me"). Show the CLI's names and order; ids are unchanged.
  nonisolated static let codexModeLabels: [(id: String, name: String)] = [
    ("workspace-write", "Ask for approval"), ("agent", "Approve for me"),
    ("agent-full-access", "Full Access"), ("read-only", "Read Only"),
  ]

  nonisolated public static func presentedModes(_ modes: [SessionChoice]) -> [SessionChoice] {
    let ids = Set(modes.map(\.id))
    guard ["workspace-write", "agent", "agent-full-access"].allSatisfy(ids.contains) else { return modes }
    let order = codexModeLabels.map(\.id)
    let relabeled = modes.map { mode -> SessionChoice in
      guard let label = codexModeLabels.first(where: { $0.id == mode.id }) else { return mode }
      return SessionChoice(id: mode.id, name: label.name, detail: mode.detail)
    }
    return relabeled.sorted {
      (order.firstIndex(of: $0.id) ?? order.count) < (order.firstIndex(of: $1.id) ?? order.count)
    }
  }

  /// Subagents run unattended, so they get only the agent's auto mode (with the background
  /// reviewer) and its full-access mode; an orchestrator that wants read-only says so in the
  /// prompt.
  nonisolated public static func offeredModes(_ modes: [SessionChoice], subagent: Bool) -> [SessionChoice] {
    guard subagent else { return modes }
    let keep = Set([preferredAutoModeID(in: modes), fullAccessModeID(in: modes)].compactMap { $0 })
    return modes.filter { keep.contains($0.id) }
  }

  /// Matched exactly by id or name: loose matching would accept "Plan and execute".
  nonisolated public static func isReadOnlyMode(_ mode: SessionChoice) -> Bool {
    let known: Set<String> = ["plan", "planmode", "readonly", "readonlymode"]
    return [mode.id, mode.name].contains { known.contains(norm($0)) }
  }

  nonisolated public static func preferredReadOnlyModeID(in modes: [SessionChoice]) -> String? {
    let safe = modes.filter(isReadOnlyMode)
    return safe.first { $0.id.lowercased() == "plan" }?.id ?? safe.first?.id
  }

  /// True when a permission request is for Walrus's own cross-agent MCP bridge tools.
  public static func isWalrusBridgePermission(tool: ToolInfo?, params: JSON) -> Bool {
    let candidates = [
      tool?.title,
      params["toolCall"]?["name"]?.string,
      params["toolCall"]?["title"]?.string,
      params["toolCall"]?["_meta"]?["claudeCode"]?["toolName"]?.string,
    ].compactMap { $0?.lowercased() }
    // Cursor's shape is matched only on MCP-like calls (kind "other" or none), never a shell / edit
    // / fetch request with a similar title.
    let kind = (tool?.kind ?? params["toolCall"]?["kind"]?.string)?.lowercased()
    let mcpKind = kind == nil || kind == "other"
    return candidates.contains { s in
      s.contains("mcp__walrus__") || s.contains("mcp_walrus_") || s.contains("mcp.walrus.")
        || s.hasPrefix("walrus:") || (mcpKind && isCursorWalrusTool(s))
    }
  }

  /// Cursor titles MCP calls `<server>-<tool>: <tool>`. Only Walrus's own tool names count, so a
  /// shell command like `walrus-tests` isn't approved.
  nonisolated static func isCursorWalrusTool(_ title: String) -> Bool {
    guard title.hasPrefix("walrus-") else { return false }
    let parts = title.dropFirst("walrus-".count).components(separatedBy: ": ")
    return parts.count == 2 && parts[0] == parts[1] && walrusToolNames.contains(parts[0])
  }

  nonisolated static let walrusToolNames: Set<String> = Set([
    "list_agents", "spawn_agent", "send_to_agent", "wait_agents", "agent_status", "cancel_agent",
    "set_agent_options", "finish_agent_worktree",
  ] + BrowserTools.names)
}
