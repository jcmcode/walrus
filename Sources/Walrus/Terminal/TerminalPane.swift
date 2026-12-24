import GhosttyTerminal
import Observation
import SwiftUI
import WalrusCore

/// Only the unadorned command is shown in the pane. The launch command can carry private bridge flags.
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

/// Terminal states keyed by tmux session name, so a surface (and its ghostty
/// controller) is built once per session instead of on every view init / ⌘J.
/// The attach command (tmux lookup, conf write, login-shell env) is computed off the
/// main thread before the state is created.
@MainActor
@Observable
final class TerminalCache {
  static let shared = TerminalCache()

  private(set) var states: [String: TerminalViewState] = [:]
  /// Sessions whose shell/attach process exited; the view offers a restart.
  private(set) var ended: Set<String> = []
  private(set) var terminalMCP: [String: Tmux.TerminalMCP] = [:]
  private(set) var commandLabels: [String: String] = [:]
  @ObservationIgnored private var pending: [String: Task<Void, Never>] = [:]
  /// The terminal the user asked to type in, while its surface is still being built.
  @ObservationIgnored private var focusWhenReady: String?
  /// Sessions this launch created and nothing has been typed into yet. Their shell may still be
  /// starting up.
  @ObservationIgnored private(set) var untouched: Set<String> = []
  /// Sessions whose last key was Return, or that had none. Only a hint: Return can also take a
  /// completion or expand history, leaving a line half typed (`emptyPrompts` is the proof).
  @ObservationIgnored private(set) var clean: Set<String> = []
  /// How each shell created here looks with nothing typed, read before the first key.
  @ObservationIgnored private(set) var emptyPrompts: [String: Tmux.InputLine] = [:]
  /// The terminal that last had the keyboard. Asking for its output from the palette or a menu
  /// means that one, though the keyboard has just moved on.
  @ObservationIgnored private(set) var lastFocused: String?

  /// A snapshot run draws the panel's terminals blank: it must not start real shells.
  static var startsShells: Bool { Snapshots.requested == nil || TerminalModeSnapshots.liveTerminals }

  /// Give terminal `name` the keyboard, now or once its shell is up.
  func focus(_ name: String) {
    if let state = states[name] {
      focusWhenReady = nil
      state.requestFocus()
    } else {
      focusWhenReady = name
    }
  }

  /// Redirect a still-pending request for the panel to the tab that survived.
  /// A click elsewhere while tmux answered already cleared the request.
  func restored(_ owner: TerminalOwner, active: String) {
    if focusWhenReady == owner.sessionName { focus(active) }
  }

  /// The user went elsewhere before the terminal they asked for was up.
  func forgetFocus() { focusWhenReady = nil }

  /// The same, for `owner`'s terminals only: the one asked for may be of the place gone to.
  func forgetFocus(of owner: TerminalOwner) {
    guard let name = focusWhenReady, name == owner.sessionName || name.hasPrefix(owner.sessionName + "-") else { return }
    focusWhenReady = nil
  }

  /// Read the prompt of a shell just created, once it has settled and before anything is typed.
  /// A shell that never gets there (typed into while it started, or without a line editor)
  /// has no known empty prompt, and Run leaves it alone.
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

  /// `name` was typed into. `entered`: with Return, or given up with ⌃C.
  func noteTyping(in name: String, entered: Bool) {
    untouched.remove(name)
    if entered { clean.insert(name) } else { clean.remove(name) }
  }
  /// The Ghostty config text every terminal uses (see `refresh`).
  @ObservationIgnored private var currentConfig: String?
  @ObservationIgnored private var refreshTask: Task<Void, Never>?

  /// Rebuild the terminal config from the active theme (or the user's Ghostty config when
  /// `terminalUsesGhosttyConfig` is on) and apply it to every open terminal live.
  /// Called from `ThemeState.apply` and on macOS light/dark flips.
  func refresh(_ config: WalrusConfig, force: Bool = false) {
    refreshTask?.cancel()
    if config.terminalUsesGhosttyConfig {
      refreshTask = Task {
        let c = await Task.detached(priority: .userInitiated) { GhosttyUserConfig.load() }.value
        guard !Task.isCancelled else { return }
        // The app's shortcuts win here: the user's file was written for Ghostty.app's own tabs.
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

  /// Re-read config files (Ghostty config or terminal.conf overrides) and re-apply.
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
      if self.focusWhenReady == name { self.focus(name) }
      // The theme (or Ghostty config) may have changed while this state was being built.
      if let latest = self.currentConfig, latest != config {
        s.controller.updateConfigSource(.generated(latest))
      }
      guard let launch, launch.attachOnly || launch.mcp != nil else { return }
      if !tmux {
        terminalMCP[name] = launch.mcp.map(Tmux.TerminalMCP.launched)
        return
      }
      // The surface starts its command asynchronously. Only publish the
      // report actually found on tmux, even if another window won creation.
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

  /// Forget a session's state (its surface is torn down when no view shows it).
  func remove(_ name: String) {
    pending.removeValue(forKey: name)?.cancel()
    states[name] = nil
    terminalMCP[name] = nil
    commandLabels.removeValue(forKey: name)
    ended.remove(name)
    forgetPrompt(of: name)
  }

  /// The terminal view of session `name` took the keyboard.
  func noteFocused(_ name: String) { lastFocused = name }

  private func configOffMain() async -> String {
    if currentConfig == nil { refresh(AppModel.shared.config) }
    await refreshTask?.value
    return currentConfig ?? ""
  }

  /// Throwaway tmux config folder for isolated snapshot/check runs so they never rewrite the
  /// installed app's `tmux.conf` / `tmux-copy-mode.conf`.
  private static let isolatedConfDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("walrus-tmux-isolated-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)

  nonisolated private static func options(
    name: String, cwd: String, launch: TerminalLaunch?, tmux: Bool, confDir: URL
  ) -> TerminalSurfaceOptions
  {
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

/// An embedded Ghostty terminal attached to a tmux session on the walrus socket.
/// The tmux session outlives the view and the app, so terminals persist.
struct TerminalPane: View {
  let sessionName: String
  let cwd: String
  var makeCommand: (@MainActor () async -> TerminalLaunch)? = nil
  /// False while kept mounted but hidden (e.g. in the hidden terminal panel): stops rendering and
  /// gives up keyboard focus, so a hidden terminal never keeps receiving keystrokes.
  var visible = true
  /// Take keyboard focus when the terminal appears or becomes visible again.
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

  /// Drop first responder if (and only if) this terminal holds it — other panes' terminals
  /// keep theirs.
  static func resignFocus(_ state: TerminalViewState) {
    guard let view = state.attachedPlatformView, let window = view.window,
      window.firstResponder === view
    else { return }
    window.makeFirstResponder(nil)
  }
}
