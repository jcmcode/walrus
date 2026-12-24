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
    // `WALRUS_CODEMAP_CHECK=window` or `soak` runs only that one.
    switch ProcessInfo.processInfo.environment["WALRUS_CODEMAP_CHECK"] {
    case "window": return CodeMapWindowChecks.run(r)
    case "soak": return CodeMapSoak.run(cwd: cwd)
    default: break
    }
    guard let map = CodeMap.read(cwd: cwd) else { return }
    let project = Project(name: (cwd as NSString).lastPathComponent, path: cwd)
    let named = Project(name: other == nil ? "walrus" : project.name, path: cwd)
    let size = CGSize(width: 1380, height: 860)
    func shot(_ name: String, _ model: CodeMapModel, _ size: CGSize = size) {
      r.shot("code-map-" + name, size, settle: 0.3) { CodeMapView(project: named, model: model) }
    }

    // `WALRUS_CODEMAP_FILES=a.swift,b.swift` draws just those files, to compare arrangements.
    if let files = ProcessInfo.processInfo.environment["WALRUS_CODEMAP_FILES"] {
      for path in files.split(separator: ",").map(String.init) {
        let model = CodeMapModel(cwd: cwd, map: map, at: .file(path))
        let name = "file-" + ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        shot(name, model)
        // Its biggest part, one level in.
        if let part = model.scope.nodes.filter({ if case .part = $0.place { $0.side == .inside } else { false } }).max(by: { $0.size < $1.size }) {
          shot(name + "-part", CodeMapModel(cwd: cwd, map: map, at: part.place))
        }
        if model.scope.hiddenInside > 0 {
          model.toggleAll()
          shot(name + "-all", model, CGSize(width: 1380, height: 2400))
        }
      }
      return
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

    let pointed = CodeMapModel(cwd: cwd, map: map)
    if let node = pointed.scope.nodes.max(by: { $0.size < $1.size }) {
      var lit = false
      // Under the header, and left of the details.
      let at = CodeMapCanvas(model: pointed) {}.center(node.id, in: CGSize(width: size.width - 291, height: size.height - 43 - 29))
      r.shot("code-map-hover", size, settle: 0.3, hoverAt: CGPoint(x: at.x, y: at.y + 43)) {
        CodeMapView(project: named, model: pointed).background { Pointed(model: pointed) { if $0 == node.id { lit = true } } }
      }
      if !lit { Snapshots.record("code map: the pointer over a box didn't light it") }
      print("code map: \(lit ? "PASS" : "FAIL") the pointer lights the box under it")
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

    looks(r, cwd: cwd, map: map, project: named)

    // In as a double click goes, out as Esc does.
    let walk = CodeMapModel(cwd: cwd, map: map)
    var ok = true
    func check(_ what: String, _ passed: Bool) {
      if !passed { ok = false }
      print("code map: \(passed ? "PASS" : "FAIL") \(what)")
    }
    walk.go(to: place("GitGraph.load"))
    check("a function is in its section, file, area and project", walk.trail.count == 5)
    walk.up()
    check("out to the section, with the function selected", walk.selected.map { walk.scope.nodes[$0].title } == "load")
    walk.up()
    check("out to the file, with the section selected", walk.place == .file("Sources/WalrusCore/Git/GitGraph.swift")
      && walk.selected.map { walk.scope.nodes[$0].side } == .inside)
    walk.up()
    check("out to the area, with the file selected", walk.selected.map { walk.scope.nodes[$0].title } == "GitGraph.swift")
    walk.up()
    check("out to the project", walk.place == .root && walk.selected != nil)
    walk.back()
    check("back to the area", walk.trail.count == 2)
    // A big map's screens are worked out in the background. The user can be a step ahead of them.
    let slow = CodeMapModel(cwd: cwd, map: map)
    slow.mostAtOnce = 0
    slow.go(to: .file("Sources/WalrusCore/Git/GitSync.swift"))
    slow.up()
    let area = slow.place
    let deadline = Date().addingTimeInterval(20)
    while slow.trail.last != area, Date() < deadline { Snapshots.spin(0.05) }
    check("in and straight out again before the screen is ready", area == .area("Sources/WalrusCore/Git", loose: false)
      && slow.trail.last == area && slow.selectedNode?.title == "GitSync.swift")
    walk.selected = nil
    walk.move(.right)
    walk.move(.right)
    check("arrow keys move between boxes", walk.selected != nil)
    check("every inside box has one place", root.scope.nodes.allSatisfy { n in
      n.side != .inside || (root.layout.spots[n.id] != nil) != root.layout.apart.contains(n.id) })
    if ok { print("code map: ok") }
    CodeMapWindowChecks.run(r)
    CodeMapSoak.run(cwd: cwd)
    CodeMapInputChecks.run(r.model, project: named, map: map, function: place("GitGraph.load"))
  }

  /// Tells what the pointer lights: by the time a picture is taken its window is gone, and nothing is lit.
  private struct Pointed: View {
    let model: CodeMapModel
    let tell: (Int?) -> Void
    var body: some View { Color.clear.onChange(of: model.hovered) { tell($1) } }
  }

  /// The whole window in a light and a glass theme and at its smallest, with a big file open.
  private static func looks(_ r: Snapshots.Renderer, cwd: String, map: CodeMap, project: Project) {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-map-looks-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let m = Snapshots.scratchModel(in: tmp)
    let chat = ThreadInfo(projectID: project.id, agent: "claude", title: "Tidy the table layout", cwd: cwd, branch: "main")
    m.projects = [project]
    m.threads = [chat]
    m.selection = chat.id
    _ = m.session(for: chat, cachedItems: [])
    let before = m.config
    defer { m.config = before }
    m.gitGraphProject = project.id
    m.graphShowsCode = true
    let model = CodeMapModel(cwd: cwd, map: map, at: .file("Sources/WalrusCore/Session/ThreadSession.swift"))
    model.selected = model.scope.nodes.first { $0.title == "Turns" }?.id
    m.codeMap = model
    let shots = Snapshots.Renderer(dir: r.dir, model: m)
    let light = ThemePalette.all.first { $0.isLight && !$0.isGlass }, glass = ThemePalette.all.first { $0.isGlass }
    for (name, theme) in [("light", light), ("glass", glass)] {
      guard let theme else { continue }
      m.config.appearance = theme.id
      m.config.accentHex = theme.accentHex
      shots.shot("code-map-\(name)", CGSize(width: 1440, height: 860), settle: 0.7) { RootView(git: ChromeGitMonitor()) }
    }
    m.config = before
    // Five columns, which fit from the smallest window up, and six, which don't.
    let six = CodeMapModel(cwd: cwd, map: map, at: .file("Sources/WalrusCore/Git/GitActions.swift"))
    for (name, shown) in [("small-window", model), ("small-window-six", six)] {
      m.codeMap = shown
      for width in [1000, 1180, 1380] {
        shots.shot("code-map-\(name)" + (width == 1000 ? "" : "-\(width)"), CGSize(width: width, height: width == 1000 ? 640 : 760), settle: 0.7) {
          RootView(git: ChromeGitMonitor())
        }
      }
    }
  }
}
