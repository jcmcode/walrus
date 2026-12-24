import SwiftUI
import WalrusCore

/// The code map at every level, of Walrus's own source (or the checkout in `WALRUS_CODEMAP`),
/// with checks that going in and out ends up where it should.
@MainActor
enum CodeMapSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().path
    let other = ProcessInfo.processInfo.environment["WALRUS_CODEMAP"]
    let cwd = other ?? here
    guard let map = CodeMap.read(cwd: cwd) else { return }
    let project = Project(name: (cwd as NSString).lastPathComponent, path: cwd)
    let named = Project(name: other == nil ? "walrus" : project.name, path: cwd)
    let size = CGSize(width: 1380, height: 860)
    func shot(_ name: String, _ model: CodeMapModel, _ size: CGSize = size) {
      r.shot("code-map-" + name, size, settle: 0.3) { CodeMapView(project: named, model: model) }
    }

    let root = CodeMapModel(cwd: cwd, map: map)
    shot("project", root)
    root.selected = root.scope.nodes.filter { $0.side == .inside }.max { root.neighbors(of: $0.id).count < root.neighbors(of: $1.id).count }?.id
    shot("project-selected", root)
    shot("narrow", root, CGSize(width: 720, height: 700))
    if other != nil {
      for (n, node) in root.scope.nodes.sorted(by: { $0.size > $1.size }).prefix(2).enumerated() {
        shot("area-\(n)", CodeMapModel(cwd: cwd, map: map, at: node.place))
      }
      return
    }

    shot("area", CodeMapModel(cwd: cwd, map: map, at: .area("Sources/WalrusCore/Git", loose: false)))
    let file = CodeMapModel(cwd: cwd, map: map, at: .file("Sources/Walrus/Views/GitGraph/GitGraphView.swift"))
    shot("file", file)
    file.selected = file.scope.nodes.first { $0.title == "refresh" }?.id
    shot("file-selected", file)
    shot("big-file", CodeMapModel(cwd: cwd, map: map, at: .file("Sources/WalrusCore/Session/ThreadSession.swift")))
    func place(_ title: String) -> CodeMapPlace { map.symbols.indices.first { map.title($0) == title }.map { map.place(of: $0) } ?? .root }
    shot("function", CodeMapModel(cwd: cwd, map: map, at: place("GitGraph.load")))
    shot("type", CodeMapModel(cwd: cwd, map: map, at: place("GitGraphData")))
    let search = CodeMapModel(cwd: cwd, map: map)
    search.query = "worktree"
    shot("search", search)
    shot("empty", CodeMapModel(cwd: cwd, map: CodeMap()))

    // In as a double click goes, out as Esc does.
    let walk = CodeMapModel(cwd: cwd, map: map)
    var ok = true
    func check(_ what: String, _ passed: Bool) {
      if !passed { ok = false }
      print("code map: \(passed ? "PASS" : "FAIL") \(what)")
    }
    walk.go(to: place("GitGraph.load"))
    check("a function is in its file, area and project", walk.trail.count == 4)
    walk.up()
    check("out to the file, with the function selected", walk.place == .file("Sources/WalrusCore/Git/GitGraph.swift")
      && walk.selected.map { walk.scope.nodes[$0].title } == "load")
    walk.up()
    check("out to the area, with the file selected", walk.selected.map { walk.scope.nodes[$0].title } == "GitGraph.swift")
    walk.up()
    check("out to the project", walk.place == .root && walk.selected != nil)
    walk.back()
    check("back to the area", walk.trail.count == 2)
    walk.selected = nil
    walk.move(.right)
    walk.move(.right)
    check("arrow keys move between boxes", walk.selected != nil)
    check("every inside box has one place", root.scope.nodes.allSatisfy { n in
      n.side != .inside || (root.layout.spots[n.id] != nil) != root.layout.apart.contains(n.id) })
    if ok { print("code map: ok") }
    CodeMapInputChecks.run(r.model, project: named, map: map, function: place("GitGraph.load"))
  }
}
