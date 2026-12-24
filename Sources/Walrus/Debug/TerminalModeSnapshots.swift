import AppKit
import GhosttyTerminal
import SwiftUI
import WalrusCore

/// Chat | Terminal UI switch: the chat pane with the switch, and the Terminal UI chrome (the
/// Ghostty surface itself doesn't render offscreen, so it's previewed as an empty terminal).
@MainActor
enum TerminalModeSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    if ProcessInfo.processInfo.environment["WALRUS_WORKTREE_LIVE"] == "1" { WorktreeLiveCheck.run() }
    if ProcessInfo.processInfo.environment["WALRUS_GIT_OPS_LIVE"] == "1" { GitOperationsLiveCheck.run() }
    var thread = ThreadInfo(
      projectID: UUID(), agent: "claude", title: "Add --verbose flag and strict parsing",
      cwd: "/Users/dev/walrus", branch: "feat/cli-flags")
    thread.acpSessionID = "3f2a9c1e-7b4d-4e0a-9c55-1d2e3f4a5b6c"
    let chat = ThreadSession(thread: thread, spec: AgentSpec.defaults[0])
    chat.items = Array(DemoData.items.prefix(4))

    r.shot("terminal-mode-chat", CGSize(width: 760, height: 520)) {
      ThreadView(session: chat)
    }

    checkPanel(r, thread: thread)

    // Its worktree was removed: the transcript stays, and a banner offers to recreate it.
    var removed = thread
    removed.id = UUID()
    removed.isWorktree = true
    removed.cwd = "/Users/dev/walrus.worktrees/feat__cli-flags"
    let removedChat = ThreadSession(thread: removed, spec: AgentSpec.defaults[0])
    removedChat.items = Array(DemoData.items.prefix(4))
    r.model.missingWorktrees.insert(removed.id)
    r.shot("worktree-removed-chat", CGSize(width: 760, height: 520)) {
      ThreadView(session: removedChat)
    }
    r.model.missingWorktrees.remove(removed.id)

    var tuiThread = thread
    tuiThread.id = UUID()
    tuiThread.terminalHandoff = true
    let tui = ThreadSession(thread: tuiThread, spec: AgentSpec.defaults[0])
    r.shot("terminal-mode-tui", CGSize(width: 760, height: 360)) {
      AgentTUIView(session: tui, preview: true)
    }

    if ProcessInfo.processInfo.environment["WALRUS_TERMINAL_INPUT_CHECK"] == "1" {
      checkInput(model: r.model)
    }
    if ProcessInfo.processInfo.environment["WALRUS_TERMINAL_FOCUS_CHECK"] == "1" {
      liveTerminals = true
      checkRelaunch()
      TerminalFocusChecks.run()
      liveTerminals = false
    }
  }

  private static func checkPanel(_ r: Snapshots.Renderer, thread: ThreadInfo) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-tabs-" + UUID().uuidString)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = Snapshots.scratchModel(in: dir)
    var project = Project(name: "Example", path: dir.path)
    project.id = thread.projectID
    model.projects = [project]
    model.threads = [thread]
    model.selection = thread.id
    let shots = Snapshots.Renderer(dir: r.dir, model: model)
    let place = TerminalPlace(thread), store = TerminalTabStore.shared
    model.terminalOpen = true
    let stale = store.begin(place.owner)
    model.closeTerminalPanel()
    model.terminalOpen = true
    let reopened = store.begin(place.owner)
    store.finish(stale, drawer: stale.restore(data: nil, sessions: []))
    store.select(thread.id, for: place)
    store.finish(reopened, drawer: reopened.restore(data: nil, sessions: nil))
    guard !store.ready(place.owner), store.restores.failed.contains(place.owner) else {
      Snapshots.fail("a closed panel or failed lookup mounted a shell")
    }
    func shot(_ name: String) {
      shots.shot(name, CGSize(width: 760, height: 250)) {
        TerminalPanelHost { Color.clear }
      }
    }
    shot("terminal-panel-retry")
    guard store.restores.failed.contains(place.owner), !store.ready(place.owner) else {
      Snapshots.fail("mounting the panel retried before the user asked")
    }
    model.closeTerminalPanel()
    model.openTerminalPanel()
    guard let tab = store.addTab(for: place) else { Snapshots.fail("panel retry failed") }
    store.select(UUID(), for: place)
    guard store.activeTab(for: place).id == tab.id else { Snapshots.fail("selected a missing tab") }
    store.rename(tab.id, to: "Tests", for: place)
    shot("terminal-panel")
    store.closeTab(store.tabs(for: place)[0], for: place)
    guard store.sessionNames(for: place.owner) == [tab.sessionName] else { Snapshots.fail("first tab came back") }
    model.deleteThread(thread)
    guard !store.ready(place.owner), !store.mounted.contains(place) else { Snapshots.fail("deleted chat still mounted") }
    model.switchProject(project.id)
    model.openTerminalPanel()
    guard let folder = model.terminalPlace, folder.owner == .folder(dir.path),
      let added = store.addTab(for: folder) else { Snapshots.fail("no folder-only terminal panel") }
    store.rename(added.id, to: "Server", for: folder)
    shot("terminal-panel-folder")
    model.closeTerminalPanel()
    store.forgetFolders(in: dir.path)
    print("ok panel retry, selection, closed first tab, chat deletion and folder owner")
  }

  /// Fresh stores, a throwaway directory and real surviving sessions. No base
  /// session: mounting it before the lookup completes would reopen a closed tab.
  private static func checkRelaunch() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-relaunch-" + UUID().uuidString)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let model = Snapshots.scratchModel(in: dir)
    let project = Project(name: "Relaunch", path: dir.path)
    let chat = ThreadInfo(projectID: project.id, agent: "codex", title: "Test", cwd: dir.path)
    model.projects = [project]
    model.threads = [chat]
    model.selection = chat.id
    model.terminalOpen = true
    let place = TerminalPlace(chat), owner = place.owner
    let file = dir.appendingPathComponent(owner.fileName)
    let names = [owner.sessionName + "-3", owner.sessionName + "-" + UUID().uuidString.lowercased()]
    func clean() {
      for name in names { Tmux.kill(name) }
      try? FileManager.default.removeItem(at: dir)
    }
    func fail(_ message: String) -> Never {
      clean()
      Snapshots.fail("terminal relaunch: " + message)
    }
    for name in names {
      guard Shell.run(["tmux", "-L", Tmux.socket, "new-session", "-d", "-s", name], cwd: dir.path).ok else {
        fail("couldn’t start fixture shell")
      }
    }
    func launch() -> TerminalTabStore {
      let store = TerminalTabStore(directory: dir)
      store.prepare(place, model: model)
      guard Snapshots.wait(upTo: 10, step: 0.02, until: { store.ready(owner) }),
        Set(store.sessionNames(for: owner)) == Set(names) else { fail("wrong live tabs") }
      return store
    }
    let first = launch()
    for (n, tab) in first.tabs(for: place).enumerated() { first.rename(tab.id, to: "Job \(n)", for: place) }
    let selected = first.tabs(for: place)[1]
    first.select(selected.id, for: place)
    first.flush()
    guard let saved = try? Data(contentsOf: file) else { fail("no saved tabs") }
    let failed = TerminalTabStore(directory: dir)
    let request = failed.begin(owner, addingTab: true)
    failed.finish(request, drawer: request.restore(data: saved, sessions: nil))
    failed.flush()
    guard !failed.ready(owner), failed.restores.failed.contains(owner), (try? Data(contentsOf: file)) == saved
    else { fail("failed query changed the file") }
    let next = launch()
    guard next.tabs(for: place).map(\.title) == ["Job 0", "Job 1"],
      next.sessionNames(for: owner) == first.sessionNames(for: owner),
      next.activeTab(for: place).sessionName == selected.sessionName, !Tmux.hasSession(owner.sessionName)
    else { fail("titles, selection or closed first tab") }
    next.removeAll(for: owner)
    next.flush()
    if FileManager.default.fileExists(atPath: file.path) { fail("forgotten owner left a saved file") }
    clean()
    print("ok terminal relaunch with numbered and UUID shells, saved tabs and failed lookup")
  }

  /// Drive an embedded terminal through AppKit and check what arrives at its tmux pane.
  private static func checkInput(model: AppModel) {
    let project = Project(name: "Terminal input check", path: "/tmp")
    let chat = ThreadInfo(projectID: project.id, agent: "codex", cwd: "/tmp")
    model.projects.append(project)
    model.threads.append(chat)
    let terminal = UUID()
    ScratchStore.shared.add(ScratchEntry(
      item: .terminal(id: terminal, cwd: "/tmp"), projectID: project.id, title: "Input check", windowed: false))
    model.dockBesideActive(terminal, in: project.id)
    model.selection = chat.id

    let name = ScratchWindows.sessionName(terminal)
    let window = LayoutSoakSnapshots.soakWindow(size: NSSize(width: 640, height: 360), styleMask: [.borderless])
    window.contentView = NSHostingView(rootView: TerminalPane(
      sessionName: name, cwd: "/tmp", makeCommand: { TerminalLaunch(label: "Input check", command: "/bin/cat") }))
    window.orderFrontRegardless()
    let cache = TerminalCache.shared
    let ready = Snapshots.wait(upTo: 5, step: 0.05) {
      cache.states[name]?.attachedPlatformView != nil && Tmux.hasSession(name)
    }
    let view = cache.states[name]?.attachedPlatformView
    model.showPane(terminal)
    let focused = ready && Snapshots.wait(upTo: 1, step: 0.05) {
      model.selection == terminal && window.firstResponder === view
    }
    if focused {
      if let letter = Snapshots.keyDown("a", code: 0, in: window) { window.sendEvent(letter) }
      if let enter = Snapshots.keyDown("\r", code: 36, in: window) { window.sendEvent(enter) }
    }
    let received = ready && focused && Snapshots.wait(upTo: 2, step: 0.05) {
      Shell.run(["tmux", "-L", Tmux.socket, "capture-pane", "-p", "-t", "=\(name):"]).stdout
        .split(separator: "\n").filter { $0 == "a" }.count >= 2
    }
    window.close()
    cache.remove(name)
    Tmux.kill(name)
    ScratchStore.shared.remove(terminal)
    guard received else { Snapshots.fail("terminal input (ready: \(ready), focused: \(focused))") }
    print("terminal input: ok")
  }

  /// Pane terminals start real shells (snapshots otherwise draw them blank), only while
  /// `TerminalFocusChecks` runs: other areas' workspaces would mount live copies of their
  /// terminals too and take the keyboard from the ones they check.
  static var liveTerminals = false
}
