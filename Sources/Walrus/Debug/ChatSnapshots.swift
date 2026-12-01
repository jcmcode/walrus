import SwiftUI
import WalrusCore

@MainActor
enum ChatSnapshots {
  static func render(_ r: Snapshots.Renderer) {
    let thread = ThreadInfo(
      projectID: UUID(), agent: "claude", title: "Add --verbose flag and strict parsing",
      cwd: "/Users/dev/walrus", branch: "feat/cli-flags")
    let session = ThreadSession(thread: thread, spec: AgentSpec.defaults[0])
    session.models = [
      SessionChoice(id: "sonnet", name: "Claude Sonnet 4"),
      SessionChoice(id: "opus", name: "Claude Opus 4"),
    ]
    session.currentModel = "sonnet"
    session.modes = [
      SessionChoice(id: "acceptEdits", name: "Accept Edits"),
      SessionChoice(id: "plan", name: "Plan"),
    ]
    session.currentMode = "acceptEdits"
    session.contextUsed = 48_200
    session.contextSize = 200_000

    var items = DemoData.items
    // Insert a markdown table example to verify GFM table rendering
    items.insert(
      ChatItem(
        id: "d-table", kind: .assistant,
        text: """
          | Flag | Short | Behavior |
          | --- | --- | --- |
          | `--verbose` | `-v` | Emit structured trace logs |
          | `--force` | `-f` | Overwrite existing outputs |
          | `--unknown` | — | Throws `ParseError.unknownOption` |
          """),
      at: 5
    )

    r.shot("chat", CGSize(width: 860, height: 920)) {
      VStack(spacing: 0) {
        TranscriptView(
          session: session,
          overrideItems: Array(items.prefix(8)),
          overridePermission: DemoData.permission
        )
        ComposerView(session: session)
      }
      .background(Theme.bg)
    }

    r.shot("chat-permission", CGSize(width: 820, height: 600)) {
      VStack(spacing: 0) {
        TranscriptView(
          session: session,
          overrideItems: [DemoData.items[0], DemoData.items[1], DemoData.items[2], DemoData.items[3]],
          overridePermission: DemoData.permission
        )
        ComposerView(session: session)
      }
      .background(Theme.bg)
    }

    r.shot("chat-empty", CGSize(width: 820, height: 560)) {
      VStack(spacing: 0) {
        TranscriptView(session: session, overrideItems: [])
        ComposerView(session: session)
        EmptyComposerFooter(empty: true)
      }
      .background(Theme.bg)
    }
  }
}
