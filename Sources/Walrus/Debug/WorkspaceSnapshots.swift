import SwiftUI
import WalrusCore

/// Split-pane layouts in a 1590x890 window: sidebar beside the workspace, with
/// empty threads, a long transcript, a terminal-sized pane and a zoomed pane.
@MainActor
enum WorkspaceSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    PaneDragChecks.run(r)
    let project = Project(name: "walrus", path: "/Users/dev/Projects/walrus")
    let specs: [(String, String)] = [
      ("claude", "Refactor the split layout engine"), ("codex", "Fix ACP reconnect race on wake"),
      ("agy", "New thread"), ("claude", "New thread"),
    ]
    let threads = specs.enumerated().map { i, spec in
      var t = ThreadInfo(projectID: project.id, agent: spec.0, title: spec.1, cwd: project.path, branch: "main")
      t.updated = Date().addingTimeInterval(TimeInterval(-60 * i))
      return t
    }
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-ws-snap-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }

    func model(_ n: Int, build: (AppModel) -> Void) -> AppModel {
      let m = Snapshots.scratchModel(in: tmp, prefix: "\(n)-")
      m.projects = [project]
      m.threads = threads
      m.selection = threads[0].id
      for t in threads {
        let s = m.session(for: t)
        s.models = [SessionChoice(id: "default", name: "Default model")]
        s.currentModel = "default"
        s.modes = [SessionChoice(id: "auto", name: "Auto")]
        s.currentMode = "auto"
      }
      // A long transcript in the first pane; the rest stay empty.
      m.existingSession(threads[0].id)?.items = (0..<4).flatMap { round in
        DemoData.items.map { item in
          var copy = item
          copy.id = "\(round)-\(item.id)"
          return copy
        }
      }
      m.existingSession(threads[1].id)?.status = .working
      build(m)
      return m
    }

    func shot(_ name: String, _ m: AppModel) {
      let renderer = Snapshots.Renderer(dir: r.dir, model: m)
      renderer.shot(name, CGSize(width: 1590, height: 890), settle: 0.4) {
        HStack(spacing: 0) {
          SidebarView().frame(width: 264)
          Hairline(vertical: true)
          VStack(spacing: 0) {
            Theme.sidebar.frame(height: 52)  // toolbar stand-in
            Hairline()
            if let root = m.workspace.root { WorkspaceView(root: root) }
          }
        }
      }
    }

    let a = threads[0].id, b = threads[1].id, c = threads[2].id, d = threads[3].id
    shot("workspace-2", model(2) { m in m.placeThread(b, beside: a, edge: .trailing) })
    // The reported layout: two stacked on the left, one on the right, an empty pane on top.
    shot("workspace-3", model(3) { m in
      m.placeThread(b, beside: a, edge: .trailing)
      m.placeThread(c, beside: a, edge: .top)
    })
    shot("workspace-4-grid", model(4) { m in
      m.placeThread(b, beside: a, edge: .trailing)
      m.placeThread(c, beside: a, edge: .bottom)
      m.placeThread(d, beside: b, edge: .bottom)
      m.selection = c
    })
    shot("workspace-4-rows", model(5) { m in
      m.placeThread(b, beside: a, edge: .bottom)
      m.placeThread(c, beside: b, edge: .bottom)
      m.placeThread(d, beside: c, edge: .bottom)
    })
    shot("workspace-4-columns", model(6) { m in
      m.placeThread(b, beside: a, edge: .trailing)
      m.placeThread(c, beside: b, edge: .trailing)
      m.placeThread(d, beside: c, edge: .trailing)
    })
    shot("workspace-zoomed", model(7) { m in
      m.placeThread(b, beside: a, edge: .trailing)
      m.placeThread(c, beside: b, edge: .bottom)
      m.toggleZoom(c)
    })

    // ⌘T beside a chat: the chat and its own terminal (bar names the chat it belongs to).
    let store = ScratchStore.shared
    let before = Set(store.entries.map(\.id))
    shot("workspace-chat-terminal", model(9) { m in m.openTerminal(beside: threads[0]) })
    // Four panes, one just a terminal: the chat + terminal pair, then two sessions dragged in.
    shot("workspace-4-with-terminal", model(10) { m in
      m.openTerminal(beside: threads[0])
      guard let term = m.workspace.threadIDs.last else { return }
      m.placeThread(b, beside: a, edge: .bottom)
      m.placeThread(c, beside: term, edge: .bottom)
      m.selection = a
    })
    // Two chats each with their terminal, stacked: what switching chats leaves alone.
    shot("workspace-2x2-chat-terminals", model(11) { m in
      m.openTerminal(beside: threads[0])
      m.placeThread(b, beside: a, edge: .bottom)
      m.openTerminal(beside: threads[1])
    })
    // Switching the top chat away stashes its terminal with it; the other pair stays.
    shot("workspace-terminal-follows-chat", model(12) { m in
      m.openTerminal(beside: threads[0])
      m.placeThread(b, beside: a, edge: .bottom)
      m.openTerminal(beside: threads[1])
      m.selection = a
      m.selection = d
    })
    for entry in store.entries where !before.contains(entry.id) { store.remove(entry.id) }

    // The drop preview a drag shows over a pane: the area it takes and what releasing does.
    // The last one is a sidebar drop onto a chat that has a terminal: the whole group goes.
    let previews: [(PaneDropZone, Bool, String?)] = [
      (.edge(.trailing), false, nil), (.edge(.leading), false, nil), (.center, false, nil),
      (.edge(.bottom), true, nil), (.center, true, nil),
      (.center, false, PaneDropZone.replaceTitle(chat: "Refactor the split layout engine", terminals: 1)),
      (.outer(.trailing), false, nil), (.outer(.bottom), false, nil), (.outer(.leading), true, nil),
    ]
    let box = CGSize(width: 420, height: 260)
    Snapshots.Renderer(dir: r.dir, model: model(8) { _ in }).shot("workspace-drop-previews", CGSize(width: 1320, height: 836)) {
      LazyVGrid(columns: Array(repeating: GridItem(.fixed(box.width), spacing: 16), count: 3), spacing: 16) {
        ForEach(previews.indices, id: \.self) { i in
          ZStack {
            Theme.panel
            Text("Pane content").font(Theme.ui(12)).foregroundStyle(Theme.textFaint)
            PaneDropPreview(zone: previews[i].0, moving: previews[i].1, size: box, title: previews[i].2)
          }
          .frame(width: box.width, height: box.height)
          .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
        }
      }
      .padding(12)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Theme.bg)
    }
  }
}
