import SwiftUI
import WalrusCore

/// The optional unified chat: the new-chat composer, a running thread in the unified layout
/// (agent-and-model menu, subagent widget) beside the same thread in the classic layout, and
/// headless checks of how New Thread is routed. Prints `PASS` / `FAIL` lines.
@MainActor
enum UnifiedChatSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let model = Snapshots.scratchModel("snap")
    // Seed built-in agents so the snapshots never depend on the user's local config.
    let defaults = WalrusConfig()
    var cfg = model.config
    cfg.agents = defaults.agents
    cfg.defaultAgent = defaults.defaultAgent
    cfg.unifiedByDefault = true
    cfg.unifiedWorktreeByDefault = true
    model.config = cfg
    model.previewInstalledAgents(Set(cfg.agents.map(\.id)))

    let project = Project(name: "walrus", path: "/Users/dev/Projects/walrus")
    let other = Project(name: "agent-sdk", path: "/Users/dev/Projects/agent-sdk")
    model.projects = [project, other]

    let onOff = [SessionChoice(id: "off", name: "Off"), SessionChoice(id: "on", name: "On")]
    let claudeSettings = [
      SessionSetting(id: "fast", name: "Fast mode", current: "off", choices: onOff, category: "speed"),
      SessionSetting(id: "ultracode", name: "Ultracode", current: "off", choices: onOff, category: "model_config"),
    ]
    let offers = [
      AgentOffer(
        id: "claude", name: "Claude",
        models: [SessionChoice(id: "opus", name: "Opus 4.7"), SessionChoice(id: "sonnet", name: "Sonnet 4.6")],
        effortsByModel: ["opus": ["low", "medium", "high", "max"], "sonnet": ["low", "high"]],
        modes: [SessionChoice(id: "default", name: "Ask"), SessionChoice(id: "auto", name: "Auto"),
                SessionChoice(id: "plan", name: "Plan")],
        settingsByModel: ["opus": claudeSettings, "sonnet": []], startModel: "opus"),
      AgentOffer(
        id: "codex", name: "Codex",
        models: [SessionChoice(id: "gpt-5.5", name: "GPT-5.5")], effortsByModel: ["gpt-5.5": ["low", "medium", "high"]],
        modes: [SessionChoice(id: "agent", name: "Approve for me"), SessionChoice(id: "read-only", name: "Read Only")],
        settingsByModel: ["gpt-5.5": [
          SessionSetting(id: "fast-mode", name: "Fast mode", current: "off", choices: onOff, category: "speed"),
          SessionSetting(
            id: "collaboration_mode", name: "Collaboration mode", current: "default",
            choices: [SessionChoice(id: "default", name: "Default"), SessionChoice(id: "plan", name: "Plan")],
            category: "collaboration_mode"),
        ]]),
      AgentOffer(
        id: "cursor", name: "Cursor", models: [SessionChoice(id: "grok-4.7", name: "Grok 4.7")],
        effortsByModel: ["grok-4.7": ["low", "medium", "high"]],
        modes: [SessionChoice(id: "agent", name: "Agent"), SessionChoice(id: "plan", name: "Plan")],
        settingsByModel: ["grok-4.7": [
          SessionSetting(
            id: "context", name: "Context", current: "256k",
            choices: [SessionChoice(id: "256k", name: "256K"), SessionChoice(id: "500k", name: "500K")],
            category: "model_config"),
          SessionSetting(
            id: "fast", name: "Fast", current: "true",
            choices: [SessionChoice(id: "false", name: "Off"), SessionChoice(id: "true", name: "Fast")],
            category: "model_config"),
        ]]),
    ]

    let pr = Snapshots.Renderer(dir: r.dir, model: model)
    // A git project: the new chat starts in a new worktree (Settings' default).
    pr.shot("unified-new-chat", CGSize(width: 1100, height: 720), settle: 0.3) {
      NewChatView(project: project, previewOffers: offers, previewIsRepository: true)
    }
    model.previewHostStopped(true)
    pr.shot("unified-new-chat-host-stopped", CGSize(width: 1100, height: 520), settle: 0.3) {
      NewChatView(project: project, previewOffers: offers, previewIsRepository: true)
    }
    model.previewHostStopped(false)
    pr.shot("unified-new-chat-base-picker", CGSize(width: 1100, height: 520), settle: 0.3) {
      NewChatView(
        project: project, previewOffers: offers, previewIsRepository: true,
        previewBaseBranches: ["main", "develop", "origin/main"], previewCurrentBranch: "main")
    }
    pr.shot("unified-new-chat-draft", CGSize(width: 760, height: 560), settle: 0.3) {
      NewChatView(
        project: project, previewOffers: offers,
        previewText: "Add a --verbose flag to the CLI and cover it with a test.\nKeep the help text in sync.")
    }
    model.previewFiles(["Sources/App.swift", "Sources/AppModel.swift"], in: project.path)
    pr.shot("unified-new-chat-mention", CGSize(width: 760, height: 640), settle: 0.5) {
      NewChatView(project: project, previewOffers: offers, previewText: "Check @App", previewIsRepository: true)
    }
    model.newChatDrafts.removeAll()
    // Ultracode picked before the first message, and the same row where it has to collapse.
    // Seeded as the project's last picks, which is how a new chat opens with it on.
    model.rememberLaunch(
      ThreadLaunchOptions(model: "opus", effort: "high", settings: ["ultracode": "on"]), agent: "claude", in: project.id)
    for width in [1100.0, 600, 480] {
      pr.shot("unified-new-chat-settings-\(Int(width))", CGSize(width: width, height: 520), settle: 0.3) {
        NewChatView(project: model.projects[0], previewOffers: offers, previewIsRepository: true)
      }
    }
    pr.shot("unified-agent-session-settings", CGSize(width: 490, height: 620), settle: 0.3) {
      NewThreadSheet(project: model.projects[0], previewOffers: offers)
    }
    model.rememberLaunch(.init(), agent: "claude", in: project.id)
    // Each agent brings its own settings, and one not heard from yet says it is being asked.
    for agent in ["codex", "cursor", "agy"] {
      if agent == "agy" { model.agentOptionLookups = [agent] }
      pr.shot("unified-new-chat-agent-\(agent)", CGSize(width: 900, height: 420), settle: 0.3) {
        NewChatView(project: project, previewOffers: offers, previewAgent: agent, previewIsRepository: true)
      }
    }
    model.agentOptionLookups = []
    // The same agent on each model: Opus has both chips, Sonnet none.
    for id in ["opus", "sonnet"] {
      model.rememberLaunch(ThreadLaunchOptions(model: id), agent: "claude", in: project.id)
      pr.shot("unified-new-chat-model-\(id)", CGSize(width: 900, height: 420), settle: 0.3) {
        NewChatView(project: model.projects[0], previewOffers: offers, previewAgent: "claude", previewIsRepository: true)
      }
    }
    model.rememberLaunch(.init(), agent: "claude", in: project.id)
    // Clear the preview draft NewChatView wrote to `newChatDrafts` so later shots start clean.
    model.newChatDrafts.removeAll()
    model.newChatAttachments.removeAll()

    // A running Claude thread with native subagents and a Codex subagent of its own.
    let thread = ThreadInfo(
      projectID: project.id, agent: "claude", title: "Audit the parser", cwd: project.path, branch: "main")
    var child = ThreadInfo(
      projectID: project.id, agent: "codex", title: "Benchmark the parser", cwd: project.path, branch: "main")
    child.parentThreadID = thread.id
    child.subagentDepth = 1
    // An agent session beside it: each thread keeps its own kind.
    let agentSession = ThreadInfo(
      projectID: project.id, agent: "codex", title: "Fix the flaky upload test", cwd: project.path, branch: "main")
    model.threads = [thread, child, agentSession]
    model.setUnified(thread, true)
    model.setUnified(child, true)  // refused: a subagent stays an agent session
    let session = model.session(for: thread, cachedItems: [])
    session.items = [ChatItem(kind: .user, text: "Audit the argument parser for unknown-flag handling.")]
      + SubagentSnapshots.demoItems()
    session.commands = [SessionChoice(id: "review", name: "review")]
    let newChat = NewChatView(project: project, previewOffers: offers, previewText: "See @App then test",
      previewAgent: "claude", previewIsRepository: true)
    let (window, host) = Snapshots.mount(newChat, model, size: CGSize(width: 760, height: 620))
    Snapshots.spin(0.3)
    if let editor = host.firstDescendant(of: ComposerNSTextView.self) {
      func accept() {
        Snapshots.spin(0.3)
        if let key = Snapshots.keyDown("\t", code: 48, in: window) { editor.keyDown(with: key) }
        Snapshots.spin(0.15)
      }
      editor.setSelectedRange(NSRange(location: 8, length: 0))
      accept()
      check(editor.string == "See @Sources/App.swift then test", "new chat completes a file at the caret")
      editor.selectAll(nil)
      editor.insertText("/rev", replacementRange: editor.selectedRange())
      accept()
      check(editor.string == "/review ", "new chat reuses commands already advertised in this folder")
      func arrow(_ code: UInt16) {
        if let key = Snapshots.keyDown(code: code, .command, in: window) { editor.keyDown(with: key) }
        Snapshots.spin(0.15)
      }
      editor.selectAll(nil)
      editor.insertText("my idea", replacementRange: editor.selectedRange())
      Snapshots.spin(0.15)
      arrow(126)
      check(editor.string.hasPrefix("Audit the CLI parser") && model.newChatDrafts[project.id] == "my idea",
        "⌘↑ in a new chat recalls the project's prompts and keeps the draft")
      arrow(125)
      check(editor.string == "my idea", "⌘↓ in a new chat gives the draft back")
      arrow(126)
      checkFailedSend(model, project: project, recalled: editor.string)
    } else { check(false, "new chat editor mounted") }
    let typed = "Also cover the help text"
    model.newChatDrafts[project.id] = typed
    model.newChatAttachments[other.id] = [Attachment(kind: .file, path: "/tmp/walrus-snap-notes.txt")]
    let saved = model.draftStore.loadNewChats(keeping: nil)
    check(saved[project.id]?.text == typed && saved[other.id]?.attachments.count == 1,
      "a new chat's unsent message and files are saved")
    window.close()
    model.newChatDrafts.removeAll()
    model.newChatAttachments.removeAll()
    check(model.draftStore.loadNewChats(keeping: nil).isEmpty, "a cleared new chat leaves nothing saved")
    session.status = .working
    session.models = offers[0].models
    session.currentModel = "opus"
    session.modes = offers[0].modes
    session.currentMode = "auto"
    session.settings = [
      SessionSetting(
        id: "effort", name: "Effort", current: "high",
        choices: [SessionChoice(id: "low", name: "Low"), SessionChoice(id: "high", name: "High")],
        category: "thought_level")
    ]
    session.contextUsed = 64_000
    session.contextSize = 200_000
    model.session(for: child, cachedItems: []).status = .working

    pr.shot("unified-thread", CGSize(width: 1000, height: 720), settle: 0.4) {
      ThreadView(session: session, fitsSubagents: true)
    }

    for width in [380.0, 520.0] {
      pr.shot("unified-composer-\(Int(width))", CGSize(width: width, height: 150), settle: 0.3) {
        VStack { Spacer(); ComposerView(session: session, unified: true) }
      }
    }
    // A running Codex chat with its settings: Fast mode stays in view as the row narrows.
    let settled = session.settings
    session.settings = settled + (offers[1].settingsByModel["gpt-5.5"] ?? [])
    for width in [640.0, 900] {
      pr.shot("unified-composer-settings-\(Int(width))", CGSize(width: width, height: 150), settle: 0.3) {
        VStack { Spacer(); ComposerView(session: session, unified: true) }
      }
    }
    session.settings = settled
    pr.shot("unified-new-chat-narrow", CGSize(width: 520, height: 520), settle: 0.3) {
      NewChatView(project: project, previewOffers: offers)
    }

    let empty = ThreadInfo(projectID: project.id, agent: "codex", title: "New thread", cwd: project.path)
    model.threads.append(empty)
    model.setUnified(empty, true)
    let emptySession = model.session(for: empty, cachedItems: [])
    emptySession.models = offers[1].models
    emptySession.currentModel = "gpt-5.5"
    pr.shot("unified-thread-empty", CGSize(width: 900, height: 620), settle: 0.3) {
      ThreadView(session: emptySession)
    }

    // The chat's logo follows the app icon setting: a mascot glyph on the Ocean palette
    // here, in the new chat's header, an empty chat and the sidebar's chat logos.
    let savedIcon = model.config.appIcon
    var icon = savedIcon
    icon.glyph = AppIconGlyph.all.first { if case .mascot = $0 { return true } else { return false } }?.id ?? "classic-solid"
    icon.palette = "ocean"
    var withIcon = model.config
    withIcon.appIcon = icon
    model.config = withIcon
    pr.shot("unified-custom-icon", CGSize(width: 900, height: 560), settle: 0.3) {
      HStack(spacing: 0) {
        VStack(alignment: .leading, spacing: 14) {
          ForEach([thread, empty, agentSession]) { t in
            HStack(spacing: 8) {
              ChatLogo(thread: t, size: 15)
              Text(t.title).font(Theme.ui(12)).foregroundStyle(Theme.text)
            }
          }
          HStack(spacing: 8) {
            ChatLogo(thread: child, size: 15)
            Text("\(child.title) (subagent keeps its agent)").font(Theme.ui(12)).foregroundStyle(Theme.textDim)
          }
          Spacer()
        }
        .padding(16).frame(width: 260, alignment: .leading)
        NewChatView(project: project, previewOffers: offers)
      }
    }
    withIcon.appIcon = savedIcon
    model.config = withIcon

    // The same thread turned back into an agent session: the classic layout, untouched.
    model.setUnified(thread, false)
    pr.shot("unified-off-thread", CGSize(width: 1000, height: 720), settle: 0.4) {
      ThreadView(session: session, fitsSubagents: true)
    }
    model.setUnified(thread, true)

    checkRouting(model, project: project, other: other, thread: thread)
    checkLateDrops()
  }

  /// Finish staging only after navigation, like a slow provider. Retain its callback,
  /// not the old window, and type in the reopened page before each completion.
  private static func checkLateDrops() {
    let root = Snapshots.tempDirectory("new-chat-drop")
    let model = Snapshots.scratchModel(in: root)
    let source = Project(name: "Source", path: root.path)
    let target = Project(name: "Destination", path: root.appendingPathComponent("other").path)
    let thread = ThreadInfo(projectID: source.id, agent: "claude", cwd: root.path)
    model.stage([source, target], [thread])
    _ = model.session(for: thread, cachedItems: [ChatItem(kind: .user, text: "previous request")])
    func mount() -> (NSWindow, ComposerNSTextView?) {
      let view = NewChatView(project: source, previewOffers: [], previewIsRepository: false)
      let (window, host) = Snapshots.mount(view, model, size: CGSize(width: 760, height: 540))
      Snapshots.spin(0.2)
      return (window, host.firstDescendant(of: ComposerNSTextView.self))
    }
    model.newChatDrafts[source.id] = "old"
    let (first, old) = mount()
    let finish = old?.coordinator?.parent.onAttach
    first.discard()
    Snapshots.spin(0.1)
    guard let finish else { return check(false, "new chat drop handler mounted") }
    let folder = root.appendingPathComponent("Sources")
    let file = Attachment(kind: .file, path: root.appendingPathComponent("notes.txt").path)
    let added = Attachment(kind: .file, path: root.appendingPathComponent("late.txt").path)
    let existing = Attachment(kind: .file, path: root.appendingPathComponent("existing.txt").path)
    model.newChatDrafts[source.id] = "saved"
    finish(DroppedContent(folders: [folder]))
    check(model.newChatDrafts[source.id] == "saved @Sources/ ", "a late folder drop uses the saved draft off screen")

    let (window, current) = mount()
    defer { window.discard() }
    guard let current else { return check(false, "reopened new chat for a late drop") }
    window.makeFirstResponder(current)
    current.selectAll(nil)
    current.insertText("", replacementRange: current.selectedRange())
    func delete() {
      if let key = Snapshots.keyDown(code: 51, in: window) { current.keyDown(with: key) }
    }
    finish(DroppedContent(attachments: [file]))
    delete()
    check(model.newChatAttachments[source.id] == [file], "Delete leaves an unseen new-chat file alone")
    Snapshots.spin(0.2)
    delete()
    check(model.newChatAttachments[source.id] == nil, "a new press removes the file once it appears")

    current.insertText("new idea", replacementRange: current.selectedRange())
    let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 90, height: 20))
    window.contentView?.addSubview(field)
    window.makeFirstResponder(field)
    Snapshots.spin(0.1)
    model.newChatAttachments[source.id] = [file]
    model.newChatTrayRevision += 1
    Snapshots.spin(0.2)
    check(window.firstResponder === field, "a late menu attachment leaves the keyboard in the other field")
    finish(DroppedContent(folders: [folder]))
    Snapshots.spin(0.2)
    check(window.firstResponder === field && current.string == "new idea @Sources/ "
      && model.newChatDrafts[source.id] == current.string && model.newChatAttachments[source.id] == [file],
      "a late drop reaches the reopened editor without taking the keyboard")

    window.makeFirstResponder(current)
    current.insertText("typing", replacementRange: current.selectedRange())
    current.setMarkedText("k", selectedRange: NSRange(location: 1, length: 0), replacementRange: current.selectedRange())
    finish(DroppedContent(folders: [folder]))
    current.insertText("か", replacementRange: NSRange(location: NSNotFound, length: 0))
    Snapshots.spin(0.2)
    let stashed = "new idea @Sources/ typingか @Sources/ "
    check(current.string == stashed && model.newChatDrafts[source.id] == stashed,
      "an input method and a late folder drop keep each other's text")
    if let key = Snapshots.keyDown(code: 126, .command, in: window) { current.keyDown(with: key) }
    finish(DroppedContent(folders: [folder]))
    check(current.string == "previous request @Sources/ ", "a late folder drop amends the recalled prompt")

    model.newChatDrafts[target.id] = "destination draft"
    model.newChatAttachments[target.id] = [existing]
    model.newChatAttachments[source.id] = [file, added]
    model.newChatTrayRevision += 1  // The menu added a file just before the project pick.
    let moved = model.moveNewChatDraft(from: source.id, showing: current.string, to: target.id)
    check(moved && model.newChatDrafts[source.id] == stashed && model.newChatAttachments[source.id] == nil
      && model.newChatDrafts[target.id] == "destination draft\n\nprevious request @Sources/ "
      && model.newChatAttachments[target.id] == [existing, file, added],
      "moving a recalled prompt keeps the original draft, destination and last-minute files")
  }

  /// A recalled prompt that can't be sent comes back with the draft it had replaced still aside,
  /// though the new chat was left and reopened while it was on its way.
  private static func checkFailedSend(_ model: AppModel, project: Project, recalled: String) {
    let probe = model.probeComposerFiles
    defer { model.probeComposerFiles = probe }
    var pending: CheckedContinuation<[Bool]?, Never>?
    model.probeComposerFiles = { _ in await withCheckedContinuation { pending = $0 } }
    var failure: String??
    Task {
      failure = await model.startNewChat(
        in: project, agent: "claude", launch: .init(), text: recalled,
        attachments: [Attachment(kind: .file, path: "/nonexistent/walrus-check.txt")], newWorktree: false,
        rememberLaunch: false)
    }
    Snapshots.wait(upTo: 3, step: 0.02) { pending != nil }
    check(model.newChatDrafts[project.id] == "my idea", "sending a recalled prompt in a new chat gives the draft back")
    // A quit now must find both, and one after the failure the message that came back, once.
    func saved() -> DraftStore.NewChat? { model.draftStore.loadNewChats(keeping: nil)[project.id] }
    check(saved()?.text == recalled + "\n\nmy idea" && saved()?.attachments.count == 1,
      "a first message on its way is saved with the draft it had replaced")
    let view = NewChatView(project: project, previewOffers: [], previewAgent: "claude", previewIsRepository: true)
    let (window, host) = Snapshots.mount(view, model, size: CGSize(width: 760, height: 620))
    defer { window.discard() }
    Snapshots.spin(0.3)
    pending?.resume(returning: [false])
    Snapshots.wait(upTo: 3, step: 0.02) { failure != nil }
    Snapshots.spin(0.3)
    guard let editor = host.firstDescendant(of: ComposerNSTextView.self) else { return check(false, "reopened new chat") }
    check(failure != .some(nil) && editor.string == recalled, "a failed first message is back in a reopened new chat")
    check(saved()?.text == recalled && saved()?.attachments.count == 1, "and is saved once, with its files")
    if let key = Snapshots.keyDown(code: 125, .command, in: window) { editor.keyDown(with: key) }
    Snapshots.spin(0.2)
    check(editor.string == "my idea" && model.newChatDrafts[project.id] == "my idea",
      "and ⌘↓ still gives the draft it replaced")
    check(saved()?.text == "my idea", "which is what is saved then")
    model.newChatAttachments[project.id] = nil
  }

  private static func check(_ ok: Bool, _ what: String) {
    Snapshots.check(ok, "unified: \(what)")
  }

  /// New Thread makes the kind Settings picks and the other kind is one step away; picking a
  /// thread, switching project or opening another board puts the workspace back.
  private static func checkRouting(_ model: AppModel, project: Project, other: Project, thread: ThreadInfo) {
    var cfg = model.config
    cfg.unifiedByDefault = false
    model.config = cfg
    model.newThreadProject = project
    check(model.newThreadProject?.id == project.id && model.newChatProject == nil,
      "agent sessions by default: New Thread opens the sheet")
    model.newThreadProject = nil
    model.openNewSession(in: project, unified: true)
    check(model.newChatProject == project.id && model.newThreadProject == nil,
      "agent sessions by default: the other kind opens a new unified chat")
    model.leaveBoards()

    cfg.unifiedByDefault = true
    model.config = cfg
    model.newThreadProject = project
    check(model.newChatProject == project.id && model.newThreadProject == nil,
      "unified chats by default: New Thread opens a new chat")
    check(!model.showingWorkspace, "a new chat replaces the workspace")
    model.openGitHub(project)
    check(model.newChatProject == nil, "another board closes the new chat")
    model.leaveBoards()

    model.openNewSession(in: project, unified: false)
    check(model.newThreadSheetForced && model.newThreadProject?.id == project.id,
      "unified chats by default: an agent session still opens the sheet")
    model.newThreadProject = nil
    check(!model.newThreadSheetForced, "closing the sheet resets the request")

    model.openNewChat(in: project)
    model.selection = thread.id
    check(model.newChatProject == nil && model.showingWorkspace, "picking a thread closes the new chat")

    model.openNewChat(in: project)
    model.switchProject(other.id)
    check(model.newChatProject == nil, "switching project closes the new chat")
    model.openNewChat(in: other)
    check(model.newChatProject == other.id, "a new chat opens in the other project")
    model.leaveBoards()

    // Each thread keeps its kind, whatever New Thread makes.
    let agentSession = model.threads.first { $0.title == "Fix the flaky upload test" }
    check(model.isUnified(thread), "a chat started unified stays unified")
    check(agentSession.map { !model.isUnified($0) } ?? false, "an agent session stays one with unified chats the default")
    check(!model.threads.contains { $0.isSubagent && model.isUnified($0) }, "a subagent is never a unified chat")

    // Switching agents: only in unified chats, and never mid-turn. (No switch is
    // performed here: it would connect a real agent, which an isolated run must not start.)
    let groups = model.unifiedModelGroups(live: model.existingSession(thread.id))
    let claude = groups.first { $0.agent == "claude" }
    check(claude?.entries.map(\.model) == ["opus", "sonnet"], "the live session's models list under its agent")
    if let idle = model.threads.first(where: { $0.agent == "codex" && model.isUnified($0) }) {
      check(model.canSwitchAgent(idle) && model.agentSwitchBlocker(idle) == nil, "an idle unified chat can switch agents")
      model.setUnified(idle, false)
      check(!model.canSwitchAgent(idle) && model.agentSwitchBlocker(idle) != nil,
        "an agent session can't switch agents, and says how to")
      model.setUnified(idle, true)
    } else {
      check(false, "the idle thread for the switch check exists")
    }
    if let busy = model.existingSession(thread.id),
      let gpt = groups.first(where: { $0.agent == "codex" })?.entries.first
    {
      check(model.agentSwitchBlocker(thread) != nil, "a chat mid-turn says why it can't switch")
      model.applyUnifiedPick(gpt, in: busy)
      check(busy.thread.agent == "claude" && model.handoffDraft == nil && model.agentSwitchRequest == nil,
        "a pick mid-turn changes nothing and opens no sheet")
    }
    model.leaveBoards()
  }
}
