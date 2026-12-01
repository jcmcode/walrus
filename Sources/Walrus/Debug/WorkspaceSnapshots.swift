import SwiftUI
import WalrusCore

/// Split-pane layouts in a 1590x890 window: sidebar beside the workspace, with
/// empty threads, a long transcript, a terminal-sized pane and a zoomed pane.
@MainActor
enum WorkspaceSnapshots {
  static func render(_ r: Snapshots.Renderer) {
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
      let m = AppModel(store: Store(
        stateURL: tmp.appendingPathComponent("\(n)-state.json"),
        threadsDir: tmp.appendingPathComponent("\(n)-threads")))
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
  }
}
