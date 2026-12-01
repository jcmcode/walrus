import GhosttyTerminal
import Observation
import SwiftUI
import WalrusCore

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
  @ObservationIgnored private var pending: [String: UUID] = [:]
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
        self.install(c, force: force)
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
  func prepare(name: String, cwd: String, command: String?) {
    guard states[name] == nil, pending[name] == nil else { return }
    let request = UUID()
    pending[name] = request
    ended.remove(name)
    Task {
      let options = await Task.detached(priority: .userInitiated) {
        Self.options(name: name, cwd: cwd, command: command)
      }.value
      let config = await self.configOffMain()
      guard self.pending[name] == request else { return }  // removed or restarted meanwhile
      self.pending[name] = nil
      let s = TerminalViewState(configSource: .generated(config), theme: TerminalTheme())
      s.configuration = options
      s.onClose = { [weak self, weak s] _ in
        Task { @MainActor in
          guard let self, let s, self.states[name] === s else { return }
          self.states[name] = nil
          self.ended.insert(name)
        }
      }
      self.states[name] = s
      // The theme (or Ghostty config) may have changed while this state was being built.
      if let latest = self.currentConfig, latest != config {
        s.controller.updateConfigSource(.generated(latest))
      }
    }
  }

  /// Forget a session's state (its surface is torn down when no view shows it).
  func remove(_ name: String) {
    states[name] = nil
    pending[name] = nil
    ended.remove(name)
  }

  private func configOffMain() async -> String {
    if currentConfig == nil { refresh(AppModel.shared.config) }
    await refreshTask?.value
    return currentConfig ?? ""
  }

  nonisolated private static func options(name: String, cwd: String, command: String?)
    -> TerminalSurfaceOptions
  {
    let cmd: String
    if Tmux.available {
      cmd = Tmux.attachCommand(name: name, cwd: cwd, command: command)
    } else {
      cmd = command ?? (ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh") + " -l"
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
  var command: String? = nil
  /// False while kept mounted but hidden (e.g. the collapsed drawer): stops rendering and
  /// gives up keyboard focus, so a hidden terminal never keeps receiving keystrokes.
  var visible = true
  /// Take keyboard focus when the terminal appears or becomes visible again.
  var focusOnShow = false

  private var cache: TerminalCache { .shared }

  var body: some View {
    Group {
      if let state = cache.states[sessionName] {
        TerminalSurfaceView(context: state)
          .onAppear {
            state.isSurfaceVisible = visible
            if visible && focusOnShow { state.requestFocus() }
          }
          .onChange(of: visible) { _, v in
            state.isSurfaceVisible = v
            if !v {
              Self.resignFocus(state)
            } else if focusOnShow {
              state.requestFocus()
            }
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
    cache.prepare(name: sessionName, cwd: cwd, command: command)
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
