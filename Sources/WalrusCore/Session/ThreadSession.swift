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

  /// Rows for `items`, reusing `old` rows whose identity (id + previous kind) still
  /// matches so only rows whose item actually changed invalidate their observers.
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
/// CONTRACT (UI depends on this public surface; keep it stable, add freely):
/// - `items` is the transcript, already reduced (chunks merged, tool calls updated in place).
/// - `status` drives the sidebar dot.
/// - `permission` is the visible (oldest) pending permission prompt; answer it with
///   `respond(optionID:)` or `respond(promptID:optionID:)`.
/// - `modes` / `models` / `settings` are what the agent advertised; `set*` change them.
///   `currentMode` / `currentModel` show the value the agent confirmed (a failed
///   change reverts the picker).
/// - `onThreadChange` fires when ThreadInfo should be persisted (session id, title, model…).
/// - `onItemsChange` fires after each turn and (debounced ~1s) while streaming, so the
///   transcript can be cached.
@MainActor
@Observable
public class ThreadSession {
  public internal(set) var thread: ThreadInfo
  /// Launch spec. Changes via `updateSpec` take effect on the next connect.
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
  /// Counts and previews for cards and headers. Unlike `items`, it changes only when one of
  /// them does, not on every streaming flush.
  public private(set) var summary = TranscriptSummary()
  public var status: ThreadStatus = .idle
  public var permission: PermissionPrompt?
  public var lastError: String?
  /// Shown beside a prompt restored by the host until the next send. A queued follow-up
  /// can be refused while its preceding turn is still running or waiting for permission.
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

  /// True once an agent session exists (created or loaded) and the process is alive.
  public internal(set) var isConnected = false
  /// Messages sent while connecting / mid-turn, waiting to be sent.
  /// A Retry attempt waiting to go out is not one of them: its bubble is history, not a
  /// follow-up that can be edited or removed.
  public var queued: [String] {
    _ = queueRevision
    return queue.filter { !$0.isRetry }.map(\.text)
  }
  @ObservationIgnored private var queue: [QueuedMessage] = [] {
    didSet {
      queueRevision += 1
      reducer.waitingIDs = Set(queue.lazy.filter { !$0.isRetry }.map(\.id))
    }
  }
  /// Bumps with `queue` so observers of `queued` update.
  private var queueRevision = 0
  private struct QueuedMessage {
    /// The id of this prompt's bubble in the transcript.
    var id: String
    var text: String
    var attachments: [Attachment]
    /// A Retry attempt. Its bubble already has the failed attempt's output under it, so
    /// dropping the attempt never removes the bubble or hands the text back.
    var isRetry = false
    /// The prompt was written to the agent, which may have recorded the turn.
    var sent = false

    /// As it goes back to the composer. The bubble's id names the return: a bubble leaves
    /// the transcript once, so the window can tell a repeat delivery from a new prompt.
    var returned: ReturnedPrompt { ReturnedPrompt(id: id, text: text, attachments: attachments) }
  }
  /// Whether a prompt is waiting to go out: a queued follow-up, or a Retry attempt held
  /// for a reconnect or a mode choice (which `queued` leaves out). A session that has one
  /// is not idle, whatever its status says.
  public var hasPendingPrompts: Bool {
    _ = queueRevision
    return !queue.isEmpty || steering != nil
  }
  /// One id per `queued` entry, for removing or editing it. Nil when the queue can only be
  /// shown: a session host from before queue editing, or a subagent, whose parent may be
  /// waiting on the very prompt a removal would take away.
  public var queuedIDs: [String]? {
    _ = queueRevision
    return thread.isSubagent ? nil : queue.filter { !$0.isRetry }.map(\.id)
  }
  /// The `queuedIDs` that "Send now" can steer into the running turn (`steerQueued`): all
  /// of them once the turn's own prompt is written to an agent that takes
  /// `_session/steering`; none otherwise, or while one steer is still on its way.
  public var steerableIDs: [String] {
    _ = queueRevision
    guard steeringSupported, steering == nil, turnActive, promptSent, !thread.isSubagent, !thread.isHidden
    else { return [] }
    return queue.filter { !$0.isRetry }.map(\.id)
  }
  /// Rows the transcript leaves out: follow-ups waiting behind the running turn, shown in
  /// the composer's queued bar instead. Each moves to where the agent reads it when it is
  /// handed over (`moveToEnd`), and any still waiting when the turn ends move below its
  /// reply (`turnEnded`). Only while a turn runs, so a prompt sent while connecting shows
  /// at once; never a Retry or a prompt held after a failure, which aren't in the queue.
  public var hiddenQueuedIDs: Set<String> {
    guard turnStarted != nil, let ids = queuedIDs, !ids.isEmpty else { return [] }
    return Set(ids)
  }
  /// The connected agent takes `_session/steering` (`ACPAgent.supportsSteering`).
  public private(set) var steeringSupported = false
  /// The follow-up being steered into the running turn. Out of the queue but not yet known
  /// to be the agent's: a Stop or a lost connection before it is written puts it back
  /// with the queue (`dropQueue`, `resetConnection`).
  private var steering: QueuedMessage?
  /// `steering` is on the writer, so the agent may have it whatever happens next.
  @ObservationIgnored private var steerWritten = false
  /// Bumped by every Stop this process applies (`cancelTurn`), including one the session
  /// host applies for its window, which doesn't touch `stopCount` here. A steer handed back
  /// after one is returned rather than run.
  @ObservationIgnored private var cancels = 0

  /// Prompts the agent never received (Stop, a crash, "edit" on a queued row) come back
  /// through here for the composer, after their bubbles have left the transcript.
  @ObservationIgnored public var onPromptsReturned: ((ThreadInfo, [ReturnedPrompt]) -> Void)?
  /// Off for a window that can't take prompts back (an older GUI on this host): the queue
  /// is then dropped the way it always was, bubbles kept.
  @ObservationIgnored package var returnsUnsentPrompts = true
  /// With nothing to take prompts back (the session host stopping with no window): a
  /// dropped queue stays in the transcript, but marked as never sent (`putBack`).
  @ObservationIgnored package var marksUnsentPrompts = false
  /// The window saved these returned prompts in a draft. A session host keeps a return
  /// until it hears so; `confirmed` runs once it has, and the ids need not be remembered
  /// any longer. In-process there is nobody to tell, but the transcript without their
  /// bubbles goes to `onItemsChange` first: until that is on disk the ids are what lets a
  /// relaunch after a crash drop the bubbles the draft already holds (see
  /// `ReturnedPrompt.withoutReturned`), so the caller confirms only after it is written.
  public func returnsSaved(_ ids: [String], confirmed: @escaping @MainActor () -> Void) {
    flushItems()
    confirmed()
  }
  /// The window could not save these returned prompts with their draft (the write failed
  /// or would not keep them whole). In-process, their bubbles must not stay out of the
  /// transcript on that account: they go back in, marked unsent, so a crash finds a copy
  /// there (and a relaunch that finds the draft saved after all drops it again, see
  /// `ReturnedPrompt.withoutReturned`). A session host keeps them and offers them again.
  public func returnsNotSaved(_ prompts: [ReturnedPrompt]) { putBack(prompts) }
  /// Permission prompt ids are unique to one prompt (see `PermissionPrompt.id`), so an
  /// answer held outside the session, such as a notification banner's, is safe to deliver
  /// late. False only for a session host from before that.
  public var hasUniquePromptIDs: Bool { true }
  /// Whether whatever runs this session lists `feature`. An in-process session is this
  /// build, which has them all.
  package func hostLists(_ feature: SessionHostFeature) -> Bool { true }
  /// Nobody reads a subagent's or a hidden helper's composer, so theirs are dropped as before.
  private var returnsPrompts: Bool { returnsUnsentPrompts && !thread.isSubagent && !thread.isHidden }
  /// The prompt of the turn in flight (written to the agent or not yet).
  @ObservationIgnored private var activeMessage: QueuedMessage?
  /// The prompt of a turn that started but was provably never written to the agent (its
  /// attachments were still being prepared).
  private var unsentActive: QueuedMessage? { turnActive && !promptSent ? activeMessage : nil }
  /// The prompt handed to a device's link that the device hasn't confirmed, and what to note
  /// when it does. Always nil for an agent here, whose pipe is delivery enough.
  @ObservationIgnored private var awaitingReceipt: (id: String, delivered: () -> Void)?
  @ObservationIgnored private var steerReceived = false
  /// The agent on a device was told to end while it couldn't be reached. `thread.remoteTurn`
  /// stays, in case the turn is found running after all, but nobody has to wait for it.
  @ObservationIgnored package private(set) var endRequested = false
  /// The prompt a failure interrupted, kept for `retry()`. Its bubble stays in the transcript.
  @ObservationIgnored private var failedPrompt: QueuedMessage?
  /// The error row `retry()` answers: the view offers Retry under it while it is the last
  /// row. Nil when there is nothing to resend, and always nil from an older session host.
  public internal(set) var retryItemID: String?
  /// When the turn in flight started, for the elapsed time beside "Working…".
  public var turnStarted: Date?
  /// Agent-reported name/version from `initialize`, e.g. "@agentclientprotocol/claude-agent-acp 0.113.0".
  public internal(set) var agentVersion: String?
  /// Set while the agent's ACP adapter is being installed before first launch.
  /// Shown in the empty state rather than the transcript so a fresh thread
  /// still opens on the agent's welcome screen.
  public internal(set) var installingAdapter = false
  /// Tests can exercise a missing adapter through connect without installing into the user's folder.
  @ObservationIgnored package var adapterInstallDir = Paths.adaptersDir
  /// True when re-applying the saved mode failed after (re)connecting: queued
  /// messages are held (so they can't run in a less restrictive mode) until the
  /// user picks a mode that the agent accepts.
  public internal(set) var modeRestoreFailed = false
  /// The connection to the thread's device is down and being made again. The agent works on.
  public internal(set) var isOffline = false
  /// Snapshots only.
  public func previewOffline(_ offline: Bool) { isOffline = offline }
  /// A subagent's requested model / config option wasn't available on connect,
  /// so its queued task was dropped and reported (see `reapplyPreferences`).
  @ObservationIgnored private var preferencesFailed = false

  /// The conversation is continued in the agent's own TUI. While set, the agent
  /// isn't started here (send() just explains); `resumeHere()` clears it and the
  /// next connect reloads the session.
  public var handedOff: Bool {
    get { thread.terminalHandoff == true }
    set {
      guard newValue != handedOff else { return }
      if newValue { shutdown() }
      updateThread { $0.terminalHandoff = newValue ? true : nil }
    }
  }

  @ObservationIgnored public var onThreadChange: ((ThreadInfo) -> Void)?
  /// Exact row edits for the GUI mirror. A wholesale replay or reorder requires a full snapshot.
  @ObservationIgnored var onRowEdits: ((IndexSet?) -> Void)?
  @ObservationIgnored public var onItemsChange: (([ChatItem]) -> Void)?
  @ObservationIgnored public var onTurnEnd: ((ThreadInfo, String?) -> Void)?  // stopReason
  /// Fires when a (new) permission prompt becomes the visible one.
  @ObservationIgnored public var onNeedsInput: ((ThreadInfo) -> Void)?
  /// A connection or turn failed. Observers see its error before the next queued turn starts.
  @ObservationIgnored public var onError: ((ThreadInfo, String) -> Void)?
  /// Every raw `session/update` payload (debugging, acp-smoke).
  @ObservationIgnored public var onUpdate: ((JSON) -> Void)?
  /// Raw JSON-RPC lines (`true` = from agent). Set before connecting.
  @ObservationIgnored public var onTrace: ((Bool, String) -> Void)?
  /// Fires when the advertised modes / models / settings change (e.g. on connect),
  /// so the subagent tools can tell callers what each agent offers.
  @ObservationIgnored public var onOptionsChange: ((ThreadSession) -> Void)?
  /// Setting values the agent gave this thread's session when it was created, before any saved
  /// pick was applied: what a new chat starts with. Empty for a restored session, which
  /// reports the thread's own values.
  @ObservationIgnored public internal(set) var newSessionSettings: [String: String] = [:]
  /// The model that session started on, likewise; nil for a restored one.
  @ObservationIgnored public internal(set) var newSessionModel: String?
  /// Fires when `cancel()` is invoked on this session.
  @ObservationIgnored public var onCancel: (() -> Void)?
  @ObservationIgnored package var projectSkills: (store: SkillStore, project: Project)?
  package internal(set) var mcpLaunch: MCPLaunch?
  var mcpCapabilities: JSON? { agent?.capabilities?["mcpCapabilities"] }

  /// Evaluated on each connect to supply ACP `mcpServers` (e.g. Walrus's subagent bridge).
  @ObservationIgnored public var mcpServersProvider: (() -> [JSON])?
  /// Auto-approve permission requests in permissive modes for autonomous subagents.
  @ObservationIgnored public var autoApprovePermissions = false
  /// Auto-approve permission prompts for Walrus's own MCP bridge tools (`mcp_walrus_*`, etc.).
  @ObservationIgnored public var autoApproveWalrusTools = true
  /// Prefer the agent's own auto mode when no explicit mode is saved (every session but
  /// the ramble planner).
  @ObservationIgnored public var preferAutoMode = false
  /// Prefer a plan / read-only mode when no explicit mode is saved (brain-dump planners).
  @ObservationIgnored public var preferReadOnlyMode = false
  /// A direct, disposable helper. The session host owns adapter installation.
  @ObservationIgnored package var isHandoffSummarizer = false
  /// Directories outside the cwd the agent may read through client `fs/*` (a planner reads
  /// the project from Walrus's own folder). Read-only sessions also lose client writes.
  @ObservationIgnored public var extraReadRoots: [String] = []

  /// Where the agent runs. Unknown for a remote thread until `configurePermissions`.
  @ObservationIgnored public private(set) lazy var route = SessionRoute.resolve(thread, project: nil, config: WalrusConfig())

  @ObservationIgnored private var agent: ACPAgent?
  @ObservationIgnored private var sessionID: String?
  @ObservationIgnored private var connectTask: Task<Void, Never>?
  /// Bumped whenever the connection is torn down or replaced; async work
  /// started under an older generation is ignored when it completes.
  @ObservationIgnored private var generation = 0
  /// Observed: `steerableIDs` reads it.
  private var turnActive = false
  /// Whether the active turn's session/prompt has actually been written. Observed:
  /// `steerableIDs` reads it.
  private var promptSent = false
  /// Tests: the turn in flight has its prompt on the writer.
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
  /// Items that existed when connecting started (the cache); newer ones are kept
  /// after a load replay.
  @ObservationIgnored private var preConnectIDs: Set<String> = []

  /// `holdsQueue`: this session runs the agent and its prompt queue, so a cached row still
  /// marked `awaitingSend` was left by a queue that died with an earlier process (see
  /// `settleOrphanedQueue`). False for a window's mirror of a session host, whose host may
  /// still hold that queue.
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

  /// Both the bundled host and direct sessions must enforce the same planner and subagent policy.
  /// Also places the session: `route` says which machine its agent runs on from the next
  /// connect. Until this is called a remote thread has nowhere to run.
  public func configurePermissions(config: WalrusConfig, project: Project?) {
    let route = SessionRoute.resolve(thread, project: project, config: config)
    let moved = !route.sameEndpoint(as: self.route)
    self.route = route
    // Never keep talking to a machine the user has pointed the device away from.
    if moved {
      cancelComposerFileCheck()  // nor send it what was meant for the other one
      if agent != nil || connectTask != nil {
        if turnActive { appendItem(ChatItem(kind: .info, text: "Stopped: this chat’s device was changed or turned off.")) }
        if case .unavailable = route { shutdown(deferred: false) } else { shutdown() }
      }
    }
    // Every session starts in the agent's own auto mode unless the user picked another.
    preferAutoMode = !thread.isHidden
    autoApprovePermissions = thread.isSubagent && config.subagentAutoApprove && !hasRestrictiveMode
    preferReadOnlyMode = thread.isHidden
    autoApproveWalrusTools = !preferReadOnlyMode
    extraReadRoots = preferReadOnlyMode ? project.map { [$0.path] } ?? [] : []
  }

  // MARK: - Subagents

  /// The strip observes only these cards. A token in an ordinary assistant or tool row
  /// must not invalidate the strip or cause it to search the entire transcript again.
  private var subagentRows: [(index: Int, row: TranscriptRow)] = []
  private var lastUserIndex = -1
  @ObservationIgnored private var lastToolIndex = -1
  /// `summary` in progress: counts move as rows are indexed, and `publishSummary` assigns
  /// it only when it differs, so unchanged previews don't invalidate readers.
  @ObservationIgnored private var summaryDraft = TranscriptSummary()

  private func rebuildSubagentRows() {
    subagentRows = rows.enumerated().compactMap { i, row in
      row.item.tool?.subagent == nil ? nil : (i, row)
    }
    lastUserIndex = reducer.items.lastIndex { $0.kind == .user } ?? -1
    lastToolIndex = reducer.items.lastIndex { $0.kind == .tool } ?? -1
    summaryDraft.recount(reducer.items)
  }

  /// `previousKind` is the row's kind before an in-place edit (nil for an appended row).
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
      // A later tool update can reveal that an earlier row actually launched a subagent.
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

  /// Every subagent launched in this thread (nested ones included), in launch order.
  public var subagents: [SubagentEntry] {
    TranscriptReducer.subagents(in: subagentRows.map { $0.row.item })
  }
  /// Running subagents plus those launched since the last user message.
  public var recentSubagents: [SubagentEntry] {
    let start = subagentRows.firstIndex { $0.index > lastUserIndex } ?? subagentRows.count
    return TranscriptReducer.recentSubagents(in: subagentRows.map { $0.row.item }, startingAt: start)
  }
  /// The launching tool call (with its live `subagent`) for `toolID`.
  public func subagentTool(_ toolID: String) -> ToolInfo? {
    TranscriptReducer.findTool(toolID, in: items)
  }

  private func stopSubagents(includeAsync: Bool) {
    guard !subagentRows.isEmpty else { return }
    var copy = items
    if TranscriptReducer.stopSubagents(in: &copy, includeAsync: includeAsync) { items = copy }
  }

  public var isBusy: Bool { status == .working || status == .starting || status == .needsInput }

  /// Mirrors can see turns, queued prompts and running subagents. Only the host can
  /// also check pending ACP requests and the live adapter's ability to load history.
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
  /// pid of the running agent process, if any.
  public var agentPID: Int32? { agent?.pid }

  // MARK: - Public controls

  /// Send a user message. Starts the agent process / session lazily; messages
  /// sent while connecting or mid-turn are queued and sent in order.
  public func send(_ text: String) { send(text, attachments: []) }

  /// Send a user message with attached files / images.
  public func send(_ text: String, attachments: [Attachment]) { submit(text, attachments: attachments, id: nil) }

  /// Whether `send(_:attachments:submission:)` is worth calling: the window then keeps the
  /// prompt in its outbox (`DraftStore`) until the session host says it queued it. Only a
  /// mirror of a host that names bubbles after submissions.
  public var namesSubmissions: Bool { false }

  /// A send from the composer whose text the window keeps in its outbox under `submission`
  /// until `onSubmissionAccepted` reports it. In-process there is nothing in between: it is
  /// queued at once, like `send`.
  public func send(_ text: String, attachments: [Attachment], submission: String) {
    send(text, attachments: attachments)
  }

  /// Invalidates a composer's pending file check. A window counts its own Stops at once,
  /// and a mirror also counts Stops initiated on the host (including by a parent).
  public internal(set) var stopCount = 0 {
    didSet { cancelComposerFileCheck() }
  }
  /// A GUI submit can outlive the editor that started it. All editors of this session
  /// share one check, and tearing down the session invalidates its result.
  @ObservationIgnored package var composerFileCheck: Task<Void, Never>?
  /// A window can be changing the files under an idle session. Check again at
  /// dispatch because a prompt can outlive the view or callback that sent it.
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
  /// Kept with the tray's session so a failed check is still visible on return.
  package var missingComposerFiles = 0

  /// Whether a send would be taken now: not with the agent switched off, the thread
  /// archived, or the conversation open in the terminal (where `send` only explains).
  public var acceptsSends: Bool { spec.enabled && !thread.archived && !handedOff }

  /// "Edit" on a queued prompt was asked for and its text hasn't come back yet. In-process
  /// it comes back at once; a session host's mirror waits for the reply.
  public var returningEdit: Bool { false }

  /// The session host queued the submission (see `send(_:attachments:submission:)`).
  @ObservationIgnored public var onSubmissionAccepted: ((ThreadInfo, String) -> Void)?

  /// `send`, with the bubble named `id` when one is given (a window's submission id, so a
  /// later return of the prompt carries it). Returns whether the prompt is queued: false
  /// for an empty one, a Terminal UI thread or an attachment check overtaken by a Stop.
  /// An id already in the transcript is a repeat of a prompt queued before.
  @discardableResult
  package func submit(_ text: String, attachments: [Attachment], id: String?, ifStopCount expected: Int? = nil) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty || !attachments.isEmpty else { return false }
    if handedOff {
      appendItem(ChatItem(kind: .info,
        text: "This conversation is open in the terminal — close it there first or click Continue here."))
      flushItems()
      return false
    }
    let id = id.flatMap { $0.isEmpty || $0.utf8.count > 128 ? nil : $0 }
    if let id, items.contains(where: { $0.id == id }) { return true }
    // A repeat still acknowledges the original submission. Only a new prompt must pass
    // the window's check before this session connects, creates a bubble or queues it.
    if let expected, expected != stopCount { return false }
    if returnIfChangingCheckout(text, attachments, id: id) { return false }
    let needsConnect = agent == nil && connectTask == nil
    if needsConnect { connect() }  // before appending, so a load replay keeps this message
    // A new message supersedes the failed one: Retry would run that one after this, out of order.
    failedPrompt = nil
    if retryItemID != nil { retryItemID = nil }
    var bubble = ChatItem(id: id ?? UUID().uuidString, kind: .user, text: trimmed,
      attachments: attachments.isEmpty ? nil : attachments)
    bubble.awaitingSend = true
    // Queued before its bubble is appended, so the reducer knows the row waits (and a reply
    // still streaming merges past it rather than splitting around it).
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

  /// Take back the prompt `id` the agent hasn't been sent (it waits in the queue, or its
  /// turn is still preparing it), bubble and all, without handing it to the composer: the
  /// caller tells the window it wasn't queued. A prompt that already left the queue
  /// may have been written, returned, or removed.
  @discardableResult
  package func withdraw(_ id: String) -> Bool {
    // A failed dispatch save may have returned this submission before the host's
    // acceptance wait failed. If its return journal failed too, putBack left an unsent
    // row only in memory. Hand ownership back to the window's outbox in that order too.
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
      let msg = queue.remove(at: i)
      removeBubbles([msg])
      flushItems()
      return true
    }
    // Being steered but not yet written: its task finds `steering` gone and stops.
    if let s = steering, s.id == id, !steerWritten {
      steering = nil
      removeBubbles([s])
      flushItems()
      pump()
      return true
    }
    if let failed = failedPrompt, failed.id == id, !failed.sent {
      failedPrompt = nil
      retryItemID = nil
      removeBubbles([failed])
      flushItems()
      return true
    }
    guard turnActive, !promptSent, let active = activeMessage, active.id == id, !active.sent else { return false }
    turnDropped = true  // its turn ends, unsent, at its next step
    activeMessage = nil
    removeBubbles([active])
    flushItems()
    return true
  }

  /// Concurrent host actions for one outbox entry share the same delivery evidence.
  /// The host releases it once it knows whether the window can drop its copy.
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
    // An existing bubble outside an outstanding action belongs to the session already,
    // including legacy rows loaded from its cache. Never withdraw it for a duplicate.
    if items.contains(where: { $0.kind == .user && $0.id == id }) { return NamedSubmission(id, accepted: true) }
    guard submit(text, attachments: attachments, id: id, ifStopCount: expected) else { return nil }
    let submission = NamedSubmission(id)
    pendingSubmissions[id] = submission
    return submission
  }

  /// A failed or stalled save cannot take back a message the writer already accepted.
  /// Every waiter for this submission gets the same answer, even after a later retry.
  package func acceptsSubmission(_ submission: NamedSubmission, transcriptSaved: Bool, returned: Bool = false) -> Bool {
    if let accepted = submission.accepted { return accepted }
    let id = submission.id
    let present = items.contains { $0.kind == .user && $0.id == id }
    let accepted = submission.written || returned || (transcriptSaved && present)
    if !accepted, !withdraw(id), present {
      // A subagent or an older window keeps a dropped prompt's bubble. The outbox
      // is taking it back and the writer never took it, even if its turn already ended.
      items = items.filter { !($0.kind == .user && $0.id == id) }
      flushItems()
    }
    submission.accepted = accepted
    pendingSubmissions.removeValue(forKey: id)
    return accepted
  }

  /// Take one waiting follow-up out of the queue and its bubble out of the transcript.
  /// `edit` hands its text and attachments back to the composer. Does nothing once the
  /// prompt has started (it is no longer in the queue).
  public func removeQueued(_ id: String, edit: Bool) {
    guard !thread.isSubagent, let i = queue.firstIndex(where: { $0.id == id && !$0.isRetry }) else { return }
    let msg = queue.remove(at: i)
    removeBubbles([msg])
    if edit { onPromptsReturned?(thread, [msg.returned]) }
    flushItems()
  }

  /// "Send now" on a waiting follow-up: steer it into the running turn
  /// (`_session/steering`) instead of waiting for the turn to end. The agent takes it in at
  /// its next step (Claude interrupts the reply it is writing, or slots it in between tool
  /// calls; Codex adds it to the turn), and the turn's own `session/prompt` reply covers
  /// it. Its bubble moves to the end of the transcript, where the agent reads it.
  ///
  /// The agent has it only once it answers `injected`. A turn that ended meanwhile hands it
  /// back (`promptRequired`) and it goes first in the queue as an ordinary turn; a refusal
  /// leaves it there with a note; a Stop before the answer returns it to the composer.
  /// Does nothing unless `steerableIDs` lists it.
  public func steerQueued(_ id: String) {
    guard !checkoutChanging(thread.cwd), steerableIDs.contains(id), let a = agent, let sid = sessionID,
      let i = queue.firstIndex(where: { $0.id == id && !$0.isRetry })
    else { return }
    let msg = queue.remove(at: i)
    steering = msg
    steerWritten = false
    steerReceived = false
    // Out of the queue, so no longer hidden: placed where the agent will read it in the same
    // step, never shown back where it was queued.
    moveToEnd(msg.id)
    let gen = generation
    let stops = cancels
    Task {
      /// Still this steer's to settle: no Stop, withdrawal, reconnect or crash took it over.
      @MainActor func current() -> Bool { self.isLive(gen, a) && self.steering?.id == msg.id }
      guard let encoder = a.promptEncoder else { return self.unsteer(msg, stops) }
      // As for a turn: a file that is gone (or a mount that doesn't answer) is never sent
      // as a dead link. Checked again just before the write.
      if await self.steerFilesGone(msg) {
        guard current() else { return }
        return self.unsteer(msg, stops, note: "an attachment can't be found")
      }
      guard current() else { return }
      let request: RPCConnection.PreparedRequest
      let digests: [Data]?
      if msg.attachments.isEmpty {
        request = encoder.encodeSteer(sid, blocks: [["type": "text", "text": .string(msg.text)]], item: msg.id)
        digests = nil
      } else {
        let caps = a.promptCapabilities
        let name = a.agentInfo?["name"]?.string
        let linked: [String]
        let elsewhere = a.route != .local
        (request, digests, linked) = await Task.detached(priority: .userInitiated) {
          let blocks = PromptBuilder.blocks(text: msg.text, attachments: msg.attachments, caps: caps, elsewhere: elsewhere)
          return (encoder.encodeSteer(sid, blocks: blocks, item: msg.id), PromptReplay.digests(blocks, agentName: name),
            PromptBuilder.linkedNames(blocks))
        }.value
        if case .remote = a.route, !linked.isEmpty {
          guard current() else { return }
          // It can't go later either: back to the composer alone, and the queue stays.
          if case .remote(let device, _) = a.route {
            self.appendItem(ChatItem(kind: .info, text: "Not sent: " + Self.unsendable(linked, to: device)))
          }
          return self.unsteer(msg, -1)
        }
        guard current() else { return }
      }
      // Below anything streamed while its files were read, then on disk as being handed
      // over before it is, as a turn's prompt is.
      self.moveToEnd(msg.id)
      if self.markDispatched(msg.id, true, digests: digests), let saved = self.itemsSaved {
        let written = await saved()
        guard current() else { return }
        guard written else { return self.unsteer(msg, stops, note: "the transcript couldn't be saved") }
      }
      if await self.steerFilesGone(msg) {
        guard current() else { return }
        return self.unsteer(msg, stops, note: "an attachment can't be found")
      }
      guard current() else { return }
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
          self.steerWritten = false
          self.markWritten(msg.id)
          self.reducer.breakMerge()
          self.pump()
        case .promptRequired:
          self.unsteer(msg, stops)
        case .other(let o):
          // `failed`, or an adapter that ignored `promptRequired` and ran it as a turn of its
          // own: not known to be in this turn, so it goes again as an ordinary one.
          self.unsteer(msg, stops, note: o == "failed" || o.isEmpty ? "the agent couldn't take it" : "the agent answered “\(o)”")
        }
      } catch let error as RPCError {
        guard current() else { return }
        self.unsteer(msg, stops, note: error.message)
      } catch {
        // The connection failed after the write: shown as sent, as a turn's prompt is.
        guard current() else { return }
        self.steering = nil
        self.steerWritten = false
        self.markWritten(msg.id)
      }
    }
  }

  /// Whether `msg` names a file that can't be read now (`DraftStore.probeAvailable`, which
  /// is bounded, so a stalled mount counts as missing).
  private func steerFilesGone(_ msg: QueuedMessage) async -> Bool {
    guard !msg.attachments.isEmpty else { return false }
    guard let found = await DraftStore.probeAvailable(msg.attachments) else { return true }
    return found.contains(false)
  }

  /// A steer the agent didn't take. After a Stop (`stops` is out of date) it goes back to
  /// the composer on its own: anything queued now was sent after that Stop and stays. Else
  /// it is first in the queue again, sent when the turn ends (at once if it already has),
  /// with an info row saying why when there is a reason worth showing.
  private func unsteer(_ msg: QueuedMessage, _ stops: Int, note: String? = nil) {
    guard steering?.id == msg.id else { return }
    steering = nil
    steerWritten = false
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
      appendItem(ChatItem(kind: .info,
        text: "Couldn't send “\(Self.title(from: msg.text))” into the running turn (\(note)), so \(when)."))
      flushItems()
    }
    pump()
  }

  /// Puts the waiting bubble `id` where the agent is about to read it: after everything
  /// but the follow-ups still queued behind it. A follow-up's bubble is added when it is
  /// queued, so the reply it waited behind has streamed in under it since (hidden
  /// meanwhile, see `hiddenQueuedIDs`).
  private func moveToEnd(_ id: String) {
    moveToTail([id])
    reducer.breakMerge()
    reducer.endPlan()
  }

  /// Moves the bubbles `ids` (in that order) below every row that isn't a queued bubble,
  /// in one transcript replacement. No-op when they are already there.
  private func moveToTail(_ ids: [String]) {
    flushStream()
    let moving = Set(ids)
    let waiting = reducer.waitingIDs.union(moving)
    let all = reducer.items
    // Rows that aren't queued keep their order; the moved ones follow, then the rest of the queue.
    let kept = all.filter { !($0.kind == .user && moving.contains($0.id)) }
    let byID = Dictionary(all.filter { $0.kind == .user && moving.contains($0.id) }.map { ($0.id, $0) },
      uniquingKeysWith: { a, _ in a })
    let split = (kept.lastIndex { !($0.kind == .user && waiting.contains($0.id)) } ?? -1) + 1
    let reordered = Array(kept[..<split]) + ids.compactMap { byID[$0] } + kept[split...]
    if reordered.map(\.id) != all.map(\.id) { items = reordered }
  }

  /// Prompts that were on their way back to a composer when the window that was to take
  /// them went away for good. Their bubbles left the transcript, so they go back in, marked
  /// as unsent, rather than vanish.
  ///
  /// By row id, at most once: a prompt whose row is already here (put back before, or its
  /// original bubble still in a transcript saved before the return was) is not added again.
  package func putBack(_ prompts: [ReturnedPrompt]) {
    let present = Set(items.map(\.id))
    let prompts = prompts.filter { p in p.id.map { !present.contains($0) } ?? true }
    guard !prompts.isEmpty else { return }
    appendItem(ChatItem(kind: .info, text: Self.notSentHeader))
    for p in prompts {
      var row = ChatItem(id: p.id ?? UUID().uuidString, kind: .user, text: p.text,
        attachments: p.attachments.isEmpty ? nil : p.attachments)
      row.unsent = true
      appendItem(row)
    }
    flushItems()
  }

  /// The line above prompts the agent never received.
  package nonisolated static let notSentHeader = "Not sent to the agent:"

  /// A cached transcript whose queued prompts outlived their queue: the process that held
  /// them (a session host, or this window running sessions itself) died before writing
  /// them to the agent, so their rows still say `awaitingSend`. They stay where they are,
  /// marked `unsent` under the "Not sent to the agent:" line, rather than as bubbles that
  /// look sent. Nil when there are none. The line's id follows the row's, so the result is
  /// the same every time the file is read until it is saved again.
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

  /// The prompt `id` is on its way to the agent: its bubble no longer waits. Saved at once,
  /// so a crash from here on doesn't show it as never sent.
  private func markWritten(_ id: String) {
    editWaitingRow(id) {
      $0.awaitingSend = nil
      $0.dispatched = nil
    }
  }

  /// The waiting prompt `id` is about to be handed to the agent (`dispatching`), or was
  /// refused before anything was written. False when it isn't waiting (a Retry of a
  /// prompt the agent already had).
  @discardableResult
  private func markDispatched(_ id: String, _ dispatching: Bool, digests: [Data]? = nil) -> Bool {
    editWaitingRow(id) {
      $0.dispatched = dispatching ? true : nil
      $0.promptDigests = digests
    }
  }

  /// Edit the bubble of the waiting prompt `id` in place and save the transcript.
  @discardableResult
  private func editWaitingRow(_ id: String, _ change: (inout ChatItem) -> Void) -> Bool {
    flushStream()
    guard let i = reducer.items.lastIndex(where: { $0.id == id && $0.awaitingSend == true }) else { return false }
    var item = reducer.items[i]
    change(&item)
    guard item != reducer.items[i] else { return true }
    replaceRow(item, at: i)
    flushItems()
    return true
  }

  /// One row edited in place: a mirror gets that row, not a snapshot.
  private func replaceRow(_ item: ChatItem, at i: Int) {
    withMutation(keyPath: \.items) {
      reducer.replacePresentationItem(item, at: i)
      updateRow(item, at: i)
    }
    onRowEdits?(IndexSet(integer: i))
  }

  /// Returns once what `onItemsChange` was last handed is on disk. Set by whatever saves
  /// transcripts; a prompt is marked `dispatched` and saved through this before it is
  /// written to the agent, so a crash can't leave a delivered prompt looking unsent.
  @ObservationIgnored package var itemsSaved: (@MainActor () async -> Bool)?

  /// Capture the marked save's version on the session actor. A follow-up may supersede
  /// that write while we wait, in which case its replacement must reach disk first.
  package func persistTranscript(in store: Store, didChange: (() -> Void)? = nil) {
    let id = thread.id
    onItemsChange = { items in
      store.saveTranscript(id, items)
      didChange?()
    }
    itemsSaved = {
      let version = store.transcriptVersion(id)
      return await Task.detached(priority: .userInitiated) {
        store.waitForTranscript(id, version: version)
      }.value
    }
  }

  /// The device may or may not have the prompt `id`: the connection went before it said. It
  /// is shown as not sent, which its text survives, and marked so that the next `session/load`
  /// decides (`replayAlignment`). Back in the composer it could be there twice.
  private func settleUncertain(_ id: String) {
    flushStream()
    guard let i = items.lastIndex(where: { $0.id == id && $0.awaitingSend == true }) else { return }
    var row = items[i]
    row.dispatched = true
    items = Array(items[..<i]) + (Self.settleOrphanedQueue([row]) ?? [row]) + items[(i + 1)...]
  }

  /// Queued prompts dropped the old way (bubbles kept, as cancelled) no longer wait.
  private func settleKept(_ ids: [String]) {
    for id in ids { markWritten(id) }
  }

  /// Snapshots only: a waiting queue and a failed turn, without starting an agent.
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

  /// Reconnect if needed and send the interrupted prompt again, with its attachments and
  /// without a second bubble. The agent runs it from the start: anything the failed turn
  /// already did may happen twice.
  /// Retry, for the button under the error row `errorID`: does nothing if that is no
  /// longer the error Retry answers (another prompt failed between render and click).
  public func retry(errorID: String) {
    guard retryItemID == errorID else { return }
    retry()
  }

  public func retry() {
    // Not with the agent switched off in Settings (the composer is disabled then too), and
    // never in a subagent: its parent owns what it is asked.
    guard var msg = failedPrompt, spec.enabled, !thread.isSubagent, !handedOff, !modeRestoreFailed,
      !checkoutChanging(thread.cwd)
    else { return }
    failedPrompt = nil
    retryItemID = nil
    let needsConnect = agent == nil && connectTask == nil
    if needsConnect { connect() }
    msg.isRetry = true
    queue.insert(msg, at: 0)
    if !needsConnect { pump() }
  }

  /// Empty the queue. In a thread the user drives, the prompts go back to the composer and
  /// their bubbles leave the transcript, so it never shows a message the agent didn't get.
  /// `first` is the prompt of a turn in flight that was never written to the agent.
  private func dropQueue(first: QueuedMessage? = nil) {
    // A steer not yet written goes back too, ahead of the follow-ups queued after it.
    var steered: [QueuedMessage] = []
    if let s = steering, !steerWritten {
      steering = nil
      markDispatched(s.id, false)
      steered = [s]
    }
    // A Retry attempt is only dropped: its bubble stays where the failed attempt left it.
    let unsent = ((first.map { [$0] } ?? []) + steered + queue).filter { !$0.isRetry }
    queue.removeAll()
    guard !unsent.isEmpty else { return }
    guard !thread.isSubagent, !thread.isHidden else { return settleKept(unsent.map(\.id)) }
    if returnsUnsentPrompts {
      removeBubbles(unsent)
      onPromptsReturned?(thread, unsent.map(\.returned))
    } else if marksUnsentPrompts {
      // Still in the transcript, but under a line that says the agent never got them.
      removeBubbles(unsent)
      putBack(unsent.map(\.returned))
    } else {
      settleKept(unsent.map(\.id))
    }
  }

  /// Removing rows isn't an in-place edit: the `items` setter re-syncs every row and
  /// tells a mirror to take a full snapshot.
  private func removeBubbles(_ messages: [QueuedMessage]) {
    // Output still in the stream buffer must reach `items` first. The setter flushes too,
    // but only after this has filtered the older copy, which it would then put back over
    // the flushed rows.
    flushStream()
    let ids = Set(messages.map(\.id))
    let kept = items.filter { !($0.kind == .user && ids.contains($0.id)) }
    if kept.count != items.count { items = kept }
  }

  /// After a failure: keep the interrupted prompt for `retry()` and give the rest of the
  /// queue back. A connection that failed before any turn interrupts the first one waiting.
  private func holdForRetry(_ active: QueuedMessage?, clearingQueue: Bool) -> QueuedMessage? {
    if let active, !active.sent { markDispatched(active.id, false) }
    var failed = active
    // An earlier failure's prompt is not what this error interrupted.
    failedPrompt = nil
    if retryItemID != nil { retryItemID = nil }
    if clearingQueue {
      if failed == nil, returnsPrompts, !queue.isEmpty { failed = queue.removeFirst() }
      dropQueue()
    }
    // A subagent's failure goes to its parent, which decides what to ask next.
    return thread.isHidden || thread.isSubagent ? nil : failed
  }

  /// Cancel the running turn (and anything still queued while connecting).
  public func cancel() {
    stopCount += 1
    cancelTurn()
  }

  /// The host also calls this for a Stop its window already counted. Any busy children
  /// stopped by `onCancel` go through their own `cancel()`, so their mirrors hear of it.
  func cancelTurn() {
    cancels += 1
    onCancel?()
    declinePermissions()
    if turnActive {
      if promptSent, let a = agent, let sid = sessionID {
        dropQueue()
        // Written while its device was out of reach: taken back rather than sent there later.
        if isOffline {
          if let waiting = awaitingReceipt { a.withdraw(waiting.id) }
          if let s = steering, steerWritten, !steerReceived { a.withdraw(s.id) }
        }
        a.cancel(sid)
      } else {
        turnDropped = true  // not sent yet: never send it
        // The agent never got this one either, so it goes back with the queue.
        dropQueue(first: returnsPrompts ? activeMessage : nil)
        // Kept as a bubble, cancelled, where nothing takes it back.
        if !returnsPrompts, let kept = activeMessage { settleKept([kept.id]) }
        activeMessage = nil
      }
      // The turn can run on for a while after Stop: save the transcript without the
      // returned bubbles now, or a crash meanwhile brings them back beside the draft.
      flushItems()
      setStatus(.working)
    } else if !queue.isEmpty || (steering != nil && !steerWritten) {
      // A dropped Retry attempt leaves its bubble, so it is said to be cancelled.
      let returned = returnsPrompts && !queue.contains { $0.isRetry }
      dropQueue()
      // With the prompts back in the composer, nothing left in the transcript was cancelled.
      if !returned { appendItem(ChatItem(kind: .info, text: "Cancelled.")) }
      flushItems()
      if status != .starting && status != .error { setStatus(.idle) }
    }
  }

  /// Answer the visible permission prompt.
  public func respond(optionID: String) {
    guard let head = permission else { return }
    respond(promptID: head.id, optionID: optionID)
  }

  /// Answer a specific permission prompt. Ignored if the prompt is no longer
  /// pending or `optionID` isn't one of its options.
  public func respond(promptID: String, optionID: String) {
    guard let i = permissions.firstIndex(where: { $0.prompt.id == promptID }),
      permissions[i].prompt.options.contains(where: { $0.id == optionID })
    else { return }
    let p = permissions.remove(at: i)
    agent?.respondPermission(p.id, optionID: optionID)
    guard i == 0 else { return }
    permission = permissions.first?.prompt
    if permission == nil {
      setStatus(turnActive ? .working : .idle)
    } else {
      onNeedsInput?(thread)
    }
  }

  public func setMode(_ id: String) {
    guard let a = agent, let sid = sessionID, isConnected else {
      // Not connected: remember it; applied (and confirmed) on connect.
      currentMode = id
      if thread.mode != id { updateThread { $0.mode = id } }
      return
    }
    let gen = generation
    currentMode = id  // optimistic; reverted on failure
    // Counted now, not inside the Task, so a send() right after this waits for
    // the mode instead of running in the old (possibly less restrictive) one.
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
      // resetConnection() zeroes the count for a new connection; a stale
      // change must not decrement that one (pump() would never run again).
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
      if thread.mode != id { updateThread { $0.mode = id } }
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
      if thread.model != id { updateThread { $0.model = id } }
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
      // Not connected: remember it; applied (and validated) on connect.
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

  /// After a model change the agent may move a setting to another value (e.g. an
  /// effort level the new model lacks): save what it now uses, so the next
  /// reconnect doesn't ask for a value that no longer exists.
  private func reconcileSavedSettings() {
    for (key, value) in thread.settings ?? [:] {
      guard let s = Self.matchSetting(key, in: options.settings) else { continue }
      if Self.matchChoice(value, in: s.choices) == nil { rememberSetting(key, s.current) }
    }
  }

  /// Persist a chosen config-option value so it survives reconnects.
  private func rememberSetting(_ id: String, _ value: String?) {
    guard thread.settings?[id] != value else { return }
    updateThread {
      var s = $0.settings ?? [:]
      s[id] = value
      $0.settings = s.isEmpty ? nil : s
    }
  }

  /// Change model / mode / config options on behalf of a caller that can't see
  /// the pickers (the subagent tools), and wait for the agent to confirm.
  ///
  /// Values are matched to what the agent offers by id or name (ignoring case
  /// and punctuation); a setting key may be its option id, its category, or
  /// `"effort"` for the reasoning-effort option. Everything is validated before
  /// anything is applied (except setting values that depend on a new model,
  /// checked once it's applied), and a mismatch throws with the values on offer.
  /// When no agent is running the request is saved and applied on next connect.
  public func applyRequestedOptions(
    model: String? = nil, mode: String? = nil, settings requested: [String: String] = [:]
  ) async throws {
    await waitForConnection()
    var requested = requested
    guard let a = agent, let sid = sessionID, isConnected else {
      // Validated by reapplyPreferences once the agent is running.
      if let model {
        // An old Cursor id brings its own values: they replace the ones saved before it.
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
    // Applied after validation, so a refused request elsewhere changes nothing.
    let defaultAuto = mode.map { Self.isDefaultAutoRequest($0, modes: options.modes) } ?? false
    let modeID = defaultAuto ? nil : mode.flatMap { Self.matchMode($0, in: modes) }
    if let mode, !defaultAuto, modeID == nil { problems.append(Self.unavailable("mode", mode, offered: modes)) }
    // A model change can change the levels on offer (effort differs per model),
    // so values are then checked again once the new model's options are in.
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
    } else if let modelID, thread.model != modelID {
      updateThread { $0.model = modelID }
    }
    // Settings are checked against the new model's options; if one isn't
    // offered there, put the old model back so a refused request changes nothing.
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
    // Re-sent even when it's the current mode, so a failed restore can be cleared.
    if let modeID, modeID != options.currentMode || modeRestoreFailed {
      guard isLive(gen, a) else { throw OptionsError("\(spec.name) disconnected.") }
      currentMode = modeID
      guard await applyMode(modeID, agent: a, session: sid, gen: gen) else {
        throw failure("Couldn't change mode.", gen, a)
      }
    } else if let modeID, thread.mode != modeID {
      updateThread { $0.mode = modeID }
    }
    if defaultAuto {
      // Already on the agent's only behaviour: forget the older explicit pick and, like a
      // successful applyMode, release prompts held by an earlier failed mode.
      if thread.mode != nil { updateThread { $0.mode = nil } }
      currentMode = options.currentMode
      if clearModeRestoreFailure() { pump() }
    }
  }

  /// Each requested setting resolved against the advertised options, in key order, or why it can't be.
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

  /// Store a requested value while disconnected under the option's real id when
  /// it's known from the last connection, replacing any other key naming the same
  /// option (e.g. an "effort" request vs a saved "reasoning_effort"), so the
  /// newer request is the one re-applied.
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

  /// The reasoning-effort option, if the agent advertises one.
  public var effortSetting: SessionSetting? { Self.matchSetting("effort", in: settings) }

  /// Start the agent and create/load the session without sending anything
  /// (e.g. to populate model/mode pickers when a thread is opened).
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

  /// Wait for an in-flight handshake and preference restoration without starting a stopped session.
  func waitForConnection() async {
    while let task = connectTask { await task.value }
  }

  /// Stop the agent process (non-blocking: SIGTERM now, SIGKILL later if needed).
  public func shutdown() { shutdown(deferred: true) }

  /// `deferred`: see `ACPAgent.stop`.
  private func shutdown(deferred: Bool) {
    for p in permissions { agent?.respondPermission(p.id, optionID: nil) }
    let a = agent
    // A turn still preparing its attachments never reached the agent: it goes back with
    // the queue instead of staying behind as a bubble that looks sent.
    let unsent = unsentActive
    // Ended there with it, so nothing is left to come back to. Offline that isn't known yet.
    let ended = !isOffline, uncertain = awaitingReceipt?.id
    resetConnection()
    if let uncertain { settleUncertain(uncertain) }
    a?.stop(deferred: deferred)
    if a != nil, a?.route != .local {
      if !ended { endRequested = true } else if thread.remoteTurn == true { updateThread { $0.remoteTurn = nil } }
    }
    dropQueue(first: unsent)
    failedPrompt = nil
    if retryItemID != nil { retryItemID = nil }
    if status != .error { setStatus(.idle) }
    flushItems()
  }

  /// `shutdown`, then return once the agent process has exited (or was killed after
  /// `grace`). Unlike `terminate`, the queue goes back the way `shutdown` sends it, since
  /// the thread stays (its worktree is about to be removed).
  /// False when the agent is on a device that didn't confirm its end: it may still write there.
  @discardableResult
  package func shutdownAndWait(grace: TimeInterval = 1.5) async -> Bool {
    let a = agent
    if a?.route != .local, a != nil {
      // `shutdown` would close the link before its answer could be waited for.
      let unsent = unsentActive, uncertain = awaitingReceipt?.id
      resetConnection()
      if let uncertain { settleUncertain(uncertain) }
      let ended = await a?.terminate(grace: grace) ?? true
      if !ended { endRequested = true } else if thread.remoteTurn == true { updateThread { $0.remoteTurn = nil } }
      dropQueue(first: unsent)
      failedPrompt = nil
      if retryItemID != nil { retryItemID = nil }
      if status != .error { setStatus(.idle) }
      flushItems()
      return ended
    }
    shutdown()
    await a?.terminate(grace: grace)
    return !endRequested
  }

  /// Stop the agent process synchronously: SIGTERM, wait up to `grace` seconds,
  /// then SIGKILL. Blocks the main thread; meant for app termination
  /// (`applicationWillTerminate`), where async cleanup would never run.
  public func terminateNow(grace: TimeInterval = 1.5) {
    let a = agent
    let unsent = unsentActive  // one a device may have stays marked, for the next launch
    resetConnection()
    // Back to the composer when something takes them (`onPromptsReturned` saves the draft
    // before it returns); otherwise the bubbles stay, as they always did.
    dropQueue(first: unsent)
    a?.terminateNow(grace: grace)
    if status != .error { setStatus(.idle) }
    flushItems()
  }

  /// `terminateNow` without blocking the caller: returns once the agent process has exited,
  /// for callers that must not touch its checkout before then (deleting a worktree).
  public func terminate(grace: TimeInterval = 1.5) async {
    let a = agent
    resetConnection()
    queue.removeAll()
    if status != .error { setStatus(.idle) }
    flushItems()
    await a?.terminate(grace: grace)
  }

  /// Use a new launch spec from the next connect on (a running agent keeps going).
  public func updateSpec(_ spec: AgentSpec) {
    if !spec.enabled { cancelComposerFileCheck() }
    self.spec = spec
  }

  /// Take the conversation back from the terminal; the next connect reloads it.
  public func resumeHere() {
    handedOff = false
    if agent != nil && !turnActive { shutdown() }  // its view of the session is stale
  }

  // MARK: - Switching agents

  /// Whether the user can hand this conversation to another agent now. Not mid-turn, with
  /// prompts waiting (they were written for the current agent), in Terminal UI mode (the
  /// agent's own TUI owns the session), or for subagents and hidden helpers, whose agent
  /// was chosen by whoever started them.
  public var canSwitchAgent: Bool {
    !handedOff && !thread.isSubagent && !thread.isHidden && status != .working
      && status != .needsInput && !hasPendingPrompts
      // On a device a turn may be running that is only found out about while connecting.
      && !(thread.isRemote && (status == .starting || isOffline || thread.remoteTurn == true))
  }

  /// Continue this thread with another agent. The transcript stays as it is, with a row
  /// marking the switch; the old agent stops, the new one starts a fresh ACP session, and
  /// the next prompt carries a text record of the conversation so far (`AgentHandoff`).
  /// Model, mode and settings were the old agent's ids, so they start at the new agent's
  /// defaults. Returns false when the switch isn't possible right now.
  @discardableResult
  public func switchAgent(to newSpec: AgentSpec) -> Bool {
    guard canSwitchAgent, newSpec.id != thread.agent else { return false }
    let from = spec
    shutdown()
    failedPrompt = nil
    if retryItemID != nil { retryItemID = nil }
    var note = AgentSwitchNote(from: from.id, fromName: from.name, to: newSpec.id, toName: newSpec.name)
    // Switching again before anything was sent: the newest switch is the one that counts,
    // and the context still runs up to the first one, which never went out.
    let earlier = thread.pendingAgentHandoff.flatMap { id in items.lastIndex { $0.id == id } }
    if let earlier, let first = items[earlier].agentSwitch {
      note.from = first.from
      note.fromName = first.fromName
    }
    var marker = ChatItem(kind: .info, text: AgentHandoff.noticeText(note))
    marker.agentSwitch = note
    if let earlier, earlier == items.count - 1 {
      // Nothing happened since the last switch: one row says where the thread went.
      marker.id = items[earlier].id
      replaceRow(marker, at: earlier)
    } else {
      if let earlier, var old = items[earlier].agentSwitch {
        old.superseded = true
        var row = items[earlier]
        row.agentSwitch = old
        replaceRow(row, at: earlier)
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
    // No `onOptionsChange` here: empty options would make the subagent catalog forget an
    // agent's models. The new connection publishes its own (`publishOptions`).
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

  /// A switch sent to a session host that hasn't answered yet (always false in process,
  /// where a switch is immediate).
  public var isSwitchingAgent: Bool { false }

  /// Switch, then pick `model` for the new agent (nil: its default). The new session is still
  /// connecting, so the model is saved on the thread and applied on connect. A session host
  /// sends it only once the host has made the switch (`HostedThreadSession`), so a refused
  /// switch can never set the new agent's model on the old one.
  @discardableResult
  public func switchAgent(to newSpec: AgentSpec, thenModel model: String?) -> Bool {
    guard switchAgent(to: newSpec) else { return false }
    if let model { setModel(model) }
    return true
  }

  /// What the next prompt hands the new agent, if a switch is waiting: the rows before the
  /// switch marker (or, if an older build dropped the marker, everything before `prompt`).
  private func handoffSource(before prompt: String) -> (marker: String, items: [ChatItem], from: String)? {
    guard let marker = thread.pendingAgentHandoff else { return nil }
    let all = reducer.items
    let end = all.firstIndex { $0.id == marker } ?? all.firstIndex { $0.id == prompt } ?? all.count
    let from = all.indices.contains(end) ? all[end].agentSwitch?.fromName : nil
    return (marker, Array(all[..<end]), from ?? "another agent")
  }

  /// The handoff went out with a prompt: clear it and say on the marker what it carried.
  private func handoffDelivered(_ marker: String, _ context: AgentHandoff.Context?) {
    if thread.pendingAgentHandoff == marker { updateThread { $0.pendingAgentHandoff = nil } }
    flushStream()
    guard let i = reducer.items.lastIndex(where: { $0.id == marker }), var note = reducer.items[i].agentSwitch else { return }
    if let context {
      note.sentRows = context.keptRows
      note.totalRows = context.totalRows
    } else {
      note.empty = true
    }
    var item = reducer.items[i]
    item.agentSwitch = note
    replaceRow(item, at: i)
    flushItems()
  }

  public func updateThread(_ change: (inout ThreadInfo) -> Void) {
    change(&thread)
    thread.updated = Date()
    onThreadChange?(thread)
  }

  public static func title(from text: String) -> String {
    let line = text.split(separator: "\n").first.map(String.init) ?? text
    return line.count > 60 ? String(line.prefix(57)) + "…" : line
  }

  // MARK: - Connection

  private func isLive(_ gen: Int, _ a: ACPAgent?) -> Bool {
    gen == generation && agent === a && agent != nil
  }

  /// Forget the current agent/session and invalidate in-flight work.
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
      steering = nil
      defer { (steerWritten, steerReceived) = (false, false) }
      if steerWritten, route != .local, !steerReceived {
        settleUncertain(s.id)
      } else if steerWritten {
        // The agent may have taken it before the connection went: shown as sent, like a
        // turn's prompt.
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
      // A folder that is gone fails here, before any adapter install: installing would take
      // minutes (or fail on its own) only to end in the same refusal.
      if case .unavailable(let reason) = route { throw RemoteError(message: reason) }
      // Another device's folder and adapter are checked there, by the launch script.
      let isLocal = route == .local
      if isLocal, let missing = thread.missingFolderMessage { throw OptionsError(missing) }
      let dir = adapterInstallDir
      let needsInstall = !isLocal ? false : await Task.detached { AdapterInstaller.needsInstall(spec, dir: dir) }.value
      guard !stale() else { return }
      if needsInstall {
        // Direct reporting sessions share adapters with the host and must not race its installer.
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

      // Again: the folder can go while the adapter installs. Starting a process in a folder
      // that is gone fails with "The file doesn't exist".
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
      // HTTP support is known only after initialize. Hidden helpers never
      // receive user tools, even if a provider was inadvertently attached.
      mcpLaunch = nil
      // The servers are programs and private files on this Mac, so an agent on a device gets none.
      if isLocal, !thread.isHidden, !isHandoffSummarizer { a.mcpServers = mcpServersProvider?() ?? [] }
      steeringSupported = a.supportsSteering
      agentVersion = [a.agentInfo?["name"]?.string, a.agentInfo?["version"]?.string]
        .compactMap { $0 }.joined(separator: " ")

      var setup: ACPSessionSetup
      var isNew = false
      // A turn was running on the device when Walrus last had the connection.
      let wasAway = !isLocal && thread.remoteTurn == true
      if let sid = thread.acpSessionID, a.supportsLoad {
        do {
          let copyNotice: String?
          (setup, copyNotice) = try await restoreSession(sid, agent: a, gen: gen)
          guard !stale() else { return a.stop() }
          let replayed = replay?.items ?? []
          replay = nil
          let sampled = items.filter { preConnectIDs.contains($0.id) }
          // The alignment is quadratic in long histories, so it runs off the main actor.
          // Nothing below depends on it until it is back, and the cache is read again
          // afterwards: a prompt queued or edited meanwhile changes rows, and the result
          // is only used if the cached rows are still the ones it was computed from.
          // Updates that arrive meanwhile take the live path: a chunk must not merge into
          // the last cached row.
          reducer.breakMerge()
          var aligned = await Task.detached(priority: .userInitiated) {
            Self.replayAlignment(cache: sampled, replay: replayed)
          }.value
          guard !stale() else { return a.stop() }
          // Chunks queued while waiting aren't in `items` yet, and the `items =` below would
          // drop them.
          flushStream()
          var cache = items.filter { preConnectIDs.contains($0.id) }
          if cache != sampled { aligned = Self.replayAlignment(cache: cache, replay: replayed) }
          // It ended meanwhile. The cache has its beginning and the replay all of it.
          if wasAway, setup.runningTurn == nil, let open = Self.reopeningLastTurn(cache) {
            let whole = Self.replayAlignment(cache: open.items, replay: replayed)
            if whole.sent.contains(open.id) {
              cache = open.items
              // Below the reply that has just been completed, what was never sent.
              aligned = (whole.tail + open.unsent.filter { row in
                // Unless it was: one the device never confirmed can be in what it tells now.
                row.kind != .user || row.dispatched != true || !whole.tail.contains {
                  $0.kind == .user && $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    == row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
              }, whole.sent)
              // A heading with nothing left under it.
              if aligned.tail.last.map({ $0.kind == .info && $0.text == Self.notSentHeader }) == true { aligned.tail.removeLast() }
            }
          }
          let tail = items.filter { !preConnectIDs.contains($0.id) }
          let (extra, sent) = aligned
          if !extra.isEmpty || !sent.isEmpty {
            items = Self.confirmingSent(sent, in: cache) + extra + tail
            reducer.breakMerge()
          }
          if let copyNotice { appendItem(ChatItem(kind: .info, text: copyNotice)) }
        } catch {
          // A session that is only in use still has its memory: keep its id, so the next try
          // can get it back, rather than replacing it with an empty one.
          guard !stale(), agent === a, a.isRunning, !(error is SessionInUse) else { throw error }
          replay = nil
          sessionID = nil
          appendItem(ChatItem(kind: .info,
            text: "Couldn't restore the previous \(spec.name) session (\(Self.describe(error))). Started a new one."))
          setup = try await a.newSession()
          isNew = true
        }
      } else {
        setup = try await a.newSession()
        isNew = true
      }
      guard !stale() else { return a.stop() }
      sessionID = setup.sessionID
      if thread.acpSessionID != setup.sessionID {
        updateThread { $0.acpSessionID = setup.sessionID }
      }
      options = SessionOptions(modes: setup.modes, models: setup.models, configOptions: setup.configOptions)
      newSessionModel = nil
      newSessionSettings = [:]
      if isNew { noteStartValues() }
      publishOptions(refreshCatalog: true)
      isConnected = true
      let statusRequest = thread.isStatusAgent == true ? thread : nil
      // First: an agent in the middle of a turn may not answer about settings until it ends.
      if let running = setup.runningTurn { adopt(running, on: a) }
      await reapplyPreferences(agent: a, session: setup.sessionID, gen: gen)
      guard !stale() else { return a.stop() }
      if let statusRequest { try verifyStatusPreferences(statusRequest) }
      connectTask = nil
      if turnActive {
        flushItems()  // an adopted turn, whose end does the rest
      } else if modeRestoreFailed || preferencesFailed {
        if thread.remoteTurn == true { updateThread { $0.remoteTurn = nil } }  // it ended, whatever else is wrong
        // A follow-up sent while the preferences were being applied would sit
        // in the queue (and hang the parent's wait); a user thread's queue is
        // deliberately held until a mode is picked.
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

  /// `items` with the last turn cut back to its prompt, marked as one whose fate the replay
  /// decides (`replayAlignment`): if it has the prompt, its whole reply follows.
  /// `unsent` are rows below it that were never part of a turn.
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

  /// Joins a turn that has been running on the device without us: the transcript goes back
  /// to its prompt, and the device sends everything since.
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
    if thread.remoteTurn != true { updateThread { $0.remoteTurn = true } }
    a.resumeRunningTurn()
  }

  private struct SessionInUse: LocalizedError {
    let agent: String, reason: String
    var errorDescription: String? {
      "This chat's \(agent) session is open in another app and couldn't be copied (\(reason)). Nothing was lost. Try again, or close it there first."
    }
  }

  /// Load the thread's session, leaving what it replayed in `replay`. One that another client
  /// holds open is copied, and the copy loaded instead (with a `copyNotice` for the chat): the
  /// chat goes on with its whole history and the other client keeps the original.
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
        throw SessionInUse(agent: spec.name, reason: Self.describe(error))
      }
    }
    // The holder may be this chat's own previous process on its way out, so wait a moment
    // before making a copy.
    for delay in [500, 1000, nil] {
      do { return (try await load(sid), nil) } catch {
        guard isLive(gen, a), ACPAgent.isSessionInUse(error) else { throw error }
        guard let delay else {
          guard a.supportsFork else { throw SessionInUse(agent: spec.name, reason: Self.describe(error)) }
          break
        }
        try await Task.sleep(for: .milliseconds(delay))
        guard isLive(gen, a) else { throw CancellationError() }
      }
    }
    let notice = "This chat's \(spec.name) session is open in another app. Walrus continued in a copy with its full history."
    // Making a copy doesn't replay it. Loading it brings in turns added in the other app.
    let made = try await copy()
    do { return (try await load(made.sessionID), notice) } catch {
      guard isLive(gen, a), a.isRunning else { throw error }
      // The adapter closes a session it failed to replay, so that copy is no use now. A new
      // one has the same memory; only the rows from the other app are missing.
      replay = TranscriptReducer()
      return (try await copy(), notice + " Messages added in the other app aren't shown here.")
    }
  }

  /// Drop the task: a preference or read-only mode it depends on couldn't be applied.
  private func failReadOnly(_ msg: String) {
    preferencesFailed = true
    queue.removeAll()
    showError(msg)
  }

  /// Check the original cost choices before releasing a scheduled prompt. Applying a later
  /// option can change an earlier one, and chat's restore logic can discard a stale preference.
  private func verifyStatusPreferences(_ requested: ThreadInfo) throws {
    func require(_ setting: String, _ value: String, choices: [SessionChoice], current: String?) throws {
      let match = setting == "model" ? Self.matchModel(value, in: choices) : Self.matchChoice(value, in: choices)
      guard let id = match, id == current else {
        // A retry of this helper must use the same explicit choices.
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

  /// Re-apply the user's last chosen model/mode after (re)connecting. A mode
  /// that can't be restored holds queued prompts (`modeRestoreFailed`).
  private func reapplyPreferences(agent a: ACPAgent, session sid: String, gen: Int) async {
    modeRestoreFailed = false
    preferencesFailed = false
    // Subagents ask by name ("opus", "high"); nobody is watching to notice a
    // fallback to the defaults, so a value the agent doesn't offer fails the task.
    var problems: [String] = []
    var savedParameters: [String: String] = [:]
    if let m = thread.model {
      if let hit = Self.matchModel(m, in: models) {
        if hit != m { savedParameters = Self.modelParameters(m) }
        if hit != m { updateThread { $0.model = hit } }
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
    // A Cursor model saved with its settings in its id keeps them, unless they were picked since.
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
    // A read-only session (ramble planner) never runs a prompt in a mode that can edit:
    // no plan/read-only mode, or a failed switch, stops the turn instead.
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
          return failReadOnly("Couldn't switch \(spec.name) to its read-only mode: \(Self.describe(error))")
        }
      }
      currentMode = ro
      if thread.mode != ro { updateThread { $0.mode = ro } }
      return
    }
    // A subagent's saved mode that subagents no longer get (an old read-only,
    // manual or plan pick) falls back to auto instead of holding its task.
    if let m = thread.mode, Self.matchMode(m, in: modes) == nil,
      Self.matchChoice(m, in: options.modes) != nil
    {
      updateThread { $0.mode = nil }
    }
    // An agent with no modes at all (Grok) already runs as its own default, which is what a
    // generic "auto" asks for; only a specific or full-access request has nothing to map to.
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
    // A caller can use the agent's display name before its exact mode id is known.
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
          failure = Self.describe(error)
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
          // Nobody is watching to pick a mode, and running in a less restrictive
          // one than asked for isn't safe: drop the task and report back so the
          // caller's wait returns instead of hanging on a held queue.
          queue.removeAll()
          let offered = modes.map(\.id).joined(separator: ", ")
          msg =
            "Couldn't use mode “\(name)” (\(failure)); the task wasn't started. \(spec.name) offers: \(offered)."
        } else {
          msg = "Couldn't restore mode “\(name)” (\(failure)). Messages are on hold: pick a mode to continue."
        }
        // Keep an earlier model/effort failure visible to the caller too.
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
      if thread.model != id { updateThread { $0.model = id } }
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

  /// What each offered model has, from an agent that can say so without selecting them.
  func listModelSettings() async -> [String: [SessionSetting]]? {
    guard let a = agent, isConnected else { return nil }
    let gen = generation
    let listed = await a.cursorModelSettings()
    return isLive(gen, a) ? listed : nil
  }

  /// Select each offered model in turn so `onOptionsChange` reports what each one has. Only for
  /// a session made to find that out, of an agent that keeps the choice to the session.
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
    // A read-only session only ever prompts while the agent reports a read-only mode, so a
    // failed switch (or the agent changing mode) holds prompts instead of running them.
    if preferReadOnlyMode && !inReadOnlyMode { return }
    let msg = queue.removeFirst()
    // A Retry's bubble already has the failed attempt's output under it.
    if !msg.isRetry { moveToEnd(msg.id) }
    turnActive = true
    promptSent = false
    turnDropped = false
    activeMessage = msg
    failedPrompt = nil
    if retryItemID != nil { retryItemID = nil }
    turnStarted = Date()
    lastError = nil
    flushStream()
    reducer.breakMerge()
    setStatus(.working)
    let gen = generation
    // A Retry's prompt already reached this agent once; the handoff went with it then.
    let handoff = msg.isRetry && msg.sent ? nil : handoffSource(before: msg.id)
    var thread = self.thread
    if case .remote(_, let path) = a.route { thread.cwd = path }  // the folder the handoff names
    let toName = spec.name
    Task {
      if self.turnStopped(gen, a) { return }
      do {
        if await self.filesGone(msg, gen, a) { return }
        guard let encoder = a.promptEncoder else { throw RPCConnection.Failure.notRunning }
        let request: RPCConnection.PreparedRequest
        let digests: [Data]?
        var context: AgentHandoff.Context?
        if let handoff {
          // Bounded, but it walks the whole transcript: off the main thread.
          context = await Task.detached(priority: .userInitiated) {
            AgentHandoff.context(items: handoff.items, thread: thread, from: handoff.from, to: toName)
          }.value
          if self.turnStopped(gen, a) { return }
        }
        // The handoff is its own block ahead of the user's. Replays strip it again
        // (`AgentHandoff.strip`), so fingerprints cover only the user's blocks.
        let lead: [JSON] = context.map { [["type": "text", "text": .string($0.text + "\n\n")]] } ?? []
        if msg.attachments.isEmpty {
          request = encoder.encode(sid, blocks: lead + [["type": "text", "text": .string(msg.text)]], item: msg.id)
          digests = nil
        } else {
          // Reading and encoding attachments is slow: off the main thread, and a Stop
          // meanwhile withdraws the prompt before it is written.
          let caps = a.promptCapabilities
          let name = a.agentInfo?["name"]?.string
          let linked: [String]
          let elsewhere = a.route != .local
        (request, digests, linked) = await Task.detached(priority: .userInitiated) {
            let blocks = PromptBuilder.blocks(text: msg.text, attachments: msg.attachments, caps: caps, elsewhere: elsewhere)
            return (encoder.encode(sid, blocks: lead + blocks, item: msg.id), PromptReplay.digests(blocks, agentName: name),
              PromptBuilder.linkedNames(blocks))
          }.value
          if self.turnStopped(gen, a) { return }
          if case .remote(let device, _) = a.route, !linked.isEmpty {
            return self.refuseBeforeSend(msg, reason: Self.unsendable(linked, to: device))
          }
        }
        // On disk as being handed over before it is: a crash from here on leaves a row a
        // later replay can confirm, not one that says the agent never got it.
        if self.markDispatched(msg.id, true, digests: digests), let saved = self.itemsSaved {
          let written = await saved()
          if self.turnStopped(gen, a) { return }
          guard written else {
            self.refuseBeforeSend(msg, reason: "The transcript couldn't be saved.")
            return
          }
        }
        // A file can go while it is read or while the mark is saved (a volume ejected):
        // checked again last, so it is never sent as a dead link.
        if await self.filesGone(msg, gen, a) { return }
        // Queued on the writer in the same main-actor step that marks it sent: a cancel
        // after this is written after the prompt, never ahead of it.
        let sent = a.send(request)
        // Refused before anything was written (the connection closed meanwhile): the agent
        // never had it, so it is neither sent nor resent. `reply()` fails with the reason.
        if sent.accepted {
          self.pendingSubmissions[msg.id]?.written = true
          self.promptSent = true
          let delivered = {
            self.activeMessage?.sent = true
            self.markWritten(msg.id)
            if msg.isRetry, msg.sent { self.noteResent(msg.id, digests: digests) }
            if let handoff { self.handoffDelivered(handoff.marker, context) }
          }
          // Until a device confirms it, the row stays marked as being handed over, so if we
          // quit first the next launch asks the agent's own history whether it arrived.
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

  /// After a suspension in a turn that hasn't written its prompt: true when the turn can't
  /// go on, because the connection was replaced or a Stop dropped it (which ends it here).
  private func turnStopped(_ gen: Int, _ a: ACPAgent) -> Bool {
    guard isLive(gen, a) else { return true }
    guard turnDropped else { return false }
    turnEnded("cancelled")
    return true
  }

  /// Checks `msg`'s files off the main actor (`DraftStore.probeAvailable`, bounded, so a
  /// stalled mount can't freeze the sessions); a check that doesn't answer counts as
  /// missing. True when the turn stops here: the files are gone (the prompt is refused,
  /// see `refuseBeforeSend`), it was stopped meanwhile, or the connection was replaced.
  private func filesGone(_ msg: QueuedMessage, _ gen: Int, _ a: ACPAgent) async -> Bool {
    guard !msg.attachments.isEmpty else { return false }
    let found = await DraftStore.probeAvailable(msg.attachments)
    if turnStopped(gen, a) { return true }
    let missing = found.map { zip(msg.attachments, $0).filter { !$0.1 }.map(\.0) } ?? msg.attachments
    guard !missing.isEmpty else { return false }
    let names = missing.map(\.name).joined(separator: ", ")
    refuseBeforeSend(msg, reason: "\(names) can't be found. Reconnect its volume, or remove it to send without it.")
    return true
  }

  /// The prompt failed before the writer took it. Return it with the queue in submission
  /// order. A Retry keeps its existing bubble and can be tried again after recovery.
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
    case "cancelled": appendItem(ChatItem(kind: .info, text: "Cancelled."))
    case "max_tokens": appendItem(ChatItem(kind: .info, text: "Stopped: output token limit reached."))
    case "max_turn_requests":
      appendItem(ChatItem(kind: .info, text: "Stopped: too many model requests in one turn."))
    case "refusal": appendItem(ChatItem(kind: .info, text: "The agent refused to continue."))
    default: appendItem(ChatItem(kind: .info, text: "Stopped: \(stopReason)."))
    }
    // Follow-ups still waiting were hidden while it ran: below its reply now, in queue order.
    if !belowAdoptedTurn.isEmpty {
      let below = Set(belowAdoptedTurn)
      belowAdoptedTurn = []
      items = items.filter { !below.contains($0.id) } + items.filter { below.contains($0.id) }
    }
    let waiting = queue.filter { !$0.isRetry }.map(\.id)
    if !waiting.isEmpty { moveToTail(waiting) }
    reducer.breakMerge()
    flushItems()
    // Record activity at turn boundaries so session lists can read the index without watching streaming rows.
    if !thread.isHidden { updateThread { $0.remoteTurn = nil } }
    setStatus(.idle)
    onTurnEnd?(thread, stopReason)
    pump()
  }

  /// "Worked 3m 12s" goes on the turn's last reply. Follow-ups queued meanwhile put their
  /// bubbles after it, so the reply is found by when it began, not by being last. The row
  /// is edited in place (one row for a mirror, not a snapshot); a turn with no reply shows nothing.
  private func recordWorked(_ seconds: TimeInterval, since started: Date) {
    guard seconds >= 1, let i = reducer.items.lastIndex(where: { $0.kind == .assistant }),
      reducer.items[i].date >= started
    else { return }
    var item = reducer.items[i]
    item.worked = seconds
    replaceRow(item, at: i)
  }

  /// A Retry of a prompt the agent had already been sent: its history may now hold that turn
  /// twice under the one bubble shown here. The count lets a later `session/load` line the
  /// replay up with the cache instead of appending the second attempt again.
  private func noteResent(_ id: String, digests: [Data]?) {
    flushStream()
    guard let i = reducer.items.lastIndex(where: { $0.kind == .user && $0.id == id }) else { return }
    var item = reducer.items[i]
    item.resent = (item.resent ?? 0) + 1
    if let digests {
      let previous = item.promptDigests ?? []
      item.promptDigests = previous + digests.filter { !previous.contains($0) }
    }
    replaceRow(item, at: i)
  }

  /// What a `session/load` replay adds after the cached transcript: the turns that
  /// continued elsewhere (the agent's own TUI). See `replayAlignment`.
  package nonisolated static func replayTail(cache: [ChatItem], replay: [ChatItem]) -> [ChatItem] {
    replayAlignment(cache: cache, replay: replay).tail
  }

  /// How a `session/load` replay lines up with the cached transcript: `tail` is what it
  /// adds after the cache (turns continued in the agent's own TUI), and `sent` the cached
  /// rows shown as never sent that the replay shows the agent did get.
  ///
  /// The cache is authoritative for what it has; turns are lined up by user-message text,
  /// as `TranscriptReducer.mergeReplay` does, with these differences. A row marked `unsent`
  /// (or still `awaitingSend`) was never a turn and is left out, unless it was `dispatched`:
  /// its process died while handing it to the agent, so it may or may not be a turn, and it
  /// is one exactly when the replay has it there. A prompt Retry sent again (`resent`) may
  /// be in the agent's history once per attempt or only once, so each cached turn takes
  /// one copy of its prompt plus up to that many more.
  ///
  /// The copies are chosen for the whole cache at once: taking every copy a turn may have,
  /// turn by turn, would let a retried "continue" take a later, real "continue" as its copy
  /// and push the rest of the cache off the replay. Every way of lining the whole cache up
  /// is weighed. Each replay prompt a cached turn takes must find its reply in that turn's
  /// replies after the previous copy's (one cached reply is evidence for one attempt only):
  /// found, it counts for the pairing; not found, against; with no reply on either side, it
  /// is neutral. The best weighed alignment wins, then the one that confirms more dispatched
  /// rows, then the one that keeps the most replay turns: a prompt shown twice is better
  /// than a real turn hidden.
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
        // Some agents replay only the caption. It can anchor an already delivered turn,
        // but is no evidence that an interrupted attachment was actually delivered.
        guard !maybeSent(turns[i]), !captions[i].isEmpty else { return false }
      }
      return captions[i] == said[j]
    }

    // What each turn's agent said, whitespace aside: the replies after its prompt, up to
    // the next prompt.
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
    /// The weight of turn `turn` taking replay prompt `prompt`, its reply looked for in the
    /// cached replies from `cursor` on; a match moves `cursor` past it.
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
    // The best way of lining up the first `i` turns so that they end before replay prompt
    // `j`, for every `j` that can be reached (rolled over `i`).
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
          // Old caches lack the embedded bytes. For a required turn in its original
          // position, its recorded reply can corroborate the surviving prompt blocks.
          // Extra retry copies and interrupted sends still need a prompt match.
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
        // The prefix or the reply overlaps, but we can't verify the attachment (e.g.
        // an old embedded file). Keep that part visible if no later cached turn aligns.
        unrecognizedAttachment = j
      }
      reached = next
      if reached.isEmpty { break }
    }
    guard let best = reached.min(by: { a, b in
      a.value.beats(b.value) || (!b.value.beats(a.value) && a.key < b.key)
    }) else {
      // Not the same history from the start: continue after the last cached turn, if
      // the replay has it at all.
      guard let last = turns.lastIndex(where: { !maybeSent($0) }) else { return (replay, []) }
      if let j = said.indices.last(where: { says(last, $0) }) { return (from(j + 1), []) }
      return (unrecognizedAttachment.map(from) ?? [], [])
    }
    // A dispatched row the agent got, last and with nothing under it here: its process
    // died before the reply arrived, so the replay's reply follows it.
    if let (prompt, turn) = best.value.lastDispatched, cached[turn].isEmpty {
      let start = at[prompt] + 1
      return (start < replay.count ? Array(replay[start...]) : [], Set(best.value.sent))
    }
    return (from(best.key), Set(best.value.sent))
  }

  /// `items` with the rows in `ids` shown as sent after all (a replay has them), and the
  /// "Not sent to the agent:" lines left with nothing under them removed.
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

  private func flushStream() {
    guard !pendingUpdates.isEmpty else { return }
    streamTask?.cancel()
    streamTask = nil
    withMutation(keyPath: \.items) {
      var edited = Set<Int>()
      var rebuild = false
      let oldCount = rows.count
      for (kind, update, date) in pendingUpdates {
        switch reducer.apply(kind, update, now: date) {
        case .none: break
        case .row(let i): if i < oldCount { edited.insert(i) }  // else: appended, added below
        case .unknown: rebuild = true
        }
      }
      pendingUpdates.removeAll(keepingCapacity: true)
      let items = reducer.items
      // Row diffing assumes in-place edits + appends. Anything else (a removal, a
      // reorder, an edit we weren't told about the index of) → re-sync every row.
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
        if let onRowEdits {
          var changed = IndexSet(edited)
          changed.insert(integersIn: oldCount..<items.count)
          if !changed.isEmpty { onRowEdits(changed) }
        }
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
      // Only replace a title we generated (never one the user typed).
      let title = Self.title(from: t)
      let auto = items.first { $0.kind == .user }.map { Self.title(from: $0.text) }
      if title != thread.title, thread.title == "New thread" || thread.title == auto {
        updateThread { $0.title = title }
      }
    }
  }

  /// Some adapters publish a mode change during the turn. A disposable read-only
  /// helper must stop as soon as it reports switching to an editing mode.
  private func checkHandoffMode() {
    if isHandoffSummarizer, turnActive, !inReadOnlyMode {
      fail(OptionsError("The summarizer left read-only mode before finishing."), fatal: true)
    }
  }

  /// Parse ACP `session/request_permission` options, preserving missing or non-string kinds
  /// as `"unknown"` so ambiguous options are never mistaken for one-time approvals.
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
      // Reflect the tool call in the transcript as well (it may be the first we hear of it).
      if case .object(var o) = call {
        o["sessionUpdate"] = "tool_call_update"
        call = .object(o)
        pendingUpdates.append((.toolUpdate, call, Date()))
      }
    }
    // The prompt's tool row must exist before the prompt shows: publish now.
    flushStream()
    let opts = Self.parsePermissionOptions(from: params)
    // A restrictive mode blocks blanket auto-approval. Walrus's own bridge tools
    // stay auto-approved in the user's threads (they always were, whatever the
    // mode), but not for a restricted subagent, which could otherwise spawn an
    // unrestricted one.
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
    // Its own id, not the adapter's request id (kept beside it for the reply): that one
    // starts over after a reconnect, where an answer still held for an old prompt, in a
    // notification banner say, would match a new one.
    let prompt = PermissionPrompt(id: UUID().uuidString, tool: tool, options: opts)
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
    var msg = "\(spec.name) exited unexpectedly (status \(status))."
    if case .remote(let device, _) = route {
      msg = RemoteError.explain(status: status, stderr: tail, device: device).message
      if wasConnected, !msg.contains("another Walrus") { msg += "\nYour next message reconnects and picks up the conversation." }
    } else {
      let t = tail.suffix(6).joined(separator: "\n")
      if !t.isEmpty { msg += "\n" + t }
    }
    showError(msg, retrying: failed)
    flushItems()
    setStatus(.error)
    onError?(thread, msg)
  }

  // MARK: - Helpers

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

  /// Every mode the agent advertises, before any subagent narrowing.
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
    // A new connection, a hidden mode, or the same effort list on a different model can
    // supersede the catalog even if the choices displayed by the composer are unchanged.
    if changed || refreshCatalog { onOptionsChange?(self) }
  }

  private func fail(_ error: Error, fatal: Bool) {
    var msg = explainingSignIn(Self.describe(error))
    let tail = agent?.stderrTail ?? []
    if case RPCConnection.Failure.exited = error {
      // already includes stderr
    } else if !tail.isEmpty, !(error is RemoteError) {
      msg += "\n" + tail.suffix(5).joined(separator: "\n")
    }
    declinePermissions()
    let active = activeMessage
    activeMessage = nil
    if turnStarted != nil { turnStarted = nil }
    if !fatal, thread.remoteTurn == true { updateThread { $0.remoteTurn = nil } }
    if fatal {
      let a = agent
      resetConnection()
      if isHandoffSummarizer { a?.terminateNow(grace: 0.1) } else { a?.stop() }
    }
    let failed = holdForRetry(active, clearingQueue: fatal)
    showError(msg, retrying: failed)
    flushItems()
    setStatus(.error)
    onError?(thread, msg)
    if !fatal { pump() }
  }

  /// Answer every pending permission prompt with a refusal, as a turn ends or stops.
  private func declinePermissions() {
    for p in permissions { agent?.respondPermission(p.id, optionID: nil) }
    permissions.removeAll()
    permission = nil
  }

  /// `failed` is the prompt a failed turn or connection interrupted: what Retry would
  /// resend, offered under this error row.
  private func showError(_ msg: String, retrying failed: QueuedMessage? = nil) {
    let item = ChatItem(kind: .error, text: msg)
    lastError = msg
    appendItem(item)
    if let failed {
      failedPrompt = failed
      retryItemID = item.id
    }
  }

  /// A mode the agent accepted releases prompts held by an earlier failed restore.
  /// Returns whether one was held.
  @discardableResult
  private func clearModeRestoreFailure() -> Bool {
    guard modeRestoreFailed else { return false }
    modeRestoreFailed = false
    lastError = nil
    if status == .error { setStatus(.idle) }
    return true
  }

  private static func unsendable(_ names: [String], to device: RemoteDevice) -> String {
    "\(names.joined(separator: ", ")) can't be sent to \(device.displayName). Only images and text files go with a message to another device."
  }

  private func reportSetterError(_ what: String, _ error: Error) {
    showError("Couldn't change \(what): \(Self.describe(error))")
    flushItems()
  }

  static func describe(_ error: Error) -> String {
    switch error {
    case let e as RPCError: return e.description
    case let e as RPCConnection.Failure: return e.description
    case let e as ACPAgent.LaunchError: return e.description
    case let e as AdapterInstaller.InstallError: return e.description
    default: return error.localizedDescription
    }
  }

  /// `message`, with what to do when an agent on a device isn't signed in there.
  private func explainingSignIn(_ message: String) -> String {
    guard case .remote(let device, _) = route,
      message.range(of: #"auth[a-z_ ]*(required|failed|error)|not (logged|signed) in|log ?in|unauthorized|api key"#,
        options: [.regularExpression, .caseInsensitive]) != nil
    else { return message }
    let cli = CommandLine.split(spec.tuiCommand ?? spec.id).first ?? spec.id
    let login = (device.port.map { "-p \($0) " } ?? "") + device.destination
    return message + "\n\(spec.name) may not be signed in on \(device.displayName). In Terminal, run: ssh -t \(login) \(cli)\nSign in there, then try again."
  }

  private func appendItem(_ item: ChatItem) {
    flushStream()
    withMutation(keyPath: \.items) {
      appendRow(item)
      // A queued follow-up isn't where the turn's output ends (see `waitingIDs`).
      if !isWaiting(item) { reducer.breakMerge() }
      publishSummary()
    }
    onRowEdits?(IndexSet(integer: rows.count - 1))
  }

  /// The host streams in-place edits and appends. Keep existing row identities and
  /// avoid scanning or reindexing the whole transcript on each token batch.
  func applyHostedRows(_ change: SessionChange) {
    if change.full {
      items = (0..<change.count).compactMap { change.edits[$0] }
      return
    }
    guard !change.edits.isEmpty else { return }
    withMutation(keyPath: \.items) {
      for i in change.edits.keys.sorted() {
        guard let item = change.edits[i] else { continue }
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

  /// Tests drive the mirror path with `source`'s rows, as the host would send them.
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

  private func scheduleSave() {
    guard saveTask == nil else { return }
    saveTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 1_000_000_000)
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

  /// Resolve a requested mode to one `modes` offers by id or name, ignoring
  /// case and punctuation ("Accept Edits" → "accept-edits"). Deliberately no
  /// synonyms: e.g. one agent's "plan" doesn't enforce another's "read-only".
  /// A match that would change `isRestrictiveMode` (which drives auto-approval)
  /// is refused.
  /// The generic names `auto` and `full-access` (and their usual synonyms) resolve
  /// to the agent's own auto / full-access mode, so callers needn't know that Codex
  /// calls them `agent` and `agent-full-access`.
  nonisolated public static func matchMode(_ requested: String, in modes: [SessionChoice]) -> String? {
    if let id = matchChoice(requested, in: modes) {
      return isRestrictiveMode(id) == isRestrictiveMode(requested) ? id : nil
    }
    let want = norm(requested)
    if autoModeAliases.contains(want) { return preferredAutoModeID(in: modes) }
    if fullAccessModeAliases.contains(want) { return fullAccessModeID(in: modes) }
    return nil
  }

  /// A generic "auto" for an agent that advertises no modes at all (Grok): it already runs as
  /// its own default, so there is nothing to switch. Full-access still has nothing to map to.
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

  /// Resolve a requested value (model, effort level, …) to one `choices` offers:
  /// exact id first, then id or name ignoring case and punctuation.
  public nonisolated static func matchChoice(_ requested: String, in choices: [SessionChoice]) -> String? {
    if let exact = choices.first(where: { $0.id == requested }) { return exact.id }
    let want = norm(requested)
    guard !want.isEmpty else { return nil }
    return choices.first { norm($0.id) == want || norm($0.name) == want }?.id
  }

  /// `matchChoice` for models, also finding a Cursor model saved while its settings were
  /// part of the id (`grok-4.7[effort=high,fast=true]`, now `grok-4.7`).
  public nonisolated static func matchModel(_ requested: String, in models: [SessionChoice]) -> String? {
    matchChoice(requested, in: models) ?? modelWithoutParameters(requested).flatMap { matchChoice($0, in: models) }
  }

  /// `id` without a trailing `[key=value,…]` or `[]`; nil when it has none. Claude's `opus[1m]` is a
  /// different model, not a parameter, so it is left alone.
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

  /// Resolve a requested setting key to an advertised option: its id, its name
  /// or its category. `"effort"` (and `"reasoning"` / `"thinking"`) name the
  /// `thought_level` option, which each agent ids differently (claude `effort`,
  /// codex `reasoning_effort`, agy `thought_level`).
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

  /// The same, given the value too: an on/off "thinking" is Cursor's Thinking, not a level.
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

  /// The agent's own auto mode: Claude and agy `auto`, Codex `agent` ("Approve for me").
  /// Falls back to accept-edits for other ACP agents; nil keeps the agent's default.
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

  /// The mode that skips permission prompts entirely (Claude `bypassPermissions`,
  /// Codex `agent-full-access`). Nil when the agent has none (agy).
  nonisolated public static func fullAccessModeID(in modes: [SessionChoice]) -> String? {
    modes.first { mode in
      [mode.id, mode.name].map(norm).contains { l in
        l.contains("bypass") || l.contains("fullaccess") || l.contains("yolo") || l.contains("dangerous")
      }
    }?.id
  }

  /// codex-acp names its permission presets differently from Codex's own
  /// `/permissions` menu ("Auto review" is the CLI's "Approve for me"). Show the
  /// CLI's names and order so the picker matches what Codex users know; ids are
  /// unchanged, so saved modes and set_mode still work.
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

  /// Modes Walrus offers for a session, in the agent's order. A user-driven
  /// session gets everything the agent has. Subagents run unattended, so they get
  /// only the agent's auto mode (the one with the background reviewer) and its
  /// full-access mode; an orchestrator that wants a read-only pass says so in the prompt.
  nonisolated public static func offeredModes(_ modes: [SessionChoice], subagent: Bool) -> [SessionChoice] {
    guard subagent else { return modes }
    let keep = Set([preferredAutoModeID(in: modes), fullAccessModeID(in: modes)].compactMap { $0 })
    return modes.filter { keep.contains($0.id) }
  }

  /// Known plan / read-only modes, matched exactly by id or name (ignoring case and
  /// punctuation). Loose matching would accept modes like "Plan and execute".
  nonisolated public static func isReadOnlyMode(_ mode: SessionChoice) -> Bool {
    let known: Set<String> = ["plan", "planmode", "readonly", "readonlymode"]
    return [mode.id, mode.name].contains { known.contains(norm($0)) }
  }

  /// A mode that plans or reads without editing (plan first). Nil when none is offered.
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
    // Cursor's shape is matched only on MCP-like calls (kind "other" or none), never a
    // shell / edit / fetch request that happens to carry a similar title.
    let kind = (tool?.kind ?? params["toolCall"]?["kind"]?.string)?.lowercased()
    let mcpKind = kind == nil || kind == "other"
    return candidates.contains { s in
      s.contains("mcp__walrus__") || s.contains("mcp_walrus_") || s.contains("mcp.walrus.")
        || s.hasPrefix("walrus:") || (mcpKind && isCursorWalrusTool(s))
    }
  }

  /// Cursor titles MCP calls `<server>-<tool>: <tool>`. Only Walrus's own tool names count,
  /// so a shell command that merely starts with `walrus-` (`walrus-tests`) isn't approved.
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
