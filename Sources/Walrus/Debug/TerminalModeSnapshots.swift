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

    let store = TerminalTabStore.shared
    func request() -> WalrusCore.TerminalDrawer.Restores.Request {
      store.requestRestore(thread.id)
      guard let request = store.restores.pending[thread.id] else { Snapshots.fail("missing drawer request") }
      return request
    }
    let stale = request()
    r.model.closeTerminalDrawer(thread.id)
    let reopened = request()
    store.finish(stale, drawer: stale.restore(data: nil, sessions: []))
    store.select(thread.id, for: thread, model: r.model)
    store.finish(reopened, drawer: reopened.restore(data: nil, sessions: nil))
    guard !store.ready(thread.id), store.restores.failed.contains(thread.id) else {
      Snapshots.fail("a closed drawer or failed lookup mounted a shell")
    }
    r.shot("terminal-drawer-retry", CGSize(width: 500, height: 120)) {
      TerminalTabs(thread: thread)
    }
    r.model.closeTerminalDrawer(thread.id)
    let retry = request()
    store.finish(retry, drawer: retry.restore(data: nil, sessions: []))
    guard let tab = store.addTab(for: thread, model: r.model) else { Snapshots.fail("drawer retry failed") }
    store.select(UUID(), for: thread, model: r.model)
    guard store.activeID(for: thread, model: r.model) == tab.id else { Snapshots.fail("selected a missing tab") }
    print("ok drawer retry and selection")
    store.rename(tab.id, to: "Tests", for: thread, model: r.model)
    r.shot("terminal-drawer", CGSize(width: 760, height: 140)) {
      TerminalTabs(thread: thread)
    }
    _ = store.removeAll(for: thread.id)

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
      TerminalFocusChecks.run()
      liveTerminals = false
    }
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
