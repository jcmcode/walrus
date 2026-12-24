import AppKit
import Observation
import SwiftUI
import WalrusCore

/// A thread's "Terminal UI" mode: the agent's own TUI (`claude --resume <id>`, `codex resume <id>`,
/// …) runs in a tmux session on the walrus socket and replaces the transcript + composer in that
/// thread's pane. The mode itself is `ThreadSession.handedOff` (persisted as
/// `ThreadInfo.terminalHandoff`), so it survives relaunch; while it's on, the app's ACP agent stays
/// stopped. Switching back to Chat stops the TUI and reloads the conversation over ACP.
@MainActor
@Observable
final class AgentTUIState {
  static let shared = AgentTUIState()
  /// Threads leaving Terminal UI: the TUI is being stopped before the chat reloads. They already
  /// show the chat (composer disabled) so the switch feels instant.
  fileprivate(set) var returning: Set<UUID> = []
  /// Restored TUI threads whose tmux session has already been checked this run, so switching
  /// back to them mounts the terminal on the first frame without a blank flash.
  fileprivate(set) var reconciled: Set<UUID> = []
  /// When each thread's TUI was started during this app run.
  @ObservationIgnored fileprivate var started: [UUID: Date] = [:]
  /// First message for a thread started directly in Terminal UI, passed to the TUI on launch.
  @ObservationIgnored fileprivate var initialPrompt: [UUID: String] = [:]

  func isReconciled(_ id: UUID) -> Bool {
    started[id] != nil || reconciled.contains(id)
  }
}

@MainActor
enum OpenInTerminal {
  /// A TUI that exits sooner than this after starting probably failed (bad resume id, missing
  /// CLI): keep its pane showing "exited" instead of silently flipping back to chat.
  static let quickExit: TimeInterval = 3

  static func sessionName(_ t: ThreadInfo) -> String {
    Tmux.sessionName("tui-" + t.id.uuidString.lowercased())
  }

  /// The command that starts the agent's TUI on this conversation (fresh when it has none yet).
  nonisolated static func command(
    for t: ThreadInfo, spec: AgentSpec, initialPrompt: String?, claudeHasSession: (String, String) -> Bool
  ) -> String {
    let tui = spec.tuiCommand ?? spec.id
    // `--` keeps a prompt like "- fix the list" from being parsed as an option.
    let separator = endsOptionsBeforePrompt(spec) ? " --" : ""
    let prompt = initialPrompt.map { separator + " " + Shell.quote($0) } ?? ""
    if let id = t.acpSessionID, let r = spec.resumeCommand {
      // Claude never saved an empty chat. Continue on the same id when the TUI first writes it.
      if isClaude(spec), !claudeHasSession(id, t.cwd) {
        return tui + " --session-id " + Shell.quote(id) + prompt
      }
      return r.replacingOccurrences(of: "{id}", with: Shell.quote(id))
    }
    return tui + prompt
  }

  /// Resolve the displayed command and its private bridge flags once, when a terminal launches.
  static func launchCommand(for session: ThreadSession, model: AppModel) async -> TerminalLaunch {
    let thread = session.thread, spec = session.spec
    let name = sessionName(thread)
    if await Task.detached(priority: .userInitiated, operation: { Tmux.available && Tmux.hasSession(name) }).value {
      return TerminalLaunch(label: spec.tuiCommand ?? spec.id, command: "", attachOnly: true)
    }
    if let store = model.projectSkills.store, let project = model.project(for: thread) {
      await store.prepareLaunch(thread, project: project)
    }
    let prompt = AgentTUIState.shared.initialPrompt[thread.id]
    let base = await Task.detached(priority: .userInitiated) {
      command(for: thread, spec: spec, initialPrompt: prompt) { ClaudeSessions.exists(id: $0, cwd: $1) }
    }.value
    var launch = base
    var revision: MCPLaunch?
    if !Task.isCancelled {
      if let host = model.sessionHost {
        launch = (try? await host.tui(base, thread: thread) { revision = $0 }) ?? base
      } else {
        launch = model.subagentCoordinator.tuiLaunchCommand(baseCommand: base, spec: spec, thread: thread) { revision = $0 }
      }
    }
    launch = ACPAgent.trustingWorkspace(tuiCommand: launch)
    // Like chat agents (ACPAgent), the TUI gets the `open` shim and is marked as an agent, so
    // nothing it opens or launches takes the user's focus. Codex rebuilds PATH in a login
    // shell for each command, so its copy is pinned through its own config as well.
    var environment = [LaunchActivation.agentMarker: "1"]
    if let path = await Task.detached(operation: { AgentShims.prepending(to: Shell.environment["PATH"]) }).value {
      environment["PATH"] = path
      if tuiExecutable(spec) == "codex" {
        let space = launch.firstIndex(of: " ") ?? launch.endIndex
        let flags = AgentShims.codexFlags(path: path).map(Shell.quote).joined(separator: " ")
        launch = String(launch[..<space]) + " " + flags + String(launch[space...])
      }
    }
    return TerminalLaunch(label: base, command: launch, environment: environment, mcp: revision ?? MCPLaunch(ids: []))
  }

  /// Agents whose TUI takes a first prompt as a positional argument.
  static func acceptsInitialPrompt(_ spec: AgentSpec) -> Bool {
    ["claude", "codex", "grok", "cursor-agent", "agent"].contains(tuiExecutable(spec))
  }

  /// TUIs checked to accept `--` before the positional prompt.
  nonisolated static func endsOptionsBeforePrompt(_ spec: AgentSpec) -> Bool {
    ["grok", "cursor-agent", "agent"].contains(tuiExecutable(spec))
  }

  private nonisolated static func tuiExecutable(_ spec: AgentSpec) -> String {
    let cmd = (spec.tuiCommand ?? spec.id).split(separator: " ").first.map(String.init) ?? ""
    return (cmd as NSString).lastPathComponent
  }

  /// Prepare a brand-new thread to open straight into its agent's TUI (before any view shows it).
  /// Claude gets a fresh conversation id up front (`claude --session-id`), so switching to chat
  /// later loads the same conversation.
  static func startInTerminalUI(_ t: inout ThreadInfo, spec: AgentSpec, prompt: String) {
    t.terminalHandoff = true
    if isClaude(spec) { t.acpSessionID = UUID().uuidString.lowercased() }
    AgentTUIState.shared.started[t.id] = Date()
    let p = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    if !p.isEmpty, acceptsInitialPrompt(spec) { AgentTUIState.shared.initialPrompt[t.id] = p }
  }

  /// The thread's TUI was stopped after it launched: a remount must not send its first prompt
  /// a second time.
  static func forgetInitialPrompt(_ id: UUID) { AgentTUIState.shared.initialPrompt[id] = nil }

  /// The thread's folder went away with its TUI: a later start resumes the conversation and
  /// must not send the first prompt a second time, and the stopped TUI is neither "just
  /// started" nor already checked. Call only once the folder is really gone: a removal that
  /// was refused keeps all of it.
  static func forgetTUIState(_ id: UUID) {
    let state = AgentTUIState.shared
    state.initialPrompt[id] = nil
    state.started[id] = nil
    state.reconciled.remove(id)
  }

  /// True when the pane should show the TUI (not while it's handing back to chat).
  static func isTerminalUI(_ session: ThreadSession) -> Bool {
    session.handedOff && !session.thread.isRemote && !AgentTUIState.shared.returning.contains(session.thread.id)
  }

  static func canSwitch(_ session: ThreadSession, model: AppModel) -> Bool {
    !session.thread.archived && !model.isRemote(session.thread) && model.unavailableAgentMessage(for: session.thread) == nil
      && !AgentTUIState.shared.returning.contains(session.thread.id)
  }

  /// Switch the thread's pane to the agent's own TUI, continuing this conversation. Focuses the
  /// TUI if it's already showing.
  static func open(session: ThreadSession, model: AppModel) {
    let t = session.thread
    let name = sessionName(t)
    if session.handedOff {
      TerminalCache.shared.states[name]?.requestFocus()
      return
    }
    // The agent's own TUI would resume the new session without the earlier conversation:
    // the handoff only travels with a chat message (`AgentHandoff`).
    guard canSwitch(session, model: model), session.thread.pendingAgentHandoff == nil else { return }
    // A TUI that ended earlier left a dead surface behind: start over.
    if TerminalCache.shared.ended.contains(name) { TerminalCache.shared.remove(name) }
    AgentTUIState.shared.started[t.id] = Date()
    session.handedOff = true  // stops the ACP agent; the pane swaps to AgentTUIView
  }

  /// Leave the TUI: stop its tmux session and reload the conversation in the app's agent.
  static func resumeHere(session: ThreadSession, model: AppModel) {
    let state = AgentTUIState.shared
    let id = session.thread.id
    guard session.handedOff, state.returning.insert(id).inserted else { return }
    let name = sessionName(session.thread)
    let startedAt = state.started.removeValue(forKey: id)
    state.reconciled.remove(id)
    state.initialPrompt[id] = nil
    if let s = TerminalCache.shared.states[name] { TerminalPane.resignFocus(s) }
    TerminalCache.shared.remove(name)
    let needsID = session.thread.acpSessionID == nil && isClaude(session.spec)
    let cwd = session.thread.cwd
    let taken = Set(model.threads.compactMap(\.acpSessionID))
    Task {
      // Let the TUI exit before the app's agent reloads the conversation.
      let adopted = await Task.detached { () -> String? in
        Tmux.kill(name)
        guard needsID, let since = startedAt else { return nil }
        return ClaudeSessions.newest(cwd: cwd, since: since, excluding: taken)
      }.value
      state.returning.remove(id)
      guard session.handedOff else { return }
      // A TUI started on a brand-new thread created its own conversation: keep it.
      if let adopted, session.thread.acpSessionID == nil {
        session.updateThread { $0.acpSessionID = adopted }
      }
      session.resumeHere()
      if model.existingSession(id) === session && canSwitch(session, model: model) {
        session.connect()
      }
    }
  }

  static func setTerminalUI(_ on: Bool, session: ThreadSession, model: AppModel) {
    TranscriptCommands.shared.userActed(goingTo: session.thread.id)
    if on { open(session: session, model: model) } else { resumeHere(session: session, model: model) }
  }

  static func toggle(session: ThreadSession, model: AppModel) {
    setTerminalUI(!session.handedOff, session: session, model: model)
  }

  /// Menu / palette entry point: acts on the selected pane's thread at call time.
  static func toggleSelected(model: AppModel) {
    guard let t = model.selectedThread else { return }
    if let s = model.existingSession(t.id) { return toggle(session: s, model: model) }
    Task { if let s = await model.loadSession(for: t) { toggle(session: s, model: model) } }
  }

  /// The TUI process exited (e.g. `/exit`): go back to chat, unless it died right away.
  static func tuiEnded(session: ThreadSession, model: AppModel) {
    guard session.handedOff else { return }
    if let started = AgentTUIState.shared.started[session.thread.id],
      Date().timeIntervalSince(started) < quickExit
    {
      return  // AgentTUIView shows "exited" with Restart / Back to Chat
    }
    resumeHere(session: session, model: model)
  }

  static func restart(session: ThreadSession) {
    let name = sessionName(session.thread)
    AgentTUIState.shared.started[session.thread.id] = Date()
    AgentTUIState.shared.initialPrompt[session.thread.id] = nil
    TerminalCache.shared.remove(name)
  }

  /// A thread restored in Terminal UI mode: a TUI whose process already exited (dead pane) is
  /// cleared so it starts fresh; if there's also no conversation id it would only start an
  /// unrelated fresh TUI, so put the thread back in chat instead.
  static func reconcile(session: ThreadSession, model: AppModel) async {
    let t = session.thread
    let state = AgentTUIState.shared
    guard !state.isReconciled(t.id) else { return }
    guard session.handedOff else {
      state.reconciled.insert(t.id)
      return
    }
    let name = sessionName(t)
    let alive = await Task.detached { () -> Bool? in
      guard Tmux.available else { return nil }
      guard Tmux.hasSession(name) else { return false }
      if Tmux.isDead(name) { Tmux.kill(name); return false }
      return true
    }.value
    guard !Task.isCancelled, session.handedOff, !state.isReconciled(t.id) else { return }
    state.reconciled.insert(t.id)
    // The view only mounts the terminal after this returns, so a cleared session simply starts
    // fresh; one without a conversation id goes back to chat instead.
    if alive == false, t.acpSessionID == nil { resumeHere(session: session, model: model) }
  }

  private nonisolated static func isClaude(_ spec: AgentSpec) -> Bool {
    tuiExecutable(spec) == "claude"
  }
}

/// "Chat | Terminal UI" segmented switch for one thread. Reusable (pane chrome, top bar).
struct ThreadModeSwitch: View {
  @Environment(AppModel.self) private var model
  let session: ThreadSession

  var body: some View {
    let tui = session.handedOff
    let awaitingHandoff = !tui && session.thread.pendingAgentHandoff != nil
    let enabled = OpenInTerminal.canSwitch(session, model: model) && !awaitingHandoff
    HStack(spacing: 1) {
      segment("Chat", symbol: "bubble.left", active: !tui) {
        OpenInTerminal.setTerminalUI(false, session: session, model: model)
      }
      // Not the "terminal" glyph: that is the top bar's terminal beside the chat (⌘T), a
      // different thing. This is the agent's own app running in place of the chat.
      segment(
        "Terminal UI", symbol: "text.and.command.macwindow", help: "Agent's own terminal UI (⇧⌘T)", active: tui
      ) {
        OpenInTerminal.setTerminalUI(true, session: session, model: model)
      }
    }
    .padding(2)
    .outlined(Theme.panel, radius: Theme.radius)
    .disabled(!enabled)
    .opacity(enabled ? 1 : 0.55)
    .help(
      awaitingHandoff
        ? "Send a chat message first: it carries the conversation to \(session.spec.name)."
        : tui
        ? "Back to Walrus chat (⇧⌘T)"
        : "Switch to \(session.spec.name)'s own terminal UI — plugins, settings, everything (⇧⌘T)")
  }

  private func segment(
    _ title: String, symbol: String, help: String? = nil, active: Bool, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 11, weight: active ? .semibold : .regular))
        .foregroundStyle(active ? Theme.text : Theme.textMuted)
        .frame(width: 26, height: 20)
      .background(active ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 5))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help ?? title)
    .accessibilityLabel(title)
    .accessibilityAddTraits(active ? .isSelected : [])
  }
}

/// The pane content in Terminal UI mode: a slim header (agent, command, mode switch) over the
/// agent's TUI in an embedded Ghostty terminal.
struct AgentTUIView: View {
  @Environment(AppModel.self) private var model
  let session: ThreadSession
  /// Snapshot override: render the chrome without a live terminal.
  var preview = false

  private var cache: TerminalCache { .shared }

  var body: some View {
    let t = session.thread
    let name = OpenInTerminal.sessionName(t)
    let ended = cache.ended.contains(name)
    let reconciled = AgentTUIState.shared.isReconciled(t.id)
    let label = cache.commandLabels[name] ?? (preview
      ? OpenInTerminal.command(for: t, spec: session.spec, initialPrompt: nil, claudeHasSession: { _, _ in false })
      : session.spec.tuiCommand ?? session.spec.id)
    VStack(spacing: 0) {
      HStack(spacing: 7) {
        AgentLogo(agent: session.spec.id, size: 12)
        Text("\(session.spec.name) terminal UI")
          .font(Theme.ui(12, .medium))
          .foregroundStyle(Theme.text)
          .lineLimit(1)
        Text(label)
          .font(Theme.mono(10.5))
          .foregroundStyle(Theme.textFaint)
          .lineLimit(1).truncationMode(.middle)
        Spacer(minLength: 8)
        SubagentButton(session: session)
        ThreadModeSwitch(session: session)
      }
      .padding(.leading, 12).padding(.trailing, 10)
      .frame(height: 36)
      .background(Theme.sidebar)
      Hairline()
      if preview || !reconciled {
        Theme.bg
      } else if ended {
        VStack(spacing: 10) {
          Image(systemName: "terminal").font(.system(size: 20, weight: .light))
            .foregroundStyle(Theme.textMuted)
          Text("\(session.spec.name) exited")
            .font(Theme.ui(13, .medium)).foregroundStyle(Theme.text)
          Text(label)
            .font(Theme.mono(11)).foregroundStyle(Theme.textMuted)
          HStack(spacing: 8) {
            Button("Restart") { OpenInTerminal.restart(session: session) }
            Button("Back to Chat") { OpenInTerminal.resumeHere(session: session, model: model) }
              .keyboardShortcut(.defaultAction)
          }
          .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        TerminalPane(
          sessionName: name, cwd: t.cwd,
          makeCommand: { await OpenInTerminal.launchCommand(for: session, model: model) },
          focusOnShow: true)
      }
    }
    .background(Theme.bg)
    .onChange(of: ended, initial: true) { _, e in
      if e && !preview { OpenInTerminal.tuiEnded(session: session, model: model) }
    }
    .task(id: t.id) {
      if !preview { await OpenInTerminal.reconcile(session: session, model: model) }
    }
  }
}
