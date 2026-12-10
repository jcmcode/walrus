import SwiftUI
import WalrusCore

/// Terminal/note tabs: the editor in each view mode and the sidebar section (terminal
/// panes aren't rendered: that would start a real shell). Uses fake entries (the store doesn't save during snapshots).
@MainActor
enum ScratchSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let file = r.dir.appendingPathComponent("scratch-sample.md")
    try? ViewerSnapshots.markdown.write(to: file, atomically: true, encoding: .utf8)
    let previous = UserDefaults.standard.string(forKey: "scratchEditorMode")
    for mode in EditorMode.allCases {
      UserDefaults.standard.set(mode.rawValue, forKey: "scratchEditorMode")
      r.shot("scratch-editor-\(mode.rawValue)", CGSize(width: 900, height: 560), settle: 0.5) {
        ScratchEditorView(id: UUID(), path: file.path, context: .pane(active: true, multiple: true, zoomed: false))
      }
    }
    UserDefaults.standard.set(previous, forKey: "scratchEditorMode")

    let store = ScratchStore.shared
    let project = r.model.activeProjectID
    let term = UUID(), note = UUID(), code = UUID()
    store.add(ScratchEntry(item: .terminal(id: term, cwd: "/Users/dev/Projects/walrus"), projectID: project, title: "walrus", windowed: false))
    store.setLiveTitle(term, "npm · walrus")
    store.add(ScratchEntry(item: .editor(id: note, path: nil), projectID: project, title: "Release checklist", windowed: false))
    store.add(ScratchEntry(item: .editor(id: code, path: "/Users/dev/Projects/walrus/Package.swift"), projectID: project, title: "Package.swift", windowed: true))
    r.shot("scratch-sidebar", CGSize(width: 256, height: 140)) {
      ScratchSidebarSection().padding(8).background(Theme.sidebar)
    }
    for id in [term, note, code] { store.remove(id) }
    try? FileManager.default.removeItem(at: file)
  }
}
