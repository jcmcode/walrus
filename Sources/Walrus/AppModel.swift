import AppKit
import Foundation
import Observation
@preconcurrency import UserNotifications
import WalrusBrowser
import WalrusCore

@MainActor
@Observable
final class AppModel {
  private nonisolated static let snapshotStoreDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("walrus-snapshot-state-\(UUID().uuidString)")

  /// A fresh index also keeps a previous snapshot's terminal layout from being restored.
  static let shared: AppModel = {
    guard Snapshots.isIsolatedRun else { return AppModel() }
    // An isolated run must never npm-install into the real adapters folder (it would race the
    // installed app's host): a missing adapter fails the run instead.
    AdapterInstaller.refuseInstalls(
      "This isolated run doesn't install agent adapters. Install it from the Walrus app (or run it once) first.")
    RemoteConnection.refuse("This isolated run doesn't connect to other devices.")
    let tmp: URL
    if StatusE2E.requested != nil {
      StatusE2E.prepareRoot()
      tmp = StatusE2E.storeDir
    } else {
      tmp = snapshotStoreDir
      atexit { try? FileManager.default.removeItem(at: AppModel.snapshotStoreDir) }
    }
    let model = AppModel(
      store: Store(stateURL: tmp.appendingPathComponent("state.json"), threadsDir: tmp.appendingPathComponent("threads")))
    if StatusE2E.requested != nil { model.statusWorkDir = StatusE2E.helperDir }
    return model
  }()

  /// Nil in isolated runs, which neither read nor save the user's view state.
  static let viewDefaults: UserDefaults? = Snapshots.isIsolatedRun ? nil : .standard

  @ObservationIgnored private(set) var sessionHost: SessionHostClient?
  /// Set while there is no working host: chats can't start until `reconnectSessionHost` gets one.
  private(set) var sessionHostError: String?
  private(set) var reconnectingHost = false
  /// Being started by a reconnect. Quitting or updating meanwhile gives it up.
  @ObservationIgnored private var pendingSessionHost: SessionHostClient?
  /// False when the host's program itself is missing: only a new launch can help.
  var offersHostReconnect: Bool { sessionHostError != nil && (sessionHost != nil || Snapshots.isIsolatedRun) }
  /// For snapshots: as with a lost host, or back to normal.
  func previewHostStopped(_ stopped: Bool, reconnecting: Bool = false) {
    guard Snapshots.isIsolatedRun else { return }
    sessionHostError = stopped ? (reconnecting ? Self.hostReconnecting : Self.hostStopped) : nil
    reconnectingHost = reconnecting
  }
  @ObservationIgnored private var hostReconnects = HostReconnects()
  /// Chats that were working when the link was lost.
  @ObservationIgnored private var interruptedThreads: Set<UUID> = []
  var sessionHostUpdatePending = false
  @ObservationIgnored private var nextHostUpdateCheck = Date.distantPast
  @ObservationIgnored private var didHandOff = false
  /// A late host reply for a deleted subagent would read as a new child and save it again.
  @ObservationIgnored private var deletedThreadIDs: Set<UUID> = []

  /// Rows read these rather than `config`, so most Settings edits don't re-render them.
  private(set) var agentNames: [String: String] = [:]
  func agentName(_ id: String) -> String { agentNames[id] ?? id }
  private static func agentNames(_ config: WalrusConfig) -> [String: String] {
    Dictionary(config.agents.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
  }

  var config: WalrusConfig {
    didSet {
      let look = ChatIconLook(config)
      if look != chatIconLook { chatIconLook = look }
      let agentsEdited = oldValue.agents != config.agents
      if agentsEdited {
        let names = Self.agentNames(config)
        if names != agentNames { agentNames = names }
        agentsChanged(from: oldValue.agents)
        statusOffersGeneration = UUID()
        statusOffersTask?.cancel()
        statusOffersTask = nil
        refreshOffersAfterEdit(from: oldValue.agents)
      }
      if oldValue.remoteDevicesEnabled != config.remoteDevicesEnabled { allowDeviceErrands() }
      if oldValue.devices != config.devices || oldValue.remoteDevicesEnabled != config.remoteDevicesEnabled {
        // Sessions run here (no host) follow an edited or removed device too.
        for s in sessions.values { s.configurePermissions(config: config, project: project(for: s.thread)) }
      }
      if oldValue.status != config.status { statusConfigChanged(from: oldValue.status) }
      if oldValue.island != config.island { configureIsland() }
      // GUI-only preferences can change without a synchronous session-host RPC.
      var previous = oldValue
      previous.status = config.status
      previous.island = config.island
      previous.themeSurfaces = config.themeSurfaces
      previous.externalEditor = config.externalEditor
      previous.editor = config.editor
      previous.notifyNeedsInput = config.notifyNeedsInput
      previous.notifyFinished = config.notifyFinished
      previous.notifyErrors = config.notifyErrors
      previous.unifiedByDefault = config.unifiedByDefault
      previous.unifiedWorktreeByDefault = config.unifiedWorktreeByDefault
      if (sessionHost != nil && previous != config) || oldValue.bridgeEnabled != config.bridgeEnabled {
        // Agent edits arrive per keystroke from Settings; the host only needs the settled spec.
        var otherThanAgents = previous
        otherThanAgents.agents = config.agents
        if agentsEdited, otherThanAgents == config {
          scheduleAgentEditEffects(bridge: true)
        } else {
          syncSubagentBridge()
        }
      }
      // Open pages follow the setting right away, not at the agent's next call.
      if oldValue.browserAllowExternal != config.browserAllowExternal {
        browsers.allowExternal = config.browserAllowExternal
      }
      if oldValue.subagentAutoApprove != config.subagentAutoApprove {
        for s in sessions.values where s.thread.isSubagent {
          s.autoApprovePermissions = config.subagentAutoApprove && !s.hasRestrictiveMode
        }
      }
      if oldValue.githubPolling != config.githubPolling
        || oldValue.githubPollInterval != config.githubPollInterval
      {
        startGitHubPolling()
      }
      if oldValue.appIcon != config.appIcon
        || (config.appIcon.palette == AppIconSettings.accentPalette && oldValue.accentHex != config.accentHex)
      {
        AppIconApplier.apply(config.appIcon, accentHex: config.accentHex)
      }
      if oldValue.currentSurface != config.currentSurface || oldValue.componentFinish != config.componentFinish
        || oldValue.accentHex != config.accentHex || oldValue.appearance != config.appearance
        || oldValue.monoFont != config.monoFont || oldValue.compact != config.compact
        || oldValue.terminalUsesGhosttyConfig != config.terminalUsesGhosttyConfig
        || oldValue.terminalFontSize != config.terminalFontSize
      {
        Theme.apply(config)
      }
    }
  }
  var projects: [Project] = [] {
    didSet {
      // The host uses project roots for permissions. Sidebar edits only need a store write.
      if sessionHost != nil, !projects.elementsEqual(oldValue, by: { $0.id == $1.id && $0.path == $1.path && $0.remote == $1.remote && $0.copies == $1.copies }) {
        syncSubagentBridge()
      }
      // A device chat finds it through its project: relinked, it connects; unlinked, it stops.
      for p in projects where p.isRemote || p.copies != nil || oldValue.contains(where: { $0.id == p.id && $0.copies != nil }) {
        guard let old = oldValue.first(where: { $0.id == p.id }), old.copies != p.copies || old.remote != p.remote else { continue }
        for s in sessions.values where s.thread.projectID == p.id && s.thread.isRemote {
          s.configurePermissions(config: config, project: p)
        }
      }
      // Keep a valid active project (projects assigned directly, e.g. snapshots).
      if spaces.active.map({ id in !projects.contains { $0.id == id } }) ?? true, let first = projects.first {
        spaces.activate(first.id)
      }
      // Published only when the set changes, so editing a project leaves chat rows alone.
      let unified = Set(projects.flatMap { $0.unifiedThreads ?? [] })
      if unified != unifiedThreadIDs { unifiedThreadIDs = unified }
    }
  }
  /// The app icon a unified chat shows (`AppIconMark`), apart from the rest of `config`.
  private(set) var chatIconLook = ChatIconLook(WalrusConfig())
  private(set) var unifiedThreadIDs: Set<UUID> = []
  var threads: [ThreadInfo] = [] {
    didSet {
      let indexed = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      for id in threadsByID.keys where indexed[id] == nil {
        worktreeChanges.note(old: threadsByID[id], new: nil)
        withMutation(keyPath: \Self.[thread: id]) { threadsByID[id] = nil }
      }
      // Compares one record per id instead of hashing every ThreadInfo on each mutation.
      var changed: Set<UUID> = []
      for (id, thread) in indexed where threadsByID[id] != thread {
        changed.insert(id)
        worktreeChanges.note(old: threadsByID[id], new: thread)
        withMutation(keyPath: \Self.[thread: id]) { threadsByID[id] = thread }
      }
      updateSidebarThreads()
      if let sessionHost, !changed.isEmpty {
        sessionHost.index(threads.filter {
          changed.contains($0.id) && $0.isStatusAgent != true && sessions[$0.id] == nil
        })
      }
    }
  }
  @ObservationIgnored private var threadsByID: [UUID: ThreadInfo] = [:]
  private struct DeliveryThreads {
    var byID: [UUID: ThreadInfo] = [:]
    var additions: [UUID] = []
  }
  @ObservationIgnored private var deliveryThreads: DeliveryThreads?
  @ObservationIgnored private var projectThreads: [UUID: [ThreadInfo]] = [:]
  @ObservationIgnored private var sidebarOrderCache: [UUID: (order: [UUID]?, pins: [UUID]?, threads: [ThreadInfo])] = [:]
  @ObservationIgnored private var childThreadsByParent: [UUID: [ThreadInfo]] = [:]
  private(set) var archivedThreads: [ThreadInfo] = []

  /// One workspace layout per project; only the active project's is on screen.
  private(set) var spaces = ProjectSpaces() {
    didSet {
      if activeProjectID != spaces.active {
        activeProjectID = spaces.active
        terminalFilled = false  // filled over the project left, not over this one's work
        readerExpanded = false
      }
      let next = spaces.current.active
      if next != nil, let dock = spaces.active.flatMap({ markdownDocks[$0] }) { dock.chatOpened() }
      // A different chat takes its checkout with it; a companion or project switch keeps the pin.
      if oldValue.active == spaces.active, let last = oldValue.current.active, last != next,
        let next, threadInfo(for: next) != nil, markdownDock?.checkout != nil
      { markdownDock?.checkout = nil }
      if let next, recentPanes.first != next {
        recentPanes.removeAll { $0 == next }
        recentPanes.insert(next, at: 0)
        if recentPanes.count > 32 { recentPanes.removeLast() }
      }
      // Focus and divider moves change the layouts too; only stash changes matter here.
      let key = spaces.layouts.mapValues { StashKey(shown: $0.threadIDs, stash: $0.stash) }
      if key != lastStashKey {
        lastStashKey = key
        refreshStashedTerminals()
      }
      guard highlightedPaneID != next else { return }
      if let previous = highlightedPaneID {
        withMutation(keyPath: \Self.[selected: previous]) { highlightedPaneID = nil }
      }
      if let next { withMutation(keyPath: \Self.[selected: next]) { highlightedPaneID = next } }
    }
  }
  @ObservationIgnored private var highlightedPaneID: UUID?
  /// Most recent first: opening a chat replaces the last chat, not a standalone terminal.
  @ObservationIgnored private var recentPanes: [UUID] = []
  /// Browser pages the user detached: re-showing one must not make it a companion again.
  @ObservationIgnored private var detachedBrowsers = Set<UUID>()
  /// Terminal sessions whose close (`confirmEndingTerminals`) is waiting on tmux or its alert.
  @ObservationIgnored var pendingTerminalCloses = Set<String>()
  /// Chats with terminals stashed off screen. Each row observes only its own entry.
  @ObservationIgnored private var stashedTerminalOwners = Set<UUID>()

  subscript(hasStashedTerminal id: UUID) -> Bool {
    access(keyPath: \Self.[hasStashedTerminal: id])
    return stashedTerminalOwners.contains(id)
  }

  /// Cheap to compare, unlike the layout, which changes on every focus change and divider drag.
  private struct StashKey: Equatable {
    let shown: [UUID]
    let stash: [UUID: WorkspaceNode]
  }
  @ObservationIgnored private var lastStashKey: [UUID: StashKey]?

  /// Notifies only the rows whose answer changed.
  func refreshStashedTerminals() {
    var next = Set<UUID>()
    let store = ScratchStore.shared
    for layout in spaces.layouts.values {
      let shown = layout.threadIDs
      for (owner, panes) in layout.stash where !shown.contains(owner)
        && panes.threadIDs.contains(where: { $0 != owner && store.entry($0)?.item.isTerminal == true }) {
        next.insert(owner)
      }
    }
    // Terminals of an archived chat (kept for its return) live only in the scratch store.
    let reachable = spaces.allPaneIDs
    for entry in store.entries where !entry.windowed && entry.item.isTerminal {
      if let owner = entry.ownerThread, !reachable.contains(entry.id), threadInfo(for: owner)?.archived == true {
        next.insert(owner)
      }
    }
    guard next != stashedTerminalOwners else { return }
    let changed = next.symmetricDifference(stashedTerminalOwners)
    stashedTerminalOwners = next
    for id in changed { withMutation(keyPath: \Self.[hasStashedTerminal: id]) {} }
  }

  /// Each sidebar button observes only its own selection ring.
  subscript(selected id: UUID) -> Bool {
    access(keyPath: \Self.[selected: id])
    return highlightedPaneID == id
  }
  /// The active project's layout (what the workspace view shows).
  private(set) var workspace: WorkspaceLayout {
    get { spaces.current }
    set { spaces.current = newValue }
  }
  /// Changes only when navigation crosses a project boundary, for project lists and headers.
  private(set) var activeProjectID: UUID?
  var activeProject: Project? { project(activeProjectID) }
  /// The active pane's thread. Selecting one of another project switches to that project first.
  var selection: UUID? {
    get { workspace.active }
    set {
      if let newValue { bringForward(newValue) } else { quietPane = nil }
    }
  }
  /// A chat about to be mounted that must not take the keyboard: the user is still in the code.
  @ObservationIgnored var quietPane: UUID?

  /// `focus: false` leaves the keyboard, and any board opened meanwhile, alone: an answer asked for
  /// from the code is read while working on it.
  func bringForward(_ id: UUID, focus: Bool = true) {
    if focus {
      quietPane = nil
      TranscriptCommands.shared.userActed(goingTo: id)
      leaveBoards()  // Picking a session returns to the workspace.
    }
    guard let projectID = paneProject(id), projects.contains(where: { $0.id == projectID }) else { return }
    guard id != workspace.active || projectID != spaces.active else {
      // Already in front, but behind the editor: picking it means seeing it.
      if codeHidesPanes {
        revealPanes()
        if focus { focusPaneContent(id) }
      }
      return
    }
    // Behind a board nothing is mounted now, and by then the user has come to the chat.
    if !focus, showingWorkspace, projectID != spaces.active || !workspace.threadIDs.contains(id) { quietPane = id }
    spaces.open(id, in: projectID, replacing: navigationTarget(in: projectID))
    revealPanes()
    if focus { focusPaneContent(id) }
    persist()
  }

  /// The visible pane whose group a newly opened pane replaces: the active chat (or its companion),
  /// else the chat last used, so a standalone terminal stays beside the chats it serves.
  private func navigationTarget(in project: UUID) -> UUID? {
    let layout = spaces.layout(for: project)
    let shown = layout.threadIDs
    guard let active = layout.active, shown.contains(active) else { return layout.active }
    if threadInfo(for: active) != nil || layout.owner(of: active) != nil { return active }
    return recentPanes.first { shown.contains($0) && threadInfo(for: $0) != nil } ?? active
  }

  /// Live running / needs-input / unread counts (refreshed with activity).
  var projectActivity: [UUID: ProjectActivity] = [:]
  /// For navigation, not pane clicks, so a click into a terminal keeps its focus.
  private(set) var composerFocus: ComposerFocusRequest?
  struct ComposerFocusRequest: Equatable {
    let thread: UUID
    let token = UUID()
  }
  func focusComposer(_ id: UUID) {
    guard !codeHidesPanes else { return }  // see `revealPanes`
    TerminalCache.shared.forgetFocus()
    if quietPane == id { quietPane = nil }
    releaseMarkdownFocus()
    TranscriptCommands.shared.userActed(goingTo: id)
    // A message is being opened, which leaves the keyboard to its find bar.
    guard !TranscriptCommands.shared.claimsKeyboard(id) else { return }
    composerFocus = ComposerFocusRequest(thread: id)
    // The next key can arrive before SwiftUI sees the request. It must
    // never change a file or execute a partial command in the old shell.
    guard selection == id, paneAcceptsInput(id), let window = mainWindow, window.attachedSheet == nil,
      let previous = window.firstResponder, previous is CodeTextView || previous is WalrusTerminalView,
      (previous as? NSTextInputClient)?.hasMarkedText() != true else { return }
    if let editor = composerPeers.editor(for: id, in: window), editor.canReceiveInput {
      window.makeFirstResponder(editor)
    }
    if window.firstResponder === previous { window.makeFirstResponder(nil) }
  }

  /// A pane change and a terminal shortcut can land before either renders.
  /// The first request must no longer be delivered to a newly mounted composer.
  func releaseComposerFocus() {
    if composerFocus != nil { composerFocus = nil }
  }

  var lastAgent: String?
  /// Enabled agents installed on this Mac; nil until probed.
  private(set) var readyAgentIDs: Set<String>? = nil
  @ObservationIgnored private var lastReadinessRefresh: Date?
  /// Every configured agent whose CLI is on this Mac (nil until the first probe).
  private(set) var installedAgentIDs: Set<String>? = nil
  @ObservationIgnored private var readinessTask: Task<Void, Never>?
  @ObservationIgnored let usageMonitor: UsageMonitor
  @ObservationIgnored let messageSearch: MessageSearchStore
  var savedTranscript: ThreadInfo?
  /// Tokens and API-price cost per agent, model and project (Settings > Usage).
  @ObservationIgnored let tokenUsage = TokenUsageStore(url: Snapshots.isIsolatedRun ? nil : TokenUsageStore.defaultURL)
  /// Isolated runs get no providers, so they never start a real agent.
  @ObservationIgnored let bankedResets = BankedResetStore(
    providers: Snapshots.isIsolatedRun ? [] : nil, hub: UsageHub.shared)
  let projectSkills: ProjectSkills
  let sharedMCP: MCPSettings
  /// Isolated runs get an ephemeral bridge key, private socket path and temp staging dir: they must
  /// not touch the real `bridge.key`, socket or `bridge-sessions`.
  @ObservationIgnored let subagentCoordinator =
    Snapshots.isIsolatedRun
    ? SubagentCoordinator(
      bridge: SubagentBridgeServer(
        socketPath: FileManager.default.temporaryDirectory
          .appendingPathComponent("walrus-isolated-\(getpid()).sock").path,
        secretKey: SubagentBridgeServer.randomKey()),
      catalogURL: nil,
      stagingBaseDir: FileManager.default.temporaryDirectory
        .appendingPathComponent("walrus-isolated-sessions-\(getpid())"))
    : SubagentCoordinator(
      bridge: SubagentBridgeServer(socketPath: nil, keyFileURL: Paths.bridgeKeyFile),
      catalogURL: Paths.agentCatalogURL,
      stagingBaseDir: Paths.bridgeSessionsDir)
  /// Here so panes can show them, whether the bridge runs in this process or the session host.
  let browsers = BrowserManager()

  // Panels
  /// The terminal panel (`showTerminal`, `terminalFillsContent`). Not saved: a launch starts on the work.
  var terminalOpen = false
  var terminalFilled = false
  /// The keyboard came to the terminal from the editor, and goes back there.
  @ObservationIgnored var terminalFromEditor = false
  /// The command being put in a terminal (`runInTerminal`); the next one waits for it.
  @ObservationIgnored var terminalRun: Task<Void, Never>?
  /// What each checkout can run, as last read (`refreshProjectCommands`).
  var projectCommands: [String: [ProjectCommand]] = [:]
  var savedCommandsEditor: SavedCommandsRequest?
  var showDiff = false
  /// The inspector claims much more width, for reading rendered documents.
  var inspectorWide = false
  enum PaletteScope { case all, files }
  var paletteScope: PaletteScope?
  var showPalette: Bool {
    get { paletteScope != nil }
    set { paletteScope = newValue ? .all : nil }
  }

  func togglePalette(_ scope: PaletteScope) {
    if !showPalette { showMainWindow() }
    paletteScope = paletteScope == scope ? nil : scope
  }
  var showCheckouts = false
  var switchingCheckout: String? {
    didSet {
      guard switchingCheckout == nil, let root = oldValue else { return }
      for session in sessions.values where session.hasPendingPrompts && Git.inCheckout(session.thread.cwd, root: root) {
        session.resumeAfterCheckoutChange()
      }
    }
  }
  var switchedCheckout: (cwd: String, revision: UUID)?
  /// The Git operation being reviewed (see `GitOperationSheet`).
  var gitOperationRequest: GitOperationRequest?
  var gitOperationOutcome: GitOperationOutcome?
  /// Changes after every Git operation Walrus ran, so an open branch graph reads again.
  var gitRevision = UUID()
  /// Presents the Cross-Agent Subagents setup flow (first-run or reopened from Settings / ⌘K).
  var showSubagentSetup = false
  /// The "Set Up Walrus" checklist of tools the app needs on this Mac (`SetupSheet`).
  var showSetup = false
  /// What this Mac is missing, refreshed with the agent probe. nil until the first check.
  var setupReport: SetupReport?
  /// Mirrors `subagentCoordinator.bridge.isRunning` so views can observe it.
  private(set) var subagentBridgeRunning = false
  /// Non-nil: the detail area shows this project's GitHub issues & PRs.
  var githubProject: UUID?
  /// The sidebar lists every project's open threads, newest first (its Threads tab), rather
  /// than the open project's chats.
  var showsThreadList = AppModel.viewDefaults?.bool(forKey: "sidebarThreadList") ?? false {
    didSet { Self.viewDefaults?.set(showsThreadList, forKey: "sidebarThreadList") }
  }
  /// Sends the file and lines open in the editor with each message (`EditorContextChip`).
  var sendsEditorContext = AppModel.viewDefaults?.bool(forKey: "composerEditorContext") ?? false {
    didSet { Self.viewDefaults?.set(sendsEditorContext, forKey: "composerEditorContext") }
  }
  /// Autocomplete, errors and go to definition in the editor (Settings › General).
  var usesLanguageServers = AppModel.viewDefaults.map { $0.object(forKey: "editorLanguageServers") as? Bool ?? true } ?? false {
    didSet {
      Self.viewDefaults?.set(usesLanguageServers, forKey: "editorLanguageServers")
      if !usesLanguageServers { languageServers.stopAll() }
    }
  }
  /// Projects the user turned it on for. Several servers run what a project's files tell them to
  /// (build scripts, plugins), so opening a file never starts one.
  var intelligentProjects = Set(
    (AppModel.viewDefaults?.stringArray(forKey: "editorLanguageServerProjects") ?? []).compactMap(UUID.init(uuidString:)))
  {
    didSet {
      Self.viewDefaults?.set(intelligentProjects.map(\.uuidString).sorted(), forKey: "editorLanguageServerProjects")
    }
  }
  @ObservationIgnored private(set) lazy var languageServers = LanguageServers()
  /// Saved tabs this launch couldn't read. Written back, not forgotten.
  @ObservationIgnored var unrestoredTabs: [UUID: EditorTabs] = [:]
  /// Places left by "Go to Definition", for Go Back (⌃-).
  @ObservationIgnored var editorTrail: [EditorPlace] = []
  /// Unsent "Ask Agent" questions by file, kept across closing or renaming a tab and quitting.
  @ObservationIgnored var unsentAsks: [String: String] =
    AppModel.viewDefaults?.dictionary(forKey: "editorUnsentAsks") as? [String: String] ?? [:]
  {
    didSet { Self.viewDefaults?.set(unsentAsks, forKey: "editorUnsentAsks") }
  }
  /// Worktrees of deleted threads: no editor tab may write there (`writeBlocker`).
  @ObservationIgnored var checkoutsBeingDeleted: Set<String> = []
  /// Non-nil: the detail area shows this project's branch graph.
  var gitGraphProject: UUID?
  /// That screen shows the code map instead of the branches.
  var graphShowsCode = false
  /// The last code map, kept so coming back from the editor finds it as it was left.
  @ObservationIgnored var codeMap: CodeMapModel?
  /// Non-nil: a new unified chat's composer shows. No thread exists until its first message.
  var newChatProject: UUID?
  /// Projects whose new chat is starting: shows progress and blocks double sends.
  var newChatStarting: Set<UUID> = []
  /// Bumped when `newChatAttachments` was changed from outside the new chat on screen.
  var newChatTrayRevision = 0
  /// The last failed new-chat send per project, shown in its composer until the next send.
  var newChatErrors: [UUID: String] = [:]
  /// Saved with the drafts, by project. Not observed: only the new-chat view reads it, on appear.
  @ObservationIgnored var newChatDrafts: [UUID: String] = [:] { didSet { saveNewChats() } }
  /// True while handing off `newChatAttachments`, so `didSet` doesn't discard the staged files.
  @ObservationIgnored private var takingNewChatAttachments = false
  /// Saved like `newChatDrafts`. Staged copies are discarded when replaced or removed.
  @ObservationIgnored var newChatAttachments: [UUID: [Attachment]] = [:] {
    didSet {
      saveNewChats()
      guard !takingNewChatAttachments else { return }
      var seen = Set((Array(newChatAttachments.values) + draftAttachments.values).joined().map(\.path))
      let removed = oldValue.values.joined().filter { seen.insert($0.path).inserted }
      guard !removed.isEmpty else { return }
      Task.detached(priority: .utility) { for a in removed { AttachmentStaging.discard(a) } }
    }
  }

  /// A first message on its way to a thread that doesn't exist yet. Making a worktree takes a while,
  /// and a quit or crash then must not lose it.
  @ObservationIgnored var newChatSending: [UUID: DraftStore.NewChat] = [:] { didSet { saveNewChats() } }

  private func saveNewChats() {
    var chats = newChatSending
    for (id, text) in newChatDrafts where !text.isEmpty {
      let sending = chats[id]?.text ?? ""
      chats[id, default: .init()].text = sending.isEmpty ? text : sending + "\n\n" + text
    }
    for (id, files) in newChatAttachments {
      chats[id, default: .init()].attachments = AttachmentStaging.merge(chats[id]?.attachments ?? [], files)
    }
    draftStore.saveNewChats(chats)
  }

  /// Clears the attachments without discarding their staged files: the caller takes ownership.
  func takeNewChatAttachments(for projectID: UUID) -> [Attachment] {
    takingNewChatAttachments = true
    defer { takingNewChatAttachments = false }
    return newChatAttachments.removeValue(forKey: projectID) ?? []
  }
  /// The folder the branch graph inspects (defaults to the active thread's cwd or project path).
  var gitGraphCWD: String?
  /// The `GitHubItem.id` GitHubView should select. It consumes this and sets it back to nil.
  var githubFocusItem: String?
  var githubAssign: GitHubAssignRequest?
  var githubIssueEditor: GitHubIssueRequest?
  var rambles: [Ramble] = []
  /// Non-nil: the detail area shows this Ramble's board instead of the workspace.
  var openRambleID: UUID?
  /// Transient notices (e.g. the planner replied without a plan).
  var rambleNotices: [UUID: String] = [:]
  /// What each open Ramble's box holds, which its debounced save may not have written yet.
  @ObservationIgnored var rambleTyping: [UUID: String] = [:]
  /// A title still being edited, for a quit, which ends no editing.
  @ObservationIgnored var rambleTitling: [UUID: String] = [:]
  /// The ramble whose box has the keyboard; it doesn't delete itself meanwhile.
  @ObservationIgnored var rambleFocused: UUID?
  /// Rambles whose new planner is still getting its project brief (counts as busy).
  var ramblePreparing: Set<UUID> = []
  var statusRuns: [UUID: StatusRun] = [:]
  var showStatus = false
  /// Unchanged decode failures are retried on manual runs and after relaunch.
  @ObservationIgnored var statusCorruptCaches: [UUID: [UUID: StatusDigest.CacheVersion]] = [:]
  @ObservationIgnored var lastStatusTick = Date.distantPast
  @ObservationIgnored var statusSwept = false
  /// Projects whose transcript mtimes are being read off the main thread.
  @ObservationIgnored var statusActivityChecks: Set<UUID> = []
  /// Where Status sessions run (Walrus's own folder; a private one in the E2E harness).
  @ObservationIgnored var statusWorkDir: URL
  /// Agents' models/efforts for the Status pickers, fetched off the main actor
  /// (`refreshStatusOffers`) so a stalled session host can't freeze Settings.
  var statusOffers: [AgentOffer]?
  @ObservationIgnored var statusOffersGeneration = UUID()
  @ObservationIgnored var statusOffersTask: Task<Void, Never>?
  /// Agents being started to learn what they offer (`lookUpAgentOptions`).
  var agentOptionLookups: Set<String> = []
  /// Counts offer lists fetched after the agents were edited; an open new chat asks again.
  var agentOffersRevision = 0
  /// A relaunch gives existing Status runs a short grace period and prevents new ones.
  @ObservationIgnored var statusUpdatePending = false
  var preparingThreadWorkspaces = 0

  var preparingSessions: Bool {
    switchingCheckout != nil || preparingThreadWorkspaces > 0 || !newChatStarting.isEmpty || !ramblePreparing.isEmpty || !statusRuns.isEmpty
      || rambles.contains { $0.tasks.contains { $0.status == .launching } }
  }

  // Per project id, refreshed by the poller.
  var githubFeeds: [UUID: GitHubFeed] = [:]
  var githubLoading: Set<UUID> = []
  /// Issues saved from here, by project. A fetch that began before a save would bring the old copy
  /// back (or drop a new issue), so its result gets these on top.
  @ObservationIgnored var githubWrites: [UUID: [(item: GitHubItem, at: Date)]] = [:]
  var handoffDraft: HandoffDraft?
  /// Threads whose branch is being fetched from their device.
  var bringingBranch: Set<UUID> = []
  var agentSwitchRequest: AgentSwitchRequest?
  /// With `config.unifiedByDefault`, assigning a project routes to `openNewChat(in:)` unless
  /// `newThreadSheetForced`, so every entry point works even when the main window is closed.
  var newThreadProject: Project? {
    didSet {
      guard let project = newThreadProject else {
        if newThreadSheetForced { newThreadSheetForced = false }
        return
      }
      guard config.unifiedByDefault, !newThreadSheetForced else { return }
      newThreadProject = nil
      openNewChat(in: project)
    }
  }
  /// The sheet was asked for by name (⇧⌘N, the new chat's Agent session…), so a unified default
  /// doesn't turn it into a new chat. Reset when `newThreadProject` is nil.
  var newThreadSheetForced = false
  var showAddRemoteProject = false
  /// Remove / rename prompts from the shared project context menu (`AppModel+Projects`).
  var projectPrompts = ProjectPrompts()
  var threadGroupEditor: ThreadGroupEditRequest?
  /// Local project whose copies on devices are being managed.
  var copiesEditor: Project?
  var worktreeSetupEditor: Project? {
    didSet { if worktreeSetupEditor?.isRemote == true { worktreeSetupEditor = nil } }  // no worktrees there
  }
  var sidebarFilterRequested = false
  /// Asked from the palette, answered by the sidebar's own editor and confirmation dialog.
  var threadRenameRequest: UUID?
  var threadDeleteRequest: UUID?
  /// A thread whose "Remove Worktree…" the sidebar should confirm.
  var worktreeRemovalRequest: UUID?
  /// Threads whose worktree is not on disk: no agent starts (see `AppModel+Worktrees`).
  var missingWorktrees: Set<UUID> = []
  var worktreeWork: Set<UUID> = []
  /// By archived thread: removals left, and branches kept for unmerged work, announced at the end.
  @ObservationIgnored var archivesUnderWay: [UUID: (steps: Int, kept: [String])] = [:]
  /// Resolved folders for menu wording only (see `resolvedForWording`).
  @ObservationIgnored var wordingPaths: [String: String] = [:]
  /// Counts finished removals and recreations, so a disk scan begun before one is dropped.
  @ObservationIgnored var worktreeEpoch = 0
  let worktreeChanges = WorktreeChanges()
  /// Where "next thread needing attention" last landed and why (see `nextAttentionThread`).
  @ObservationIgnored var attentionJump: (thread: UUID, reason: ThreadNavigation.Attention)?
  /// Each project's markdown panel (open documents), see `AppModel+Markdown`.
  var markdownDocks: [UUID: MarkdownDock] = [:]
  /// Where the window has no room for the left column, it shows on request only.
  var sidebarVisible = AppModel.viewDefaults?.object(forKey: "sidebarVisible") as? Bool ?? true {
    didSet { Self.viewDefaults?.set(sidebarVisible, forKey: "sidebarVisible") }
  }
  /// Kept by `RootView` (0 before the first layout); `columnFits` follows from them.
  var windowWidth: CGFloat = 0
  var columnWidth: CGFloat = Theme.sidebarDefaultWidth
  /// The column is open over the content until something is picked or it is dismissed.
  enum Peek { case column }
  var peek: Peek?
  /// The tool picked on the sidebar's icon strip in Code view. Agents lists only chats.
  var sideTool = AppModel.viewDefaults?.string(forKey: "codeSideTool").flatMap(SideTool.init) ?? .files {
    didSet { Self.viewDefaults?.set(sideTool.rawValue, forKey: "codeSideTool") }
  }
  /// Files being read in Agents, one per project (`FileReader`), and whether they cover the chats.
  var readers: [UUID: MarkdownDocument] = [:]
  var readerExpanded = false
  /// Only the mounted tree observes its checkout's searches and expanded folders.
  @ObservationIgnored var filePanelStates: [String: FilePanelState] = [:]
  @ObservationIgnored var changeModels: [String: DiffModel] = [:]
  /// File list per working directory, for @file mentions, CommandPalette and FilesPanel.
  private(set) var fileIndex: [String: [String]] = [:]
  /// Why a checkout's file list is empty when `git ls-files` failed.
  private(set) var fileIndexErrors: [String: String] = [:]
  /// So the palette and composer don't re-run a slow failing `git ls-files` on every open.
  @ObservationIgnored private var fileIndexFailedAt: [String: Date] = [:]
  @ObservationIgnored private var fileIndexFreshUntil: [String: TimeInterval] = [:]
  @ObservationIgnored private var indexingDirectories: [String: Task<[String], Never>] = [:]

  /// The changes are on screen: a tab of the editor in Code view, else the panel on the right.
  var changesShown: Bool {
    if showingCode { return markdownDock?.panes.changesPane != nil && workPlace != nil }
    return githubProject == nil && gitGraphProject == nil && openRambleID == nil && !showingNewChat
      && showDiff && reader == nil
  }

  func openChanges() {
    if refusesRemote(!offersInspector) { return }
    leaveBoards()
    terminalFilled = false
    if showingCode, let dock = markdownDock {
      if let pane = dock.panes.changesPane {
        dock.goToPane(pane)  // already on show there
      } else if workPlace != nil {
        dock.showsChanges = true
      }
    } else {
      closeReader()  // in the same place
      showDiff = true
    }
  }

  func toggleChanges() {
    if refusesRemote(!offersInspector) { return }
    // Asked for from another pane: with little room theirs isn't even on screen.
    if changesShown, !showingCode || markdownDock?.showsChanges == true {
      if showingCode { markdownDock?.showsChanges = false } else { showDiff = false }
    } else {
      openChanges()
    }
  }

  /// Shows a file of the checkout at `cwd`: in the editor in Code, beside the chats in Agents.
  func openFile(_ path: String, in cwd: String, line: Int? = nil) {
    // A device's path can name an unrelated file here.
    guard !RemoteAnchor.isAnchor(cwd), let target = FileReference.resolve(path, cwd: cwd) else { return }
    // A name that itself ends in ":12" is on disk as written.
    let asNamed = path.hasPrefix("/") ? path : (cwd as NSString).appendingPathComponent(path)
    let exact = FileManager.default.fileExists(atPath: asNamed)
    let file = exact ? asNamed : target.absolutePath
    // The chat in front when it shares the checkout, so "Ask Agent" goes to it.
    let here = workPlace?.cwd == cwd ? workPlace?.thread.flatMap(threadInfo(for:))
      : threads.first { $0.cwd == cwd && !$0.archived && !$0.isHidden && !$0.isSubagent }
    openDocument(file, project: here?.projectID, line: line ?? (exact ? nil : target.line), from: here?.id)
  }

  /// A file named in a chat, opened beside it, artifacts outside the checkout included.
  func openFile(_ path: String, in threadID: UUID) {
    guard let thread = threadInfo(for: threadID), !isRemote(thread),
      let target = FileReference.resolve(path, cwd: thread.cwd)
    else { return }
    openDocument(target.absolutePath, project: thread.projectID, line: target.line, from: threadID)
  }

  /// Where the user is decides where a file opens; only they change the view.
  func openDocument(_ path: String, project: UUID?, line: Int? = nil, from thread: UUID? = nil) {
    var isFolder: ObjCBool = false
    if FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue {
      return openInExternalEditor(URL(fileURLWithPath: path))
    }
    // A link in a subagent's sheet has to reveal the file in the workspace underneath.
    if !SubagentNavigator.shared.path.isEmpty { SubagentNavigator.shared.close() }
    if let here = markdownProjectID, markdownDock?.isShown != true {
      if self.project(here)?.isRemote == true {
        openPanelDocument(path, project: here)  // a file of this Mac opens outside it
      } else {
        openReader(path, line: line, from: thread)
      }
    } else {
      openPanelDocument(path, project: project, line: line, from: thread)
    }
  }

  /// For a file search about to start: files come and go while agents work. The old list stays up
  /// meanwhile. A scan is reused for a few seconds, or longer where it is slow.
  func freshenFileIndex(for cwd: String) async {
    if fileIndex[cwd] != nil, let fresh = fileIndexFreshUntil[cwd], fresh > ProcessInfo.processInfo.systemUptime { return }
    _ = await loadFileIndex(for: cwd, keepingOld: true)
  }

  /// Callers share one disk scan per checkout. A failed listing leaves `fileIndex[cwd]` nil;
  /// retries are spaced 10 s apart unless `force` (the Refresh button). `keepingOld`: a list there
  /// already outlives a failure, such as Git timing out.
  func loadFileIndex(for cwd: String, force: Bool = false, keepingOld: Bool = false) async -> [String] {
    guard !RemoteAnchor.isAnchor(cwd) else { return [] }
    if !force, let failed = fileIndexFailedAt[cwd], Date().timeIntervalSince(failed) < 10 {
      return fileIndex[cwd] ?? []
    }
    if let pending = indexingDirectories[cwd] {
      let files = await pending.value
      guard force else { return files }
      if let newer = indexingDirectories[cwd] { return await newer.value }
    }
    let known = fileIndex[cwd]
    let pending = Task {
      // Sorted and compared there too: a big repository has tens of thousands of paths.
      let (listing, files, changed, took) = await Task.detached(priority: .utility) {
        let started = ProcessInfo.processInfo.systemUptime
        let listing = FileIndex.listing(cwd: cwd)
        let files = listing.files.sorted()
        return (listing, files, files != known, ProcessInfo.processInfo.systemUptime - started)
      }.value
      fileIndexFreshUntil[cwd] = ProcessInfo.processInfo.systemUptime + max(5, took * 10)
      if listing.error != nil, keepingOld, let old = fileIndex[cwd] {
        fileIndexFailedAt[cwd] = Date()
        indexingDirectories[cwd] = nil
        return old
      }
      if listing.error != nil {
        fileIndexFailedAt[cwd] = Date()
        if fileIndex[cwd] != nil { fileIndex[cwd] = nil }
      } else {
        fileIndexFailedAt[cwd] = nil
        if changed { fileIndex[cwd] = files }
      }
      if fileIndexErrors[cwd] != listing.error { fileIndexErrors[cwd] = listing.error }
      indexingDirectories[cwd] = nil
      return files
    }
    indexingDirectories[cwd] = pending
    return await pending.value
  }

  // Sessions aren't observable as a collection, so a light timer refreshes this summary.
  var attention = 0
  var notifications = NotificationFeed() {
    didSet { syncUnreadThreads() }
  }
  @ObservationIgnored private var unreadThreads: Set<UUID> = []

  /// A sidebar row observes only its own marker, so one notification doesn't re-render every row.
  subscript(unread id: UUID) -> Bool {
    access(keyPath: \Self.[unread: id])
    return unreadThreads.contains(id)
  }

  private func syncUnreadThreads() {
    let next = notificationPrefs.state.mergedUnread(with: notifications.unreadThreadIDs)
    for id in next.symmetricDifference(unreadThreads) {
      withMutation(keyPath: \Self.[unread: id]) {
        if next.contains(id) { unreadThreads.insert(id) } else { unreadThreads.remove(id) }
      }
    }
  }

  /// Only `threadBecameVisible` (or explicit Mark as Read) should call this.
  /// `keepingManual` settles real news for a held chat without clearing its manual unread flag.
  func markThreadRead(_ id: UUID, keepingManual: Bool = false) {
    let wasManual = !keepingManual && notificationPrefs.state.isManuallyUnread(id)
    let wasFeed = notifications.unreadThreadIDs.contains(id)
    guard wasManual || wasFeed || (!keepingManual && unreadThreads.contains(id)) else { return }
    if wasManual { notificationPrefs.update { $0.setManuallyUnread(false, thread: id) } }
    if wasFeed {
      notifications.markRead(thread: id)
      persistNotifications()
    }
    syncUnreadThreads()
  }
  @ObservationIgnored private(set) lazy var notificationPrefs: NotificationPrefs = {
    let prefs = NotificationPrefs(url: stateDir.appendingPathComponent("notification-state.json"))
    prefs.onManualUnreadChanged = { [weak self] in self?.syncUnreadThreads() }
    return prefs
  }()
  var running = 0
  var activeThreadIDs: [UUID] = []
  var collapsedProjects: Set<UUID> = []
  /// Adds text to the end of a thread's draft and focuses its composer. Never sends. It goes into
  /// `drafts`, not a mounted view, so it reaches a thread whose composer isn't on screen, and two
  /// inserts in a row both land. `focus: false` leaves the keyboard where it is.
  func insertIntoComposer(_ text: String, thread: UUID, focus: Bool = true) {
    let draft = drafts[thread] ?? ""
    let merged = ComposerInsertion.merged(draft: draft, inserting: text)
    guard merged != draft else { return }
    existingSession(thread)?.cancelComposerFileCheck()
    drafts[thread] = merged
    promptRecall.rewritten(thread, to: merged)
    draftRestores[thread, default: 0] += 1
    if focus {
      if let closed = closedChat, closed.id == thread {
        bringForward(thread)  // what was added has to be seen, and the chat was put away
      } else if paneProject(thread) == spaces.active {
        revealPanes()
      }
      focusComposer(thread)
    }
  }

  /// Unsent drafts, saved (debounced) on every change to survive a quit, crash or update.
  var drafts: [UUID: String] = [:] { didSet { draftStore.save(drafts) } }
  @ObservationIgnored let draftStore: DraftStore
  @ObservationIgnored let promptRecall = PromptRecall()
  /// Files in a thread's composer tray. Saved with the drafts, so a tray survives a relaunch.
  var draftAttachments: [UUID: [Attachment]] = [:] { didSet { draftStore.saveAttachments(draftAttachments) } }
  /// Bumped when a draft is rewritten from outside its composer (see `restoreDraft`).
  var draftRestores: [UUID: Int] = [:]
  /// The composers mounted per thread, so one adopts another's edits.
  @ObservationIgnored let composerPeers = ComposerPeers()
  @ObservationIgnored var probeComposerFiles: @MainActor ([Attachment]) async -> [Bool]? = {
    await DraftStore.probeAvailable($0)
  }

  /// Paths already in the tray are skipped.
  func attach(_ new: [Attachment], to thread: UUID) {
    guard !new.isEmpty else { return }
    guard !deletedThreadIDs.contains(thread) else {
      Task.detached(priority: .utility) { for file in new { AttachmentStaging.discard(file) } }
      return
    }
    let merged = AttachmentStaging.merge(draftAttachments[thread] ?? [], new)
    setComposerAttachments(merged, for: thread)
    focusAfterAttachment(thread)
  }

  /// The file picker or a large paste can finish after another pane has
  /// taken the keyboard. Only fill a gap in the original, visible chat.
  private func focusAfterAttachment(_ thread: UUID) {
    guard let window = NSApp.keyWindow ?? mainWindow,
      window.firstResponder == nil || window.firstResponder === window,
      let editor = composerPeers.editor(for: thread, in: window), editor.canReceiveInput else { return }
    window.makeFirstResponder(editor)
  }

  /// Adds what a paste or drop carried: files to the tray, folders to the text as paths. One that
  /// came to nothing beeps, so the drop doesn't seem to have missed. A chat on a device refuses a
  /// folder: the path is private and could name another folder there.
  func attach(_ dropped: DroppedContent, to thread: UUID) {
    guard !dropped.isEmpty else {
      if !Snapshots.isIsolatedRun { NSSound.beep() }
      return
    }
    attach(dropped.attachments, to: thread)
    guard !dropped.folders.isEmpty, let info = threadInfo(for: thread) else { return }
    if isRemote(info) {
      existingSession(thread)?.submissionNotice = ThreadSession.unsendable(
        dropped.folders.map(\.lastPathComponent), to: deviceName(info))
    } else {
      insertIntoComposer(AttachmentStaging.folderMentions(dropped.folders, cwd: info.cwd), thread: thread, focus: false)
      focusAfterAttachment(thread)
    }
  }

  /// Puts a sent message back in the message box. Its text waits for the copies of its files, so a
  /// quick Return can't send it without them.
  func reusePrompt(_ text: String, attachments: [Attachment], thread: UUID) {
    guard !attachments.isEmpty else { return insertIntoComposer(text, thread: thread) }
    Task {
      let files = await Task.detached(priority: .userInitiated) {
        attachments.compactMap { AttachmentStaging.reused($0) }
      }.value
      guard threadInfo(for: thread) != nil else {
        await Task.detached(priority: .utility) { for a in files { AttachmentStaging.discard(a) } }.value
        return
      }
      if files.count < attachments.count, !Snapshots.isIsolatedRun { NSSound.beep() }
      attach(files, to: thread)
      insertIntoComposer(text, thread: thread, focus: false)
      focusAfterAttachment(thread)
    }
  }

  /// Takes attachments out of the tray without sending. Images that staging copied into the
  /// attachments folder are deleted; the user's own files aren't.
  func removeAttachments(_ removed: [Attachment], from thread: UUID) {
    guard !removed.isEmpty else { return }
    let ids = Set(removed.map(\.id))
    let rest = (draftAttachments[thread] ?? []).filter { !ids.contains($0.id) }
    setComposerAttachments(rest.isEmpty ? nil : rest, for: thread)
    Task.detached(priority: .utility) { for a in removed { AttachmentStaging.discard(a) } }
  }

  /// Set by MenuBarLabel (always alive) from SwiftUI's openWindow; recreates a closed window.
  @ObservationIgnored var openMainWindow: (() -> Void)?
  @ObservationIgnored private var activityTimer: Timer?
  @ObservationIgnored private var island: ActivityIslandController?
  /// Bumped by `MainThreadWatchdog`; transcripts key their lazy history on it, so it is rebuilt.
  var layoutRecoveries = 0
  @ObservationIgnored private var watchdog: MainThreadWatchdog?
  @ObservationIgnored private var reapTimer: Timer?
  @ObservationIgnored private var githubTimer: Timer?
  /// Per-session last observed (status, item count) and when it last changed.
  @ObservationIgnored private var activity: [UUID: (status: ThreadStatus, count: Int, at: Date)] = [:]
  /// Sessions idle longer than this (not selected or busy) have their agent stopped.
  static let idleReapAfter: TimeInterval = 10 * 60

  @ObservationIgnored let store: Store
  /// The folder of `state.json` and the app's other state.
  var stateDir: URL { store.stateURL.deletingLastPathComponent() }
  /// Last successful GitHub poll per project, so the feed shows immediately after relaunch.
  @ObservationIgnored let githubCache: GitHubFeedCache
  @ObservationIgnored let githubIssueDrafts: GitHubIssueDraftStore
  /// Projects fetched live this run (cached feeds have `fetchedAt` but may be stale).
  @ObservationIgnored private var githubFetchedLive: Set<UUID> = []
  @ObservationIgnored private var sessions: [UUID: ThreadSession] = [:]
  private var sessionMembershipRevision = 0
  @ObservationIgnored private var activitySummaryDirty = true
  @ObservationIgnored private var activityRefreshQueued = false
  @ObservationIgnored private var loadingSessions: [UUID: Task<ThreadSession?, Never>] = [:]
  @ObservationIgnored private var preloadID: UUID?
  @ObservationIgnored private var preloadTask: Task<Void, Never>?
  @ObservationIgnored private var preloadWorker: Task<Void, Never>?
  @ObservationIgnored private var preloadRead: Task<[ChatItem], Never>?

  // A sidebar row (or pane awaiting its session) observes only its own entry.
  private subscript(session id: UUID) -> ThreadSession? {
    get {
      access(keyPath: \Self.[session: id])
      return sessions[id]
    }
    set {
      withMutation(keyPath: \Self.[session: id]) { sessions[id] = newValue }
      sessionMembershipRevision += 1
    }
  }

  /// `savedTabs` stands in for the saved editor tabs, to check a relaunch.
  init(store: Store = Store(), sessionHost host: SessionHostClient? = nil, savedTabs: [UUID: EditorTabs]? = nil) {
    self.sessionHost = host
    self.store = store
    messageSearch = MessageSearchStore(url: MessageIndex.url(beside: store.stateURL, isolated: Snapshots.isIsolatedRun))
    let stateDir = store.stateURL.deletingLastPathComponent()
    projectSkills = ProjectSkills(directory: Snapshots.isIsolatedRun ? nil : stateDir)
    sharedMCP = MCPSettings(directory: Snapshots.isIsolatedRun ? nil : stateDir)
    if Snapshots.isIsolatedRun {
      usageMonitor = UsageMonitor(cacheDir: stateDir.appendingPathComponent("usage"), isolated: true)
      statusWorkDir = stateDir.appendingPathComponent("status")
    } else {
      usageMonitor = UsageMonitor()
      statusWorkDir = Paths.statusDir
    }
    githubCache = GitHubFeedCache(dir: stateDir.appendingPathComponent("github"))
    githubIssueDrafts = GitHubIssueDraftStore(
      url: Snapshots.isIsolatedRun ? nil : stateDir.appendingPathComponent("github-issue-drafts.json"))
    draftStore = DraftStore(
      url: Snapshots.isIsolatedRun ? nil : stateDir.appendingPathComponent(Paths.draftsFile.lastPathComponent))
    let config = WalrusConfig.load()
    // Unreadable parts load as empty. The file is kept aside before anything saves over it.
    let loaded = store.loadReportingLoss()
    let state = loaded.state
    let readable = loaded.isComplete ? state : nil
    self.config = config
    agentNames = Self.agentNames(config)
    // Set here because `config`'s observers don't run during init.
    chatIconLook = ChatIconLook(config)
    self.lastAgent = state.lastAgent
    // A build from before devices saves the index without where a remote project is.
    projects = state.projects.map(RemoteAnchor.recover)
    // The folder has to exist for whatever still opens it; if it can't be made, only that fails.
    for p in projects where p.isRemote { try? RemoteAnchor.prepare(p) }
    allowDeviceErrands()
    unifiedThreadIDs = Set(state.projects.flatMap { $0.unifiedThreads ?? [] })
    threads = state.threads
    rambles = state.rambles ?? []
    // Prune only against an index read in full: otherwise the next keystroke would save a drafts
    // file without the drafts (maybe returned prompts) of threads the index is missing.
    drafts = draftStore.load(keeping: readable.map { Set($0.threads.map(\.id)) })
    draftAttachments = draftStore.loadAttachments(keeping: readable.map { Set($0.threads.map(\.id)) })
    let newChats = draftStore.loadNewChats(keeping: readable.map { Set($0.projects.map(\.id)) })
    newChatDrafts = newChats.mapValues(\.text).filter { !$0.value.isEmpty }
    newChatAttachments = newChats.mapValues(\.attachments).filter { !$0.value.isEmpty }
    if !loaded.readable, FileManager.default.fileExists(atPath: store.stateURL.path) { draftStore.keepBadCopy() }
    let savedTabs = savedTabs ?? Self.loadEditorTabs()
    spaces = ProjectSpaces.restore(
      from: state, extra: ScratchStore.shared.dockedIDsByProject,
      leftEmpty: Set(savedTabs.filter { $0.value.visible && $0.value.closed != nil }.keys))
    if let ids = UserDefaults.standard.stringArray(forKey: "collapsedProjects") {
      collapsedProjects = Set(ids.compactMap(UUID.init(uuidString:)))
    }
    notifications = NotificationFeed.load(from: notificationsURL)
    refreshStashedTerminals()  // `spaces`' didSet doesn't run in init
    subagentCoordinator.host = self
    subagentCoordinator.skillStore = projectSkills.store
    subagentCoordinator.sharedMCP = sharedMCP.store
    subagentCoordinator.browser = browsers
    browsers.allowExternal = config.browserAllowExternal
    browsers.onOpen = { [weak self] page in
      guard let self, self.config.browserAutoOpen else { return }
      dockBrowser(page)
    }
    browsers.onClose = { [weak self] page in
      self?.detachedBrowsers.remove(page.id)
      self?.removeFromWorkspace(page.id)
    }
    browsers.admit = { [weak self] thread in
      guard let self else { return .refuse("Walrus is closing.") }
      return await self.browserAdmission(thread)
    }
    if !Snapshots.isIsolatedRun {
      retryWorktreeRecovery()
      configureIsland()
      if let bundledFile = SubagentSkill.bundledSkillFile {
        do {
          try SubagentSkill.syncGlobalSkill(config: config, bundledFile: bundledFile)
        } catch {
          NSLog("walrus: could not install the global subagent skill: %@", error.localizedDescription)
        }
      }
      sharedMCP.completeProjectList = loaded.isComplete
      projectSkills.start(self, complete: loaded.isComplete)
      startSessionHost()
      resolveSubmissions()
      syncSubagentBridge()
      reconnectDeviceTurns()
      refreshReadyAgents()
      if sessionHost == nil, !DemoData.isEnabled { AdapterInstaller.prewarm(config.agents) }
    }
    activityTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.refreshActivity()
        if self.sessionHostUpdatePending && Date() >= self.nextHostUpdateCheck { self.checkHostUpdate() }
      }
    }
    // Both run for the app's whole life: slack lets macOS coalesce their wakeups.
    activityTimer?.tolerance = 0.1
    reapTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.reapIdleSessions()
        self?.refreshMissingWorktrees()
        self?.refreshMessageIndex()
      }
    }
    reapTimer?.tolerance = 5
    refreshMissingWorktrees()
    if !Snapshots.isIsolatedRun {
      let watchdog = MainThreadWatchdog { [weak self] in self?.layoutRecoveries += 1 }
      watchdog.start()
      self.watchdog = watchdog
    }
    restoreInspectorState()
    adoptOldEditorWraps()
    restoreEditorTabs(savedTabs)
    let projectIDs = state.projects.map(\.id)
    Task { [githubCache] in
      let cached = await Task.detached(priority: .utility) { githubCache.loadAll(projectIDs) }.value
      for (id, var feed) in cached where projects.contains(where: { $0.id == id }) && githubFeeds[id]?.fetchedAt == nil {
        feed.error = githubFeeds[id]?.error
        feed.errorKind = githubFeeds[id]?.errorKind
        githubFeeds[id] = feed
      }
    }
  }

  func setCollapsed(_ project: Project, _ collapsed: Bool) {
    if collapsed { collapsedProjects.insert(project.id) } else { collapsedProjects.remove(project.id) }
    Self.viewDefaults?.set(collapsedProjects.map(\.uuidString), forKey: "collapsedProjects")
  }

  /// Finishes and approvals often arrive together. The feed and its buttons update
  /// immediately, but one recount after the burst can include all the new unread items.
  func scheduleActivityRefresh() {
    guard !activityRefreshQueued else { return }
    activityRefreshQueued = true
    DispatchQueue.main.async { [weak self] in
      guard let self, self.activityRefreshQueued else { return }
      self.refreshActivity()
    }
  }

  func refreshActivity() {
    activityRefreshQueued = false
    if !rambles.isEmpty && !Snapshots.isIsolatedRun {
      for ramble in rambles { reconcileRamble(ramble.id) }
    }
    if !Snapshots.isIsolatedRun && !DemoData.isEnabled { tickStatus() }
    if activitySummaryDirty {
      activitySummaryDirty = false
      // The index can hold thousands of threads: recount only when what is counted changes.
      let (a, r, ids, perProject) = withObservationTracking {
        _ = sessionMembershipRevision
        let ids = threads.compactMap { !$0.isHidden && sessions[$0.id]?.isBusy == true ? $0.id : nil }
        let perProject = ProjectActivity.summarize(
          threads: threads,
          state: { id in self.sessions[id].map { ($0.isBusy, $0.status) } },
          notifications: notifications)
        return (attentionCount, runningCount, ids, perProject)
      } onChange: { [weak self] in
        MainActor.assumeIsolated { self?.activitySummaryDirty = true }
      }
      if a != attention {
        attention = a
        if !Snapshots.isIsolatedRun { NSApp.dockTile.badgeLabel = a > 0 ? "\(a)" : nil }
      }
      if r != running { running = r }
      if ids != activeThreadIDs { activeThreadIDs = ids }
      if perProject != projectActivity { projectActivity = perProject }
    }
    trackActivity()
    checkUsageNotifications()
    pruneBannerTickets()
    island?.tick()
  }

  private func configureIsland() {
    guard !Snapshots.isIsolatedRun, config.island.enabled else {
      island?.stop()
      island = nil
      return
    }
    if island == nil { island = ActivityIslandController(model: self) }
    island?.refresh()
  }

  private func trackActivity() {
    let now = Date()
    for (id, s) in sessions {
      let cur = (status: s.status, count: s.items.count)
      if let prev = activity[id], prev.status == cur.status, prev.count == cur.count { continue }
      activity[id] = (cur.status, cur.count, now)
    }
  }

  private func touch(_ id: UUID, at now: Date = Date()) {
    if let s = sessions[id] { activity[id] = (s.status, s.items.count, now) }
  }

  /// Stops agents for threads nobody is looking at: not selected, no work left (a background
  /// subagent counts), and idle for `idleReapAfter`. Viewing the thread reconnects.
  func reapIdleSessions(now: Date = Date()) {
    trackActivity()
    // Busy agents in background projects are protected below; idle ones reconnect when shown.
    let visible = Set(workspace.threadIDs)
    for (id, s) in sessions where !visible.contains(id) {
      if let pid = s.thread.parentThreadID, sessions[pid]?.isBusy == true { continue }
      if s.hasWorkForUpdate {
        touch(id, at: now)  // the clock doesn't see a background subagent's progress
        continue
      }
      guard s.isConnected, s.permission == nil, s.composerFileCheck == nil,
        let a = activity[id], now.timeIntervalSince(a.at) > Self.idleReapAfter
      else { continue }
      s.shutdown()
      activity[id] = (s.status, s.items.count, now)
    }
  }

  /// The SwiftUI `Window(id: "main")` window, if it exists.
  var mainWindow: NSWindow? {
    NSApp.windows.first { ($0.identifier?.rawValue ?? "").contains("main") && !($0 is NSPanel) }
  }

  /// The main window is key, or no window is (a menu used with the app in the background).
  var isMainWindowKey: Bool {
    guard let key = NSApp.keyWindow else { return true }
    return key === mainWindow
  }

  /// Not closed, hidden or miniaturized.
  var isMainWindowVisible: Bool {
    guard let w = mainWindow else { return false }
    return w.isVisible && !w.isMiniaturized
  }

  func showMainWindow() {
    // An isolated run has no main window and must never take the user's focus.
    guard !Snapshots.isIsolatedRun else { return }
    NSApp.activate(ignoringOtherApps: true)
    if let w = mainWindow, w.isVisible || w.isMiniaturized {
      if w.isMiniaturized { w.deminiaturize(nil) }
      w.makeKeyAndOrderFront(nil)
    } else if let open = openMainWindow {
      open()
    } else {
      mainWindow?.makeKeyAndOrderFront(nil)
    }
  }

  func select(_ id: UUID) {
    guard isAvailable(id) else { showMainWindow(); return }
    selection = id
    showMainWindow()
    revealPanes()
    // Asked for by name: seen now, or when the window gets the keyboard, even if already in front.
    threadBecameVisible(force: true)
  }

  func isAvailable(_ id: UUID) -> Bool {
    threadInfo(for: id)?.archived == false || ScratchStore.shared.isDocked(id)
      || browsers.page(pane: id) != nil
  }

  /// For a browser, the project of its thread.
  func paneProject(_ id: UUID) -> UUID? {
    threadInfo(for: id)?.projectID ?? ScratchStore.shared.dockedProject(id)
      ?? browsers.page(pane: id)?.thread.projectID
  }

  /// Takes a non-thread pane (terminal, note) out of every workspace.
  func removeFromWorkspace(_ id: UUID) {
    let wasActive = workspace.active == id
    let shown = workspace.threadIDs.contains(id), place = workPlace?.cwd
    // Not just remove: a companion may be stashed with an off-screen chat.
    spaces.forget(id)
    if shown { workspaceEmptied(closing: id, in: place) }
    if wasActive, let next = workspace.active { focusPaneContent(next) }  // any pane kind
    persist()
  }

  /// Closing `id` may have left nothing on screen. Beside the code the editor then has the window,
  /// in the chat's checkout. In Agents, the project's most recent thread opens.
  private func workspaceEmptied(closing id: UUID, in cwd: String?) {
    guard workspace.root == nil, let project = activeProject else { return }
    guard showingCode, let dock = markdownDock else {
      return spaces.activate(project.id, fallback: mostRecentThread(in: project)?.id)
    }
    let inside = MarkdownPanelHitArea.keyboardIsInside
    dock.chatsClosed(last: threadInfo(for: id)?.id, in: cwd)
    // Someone typing a question for an agent, or in the sidebar, keeps their place.
    if inside {
      dock.focused = true
    } else if MarkdownPanelHitArea.paneHoldsKeyboard || MarkdownPanelHitArea.nothingHoldsKeyboard {
      dock.takeKeyboard()
    }
  }

  /// Within the active project; threads of another are refused.
  @discardableResult
  func placeThread(_ id: UUID, beside target: UUID, edge: PaneEdge?) -> Bool {
    let owner = spaces.owner(of: id)
    guard canPlace(id), let projectID = paneProject(id),
      spaces.place(id, of: projectID, beside: target, edge: edge, ownerRelated: isLineage)
    else { return false }
    if edge != nil { showSplit() }
    didPlace(id, previousOwner: owner)
    return true
  }

  /// As a full-height column or full-width row. Threads of another project are refused.
  @discardableResult
  func placeThread(_ id: UUID, atWorkspaceEdge edge: PaneEdge) -> Bool {
    let owner = spaces.owner(of: id)
    guard canPlace(id), let projectID = paneProject(id),
      spaces.placeAtEdge(id, of: projectID, edge: edge, ownerRelated: isLineage)
    else { return false }
    showSplit()
    didPlace(id, previousOwner: owner)
    return true
  }

  /// Beside a subagent of its own chat, a companion is still the chat's.
  private func isLineage(_ pane: UUID, of owner: UUID) -> Bool {
    threadInfo(for: pane).flatMap(companionOwner(for:))?.id == owner
  }

  /// Dropped away from its chat, a terminal becomes the project's and a browser standalone.
  private func didPlace(_ id: UUID, previousOwner owner: UUID?) {
    if owner != nil, spaces.owner(of: id) == nil { markDetached(id) }
    releaseStrandedCompanion(id)
    githubProject = nil
    newChatProject = nil
    closeGitGraph()
    readerExpanded = false  // it would cover what was just placed
    focusComposer(id)
    persist()
  }

  /// It exists, isn't archived and belongs to the active project.
  func canPlace(_ id: UUID) -> Bool {
    if let thread = threadInfo(for: id) { return !thread.archived && thread.projectID == spaces.active }
    return (ScratchStore.shared.isDocked(id) && ScratchStore.shared.dockedProject(id) == spaces.active)
      || browsers.page(pane: id)?.thread.projectID == spaces.active
  }

  // MARK: - Companion panes

  /// The chat ⌘T opens a terminal beside: the selected one, or the selected companion's owner.
  var companionOwner: ThreadInfo? {
    // A shell beside a remote chat would be on this Mac, so ⌘T opens a project terminal.
    chromeThread.flatMap { isRemote($0) ? nil : companionOwner(for: $0) }
  }

  /// `thread`'s top-level thread, or nil for a hidden helper or archived chat. A terminal owned by
  /// a subagent would vanish with its pane and never come back.
  func companionOwner(for thread: ThreadInfo) -> ThreadInfo? {
    var thread: ThreadInfo? = threadInfo(for: thread.id) ?? thread
    var seen = Set<UUID>()
    while let t = thread, t.isSubagent, seen.insert(t.id).inserted {
      thread = t.parentThreadID.flatMap { threadInfo(for: $0) }
    }
    guard let thread, !thread.isSubagent, !thread.isHidden, !thread.archived else { return nil }
    return thread
  }

  /// `thread`'s terminal on screen but not the active pane (⌘T focuses it first).
  func unfocusedTerminal(of thread: ThreadInfo) -> UUID? {
    guard spaces.active == thread.projectID else { return nil }
    let terminals = visibleTerminals(of: thread)
    guard let active = workspace.active, !terminals.contains(active) else { return nil }
    return terminals.last
  }

  func hasVisibleTerminal(_ thread: ThreadInfo) -> Bool { !visibleTerminals(of: thread).isEmpty }

  /// In screen order.
  func visibleTerminals(of thread: ThreadInfo) -> [UUID] {
    let layout = spaces.layout(for: thread.projectID)
    return layout.threadIDs.filter {
      layout.owner(of: $0) == thread.id && ScratchStore.shared.entry($0)?.item.isTerminal == true
    }
  }

  /// The boards that replace the workspace give way to it.
  func leaveBoards() {
    peek = nil  // it was open to find something, and this is it
    githubProject = nil
    openRambleID = nil
    newChatProject = nil
    closeGitGraph()
  }

  /// Shows `pane` (a terminal just made for `owner`) beside that chat as its companion and focuses
  /// it. An off-screen chat is opened first so the two appear together.
  func attachCompanion(_ pane: UUID, to owner: ThreadInfo) {
    releaseMarkdownFocus()  // the new pane takes the keys, so the panel's shortcuts let go
    revealPanes()
    leaveBoards()
    showMainWindow()
    if spaces.active != owner.projectID || !workspace.threadIDs.contains(owner.id) {
      spaces.open(owner.id, in: owner.projectID, replacing: navigationTarget(in: owner.projectID))
    }
    spaces.attach(pane, to: owner.id, in: owner.projectID, edge: .trailing, focus: true)
    focusPaneContent(pane)
    persist()
  }

  /// Puts a companion the layout lost track of back with its chat, to show the next time that
  /// opens: a background repair mustn't rearrange the user's split. The caller persists.
  @discardableResult
  func reattachCompanion(_ pane: UUID, to owner: ThreadInfo) -> Bool {
    spaces.stashCompanion(pane, for: owner.id, in: owner.projectID)
  }

  /// "Detach from Chat": the terminal stays in place as a project terminal.
  func detachCompanion(_ pane: UUID) {
    spaces.detach(pane)  // false when the layout already forgot the owner (an archived chat's)
    markDetached(pane)
    persist()
  }

  /// Records that `pane` no longer belongs to a chat: a terminal's entry forgets its owner, and a
  /// browser is remembered so `dockBrowser` doesn't re-attach it.
  private func markDetached(_ pane: UUID) {
    if browsers.page(pane: pane) != nil { detachedBrowsers.insert(pane) }
    ScratchStore.shared.update(pane) { $0.ownerThread = nil }
  }

  /// Splits it beside the active pane. A removed project's layout would never be cleaned up.
  func dockBesideActive(_ pane: UUID, in project: UUID) {
    guard projects.contains(where: { $0.id == project }) else { return }
    releaseMarkdownFocus()
    leaveBoards()
    showMainWindow()
    if spaces.active != project { switchProject(project) }
    spaces.dock(pane, in: project, beside: workspace.active, edge: .trailing)
    workspace.open(pane)  // focus it; a zoomed pane gives way
    releaseStrandedCompanion(pane)
    focusPaneContent(pane)
    persist()
  }

  /// A terminal whose chat the layouts forgot (archived, after a relaunch) was shown standalone: it
  /// becomes a project terminal, and `unarchiveThread` leaves it there.
  private func releaseStrandedCompanion(_ pane: UUID) {
    guard spaces.owner(of: pane) == nil, ScratchStore.shared.entry(pane)?.ownerThread != nil else { return }
    ScratchStore.shared.update(pane) { $0.ownerThread = nil }
    refreshStashedTerminals()
  }

  /// A companion comes with its chat, a standalone pane as a split: neither replaces the chat.
  func showPane(_ id: UUID) {
    if spaces.active == paneProject(id), workspace.threadIDs.contains(id) { return focusPane(id) }
    if let owner = spaces.owner(of: id).flatMap({ threadInfo(for: $0) }), !owner.archived {
      selection = owner.id
    } else if threadInfo(for: id) == nil, spaces.owner(of: id) == nil,
      let project = ScratchStore.shared.dockedProject(id)
    {
      return dockBesideActive(id, in: project)
    }
    selection = id
  }

  // MARK: - Browser panes

  /// `owner` is the top-level thread of the page's lineage; `anchor` is the nearest one on screen,
  /// which the pane docks beside, or nil.
  private func browserPlacement(_ page: BrowserPage) -> (owner: ThreadInfo, anchor: UUID?) {
    let shown = Set(spaces.layout(for: page.thread.projectID).threadIDs)
    var current: ThreadInfo? = threadInfo(for: page.thread.id) ?? page.thread
    var top = page.thread
    var anchor: UUID?
    var seen = Set<UUID>()
    while let t = current, seen.insert(t.id).inserted {
      if anchor == nil, shown.contains(t.id) { anchor = t.id }
      top = t
      current = t.parentThreadID.flatMap { threadInfo(for: $0) }
    }
    return (top, anchor)
  }

  /// Docks beside the nearest on-screen thread of its lineage, else stashes it with its chat. An
  /// agent opening a page itself (`explicit` false) never splits a background project's layout.
  private func dockBrowser(_ page: BrowserPage, explicit: Bool = false) {
    let project = page.thread.projectID
    guard projects.contains(where: { $0.id == project }) else { return }
    let placement = browserPlacement(page)
    if placement.anchor != nil && !explicit && project != spaces.active { return }
    // A detached one stays standalone: beside its chat if on screen, else the active pane.
    let detached = detachedBrowsers.contains(page.id)
    spaces.dock(
      page.id, in: project, beside: placement.anchor ?? (detached ? nil : placement.owner.id), edge: .trailing,
      owner: detached ? nil : placement.owner.id)
    persist()
  }

  /// The page goes away, and the agent gets an error if it tries again.
  func closeBrowser(_ page: BrowserPage) {
    browsers.close(page)  // → onClose removes the pane
  }

  /// This window archives and deletes, so it has the last word. A subagent the host just created
  /// may not have reached it: give it a moment.
  private func browserAdmission(_ thread: ThreadInfo) async -> BrowserAdmission {
    for _ in 0..<20 {
      switch BrowserAdmission.lineage(of: thread, known: { self.threadInfo(for: $0) }, isRetired: browsers.isRetired) {
      case .active: return .allow
      case .retired: return .refuse("This session or one of its parents was archived or deleted.")
      case .unknown: try? await Task.sleep(for: .milliseconds(150))
      }
    }
    return .refuse("Walrus doesn't know this session yet. Try again in a moment.")
  }

  /// Showing a page explicitly also selects it, even if its project or split was out of view.
  func showBrowser(_ page: BrowserPage) {
    if !SubagentNavigator.shared.path.isEmpty { SubagentNavigator.shared.close() }
    // Its chat first: that brings back a browser stashed with it. Not for a detached page, nor a
    // subagent already in the layout: opening the top-level chat would replace its group.
    let placement = browserPlacement(page)
    if !detachedBrowsers.contains(page.id), placement.anchor == nil || spaces.active != placement.owner.projectID {
      select(placement.anchor ?? placement.owner.id)
    }
    dockBrowser(page, explicit: true)
    select(page.id)  // also brings the main window forward from Settings
  }

  /// The selected thread, or the owner of the selected browser. Never hidden helpers or remote
  /// threads, whose agents can't reach it.
  var browserThread: ThreadInfo? {
    if let thread = selectedThread { return thread.isHidden || isRemote(thread) ? nil : thread }
    guard let id = selection, let page = browsers.page(pane: id) else { return nil }
    return threadInfo(for: page.thread.id)
  }

  /// In its project's workspace, and not behind the code.
  func isBrowserShown(for thread: ThreadInfo) -> Bool {
    guard let page = browsers.page(thread: thread.id) else { return false }
    if thread.projectID == spaces.active {
      if codeHidesPanes { return false }
      if let beside = codeViewPane, beside != page.id { return false }
    }
    return spaces.layout(for: thread.projectID).threadIDs.contains(page.id)
  }

  /// A pane the user just opened, with no address yet: its address field takes focus.
  var browserAddressFocus: UUID?

  /// The user's own way into a thread's browser: the same page the thread's agent drives. Opening
  /// makes the page if needed; toggling again hides the pane and keeps the page.
  func toggleBrowser() {
    guard let thread = browserThread else { return }
    if let page = browsers.page(thread: thread.id) {
      if isBrowserShown(for: thread) {
        removeFromWorkspace(page.id)
        if selection == page.id || selection == nil { select(thread.id) }
      } else {
        if page.url == nil { browserAddressFocus = page.id }
        showBrowser(page)
      }
      return
    }
    let page = BrowserPage(thread: thread, allowExternal: config.browserAllowExternal)
    browserAddressFocus = page.id
    browsers.open(page)  // → onOpen docks it when auto-open is on
    showBrowser(page)
  }

  /// A web address the browser's URL policy lets the selected chat's page open.
  func canOpenInWalrusBrowser(_ url: URL) -> Bool {
    ["http", "https"].contains(url.scheme?.lowercased()) && showingWorkspace && browserThread != nil
      && (try? BrowserURLPolicy.resolve(url.absoluteString, allowExternal: config.browserAllowExternal)) != nil
  }

  func openInWalrusBrowser(_ url: URL) {
    guard canOpenInWalrusBrowser(url), let thread = browserThread else { return NSSound.beep() }
    if !isBrowserShown(for: thread) { toggleBrowser() }
    browserAddressFocus = nil  // the address is already known
    browsers.page(thread: thread.id)?.userOpen(url.absoluteString)
  }

  func resizeSplit(_ id: UUID, fraction: Double) { workspace.resize(id, fraction: fraction) }

  // MARK: - Project spaces

  /// Sessions, terminals and TUIs of the previous project keep running. An empty workspace opens
  /// the project's most recent thread, unless its chats were closed to leave the code alone.
  func switchProject(_ id: UUID) {
    guard let project = projects.first(where: { $0.id == id }) else { return }
    peek = nil
    githubProject = nil
    if newChatProject != id { newChatProject = nil }
    closeGitGraph()
    if let d = openRambleID, rambles.first(where: { $0.id == d })?.projectID != id { openRambleID = nil }
    guard id != spaces.active || workspace.root == nil else { return }
    let codeAlone = markdownDocks[id].map { $0.isShown && $0.emptied } ?? false
    spaces.activate(id, fallback: codeAlone ? nil : mostRecentThread(in: project)?.id)
    if let a = workspace.active { focusComposer(a) }
    persist()
    if let preloadID { cancelSessionPreload(for: preloadID) }
  }

  /// ⇧⌘] / ⇧⌘[: the next / previous project, wrapping.
  func cycleProject(by offset: Int) {
    if let id = ProjectSpaces.cycle(from: spaces.active, order: projects.map(\.id), by: offset) {
      switchProject(id)
    }
  }

  /// Switches, then focuses a visible thread that waits on the user there. Closes an open new chat,
  /// so clicking the active project in the switcher returns to its workspace.
  func jumpToProject(_ id: UUID) {
    guard projects.contains(where: { $0.id == id }) else { return }
    newChatProject = nil
    switchProject(id)
    if let waiting = workspace.threadIDs.first(where: { existingSession($0)?.status == .needsInput }) {
      activatePane(waiting)
      focusComposer(waiting)
    }
  }

  private func mostRecentThread(in project: Project) -> ThreadInfo? {
    threads(in: project).max { $0.updated < $1.updated }
  }

  /// Agent preselected for a new thread: the project's default, the last used when enabled, then
  /// the global default, falling back to an installed one when known.
  func preferredAgent(for project: Project, on device: RemoteDevice? = nil, includeProjectDefault: Bool = true) -> String {
    var current = projects.first { $0.id == project.id } ?? project
    if !includeProjectDefault { current.defaultAgent = nil }
    return current.preferredAgent(
      enabled: (device.map { availableAgents(on: $0) } ?? availableAgents(in: current)).map(\.id),
      globalLast: lastAgent,
      globalDefault: config.defaultAgent,
      rememberLast: config.rememberLastAgent,
      available: current.isRemote || device != nil ? nil : readyAgentIDs,  // probed on this Mac
      globalDefaultIsExplicit: config.hasExplicitDefaultAgent) ?? ""
  }

  /// The project ⌘N, + and the other project commands target.
  var newThreadTarget: Project? {
    activeProject ?? projects.first
  }

  /// Activates a clicked pane without moving keyboard focus.
  func activatePane(_ id: UUID) {
    TranscriptCommands.shared.userActed(goingTo: id)
    guard workspace.active != id, workspace.threadIDs.contains(id) else { return }
    githubProject = nil
    newChatProject = nil
    closeGitGraph()
    workspace.focus(id)
    persist()
  }

  func toggleZoom(_ id: UUID) { workspace.toggleZoom(id) }

  /// Keeps the thread. A chat's companions come back when it is reopened. Refused when that would
  /// leave nothing on screen (`canClose`), which never happens in Code view.
  func closePane(_ id: UUID) {
    guard workspace.threadIDs.contains(id), workspace.canClose(id) || showingCode else { return }
    let wasActive = workspace.active == id, place = workPlace?.cwd
    workspace.remove(id)
    workspaceEmptied(closing: id, in: place)
    if wasActive, let next = workspace.active { focusPaneContent(next) }  // any pane kind
    persist()
  }

  /// Activates a visible pane and gives it the keyboard. A zoomed pane gives way.
  func focusPane(_ id: UUID) {
    guard workspace.threadIDs.contains(id) else { return }
    leaveBoards()
    workspace.open(id)
    revealPanes()
    focusPaneContent(id)
    persist()
  }

  /// So the highlighted pane and the one receiving keys never diverge.
  func focusPaneContent(_ id: UUID) {
    guard !codeHidesPanes else { return }  // see `revealPanes`
    TerminalCache.shared.forgetFocus()
    // The keyboard leaves the markdown panel, so its ⌘S / ⇧⌘P / Esc must stop winning.
    releaseMarkdownFocus()
    TranscriptCommands.shared.userActed(goingTo: id)
    // The destination might not have a view until the next render. Return
    // in that gap must never execute a partial line in the previous shell.
    let window = mainWindow
    let previous = window?.firstResponder as? WalrusTerminalView
    var destination: String?
    defer {
      if let window, let previous, window.firstResponder === previous,
        previous.sessionName != destination, !previous.hasMarkedText(), window.attachedSheet == nil {
        window.makeFirstResponder(nil)
      }
    }
    if let thread = threadInfo(for: id) {
      guard !TranscriptCommands.shared.claimsKeyboard(id) else { return }
      if let session = existingSession(id), OpenInTerminal.isTerminalUI(session) {
        let name = OpenInTerminal.sessionName(thread)
        destination = name
        focusPaneTerminal(name, in: id)
      } else {
        focusComposer(id)
      }
    } else if let entry = ScratchStore.shared.entry(id) {
      if entry.item.isTerminal {
        let name = ScratchWindows.sessionName(id)
        destination = name
        focusPaneTerminal(name, in: id)
      } else {
        ScratchTextView.focus(id, in: mainWindow)
      }
    } else if let page = browsers.page(pane: id), let window = mainWindow, page.webView.window === window {
      window.makeFirstResponder(page.webView)
    }
  }

  /// ⌥⌘→ / ⌥⌘←: the next or previous visible pane, in screen order, wrapping.
  func cyclePane(by offset: Int) {
    guard isMainWindowKey else { return }
    stepPane(by: offset)
  }

  /// Another pane, or in Code view the chat that was put away.
  var canStepPanes: Bool { workspace.threadIDs.count > 1 || (codeHidesPanes && hiddenChat != nil) }

  func stepPane(by offset: Int) {
    let ids = workspace.threadIDs
    guard ids.count > 1 else {
      if canStepPanes { bringBackChat() }
      return
    }
    let index = workspace.active.flatMap { ids.firstIndex(of: $0) } ?? 0
    focusPane(ids[((index + offset) % ids.count + ids.count) % ids.count])
  }

  /// ⌘W. Among several panes it closes the focused one, never the window. In Code view it is the
  /// editor's (`closeInEditor`) unless a chat has the keyboard. In Agents a file being read goes
  /// first; then a single pane, or a board, closes the window. A window without a close button (a
  /// settings popover) is left alone: nothing behind it may close.
  func performCloseCommand() {
    if let entry = ScratchWindows.keyTerminal {
      requestCloseScratch(entry.id)
      return
    }
    guard let key = NSApp.keyWindow else { return }
    guard let main = mainWindow, key === main else {
      if key.styleMask.contains(.closable) { key.performClose(nil) }
      return
    }
    guard main.attachedSheet == nil else { return }
    if showPalette {
      showPalette = false
      return
    }
    if peek == nil, showTerminal, terminalFilled || panelHasKeyboard {
      closeTerminalPanel()
      return
    }
    if closeInEditor() { return }
    // Before the window, and before the chats when it has the keyboard.
    if reader != nil, readerExpanded || FileReaderMarker.hasKeyboard || !showingWorkspace || workspace.threadIDs.count < 2 {
      return closeReader()
    }
    if showingCode, workspace.root == nil { return closeNewChatBesideCode() }
    guard showingCode || (showingWorkspace && workspace.threadIDs.count > 1) else {
      main.performClose(nil)
      return
    }
    guard let id = workspace.active, workspace.threadIDs.contains(id) else { return NSSound.beep() }
    closeAnyPane(id)
  }

  /// As its own ✕ does: a terminal asks, a browser is hidden, a chat leaves with its companions.
  func closeAnyPane(_ id: UUID) {
    if ScratchStore.shared.entry(id) != nil {
      requestCloseScratch(id)
    } else if browsers.page(pane: id) != nil {
      removeFromWorkspace(id)
    } else if workspace.canClose(id) || showingCode {
      closePane(id)
    } else {
      NSSound.beep()
    }
  }

  private func forgetThread(_ thread: ThreadInfo) {
    spaces.remove(thread: thread) {
      project(for: thread).flatMap { mostRecentThread(in: $0)?.id }
    }
    if let index = projects.firstIndex(where: { $0.id == thread.projectID }) {
      projects[index].threadOrder?.removeAll { $0 == thread.id }
    }
  }

  func archiveThread(_ thread: ThreadInfo) {
    let subtree = ThreadInfo.subtree(rootedAt: thread.id, in: threads)
    guard let root = subtree.first else { return }
    // The host keeps an open chat's record and runs its agent: with nobody to tell, the chat would
    // come back a moment later.
    if sessionHostError != nil, sessionHost != nil, subtree.contains(where: { sessions[$0.id] != nil }) {
      if !Snapshots.isIsolatedRun {
        NSAlert("Couldn’t archive “\(root.title)”", "The agent service isn’t connected. Reconnect it (⌘K › Reconnect Agent Service), then archive the chat.")
          .run(on: mainWindow)
      }
      return
    }
    for member in subtree.reversed() {
      browsers.retire(thread: member.id)
      sessions[member.id]?.shutdown()
      // A checkout may still be preparing before its child session exists.
      if let sessionHost { sessionHost.cancelSubagentSpawns(member.id) }
      else { subagentCoordinator.noteSessionCancelled(member.id) }
    }
    for member in subtree { OpenInTerminal.stopForArchive(member, model: self) }
    updateThread(root.id, save: false) { $0.archived = true }
    forgetThread(root)
    persist()
    refreshActivity()
    removeWorktreesOnArchive(of: root.id)
  }

  func unarchiveThread(_ thread: ThreadInfo) {
    restoreThread(thread)
    selection = thread.id
  }

  /// Unarchives without opening: a subagent is shown over its chat, not in a pane.
  func restoreThread(_ thread: ThreadInfo) {
    for member in ThreadInfo.subtree(rootedAt: thread.id, in: threads) { browsers.reinstate(thread: member.id) }
    if let s = sessions[thread.id] {
      s.updateThread { $0.archived = false }
    } else if let i = threads.firstIndex(where: { $0.id == thread.id }) {
      threads[i].archived = false
      threads[i].updated = Date()
      persist()
    }
    // Reread the disk so the banner and guards are right from the start.
    if !missingWorktrees.isEmpty || thread.isWorktree || thread.isSubagent { refreshMissingWorktrees() }
    // After a relaunch the layout doesn't know the terminals kept while it was archived: queue them
    // so they come back now. One left on screen is re-owned where it is.
    for entry in ScratchStore.shared.entries where entry.ownerThread == thread.id && !entry.windowed {
      if !spaces.allPaneIDs.contains(entry.id) {
        spaces.stashCompanion(entry.id, for: thread.id, in: thread.projectID)
      } else if spaces.owner(of: entry.id) == nil {
        spaces.attach(entry.id, to: thread.id, in: thread.projectID, focus: false)
      }
    }
  }

  private func updateSidebarThreads() {
    let groups = Dictionary(
      grouping: threads.filter { !$0.archived && !$0.isSubagent && !$0.isHidden }, by: \.projectID)
    for id in Set(projectThreads.keys).union(groups.keys) where groups[id] != projectThreads[id] {
      sidebarOrderCache[id] = nil
      withMutation(keyPath: \Self.[project: id]) { projectThreads[id] = groups[id] }
    }
    let childGroups = Dictionary(
      grouping: threads.filter { !$0.archived && $0.parentThreadID != nil },
      by: { $0.parentThreadID! }
    ).mapValues { $0.sorted { $0.created < $1.created } }
    for pid in Set(childThreadsByParent.keys).union(childGroups.keys)
    where childGroups[pid] != childThreadsByParent[pid] {
      withMutation(keyPath: \Self.[childrenOf: pid]) { childThreadsByParent[pid] = childGroups[pid] }
    }
    let archived = threads.filter { $0.archived && !$0.isSubagent && !$0.isHidden }.sorted { $0.updated > $1.updated }
    if archived != archivedThreads { archivedThreads = archived }
  }

  private subscript(project id: UUID) -> [ThreadInfo] {
    access(keyPath: \Self.[project: id])
    return projectThreads[id] ?? []
  }

  private subscript(thread id: UUID) -> ThreadInfo? {
    access(keyPath: \Self.[thread: id])
    return threadsByID[id]
  }

  private subscript(childrenOf parentID: UUID) -> [ThreadInfo] {
    access(keyPath: \Self.[childrenOf: parentID])
    return childThreadsByParent[parentID] ?? []
  }

  func childThreads(of parentID: UUID) -> [ThreadInfo] {
    self[childrenOf: parentID]
  }

  // MARK: - Queries

  var selectedThread: ThreadInfo? { selection.flatMap(threadInfo(for:)) }

  /// The selected thread, or the chat owning the selected terminal or browser — never a chat
  /// closed beside the editor (`closedChat`).
  var activeChat: ThreadInfo? {
    selectedThread ?? selection.flatMap { workspace.owner(of: $0) }.flatMap { threadInfo(for: $0) }
  }

  /// The active chat when its pane is actually visible (not hidden behind a board, code, a
  /// zoomed companion terminal/browser, or closed beside the editor), so destructive or mutating
  /// commands never hit a chat the user can't see.
  var visibleChat: ThreadInfo? {
    showingWorkspace && !codeHidesPanes ? watchedPane.flatMap(threadInfo(for:)) : nil
  }

  /// The selected thread, or the chat owning the selected terminal or browser, so panels don't come
  /// and go with the keyboard. A chat closed beside the code still names the checkout
  /// (`closedChat`).
  var chromeThread: ThreadInfo? {
    activeChat ?? closedChat
  }

  func threads(in project: Project) -> [ThreadInfo] {
    let members = self[project: project.id]
    if let cached = sidebarOrderCache[project.id], cached.order == project.threadOrder,
      cached.pins == project.pinnedThreads
    { return cached.threads }
    let ordered = project.orderedThreads(members)
    sidebarOrderCache[project.id] = (project.threadOrder, project.pinnedThreads, ordered)
    return ordered
  }

  func project(for thread: ThreadInfo) -> Project? {
    project(thread.projectID)
  }

  func project(_ id: UUID?) -> Project? {
    guard let id else { return nil }  // before reading the list, so a view isn't tied to it
    return projects.first { $0.id == id }
  }

  /// Resolves sidebar edits against the latest project, including drops from a filtered list.
  @discardableResult
  func editSidebar(in projectID: UUID, _ edit: (inout Project) -> Void) -> Bool {
    guard let index = projects.firstIndex(where: { $0.id == projectID }) else { return false }
    var project = projects[index]
    edit(&project)
    guard project != projects[index] else { return false }
    projects[index] = project
    persist()
    return true
  }

  @discardableResult
  func moveThread(_ id: UUID, toGroup groupID: UUID?, in projectID: UUID) -> Bool {
    guard let thread = threadInfo(for: id) else { return false }
    return editSidebar(in: projectID) { $0.moveThread(thread, toGroup: groupID) }
  }

  func beginGroup(dragging id: UUID, onto target: UUID? = nil) -> Bool {
    guard let source = threadInfo(for: id), let project = project(for: source),
      let members = project.newGroupMembers(dragging: id, onto: target, threads: threads)
    else { return false }
    threadGroupEditor = ThreadGroupEditRequest(projectID: project.id, initialThreads: members, anchor: target ?? id)
    return true
  }

  /// Missing or disabled agents get an inert placeholder, never another agent.
  func resolvedSpec(_ agentID: String, directStatus: Bool = false) -> AgentSpec {
    if directStatus || sessionHostError == nil, let a = config.agent(agentID), a.enabled { return a }
    return AgentSpec(id: agentID, name: agentName(agentID), command: [], enabled: false)
  }

  func unavailableAgentMessage(for thread: ThreadInfo) -> String? {
    if let sessionHostError { return sessionHostError }
    if isSwitchingCheckout(thread.cwd) { return "Changing checkout…" }
    if missingWorktrees.contains(thread.id) { return "This thread’s worktree is not on disk. Recreate it to continue." }
    if worktreeWork.contains(thread.id) { return "This thread’s worktree is being removed." }
    if isRemote(thread),
      case .unavailable(let reason) = SessionRoute.resolve(thread, project: project(for: thread), config: config) {
      return reason
    }
    if let a = config.agent(thread.agent), a.enabled { return nil }
    return "Agent ‘\(agentName(thread.agent))’ is missing or disabled — enable it in Settings"
  }

  /// Pushes edited agent specs to live sessions; they apply on next connect.
  private func agentsChanged(from old: [AgentSpec]) {
    // A different command or package may advertise different models and efforts.
    for a in config.agents where old.first(where: { $0.id == a.id }) != a {
      if sessionHost == nil { subagentCoordinator.forgetOptions(agent: a.id) }
    }
    for s in sessions.values {
      let spec = resolvedSpec(s.thread.agent, directStatus: s.thread.isStatusAgent == true)
      if spec != s.spec { s.updateSpec(spec) }
    }
    syncUsageAgents()
    if agentEditBaseline == nil { agentEditBaseline = old }
    scheduleAgentEditEffects(bridge: false)
  }

  @ObservationIgnored private var agentEditTask: Task<Void, Never>?
  @ObservationIgnored private var agentEditNeedsBridge = false
  /// The list before the current burst of edits, to compare the settled spec against.
  @ObservationIgnored private var agentEditBaseline: [AgentSpec]?

  /// Settings edits an agent spec per keystroke. Readiness probes, adapter installs (for half-typed
  /// packages) and host configs run once typing pauses; the config itself is saved on every change.
  private func scheduleAgentEditEffects(bridge: Bool) {
    if bridge { agentEditNeedsBridge = true }
    agentEditTask?.cancel()
    agentEditTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(400))
      guard !Task.isCancelled, let self else { return }
      self.agentEditTask = nil
      let bridge = self.agentEditNeedsBridge
      self.agentEditNeedsBridge = false
      let old = self.agentEditBaseline ?? []
      self.agentEditBaseline = nil
      if bridge { self.syncSubagentBridge() }
      self.refreshReadyAgents()
      if self.sessionHost == nil, !Snapshots.isIsolatedRun, !DemoData.isEnabled {
        AdapterInstaller.prewarm(self.config.agents, replacing: old)
      }
    }
  }

  /// Until the first probe finishes every enabled agent counts, so pickers never start empty.
  var availableAgents: [AgentSpec] {
    config.availableAgents { installedAgentIDs?.contains($0.id) ?? true }
  }

  func previewFiles(_ files: [String], in cwd: String) {
    guard Snapshots.isIsolatedRun else { return }
    fileIndex[cwd] = files
    fileIndexFreshUntil[cwd] = .infinity
  }

  /// For snapshots.
  func previewInstalledAgents(_ ids: Set<String>?) { installedAgentIDs = ids }

  /// Includes a `selected` agent that is gone, so a saved choice never renders blank.
  func agentChoices(in project: Project? = nil, keeping selected: String?) -> [AgentSpec] {
    var out = availableAgents(in: project)
    if let selected, !out.contains(where: { $0.id == selected }), let spec = config.agent(selected) {
      out.append(spec)
    }
    return out
  }

  /// Probes off the main thread which agents are installed, so new threads default to a working
  /// one. Also run when the app becomes active, to notice a CLI installed meanwhile.
  func refreshReadyAgents(throttled: Bool = false) {
    guard !Snapshots.isIsolatedRun, !DemoData.isEnabled else { return }
    // Activation can fire on every window switch, and the Node check spawns a process.
    if throttled, let last = lastReadinessRefresh, Date().timeIntervalSince(last) < 30 { return }
    lastReadinessRefresh = Date()
    let specs = config.agents
    readinessTask?.cancel()
    readinessTask = Task { [weak self] in
      let (probed, installed, setup) = await Task.detached(priority: .utility) {
        let installed = specs.filter(\.isInstalled)
        return (
          SubagentCoordinator.probeReadiness(for: specs.filter(\.enabled)), installed,
          SetupCheck.run(installedAgents: installed.filter(\.enabled))
        )
      }.value
      guard !Task.isCancelled, let self else { return }
      if self.setupReport != setup { self.setupReport = setup }
      let ready = Set(probed.filter(\.isInstalled).map(\.id)).intersection(installed.map(\.id))
      if self.readyAgentIDs != ready { self.readyAgentIDs = ready }
      let ids = Set(installed.map(\.id))
      if self.installedAgentIDs != ids { self.installedAgentIDs = ids }
      self.syncUsageAgents()
    }
  }

  /// Switched-off or missing agents aren't probed or shown.
  func syncUsageAgents() {
    let shown = Set(availableAgents.map(\.id))
    if usageMonitor.shownAgents != shown { usageMonitor.shownAgents = shown }
  }

  /// Opens the cache before publishing the session, so a prompt or replay cannot overwrite saved
  /// history still being loaded. Concurrent callers share the in-flight read.
  func loadSession(for thread: ThreadInfo, priority: TaskPriority = .userInitiated) async -> ThreadSession? {
    if let s = sessions[thread.id] { return s }
    if let task = loadingSessions[thread.id] { return await task.value }
    let id = thread.id
    let store = self.store
    let read = (preloadID == id ? preloadRead : nil) ?? Task.detached(priority: priority) {
      store.loadTranscript(id)
    }
    let task = Task<ThreadSession?, Never> { [weak self] in
      let cached = await read.value
      guard !Task.isCancelled, let self else { return nil }
      self.loadingSessions[id] = nil
      guard let current = self.threadInfo(for: id) else { return nil }
      return self.session(for: current, cachedItems: cached)
    }
    loadingSessions[id] = task
    return await task.value
  }

  /// Hovering warms one disk read without constructing sessions. A click can take it over.
  func preloadSession(for thread: ThreadInfo) {
    let id = thread.id
    guard !Snapshots.isIsolatedRun, preloadID != id else { return }
    if let preloadID { cancelSessionPreload(for: preloadID) }
    guard selection != id else { return }
    preloadID = id
    preloadTask = Task { [weak self, store] in
      do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
      // Decoding can't be interrupted: keep speculative reads serial as the pointer crosses rows.
      await self?.preloadWorker?.value
      guard !Task.isCancelled, let self, self.loadingSessions[id] == nil else { return }
      let read: Task<[ChatItem], Never>
      if let items = self.sessions[id]?.items {
        read = Task { items }
      } else {
        read = Task.detached(priority: .utility) { store.loadTranscript(id) }
        self.preloadRead = read
      }
      self.preloadWorker = Task.detached(priority: .utility) {
        let items = await read.value
        guard !Task.isCancelled, !items.isEmpty else { return }
        MarkdownParser.prewarm(items)
      }
    }
  }

  func cancelSessionPreload(for id: UUID) {
    guard preloadID == id else { return }
    preloadTask?.cancel()
    preloadTask = nil
    preloadWorker?.cancel()
    preloadRead = nil
    preloadID = nil
  }

  /// Reads the transcript synchronously, for snapshots and tests. UI uses `loadSession(for:)`.
  func session(for thread: ThreadInfo) -> ThreadSession {
    if let s = sessions[thread.id] { return s }
    return session(for: thread, cachedItems: store.loadTranscript(thread.id))
  }

  func session(for thread: ThreadInfo, cachedItems: [ChatItem]) -> ThreadSession {
    if let s = sessions[thread.id] { return s }
    // A host carried over from an older build may not know the Status read-only policy.
    let isStatus = thread.isStatusAgent == true
    let spec = resolvedSpec(thread.agent, directStatus: isStatus)
    let host = isStatus ? nil : sessionHost
    let s = host?.session(thread, spec: spec, cached: cachedItems)
      ?? ThreadSession(thread: thread, spec: spec, cachedItems: reconcileReturned(thread.id, cachedItems))
    s.checkoutChanging = { [weak self] cwd in self?.isSwitchingCheckout(cwd) == true }
    s.configurePermissions(config: config, project: project(for: thread))
    if isStatus {
      s.onNeedsInput = { [weak s] _ in s?.answerPlannerPermission() }
      s.onTurnEnd = { [weak self] info, reason in self?.statusTurnEnded(info, stopReason: reason) }
      s.onError = { [weak self] info, message in self?.statusFailed(info, message: message) }
      self[session: thread.id] = s
      return s
    }
    if let store = projectSkills.store, let project = project(for: thread) { s.projectSkills = (store, project) }
    subagentCoordinator.attachMCP(to: s)
    s.onOptionsChange = { [weak self] s in self?.subagentCoordinator.noteOptions(from: s) }
    s.onThreadChange = { [weak self] info in self?.threadChanged(info) }
    s.persistTranscript(in: store) { [weak self] in self?.touch(thread.id) }
    s.onNeedsInput = { [weak self] info in
      guard let self else { return }
      if info.isHidden {
        existingSession(info.id)?.answerPlannerPermission()
      } else {
        notifyNeedsInput(info)
        if info.isSubagent { island?.scheduleRefresh() }
      }
      subagentCoordinator.noteNeedsInput(info.id)
    }
    s.onTurnEnd = { [weak self] info, reason in
      self?.subagentCoordinator.noteTurnFinished(info.id, stopReason: reason)
      self?.turnEnded(info, reason: reason, reply: nil)
    }
    s.onError = { [weak self] info, msg in
      self?.subagentCoordinator.noteTurnError(info.id, message: msg)
      if !info.isSubagent && !info.isHidden {
        self?.notifyError(info, msg)
      }
    }
    s.onCancel = { [weak self] in
      self?.subagentCoordinator.noteSessionCancelled(thread.id)
    }
    s.onSettled = { [weak self] in self?.subagentCoordinator.noteSettled(thread.id) }
    s.onPromptsReturned = { [weak self] info, prompts in self?.restoreDraft(info.id, prompts) }
    s.onSubmissionAccepted = { [weak self] _, id in self?.draftStore.confirmSubmissions([id]) }
    self[session: thread.id] = s
    activity[thread.id] = (s.status, s.items.count, Date())
    return s
  }

  func existingSession(_ id: UUID) -> ThreadSession? { self[session: id] }

  /// Only mounted or previously opened sessions can have activity. Observe membership
  /// once so the island doesn't subscribe to every archived or unopened thread.
  var islandSessions: [UUID: ThreadSession] {
    _ = sessionMembershipRevision
    return sessions
  }

  func savedTranscript(_ id: UUID) async -> [ChatItem] {
    await Task.detached { [store] in store.loadTranscript(id) }.value
  }

  func status(of thread: ThreadInfo) -> ThreadStatus { self[session: thread.id]?.status ?? .idle }

  var attentionCount: Int { sessions.values.filter { !$0.thread.isHidden && $0.status == .needsInput }.count }

  var runningCount: Int { sessions.values.filter { !$0.thread.isHidden && $0.isBusy }.count }

  /// Quitting also stops Ramble planners, queued turns and background subagents. Only Status runs are disposable.
  var quitBusyCount: Int {
    let shared = StatusHelperCleanup(threads).sharedIDs
    // Lost, its chats show as stopped. While its process runs, what it was doing may still go on.
    let lost = sessionHost.map { $0.isLost || $0.closed } == true
    let running = sessionHost?.isHostRunning == true
    func works(_ s: ThreadSession) -> Bool {
      lost ? running && (s.isBusy || s.hasPendingPrompts || interruptedThreads.contains(s.thread.id)) : s.hasWorkForUpdate
    }
    return sessions.values.filter {
      works($0) && !outlivesQuit($0)
        && (shared.contains($0.thread.id)
          || !$0.thread.isStatusHelper(in: statusWorkDir, trackedID: statusRuns[$0.thread.projectID]?.threadID))
    }.count
  }

  /// Quitting only disconnects from these. Not one with follow-ups, which wait in this Mac's queue.
  var deviceBusyCount: Int { sessions.values.filter(outlivesQuit).count }

  private func outlivesQuit(_ session: ThreadSession) -> Bool {
    session.thread.isRemote && session.thread.remoteTurn == true && session.isBusy && !session.hasPendingPrompts
  }

  // MARK: - Mutations

  func addProject(path: String) {
    let url = URL(fileURLWithPath: path)
    if let existing = projects.first(where: { $0.path == url.path }) {
      switchProject(existing.id)
      newThreadProject = existing
      return
    }
    var p = Project(name: url.lastPathComponent, path: url.path)
    p.color = ProjectColors.next(for: projects)
    projects.append(p)
    projectSkills.refresh()
    switchProject(p.id)
    persist()
    if githubPollingEnabled { refreshGitHub(p) }
  }

  func removeProject(_ project: Project) {
    guard projects.contains(where: { $0.id == project.id }) else { return }
    // Save documents first. Keep the project intact if its private settings can't be removed.
    guard discardMarkdownDock(for: project.id, beforeClose: {
      // No servers are kept for a project on a device, so a damaged file must not hold it here.
      if project.isRemote { return true }
      do {
        try sharedMCP.forget([project.id])
        return true
      } catch {
        projectPrompts.removalError = error.localizedDescription
        return false
      }
    }) else { return }
    unrestoredTabs[project.id] = nil
    intelligentProjects.remove(project.id)
    cancelStatus(project.id)
    for d in rambles where d.projectID == project.id { discardRambleReceipts(in: d) }
    rambles.removeAll { $0.projectID == project.id }
    if let d = openRambleID, !rambles.contains(where: { $0.id == d }) { openRambleID = nil }
    deleteThreads(ThreadDeletion(removingProject: project.id, from: threads), forgetting: true)
    spaces.removeProject(project.id, order: projects.map(\.id))
    projects.removeAll { $0.id == project.id }
    projectSkills.forget(project.id)
    RemoteAnchor.remove(project)
    if let next = activeProject, workspace.root == nil {
      spaces.activate(next.id, fallback: mostRecentThread(in: next)?.id)
    }
    if collapsedProjects.contains(project.id) { setCollapsed(project, false) }
    statusCorruptCaches[project.id] = nil
    githubFeeds[project.id] = nil
    githubFetchedLive.remove(project.id)
    githubCache.delete(project.id)
    githubWrites[project.id] = nil
    if githubIssueEditor?.project.id == project.id { githubIssueEditor = nil }
    githubIssueDrafts.removeAll(project.id)
    if githubProject == project.id { closeGitHub() }
    if gitGraphProject == project.id { closeGitGraph() }
    if newChatProject == project.id { newChatProject = nil }
    if newThreadProject?.id == project.id { newThreadProject = nil }
    newChatDrafts[project.id] = nil
    newChatAttachments[project.id] = nil
    newChatSending[project.id] = nil
    promptRecall.forget(project.id)
    newChatErrors[project.id] = nil
    forgetCheckouts()
    // The project folder's own terminals go like those of its chats.
    let terminals = TerminalOwner.folder(project.path)
    TerminalTabStore.shared.removeAll(for: terminals)
    if !Snapshots.isIsolatedRun {
      let base = terminals.sessionName
      Task.detached { for name in Tmux.sessions() where name == base || name.hasPrefix(base + "-") { Tmux.kill(name) } }
    }
    persist()
    refreshMessageIndex()
  }

  @discardableResult
  func createThread(
    in project: Project, agent: String, cwd: String? = nil, branch: String? = nil,
    isWorktree: Bool = false, worktreePath: String? = nil, title: String? = nil, linkedItem: GitHubRef? = nil,
    terminalUI: Bool = false, prompt: String = "", launch: ThreadLaunchOptions = .init(),
    worktreeBaseSHA: String? = nil, freshWorktree: FreshWorktrees.Token? = nil,
    placement: DevicePlacement? = nil, select: Bool = true
  ) -> ThreadInfo {
    // A remote project works only in its device folder: a local one would run the agent here.
    let remote = project.isRemote || placement != nil
    let isWorktree = isWorktree && !remote, terminalUI = terminalUI && !remote
    var t = ThreadInfo(
      projectID: project.id, agent: agent, title: title ?? "New thread",
      cwd: remote ? project.path : cwd ?? project.path, branch: remote ? nil : branch, isWorktree: isWorktree,
      worktreePath: remote ? nil : worktreePath)
    // Given for a worktree cut just now, else what a thread already in this checkout recorded.
    t.worktreeBaseSHA = worktreeBaseSHA ?? (!isWorktree ? nil : threads.first {
      $0.isWorktree && $0.effectiveWorktreePath == t.effectiveWorktreePath && $0.worktreeBaseSHA != nil
    }?.worktreeBaseSHA)
    placement?.apply(to: &t)
    t.linkedItem = linkedItem
    if !terminalUI { launch.apply(to: &t) }
    if terminalUI, let spec = config.agent(agent) {
      OpenInTerminal.startInTerminalUI(&t, spec: spec, prompt: prompt)
    }
    threads.append(t)
    lastAgent = agent
    if let i = projects.firstIndex(where: { $0.id == project.id }) { projects[i].lastAgent = agent }
    if select {
      newChatProject = nil
      closeGitGraph()
      spaces.open(t.id, in: project.id)
      revealPanes()  // a chat just started is not left behind the editor
    }
    persist()
    if t.isWorktree {
      let folder = FreshWorktrees.claimedFolder(freshWorktree, at: t.effectiveWorktreePath)
      runWorktreeSetup(for: t, claimedFolder: folder)
    }
    // "New Thread in Same Folder" or a handoff can target a removed checkout.
    if !missingWorktrees.isEmpty { refreshMissingWorktrees() }
    return t
  }

  func deleteThread(_ thread: ThreadInfo) {
    if thread.isStatusHelper(in: statusWorkDir, trackedID: statusRuns[thread.projectID]?.threadID) {
      removeStatusThread(thread)
    } else {
      let deletion = ThreadDeletion(deletingThread: thread.id, from: threads, projects: projects)
      guard worktreeIdle(for: deletion.threads) else { return }
      deleteThreads(deletion)
    }
    persist()
    refreshMessageIndex()
  }

  /// One batch, so a worktree two of the threads share is cleaned up once.
  func deleteArchivedThreads(_ listed: [UUID]) {
    // A thread restored while the confirmation was open is no longer archived.
    let ids = ArchivedThreads.stillDeletable(listed, in: threads).map(\.id)
    let deletion = ThreadDeletion(deletingThreads: ids, from: threads, projects: projects)
    guard worktreeIdle(for: deletion.threads) else { return }
    deleteThreads(deletion)
    persist()
    refreshMessageIndex()
  }

  /// The index, sessions and transcript files share an ID namespace. A damaged index gives Status
  /// ownership of only its validated record, even when another shares its ID.
  @discardableResult
  func removeStatusThread(_ thread: ThreadInfo, trackedID: UUID? = nil, cleanup: StatusHelperCleanup? = nil) -> Bool {
    let projectID = thread.projectID
    let currentID = statusRuns[projectID]?.threadID
    let tracked = trackedID ?? currentID
    guard thread.isStatusHelper(in: statusWorkDir, trackedID: tracked) else { return false }
    let cleanup = cleanup ?? StatusHelperCleanup(threads)
    guard let index = cleanup.removalIndex(of: thread, in: threads, directory: statusWorkDir, trackedID: tracked)
    else { return false }
    let id = thread.id
    if currentID == id { statusRuns.removeValue(forKey: projectID)?.digestTask?.cancel() }
    threads.remove(at: index)
    guard !cleanup.sharedIDs.contains(id) else { return true }
    if let session = sessions[id], session.thread.projectID == projectID,
      session.thread.isStatusHelper(in: statusWorkDir, trackedID: tracked)
    {
      self[session: id] = nil
      // A quit or update can follow a normal completion immediately. Reap the helper before
      // releasing it, while the GUI can still SIGKILL it if it ignores EOF.
      session.terminateNow(grace: 0.1)
    }
    if sessions[id] == nil {
      activity[id] = nil
      loadingSessions.removeValue(forKey: id)?.cancel()
      // Older builds cached the digest and reply.
      store.deleteTranscript(id)
    }
    return true
  }

  private var workingDirectories: [String] { threads.flatMap(\.protectedCheckoutDirectories) + projects.map(\.path) }

  /// `forgetting`: the project is being removed, which leaves every checkout where it is.
  private func deleteThreads(_ deletion: ThreadDeletion, forgetting: Bool = false) {
    guard !deletion.threads.isEmpty else { return }
    let onDevices = forgetting ? [] : deviceWorktrees(leavingWith: deletion.threads)
    var terminalNames: Set<String> = []
    var tabPrefixes: [String] = []
    let cleanup = StatusHelperCleanup(threads)
    // Threads whose worktree is not theirs to clean up. Nothing of a remote project is local.
    let keepsWorktree = cleanup.sharedIDs.union(deletion.threads.filter(isRemote).map(\.id))
    var ordinary: [ThreadInfo] = []
    for thread in deletion.threads {
      if !removeStatusThread(thread, cleanup: cleanup) { ordinary.append(thread) }
    }
    let exclusive = ordinary.filter { !cleanup.sharedIDs.contains($0.id) }
    // Read now: the parents are about to leave the list.
    let landedIn = Dictionary(
      exclusive.filter { $0.isSubagent && $0.isWorktree }.map { ($0.id, $0.ancestorBranches(in: threads)) },
      uniquingKeysWith: { first, _ in first })
    // The host replies to each delete once its agent has exited; Git waits for those replies.
    var agentsStopped: [Task<Void, Never>] = []
    // One locked read-modify-write for the batch: Delete All Archived can remove hundreds.
    let deleted = Set(exclusive.map(\.id))
    if !deleted.isEmpty {
      for id in deleted { notificationPrefs.manualUnreadHold.release(id) }
      notificationPrefs.update { state in
        deleted.reduce(false) { changed, id in
          let unmuted = state.setMuted(false, thread: id)
          let unreadCleared = state.setManuallyUnread(false, thread: id)
          return changed || unmuted || unreadCleared
        }
      }
    }
    for thread in exclusive.reversed() {
      loadingSessions.removeValue(forKey: thread.id)?.cancel()
      deletedThreadIDs.insert(thread.id)
      if let sessionHost { agentsStopped.append(sessionHost.forget(thread.id)) }
      else { sessions[thread.id]?.shutdown() }
      self[session: thread.id] = nil
      activity[thread.id] = nil
      // Any write to `drafts`, even a no-op, invalidates each composer and queues a save.
      if drafts[thread.id] != nil { drafts[thread.id] = nil }
      promptRecall.forget(thread.id)
      removeAttachments(draftAttachments[thread.id] ?? [], from: thread.id)
      subagentCoordinator.noteThreadDeleted(thread.id)
      if sessionHost == nil { store.deleteTranscript(thread.id) }
      browsers.retire(thread: thread.id)
      guard !thread.isHidden else { continue }
      let names = terminalSessionNames(of: thread)
      TerminalTabStore.shared.removeAll(for: .thread(thread.id))
      guard !Snapshots.isIsolatedRun else { continue }
      for name in names { TerminalCache.shared.remove(name) }
      terminalNames.formUnion(names)
      tabPrefixes.append(terminalSessionName(thread) + "-")
    }
    removeDeviceWorktrees(onDevices, of: deletion.threads.map(\.id), after: agentsStopped)
    let sharedRecords = Set(ordinary.filter { cleanup.sharedIDs.contains($0.id) })
    threads.removeAll { deleted.contains($0.id) || sharedRecords.contains($0) }
    var feed = notifications
    if feed.remove(threads: deleted.union(sharedRecords.map(\.id))) {
      notifications = feed
      persistNotifications()
    }
    for id in Set(exclusive.map(\.projectID)) {
      if let index = projects.firstIndex(where: { $0.id == id }) {
        projects[index].removeFromThreadGroups(deleted)
        projects[index].unpin(deleted)
        projects[index].forgetUnified(deleted)
      }
    }
    for thread in exclusive { forgetThread(thread) }
    // Shown or stashed. (Archiving keeps them stashed for its return.)
    for thread in exclusive { spaces.forget(thread.id) }
    forgetCheckouts()
    for entry in ScratchStore.shared.entries where entry.ownerThread.map(deleted.contains) == true {
      // Stopped before the worktree is removed: a shell in it would keep files open.
      if entry.item.isTerminal, !Snapshots.isIsolatedRun { terminalNames.insert(ScratchWindows.sessionName(entry.id)) }
      discardScratch(entry)
    }

    // Nothing will ask for a worktree removed earlier: drop its `refs/walrus/removed` notes (the
    // recovery branch stays). Wait first for any in-flight `finish_agent_worktree remove`, in the
    // host or in-process, or its notes would be written after this.
    let worktrees = deletion.worktrees(protecting: workingDirectories).filter { !keepsWorktree.contains($0.id) }
    let removedEarlier = worktrees.compactMap { t in
      project(for: t).map { (repo: $0.path, path: t.effectiveWorktreePath) }
    }
    let hasHost = sessionHost != nil
    if !removedEarlier.isEmpty {
      Task.detached(priority: .utility) { [weak self, agentsStopped] in
        for stopped in agentsStopped { await stopped.value }
        if !hasHost { await self?.subagentCoordinator.waitForWorktreeRemovals(for: deleted) }
        for (repo, path) in removedEarlier where !FileManager.default.fileExists(atPath: path) {
          Git.forgetRemovedWorktree(repo: repo, path: path)
        }
      }
    }

    guard !terminalNames.isEmpty else { return }
    let leaving = Set(worktrees.filter { !$0.isHidden }.map(\.effectiveWorktreePath))
    checkoutsBeingDeleted.formUnion(leaving)
    for root in leaving {
      languageServers.stop(in: root)
      TerminalTabStore.shared.forgetFolders(in: root)
      unpinCheckouts(in: root)
    }
    Task.detached { [weak self, terminalNames, tabPrefixes, projects, agentsStopped] in
      defer {
        // Read off disk: a removal can fail, and an unfinished one can still be put back.
        let gone = leaving.filter { !FileManager.default.fileExists(atPath: $0) && !Git.removalPending($0) }
        Task { @MainActor [weak self] in
          self?.checkoutsBeingDeleted.subtract(leaving)
          // Only now: a file being read stays open while its worktree does.
          self?.forgetReaders { _, path in gone.contains { Git.path(path, isInside: $0) } }
          if !leaving.isEmpty {
            self?.worktreeEpoch += 1
            self?.retryWorktreeRecovery()
            for id in Set(deletion.threads.map(\.projectID)) { self?.worktreeChanges.refresh(id) }
            self?.projectSkills.refresh()
          }
        }
      }
      // A worktree setup still running would start a terminal after this sweep.
      await WorktreeSetupRuns.cancelAndWait(deleted)
      Self.endTerminals(terminalNames, prefixes: tabPrefixes, in: leaving)
      // Inherited terminals can share an owner's worktree: stop the whole batch before Git runs.
      for stopped in agentsStopped { await stopped.value }
      for root in leaving { await self?.waitForLanguageServers(in: root) }
      if !hasHost { await self?.subagentCoordinator.waitForWorktreeRemovals(for: deleted) }
      let directories = await self?.workingDirectories ?? []
      var keptBranches: [String] = []
      // Children first: a branch a child merged into must still stand when the child is checked.
      for thread in deletion.worktrees(protecting: directories).reversed()
      where !thread.isHidden && !keepsWorktree.contains(thread.id) {
        // The checkout root: a subagent can start in a subdirectory of its worktree.
        let path = thread.effectiveWorktreePath
        let exists = FileManager.default.fileExists(atPath: path)
        let unsaved = await self?.unsavedWorktreeMessage(path)
        if Git.removalPending(path) || unsaved != nil {
          await self?.postNotification(
            .error, "Worktree cleanup needs attention for “\(thread.title)”",
            unsaved ?? "Worktree removal is unfinished at \(path). Check Worktrees for recovery options.",
            agent: thread.agent)
          continue
        }
        if thread.isSubagent {
          let repo = projects.first { $0.id == thread.projectID }?.path ?? Git.mainWorktreePath(path) ?? path
          if exists {
            // Whatever it holds is saved, never a reason to leave a checkout no thread points at.
            // But a worktree that took its place isn't this thread's to remove, and a process still
            // writing there would lose what it writes after the save.
            let result: Result<String?, GitError>
            if let running = await CheckoutProcesses.waitUntilEmpty(path) {
              result = .failure(GitError(running))
            } else if let reason = await self?.unsavedWorktreeMessage(path) {
              result = .failure(GitError(reason))
            } else if !Git.isSubagentCheckout(repo: repo, thread: thread) {
              result = .failure(GitError("This isn’t the worktree Walrus made for the subagent any more."))
            } else {
              result = Git.removeWorktreeKeepingBranch(path: path)
            }
            await self?.noteWorktreeDeleted(thread, result)
            guard case .success = result else { continue }
          }
          // Also when the worktree went earlier: this thread was the last to know the branch.
          if case .kept = Git.cleanUpSubagentBranch(
            repo: repo, thread: thread, landedIn: landedIn[thread.id] ?? [], requireNote: false), let branch = thread.branch
          {
            keptBranches.append(branch)
          }
          continue
        }
        // Removed earlier while the thread stayed: its notes were dropped above.
        guard exists else { continue }
        let running = await CheckoutProcesses.waitUntilEmpty(path)
        let unsavedNow = await self?.unsavedWorktreeMessage(path)
        let result = (running ?? unsavedNow).map { .failure(GitError($0)) } ?? Git.removeWorktreeKeepingBranch(path: path)
        await self?.noteWorktreeDeleted(thread, result)
      }
      // One notice for the lot: nothing in Walrus names these branches any more.
      if !keptBranches.isEmpty {
        await self?.postNotification(
          .finished,
          "Kept \(keptBranches.count == 1 ? "a subagent branch" : "\(keptBranches.count) subagent branches") with unmerged work",
          UnmergedSubagentWork.branchList(keptBranches))
      }
    }
  }

  /// Silent unless work was saved or the checkout is still there.
  private func noteWorktreeDeleted(_ thread: ThreadInfo, _ result: Result<String?, GitError>) {
    switch result {
    case .success(nil): break
    case .success(let saved?):
      postNotification(
        .finished, "Saved work from “\(thread.title)”",
        "Recovery branch \(saved) contains the worktree’s last saved state.", agent: thread.agent)
    case .failure(let error):
      postNotification(
        .error, "Worktree cleanup needs attention for “\(thread.title)”",
        "\(thread.effectiveWorktreePath)\n\(error.message)", agent: thread.agent)
    }
  }

  /// Edits a thread through its session, whose copy (here or in the session host) is the one that
  /// lasts, or in the index when it has none. A caller that persists anyway passes `save: false`.
  func updateThread(_ id: UUID, save: Bool = true, _ change: (inout ThreadInfo) -> Void) {
    if let s = sessions[id] {
      s.updateThread(change)
    } else if let i = threads.firstIndex(where: { $0.id == id }) {
      change(&threads[i])
      if save { persist() }
    }
  }

  /// One host reply can finish several turns and add several children. Publish those edits
  /// together, before processing notices, so we index, sort and save the library just once.
  func withSessionChanges(_ apply: () -> Void) {
    guard deliveryThreads == nil else { return apply() }
    deliveryThreads = DeliveryThreads()
    apply()
    guard let changes = deliveryThreads else { return }
    deliveryThreads = nil
    guard !changes.byID.isEmpty else { return }
    // Keep existing sidebar order. New subagents arrive with parents before children.
    var next = threads
    for i in next.indices {
      if let changed = changes.byID[next[i].id] { next[i] = changed }
    }
    let added = changes.additions.compactMap { changes.byID[$0] }
    next += added
    threads = next
    if added.contains(where: \.isWorktree) { projectSkills.refresh() }
    persist()
  }

  private func threadChanged(_ info: ThreadInfo) {
    if info.archived || info.terminalHandoff == true { sessions[info.id]?.cancelComposerFileCheck() }
    // Skip echoes: every write re-sorts the sidebar and invalidates every view reading the list.
    guard let old = deliveryThreads?.byID[info.id] ?? threadsByID[info.id], info != old else { return }
    if deliveryThreads != nil {
      deliveryThreads?.byID[info.id] = info
    } else if let i = threads.firstIndex(where: { $0.id == info.id }) {
      threads[i] = info
      persist()
    }
    // An agent switch, here or in the session host, changes which spec the session runs.
    if let s = sessions[info.id], s.spec.id != info.agent {
      s.updateSpec(resolvedSpec(info.agent, directStatus: info.isStatusAgent == true))
    }
  }

  func persist() {
    var s = AppState()
    s.projects = projects
    s.threads = threads
    spaces.save(into: &s)
    s.lastAgent = lastAgent
    s.rambles = rambles.isEmpty ? nil : rambles
    store.save(s)
  }

  /// Isolated runs read the user's config but never write it back.
  func saveConfig() {
    guard !Snapshots.isIsolatedRun else { return }
    store.saveConfig(config)
  }

  var globalSubagentSkillEnabled: Bool {
    config.globalSubagentSkillEnabled ?? SubagentSkill.isGlobalSkillInstalled()
  }

  /// Keep the choice after an uninstall so future updates respect it.
  func setGlobalSubagentSkillEnabled(_ enabled: Bool) throws {
    if enabled {
      try SubagentSkill.installGlobalSkill()
    } else {
      try SubagentSkill.uninstallGlobalSkill()
    }
    config.globalSubagentSkillEnabled = enabled
  }

  private func turnEnded(_ info: ThreadInfo, reason: String?, reply: String?) {
    // A hidden planner still needs its reply, even though it never announces a finish.
    if info.rambleID != nil, threadInfo(for: info.id) != nil {
      rambleTurnEnded(info, stopReason: reason, reply: reply)
    }
    guard let current = threadForNotification(info.id) else { return }
    island?.turnEnded(current.id, reason: reason)
    if !current.isSubagent && reason != "cancelled" { notifyFinished(current) }
  }

  /// Return may still be checking an attachment. Moving the mirror to a new
  /// host cancels that check before the host ever sees the prompt.
  private func blocksHostUpdate(_ session: ThreadSession) -> Bool {
    session.hasWorkForUpdate || session.composerFileCheck != nil
  }

  var hostUpdateBusyCount: Int { sessions.values.filter(blocksHostUpdate).count }

  /// Recheck the host and active sessions after the probe.
  private func checkHostUpdate() {
    guard let host = sessionHost, !didHandOff, sessionHostError == nil else { return }
    if host.closed { return finishHostUpdate() }
    nextHostUpdateCheck = Date().addingTimeInterval(10)
    guard !sessions.values.contains(where: blocksHostUpdate) else { return }
    Task { [weak self] in
      guard await host.readyForIdleCheck(), let self, self.sessionHost === host else { return }
      self.finishHostUpdate()
    }
  }

  /// Don't warn about interrupting agents for a control that's about to finish.
  /// The caller may only offer to interrupt the same host the user asked about.
  func requestHostRestart() async -> SessionHostClient? {
    guard sessionHostUpdatePending, !didHandOff, sessionHostError == nil, let host = sessionHost else { return nil }
    if hostUpdateBusyCount == 0 {
      let ready = host.closed ? true : await host.readyForIdleCheck(waitForControls: .seconds(1))
      guard sessionHost === host, !Task.isCancelled else { return nil }
      if ready { finishHostUpdate() }
    }
    guard sessionHost === host, sessionHostUpdatePending, !didHandOff, sessionHostError == nil else { return nil }
    return host
  }

  func finishHostUpdate(force: Bool = false) {
    guard sessionHostUpdatePending, !didHandOff, let host = sessionHost else { return }
    // Lost: nothing to retire until it is back.
    guard sessionHostError == nil else { return }
    nextHostUpdateCheck = Date().addingTimeInterval(10)
    do {
      if !host.closed {
        if force { try host.quit() }
        else if try !host.retireIfIdle(mirrorsIdle: !sessions.values.contains(where: blocksHostUpdate)) { return }
      }
      // Quit can deliver final ACP session IDs. Boot the replacement from that index.
      persist()
      store.flush()
      startSessionHost()
    } catch {
      nextHostUpdateCheck = Date().addingTimeInterval(60)
      if force {
        postNotification(.error, "Could not restart the session host", error.localizedDescription)
      } else {
        NSLog("Walrus could not retire the session host: %@", error.localizedDescription)
      }
    }
  }

  private static let hostStopped = "The agent service stopped. Your chats are saved."
  private static let hostReconnecting = "Reconnecting to the agent service…"

  private func sessionHostLost(_ message: String) {
    NSLog("walrus: lost the session host: %@", message)
    guard !didHandOff else { return }
    interruptedThreads = Set(sessions.values.filter(\.hasWorkForUpdate).map(\.thread.id))
    sessionHostError = Self.hostStopped
    sessionHost?.linkLost(Array(sessions.values), message: Self.hostStopped)
    retryWorktreeRecovery()
    if hostReconnects.allowsAutomatic() { reconnectSessionHost() } else { reportHostStopped() }
  }

  private func reportHostStopped() {
    postNotification(
      .error, "Agent service stopped",
      offersHostReconnect
        ? "Your chats are saved. Click Reconnect in a chat, or press ⌘K and choose Reconnect Agent Service."
        : "Quit and reopen Walrus. Your chats are saved.")
  }

  /// Takes the lost host over again, or starts a new one once its process has ended. One that runs
  /// but doesn't answer is left alone: its agents may be working.
  func reconnectSessionHost() {
    guard sessionHostError != nil, !reconnectingHost, !didHandOff, let lost = sessionHost else { return }
    reconnectingHost = true
    sessionHostError = Self.hostReconnecting
    Task {
      let state = await lost.findHost()
      defer { reconnectingHost = false }
      guard !didHandOff, sessionHost === lost else { return }
      guard state != .silent else {
        sessionHostError = "The agent service isn’t responding. If Reconnect doesn’t help, quit and reopen Walrus."
        return reportHostStopped()
      }
      lost.letGo()
      // A new host boots from the index.
      persist()
      await Task.detached { [store] in store.flush() }.value
      guard !didHandOff, sessionHost === lost else { return }
      // `lost` stays in place, and with it the way to look for its host again, until the new
      // client works.
      defer { pendingSessionHost = nil }
      do {
        guard let host = try makeSessionHost(recover: false, reattaching: state == .answering ? lost : nil) else { return }
        pendingSessionHost = host
        try await host.startAndConfigure(config, projects: projects)
        guard !didHandOff, sessionHost === lost else { return host.discard() }
        if host.isLost { throw SubagentBridgeServer.BridgeError.closed }
        sessionHost = host
        host.activate()
        adoptSessionHost(host)
        sessionHostReconnected(host)
      } catch {
        pendingSessionHost?.discard()
        guard !didHandOff else { return }
        NSLog("walrus: could not reconnect the session host: %@", error.localizedDescription)
        sessionHostError = Self.hostStopped
        reportHostStopped()
      }
    }
  }

  private func sessionHostReconnected(_ host: SessionHostClient) {
    // Changed while nobody could be told: settings, deletes, and chats made since (it skips the
    // ones it runs).
    syncSubagentBridge()
    for id in deletedThreadIDs { host.forget(id) }
    host.index(threads.filter { $0.isStatusAgent != true })
    if !host.reattached {
      for id in interruptedThreads {
        guard let thread = threadInfo(for: id), !thread.isHidden, !thread.isSubagent, !thread.archived else { continue }
        let notice = "The agent service restarted while this chat was working. Send a message to continue."
        // In the chat too: one being looked at gets no notification.
        if let s = sessions[id], s.submissionNotice == nil { s.submissionNotice = notice }
        notifyError(thread, notice)
      }
    }
    interruptedThreads = []
    reconnectDeviceTurns()
  }

  /// Late deliveries and notices for a deleted thread go nowhere. The host supplies
  /// every row on first delivery, including for children that are new to this window.
  func sessionForDelivery(_ info: ThreadInfo) -> ThreadSession? {
    guard !deletedThreadIDs.contains(info.id) else { return nil }
    if let s = sessions[info.id] { return s }
    if let known = threadInfo(for: info.id) { return session(for: known, cachedItems: []) }
    guard info.isSubagent, projects.contains(where: { $0.id == info.projectID }) else { return nil }
    if deliveryThreads != nil {
      deliveryThreads?.byID[info.id] = info
      deliveryThreads?.additions.append(info.id)
    } else {
      threads.append(info)
      if info.isWorktree { projectSkills.refresh() }
      persist()
    }
    return session(for: info, cachedItems: [])
  }

  /// A client wired to this model, not started yet. Nil in builds without a host.
  private func makeSessionHost(recover: Bool, reattaching lost: SessionHostClient? = nil) throws -> SessionHostClient? {
    // SwiftPM development and snapshot runs have no updater: they keep direct sessions.
    guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil,
      let executable = Bundle.main.executableURL else { return nil }
    let helper = executable.deletingLastPathComponent().appendingPathComponent("walrus-mcp")
    let host = try SessionHostClient(helper: helper, store: store,
      handoffs: stateDir.appendingPathComponent("session-updates"),
      guiBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
      recoverHandoff: recover, reattaching: lost)
    host.browser = browsers
    host.withSessionChanges = { [weak self] apply in self?.withSessionChanges(apply) }
    host.sessionForDelivery = { [weak self] info in self?.sessionForDelivery(info) }
    host.onInstallRequested = {
      DispatchQueue.main.async { AppUpdater.shared.installFromCommandLine() }
    }
    host.onTurnEnd = { [weak self] in self?.turnEnded($0, reason: $1, reply: $2) }
    host.onWorktreeSetupNotice = { [weak self] in self?.reportWorktreeSetup($0) }
    host.onWorktreeRemovedNotice = { [weak self] in self?.noteWorktreeRemoved($0) }
    return host
  }

  /// A replacement's synchronous configure can fail after it started listening.
  /// Let the startup caller handle that failure before enabling automatic reconnects.
  private func observeSessionHost(_ host: SessionHostClient) {
    host.onFailure = { [weak self, weak host] message in
      guard let self, let host, sessionHost === host else { return }
      sessionHostLost(message)
    }
    sessionHostUpdatePending = host.isStale
  }

  /// Every open chat moves to `host`, started and configured in place of an earlier one.
  private func adoptSessionHost(_ host: SessionHostClient) {
    subagentBridgeRunning = !host.bridgePath.isEmpty
    sessionHostError = nil
    for s in sessions.values { s.updateSpec(resolvedSpec(s.thread.agent)) }
    host.reconnect(Array(sessions.values))
    retryWorktreeRecovery()
    observeSessionHost(host)
  }

  private func startSessionHost(fresh: Bool = false) {
    let previous = sessionHost
    var started: SessionHostClient?
    do {
      guard let host = try makeSessionHost(recover: previous == nil && !fresh) else { return }
      started = host
      sessionHost = host
      try host.start()
      if previous != nil {
        try host.configure(config, projects: projects)
        adoptSessionHost(host)
      } else {
        observeSessionHost(host)
      }
    } catch {
      started?.discard()
      sessionHost = previous
      // The recorded host can refuse us: another copy of Walrus owns it, or it stopped right after
      // the launch check. Start our own rather than run without one.
      if previous == nil, !fresh {
        NSLog("walrus: could not reattach to the running session host (%@); starting a new one", error.localizedDescription)
        startSessionHost(fresh: true)
        return
      }
      // Kept, though closed, so chats opened now are its mirrors and a reconnect can move them.
      if previous == nil { sessionHost = started }
      subagentBridgeRunning = false
      NSLog("walrus: could not start the session host: %@", error.localizedDescription)
      sessionHostError = sessionHost == nil
        ? "The agent service could not start. Quit and reopen Walrus. Your chats are saved." : Self.hostStopped
      reportHostStopped()
    }
  }

  func prepareForUpdate() throws {
    guard !didHandOff else { return }
    if let sessionHost {
      // A lost one can't be told. It sees this window exit, and the relaunch looks for it.
      if !sessionHost.closed, !sessionHost.isLost { try sessionHost.handOff() }
      for session in sessions.values { session.cancelComposerFileCheck() }
      didHandOff = true
      pendingSessionHost?.discard()
    } else if quitBusyCount > 0 {
      throw NSError(domain: "Walrus", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "The session host is unavailable. Let active Chat turns finish before updating."])
    }
  }

  /// Quit's "Stop Agents and Quit": no host grace period for busy ones.
  @ObservationIgnored var stopAgentsOnQuit = false

  /// Whether busy agents can outlive quitting for `SessionHostClient.agentGrace`: only on a
  /// connected host from this build. Others are retired at the next launch, and old ones have no
  /// time limit.
  var canKeepAgentsAfterQuit: Bool {
    guard let sessionHost else { return false }
    // A lost one that still runs sees this window exit, and does the same.
    return (sessionHost.isLost ? sessionHost.isHostRunning : !sessionHost.closed) && !sessionHost.isStale
  }

  private func quitSessionHost(_ host: SessionHostClient) {
    // Nothing to wait for. One still running sees this window exit and stops, or keeps busy agents
    // for the next launch.
    if host.closed || host.isLost {
      if stopAgentsOnQuit || !canKeepAgentsAfterQuit { host.stopLostHost() }
      return
    }
    if stopAgentsOnQuit || !canKeepAgentsAfterQuit {
      try? host.quit()
      return
    }
    do {
      try host.handOff()
      didHandOff = true
    } catch {
      NSLog("walrus: could not keep agents running after quit: %@", error.localizedDescription)
      try? host.quit()
    }
  }

  func shutdownAll() {
    saveEditorTabs()
    languageServers.stopAll(now: true)
    for session in sessions.values { session.cancelComposerFileCheck() }
    handoffDraft?.stopSummarizing()
    // Pages are ephemeral: don't save their panes into the layouts.
    browsers.closeAll()
    let tracked = statusRuns.compactMapValues(\.threadID)
    for run in statusRuns.values { run.digestTask?.cancel() }
    statusRuns.removeAll()
    let cleanup = StatusHelperCleanup(threads)
    for thread in threads {
      removeStatusThread(thread, trackedID: tracked[thread.projectID], cleanup: cleanup)
    }
    // Text still in a box that hasn't reached its saved place. Before the host, which can take a
    // while to stop.
    for id in Array(rambleTyping.keys) { saveRambleDraft(id) }
    for id in Array(rambleTitling.keys) { saveRambleTitle(id) }
    island?.handOffDrafts()
    persist()
    store.flush()
    draftStore.flush()
    if let sessionHost {
      pendingSessionHost?.discard()
      if !didHandOff { quitSessionHost(sessionHost) }
      didHandOff = true
    } else {
      subagentCoordinator.bridge.stop()
      subagentCoordinator.stopLookups()
      for s in sessions.values { s.terminateNow() }
    }
    subagentBridgeRunning = false
    persist()
    store.flush()
    draftStore.flush()
    notificationPrefs.flush()
    githubCache.flush()
    githubIssueDrafts.flush()
    subagentCoordinator.flushCatalog()
    ScratchStore.shared.flush()
    TerminalTabStore.shared.flush()
    projectSkills.finishChanges()
  }

  // MARK: - In-app notification feed

  /// Persisted, capped.
  func postNotification(_ n: AppNotification) {
    notifications.add(n)
    persistNotifications()
  }

  /// `thread` is where the notice is filed. One about a deleted thread names only its `agent`.
  func postNotification(
    _ kind: AppNotification.Kind, _ title: String, _ body: String, thread: ThreadInfo? = nil, agent: String? = nil
  ) {
    postNotification(
      AppNotification(kind: kind, title: title, body: body, threadID: thread?.id, agent: thread?.agent ?? agent))
  }

  func markNotificationRead(_ id: UUID) {
    notifications.markRead(id)
    persistNotifications()
  }

  func markAllNotificationsRead() {
    notificationPrefs.manualUnreadHold.clear()
    notificationPrefs.update { $0.clearManualUnread() }
    notifications.markAllRead()
    persistNotifications()
  }

  func clearNotifications() {
    notifications.clear()
    persistNotifications()
  }

  /// Jumps to a notification's thread (or GitHub link) and marks it read.
  func open(_ n: AppNotification) {
    markNotificationRead(n.id)
    if let t = n.threadID, isAvailable(t) {
      openNotification(thread: t, session: n.sessionID)
    } else if let t = n.threadID, threadInfo(for: t)?.archived == true {
      selection = t  // shown on its own, as from the sidebar's archive
      showMainWindow()
    } else if let u = n.url, let url = URL(string: u) {
      NSWorkspace.shared.open(url)
    } else {
      showMainWindow()
    }
  }

  private func persistNotifications() {
    store.saveNotifications(notifications, to: notificationsURL)
  }

  private var notificationsURL: URL { stateDir.appendingPathComponent("notifications.json") }

  @discardableResult
  func startThread(
    in project: Project, agent: String, cwd: String? = nil, branch: String? = nil,
    isWorktree: Bool = false, worktreePath: String? = nil, firstMessage: String = "", title: String? = nil,
    linkedItem: GitHubRef? = nil, terminalUI: Bool = false, launch: ThreadLaunchOptions = .init(),
    worktreeBaseSHA: String? = nil, freshWorktree: FreshWorktrees.Token? = nil,
    placement: DevicePlacement? = nil, select: Bool = true
  ) -> ThreadInfo {
    let terminalUI = terminalUI && !project.isRemote && placement == nil  // the message goes to the chat instead
    // A chat on a device doesn't work in the checkout here, whatever is happening to it.
    let changing = placement == nil && isSwitchingCheckout(cwd ?? project.path)
    let t = createThread(
      in: project, agent: agent, cwd: cwd, branch: branch, isWorktree: isWorktree, worktreePath: worktreePath, title: title,
      linkedItem: linkedItem, terminalUI: terminalUI && !changing, prompt: firstMessage, launch: launch,
      worktreeBaseSHA: worktreeBaseSHA, freshWorktree: freshWorktree, placement: placement, select: select)
    if changing {
      if !firstMessage.isEmpty { insertIntoComposer(firstMessage, thread: t.id, focus: false) }
      return t
    }
    let text = firstMessage.trimmingCharacters(in: .whitespacesAndNewlines)
    if !terminalUI, !text.isEmpty {
      // The first send can sit behind controls from other chats just as long
      // as a follow-up. Give it the same outbox and leave a draft on refusal.
      insertIntoComposer(text, thread: t.id, focus: false)
      submitComposerDraft(text, in: session(for: t, cachedItems: []))
    } else if !terminalUI, !launch.isDefault {
      // No first message: connect now so the picks apply and the thread opens ready.
      session(for: t, cachedItems: []).connect()
    }
    return t
  }

  // MARK: - GitHub

  /// Polling is on in Settings and not disabled by `WALRUS_NO_GITHUB_POLL`.
  var githubPollingEnabled: Bool {
    !Snapshots.isIsolatedRun && config.githubPolling && ProcessInfo.processInfo.environment["WALRUS_NO_GITHUB_POLL"] == nil
  }

  /// (Re)arms the poller from config: every project now and every `githubPollInterval`.
  func startGitHubPolling() {
    githubTimer?.invalidate()
    githubTimer = nil
    guard githubPollingEnabled else { return }
    let interval = max(config.githubPollInterval, 30)
    githubTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
      // Nobody sees the feed in the background; `resumeGitHubPolling` catches up.
      MainActor.assumeIsolated { if AppActivity.shared.isForeground { self?.refreshAllGitHub() } }
    }
    githubTimer?.tolerance = interval / 10
    refreshAllGitHub()
  }

  /// On return to the foreground, refreshes projects whose feed is older than one interval.
  func resumeGitHubPolling() {
    guard githubTimer != nil, githubPollingEnabled else { return }
    let interval = max(config.githubPollInterval, 30)
    for p in projects where (githubFeeds[p.id]?.fetchedAt).map({ Date().timeIntervalSince($0) >= interval }) ?? true {
      refreshGitHub(p)
    }
  }

  func refreshAllGitHub() {
    for p in projects { refreshGitHub(p) }
  }

  /// No-op while a fetch is in flight. On failure the previous items are kept.
  func refreshGitHub(_ project: Project) {
    let id = project.id
    guard !project.isRemote, !Snapshots.isIsolatedRun, !githubLoading.contains(id) else { return }
    githubLoading.insert(id)
    let path = project.path
    let started = Date()
    Task {
      let result = await Task.detached(priority: .utility) {
        GitHubFeedFetcher.fetch(repo: path)
      }.value
      githubLoading.remove(id)
      guard projects.contains(where: { $0.id == id }) else { return }
      var feed = githubFeeds[id] ?? GitHubFeed()
      switch result {
      case .success(let items):
        if feed.fetchedAt != nil, config.notifyGitHub {
          let name = project.name
          for c in GitHubChanges.diff(old: feed.items, new: items) {
            notifyGitHub(c, project: name)
          }
        }
        let merged = GitHubIssues.merging(githubWrites[id] ?? [], into: items, fetchStarted: started)
        githubWrites[id] = merged.late.isEmpty ? nil : merged.late
        feed.items = merged.items
        feed.fetchedAt = Date()
        feed.error = nil
        feed.errorKind = nil
        githubFetchedLive.insert(id)
        githubCache.save(id, feed)
      case .failure(let e):
        feed.error = e.message
        feed.errorKind = e.kind
      }
      if githubFeeds[id] != feed { githubFeeds[id] = feed }
    }
  }

  func openGitHub(_ project: Project, item: GitHubItem? = nil) {
    if refusesRemote(project.isRemote) { return }
    leaveBoards()
    if project.id != spaces.active { switchProject(project.id) }
    githubFocusItem = item?.id
    githubProject = project.id
    if !githubFetchedLive.contains(project.id) { refreshGitHub(project) }
    showMainWindow()
  }

  func closeGitHub() {
    githubProject = nil
  }

  func openGitGraph(_ project: Project, cwd: String? = nil) {
    if refusesRemote(project.isRemote) { return }
    // From one of its two views to the other: the same checkout.
    let open = gitGraphProject == project.id ? gitGraphCWD : nil
    leaveBoards()
    if project.id != spaces.active { switchProject(project.id) }
    // The checkout being worked in, as Files and Changes show it.
    let here = workPlace.flatMap { place in
      (place.thread.flatMap(threadInfo(for:))?.projectID ?? activeProjectID) == project.id ? place.cwd : nil
    }
    graphShowsCode = false
    gitGraphCWD = cwd ?? open ?? here ?? project.path
    gitGraphProject = project.id
    showMainWindow()
  }

  func closeGitGraph() {
    gitGraphProject = nil
    gitGraphCWD = nil
    graphShowsCode = false
    codeMap?.cancel()
  }

  /// The open graph's project, the active one, or the first. Nil when it is on another device.
  var gitGraphTargetProject: Project? { boardTarget(gitGraphProject) }

  /// The project ⇧⌘G opens, by the same rule.
  var githubTargetProject: Project? { boardTarget(githubProject) }

  private func boardTarget(_ open: UUID?) -> Project? {
    let project = project(open) ?? newThreadTarget
    return project?.isRemote == true ? nil : project
  }

  /// Non-archived thread already working on `item` in `project`.
  func thread(linkedTo item: GitHubItem, in project: Project) -> ThreadInfo? {
    threads.filter { $0.projectID == project.id && !$0.archived && $0.linkedItem?.itemID == item.id }
    .max { $0.updated < $1.updated }
  }

  func assign(_ item: GitHubItem, in project: Project, agent: String? = nil) {
    if refusesRemote(project.isRemote) { return }
    githubAssign = GitHubAssignRequest(project: project, item: item, agent: agent)
  }
}

extension AppModel: SubagentHost {
  func threadInfo(for id: UUID) -> ThreadInfo? {
    self[thread: id]
  }

  func allThreads() -> [ThreadInfo] {
    threads
  }

  func projectPaths() -> [String] { projects.map(\.path) }

  func subagentProjects() -> [Project] { projects }
  func storeRemoteSubagent(_ thread: ThreadInfo) {
    threads.append(thread)
    persist()
  }

  func createSubagentThread(
    parent: ThreadInfo, agent: String, title: String, role: String?, cwd: String,
    branch: String?, isWorktree: Bool, worktreePath: String?, worktreeBaseSHA: String?,
    worktreeBaselineSHA: String?, model: String?, mode: String?,
    settings: [String: String]?
  ) -> ThreadInfo {
    var t = ThreadInfo(
      projectID: parent.projectID, agent: agent, title: title, cwd: cwd,
      branch: branch, isWorktree: isWorktree,
      worktreePath: worktreePath, worktreeBaseSHA: worktreeBaseSHA,
      worktreeBaselineSHA: worktreeBaselineSHA,
      parentThreadID: parent.id, subagentDepth: (parent.subagentDepth ?? 0) + 1,
      subagentRole: role)
    t.model = model
    t.mode = mode
    t.settings = settings
    threads.append(t)
    persist()
    return t
  }

  func sessionForSubagent(_ thread: ThreadInfo) -> ThreadSession {
    session(for: thread)
  }

  func syncSubagentBridge() {
    guard !Snapshots.isIsolatedRun, sessionHostError == nil else { return }
    if let sessionHost {
      // Queued rather than waited for: the host may be busy streaming.
      sessionHost.configureAsync(config, projects: projects) { [weak self, weak sessionHost] error in
        guard let self, let sessionHost, self.sessionHost === sessionHost else { return }
        if let error {
          subagentBridgeRunning = false
          postNotification(.error, "Could not configure sessions", error.localizedDescription)
        } else {
          subagentBridgeRunning = !sessionHost.bridgePath.isEmpty
        }
      }
      return
    }
    if config.bridgeEnabled {
      try? subagentCoordinator.bridge.start()
      subagentCoordinator.registerExistingThreads(threads)
    } else {
      subagentCoordinator.bridge.stop()
    }
    subagentBridgeRunning = subagentCoordinator.bridge.isRunning
  }

  /// Syncs the bridge, saves the config, and reconnects connected idle Chat sessions so their
  /// `mcpServers` refresh. `includeSubagents`: browser settings change subagents' tools too.
  @discardableResult
  func applySubagentConfigToSessions(includeSubagents: Bool = false) -> (reconnected: Int, deferred: Int) {
    saveConfig()
    syncSubagentBridge()
    var reconnected = 0
    var deferred = 0
    for s in sessions.values where !s.thread.isHidden {
      if s.thread.isSubagent {
        s.autoApprovePermissions = config.subagentAutoApprove && !s.hasRestrictiveMode
        if !includeSubagents { continue }
      }
      if s.handedOff {
        deferred += 1
        continue
      }
      guard s.isConnected else { continue }
      if s.hasWorkForUpdate {
        deferred += 1
      } else {
        s.shutdown()
        s.connect()
        reconnected += 1
      }
    }
    return (reconnected, deferred)
  }
}

struct GitHubAssignRequest: Identifiable {
  let id = UUID()
  let project: Project
  let item: GitHubItem
  var agent: String?
}
