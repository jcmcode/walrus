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
  /// The terminal the user asked to type in while its surface is still being built.
  @ObservationIgnored private var focusWhenReady: String?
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
  func focus(_ name: String) {
    if let state = states[name] {
      focusWhenReady = nil
      state.requestFocus()
    } else {
      focusWhenReady = name
    }
  }

  /// Redirects a pending focus request to the tab that survived; a click elsewhere cleared it.
  func restored(_ owner: TerminalOwner, active: String) {
    if focusWhenReady == owner.sessionName { focus(active) }
  }

  /// The user went elsewhere before the terminal they asked for was up.
  func forgetFocus() { focusWhenReady = nil }

  /// For `owner`'s terminals only: the one asked for may be of the place gone to.
  func forgetFocus(of owner: TerminalOwner) {
    guard let name = focusWhenReady, name == owner.sessionName || name.hasPrefix(owner.sessionName + "-") else { return }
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
        }
      }
      self.states[name] = s
      self.reattaches.attached(name)
      if self.focusWhenReady == name { self.focus(name) }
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
      envVars: Shell.environment.filter { ["PATH", "LANG", "HOME", "USER", "SHELL"].contains($0.key) },
      command: "/bin/zsh -lc " + Shell.quote(cmd))
  }
}

/// Attached to a tmux session on the walrus socket, which outlives the view and the app.
struct TerminalPane: View {
  let sessionName: String
  let cwd: String
  var makeCommand: (@MainActor () async -> TerminalLaunch)? = nil
  /// False while mounted but hidden: stops rendering and never keeps receiving keystrokes.
  var visible = true
  /// Take focus when the terminal appears or becomes visible again.
  var focusOnShow = false

  @Environment(\.terminalPaneVisible) private var paneVisible
  private var cache: TerminalCache { .shared }

  var body: some View {
    let showing = visible && paneVisible
    Group {
      if let state = cache.states[sessionName] {
        TerminalSurfaceView(context: state)
          .onAppear {
            if state.isSurfaceVisible != showing { state.isSurfaceVisible = showing }
            if showing && focusOnShow { state.requestFocus() }
          }
          .onChange(of: showing) { _, showing in
            if state.isSurfaceVisible != showing { state.isSurfaceVisible = showing }
            if !showing { Self.resignFocus(state) }
          }
          .onChange(of: visible) { _, visible in
            // Unzooming reveals sibling panes without moving focus into them.
            if visible && paneVisible && focusOnShow { state.requestFocus() }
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
    .task(id: sessionName) { prepare() }
  }

  private func prepare() {
    cache.prepare(name: sessionName, cwd: cwd, makeCommand: makeCommand)
  }

  /// Drops first responder only if this terminal holds it.
  static func resignFocus(_ state: TerminalViewState) {
    guard let view = state.attachedPlatformView, let window = view.window,
      window.firstResponder === view
    else { return }
    window.makeFirstResponder(nil)
  }
}
