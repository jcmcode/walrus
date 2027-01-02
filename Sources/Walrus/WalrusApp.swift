import AppKit
import SwiftUI
import UserNotifications
import WalrusCore

@main
struct WalrusApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  @State private var model = WalrusApp.bootModel()

  /// Before anything spawns a process, so none inherits a hook's `GIT_DIR`.
  private static func bootModel() -> AppModel {
    Shell.dropInheritedRepositoryVariables()
    if !Snapshots.isIsolatedRun { Git.configureRemovalRecovery(beside: Paths.stateFile) }
    return AppModel.shared
  }

  init() {
    // Isolated runs must not reopen windows a previous session left. The registration domain is
    // in-memory only, so nothing is written to the user's defaults.
    if Snapshots.isIsolatedRun { UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true]) }
  }

  var body: some Scene {
    Window("Walrus", id: "main") {
      if StatusE2E.requested != nil {
        // The E2E harness asserts that no thread connects; a live window would auto-select one.
        Color.clear.frame(width: 1, height: 1)
      } else {
        RootView()
          .environment(model)
          .frame(minWidth: 880, minHeight: 560)
      }
    }
    // RootView draws one unified TopBar, and WindowChrome centers the traffic lights in it.
    .windowStyle(.hiddenTitleBar)
    .commands { WalrusCommands(model: model) }

    // Standalone terminals and editors, independent of any thread.
    WindowGroup("Walrus", id: ScratchItem.windowID, for: ScratchItem.self) { $item in
      if Snapshots.isIsolatedRun {
        // Inert: never reads or adopts a scratch entry, and closes itself if one is restored.
        IsolatedWindowCloser()
      } else {
        ScratchWindowView(item: $item)
          .environment(model)
      }
    }
    .defaultSize(width: 820, height: 540)
    .commandsRemoved()

    Settings {
      SettingsView().environment(model)
    }

    // Isolated runs are headless checks: no menu-bar item for the user to find or click.
    MenuBarExtra(isInserted: .constant(!Snapshots.isIsolatedRun)) {
      MenuBarContent().environment(model)
    } label: {
      MenuBarLabel().environment(model)
    }
    .menuBarExtraStyle(.window)
  }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
  private var terminationWait: Task<Void, Never>?

  func applicationWillFinishLaunching(_ notification: Notification) {
    WindowGuard.install()  // no-op outside isolated runs
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    // Isolated runs are headless checks launched while the user works elsewhere: no Dock icon, no
    // main window, and never focus (activating would also switch the user's Space).
    if Snapshots.isIsolatedRun {
      NSApp.setActivationPolicy(.accessory)
      NSApp.windows.forEach { $0.orderOut(nil) }
    } else {
      NSApp.setActivationPolicy(.regular)
      // Only a bare binary a person started in a terminal comes forward; see LaunchActivation.
      if LaunchActivation.shouldActivate(
        env: ProcessInfo.processInfo.environment, bundled: Bundle.main.bundleIdentifier != nil,
        ancestors: LaunchActivation.ancestorCommands())
      {
        NSApp.activate(ignoringOtherApps: true)
      }
    }
    if Bundle.main.bundleIdentifier != nil, !Snapshots.isIsolatedRun {
      UNUserNotificationCenter.current().delegate = self
    }
    let model = AppModel.shared
    Theme.apply(model.config)
    if Snapshots.requested != nil { Snapshots.run(model: model) }
    if StatusE2E.requested != nil { StatusE2E.run(model: model) }
    model.startNotificationHooks()  // no-op in isolated runs
    // Resolve the login-shell environment (spawns a shell) before anything needs it.
    Shell.warmEnvironment()
    // It would act on the user's real state with a synthetic project list.
    guard !Snapshots.isIsolatedRun else { return }
    AppIconApplier.apply(model.config.appIcon, accentHex: model.config.accentHex)
    model.syncUsageAgents()  // before the first probe, so switched-off agents never run
    // Scheduled usage probes and GitHub polls wait while Walrus is in the background.
    let activity = AppActivity.shared
    model.usageMonitor.probesPaused = !activity.isForeground
    activity.onChange { foreground in
      model.usageMonitor.probesPaused = !foreground
      if foreground { model.resumeGitHubPolling() }
    }
    model.usageMonitor.start(interval: model.config.usageRefresh)
    model.tokenUsage.startUpkeep()
    model.startGitHubPolling()
    _ = AppUpdater.shared  // starts Sparkle's scheduled update checks
    NavigationKeys.install(model)
    // Scratch terminals whose windows weren't restored would otherwise run forever.
    DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
      MainActor.assumeIsolated { ScratchWindows.reapOrphans() }
    }
  }

  /// Picks up agent CLIs installed or removed while Walrus was in the background.
  func applicationDidBecomeActive(_ notification: Notification) {
    guard !Snapshots.isIsolatedRun else { return }
    AppModel.shared.refreshReadyAgents(throttled: true)
  }

  // Keep agents running when the window closes; reopen from the Dock.
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    let model = AppModel.shared
    if !flag || !model.isMainWindowVisible { model.showMainWindow() }
    return true
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    let model = AppModel.shared
    ScratchWindows.terminating = true
    let updater = AppUpdater.shared
    let request = updater.takeRelaunchRequest()
    // A relaunch arriving while a plain Quit waits on its handoff must not be lost: replace that
    // wait with one that ends as a relaunch. AppKit still holds the one outstanding
    // `.terminateLater`, which the new wait answers. A wait that is already a relaunch
    // (`statusUpdatePending`) is kept.
    var upgradingWait = false
    if let wait = terminationWait {
      guard request != nil, !model.statusUpdatePending else { return .terminateLater }
      wait.cancel()
      terminationWait = nil
      upgradingWait = true
    }
    if model.statusUpdatePending { return .terminateNow }
    if let request {
      model.statusUpdatePending = true
      if request == .sparkle {
        updater.onSparkleRelaunchAborted = { [weak self] in self?.abortTermination(model, sender: sender) }
      }
    }

    // During worktree creation the branch may exist before its new thread is indexed. An ordinary
    // Quit must let the handoff finish before deciding which agents to keep.
    func needsPreparation() -> Bool {
      // A new chat's first message may be cutting its worktree: let it land as a thread.
      request == nil
        ? model.handoffDraft?.phase == .launching || !model.newChatStarting.isEmpty
        : model.preparingSessions
    }
    func decision() -> NSApplication.TerminateReply {
      if request == nil { return confirmQuit(model) }
      // Markdown documents live only in memory until saved; a relaunch would drop them.
      guard model.confirmUnsavedMarkdownBeforeQuit() else {
        abortTermination(model, sender: sender)
        return .terminateCancel
      }
      return prepareUpdate(model, sender: sender) ? .terminateNow : .terminateCancel
    }
    // An upgraded wait must answer through `reply`, since AppKit is already waiting on one.
    guard upgradingWait || needsPreparation() else { return decision() }
    let start = ContinuousClock.now
    terminationWait = Task {
      while needsPreparation() {
        let elapsed = start.duration(to: .now)
        if request != .sparkle, elapsed >= .seconds(15) {
          if request == nil {
            model.postNotification(
              .error, "Walrus stayed open", "The handoff is still preparing its workspace. You can quit after it finishes.")
          }
          abortTermination(model, sender: sender)
          return
        }
        if request != nil, elapsed >= .seconds(5), !model.statusRuns.isEmpty { model.stopStatusForUpdate() }
        do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
      }
      guard !Task.isCancelled else { return }
      terminationWait = nil
      sender.reply(toApplicationShouldTerminate: decision() == .terminateNow)
    }
    return .terminateLater
  }

  /// Agents on devices go on whatever is answered.
  private static func awayNote(_ count: Int) -> String {
    guard count > 0 else { return "" }
    return "\n\n" + (count == 1 ? "An agent working on another device keeps" : "\(count) agents working on other devices keep")
      + " running either way. Reopen Walrus to see what \(count == 1 ? "it" : "they") did."
  }

  private func confirmQuit(_ model: AppModel) -> NSApplication.TerminateReply {
    guard model.confirmUnsavedMarkdownBeforeQuit() else {
      ScratchWindows.terminating = false
      return .terminateCancel
    }
    let busy = model.quitBusyCount
    guard busy > 0 else { return .terminateNow }
    // The host keeps them going for a while, and the next launch reattaches.
    let keeps = model.canKeepAgentsAfterQuit
    let minutes = Int(SessionHostClient.agentGrace / 60)
    let outcome = keeps
      ? """
        They keep running for \(minutes) minutes after Walrus quits, so you can reopen or update \
        Walrus without interrupting them. If Walrus isn't reopened by then, they stop. \
        Terminals keep running in tmux.
        """
      : "Quitting stops them. Terminals keep running in tmux."
    let alert = NSAlert(
      busy == 1 ? "An agent is still working" : "\(busy) agents are still working",
      outcome + Self.awayNote(model.deviceBusyCount),
      buttons: keeps ? ["Quit", "Stop Agents and Quit", "Cancel"] : ["Quit", "Cancel"])
    switch alert.runModal() {
    case .alertFirstButtonReturn: break
    case .alertSecondButtonReturn where keeps: model.stopAgentsOnQuit = true
    default:
      ScratchWindows.terminating = false
      return .terminateCancel
    }
    return .terminateNow
  }

  /// One negative reply if termination was deferred. Sparkle can abort before or after the wait.
  private func abortTermination(_ model: AppModel, sender: NSApplication) {
    AppUpdater.shared.onSparkleRelaunchAborted = nil
    model.statusUpdatePending = false
    ScratchWindows.terminating = false
    if let wait = terminationWait {
      terminationWait = nil
      wait.cancel()
      sender.reply(toApplicationShouldTerminate: false)
    }
  }

  private func prepareUpdate(_ model: AppModel, sender: NSApplication) -> Bool {
    do {
      try model.prepareForUpdate()
      return true
    } catch {
      abortTermination(model, sender: sender)
      NSAlert("Walrus kept your sessions open", error.localizedDescription).runModal()
      return false
    }
  }

  func applicationWillTerminate(_ notification: Notification) {
    AppModel.shared.shutdownAll()
  }

  // Show banners even while the app is frontmost: AppModel.notify already filters.
  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    // `.list` keeps it in Notification Center, where opening the thread clears it.
    completionHandler([.banner, .list, .sound])
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    // Allow Once / Deny must not bring the app forward. Dismissing a banner is not an answer.
    let action = response.actionIdentifier
    guard action != UNNotificationDismissActionIdentifier else { return completionHandler() }
    // Only strings travel in the payload; copy them out before leaving this thread.
    var info: [String: String] = [:]
    for (key, value) in response.notification.request.content.userInfo {
      if let key = key as? String, let value = value as? String { info[key] = value }
    }
    // The system may suspend the app once this is called, so only when the click has been dealt
    // with: for Allow Once / Deny, when the session has taken the answer.
    nonisolated(unsafe) let done = completionHandler
    Task { @MainActor in
      AppModel.shared.handleBanner(
        action: action == UNNotificationDefaultActionIdentifier ? nil : action, userInfo: info
      ) { done() }
    }
  }
}

// Menu bar label + panel live in Views/Notifications/MenuBarPanel.swift.

/// Closes the window it lands in: a scratch window restored into an isolated run.
private struct IsolatedWindowCloser: NSViewRepresentable {
  func makeNSView(context: Context) -> NSView { Closer() }
  func updateNSView(_ nsView: NSView, context: Context) {}

  private final class Closer: NSView {
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard let window else { return }
      DispatchQueue.main.async { window.close() }
    }
  }
}

// MARK: - Commands

struct WalrusCommands: Commands {
  let model: AppModel
  @Environment(\.openSettings) private var openSettings

  var body: some Commands {
    CommandGroup(after: .appInfo) { CheckForUpdatesButton() }
    CommandGroup(replacing: .newItem) {
      // ⌘N makes the kind Settings picks; ⇧⌘N the other.
      let unifiedFirst = model.config.unifiedByDefault
      newSessionButton(unified: unifiedFirst, modifiers: .command)
      newSessionButton(unified: !unifiedFirst, modifiers: [.command, .shift])
      Button("New Ramble") {
        model.showMainWindow()
        if let p = model.rambleTarget { model.newRamble(in: p) }
      }
      .keyboardShortcut("b", modifiers: [.command, .shift])
      .disabled(model.rambleTarget == nil)
      Button("Add Project…") { ProjectPicker.present(model) }
        .keyboardShortcut("o")
      if model.config.remoteDevicesEnabled { addRemoteProjectButton }
      Divider()
      // ⌘T: a tab when typing in the terminal panel, else a terminal beside the focused chat, else
      // a project one; a tab in a terminal window.
      Button(
        model.terminalPanelTyping
          ? "New Terminal Tab" : model.companionOwner != nil
          ? "New Terminal Beside Chat" : model.activeProjectID != nil ? "New Project Terminal" : "New Terminal"
      ) { model.newTerminal() }
        .keyboardShortcut("t")
      Button("New Note") { model.newNote() }
        .keyboardShortcut("n", modifiers: [.command, .option])
      Button("Go to File…") { model.togglePalette(.files) }
        .keyboardShortcut("p")
      Button("Open File in Editor…") { model.openInEditor() }
        .keyboardShortcut("o", modifiers: [.command, .option])
      Button("Open Note…") { model.openNote() }
      Divider()
      Button("New Markdown File") {
        model.showMainWindow()
        model.newMarkdown()
      }
      .disabled(model.projects.isEmpty || !model.offersCode)
      Button("Open Markdown File…") {
        model.showMainWindow()
        model.choosePanelDocuments()
      }
      .disabled(model.projects.isEmpty)
      Button("Open CSV File…") {
        model.showMainWindow()
        model.choosePanelDocuments(contentTypes: [.commaSeparatedText])
      }
    }
    // ⌘W closes the active pane of a split (or hides the terminal panel), else the key window.
    CommandGroup(replacing: .saveItem) {
      Button("Close") { model.performCloseCommand() }
      .keyboardShortcut("w")
    }
    CommandGroup(after: .textEditing) {
      Button("Find") { TranscriptCommands.shared.find(model) }
        .keyboardShortcut("f")
      TranscriptFindCommands(model: model)
    }
    CommandGroup(after: .sidebar) {
      Button(model.columnShown ? "Collapse Sidebar" : "Expand Sidebar") {
        withAnimation(Theme.snappy) { model.toggleColumn() }
      }
      .keyboardShortcut("s", modifiers: [.command, .control])
      Menu("Theme") {
        Toggle("Match System", isOn: themeBinding(ThemePalette.systemID))
        Divider()
        ForEach(ThemePalette.all) { p in
          Toggle(p.name, isOn: themeBinding(p.id))
        }
        Divider()
        Button("Next Theme") { model.cycleTheme(by: 1) }
          .keyboardShortcut("t", modifiers: [.command, .control])
        Button("Previous Theme") { model.cycleTheme(by: -1) }
          .keyboardShortcut("t", modifiers: [.command, .control, .shift])
      }
      Divider()
    }
    CommandMenu("Project") {
      ForEach(Array(model.projects.prefix(9).enumerated()), id: \.element.id) { i, p in
        Toggle(model.menuName(p), isOn: Binding(get: { model.activeProjectID == p.id }, set: { _ in model.jumpToProject(p.id) }))
          .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .control)
      }
      if !model.projects.isEmpty { Divider() }
      Button("Next Project") { model.cycleProject(by: 1) }
        .keyboardShortcut("]", modifiers: [.command, .shift])
        .disabled(model.projects.count < 2)
      Button("Previous Project") { model.cycleProject(by: -1) }
        .keyboardShortcut("[", modifiers: [.command, .shift])
        .disabled(model.projects.count < 2)
      Divider()
      Button("New Thread in \(model.activeProject?.name ?? "Project")") {
        model.showMainWindow()
        model.newThreadProject = model.newThreadTarget
      }
      .disabled(model.projects.isEmpty)
      Button("Add Project…") { ProjectPicker.present(model) }
      if model.config.remoteDevicesEnabled {
        addRemoteProjectButton
        Button("Copies on Devices…") {
          model.showMainWindow()
          model.copiesEditor = model.activeProject
        }
        .disabled(model.activeProject.map(model.offersCopies) != true)
      }
    }
    CommandMenu("Thread") {
      Button("Command Palette") { model.togglePalette(.all) }
        .keyboardShortcut("k")
      Button("Hand Off to Agent…") {
        if let thread = model.chromeThread {
          model.showMainWindow()
          model.openHandoff(thread)
        }
      }
      .disabled(model.chromeThread.map { model.canHandOff($0) } != true)
      Button("Hand Off Open File as New Task…") {
        if let doc = model.askableDocument { model.openEditorTask(doc) }
      }
      .disabled(model.askableDocument == nil)
      if let thread = model.visibleChat, model.canBringBranchHere(thread) || model.bringingBranch.contains(thread.id) {
        Button("Bring Branch to This Mac…") {
          model.showMainWindow()
          model.bringBranchHere(thread)
        }
        .disabled(!model.canBringBranchHere(thread))
      }
      if let thread = model.visibleChat, model.offersAgentSwitching(thread) {
        Button("Switch Agent…") {
          if let thread = model.visibleChat {
            model.showMainWindow()
            model.openAgentSwitch(thread)
          }
        }
        .disabled(!model.canSwitchAgent(thread))
      }
      // Switches between agent session and unified chat without touching history or agent.
      Toggle(
        "Unified Chat",
        isOn: Binding(
          get: { model.visibleChat.map { model.isUnified($0) } ?? false },
          set: { on in if let thread = model.visibleChat { model.setUnified(thread, on) } })
      )
      // Not under a new chat, a board or a hidden/closed chat: it would change a thread the user can't see.
      .disabled(model.visibleChat.map { $0.isSubagent || $0.isHidden } ?? true)
      if let thread = model.visibleChat, !thread.archived && !thread.isSubagent && !thread.isHidden {
        ThreadUnreadMenuItem(model: model, thread: thread)
      }
      Button("Toggle Terminal Panel") { model.toggleTerminalPanel() }
        .keyboardShortcut("j")
        // Hiding always works; opening needs the folder to exist.
        .disabled(model.showPalette || !model.showTerminal && model.terminalPlace.map { model.terminalUnavailable($0) != nil } ?? true)
      let tuiTarget = model.visibleChat
      let chatHasKeyboard = model.shortcutChat != nil
      let inTUI = tuiTarget.flatMap { model.existingSession($0.id) }?.handedOff == true
      Button(inTUI ? "Switch to Chat" : "Switch to Terminal UI") { OpenInTerminal.toggleSelected(model: model) }
        .keyboardShortcut("t", modifiers: [.command, .shift])
        // Going back to chat always works; a TUI needs a thread whose agent can start.
        .disabled(!chatHasKeyboard || (tuiTarget.map { t in
          !inTUI && (t.archived || model.isRemote(t) || model.unavailableAgentMessage(for: t) != nil)
        } ?? true))
      Button("Focus Next Pane") { if !model.showPalette { model.cyclePane(by: 1) } }
        .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
        .disabled(model.showPalette || !model.canStepPanes)
      Button("Focus Previous Pane") { if !model.showPalette { model.cyclePane(by: -1) } }
        .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
        .disabled(model.showPalette || !model.canStepPanes)
      // The one ⇧⌘↩: the editor in Code view, the active pane of a split in Agents.
      Button(model.enlargeTitle ?? "Zoom Pane") { if model.canEnlarge { model.toggleEnlarged() } }
        .keyboardShortcut(.return, modifiers: [.command, .shift])
        .disabled(!model.canEnlarge)
      // The editor's panes. Not ⌥⌘←/→, which steps through the chats in both views.
      Button("Split Editor Right") { model.splitEditor(.trailing) }
        .keyboardShortcut("\\")
        .disabled(!model.canSplitEditor)
      Button("Split Editor Down") { model.splitEditor(.bottom) }
        .disabled(!model.canSplitEditor)
      Button("Next Editor Pane") { model.stepEditorPane(by: 1) }
        .keyboardShortcut(.rightArrow, modifiers: [.command, .control])
        .disabled(!model.canStepEditorPane)
      Button("Previous Editor Pane") { model.stepEditorPane(by: -1) }
        .keyboardShortcut(.leftArrow, modifiers: [.command, .control])
        .disabled(!model.canStepEditorPane)
      Button("Toggle Diff") { model.toggleChanges() }
        .keyboardShortcut("d", modifiers: [.command, .shift])
        .disabled(!model.offersInspector)
      Button("Toggle Files") { model.toggleFiles() }
        .keyboardShortcut("e", modifiers: [.command, .shift])
      Button("Toggle Source Control") {
        model.showMainWindow()
        model.toggleTool(.sourceControl)
      }
      .keyboardShortcut("g", modifiers: [.control, .shift])
      .disabled(model.projects.isEmpty || !model.offersCode)
      Button(model.showingCode ? "Show Agents" : "Show Code") {
        model.showMainWindow()
        model.toggleMarkdownPanel()
      }
        .keyboardShortcut("m", modifiers: [.command, .shift])
        .disabled(model.projects.isEmpty || !model.offersCode)
      Button("Toggle Browser") { model.toggleBrowser() }
        .keyboardShortcut("o", modifiers: [.command, .shift])
        .disabled(model.browserThread == nil)
      Button("GitHub Issues & PRs") {
        // ⇧⌘G is Find Previous while a find bar is open, decided when the key is pressed.
        if TranscriptCommands.shared.stepBackIfFinding(model) { return }
        if model.githubProject != nil {
          model.closeGitHub()
        } else if let p = model.githubTargetProject {
          model.openGitHub(p)
        }
      }
      .keyboardShortcut("g", modifiers: [.command, .shift])
      // Enabled for a lone note window too, so ⇧⌘G reaches `stepBackIfFinding` for its find bar.
      .disabled(model.projects.isEmpty && ScratchStore.shared.entries.allSatisfy(\.item.isTerminal))
      Button("Git Branch Graph") {
        if model.branchGraphShown {
          model.closeGitGraph()
        } else if let p = model.gitGraphTargetProject {
          model.openGitGraph(p)
        }
      }
      .keyboardShortcut("y", modifiers: [.command, .shift])
      .disabled(model.gitGraphTargetProject == nil)
      Button("Code Map") { model.toggleCodeMap(model.gitGraphTargetProject) }
        .keyboardShortcut("y", modifiers: [.command, .option])
        .disabled(model.gitGraphTargetProject == nil)
      ThreadNavigationCommands(model: model)
      if model.statusFeatureOn {
        Button(StatusFeature.name) {
          if model.showStatus {
            model.showStatus = false
          } else {
            model.showMainWindow()
            model.openStatus()
          }
        }
        // Not ⇧⌘L: that is macOS's "Search With Google" service on selected text.
        .keyboardShortcut("u", modifiers: [.command, .shift])
        .disabled(model.newThreadTarget == nil)
      }
      Button("Reload Terminal Config") { TerminalCache.shared.reloadConfig() }
      Button("Stop") {
        // Holding the key must not turn an ordinary Stop into a Force Stop.
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        if let t = model.shortcutChat { model.existingSession(t.id)?.cancel() }
      }
      .keyboardShortcut(".")
      .disabled(!chatHasKeyboard)
      Divider()
      TranscriptThreadCommands(model: model)
      Divider()
      ForEach(1..<10) { n in
        Button("Thread \(n)") { model.selectThread(number: n) }
          .keyboardShortcut(KeyEquivalent(Character("\(n)")))
      }
    }
    CommandGroup(replacing: .help) {
      Button("Keyboard Shortcuts") {
        SettingsView.openDocs(topic: DocTopic.keyboardShortcutsTitle) { openSettings() }
      }
    }
  }

  private func newSessionButton(unified: Bool, modifiers: EventModifiers) -> some View {
    Button(AppModel.newSessionTitle(unified: unified)) {
      model.showMainWindow()
      if let project = model.newThreadTarget { model.openNewSession(in: project, unified: unified) }
    }
    .keyboardShortcut("n", modifiers: modifiers)
    .disabled(model.projects.isEmpty)
  }

  private var addRemoteProjectButton: some View {
    Button("Add Remote Project…") {
      model.showMainWindow()
      model.showAddRemoteProject = true
    }
  }

  private func themeBinding(_ id: String) -> Binding<Bool> {
    Binding(get: { model.config.appearance == id }, set: { _ in model.selectTheme(id) })
  }
}

extension AppModel {
  /// ⌘1–9: the Nth thread as the sidebar lists them.
  func selectThread(number n: Int) {
    let ordered = navigationThreads
    if n >= 1, n - 1 < ordered.count { selection = ordered[n - 1].id }
  }
}

enum ProjectPicker {
  @MainActor
  static func present(_ model: AppModel) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = true
    panel.prompt = "Add Project"
    if panel.runModal() == .OK {
      for url in panel.urls { model.addProject(path: url.path) }
    }
  }
}
