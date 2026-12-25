import AppKit
import SwiftUI
import WalrusCore

/// A project on another machine: where the window says it is, the two ways to start a chat
/// there, and headless checks that nothing meant for a checkout on this Mac is offered or can
/// be reached. Prints `PASS` / `FAIL` lines. Nothing connects: isolated runs refuse to.
@MainActor
enum RemoteProjectSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-remote-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let model = Snapshots.scratchModel(in: tmp)
    // Codex is only on the device, Antigravity only on this Mac.
    var device = RemoteDevice(name: "Build box", destination: "dev@build.example.com")
    device.agents = ["claude", "codex"]
    var cfg = model.config
    cfg.agents = WalrusConfig().agents
    cfg.devices = [device]
    cfg.remoteDevicesEnabled = true
    cfg.unifiedByDefault = false
    cfg.unifiedWorktreeByDefault = true
    model.config = cfg
    model.previewInstalledAgents(["claude", "agy"])

    let here = tmp.appendingPathComponent("app")
    // Exists on this Mac under the very path a remote chat names.
    let file = here.appendingPathComponent("Parser.swift"), picture = here.appendingPathComponent("shot.png")
    do {
      try FileManager.default.createDirectory(at: here, withIntermediateDirectories: true)
      try Data("let answer = 42\n".utf8).write(to: file)
      try Data().write(to: picture)
      model.projects = [Project(name: "app", path: here.path)]
      try model.addRemoteProject(on: device, folder: "/srv/app")
    } catch { return check(false, "fixture: \(error.localizedDescription)") }
    let local = model.projects[0]
    guard let remote = model.projects.last, remote.isRemote else { return check(false, "the remote project was added") }

    var chat = ThreadInfo(projectID: remote.id, agent: "codex", title: "Speed up the import job", cwd: remote.path)
    let empty = ThreadInfo(projectID: remote.id, agent: "claude", title: "New thread", cwd: remote.path)
    var localChat = ThreadInfo(projectID: local.id, agent: "claude", title: "Fix the parser", cwd: local.path)
    chat.updated = Date()
    localChat.updated = Date().addingTimeInterval(-600)
    model.threads = [chat, empty, localChat]
    model.selection = chat.id
    let session = model.session(for: chat, cachedItems: [])
    session.items = [
      ChatItem(kind: .user, text: "Why is the import slow?"),
      ChatItem(kind: .assistant, text: "The hot loop is in `\(file.path)`, see [the parser](\(file.absoluteString))."),
      ChatItem(kind: .tool, tool: ToolInfo(
        id: "edit", title: "Edit", kind: "edit", status: "completed",
        content: [.diff(path: file.path, oldText: "let answer = 41\n", newText: "let answer = 42\n")], locations: [file.path])),
    ]

    let git = ChromeGitMonitor()
    let pr = Snapshots.Renderer(dir: r.dir, model: model)
    model.showDiff = true  // as restored from the last launch
    pr.shot("remote-window", CGSize(width: 1280, height: 780), settle: 0.6) { RootView(git: git) }
    let suite = "walrus-remote-snapshot-\(UUID())"
    if let defaults = UserDefaults(suiteName: suite) {
      defer { defaults.removePersistentDomain(forName: suite) }
      defaults.set(false, forKey: "sidebarVisible")
      defaults.set(true, forKey: "newThreadTerminalUI")  // must not reach the remote project
      pr.shot("remote-window-no-sidebar", CGSize(width: 1280, height: 600), settle: 0.4) {
        RootView(git: git).defaultAppStorage(defaults)
      }
      pr.shot("remote-new-thread", CGSize(width: 530, height: 480)) {
        NewThreadSheet(project: remote, previewOffers: []).padding(16).defaultAppStorage(defaults)
      }
    }
    pr.shot("remote-sidebar-all", CGSize(width: 270, height: 460)) { SidebarView(allProjectsOverride: true) }
    pr.shot("remote-switcher", CGSize(width: 320, height: 260)) { ProjectSwitcherList() }
    pr.shot("remote-tools", CGSize(width: 330, height: 410)) { ToolsList {} }
    pr.shot("remote-thread-empty", CGSize(width: 800, height: 520), settle: 0.3) {
      ThreadView(session: model.session(for: empty, cachedItems: []))
    }
    pr.shot("remote-new-chat", CGSize(width: 900, height: 560), settle: 0.3) {
      NewChatView(project: remote, previewOffers: [])
    }
    model.newChatDrafts.removeAll()

    checkAgents(model, local: local, remote: remote, chat: chat)
    checkPanels(model, local: local, remote: remote, chat: chat, localChat: localChat)
    checkFiles(model, file: file, picture: picture, chat: chat, localChat: localChat)
    checkCreation(model, remote: remote, folder: here)
    renderCopies(model, pr, git: git, local: local, device: device)
    model.config.devices[0].agents = []
    pr.shot("remote-no-agents", CGSize(width: 530, height: 480)) {
      NewThreadSheet(project: model.projects.first { $0.id == remote.id } ?? remote, previewOffers: []).padding(16)
    }
    let row = SkillRow("check-layout", url: tmp.appendingPathComponent("check-layout"), summary: "Check layout changes.", hash: "a",
      scope: SkillScope(projects: [local.id]))
    pr.shot("remote-skill-projects", CGSize(width: 400, height: 254)) { SkillChooser(row: row).fixedSize() }

    // One bad entry in the servers file, which a project on a device has nothing in.
    model.sharedMCP.loadError = "Server 2 is damaged."
    for (name, thread) in [("remote", chat), ("local", localChat)] {
      pr.shot("remote-mcp-damaged-\(name)", CGSize(width: 800, height: 420), settle: 0.3) {
        ThreadView(session: model.session(for: thread, cachedItems: []))
      }
    }
    model.removeProject(remote)
    check(!model.projects.contains { $0.id == remote.id } && model.projectPrompts.removalError == nil,
      "damaged MCP settings don't keep a remote project")
    model.removeProject(local)
    check(model.projects.contains { $0.id == local.id } && model.projectPrompts.removalError != nil, "they still keep a local one")
  }

  /// One local project with chats here and on a copy of it: every answer is about the thread.
  private static func renderCopies(
    _ m: AppModel, _ pr: Snapshots.Renderer, git: ChromeGitMonitor, local: Project, device: RemoteDevice
  ) {
    check(m.copies(of: local).isEmpty, "a project without copies offers no device")
    let copy = RemoteCopy(location: RemoteLocation(deviceID: device.id, path: "/home/dev/app"))
    let gone = RemoteCopy(location: RemoteLocation(deviceID: UUID(), path: "/home/dev/old"))
    m.editSidebar(in: local.id) { $0.setCopies([copy, gone]) }
    guard let project = m.projects.first(where: { $0.id == local.id }), let target = m.copies(of: project).first,
      let anchor = try? RemoteAnchor.prepare(copy, in: m.store.stateURL.deletingLastPathComponent())
    else { return check(false, "fixture: the copy was linked") }
    check(m.copies(of: project).count == 1, "a copy on a removed device isn't offered")
    let sha = String(repeating: "a", count: 40)
    let wt = RemoteGit.Worktree(copy: copy, path: "/home/dev/app.worktrees/faster-import", branch: "faster-import",
      baseSHA: sha, baselineSHA: sha)
    m.config.unifiedByDefault = true
    let there = m.createThread(in: project, agent: "codex", cwd: local.path, branch: "main", isWorktree: true,
      title: "Make the import faster", terminalUI: true, placement: DevicePlacement(anchor: anchor, worktree: wt))
    m.setUnified(there, true)
    let here = m.createThread(in: project, agent: "claude", title: "Tidy the parser", select: false)

    check(there.isRemote && !there.isWorktree && there.cwd == anchor && there.remotePath == wt.path
      && there.branch == wt.branch && there.terminalHandoff != true, "a device chat works in its own worktree there")
    check(!project.isRemote && m.isRemote(there) && !m.isRemote(here), "only that chat is on the device")
    check(m.device(for: there)?.id == device.id && m.device(for: here) == nil && m.device(for: project) == nil, "each knows its machine")
    check(m.availableAgents(for: there).map(\.id) == ["claude", "codex"] && Set(m.availableAgents(for: here).map(\.id)) == ["claude", "agy"],
      "each switches between its own machine's agents")
    check(m.displayPlace(there) == "\(wt.path) on Build box" && !m.displayPlace(here).contains("Build box"), "each says where it is")
    check(m.preferredAgent(for: project, on: device) != "agy", "a Mac-only default isn't used on the device")
    check(m.unavailableAgentMessage(for: there) == nil, "it can connect")
    let beside = DevicePlacement(sharing: there)
    check(beside?.path == wt.path && DevicePlacement(sharing: here) == nil, "a thread in the same folder stays there")

    m.selection = there.id
    check(!m.offersInspector && m.offersCode && m.browserThread == nil && m.terminalOutputTarget == nil && !m.canOpenTerminal(in: there),
      "the chat has no local panels, terminal or browser; the project keeps Code")
    m.openGitGraph(project)
    check(m.gitGraphCWD == project.path, "the branch graph is of this Mac's checkout")
    m.closeGitGraph()
    check(m.canBringBranchHere(there) && !m.canBringBranchHere(here) && !m.canMergeBranch(there), "its branch can be brought here")
    let twin = m.createThread(in: project, agent: "codex", title: "Beside it", placement: beside, select: false)
    check(m.deviceWorktrees(leavingWith: [there]).isEmpty && m.deviceWorktrees(leavingWith: [there, twin]).count == 1,
      "its worktree stays while another chat works in it")
    m.deleteThread(twin)

    var failure: String?
    var done = false
    let count = m.threads.count
    m.newChatDrafts[project.id] = "Do it there"
    Task {
      failure = await m.startNewChat(in: project, agent: "codex", launch: .init(), text: "Do it there", attachments: [],
        newWorktree: true, target: target, rememberLaunch: false)
      done = true
    }
    Snapshots.wait(upTo: 5, step: 0.05) { done }
    check(failure != nil && m.threads.count == count && m.newChatDrafts[project.id] == "Do it there",
      "a chat that can't start there keeps its message")
    m.newChatDrafts.removeAll()

    let session = m.session(for: there, cachedItems: [])
    session.items = [
      ChatItem(kind: .user, text: "Make the import faster"),
      ChatItem(kind: .assistant, text: "Reading the import path first, then I’ll measure it."),
    ]
    session.status = .working
    session.previewOffline(true)
    m.selection = there.id
    pr.shot("remote-mixed-window", CGSize(width: 1280, height: 700), settle: 0.5) { RootView(git: git) }
    check(m.workPlace?.cwd == project.path && m.filesElsewhere?.contains("on this Mac") == true,
      "beside a device chat, Files lists this Mac's checkout and says so")
    m.showFiles()
    pr.shot("remote-mixed-files", CGSize(width: 1280, height: 700), settle: 0.5) { RootView(git: git) }
    m.showTool(.sourceControl)
    pr.shot("remote-mixed-source-control", CGSize(width: 1280, height: 700), settle: 0.5) { RootView(git: git) }
    m.hideMarkdownPanel()
    session.previewOffline(false)
    session.status = .idle
    pr.shot("remote-mixed-new-chat", CGSize(width: 900, height: 560), settle: 0.3) {
      NewChatView(project: project, previewOffers: [], previewIsRepository: true, previewCopy: copy.id)
    }
    m.newChatDrafts.removeAll()
    pr.shot("remote-mixed-new-thread", CGSize(width: 530, height: 640)) {
      NewThreadSheet(project: m.projects.first { $0.id == project.id } ?? project, previewOffers: [], previewCopy: copy.id).padding(16)
    }
    pr.shot("remote-copies", CGSize(width: 490, height: 400)) { CopiesSheet(project: project).padding(15) }
    pr.shot("remote-copies-working", CGSize(width: 490, height: 400)) {
      CopiesSheet(project: project, previewWorking: true).padding(15)
    }
    pr.shot("remote-copies-error", CGSize(width: 490, height: 420)) {
      CopiesSheet(project: project,
        previewError: "That folder isn’t empty. Choose an empty folder or the root of a related Git repository.").padding(15)
    }

    pr.shot("remote-copies-host-key", CGSize(width: 490, height: 600)) {
      CopiesSheet(project: project, previewHostKey: RemoteHostKey(
        fingerprint: "SHA256:" + String(repeating: "k3Fq", count: 10) + "abc",
        prompt: "The authenticity of host 'build.example.com (203.0.113.7)' can't be established.")).padding(15)
    }
    checkSuggestions(m, project: project, copy: copy, here: here)
    renderMachines(m, pr, git: git, project: project, copy: copy, device: device, there: there, here: here)

    m.config.remoteDevicesEnabled = false
    check(m.copies(of: project).isEmpty && !m.canBringBranchHere(there), "turned off, no device is offered")
    check(m.unavailableAgentMessage(for: there)?.contains("Turn on Remote Devices") == true && m.unavailableAgentMessage(for: here) == nil,
      "turned off, its chats say how to continue")
    pr.shot("remote-mixed-off", CGSize(width: 1280, height: 600), settle: 0.4) { RootView(git: git) }
    m.config.remoteDevicesEnabled = true
    m.removeCopy(copy, from: project)
    check(m.unavailableAgentMessage(for: there) != nil && m.deviceName(there) == "a removed device", "an unlinked copy's chats don't start")
    m.config.unifiedByDefault = false
  }

  /// Tab in a new chat completes this Mac's files and a local chat's commands, unless the chat
  /// will run on a device.
  private static func checkSuggestions(_ m: AppModel, project: Project, copy: RemoteCopy, here: ThreadInfo) {
    m.previewFiles(["Notes/private.txt"], in: project.path)
    m.session(for: here, cachedItems: []).commands = [SessionChoice(id: "mac", name: "mac-only")]
    for target in [nil, copy.id] {
      for (typed, completed) in [("@priv", "@Notes/private.txt "), ("/mac", "/mac-only ")] {
        m.newChatDrafts[project.id] = nil
        let size = CGSize(width: 800, height: 500)
        let window = Snapshots.hiddenWindow(
          NSHostingView(rootView: NewChatView(project: project, previewOffers: [], previewAgent: "claude", previewIsRepository: true, previewCopy: target)
            .environment(m).frame(width: size.width, height: size.height)), size: size)
        Snapshots.spin(0.4)
        if let tv = window.contentView?.firstDescendant(of: ComposerNSTextView.self) {
          tv.insertText(typed, replacementRange: tv.selectedRange())
          Snapshots.spin(0.4)
          if let tab = Snapshots.keyDown("\t", code: 48, [], in: window) { tv.keyDown(with: tab) }
          Snapshots.spin(0.3)
          let text = m.newChatDrafts[project.id] ?? ""
          check(target == nil ? text == completed : text.trimmingCharacters(in: .whitespaces) == typed,
            "\(typed) in a new chat \(target == nil ? "here is completed" : "on a device isn't"): \(text)")
        } else {
          check(false, "a new chat has a text box")
        }
        window.contentView = nil
        window.close()
      }
    }
    m.newChatDrafts.removeAll()
  }

  /// Every surface that shows a task says which machine it is on, and says nothing for this Mac.
  private static func renderMachines(
    _ m: AppModel, _ pr: Snapshots.Renderer, git: ChromeGitMonitor, project: Project, copy: RemoteCopy, device: RemoteDevice,
    there: ThreadInfo, here: ThreadInfo
  ) {
    guard let session = m.existingSession(there.id), let place = m.deviceWorktree(of: there) else {
      return check(false, "fixture: the device chat")
    }
    let input = #"{"command": "npm run migrate", "cwd": "/home/dev/app.worktrees/faster-import"}"#
    session.permission = PermissionPrompt(
      id: "p", tool: ToolInfo(id: "run", title: "npm run migrate", kind: "execute", rawInput: input),
      options: [PermissionOption(id: "a", name: "Allow once", kind: "allow_once"), PermissionOption(id: "r", name: "Deny", kind: "reject_once")])
    session.status = .needsInput
    let local = m.session(for: here, cachedItems: [])
    local.items = [ChatItem(kind: .user, text: "Tidy the parser")]
    local.permission = PermissionPrompt(
      id: "q", tool: ToolInfo(id: "run", title: "swift test", kind: "execute", rawInput: #"{"command": "swift test"}"#),
      options: [PermissionOption(id: "a", name: "Allow once", kind: "allow_once"), PermissionOption(id: "r", name: "Deny", kind: "reject_once")])
    local.status = .needsInput
    check(m.deviceLabel(there) == "Build box" && m.deviceLabel(here) == nil, "only a device chat names a machine")
    let known = Set(m.notifications.items.map(\.id))
    m.notifyNeedsInput(there)
    m.notifyNeedsInput(here)
    let said = m.notifications.items.filter { !known.contains($0.id) }.map(\.body)
    check(said.contains("Codex on Build box wants to run: npm run migrate") && said.contains { $0.hasPrefix("Claude wants to run") },
      "a permission banner says where: \(said)")

    m.selection = here.id
    _ = m.placeThread(there.id, beside: here.id, edge: .trailing)
    pr.shot("remote-split-permission", CGSize(width: 1500, height: 760), settle: 0.6) { RootView(git: git) }

    // A subagent on the device under a chat here, as `spawn_agent` makes it.
    var child = ThreadInfo(projectID: project.id, agent: "codex", title: "Benchmark the import", cwd: there.cwd,
      branch: "walrus/bench", parentThreadID: here.id, subagentDepth: 1, subagentRole: "Benchmark the import")
    child.remotePath = "/home/dev/app.worktrees/walrus__bench"
    var near = ThreadInfo(projectID: project.id, agent: "claude", title: "Read the docs", cwd: project.path,
      parentThreadID: here.id, subagentDepth: 1, subagentRole: "Read the docs")
    near.updated = child.updated
    m.threads += [child, near]
    m.session(for: child, cachedItems: []).status = .working
    pr.shot("remote-subagent-tree", CGSize(width: 288, height: 220)) {
      SubagentTree(session: local) {}.background(Theme.sidebar)
    }
    pr.shot("remote-subagent-cards", CGSize(width: 640, height: 190)) {
      VStack(spacing: 8) {
        CrossSubagentCard(thread: child)
        CrossSubagentCard(thread: near)
      }
      .padding(12).background(Theme.bg)
    }
    pr.shot("remote-menu-bar", CGSize(width: 320, height: 420)) { MenuBarPanelView(onJump: { _ in }, onNewThread: {}, onOpen: {}, onQuit: {}) }
    pr.shot("remote-threads-tab", CGSize(width: 290, height: 420)) {
      let _ = m.showsThreadList = true
      SidebarView()
    }
    m.showsThreadList = false

    m.config.island = IslandConfig(enabled: true)
    let island = ActivityIslandController(model: m, screen: { nil })
    let asked = local.permission
    (local.permission, local.status) = (nil, .idle)  // so the device's request is the one shown
    island.refresh()
    func shotIsland(_ name: String) {
      let layout = IslandLayout(screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 868), safeTop: 0, left: nil, right: nil,
        activity: island.activity, expanded: island.expanded, composing: false)
      pr.shot(name, CGSize(width: layout.frame.width + 40, height: layout.frame.height + 28)) {
        IslandView(island: island, previewLayout: layout)
          .frame(width: layout.frame.width, height: layout.frame.height)
          .padding(20).background(Color(hex: 0x2B333B))
      }
    }
    shotIsland("remote-island-peek")
    (local.permission, local.status) = (asked, .needsInput)
    island.refresh()
    island.dismissPeek()
    island.toggle()
    shotIsland("remote-island-sessions")
    m.config.island.enabled = false

    // What a device offers isn't what this Mac's agents do.
    m.rememberLaunch(ThreadLaunchOptions(model: "mac-only"), agent: "codex", in: project.id)
    let groups = m.unifiedModelGroups(live: session)
    check(Set(groups.map(\.agent)) == ["claude", "codex"] && groups.allSatisfy { $0.entries.count == 1 },
      "a device chat's model menu has nothing of this Mac's")
    check(m.deviceBranches(of: project).contains("faster-import"), "a branch on one device isn't given to another chat")

    // Its worktree is another project's folder too: deleting the chat must leave it.
    var other = Project(name: "elsewhere", path: "/tmp/elsewhere")
    other.setCopies([RemoteCopy(location: RemoteLocation(deviceID: device.id, path: place.worktree.path + "/web"))])
    m.projects.append(other)
    check(m.deviceWorktrees(leavingWith: [there]).isEmpty, "a worktree another project uses stays")
    m.projects.removeAll { $0.id == other.id }
    var archived = ThreadInfo(projectID: project.id, agent: "codex", title: "Old", cwd: there.cwd, branch: there.branch)
    archived.remotePath = there.remotePath
    archived.archived = true
    m.threads.append(archived)
    check(m.deviceWorktrees(leavingWith: [there]).isEmpty, "so does one an archived chat is in")
    m.threads.removeAll { $0.id == archived.id }
    check(m.deviceDeletionNote(for: [there]).contains("removes 1 worktree on Build box"), "deleting says what goes there")

    // Off: nothing connects, and it is said once.
    m.config.remoteDevicesEnabled = false
    check(m.deviceDeletionNote(for: [there, child]).contains("left there"), "with the setting off, deleting says it stays")
    let before = m.notifications.items.count
    m.removeDeviceWorktrees(m.deviceWorktrees(leavingWith: [there]), after: [])
    let left = m.notifications.items.first
    check(m.notifications.items.count == before + 1 && left?.title.contains("left its worktree on Build box") == true,
      "and leaves it with one notice")
    m.config.remoteDevicesEnabled = true

    // Linking the folder again finds chats the sidebar doesn't list.
    check(m.threads.contains { $0.isSubagent && $0.cwd == there.cwd }, "fixture: a subagent there")
    m.editSidebar(in: project.id) { $0.setCopies([]) }
    if case .unavailable = session.route {} else { check(false, "unlinking a copy stops its open chats") }
    m.editSidebar(in: project.id) { $0.setCopies([copy]) }
    if case .remote = session.route { check(true, "linking it again brings them back") } else { check(false, "linking it again brings them back") }

    m.threads.removeAll { $0.id == child.id || $0.id == near.id }
    session.permission = nil
    local.permission = nil
    session.status = .idle
    local.status = .idle
    m.selection = there.id
  }

  private static func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "PASS" : "FAIL") remote: \(what)")
    if !ok { Snapshots.record("remote: \(what)") }
  }

  private static func checkAgents(_ m: AppModel, local: Project, remote: Project, chat: ThreadInfo) {
    check(m.availableAgents(in: remote).map(\.id) == ["claude", "codex"], "offers the device's agents")
    check(Set(m.availableAgents(in: local).map(\.id)) == ["claude", "agy"], "a local project keeps this Mac's")
    m.lastAgent = "agy"
    m.config.defaultAgent = "agy"
    check(["claude", "codex"].contains(m.preferredAgent(for: remote)), "a Mac-only default lands on an agent that is there")
    check(m.preferredAgent(for: local) == "agy", "the default still holds here")
    let saved = m.config.devices[0].agents
    m.config.devices[0].agents = nil
    check(m.availableAgents(in: remote).count == m.config.agents.filter(\.enabled).count, "an unchecked device offers every agent")
    m.config.devices[0].agents = saved
    check(m.availableAgents(for: chat).map(\.id) == ["claude", "codex"], "switching agents offers the device's")
    m.setUnified(chat, true)
    check(m.canSwitchAgent(chat), "a remote chat can switch agents")
    check(m.unifiedModelGroups(live: m.existingSession(chat.id)).map(\.agent).contains("agy") == false,
      "its model menu leaves out Mac-only agents")
    m.setUnified(chat, false)
  }

  private static func checkPanels(
    _ m: AppModel, local: Project, remote: Project, chat: ThreadInfo, localChat: ThreadInfo
  ) {
    m.leaveBoards()
    m.selection = chat.id
    m.showDiff = true
    check(m.inspectorPlace == nil, "a restored inspector stays closed")
    m.toggleChanges()
    m.openChanges()
    check(m.showDiff, "the shortcuts don't change the inspector")
    m.selection = localChat.id
    check(m.inspectorPlace?.thread == localChat.id, "it is still open on a local chat")
    m.showDiff = false
    m.selection = chat.id
    check(m.workPlace == nil && m.filesElsewhere?.contains("Build box") == true,
      "Files says the project is on its device")

    m.openGitGraph(remote)
    m.openCodeMap(remote)
    check(m.codeMap == nil && !m.codeMapShown, "no code map of a project on a device")
    m.openGitHub(remote)
    check(m.gitGraphProject == nil && m.githubProject == nil && m.showingWorkspace, "no branch graph or GitHub")
    check(m.gitGraphTargetProject == nil && m.githubTargetProject == nil, "their shortcuts have no target")
    m.refreshGitHub(remote)
    check(m.githubLoading.isEmpty, "GitHub isn't polled")
    m.assign(GitHubItem(kind: .issue, number: 1, title: "Slow import", url: "https://example.com/1"), in: remote)
    check(m.githubAssign == nil, "no GitHub assignment")
    check(ChromeGitMonitor.watchable(remote.path) == nil && ChromeGitMonitor.watchable(local.path) == local.path,
      "Git isn't watched in the anchor")

    m.showTerminal = true
    check(!m.showTerminal, "no terminal drawer")
    let scratch = ScratchStore.shared.entries.count
    m.openTerminal(beside: chat)
    check(ScratchStore.shared.entries.count == scratch && m.companionOwner == nil, "no terminal beside the chat")
    if let session = m.existingSession(chat.id) {
      OpenInTerminal.open(session: session, model: m)
      check(!session.handedOff, "no Terminal UI")
    }
    m.showCode()
    m.newMarkdown()
    check(m.markdownDocks[remote.id] == nil && !m.showingCode, "no Code view")
    m.restoreEditorTabs([remote.id: EditorTabs(tabs: [.init(path: "/srv/app/a.swift")], selected: nil, visible: true)])
    check(m.markdownDocks[remote.id] == nil, "restored editor tabs don't open it")

    m.openHandoff(chat)
    check(!m.canHandOff(chat) && m.handoffDraft == nil, "no handoff")
    m.newRamble(in: remote)
    check(m.rambles.isEmpty && m.rambleTarget == nil, "no Ramble")
    if let ramble = m.newRamble(in: local) {
      m.retargetRamble(ramble.id, to: remote.id)
      check(m.ramble(ramble.id)?.projectID == local.id, "a Ramble can't move there")
    }
    m.leaveBoards()
    m.worktreeSetupEditor = remote
    check(m.worktreeSetupEditor == nil, "no worktree setup")
    m.selection = chat.id
  }

  private static func checkFiles(
    _ m: AppModel, file: URL, picture: URL, chat: ThreadInfo, localChat: ThreadInfo
  ) {
    for path in [file.path, picture.path, "Parser.swift"] {
      m.openFile(path, in: chat.id)
      m.openFile(path, in: chat.cwd)
    }
    check(m.markdownDocks.isEmpty && m.readers.isEmpty, "a server path never opens the file of that name here")

    let text = "See `\(file.path)`."
    func resolved(_ base: String) -> [String: String]? {
      _ = links(text, base: base)
      return FileLinkCache.cachedResult(in: text, base: base)
    }
    check(resolved(chat.cwd) == nil, "its paths aren't looked up here")
    check(resolved(localChat.cwd)?.values.contains(file.path) == true, "a local chat's still are")

    let plain = FileLinkRewriter.apply(
      MarkdownParser.inline("[a](/srv/app/a.swift) [b](src/b.swift) [c](\(file.absoluteString)) [d](https://example.com)"),
      map: FileLinkRewriter.plain)
    check(plain.runs.compactMap(\.link) == [URL(string: "https://example.com")], "file links read as text, web links stay")

    var index: [String]?
    Task { index = await m.loadFileIndex(for: chat.cwd) }
    Snapshots.wait(upTo: 2, step: 0.02) { index != nil }
    check(index == [] && m.fileIndex[chat.cwd] == nil && m.fileIndexErrors[chat.cwd] == nil, "no file index")

    // Both links reach the chat's own opener, not another app, if they aren't stopped.
    for (base, opens) in [(chat.cwd, 0), (localChat.cwd, 2)] {
      let probe = links(text, base: base)
      probe.openURL?(picture)
      if let url = FileLinkRewriter.url(forAbsolute: file.path) { probe.openURL?(url) }
      check(probe.opened.count == opens, opens == 0 ? "a clicked file link does nothing" : "a local chat's file links open")
    }
  }

  private final class LinkProbe {
    var openURL: OpenURLAction?
    var opened: [String] = []
  }

  private struct LinkProbeView: View {
    let probe: LinkProbe
    @Environment(\.openURL) private var openURL

    var body: some View {
      let _ = probe.openURL = openURL
      Color.clear
    }
  }

  /// A message's link handling, mounted long enough to look its paths up.
  private static func links(_ text: String, base: String) -> LinkProbe {
    let probe = LinkProbe()
    let view = LinkProbeView(probe: probe)
      .resolvingFileLinks(in: text)
      .environment(\.fileLinks, FileLinkContext(baseDir: base, owner: "probe") { probe.opened.append($0) })
    let window = Snapshots.hiddenWindow(NSHostingView(rootView: view), size: CGSize(width: 40, height: 40))
    Snapshots.spin(0.3)
    window.contentView = nil
    window.close()
    return probe
  }

  private static func checkCreation(_ m: AppModel, remote: Project, folder: URL) {
    let made = m.startThread(
      in: remote, agent: "claude", cwd: folder.path, branch: "main", isWorktree: true, worktreePath: folder.path,
      terminalUI: true)
    check(made.isRemote && !made.isWorktree && made.worktreePath == nil && made.terminalHandoff != true,
      "a thread there gets no local folder, worktree or Terminal UI")

    var failure: String?
    var done = false
    let count = m.threads.count
    Task {
      failure = await m.startNewChat(
        in: remote, agent: "claude", launch: .init(), text: "Hello", attachments: [], newWorktree: true, rememberLaunch: false)
      done = true
    }
    Snapshots.wait(upTo: 5, step: 0.05) { done }
    let chat = m.threads.last
    check(done && failure == nil && m.threads.count == count + 1 && chat?.isRemote == true && chat?.isWorktree == false,
      "a new chat starts in the folder, whatever Settings say about worktrees")
    if let chat, let session = m.existingSession(chat.id) {
      Snapshots.wait(upTo: 5, step: 0.05) { session.status == .error }
      check(session.items.contains { $0.kind == .error && $0.text.contains("isolated run") }, "an isolated run doesn't connect")
    } else {
      check(false, "the new chat has a session")
    }

    // A record no code here writes: even then the folder it names is not this thread's.
    let damaged = ThreadInfo(
      projectID: remote.id, agent: "claude", title: "Damaged", cwd: folder.path, branch: "main", isWorktree: true,
      worktreePath: folder.path)
    m.threads.append(damaged)
    check(!m.offersWorktreeRemoval(damaged) && m.worktreeRelease(for: damaged) == nil && !m.isManagedWorktree(damaged)
      && m.archiveWorktreeEffect(of: damaged) == .none && !m.canMergeBranch(damaged), "no worktree to remove or merge")
    m.archiveThread(damaged)
    m.deleteThread(damaged)
    Snapshots.spin(0.3)
    check(m.threadInfo(for: damaged.id) == nil && FileManager.default.fileExists(atPath: folder.path),
      "archiving and deleting leave local folders alone")
  }
}
