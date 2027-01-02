import AppKit
import GhosttyTerminal
import Observation
import SwiftUI
import WalrusCore

/// The pane shows only the unadorned command: the launch command can carry private bridge flags.
struct TerminalLaunch {
  let label: String
  let command: String
  /// Variables for this terminal's tmux session only.
  var environment: [String: String] = [:]
  var attachOnly = false
  var mcp: MCPLaunch?
}

private struct TerminalPaneVisibleKey: EnvironmentKey { static let defaultValue = true }

extension EnvironmentValues {
  var terminalPaneVisible: Bool {
    get { self[TerminalPaneVisibleKey.self] }
    set { self[TerminalPaneVisibleKey.self] = newValue }
  }
}

/// Keyed by tmux session name, so a surface is built once per session, not on every view init / ⌘J.
/// The attach command is computed off the main thread first.
@MainActor
@Observable
final class TerminalCache {
  static let shared = TerminalCache()

  private(set) var states: [String: TerminalViewState] = [:]
  /// Sessions whose shell or attach process exited; the view offers a restart.
  private(set) var ended: Set<String> = []
  private(set) var terminalMCP: [String: Tmux.TerminalMCP] = [:]
  private(set) var commandLabels: [String: String] = [:]
  @ObservationIgnored private var pending: [String: Task<Void, Never>] = [:]
  /// Shell startup can outlast a tab switch or the appearance of a sheet.
  private struct PendingFocus {
    let token = UUID()
    let name: String
    weak var model: AppModel?
    weak var previous: NSResponder?

    /// A keyboard shortcut can open a field without a click for the panel to observe.
    @MainActor func stillWanted(in window: NSWindow?) -> Bool {
      guard let window, let now = window.firstResponder else { return true }
      return now === window || now === previous || (now as? WalrusTerminalView)?.sessionName == name
    }
  }
  @ObservationIgnored private var focusWhenReady: PendingFocus?
  /// Created this launch and never typed into. Their shell may still be starting.
  @ObservationIgnored private(set) var untouched: Set<String> = []
  /// Sessions whose last key was Return, or that had none. Only a hint: Return can also take a
  /// completion or expand history, leaving a line half typed (`emptyPrompts` is the proof).
  @ObservationIgnored private(set) var clean: Set<String> = []
  /// How each shell created here looks with nothing typed, read before the first key.
  @ObservationIgnored private(set) var emptyPrompts: [String: Tmux.InputLine] = [:]
  @ObservationIgnored var reattaches = ReattachLimit()
  /// The terminal that has the keyboard now. Observed, unlike `lastFocused`.
  var typingSession: String?
  /// Last to have the keyboard: the one meant when the palette or a menu asks for output.
  @ObservationIgnored var lastFocused: String?

  /// A snapshot run draws the panel's terminals blank: it must not start real shells.
  static var startsShells: Bool { Snapshots.requested == nil || TerminalModeSnapshots.liveTerminals }

  /// Gives terminal `name` the keyboard, now or once its shell is up.
  func focus(_ name: String, in model: AppModel) {
    focusWhenReady = nil
    guard model.canFocusPanelTab(name),
      (model.mainWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return }
    model.releaseComposerFocus()
    if let state = states[name], let view = WalrusTerminalView.mountedView(for: state, in: model.mainWindow),
      !view.isHiddenOrHasHiddenAncestor {
      view.focusForCommand()
    } else {
      // A queued Return must never run a half-typed command or send a draft
      // while the new shell starts. Leave an active input method alone.
      if let window = model.mainWindow, let old = window.firstResponder,
        old is NSTextView || old is WalrusTerminalView {
        guard window.makeFirstResponder(nil) else { return }
      }
      focusWhenReady = PendingFocus(name: name, model: model, previous: model.mainWindow?.firstResponder)
    }
  }

  /// A surface can mount long after its state was created. Keep the request
  /// cancellable until the view is on screen and its tab is still selected.
  func shown(_ name: String) {
    guard let request = focusWhenReady, request.name == name else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.focusWhenReady?.token == request.token else { return }
      guard let model = request.model, model.canFocusPanelTab(name),
        request.stillWanted(in: model.mainWindow) else { return self.forgetFocus() }
      // SwiftUI can announce appearance before AppKit has attached the view.
      // Its viewDidMoveToWindow will retry the same, still cancellable request.
      guard let state = self.states[name], let window = model.mainWindow,
        let view = WalrusTerminalView.mountedView(for: state, in: window), !view.isHiddenOrHasHiddenAncestor else { return }
      self.focusWhenReady = nil
      view.focusForCommand()
    }
  }

  /// Redirect only the original request. Starting a new one here would resign
  /// a field the user opened with a shortcut during the tmux lookup.
  func restored(_ owner: TerminalOwner, active: String) {
    guard let request = focusWhenReady, request.name == owner.sessionName else { return }
    guard let model = request.model, request.stillWanted(in: model.mainWindow),
      model.canFocusPanelTab(active) else { return forgetFocus() }
    focusWhenReady = PendingFocus(name: active, model: model, previous: request.previous)
    shown(active)
  }

  /// Changing chats can resign the previous shell just as the next is requested.
  /// Leave the keyboard free for that tab instead of restoring the composer.
  func awaitingPanelFocus(in model: AppModel) -> Bool {
    guard let request = focusWhenReady, request.model === model else { return false }
    guard request.stillWanted(in: model.mainWindow) else {
      forgetFocus()
      return false
    }
    return model.canFocusPanelTab(request.name)
  }

  /// The user went elsewhere before the terminal they asked for was up.
  func forgetFocus() { focusWhenReady = nil }

  /// For `owner`'s terminals only: the one asked for may be of the place gone to.
  func forgetFocus(of owner: TerminalOwner) {
    guard let name = focusWhenReady?.name, name == owner.sessionName || name.hasPrefix(owner.sessionName + "-") else { return }
    focusWhenReady = nil
  }

  /// Once it has settled and before anything is typed. A shell that never gets there has no known
  /// empty prompt, and Run leaves it alone.
  private func learnPrompt(of name: String, in cwd: String) {
    Task {
      var last: Tmux.Prompt?
      // A new shell reads the user's startup files first, which can take a while.
      for attempt in 0..<100 {
        try? await Task.sleep(for: .milliseconds(150))
        guard untouched.contains(name) else { return }
        let now = await Task.detached { Tmux.prompt(name, in: cwd) }.value
        guard untouched.contains(name) else { return }
        // Seen twice, as a prompt can be drawn in steps; a blank one only when nothing follows.
        if case .editing(let line) = now, now == last, !line.isBlank || attempt > 20 {
          emptyPrompts[name] = line
          return
        }
        last = now
      }
    }
  }

  private func forgetPrompt(of name: String) {
    untouched.remove(name)
    clean.remove(name)
    emptyPrompts[name] = nil
  }

  /// `entered`: with Return, or given up with ⌃C.
  func noteTyping(in name: String, entered: Bool) {
    untouched.remove(name)
    if entered { clean.insert(name) } else { clean.remove(name) }
  }
  /// The Ghostty config text every terminal uses (see `refresh`).
  @ObservationIgnored private var currentConfig: String?
  @ObservationIgnored private var refreshTask: Task<Void, Never>?

  /// From the active theme, or the user's Ghostty config when `terminalUsesGhosttyConfig` is on.
  /// Called from `ThemeState.apply` and on macOS light/dark flips.
  func refresh(_ config: WalrusConfig, force: Bool = false) {
    refreshTask?.cancel()
    if config.terminalUsesGhosttyConfig {
      refreshTask = Task {
        let c = await Task.detached(priority: .userInitiated) { GhosttyUserConfig.load() }.value
        guard !Task.isCancelled else { return }
        // The app's shortcuts win: the user's file was written for Ghostty.app's own tabs.
        let unbinds = TerminalThemeConfig.appShortcutUnbinds.joined(separator: "\n")
        self.install(c + "\n" + unbinds + "\n", force: force)
      }
    } else {
      let t = ThemeState.shared
      install(
        TerminalThemeConfig.render(
          palette: t.palette, accent: t.accent, monoFamily: t.monoFamily,
          fontSize: config.terminalFontSize),
        force: force)
    }
  }

  /// Re-reads the Ghostty config or terminal.conf overrides.
  func reloadConfig() { refresh(AppModel.shared.config, force: true) }

  private func install(_ text: String, force: Bool) {
    guard force || text != currentConfig else { return }
    currentConfig = text
    for state in states.values {
      if !state.controller.updateConfigSource(.generated(text)) {
        NSLog("walrus: terminal config rejected: %@", state.controller.lastConfigurationIssue ?? "?")
      }
    }
  }

  /// Ensure a state exists (or is being built) for `name`.
  func prepare(name: String, cwd: String, makeCommand: (@MainActor () async -> TerminalLaunch)?) {
    guard states[name] == nil, pending[name] == nil else { return }
    ended.remove(name)
    pending[name] = Task {
      guard !Task.isCancelled else { return }
      let launch = await makeCommand?()
      guard !Task.isCancelled else { return }
      if let launch { commandLabels[name] = launch.label }
      let confDir = Snapshots.isIsolatedRun ? Self.isolatedConfDir : Paths.supportDir
      let (options, exists, tmux) = await Task.detached(priority: .userInitiated) {
        let tmux = Tmux.available
        return (Self.options(name: name, cwd: cwd, launch: launch, tmux: tmux, confDir: confDir), Tmux.hasSession(name), tmux)
      }.value
      let config = await self.configOffMain()
      guard !Task.isCancelled else { return }  // removed or restarted meanwhile
      self.pending[name] = nil
      let s = TerminalViewState(configSource: .generated(config), theme: TerminalTheme())
      s.makePlatformView = {
        let view = WalrusTerminalView(frame: .zero)
        view.sessionName = name
        return view
      }
      if !exists {
        self.forgetPrompt(of: name)
        self.untouched.insert(name)
        self.clean.insert(name)
        if launch == nil { self.learnPrompt(of: name, in: cwd) }
      }
      s.configuration = options
      s.onClose = { [weak self, weak s] _ in
        Task { @MainActor in
          guard let self, let s, self.states[name] === s else { return }
          self.states[name] = nil
          self.forgetPrompt(of: name)
          self.ended.insert(name)
          if let request = self.focusWhenReady, request.name == name {
            self.forgetFocus()
            if let model = request.model, let window = model.mainWindow, request.stillWanted(in: window) {
              model.returnKeyboardFromTerminal(to: window)
            }
          }
        }
      }
      self.states[name] = s
      self.reattaches.attached(name)
      // The config may have changed while this state was being built.
      if let latest = self.currentConfig, latest != config {
        s.controller.updateConfigSource(.generated(latest))
      }
      guard let launch, launch.attachOnly || launch.mcp != nil else { return }
      if !tmux {
        terminalMCP[name] = launch.mcp.map(Tmux.TerminalMCP.launched)
        return
      }
      // The surface starts asynchronously: publish only what tmux has, whoever created it.
      for delay in [0, 100, 200, 400, 800, 1600, 3200] {
        try? await Task.sleep(for: .milliseconds(delay))
        guard states[name] === s else { return }
        let report = await Task.detached { Tmux.terminalMCP(name) }.value
        guard states[name] === s else { return }
        if let report { terminalMCP[name] = report; return }
      }
      terminalMCP[name] = .unknown
    }
  }

  /// The surface is torn down when no view shows it.
  func remove(_ name: String) {
    if focusWhenReady?.name == name { focusWhenReady = nil }
    pending.removeValue(forKey: name)?.cancel()
    states[name] = nil
    terminalMCP[name] = nil
    commandLabels.removeValue(forKey: name)
    ended.remove(name)
    forgetPrompt(of: name)
  }

  private func configOffMain() async -> String {
    if currentConfig == nil { refresh(AppModel.shared.config) }
    await refreshTask?.value
    return currentConfig ?? ""
  }

  /// So isolated runs never rewrite the installed app's `tmux.conf` / `tmux-copy-mode.conf`.
  private static let isolatedConfDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("walrus-tmux-isolated-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)

  nonisolated private static func options(
    name: String, cwd: String, launch: TerminalLaunch?, tmux: Bool, confDir: URL
  ) -> TerminalSurfaceOptions {
    let cmd: String
    if tmux {
      cmd = Tmux.attachCommand(name: name, cwd: cwd, command: launch?.command, environment: launch?.environment ?? [:],
        confDir: confDir, attachOnly: launch?.attachOnly == true, mcp: launch?.mcp)
    } else {
      cmd = launch?.command ?? (ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh") + " -l"
    }
    return TerminalSurfaceOptions(
      backend: .exec, workingDirectory: cwd,
      // Attach to the same socket directory as Tmux.hasSession, including isolated checks.
      envVars: Shell.environment.filter { ["PATH", "LANG", "HOME", "USER", "SHELL", "TMUX_TMPDIR"].contains($0.key) },
      command: "/bin/zsh -lc " + Shell.quote(cmd))
  }
}

private extension TerminalView {
  /// A shortcut can be immediately followed by a keystroke. The selected tab
  /// already owns that key even before SwiftUI updates its drawing visibility.
  func focusForCommand() {
    guard let window, !isHiddenOrHasHiddenAncestor,
      window.attachedSheet == nil, (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true,
      window.firstResponder !== self else { return }
    window.makeFirstResponder(self)
  }
}

extension AppModel {
  func focusPaneTerminal(_ name: String, in pane: UUID) {
    guard selection == pane, paneAcceptsInput(pane), let window = mainWindow, window.attachedSheet == nil,
      let state = TerminalCache.shared.states[name] else { return }
    WalrusTerminalView.mountedView(for: state, in: window)?.focusForCommand()
  }

  /// A surface may finish starting well after its pane was opened. By then the user
  /// may be typing in a neighboring chat, a search field or the terminal panel.
  func shouldFocusTerminalOnShow(in pane: UUID) -> Bool {
    guard selection == pane, paneAcceptsInput(pane), quietPane != pane, !markdownPanelFocused,
      !panelHasKeyboard, !TranscriptCommands.shared.claimsKeyboard(pane)
    else { return false }
    guard let window = mainWindow else { return true }
    return window.attachedSheet == nil && (window.firstResponder as? NSTextView)?.isFieldEditor != true
  }
}

/// Attached to a tmux session on the walrus socket, which outlives the view and the app.
struct TerminalPane: View {
  let sessionName: String
  let cwd: String
  var makeCommand: (@MainActor () async -> TerminalLaunch)? = nil
  /// False while mounted but hidden: stops rendering and never keeps receiving keystrokes.
  var visible = true
  /// Checked when the terminal appears or becomes visible again, after asynchronous setup.
  var focusOnShow: () -> Bool = { false }

  @Environment(\.terminalPaneVisible) private var paneVisible
  private var cache: TerminalCache { .shared }

  var body: some View {
    let showing = visible && paneVisible
    Group {
      if let state = cache.states[sessionName] {
        TerminalSurfaceView(context: state)
          .onAppear {
            if state.isSurfaceVisible != showing { state.isSurfaceVisible = showing }
            if showing {
              cache.shown(sessionName)
              focusAfterMount(state)
            }
          }
          .onChange(of: showing) { _, showing in
            if state.isSurfaceVisible != showing { state.isSurfaceVisible = showing }
            if showing { cache.shown(sessionName) } else { Self.resignFocus(state) }
          }
          .onChange(of: visible) { _, visible in
            // Unzooming reveals sibling panes without moving focus into them.
            if visible && paneVisible { focusAfterMount(state) }
          }
          .id(ObjectIdentifier(state))
      } else if cache.ended.contains(sessionName) {
        VStack(spacing: 8) {
          Text("Terminal session ended").foregroundStyle(Theme.textDim)
          Button("Restart") { prepare() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        Color.clear
      }
    }
    .task(id: sessionName) {
      // Group can run the task again when its child changes to the Restart
      // button. Only an explicit restart should replace an exited shell.
      if !cache.ended.contains(sessionName) { prepare() }
    }
  }

  private func prepare() {
    cache.prepare(name: sessionName, cwd: cwd, makeCommand: makeCommand)
  }

  /// Ghostty keeps an unanswered request across remounts. Limit this one to the
  /// current appearance and let a later click or a change of selection win.
  private func focusAfterMount(_ state: TerminalViewState) {
    let previous = WalrusTerminalView.mountedView(for: state)?.window?.firstResponder
    Task { @MainActor [weak previous] in
      guard let view = WalrusTerminalView.mountedView(for: state), let window = view.window,
        await window.readyForFocusAfterSheet(), view.window === window,
        cache.states[sessionName] === state, state.isSurfaceVisible, focusOnShow(),
        WalrusTerminalView.mountedView(for: state) === view else { return }
      if let previous, let now = window.firstResponder, now !== previous, now !== window { return }
      view.focusForCommand()
    }
  }

  /// Drops first responder only if this terminal holds it.
  static func resignFocus(_ state: TerminalViewState) {
    guard let view = WalrusTerminalView.mountedView(for: state), let window = view.window,
      window.firstResponder === view
    else { return }
    window.makeFirstResponder(nil)
  }
}
