import AppKit
import Foundation
import Observation
@preconcurrency import UserNotifications
import WalrusBrowser
import WalrusCore

/// Root app state. Owns persistence and the live ThreadSessions.
@MainActor
@Observable
final class AppModel {
  private nonisolated static let snapshotStoreDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("walrus-snapshot-state-\(UUID().uuidString)")

  /// A fresh index also prevents a previous snapshot's terminal layout from being restored.
  static let shared: AppModel = {
    guard Snapshots.isIsolatedRun else { return AppModel() }
    // An isolated run must never npm-install into the real adapters folder (it would race the
    // installed app's host): a missing adapter fails the run with this message instead.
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

  /// Where view state is kept. Nil in isolated runs, which neither read nor save the user's.
  static let viewDefaults: UserDefaults? = Snapshots.isIsolatedRun ? nil : .standard

  @ObservationIgnored private(set) var sessionHost: SessionHostClient?
  private(set) var sessionHostError: String?
  var sessionHostUpdatePending = false
  @ObservationIgnored private var nextHostUpdateCheck = Date.distantPast
  @ObservationIgnored private var didHandOff = false
  /// Threads deleted in this run. A host reply already on its way when a subagent was deleted
  /// (its connect, an action, a wake) would otherwise read as a new child and save it again.
  @ObservationIgnored private var deletedThreadIDs: Set<UUID> = []

  /// Agent display names by id. Rows read these (`agentName`) rather than `config`, so a
  /// Settings edit that renames nothing doesn't re-render every sidebar row and card.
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
      // A chat on a device finds it through its project: one linked again can connect at once,
      // and one unlinked stops.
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
      // Only a change to the set is published, so editing a project leaves chat rows alone.
      let unified = Set(projects.flatMap { $0.unifiedThreads ?? [] })
      if unified != unifiedThreadIDs { unifiedThreadIDs = unified }
    }
  }
  /// The app icon a unified chat shows (`AppIconMark`), apart from the rest of `config`.
  private(set) var chatIconLook = ChatIconLook(WalrusConfig())
  /// Every project's unified chats (`Project.unifiedThreads`), for per-row checks.
  private(set) var unifiedThreadIDs: Set<UUID> = []
  var threads: [ThreadInfo] = [] {
    didSet {
      let indexed = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      for id in threadsByID.keys where indexed[id] == nil {
        worktreeChanges.note(old: threadsByID[id], new: nil)
        withMutation(keyPath: \Self.[thread: id]) { threadsByID[id] = nil }
      }
      // The id map already holds the previous records, so finding what changed compares one
      // record per id instead of hashing every full ThreadInfo in a set on each mutation.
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
      // A different chat takes its checkout with it. A companion terminal or a
      // project switch leaves the project's pin alone.
      if oldValue.active == spaces.active, let last = oldValue.current.active, last != next,
        let next, threadInfo(for: next) != nil, markdownDock?.checkout != nil
      { markdownDock?.checkout = nil }
      if let next, recentPanes.first != next {
        recentPanes.removeAll { $0 == next }
        recentPanes.insert(next, at: 0)
        if recentPanes.count > 32 { recentPanes.removeLast() }
      }
      // Focus and divider moves change the layouts too; only stash changes matter here.
      let key = Self.stashKey(spaces)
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
  /// Panes the user was in, most recent first (any project), so opening a chat from a standalone
  /// terminal can replace the chat they were in rather than the terminal.
  @ObservationIgnored private var recentPanes: [UUID] = []
  /// Browser pages the user moved away from their chat (dragged beside another pane, or "Detach
  /// from Chat"). Hiding and re-showing one must not quietly make it the chat's companion again.
  @ObservationIgnored private var detachedBrowsers = Set<UUID>()
  /// Terminals whose close (`requestCloseScratch`) is waiting on tmux or its alert.
  @ObservationIgnored var pendingScratchCloses = Set<UUID>()
  /// Chats with terminals of their own waiting off screen (stashed with them), for the sidebar's
  /// hint. Recomputed when layouts change; each row observes only its own entry.
  @ObservationIgnored private var stashedTerminalOwners = Set<UUID>()

  /// `id` has a terminal of its own that isn't on screen (the sidebar row's terminal glyph).
  subscript(hasStashedTerminal id: UUID) -> Bool {
    access(keyPath: \Self.[hasStashedTerminal: id])
    return stashedTerminalOwners.contains(id)
  }

  /// What `refreshStashedTerminals` reads from the layouts: per project, the panes on screen
  /// and the stashed arrangements, which together decide which terminals any layout can reach
  /// and which owners are off screen. Cheap to build and compare (a walk over each layout's
  /// pane IDs, no scratch-store lookups), unlike the layouts themselves, which change on every
  /// focus change and divider drag. Kept from the last change (`lastStashKey`), so each change
  /// builds one key, not two.
  private struct StashKey: Equatable {
    struct Layout: Equatable {
      var shown: [UUID]
      var stash: [UUID: WorkspaceNode]
    }
    var layouts: [UUID: Layout]
  }
  @ObservationIgnored private var lastStashKey: StashKey?

  private static func stashKey(_ spaces: ProjectSpaces) -> StashKey {
    StashKey(layouts: spaces.layouts.mapValues { StashKey.Layout(shown: $0.threadIDs, stash: $0.stash) })
  }

  /// Rebuild `stashedTerminalOwners`, notifying only the rows whose answer changed.
  func refreshStashedTerminals() {
    var next = Set<UUID>()
    let store = ScratchStore.shared
    for layout in spaces.layouts.values {
      for owner in layout.stash.keys
      where layout.stash[owner]?.threadIDs.contains(where: { $0 != owner && store.entry($0)?.item.isTerminal == true }) == true
        && !layout.threadIDs.contains(owner) {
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
  /// Project lists and headers only need updates when navigation crosses a project boundary.
  private(set) var activeProjectID: UUID?
  var activeProject: Project? { project(activeProjectID) }
  /// The active pane's thread. Selecting a thread of another project switches to that
  /// project first, then opens the thread in its own workspace.
  var selection: UUID? {
    get { workspace.active }
    set {
      if let newValue { bringForward(newValue) } else { quietPane = nil }
    }
  }
  /// A chat about to be mounted that must not take the keyboard, as its composer otherwise
  /// does: the user sent it something from the code and is still there.
  @ObservationIgnored var quietPane: UUID?

  /// Open `id` where it belongs and bring it into view. `focus: false` leaves the keyboard where
  /// it is, and a board that was opened meanwhile up: an answer that was asked for from the code
  /// is read while the code is worked on.
  func bringForward(_ id: UUID, focus: Bool = true) {
    if focus {
      quietPane = nil
      TranscriptCommands.shared.userActed(goingTo: id)
      leaveBoards()  // Picking a session returns to the workspace.
    }
    guard let projectID = paneProject(id), projects.contains(where: { $0.id == projectID }) else { return }
    guard id != workspace.active || projectID != spaces.active else {
      // Already the one in front, but behind the editor: picking it means seeing it.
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

  /// The visible pane whose group a newly opened pane replaces in `project`: the active pane
  /// when it is a chat or a chat's companion, else (a standalone terminal, note or browser) the
  /// chat the user was most recently in, so a project terminal stays beside the chats it serves.
  private func navigationTarget(in project: UUID) -> UUID? {
    let layout = spaces.layout(for: project)
    let shown = layout.threadIDs
    guard let active = layout.active, shown.contains(active) else { return layout.active }
    if threadInfo(for: active) != nil || layout.owner(of: active) != nil { return active }
    return recentPanes.first { shown.contains($0) && threadInfo(for: $0) != nil } ?? active
  }

  /// Live running / needs-input / unread counts per project (refreshed with activity).
  var projectActivity: [UUID: ProjectActivity] = [:]
  /// Asks the composer of a pane to take keyboard focus (navigation, not pane clicks,
  /// so a click into a terminal keeps its focus).
  private(set) var composerFocus: ComposerFocusRequest?
  struct ComposerFocusRequest: Equatable {
    let thread: UUID
    let token = UUID()
  }
  func focusComposer(_ id: UUID) {
    guard !codeHidesPanes else { return }  // see `revealPanes`
    if quietPane == id { quietPane = nil }
    releaseMarkdownFocus()
    TranscriptCommands.shared.userActed(goingTo: id)
    // Still claimed: this is a message being opened, which leaves the keyboard to its find bar.
    guard !TranscriptCommands.shared.claimsKeyboard(id) else { return }
    composerFocus = ComposerFocusRequest(thread: id)
  }
  var lastAgent: String?
  /// Enabled agent IDs detected as genuinely installed on this Mac (populated off-main at launch).
  private(set) var readyAgentIDs: Set<String>? = nil
  @ObservationIgnored private var lastReadinessRefresh: Date?
  /// Every configured agent whose CLI is on this Mac (nil until the first probe).
  private(set) var installedAgentIDs: Set<String>? = nil
  @ObservationIgnored private var readinessTask: Task<Void, Never>?
  /// The single usage monitor (cheap to create; started at launch).
  @ObservationIgnored let usageMonitor: UsageMonitor
  /// Finds messages for the command palette (`AppModel+MessageSearch`).
  @ObservationIgnored let messageSearch: MessageSearchStore
  var savedTranscript: ThreadInfo?
  /// Tokens and API-price cost per agent, model and project (Settings > Usage).
  @ObservationIgnored let tokenUsage = TokenUsageStore(url: Snapshots.isIsolatedRun ? nil : TokenUsageStore.defaultURL)
  /// Banked usage resets per agent, read on demand by the expanded usage panel.
  /// Isolated runs get no providers so they never start a real agent.
  @ObservationIgnored let bankedResets = BankedResetStore(
    providers: Snapshots.isIsolatedRun ? [] : nil, hub: UsageHub.shared)
  let projectSkills: ProjectSkills
  let sharedMCP: MCPSettings
  /// Cross-agent subagent coordinator + local MCP Unix socket bridge.
  /// Isolated runs get an ephemeral bridge key, private socket path and temp staging dir:
  /// real `bridge.key`, socket and `bridge-sessions` must not be touched by snapshot or E2E runs.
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
  /// Agents' Walrus browsers (`browser_*` tools). The pages live here so panes can show them,
  /// whether the bridge runs in this process or in the session host.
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
  /// The Changes panel on the right in Agents is open.
  var showDiff = false
  /// Wide viewer mode: the inspector claims much more width (for reading rendered documents).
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
  /// Mirrors `subagentCoordinator.bridge.isRunning` so Settings / Setup views observe live status.
  private(set) var subagentBridgeRunning = false
  /// Non-nil → the detail area shows this project's GitHub issues & PRs instead of a thread.
  var githubProject: UUID?
  /// The sidebar lists every project's open threads, newest first (its Threads tab), rather
  /// than the open project's chats.
  var showsThreadList = AppModel.viewDefaults?.bool(forKey: "sidebarThreadList") ?? false {
    didSet { Self.viewDefaults?.set(showsThreadList, forKey: "sidebarThreadList") }
  }
  /// Send the file and lines open in the editor along with each message, from chats in that
  /// file's checkout (the switch above the message box, `EditorContextChip`).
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
  /// Projects the user turned it on for. Several servers run what a project's files tell them
  /// to (build scripts, plugins), so just opening a file never starts one.
  var intelligentProjects = Set(
    (AppModel.viewDefaults?.stringArray(forKey: "editorLanguageServerProjects") ?? []).compactMap(UUID.init(uuidString:)))
  {
    didSet {
      Self.viewDefaults?.set(intelligentProjects.map(\.uuidString).sorted(), forKey: "editorLanguageServerProjects")
    }
  }
  @ObservationIgnored private(set) lazy var languageServers = LanguageServers()
  /// Saved tabs of projects this launch couldn't read. Written back, not forgotten.
  @ObservationIgnored var unrestoredTabs: [UUID: EditorTabs] = [:]
  /// Places left by "Go to Definition", for Go Back (⌃-).
  @ObservationIgnored var editorTrail: [EditorPlace] = []
  /// Questions typed in "Ask Agent" and not sent, by file: closing or renaming a tab, or
  /// quitting, keeps them for the next time the file is opened.
  @ObservationIgnored var unsentAsks: [String: String] =
    AppModel.viewDefaults?.dictionary(forKey: "editorUnsentAsks") as? [String: String] ?? [:]
  {
    didSet { Self.viewDefaults?.set(unsentAsks, forKey: "editorUnsentAsks") }
  }
  /// Worktrees of deleted threads while they are being cleaned up. No thread points at them
  /// any more, and an editor tab must not write there (`writeBlocker`).
  @ObservationIgnored var checkoutsBeingDeleted: Set<String> = []
  /// Non-nil → the detail area shows this project's educational Git Branch Graph screen.
  var gitGraphProject: UUID?
  /// That screen shows the code map instead of the branches.
  var graphShowsCode = false
  /// The last code map, kept so coming back from the editor finds it as it was left.
  @ObservationIgnored var codeMap: CodeMapModel?
  /// Non-nil → the detail area shows a new unified chat's composer for this project. No thread
  /// exists until its first message is sent.
  var newChatProject: UUID?
  /// Projects whose unified new-chat first message is currently starting (probing files or
  /// cutting a worktree). Observed so the composer can show progress and block double sends.
  var newChatStarting: Set<UUID> = []
  /// The last failed new-chat send per project, shown in its composer until the next send.
  var newChatErrors: [UUID: String] = [:]
  /// What was typed in each project's new chat, kept while the user looks elsewhere.
  /// Memory only, and not observed: only the new-chat view reads it, on appear.
  @ObservationIgnored var newChatDrafts: [UUID: String] = [:]
  /// True while taking ownership of `newChatAttachments` (sending or synchronous quit cleanup)
  /// so `didSet` doesn't discard staged files being handed off or already cleaned up.
  @ObservationIgnored private var takingNewChatAttachments = false
  /// Files and images added to each project's new chat before it was sent. Memory only:
  /// staged copies are discarded when replaced, removed, or when the app quits.
  @ObservationIgnored var newChatAttachments: [UUID: [Attachment]] = [:] {
    didSet {
      guard !takingNewChatAttachments else { return }
      var seen = Set((Array(newChatAttachments.values) + draftAttachments.values).joined().map(\.path))
      let removed = oldValue.values.joined().filter { seen.insert($0.path).inserted }
      guard !removed.isEmpty else { return }
      Task.detached(priority: .utility) { for a in removed { AttachmentStaging.discard(a) } }
    }
  }

  /// Clear `projectID`'s new-chat attachments without discarding their staged files on disk,
  /// because the caller is taking ownership of them.
  func takeNewChatAttachments(for projectID: UUID) -> [Attachment] {
    takingNewChatAttachments = true
    defer { takingNewChatAttachments = false }
    return newChatAttachments.removeValue(forKey: projectID) ?? []
  }
  /// Working directory inspected by the open Git Branch Graph (defaults to the active thread's cwd or project path).
  var gitGraphCWD: String?
  /// Item id (`GitHubItem.id`) the GitHub view should select (switching to its tab) when it
  /// shows `githubProject`. GitHubView consumes it and sets it back to nil.
  var githubFocusItem: String?
  /// Non-nil → the assign-to-agent sheet is open.
  var githubAssign: GitHubAssignRequest?
  /// Non-nil → the issue editor sheet, for a new issue or an existing one.
  var githubIssueEditor: GitHubIssueRequest?
  /// Rambles (all projects), persisted in state.json.
  var rambles: [Ramble] = []
  /// Non-nil → the detail area shows this Ramble's board instead of the workspace.
  var openRambleID: UUID?
  /// Transient per-ramble notices (e.g. the planner replied without a plan).
  var rambleNotices: [UUID: String] = [:]
  /// Rambles whose new planner is still getting its project brief (counts as busy).
  var ramblePreparing: Set<UUID> = []
  /// Status runs in flight, by project id.
  var statusRuns: [UUID: StatusRun] = [:]
  /// Shows the Status popover.
  var showStatus = false
  /// Unchanged decode failures are retried on manual runs and after relaunch.
  @ObservationIgnored var statusCorruptCaches: [UUID: [UUID: StatusDigest.CacheVersion]] = [:]
  @ObservationIgnored var lastStatusTick = Date.distantPast
  @ObservationIgnored var statusSwept = false
  /// Projects whose transcript mtimes the scheduler is reading off the main thread.
  @ObservationIgnored var statusActivityChecks: Set<UUID> = []
  /// Where Status sessions run (Walrus's own folder; a private one in the E2E harness).
  @ObservationIgnored var statusWorkDir: URL
  /// Agents' advertised models/efforts for the Status pickers, fetched off the main actor
  /// (`refreshStatusOffers`) so a stalled session host can't freeze Settings.
  var statusOffers: [AgentOffer]?
  @ObservationIgnored var statusOffersGeneration = UUID()
  @ObservationIgnored var statusOffersTask: Task<Void, Never>?
  /// Agents being started to learn what they offer (`lookUpAgentOptions`).
  var agentOptionLookups: Set<String> = []
  /// Counts offer lists fetched after the agents were edited; an open new chat asks again.
  var agentOffersRevision = 0
  /// A relaunch in progress gives existing Status runs a short grace period and prevents new runs.
  @ObservationIgnored var statusUpdatePending = false
  var preparingThreadWorkspaces = 0

  var preparingSessions: Bool {
    switchingCheckout != nil || preparingThreadWorkspaces > 0 || !newChatStarting.isEmpty || !ramblePreparing.isEmpty || !statusRuns.isEmpty
      || rambles.contains { $0.tasks.contains { $0.status == .launching } }
  }

  // GitHub feed (per project id), refreshed by the poller.
  var githubFeeds: [UUID: GitHubFeed] = [:]
  var githubLoading: Set<UUID> = []
  /// Issues saved from here, by project. A fetch that began before a save would bring the old
  /// copy back (or drop a new issue), so its result gets these on top.
  @ObservationIgnored var githubWrites: [UUID: [(item: GitHubItem, at: Date)]] = [:]
  var handoffDraft: HandoffDraft?
  /// Threads whose branch is being fetched from their device, for the line that says so.
  var bringingBranch: Set<UUID> = []
  /// The confirmation sheet for switching a thread's agent mid-conversation.
  var agentSwitchRequest: AgentSwitchRequest?
  /// Non-nil → the New Thread sheet is open. When new sessions are unified chats by default
  /// (`config.unifiedByDefault`), assigning a project routes to `openNewChat(in:)` unless
  /// `newThreadSheetForced` is set (an agent session asked for by name), so every entry point
  /// works even when the main window is closed.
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
  /// The sheet was asked for by name (an agent session: ⇧⌘N, the new chat's Agent session…),
  /// so a unified default doesn't turn it into a new chat. Reset when `newThreadProject` is nil.
  var newThreadSheetForced = false
  var showAddRemoteProject = false
  /// Remove / rename prompts raised from the shared project context menu (`AppModel+Projects`).
  var projectPrompts = ProjectPrompts()
  var threadGroupEditor: ThreadGroupEditRequest?
  /// Project whose new-worktree setup sheet is open.
  /// Local project whose copies on devices are being managed.
  var copiesEditor: Project?
  var worktreeSetupEditor: Project? {
    didSet { if worktreeSetupEditor?.isRemote == true { worktreeSetupEditor = nil } }  // no worktrees there
  }
  var sidebarFilterRequested = false
  /// A thread the sidebar should start renaming, or confirm deleting: asked from the command
  /// palette, answered by the sidebar's own editor and confirmation dialog.
  var threadRenameRequest: UUID?
  var threadDeleteRequest: UUID?
  /// A thread whose "Remove Worktree…" the sidebar should confirm (asked from a menu elsewhere).
  var worktreeRemovalRequest: UUID?
  /// Threads whose worktree is not on disk: they show their transcript and offer to recreate
  /// it, and no agent starts (see `AppModel+Worktrees`).
  var missingWorktrees: Set<UUID> = []
  /// Threads whose worktree is being removed or recreated right now.
  var worktreeWork: Set<UUID> = []
  /// Archives still removing worktrees, by the archived thread: how much is left to do, and
  /// the subagent branches kept for their unmerged work, announced once at the end.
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
  /// The left column is open. Where the window has no room for it, it shows on request only.
  var sidebarVisible = AppModel.viewDefaults?.object(forKey: "sidebarVisible") as? Bool ?? true {
    didSet { Self.viewDefaults?.set(sidebarVisible, forKey: "sidebarVisible") }
  }
  /// The window's width and the column's own, kept by `RootView` (0 before the first layout).
  /// What fits follows from them (`columnFits`).
  var windowWidth: CGFloat = 0
  var columnWidth: CGFloat = Theme.sidebarDefaultWidth
  /// The same for Files, on the right in Code view.
  var filesWidth: CGFloat = Theme.sidebarDefaultWidth
  /// A side with no room beside the content, open over it until something is picked or it is
  /// dismissed. One at a time.
  enum Peek { case column, files }
  var peek: Peek?
  /// Files has one place in each view: in Agents a list of the left column, in place of the chats…
  var agentsShowFiles = AppModel.viewDefaults?.bool(forKey: "agentsShowFiles") ?? false {
    didSet { Self.viewDefaults?.set(agentsShowFiles, forKey: "agentsShowFiles") }
  }
  /// …and in Code a panel on the right, beside whatever the column lists.
  var codeShowsFiles = AppModel.viewDefaults?.object(forKey: "codeShowsFiles") as? Bool ?? true {
    didSet { Self.viewDefaults?.set(codeShowsFiles, forKey: "codeShowsFiles") }
  }
  /// Files being read in Agents, one per project (`FileReader`), and whether it is over the chats.
  var readers: [UUID: MarkdownDocument] = [:]
  var readerExpanded = false
  /// Only the mounted tree observes its checkout's searches and expanded folders.
  @ObservationIgnored var filePanelStates: [String: FilePanelState] = [:]
  /// Each checkout's changes (`changes(in:)`).
  @ObservationIgnored var changeModels: [String: DiffModel] = [:]
  /// Cached file list per working directory (for @file mentions, CommandPalette, FilesPanel).
  private(set) var fileIndex: [String: [String]] = [:]
  /// Why a checkout's file list is empty when `git ls-files` failed (nil entry: no failure).
  private(set) var fileIndexErrors: [String: String] = [:]
  /// When each checkout's listing last failed, so the palette and composer (which retry
  /// whenever the list is missing) don't re-run a slow failing `git ls-files` on every open.
  @ObservationIgnored private var fileIndexFailedAt: [String: Date] = [:]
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
    // In a pane other than the one in use, asking for the changes goes there: with little room
    // that pane isn't even on screen.
    if changesShown, !showingCode || markdownDock?.showsChanges == true {
      if showingCode { markdownDock?.showsChanges = false } else { showDiff = false }
    } else {
      openChanges()
    }
  }

  /// Show a file of the checkout at `cwd`: in the editor in Code, beside the chats in Agents.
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

  /// A file named in a chat, opened beside it, including artifacts outside the checkout.
  func openFile(_ path: String, in threadID: UUID) {
    guard let thread = threads.first(where: { $0.id == threadID }), !isRemote(thread),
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
    // A subagent's detail sheet uses the regular transcript. Its link has to reveal the
    // file in the workspace underneath.
    if !SubagentNavigator.shared.path.isEmpty { SubagentNavigator.shared.close() }
    if let here = markdownProjectID, markdownDock?.isShown != true {
      if projects.first(where: { $0.id == here })?.isRemote == true {
        openPanelDocument(path, project: here)  // it has neither: a file of this Mac opens outside it
      } else {
        openReader(path, line: line, from: thread)
      }
    } else {
      openPanelDocument(path, project: project, line: line, from: thread)
    }
  }

  func refreshFileIndex(for cwd: String) {
    Task { _ = await loadFileIndex(for: cwd) }
  }

  /// A palette, file picker and inspector in the same checkout share the disk scan.
  /// A failed listing leaves `fileIndex[cwd]` nil (so the next open retries) and records
  /// `fileIndexErrors[cwd]`; retries are spaced 10 s apart unless `force` (the Refresh button).
  func loadFileIndex(for cwd: String, force: Bool = false) async -> [String] {
    guard !RemoteAnchor.isAnchor(cwd) else { return [] }
    if !force, let failed = fileIndexFailedAt[cwd], Date().timeIntervalSince(failed) < 10 {
      return fileIndex[cwd] ?? []
    }
    if let pending = indexingDirectories[cwd] {
      let files = await pending.value
      guard force else { return files }
      if let newer = indexingDirectories[cwd] { return await newer.value }
    }
    let pending = Task {
      let listing = await Task.detached(priority: .utility) { FileIndex.listing(cwd: cwd) }.value
      let files = listing.files.sorted()
      if listing.error != nil {
        fileIndexFailedAt[cwd] = Date()
        if fileIndex[cwd] != nil { fileIndex[cwd] = nil }
      } else {
        fileIndexFailedAt[cwd] = nil
        if fileIndex[cwd] != files { fileIndex[cwd] = files }
      }
      if fileIndexErrors[cwd] != listing.error { fileIndexErrors[cwd] = listing.error }
      indexingDirectories[cwd] = nil
      return files
    }
    indexingDirectories[cwd] = pending
    return await pending.value
  }

  // Reactive activity summary (sessions aren't observable as a collection, so a light
  // timer refreshes these; views and the dock badge read them).
  var attention = 0
  /// In-app notification feed behind the bell.
  var notifications = NotificationFeed() {
    didSet { syncUnreadThreads() }
  }
  @ObservationIgnored private var unreadThreads: Set<UUID> = []

  /// Whether `id` has an unread notification. A sidebar row observes only its own marker,
  /// so one notification doesn't re-render every row.
  subscript(unread id: UUID) -> Bool {
    access(keyPath: \Self.[unread: id])
    return unreadThreads.contains(id)
  }

  private func syncUnreadThreads() {
    let next = notifications.unreadThreadIDs
    for id in next.symmetricDifference(unreadThreads) {
      withMutation(keyPath: \Self.[unread: id]) {
        if next.contains(id) { unreadThreads.insert(id) } else { unreadThreads.remove(id) }
      }
    }
  }

  /// Clear a thread's unread notifications. Only `threadBecameVisible` decides when a
  /// thread has been seen; nothing else should call this.
  func markThreadRead(_ id: UUID) {
    guard unreadThreads.contains(id) else { return }
    notifications.markRead(thread: id)
    persistNotifications()
  }
  /// Muted threads and usage alerts already raised (see `AppModel+Notifications.swift`).
  @ObservationIgnored private(set) lazy var notificationPrefs = NotificationPrefs(url: Self.notificationStateURL(store))
  var running = 0
  var activeThreadIDs: [UUID] = []
  var collapsedProjects: Set<UUID> = []
  /// Add text (an @file mention, a reused prompt, a block of output) to the end of a
  /// thread's draft and focus its composer. It goes into `drafts`, not a mounted view, so
  /// it also reaches a thread whose composer isn't on screen (Terminal UI mode, a closed
  /// pane) and two inserts in a row both land. `ComposerInsertion` picks the separator.
  /// `focus: false` leaves the keyboard where it is (a hand-off sent from the editor).
  func insertIntoComposer(_ text: String, thread: UUID, focus: Bool = true) {
    let draft = drafts[thread] ?? ""
    let merged = ComposerInsertion.merged(draft: draft, inserting: text)
    guard merged != draft else { return }
    existingSession(thread)?.cancelComposerFileCheck()
    drafts[thread] = merged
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

  /// Unsent composer drafts, keyed by thread. Every change is saved (debounced) so a
  /// draft survives a quit, a crash and the relaunch after an update.
  var drafts: [UUID: String] = [:] { didSet { draftStore.save(drafts) } }
  @ObservationIgnored let draftStore: DraftStore
  /// Prompts from threads without a live session, for the composer's history.
  @ObservationIgnored let promptRecall = PromptRecall()
  /// Files and images waiting in a thread's composer tray, sent with the next message.
  /// Saved with the drafts, so a tray (returned prompts' files included) survives a relaunch.
  var draftAttachments: [UUID: [Attachment]] = [:] { didSet { draftStore.saveAttachments(draftAttachments) } }
  /// Bumped when a draft is rewritten from outside its composer (see `restoreDraft`).
  var draftRestores: [UUID: Int] = [:]
  /// The composers mounted per thread, so one adopts another's edits (not observed).
  @ObservationIgnored let composerPeers = ComposerPeers()
  @ObservationIgnored var probeComposerFiles: @MainActor ([Attachment]) async -> [Bool]? = {
    await DraftStore.probeAvailable($0)
  }

  /// Add attachments to a thread's composer tray (paths already there are skipped).
  func attach(_ new: [Attachment], to thread: UUID) {
    guard !new.isEmpty else { return }
    let merged = AttachmentStaging.merge(draftAttachments[thread] ?? [], new)
    setComposerAttachments(merged, for: thread)
    focusComposer(thread)
  }

  /// Add what a paste or drop carried: files to the tray, folders to the text as paths. One
  /// that came to nothing (an image that can't be read, a file already gone) beeps, so it
  /// doesn't look like the drop missed. A chat on a device refuses a folder, like a file it
  /// can't be sent: the path is private and could name another folder there.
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
      insertIntoComposer(AttachmentStaging.folderMentions(dropped.folders, cwd: info.cwd), thread: thread)
    }
  }

  /// Take attachments back out of a thread's tray without sending them. Images that
  /// staging copied into the attachments folder are deleted; the user's own files aren't.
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
  /// Bumped by `MainThreadWatchdog` when the main thread has been pinned for a long stretch;
  /// transcripts key their lazy history on it, so a bump rebuilds it from scratch.
  var layoutRecoveries = 0
  @ObservationIgnored private var watchdog: MainThreadWatchdog?
  @ObservationIgnored private var reapTimer: Timer?
  @ObservationIgnored private var githubTimer: Timer?
  /// Per-session last observed (status, item count) and when it last changed.
  @ObservationIgnored private var activity: [UUID: (status: ThreadStatus, count: Int, at: Date)] = [:]
  /// Sessions idle longer than this (and not selected/busy) have their agent stopped.
  static let idleReapAfter: TimeInterval = 10 * 60

  @ObservationIgnored let store: Store
  /// Last successful GitHub poll per project, so the feed shows immediately after relaunch.
  @ObservationIgnored let githubCache: GitHubFeedCache
  /// Issue text that hasn't been sent to GitHub yet.
  @ObservationIgnored let githubIssueDrafts: GitHubIssueDraftStore
  /// Projects fetched live this session (cached feeds have `fetchedAt` but may be stale).
  @ObservationIgnored private var githubFetchedLive: Set<UUID> = []
  @ObservationIgnored private var sessions: [UUID: ThreadSession] = [:]
  private var sessionMembershipRevision = 0
  @ObservationIgnored private var activitySummaryDirty = true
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

  /// `savedTabs` stands in for the saved editor tabs, for checks of a relaunch.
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
    // An unreadable index loads empty and one with unreadable parts loads without them. Either
    // way the file is kept aside before anything saves over it.
    let loaded = store.loadReportingLoss()
    let state = loaded.state
    let readable = loaded.isComplete ? state : nil
    self.config = config
    agentNames = Self.agentNames(config)
    // Derived like `agentNames`: set here rather than relying on observers during init.
    chatIconLook = ChatIconLook(config)
    self.lastAgent = state.lastAgent
    // A build from before devices saves the index without where a remote project is.
    projects = state.projects.map(RemoteAnchor.recover)
    // The folder has to exist for whatever still opens it; one that can't be made only means
    // that thing fails.
    for p in projects where p.isRemote { try? RemoteAnchor.prepare(p) }
    allowDeviceErrands()
    unifiedThreadIDs = Set(state.projects.flatMap { $0.unifiedThreads ?? [] })
    threads = state.threads
    rambles = state.rambles ?? []
    // Prune only against an index that was read in full: an unreadable one lists no threads and
    // a lossy one lacks the dropped ones, and pruning against either would have the next
    // keystroke save a drafts file without drafts (maybe returned prompts) that belong to them.
    drafts = draftStore.load(keeping: readable.map { Set($0.threads.map(\.id)) })
    draftAttachments = draftStore.loadAttachments(keeping: readable.map { Set($0.threads.map(\.id)) })
    if !loaded.readable, FileManager.default.fileExists(atPath: store.stateURL.path) { draftStore.keepBadCopy() }
    let savedTabs = savedTabs ?? Self.loadEditorTabs()
    spaces = ProjectSpaces.restore(
      from: state, extra: ScratchStore.shared.dockedIDsByProject,
      leftEmpty: Set(savedTabs.filter { $0.value.visible && $0.value.closed != nil }.keys))
    if let ids = UserDefaults.standard.stringArray(forKey: "collapsedProjects") {
      collapsedProjects = Set(ids.compactMap(UUID.init(uuidString:)))
    }
    notifications = NotificationFeed.load(from: Self.notificationsURL(store))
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
        if self.sessionHostUpdatePending && Date() >= self.nextHostUpdateCheck { self.finishHostUpdate() }
      }
    }
    // Both run for the app's whole life, idle or not: a little slack lets macOS coalesce
    // their wakeups with others.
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

  func refreshActivity() {
    if !rambles.isEmpty && !Snapshots.isIsolatedRun {
      for ramble in rambles { reconcileRamble(ramble.id) }
    }
    if !Snapshots.isIsolatedRun && !DemoData.isEnabled { tickStatus() }
    if activitySummaryDirty {
      activitySummaryDirty = false
      // A quiet workspace can contain thousands of indexed threads. Revisit their
      // counts only when membership, status, or the notification feed changes.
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

  private func touch(_ id: UUID) {
    if let s = sessions[id] { activity[id] = (s.status, s.items.count, Date()) }
  }

  /// Stop agents for threads nobody is looking at: not selected, not busy, no pending
  /// permission, and idle for `idleReapAfter`. Viewing the thread again reconnects.
  func reapIdleSessions(now: Date = Date()) {
    trackActivity()
    // Only the active project's panes count as visible. Busy agents in background projects are
    // protected by the guard below; idle ones are stopped and reconnect when shown again.
    let visible = Set(workspace.threadIDs)
    for (id, s) in sessions where !visible.contains(id) {
      if let pid = s.thread.parentThreadID, sessions[pid]?.isBusy == true { continue }
      guard s.isConnected, !s.isBusy, s.permission == nil, !s.hasPendingPrompts, s.composerFileCheck == nil,
        let a = activity[id], now.timeIntervalSince(a.at) > Self.idleReapAfter
      else { continue }
      s.shutdown()
      activity[id] = (s.status, s.items.count, now)
    }
  }

  /// The SwiftUI `Window(id: "main")` window, if it currently exists.
  var mainWindow: NSWindow? {
    NSApp.windows.first { ($0.identifier?.rawValue ?? "").contains("main") && !($0 is NSPanel) }
  }

  /// Keyboard shortcuts that act on the workspace (⌘T beside a chat, ⌥⌘←/→) apply: the main
  /// window is the key window, or no window is (a menu used with the app in the background).
  var isMainWindowKey: Bool {
    guard let key = NSApp.keyWindow else { return true }
    return key === mainWindow
  }

  /// Main window is on screen (not closed, hidden or miniaturized).
  var isMainWindowVisible: Bool {
    guard let w = mainWindow else { return false }
    return w.isVisible && !w.isMiniaturized
  }

  /// Bring the main window forward, recreating it if it was closed.
  func showMainWindow() {
    // An isolated run (snapshots, soaks) has no main window and must never take the user's focus.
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
    // Asked for by name: seen now if the window already has the keyboard (otherwise when
    // it gets it), even when it was the thread in front all along.
    threadBecameVisible(force: true)
  }

  func isAvailable(_ id: UUID) -> Bool {
    threadInfo(for: id)?.archived == false || ScratchStore.shared.isDocked(id)
      || browsers.page(pane: id) != nil
  }

  /// The project whose workspace shows `id`: a thread's project, a terminal/note's, or the
  /// project of the thread whose browser it is.
  func paneProject(_ id: UUID) -> UUID? {
    threadInfo(for: id)?.projectID ?? ScratchStore.shared.dockedProject(id)
      ?? browsers.page(pane: id)?.thread.projectID
  }

  /// Take a non-thread pane (terminal, note) out of every workspace (see `workspaceEmptied`
  /// for when it was the last).
  func removeFromWorkspace(_ id: UUID) {
    let wasActive = workspace.active == id
    let shown = workspace.threadIDs.contains(id), place = workPlace?.cwd
    // Forget, not just remove: a companion may be stashed with an off-screen chat.
    spaces.forget(id)
    if shown { workspaceEmptied(closing: id, in: place) }
    if wasActive, let next = workspace.active { focusPaneContent(next) }  // any pane kind
    persist()
  }

  /// Closing `id` may have left nothing on screen. Beside the code that is what was asked for:
  /// the editor has the window, and goes on in the checkout the chat was in. The split has
  /// nothing else to show, so there the project's most recent thread opens.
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

  /// Split / swap within the active project. Threads of another project are refused.
  @discardableResult
  func placeThread(_ id: UUID, beside target: UUID, edge: PaneEdge?) -> Bool {
    let owner = spaces.owner(of: id)
    // A companion dropped beside a subagent of its own chat (a subagent's browser beside that
    // subagent, say) is still the chat's: only the app knows thread lineage.
    guard canPlace(id), let projectID = paneProject(id),
      spaces.place(id, of: projectID, beside: target, edge: edge, ownerRelated: { target, owner in
        threadInfo(for: target).flatMap(companionOwner(for:))?.id == owner
      })
    else { return false }
    if edge != nil { showSplit() }
    didPlace(id, previousOwner: owner)
    return true
  }

  /// Dock a thread (or terminal, note, browser) along a whole side of the active project's
  /// workspace: a full-height column or full-width row. Threads of another project are refused.
  @discardableResult
  func placeThread(_ id: UUID, atWorkspaceEdge edge: PaneEdge) -> Bool {
    let owner = spaces.owner(of: id)
    guard canPlace(id), let projectID = paneProject(id),
      spaces.placeAtEdge(id, of: projectID, edge: edge, ownerRelated: { pane, owner in
        threadInfo(for: pane).flatMap(companionOwner(for:))?.id == owner
      })
    else { return false }
    showSplit()
    didPlace(id, previousOwner: owner)
    return true
  }

  /// After a drop moved `id` into the workspace: moved away from its chat it's a project
  /// terminal now (listed in the sidebar again), or a browser that stays standalone.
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

  /// A thread can be dropped into the visible workspace: it exists, isn't archived and
  /// belongs to the active project.
  func canPlace(_ id: UUID) -> Bool {
    if let thread = threadInfo(for: id) { return !thread.archived && thread.projectID == spaces.active }
    return (ScratchStore.shared.isDocked(id) && ScratchStore.shared.dockedProject(id) == spaces.active)
      || browsers.page(pane: id)?.thread.projectID == spaces.active
  }

  // MARK: - Companion panes

  /// The chat a new "terminal beside this chat" (⌘T) belongs to: the selected thread, or the
  /// owner of the selected companion (a terminal or browser shown beside its chat). Hidden
  /// helpers and archived threads get none.
  /// A subagent's pane gives its top-level thread: a subagent pane comes and goes on its own,
  /// so a terminal owned by it would vanish with it and never come back beside the chat.
  var companionOwner: ThreadInfo? {
    // Not a remote chat: a shell beside it would be on this Mac, so ⌘T opens a project terminal.
    chromeThread.flatMap { isRemote($0) ? nil : companionOwner(for: $0) }
  }

  /// The chat a terminal opened beside `thread` belongs to (see `companionOwner`): its top-level
  /// thread, or nil for a hidden helper or archived chat. Every "terminal beside chat" entry
  /// point goes through this so none can attach a terminal to a subagent or helper.
  func companionOwner(for thread: ThreadInfo) -> ThreadInfo? {
    var thread: ThreadInfo? = threadInfo(for: thread.id) ?? thread
    var seen = Set<UUID>()
    while let t = thread, t.isSubagent, seen.insert(t.id).inserted {
      thread = t.parentThreadID.flatMap { threadInfo(for: $0) }
    }
    guard let thread, !thread.isSubagent, !thread.isHidden, !thread.archived else { return nil }
    return thread
  }

  /// `thread`'s terminal that is on screen but not the active pane (⌘T focuses it first).
  func unfocusedTerminal(of thread: ThreadInfo) -> UUID? {
    guard spaces.active == thread.projectID else { return nil }
    let terminals = visibleTerminals(of: thread)
    guard let active = workspace.active, !terminals.contains(active) else { return nil }
    return terminals.last
  }

  /// `thread` has a terminal of its own on screen beside it (the top bar's terminal button).
  func hasVisibleTerminal(_ thread: ThreadInfo) -> Bool { !visibleTerminals(of: thread).isEmpty }

  /// `thread`'s own terminals on screen in its project's layout, in screen order.
  func visibleTerminals(of thread: ThreadInfo) -> [UUID] {
    let layout = spaces.layout(for: thread.projectID)
    return layout.threadIDs.filter {
      layout.owner(of: $0) == thread.id && ScratchStore.shared.entry($0)?.item.isTerminal == true
    }
  }

  /// The boards that temporarily replace the workspace give way to it.
  func leaveBoards() {
    peek = nil  // it was open to find something, and this is it
    githubProject = nil
    openRambleID = nil
    newChatProject = nil
    closeGitGraph()
  }

  /// Show `pane` (a terminal just made for `owner`) beside that chat as its companion and give
  /// it focus. A chat that is off screen is opened first so the two appear together.
  func attachCompanion(_ pane: UUID, to owner: ThreadInfo) {
    releaseMarkdownFocus()  // the new pane takes the keys, so the panel's shortcuts let go
    revealPanes()
    leaveBoards()
    showMainWindow()
    if spaces.active != owner.projectID || !workspace.threadIDs.contains(owner.id) {
      spaces.open(owner.id, in: owner.projectID, replacing: navigationTarget(in: owner.projectID))
    }
    spaces.attach(pane, to: owner.id, in: owner.projectID, edge: .trailing, focus: true)
    persist()
  }

  /// Put a companion the layout lost track of (saved state from an older build, a hand-edited
  /// file, an archived chat's terminal) back with its chat. It is only queued with the chat,
  /// never docked on screen: a background repair mustn't rearrange the split the user is in,
  /// so it shows the next time the chat is opened. Not persisted here: the caller repairs a
  /// batch and saves once.
  @discardableResult
  func reattachCompanion(_ pane: UUID, to owner: ThreadInfo) -> Bool {
    spaces.stashCompanion(pane, for: owner.id, in: owner.projectID)
  }

  /// Terminal bar's "Detach from Chat": the terminal stays where it is as a project terminal.
  func detachCompanion(_ pane: UUID) {
    spaces.detach(pane)  // false when the layout already forgot the owner (an archived chat's)
    markDetached(pane)
    persist()
  }

  /// Record that `pane` no longer belongs to a chat: a terminal's entry forgets its owner, and a
  /// browser is remembered so showing it again doesn't re-attach it (`dockBrowser`).
  private func markDetached(_ pane: UUID) {
    if browsers.page(pane: pane) != nil { detachedBrowsers.insert(pane) }
    ScratchStore.shared.update(pane) { $0.ownerThread = nil }
  }

  /// Show a standalone pane (a project terminal) split beside the active one, rather than in its
  /// place, and give it focus.
  /// A removed project gets no layout (it would never be shown or cleaned up).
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

  /// A terminal still recording a chat (`ownerThread`) that the layouts don't (an archived
  /// chat's, after a relaunch) has just been put on screen standalone: it is a project terminal
  /// now, so it is listed in the sidebar again and `unarchiveThread` leaves it where it is. While
  /// it stays off screen the record is kept so restoring the chat brings it back.
  private func releaseStrandedCompanion(_ pane: UUID) {
    guard spaces.owner(of: pane) == nil, ScratchStore.shared.entry(pane)?.ownerThread != nil else { return }
    ScratchStore.shared.update(pane) { $0.ownerThread = nil }
    refreshStashedTerminals()
  }

  /// Bring a docked pane forward. A companion whose chat is off screen comes back together with
  /// that chat (and its other companions) instead of replacing it.
  /// A standalone terminal or note that isn't on screen splits beside the active pane rather
  /// than replacing the chat there.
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

  /// Where an agent's browser goes. `owner` is the top-level thread of its lineage, which the
  /// page belongs to (like a terminal's `companionOwner`): a subagent's pane comes and goes on
  /// its own, so a browser owned by it would vanish with it and never come back beside the chat.
  /// `anchor` is the nearest thread of the lineage on screen in its project (its own pane, or a
  /// subagent's parent), which the pane docks beside; nil when none is shown.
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

  /// Dock an agent's browser as a companion of the chat it belongs to, without taking focus or
  /// switching projects: beside the nearest thread of its lineage on screen, else stashed with
  /// its chat so it shows up when the user opens the chat. An agent opening a page on its own
  /// (`explicit` false) never splits a background project's layout behind the user's back; the
  /// globe there still shows the page.
  private func dockBrowser(_ page: BrowserPage, explicit: Bool = false) {
    let project = page.thread.projectID
    guard projects.contains(where: { $0.id == project }) else { return }
    let placement = browserPlacement(page)
    if placement.anchor != nil && !explicit && project != spaces.active { return }
    // One the user detached stays standalone: beside its chat if that's on screen, else the
    // active pane.
    let detached = detachedBrowsers.contains(page.id)
    spaces.dock(
      page.id, in: project, beside: placement.anchor ?? (detached ? nil : placement.owner.id), edge: .trailing,
      owner: detached ? nil : placement.owner.id)
    persist()
  }

  /// The pane's close button: the page goes away and the agent gets an error if it tries again.
  func closeBrowser(_ page: BrowserPage) {
    browsers.close(page)  // → onClose removes the pane
  }

  /// The host checked the caller when it admitted the call, but this window archives and
  /// deletes, so it has the last word before a pane appears. A subagent the session host just
  /// created may not have reached this window yet: give it a moment rather than guess.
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
    // Its chat first: opening an off-screen chat brings back a browser stashed with it.
    // A detached page isn't the chat's any more, so the chat isn't opened for it. When a thread
    // of its lineage is already in its project's layout (a subagent shown while the top-level
    // chat isn't), that one is selected: opening the top-level chat there would replace the
    // group the subagent is in, an unrelated pane as far as the user is concerned.
    let placement = browserPlacement(page)
    if !detachedBrowsers.contains(page.id), placement.anchor == nil || spaces.active != placement.owner.projectID {
      select(placement.anchor ?? placement.owner.id)
    }
    dockBrowser(page, explicit: true)
    select(page.id)  // also brings the main window forward from Settings
  }

  /// The thread whose browser the top bar's globe toggles: the selected thread, or the owner of
  /// the selected browser pane. Hidden helper threads (planners, Status) never get one, nor do
  /// remote threads, whose agents can't reach it.
  var browserThread: ThreadInfo? {
    if let thread = selectedThread { return thread.isHidden || isRemote(thread) ? nil : thread }
    guard let id = selection, let page = browsers.page(pane: id) else { return nil }
    return threadInfo(for: page.thread.id)
  }

  /// The browser pane for `thread` is in its project's workspace, and not behind the code.
  func isBrowserShown(for thread: ThreadInfo) -> Bool {
    guard let page = browsers.page(thread: thread.id) else { return false }
    if thread.projectID == spaces.active {
      if codeHidesPanes { return false }
      if let beside = codeViewPane, beside != page.id { return false }
    }
    return spaces.layout(for: thread.projectID).threadIDs.contains(page.id)
  }

  /// The pane whose address field should take focus when it appears: one the user just opened
  /// themselves, which has nothing to show until they type an address.
  var browserAddressFocus: UUID?

  /// The user's own way into a thread's browser (top bar, Thread menu). It is the same page the
  /// thread's agent drives, so either can open something for the other to look at. Opening
  /// makes the page if the agent hasn't; toggling again hides the pane and keeps the page.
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

  func resizeSplit(_ id: UUID, fraction: Double) { workspace.resize(id, fraction: fraction) }

  // MARK: - Project spaces

  /// Show `project`'s workspace. Sessions, terminals and TUIs of the previous project keep
  /// running; an empty workspace opens the project's most recent thread, unless its chats were
  /// closed to leave the code alone.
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

  /// Jump to a project from its switcher entry: switch, then focus a visible thread
  /// that's waiting on you there. Always closes an open new chat so clicking the active
  /// project in the switcher returns to its workspace.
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

  /// Agent preselected for a new thread in `project` (per-project default, last used when
  /// enabled, then the global default — falling back to an installed agent when known).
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

  /// Project New Thread (⌘N, +) and the other project commands target.
  var newThreadTarget: Project? {
    activeProject ?? projects.first
  }

  /// A click inside a visible pane makes it active without moving keyboard focus.
  func activatePane(_ id: UUID) {
    TranscriptCommands.shared.userActed(goingTo: id)
    guard workspace.active != id, workspace.threadIDs.contains(id) else { return }
    githubProject = nil
    newChatProject = nil
    closeGitGraph()
    workspace.focus(id)
    persist()
  }

  /// Fill the workspace with one pane, or restore the split layout.
  func toggleZoom(_ id: UUID) { workspace.toggleZoom(id) }

  /// Close a pane, keeping its thread. A chat leaves with its companion panes, terminals or a
  /// browser (they come back when it is reopened). Refused when that would leave nothing on
  /// screen (`canClose`), which in Code view it never does: the editor is there.
  func closePane(_ id: UUID) {
    guard workspace.threadIDs.contains(id), workspace.canClose(id) || showingCode else { return }
    let wasActive = workspace.active == id, place = workPlace?.cwd
    workspace.remove(id)
    workspaceEmptied(closing: id, in: place)
    if wasActive, let next = workspace.active { focusPaneContent(next) }  // any pane kind
    persist()
  }

  /// Make a visible pane active and give it the keyboard (`focusPaneContent`). A zoomed pane
  /// gives way.
  func focusPane(_ id: UUID) {
    guard workspace.threadIDs.contains(id) else { return }
    leaveBoards()
    workspace.open(id)
    revealPanes()
    focusPaneContent(id)
    persist()
  }

  /// Move the keyboard into pane `id`, whatever it shows: a chat's composer (or its agent's TUI
  /// in Terminal UI mode), a terminal's shell, a note's editor, a browser's page. Keyboard
  /// navigation and clicks on a pane's bar use it, so the highlighted pane and the one receiving
  /// keys never diverge.
  func focusPaneContent(_ id: UUID) {
    guard !codeHidesPanes else { return }  // see `revealPanes`
    // The keyboard leaves the markdown panel, so its ⌘S / ⇧⌘P / Esc must stop winning.
    releaseMarkdownFocus()
    TranscriptCommands.shared.userActed(goingTo: id)
    if let thread = threadInfo(for: id) {
      guard !TranscriptCommands.shared.claimsKeyboard(id) else { return }
      if let session = existingSession(id), OpenInTerminal.isTerminalUI(session) {
        TerminalCache.shared.states[OpenInTerminal.sessionName(thread)]?.requestFocus()
      } else {
        focusComposer(id)
      }
    } else if let entry = ScratchStore.shared.entry(id) {
      if entry.item.isTerminal {
        TerminalCache.shared.states[ScratchWindows.sessionName(id)]?.requestFocus()
      } else {
        ScratchTextView.focus(id, in: mainWindow)
      }
    } else if let page = browsers.page(pane: id), let window = mainWindow, page.webView.window === window {
      window.makeFirstResponder(page.webView)
    }
  }

  /// ⌥⌘→ / ⌥⌘←: the next or previous visible pane, in screen order, wrapping around.
  func cyclePane(by offset: Int) {
    guard isMainWindowKey else { return }
    stepPane(by: offset)
  }

  /// ⌥⌘→ has somewhere to go: another pane, or in Code view the chat that was put away.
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

  /// ⌘W (File › Close). In the main window with several panes on screen it works on panes, like
  /// VS Code, and never closes the window: with the focus in the terminal panel (or that over
  /// everything) it hides the panel (its shells keep running, as with ⌘J), otherwise it closes the active pane (a
  /// terminal through the same confirmation as its ✕, a browser is hidden, a chat closes with
  /// its companions, and a chat whose companions are all that's left beeps, as it has no ✕).
  /// In Code view it is the editor's (`closeInEditor`) unless the chat has the keyboard: then
  /// that chat closes, the only one included, and the window stays. In Agents a file being read closes first when it has the keyboard, is over the chats or is beside only one;
  /// then a single pane, or a board over the workspace, closes the window
  /// as usual; the palette just closes itself. A popped-out terminal asks before ending a running process, like its pane's
  /// ✕. A popover or other window without a close button (a settings popover's field has the
  /// keyboard) is left alone: `performClose` would only beep, and nothing behind it may close.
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
    if peek == nil, showTerminal, terminalFilled || TerminalPanelMarker.hasKeyboard {
      closeTerminalPanel()
      return
    }
    if closeInEditor() { return }
    // Being read, a file goes before the window does, and before the chats when it has the keyboard.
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

  /// Close a pane whatever it shows, as its own ✕ does: a terminal asks before ending a running
  /// process, a browser is hidden, a chat leaves with its companions.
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
    for member in subtree.reversed() {
      browsers.retire(thread: member.id)
      sessions[member.id]?.shutdown()
      // A checkout may still be preparing before its child session exists.
      if let sessionHost { sessionHost.cancelSubagentSpawns(member.id) }
      else { subagentCoordinator.noteSessionCancelled(member.id) }
    }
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

  /// Unarchive without opening it: a subagent is shown over its chat, not in a pane.
  func restoreThread(_ thread: ThreadInfo) {
    for member in ThreadInfo.subtree(rootedAt: thread.id, in: threads) { browsers.reinstate(thread: member.id) }
    if let s = sessions[thread.id] {
      s.updateThread { $0.archived = false }
    } else if let i = threads.firstIndex(where: { $0.id == thread.id }) {
      threads[i].archived = false
      threads[i].updated = Date()
      persist()
    }
    // Restored while its worktree is gone (or after the folder came back meanwhile): look at
    // the disk again, so the banner and the guards are right from the start.
    if !missingWorktrees.isEmpty || thread.isWorktree || thread.isSubagent { refreshMissingWorktrees() }
    // Its terminals were kept while it was archived, unless its worktree went with it (they
    // had no folder left). After a relaunch the layout no longer knows them: queue them with
    // it so they come back now.
    // One left on screen meanwhile is re-owned where it is (no focus change).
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

  /// The thread the window's chrome is about (title, status bar, activity rail, Changes / Files
  /// inspector): the selected thread, or the chat the selected terminal or browser belongs to.
  /// A chat's own terminal (⌘T) is part of that chat, so moving the keyboard into it must not
  /// take the chat's panels away: with only `selectedThread` the inspector and rail vanished on
  /// every click into the terminal and came back on every click out, and each time the split
  /// was laid out again and the shell reflowed to a new width (with the inspector open, the
  /// terminal was squeezed to its minimum and could end up scrolled out of view).
  /// A chat closed beside the code still says which checkout the editor is in (`closedChat`).
  var chromeThread: ThreadInfo? {
    selectedThread ?? selection.flatMap { workspace.owner(of: $0) }.flatMap { threadInfo(for: $0) } ?? closedChat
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

  /// Resolve sidebar edits against the latest project, including drops from a filtered list.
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

  /// The spec a thread's agent should run with. Missing/disabled agents get an inert
  /// placeholder (never another agent): the thread view says so and won't connect.
  func resolvedSpec(_ agentID: String, directStatus: Bool = false) -> AgentSpec {
    if directStatus || sessionHostError == nil, let a = config.agent(agentID), a.enabled { return a }
    return AgentSpec(id: agentID, name: agentName(agentID), command: [], enabled: false)
  }

  /// Non-nil when the thread's agent can't be started.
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

  /// Push edited agent specs (Settings) to live sessions; they apply on next connect.
  private func agentsChanged(from old: [AgentSpec]) {
    // A different command/package may advertise different models and efforts.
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
  /// The agent list before the current burst of edits, so prewarming compares the settled
  /// spec with where the burst started rather than with the previous keystroke.
  @ObservationIgnored private var agentEditBaseline: [AgentSpec]?

  /// Settings edits an agent spec per keystroke, and every edit would otherwise spawn
  /// readiness probes, start adapter installs for half-typed packages, and send the host a
  /// config. Run those once typing pauses; they read `config` then, so the latest edit wins.
  /// Persistence is unaffected: Settings saves the config on every change.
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

  /// Agents to offer for new work: on in Settings and installed on this Mac. Until the
  /// first probe finishes, every enabled agent counts so pickers never start empty.
  var availableAgents: [AgentSpec] {
    config.availableAgents { installedAgentIDs?.contains($0.id) ?? true }
  }

  func previewFiles(_ files: [String], in cwd: String) {
    guard Snapshots.isIsolatedRun else { return }
    fileIndex[cwd] = files
  }

  /// Snapshot-only: pretend these agents are installed.
  func previewInstalledAgents(_ ids: Set<String>?) { installedAgentIDs = ids }

  /// Picker rows: the available agents, plus `selected` when it's no longer one of them
  /// so a saved choice never renders as a blank picker.
  func agentChoices(in project: Project? = nil, keeping selected: String?) -> [AgentSpec] {
    var out = availableAgents(in: project)
    if let selected, !out.contains(where: { $0.id == selected }), let spec = config.agent(selected) {
      out.append(spec)
    }
    return out
  }

  /// Probe which agents are installed off-main so new threads default to a working agent
  /// and built-ins the user doesn't have stay out of the pickers. Also run when the app
  /// becomes active, so a CLI installed meanwhile shows up without a relaunch.
  func refreshReadyAgents(throttled: Bool = false) {
    guard !Snapshots.isIsolatedRun, !DemoData.isEnabled else { return }
    // Activation can fire on every window switch; the Node check spawns a process.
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

  /// Usage follows the agent list: switched-off or missing agents aren't probed or shown.
  func syncUsageAgents() {
    let shown = Set(availableAgents.map(\.id))
    if usageMonitor.shownAgents != shown { usageMonitor.shownAgents = shown }
  }

  /// Open the cache before publishing the session so a prompt or replay cannot
  /// overwrite saved history while it is still loading. Concurrent callers share
  /// the same in-flight disk read.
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

  /// Hovering can warm one disk read without constructing live sessions and observable
  /// rows for every thread the pointer passes. A click can take over the pending read.
  func preloadSession(for thread: ThreadInfo) {
    let id = thread.id
    guard !Snapshots.isIsolatedRun, preloadID != id else { return }
    if let preloadID { cancelSessionPreload(for: preloadID) }
    guard selection != id else { return }
    preloadID = id
    preloadTask = Task { [weak self, store] in
      do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
      // A decode already inside JSONDecoder can't be interrupted. Keep speculative
      // reads and markdown parsing serial even when the pointer crosses large histories.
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

  /// Synchronous variant (reads the cached transcript on the calling thread).
  /// For snapshots / tests; UI paths use `loadSession(for:)`.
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
      if info.isHidden, let s = self?.existingSession(info.id) {
        s.answerPlannerPermission()
      }
      if !info.isHidden { self?.notifyNeedsInput(info) }
      if info.isSubagent && !info.isHidden { self?.island?.refresh() }
      self?.subagentCoordinator.noteNeedsInput(info.id)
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
    s.onPromptsReturned = { [weak self] info, prompts in self?.restoreDraft(info.id, prompts) }
    s.onSubmissionAccepted = { [weak self] _, id in self?.draftStore.confirmSubmissions([id]) }
    self[session: thread.id] = s
    activity[thread.id] = (s.status, s.items.count, Date())
    return s
  }

  func existingSession(_ id: UUID) -> ThreadSession? { self[session: id] }

  func status(of thread: ThreadInfo) -> ThreadStatus { self[session: thread.id]?.status ?? .idle }

  var attentionCount: Int { sessions.values.filter { !$0.thread.isHidden && $0.status == .needsInput }.count }

  var runningCount: Int { sessions.values.filter { !$0.thread.isHidden && $0.isBusy }.count }

  /// Quit also stops Ramble planners and queued turns. Only Walrus's own Status runs are disposable.
  var quitBusyCount: Int {
    let shared = StatusHelperCleanup(threads).sharedIDs
    return sessions.values.filter {
      ($0.isBusy || $0.hasPendingPrompts) && !outlivesQuit($0)
        && (shared.contains($0.thread.id)
          || !$0.thread.isStatusHelper(in: statusWorkDir, trackedID: statusRuns[$0.thread.projectID]?.threadID))
    }.count
  }

  /// Agents working on devices, which quitting only disconnects from. One with follow-ups
  /// queued here isn't counted: those wait in this Mac's queue.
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
    // Let the user finish saving documents first. Keep the dock, chats and
    // project intact if we can't remove its private settings.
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
    // A remote project has one place to work, its folder on the device: a local folder would
    // run the agent here.
    let remote = project.isRemote || placement != nil
    let isWorktree = isWorktree && !remote, terminalUI = terminalUI && !remote
    var t = ThreadInfo(
      projectID: project.id, agent: agent, title: title ?? "New thread",
      cwd: remote ? project.path : cwd ?? project.path, branch: remote ? nil : branch, isWorktree: isWorktree,
      worktreePath: remote ? nil : worktreePath)
    // Where the branch review starts: given for a worktree cut just now, else whatever a
    // thread already in this checkout recorded.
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
    // "New Thread in Same Folder" or a handoff into a checkout that was removed.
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

  /// Delete All Archived: one batch, so a worktree two of the threads share is cleaned up once.
  func deleteArchivedThreads(_ listed: [UUID]) {
    // Read again: a thread restored while the confirmation was open is no longer archived.
    let ids = ArchivedThreads.stillDeletable(listed, in: threads).map(\.id)
    let deletion = ThreadDeletion(deletingThreads: ids, from: threads, projects: projects)
    guard worktreeIdle(for: deletion.threads) else { return }
    deleteThreads(deletion)
    persist()
    refreshMessageIndex()
  }

  /// The index, sessions and transcript files share an ID namespace. A damaged index gives
  /// Status ownership of only its validated record, even when another record shares its ID.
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
      // A quit or update can follow even a normal completion immediately. Reap the helper
      // before releasing it, while the GUI can still deliver SIGKILL if it ignores EOF.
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
    // Threads whose worktree is not theirs to clean up. Nothing of a remote project is a
    // checkout here, whatever its record says.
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
    // One locked read-modify-write of notification-state.json for the whole batch, not one
    // per thread (Delete All Archived can remove hundreds).
    let unmuted = Set(exclusive.map(\.id))
    if !unmuted.isEmpty {
      notificationPrefs.update { state in
        unmuted.reduce(false) { changed, id in state.setMuted(false, thread: id) || changed }
      }
    }
    for thread in exclusive.reversed() {
      loadingSessions.removeValue(forKey: thread.id)?.cancel()
      deletedThreadIDs.insert(thread.id)
      if let sessionHost { agentsStopped.append(sessionHost.forget(thread.id)) }
      else { sessions[thread.id]?.shutdown() }
      self[session: thread.id] = nil
      activity[thread.id] = nil
      // Every write to `drafts` invalidates each composer and queues a save, even a no-op
      // removal of a thread that had no draft.
      if drafts[thread.id] != nil { drafts[thread.id] = nil }
      removeAttachments(draftAttachments[thread.id] ?? [], from: thread.id)
      subagentCoordinator.noteThreadDeleted(thread.id)
      if sessionHost == nil { store.deleteTranscript(thread.id) }
      browsers.retire(thread: thread.id)
      guard !thread.isHidden else { continue }
      let tabs = TerminalTabStore.shared.removeAll(for: .thread(thread.id))
      guard !Snapshots.isIsolatedRun else { continue }
      let base = terminalSessionName(thread)
      let names = [base, OpenInTerminal.sessionName(thread)] + tabs
      for name in names { TerminalCache.shared.remove(name) }
      terminalNames.formUnion(names)
      tabPrefixes.append(base + "-")
    }
    removeDeviceWorktrees(onDevices, of: deletion.threads.map(\.id), after: agentsStopped)
    let deleted = Set(exclusive.map(\.id))
    let sharedRecords = Set(ordinary.filter { cleanup.sharedIDs.contains($0.id) })
    threads.removeAll { deleted.contains($0.id) || sharedRecords.contains($0) }
    for id in Set(exclusive.map(\.projectID)) {
      if let index = projects.firstIndex(where: { $0.id == id }) {
        projects[index].removeFromThreadGroups(deleted)
        projects[index].unpin(deleted)
        projects[index].forgetUnified(deleted)
      }
    }
    for thread in exclusive { forgetThread(thread) }
    // Terminals opened beside a deleted chat go with it, whether shown or stashed with it.
    // (Archiving keeps them stashed so restoring the chat brings them back.)
    for thread in exclusive { spaces.forget(thread.id) }
    forgetCheckouts()
    for entry in ScratchStore.shared.entries where entry.ownerThread.map(deleted.contains) == true {
      // Stopped with the chat's other terminals below, before its worktree is removed: a shell
      // still sitting in the checkout would keep files open there.
      if entry.item.isTerminal, !Snapshots.isIsolatedRun { terminalNames.insert(ScratchWindows.sessionName(entry.id)) }
      discardScratch(entry)
    }

    // A worktree removed earlier while the thread stayed: nothing will ask for it back now, so
    // drop its `refs/walrus/removed` notes (the recovery branch stays). Wait for any in-flight
    // `finish_agent_worktree remove` (in the host via `agentsStopped`, or in-process) first so
    // we don't drop notes before that removal writes them.
    let removedEarlier = deletion.worktrees(protecting: workingDirectories)
      .filter { !keepsWorktree.contains($0.id) }
      .compactMap { t in projects.first { $0.id == t.projectID }.map { (repo: $0.path, path: t.effectiveWorktreePath) } }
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
    let leaving = Set(deletion.worktrees(protecting: workingDirectories)
      .filter { !$0.isHidden && !keepsWorktree.contains($0.id) }.map(\.effectiveWorktreePath))
    checkoutsBeingDeleted.formUnion(leaving)
    for root in leaving {
      languageServers.stop(in: root)
      TerminalTabStore.shared.forgetFolders(in: root)
      // Picked, it would keep the files and the terminal panel on a folder that is going.
      for dock in markdownDocks.values where dock.checkout.map({ Git.path($0, isInside: root) }) == true { dock.checkout = nil }
    }
    Task.detached { [weak self, terminalNames, tabPrefixes, projects, agentsStopped] in
      defer {
        // Read off disk, however each one went: a removal can fail or be refused, and an
        // unfinished one can still be put back.
        let gone = leaving.filter { !FileManager.default.fileExists(atPath: $0) && !Git.removalPending($0) }
        Task { @MainActor [weak self] in
          self?.checkoutsBeingDeleted.subtract(leaving)
          // Only now: a file being read stays open when its worktree does, and one opened
          // during the cleanup goes too.
          self?.forgetReaders { _, path in gone.contains { Git.path(path, isInside: $0) } }
          if !leaving.isEmpty {
            self?.worktreeEpoch += 1
            self?.retryWorktreeRecovery()
            for id in Set(deletion.threads.map(\.projectID)) { self?.worktreeChanges.refresh(id) }
            self?.projectSkills.refresh()
          }
        }
      }
      // A new worktree's setup still running would start a terminal after this sweep.
      await WorktreeSetupRuns.cancelAndWait(deleted)
      var names = terminalNames
      for name in Tmux.sessions() where tabPrefixes.contains(where: name.hasPrefix) { names.insert(name) }
      for root in leaving { names.formUnion(Tmux.folderSessions(in: root)) }
      for name in names { Tmux.kill(name) }
      // Inherited terminals can share an owner's worktree. Stop the whole batch before touching Git.
      for stopped in agentsStopped { await stopped.value }
      for root in leaving { await self?.waitForLanguageServers(in: root) }
      if !hasHost { await self?.subagentCoordinator.waitForWorktreeRemovals(for: deleted) }
      let directories = await self?.workingDirectories ?? []
      var keptBranches: [String] = []
      // Children before parents: a branch a subagent's own subagent merged into still stands
      // when the child's is checked.
      for thread in deletion.worktrees(protecting: directories).reversed()
      where !thread.isHidden && !keepsWorktree.contains(thread.id) {
        // The checkout root: a subagent can start in a subdirectory of its worktree.
        let path = thread.effectiveWorktreePath
        let exists = FileManager.default.fileExists(atPath: path)
        let unsaved = await self?.unsavedWorktreeMessage(path)
        if Git.removalPending(path) || unsaved != nil {
          await self?.postNotification(AppNotification(
            kind: .error, title: "Worktree cleanup needs attention for “\(thread.title)”",
            body: unsaved ?? "Worktree removal is unfinished at \(path). Check Worktrees for recovery options.",
            agent: thread.agent))
          continue
        }
        if thread.isSubagent {
          let repo = projects.first { $0.id == thread.projectID }?.path ?? Git.mainWorktreePath(path) ?? path
          if exists {
            // Whatever it holds is saved, never a reason to leave a checkout no thread points
            // at. But a worktree that took its place isn't this thread's to remove, and a
            // process still writing there would lose what it writes after the save.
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
            await self?.noteWorktreeDeleted(thread, result, failed: "Worktree cleanup needs attention")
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
        await self?.noteWorktreeDeleted(thread, result, failed: "Worktree cleanup needs attention")
      }
      // One notice for the lot: nothing in Walrus names these branches any more.
      if !keptBranches.isEmpty {
        await self?.postNotification(
          AppNotification(
            kind: .finished, title: "Kept \(keptBranches.count == 1 ? "a subagent branch" : "\(keptBranches.count) subagent branches") with unmerged work",
            body: UnmergedSubagentWork.branchList(keptBranches)))
      }
    }
  }

  /// What became of a deleted thread's checkout: silent unless work was saved or it is still there.
  private func noteWorktreeDeleted(_ thread: ThreadInfo, _ result: Result<String?, GitError>, failed: String) {
    switch result {
    case .success(nil): break
    case .success(let saved?):
      postNotification(AppNotification(
        kind: .finished, title: "Saved work from “\(thread.title)”",
        body: "Recovery branch \(saved) contains the worktree’s last saved state.", agent: thread.agent))
    case .failure(let error):
      postNotification(AppNotification(
        kind: .error, title: "\(failed) for “\(thread.title)”",
        body: "\(thread.effectiveWorktreePath)\n\(error.message)", agent: thread.agent))
    }
  }

  /// Edit a thread through its session, whose copy (here or in the session host) is the one that
  /// lasts, or in the index when it has none. A caller that persists anyway passes `save: false`.
  func updateThread(_ id: UUID, save: Bool = true, _ change: (inout ThreadInfo) -> Void) {
    if let s = sessions[id] {
      s.updateThread(change)
    } else if let i = threads.firstIndex(where: { $0.id == id }) {
      change(&threads[i])
      if save { persist() }
    }
  }

  private func threadChanged(_ info: ThreadInfo) {
    if info.archived || info.terminalHandoff == true { sessions[info.id]?.cancelComposerFileCheck() }
    // Skip echoes: a `threads` write re-sorts the sidebar, re-indexes the session host and
    // invalidates every view that reads the list.
    guard let i = threads.firstIndex(where: { $0.id == info.id }), threads[i] != info else { return }
    threads[i] = info
    // An agent switch (made here or in the session host) changes which spec the session runs.
    if let s = sessions[info.id], s.spec.id != info.agent {
      s.updateSpec(resolvedSpec(info.agent, directStatus: info.isStatusAgent == true))
    }
    persist()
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

  /// Isolated runs (snapshots, Status E2E) read the user's config but never write it back:
  /// their seeds change `config` in memory only.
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
    guard threadInfo(for: info.id) != nil else { return }
    if !info.isHidden, !info.archived {
      island?.turnEnded(info.id, reason: reason)
    }
    if info.rambleID != nil { rambleTurnEnded(info, stopReason: reason, reply: reply) }
    if !info.isSubagent && !info.isHidden && reason != "cancelled" {
      notifyFinished(info)
    }
  }

  var hostUpdateBusyCount: Int { sessions.values.filter(\.hasWorkForUpdate).count }

  func finishHostUpdate(force: Bool = false) {
    guard sessionHostUpdatePending, !didHandOff, let host = sessionHost else { return }
    nextHostUpdateCheck = Date().addingTimeInterval(10)
    do {
      if !host.closed {
        if force { try host.quit() }
        else if try !host.retireIfIdle(mirrorsIdle: hostUpdateBusyCount == 0) { return }
      }
      // Quit can deliver final ACP session IDs. Boot the replacement from that index.
      persist()
      store.flush()
      startSessionHost()
    } catch {
      nextHostUpdateCheck = Date().addingTimeInterval(60)
      if force {
        postNotification(AppNotification(kind: .error, title: "Could not restart the session host", body: error.localizedDescription))
      } else {
        NSLog("Walrus could not retire the session host: %@", error.localizedDescription)
      }
    }
  }

  private func startSessionHost(fresh: Bool = false) {
    // SwiftPM development and snapshot runs have no updater. Keep their existing direct sessions.
    guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil,
      let executable = Bundle.main.executableURL else { return }
    let previous = sessionHost
    do {
      let helper = executable.deletingLastPathComponent().appendingPathComponent("walrus-mcp")
      let host = try SessionHostClient(helper: helper, store: store,
        handoffs: store.stateURL.deletingLastPathComponent().appendingPathComponent("session-updates"),
        guiBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
        recoverHandoff: previous == nil && !fresh)
      sessionHost = host
      host.browser = browsers
      host.sessionForDelivery = { [weak self] info in
        // Late deliveries and notices for a deleted thread go nowhere.
        guard let self, !deletedThreadIDs.contains(info.id) else { return nil }
        if let s = sessions[info.id] { return s }
        if threadInfo(for: info.id) == nil {
          guard info.isSubagent, projects.contains(where: { $0.id == info.projectID }) else { return nil }
          threads.append(info)
          if info.isWorktree { projectSkills.refresh() }
          persist()
        }
        // The host supplies every row on a first delivery.
        return session(for: threadInfo(for: info.id) ?? info, cachedItems: [])
      }
      host.onInstallRequested = {
        DispatchQueue.main.async { AppUpdater.shared.installFromCommandLine() }
      }
      host.onTurnEnd = { [weak self] in self?.turnEnded($0, reason: $1, reply: $2) }
      host.onWorktreeSetupNotice = { [weak self] in self?.reportWorktreeSetup($0) }
      host.onWorktreeRemovedNotice = { [weak self] in self?.noteWorktreeRemoved($0) }
      host.onFailure = { [weak self] message in
        guard let self else { return }
        sessionHostError = message
        retryWorktreeRecovery()
        postNotification(AppNotification(kind: .error, title: "Session host disconnected", body: message))
        for s in sessions.values where s.thread.isStatusAgent != true && (s.isBusy || s.isConnected) {
          s.status = .error
          s.lastError = message
        }
      }
      try host.start()
      if previous != nil {
        do { try host.configure(config, projects: projects) }
        catch { try? host.quit(); throw error }
        subagentBridgeRunning = !host.bridgePath.isEmpty
        sessionHostError = nil
        for s in sessions.values { s.updateSpec(resolvedSpec(s.thread.agent)) }
        host.reconnect(Array(sessions.values))
        retryWorktreeRecovery()
      }
      sessionHostUpdatePending = host.isStale
    } catch {
      sessionHost = previous
      // The recorded host can refuse us: another copy of Walrus owns it, or it stopped right
      // after the launch check. Start a host of our own rather than running without one.
      if previous == nil, !fresh {
        NSLog("walrus: could not reattach to the running session host (%@); starting a new one", error.localizedDescription)
        startSessionHost(fresh: true)
        return
      }
      subagentBridgeRunning = false
      let message = "The session host could not connect. " + error.localizedDescription
      if sessionHostError != message {
        postNotification(AppNotification(kind: .error, title: "Update continuity unavailable", body: error.localizedDescription))
      }
      sessionHostError = message
    }
  }

  func prepareForUpdate() throws {
    guard !didHandOff else { return }
    if let sessionHost {
      if !sessionHost.closed { try sessionHost.handOff() }
      for session in sessions.values { session.cancelComposerFileCheck() }
      didHandOff = true
    } else if quitBusyCount > 0 {
      throw NSError(domain: "Walrus", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "The session host is unavailable. Let active Chat turns finish before updating."])
    }
  }

  /// Set by Quit's "Stop Agents and Quit": stop every agent instead of leaving busy ones
  /// running for the host's grace period.
  @ObservationIgnored var stopAgentsOnQuit = false

  /// Whether quitting can leave busy agents running for `SessionHostClient.agentGrace`: only a
  /// connected host from this build. One from any other build is stopped (it is retired at
  /// the next launch anyway, and builds before this feature have no time limit).
  var canKeepAgentsAfterQuit: Bool {
    guard let sessionHost else { return false }
    return !sessionHost.closed && !sessionHost.isStale
  }

  private func quitSessionHost(_ host: SessionHostClient) {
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
    // Memory-only new-chat attachments aren't persisted across launches: clean up their
    // staged copies synchronously before the process exits.
    let savedTrayPaths = Set(draftAttachments.values.flatMap { $0.map(\.path) })
    let unsentNewChat = newChatAttachments.keys.flatMap { takeNewChatAttachments(for: $0) }
    for a in unsentNewChat where !savedTrayPaths.contains(a.path) { AttachmentStaging.discard(a) }
    // Pages are ephemeral: don't save their panes into the layouts.
    browsers.closeAll()
    let tracked = statusRuns.compactMapValues(\.threadID)
    for run in statusRuns.values { run.digestTask?.cancel() }
    statusRuns.removeAll()
    let cleanup = StatusHelperCleanup(threads)
    for thread in threads {
      removeStatusThread(thread, trackedID: tracked[thread.projectID], cleanup: cleanup)
    }
    if let sessionHost {
      if !didHandOff { quitSessionHost(sessionHost) }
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

  // MARK: - Terminals

  func terminalSessionName(_ thread: ThreadInfo) -> String {
    Tmux.threadSessionName(thread.id)
  }

  // MARK: In-app notification feed

  /// Record an event in the bell's feed (persisted, capped).
  func postNotification(_ n: AppNotification) {
    notifications.add(n)
    persistNotifications()
  }

  func markNotificationRead(_ id: UUID) {
    notifications.markRead(id)
    persistNotifications()
  }

  func markAllNotificationsRead() {
    notifications.markAllRead()
    persistNotifications()
  }

  func clearNotifications() {
    notifications.clear()
    persistNotifications()
  }

  /// Jump to a notification's thread (or GitHub link) and mark it read.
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
    store.saveNotifications(notifications, to: Self.notificationsURL(store))
  }

  static func notificationsURL(_ store: Store) -> URL {
    store.stateURL.deletingLastPathComponent().appendingPathComponent("notifications.json")
  }

  /// Create a thread and immediately send a first message.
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
      session(for: t, cachedItems: []).send(text)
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

  /// (Re)arm the poller from config: refresh every project now and every `githubPollInterval`.
  func startGitHubPolling() {
    githubTimer?.invalidate()
    githubTimer = nil
    guard githubPollingEnabled else { return }
    let interval = max(config.githubPollInterval, 30)
    githubTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
      // In the background nobody sees the feed, and every poll churns `githubLoading`;
      // `resumeGitHubPolling` catches up when the app comes back.
      MainActor.assumeIsolated { if AppActivity.shared.isForeground { self?.refreshAllGitHub() } }
    }
    githubTimer?.tolerance = interval / 10
    refreshAllGitHub()
  }

  /// On return to the foreground, refresh the projects whose feed is older than one interval.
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

  /// Fetch one project's issues + PRs off the main thread. No-op while a fetch is in flight.
  /// On failure the previous items are kept and `error` is set.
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

  /// Show a project's issues & PRs in the detail area, optionally focusing `item`.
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

  /// Show a project's educational Git Branch Graph in the detail area.
  func openGitGraph(_ project: Project, cwd: String? = nil) {
    if refusesRemote(project.isRemote) { return }
    // From one of its two views to the other: the same checkout.
    let open = gitGraphProject == project.id ? gitGraphCWD : nil
    leaveBoards()
    if project.id != spaces.active { switchProject(project.id) }
    // The checkout being worked in, picked in Code or the chat's, as Files and Changes show it.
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

  /// Project whose Git Branch Graph should open: the open graph's, the active one, or the first.
  /// Nil when that one is on another device.
  var gitGraphTargetProject: Project? { boardTarget(gitGraphProject) }

  /// Project whose GitHub view ⇧⌘G should open, by the same rule.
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

  /// Start or stop the local subagent MCP bridge to match `config.subagentsEnabled`.
  func syncSubagentBridge() {
    guard !Snapshots.isIsolatedRun else { return }
    if let sessionHost {
      // Queued behind earlier controls rather than waited for: the host may be busy streaming.
      sessionHost.configureAsync(config, projects: projects) { [weak self, weak sessionHost] error in
        guard let self, let sessionHost, self.sessionHost === sessionHost else { return }
        if let error {
          subagentBridgeRunning = false
          postNotification(AppNotification(kind: .error, title: "Could not configure sessions", body: error.localizedDescription))
        } else {
          subagentBridgeRunning = !sessionHost.bridgePath.isEmpty
        }
      }
      return
    }
    guard sessionHostError == nil else { return }
    if config.bridgeEnabled {
      try? subagentCoordinator.bridge.start()
      subagentCoordinator.registerExistingThreads(threads)
    } else {
      subagentCoordinator.bridge.stop()
    }
    subagentBridgeRunning = subagentCoordinator.bridge.isRunning
  }

  /// Apply current cross-agent subagent settings immediately: sync bridge, save config,
  /// and reconnect connected idle Chat sessions so their `mcpServers` refresh right away.
  /// `includeSubagents`: browser settings change subagents' tools too, so they reconnect as well.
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
      if s.isBusy {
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

/// Open the assign sheet for `item` (optionally with an agent preselected).
struct GitHubAssignRequest: Identifiable {
  let id = UUID()
  let project: Project
  let item: GitHubItem
  var agent: String?
}
