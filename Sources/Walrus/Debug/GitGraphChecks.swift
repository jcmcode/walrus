import AppKit
import SwiftUI
import WalrusCore

/// Clicks and types in the branch graph in an invisible window, and loads one branch of a
/// throwaway repository (part of `WALRUS_SNAPSHOT_ONLY=GitGraph`). Prints `git graph: ok` or a
/// `FAIL` line per problem.
@MainActor
enum GitGraphChecks {
  static func run() {
    var failures: [String] = []
    func expect(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-graph-check-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

    let project = Project(name: "walrus", path: "/Users/dev/Projects/walrus")
    let (graph, details) = GitGraphSnapshots.fixtureGraph()
    let model = GitGraphModel(cwd: project.path, previewGraph: graph, previewDetails: details)
    let size = CGSize(width: 1000, height: 640)
    let view = GitGraphView(project: project, cwd: project.path, previewGraph: graph, previewModel: model)
    let window = Snapshots.hiddenWindow(
      NSHostingView(rootView: view.environment(Snapshots.scratchModel(in: tmp))), size: size)
    window.ignoresMouseEvents = false
    Snapshots.spin(0.3)
    var selected: String { String((model.selectedHash ?? "").prefix(7)) }

    func click(lane: Int, row: Int) {
      // Below the header, the branch bar, their hairlines and the graph's top padding.
      let x = GitGraphStyle.leftPadding + CGFloat(lane) * GitGraphStyle.laneSpacing(for: graph.laneCount)
      let y = 82 + (CGFloat(row) + 0.5) * GitGraphStyle.rowHeight
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        guard let e = NSEvent.mouseEvent(
          with: type, location: NSPoint(x: x, y: size.height - y), modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
          eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { return }
        window.sendEvent(e)
      }
      Snapshots.spin(0.3)
    }
    func arrow(down: Bool, _ flags: NSEvent.ModifierFlags = []) {
      let key = String(UnicodeScalar(down ? NSDownArrowFunctionKey : NSUpArrowFunctionKey)!)
      if let e = Snapshots.keyDown(key, code: down ? 125 : 126, flags, in: window) { window.sendEvent(e) }
      Snapshots.spin(0.1)
    }

    click(lane: 2, row: 5)
    expect(selected == "5f4e3d2", "a click on a commit's dot selected \(selected)")
    click(lane: 1, row: 5)
    expect(selected == "d2e4f68", "a click on a passing line went to \(selected)")
    click(lane: 0, row: 4)
    expect(selected == "8e7d6c5", "a click on main's line went to \(selected)")
    arrow(down: true, .option)
    expect(selected == "4c3b2a1", "⌥↓ on main went to \(selected)")
    arrow(down: true)
    expect(selected == "2b1a9f8", "↓ went to \(selected)")
    arrow(down: false, .option)
    expect(selected == "4c3b2a1", "⌥↑ on main went to \(selected)")
    window.contentView = nil
    window.close()

    // A real load: narrowing to one branch lands on its latest commit, and back shows all.
    let repo = tmp.appendingPathComponent("repo").path
    func git(_ args: String...) {
      _ = Shell.run(["git", "-C", repo, "-c", "user.name=T", "-c", "user.email=t@example.com"] + args)
    }
    _ = Shell.run(["git", "init", "-q", "-b", "main", repo])
    git("commit", "-q", "--allow-empty", "-m", "base")
    for branch in ["one", "two"] {
      git("checkout", "-q", "-b", branch, "main")
      git("commit", "-q", "--allow-empty", "-m", branch)
    }
    let live = GitGraphModel(cwd: repo)
    func load(_ what: String, _ start: () -> Void) {
      start()
      expect(Snapshots.wait(upTo: 10, step: 0.05) { !live.loading }, "\(what) never finished")
    }
    load("loading") { live.refresh() }
    expect(live.graph?.nodes.count == 3, "loaded \(live.graph?.nodes.count ?? 0) commits instead of 3")
    load("showing one branch") { live.show(.branch(name: "one", isRemote: false)) }
    expect(live.graph?.nodes.count == 2, "one branch shows \(live.graph?.nodes.count ?? 0) commits instead of 2")
    expect(live.selectedNode?.commit.subject == "one", "showing one branch didn't select its latest commit")
    load("hiding remotes") { live.toggleRemotes() }
    expect(live.graph?.scope == .branch(name: "one", isRemote: false), "hiding remotes showed every branch again")
    // The old graph stays on screen while the new one loads, so its selection has to as well.
    live.show(.branch(name: "two", isRemote: false))
    expect(live.selectedNode?.commit.subject == "one", "the selection moved before the branch was loaded")
    expect(Snapshots.wait(upTo: 10, step: 0.05) { !live.loading }, "showing another branch never finished")
    expect(live.selectedNode?.commit.subject == "two", "showing another branch didn't select its latest commit")
    load("showing all branches") { live.show(.all) }
    expect(live.graph?.nodes.count == 3, "showing all branches didn't bring them back")
    expect(live.selectedNode?.commit.subject == "two", "showing all branches lost the selection")
    live.cancel()

    if failures.isEmpty { return print("git graph: ok") }
    for f in failures {
      print("FAIL git graph: \(f)")
      Snapshots.record("git graph: \(f)")
    }
  }
}
