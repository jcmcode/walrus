import AppKit
import Observation
import SwiftUI
import WalrusCore

/// "Terminal UI" mode: the agent's own TUI runs in a tmux session in place of the chat. The mode is
/// `ThreadSession.handedOff` (persisted as `ThreadInfo.terminalHandoff`); meanwhile the app's ACP
/// agent stays stopped. Switching back stops the TUI and reloads the conversation over ACP.
@MainActor
@Observable
final class AgentTUIState {
  static let shared = AgentTUIState()
  /// The TUI is still stopping; the chat already shows (composer disabled) so it feels instant.
  fileprivate(set) var returning: Set<UUID> = []
  /// Restored TUIs already checked this run: switching back mounts without a blank flash.
  fileprivate(set) var reconciled: Set<UUID> = []
  /// This run only.
  @ObservationIgnored fileprivate var started: [UUID: Date] = [:]
  /// First message for a thread started directly in Terminal UI, passed to the TUI on launch.
  @ObservationIgnored fileprivate var initialPrompt: [UUID: String] = [:]

  func isReconciled(_ id: UUID) -> Bool {
    started[id] != nil || reconciled.contains(id)
  }
}

@MainActor
enum OpenInTerminal {
  /// An earlier exit probably means a failure: keep showing "exited", don't flip back to chat.
  static let quickExit: TimeInterval = 3

  static func sessionName(_ t: ThreadInfo) -> String {
    Tmux.sessionName("tui-" + t.id.uuidString.lowercased())
  }

  /// Resumes this conversation, or starts fresh when it has none yet.
  nonisolated static func command(
    for t: ThreadInfo, spec: AgentSpec, initialPrompt: String?, claudeHasSession: (String, String) -> Bool
  ) -> String {
    let tui = spec.tuiCommand ?? spec.id
    // `--` keeps a prompt like "- fix the list" from being parsed as an option.
    let separator = endsOptionsBeforePrompt(spec) ? " --" : ""
    let prompt = initialPrompt.map { separator + " " + Shell.quote($0) } ?? ""
    if let id = t.acpSessionID, let r = spec.resumeCommand {
      // Claude never saved an empty chat: continue on the same id once the TUI first writes it.
      if isClaude(spec), !claudeHasSession(id, t.cwd) {
        return tui + " --session-id " + Shell.quote(id) + prompt
      }
      return r.replacingOccurrences(of: "{id}", with: Shell.quote(id))
    }
    return tui + prompt
  }

  /// Resolves the displayed command and its private bridge flags once, when a terminal launches.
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
    // nothing it launches takes the user's focus. Codex rebuilds PATH in a login shell for each
    // command, so its copy is also pinned through its own config.
    var environment = [LaunchActivation.agentMarker: "1"]
    if let path = await Task.detached(operation: { AgentShims.prepending(to: Shell.environment["PATH"]) }).value {
      environment["PATH"] = path
      if tuiExecutable(spec) == "codex" {
        let flags = AgentShims.codexFlags(path: path).map(Shell.quote).joined(separator: " ")
        launch = CommandLine.inserting(flags, afterFirstWordOf: launch)
      }
    }
    return TerminalLaunch(label: base, command: launch, environment: environment, mcp: revision ?? MCPLaunch(ids: []))
  }

  static func acceptsInitialPrompt(_ spec: AgentSpec) -> Bool {
    ["claude", "codex", "grok", "cursor-agent", "agent"].contains(tuiExecutable(spec))
  }

  /// TUIs checked to accept `--` before the positional prompt.
  nonisolated static func endsOptionsBeforePrompt(_ spec: AgentSpec) -> Bool {
    ["grok", "cursor-agent", "agent"].contains(tuiExecutable(spec))
  }

  private nonisolated static func tuiExecutable(_ spec: AgentSpec) -> String {
    let cmd = CommandLine.split(spec.tuiCommand ?? spec.id).first ?? ""
    return (cmd as NSString).lastPathComponent
  }

  /// Before any view shows it. Claude gets a conversation id up front (`claude --session-id`), so
  /// switching to chat later loads the same conversation.
  static func startInTerminalUI(_ t: inout ThreadInfo, spec: AgentSpec, prompt: String) {
    t.terminalHandoff = true
    if isClaude(spec) { t.acpSessionID = UUID().uuidString.lowercased() }
    AgentTUIState.shared.started[t.id] = Date()
    let p = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    if !p.isEmpty, acceptsInitialPrompt(spec) { AgentTUIState.shared.initialPrompt[t.id] = p }
  }

  /// The TUI was stopped after it launched: a remount must not send its first prompt again.
  static func forgetInitialPrompt(_ id: UUID) { AgentTUIState.shared.initialPrompt[id] = nil }

  /// The thread's folder went away with its TUI: a later start resumes the conversation, must not
  /// send the first prompt again, and counts neither as "just started" nor as already checked. Call
  /// only once the folder is really gone: a refused removal keeps all of it.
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

  /// Continues this conversation in the agent's own TUI, or focuses it if already showing.
  static func open(session: ThreadSession, model: AppModel) {
    let t = session.thread
    let name = sessionName(t)
    if session.handedOff {
      model.focusPaneTerminal(name, in: t.id)
      return
    }
    // A pending handoff only travels with a chat message (`AgentHandoff`); the TUI would miss it.
    guard canSwitch(session, model: model), session.thread.pendingAgentHandoff == nil else { return }
    // A TUI that ended earlier left a dead surface behind.
    if TerminalCache.shared.ended.contains(name) { TerminalCache.shared.remove(name) }
    AgentTUIState.shared.started[t.id] = Date()
    session.handedOff = true  // stops the ACP agent; the pane swaps to AgentTUIView
  }

  /// Stops the TUI's tmux session and reloads the conversation in the app's agent.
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

  /// Archiving stops the agent in either mode. The thread stays in Terminal UI, so restoring it
  /// resumes the conversation there. Only this thread's own agent session ends, never a terminal
  /// beside it.
  static func stopForArchive(_ thread: ThreadInfo, model: AppModel) {
    let state = AgentTUIState.shared
    let id = thread.id
    guard thread.terminalHandoff == true, !thread.isRemote, !Snapshots.isIsolatedRun,
      // Until the TUI has gone a restored chat must not mount it, or this would end the new one.
      state.returning.insert(id).inserted
    else { return }
    let name = sessionName(thread)
    let spec = model.config.agent(thread.agent)
    let since = state.started[id].flatMap { date in spec.map(isClaude) == true ? date : nil }
    let taken = Set(model.threads.compactMap(\.acpSessionID))
    let known = thread.acpSessionID, resumes = spec?.resumeCommand != nil
    // One still waiting to launch keeps its first prompt for when it is restored.
    let launched = TerminalCache.shared.states[name] != nil || TerminalCache.shared.ended.contains(name)
    // The surface first, so its end doesn't read as leaving Terminal UI. It only detaches.
    TerminalCache.shared.remove(name)
    if launched { state.initialPrompt[id] = nil }
    Task {
      let conversation = await Task.detached { () -> String? in
        guard resumes, let conversation = known
          ?? since.flatMap({ ClaudeSessions.newest(cwd: thread.cwd, since: $0, excluding: taken) })
        else { return nil }
        Tmux.kill(name)
        return conversation
      }.value
      state.returning.remove(id)
      // The conversation isn't known, or its agent can't resume one: ending the TUI would lose it.
      guard let conversation else { return }
      state.started[id] = nil
      state.reconciled.remove(id)
      if known == nil { model.updateThread(id) { if $0.acpSessionID == nil { $0.acpSessionID = conversation } } }
    }
  }

  static func setTerminalUI(_ on: Bool, session: ThreadSession, model: AppModel) {
    TranscriptCommands.shared.userActed(goingTo: session.thread.id)
    if on { open(session: session, model: model) } else { resumeHere(session: session, model: model) }
  }

  static func toggle(session: ThreadSession, model: AppModel) {
    setTerminalUI(!session.handedOff, session: session, model: model)
  }

  /// Acts on the active visible pane's thread at call time.
  static func toggleSelected(model: AppModel) {
    guard let t = model.shortcutChat else { return }
    if let s = model.existingSession(t.id) { return toggle(session: s, model: model) }
    Task {
      guard let session = await model.loadSession(for: t), model.shortcutChat?.id == t.id else { return }
      toggle(session: session, model: model)
    }
  }

  /// The TUI exited (e.g. `/exit`): go back to chat, unless it died right away.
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

  /// A restored TUI that already exited (dead pane) is cleared so it starts fresh. Without a
  /// conversation id that would be unrelated, so the thread goes back to chat.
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
    // The view mounts the terminal only after this returns.
    if alive == false, t.acpSessionID == nil { resumeHere(session: session, model: model) }
  }

  private nonisolated static func isClaude(_ spec: AgentSpec) -> Bool {
    tuiExecutable(spec) == "claude"
  }
}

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
      // Not the "terminal" glyph: that is the top bar's terminal beside the chat (⌘T).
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

/// A slim header over the agent's TUI in an embedded Ghostty terminal.
struct AgentTUIView: View {
  @Environment(AppModel.self) private var model
  let session: ThreadSession
  /// For snapshots: render the chrome without a live terminal.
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
            // A default Return here would also fire from another pane while this one is hidden.
            Button("Back to Chat") { OpenInTerminal.resumeHere(session: session, model: model) }
          }
          .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        TerminalPane(
          sessionName: name, cwd: t.cwd,
          makeCommand: { await OpenInTerminal.launchCommand(for: session, model: model) },
          focusOnShow: { model.shouldFocusTerminalOnShow(in: t.id) })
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
