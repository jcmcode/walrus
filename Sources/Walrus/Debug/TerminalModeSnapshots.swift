import SwiftUI
import WalrusCore

/// Chat | Terminal UI switch: the chat pane with the switch, and the Terminal UI chrome (the
/// Ghostty surface itself doesn't render offscreen, so it's previewed as an empty terminal).
@MainActor
enum TerminalModeSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    var thread = ThreadInfo(
      projectID: UUID(), agent: "claude", title: "Add --verbose flag and strict parsing",
      cwd: "/Users/dev/walrus", branch: "feat/cli-flags")
    thread.acpSessionID = "3f2a9c1e-7b4d-4e0a-9c55-1d2e3f4a5b6c"
    let chat = ThreadSession(thread: thread, spec: AgentSpec.defaults[0])
    chat.items = Array(DemoData.items.prefix(4))

    r.shot("terminal-mode-chat", CGSize(width: 760, height: 520)) {
      ThreadView(session: chat)
    }

    var tuiThread = thread
    tuiThread.id = UUID()
    tuiThread.terminalHandoff = true
    let tui = ThreadSession(thread: tuiThread, spec: AgentSpec.defaults[0])
    r.shot("terminal-mode-tui", CGSize(width: 760, height: 360)) {
      AgentTUIView(session: tui, preview: true)
    }
  }
}
