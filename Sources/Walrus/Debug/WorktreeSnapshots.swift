import SwiftUI
import WalrusCore

@MainActor enum WorktreeSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-sidebar-\(UUID())")
    defer { try? FileManager.default.removeItem(at: temporary) }
    let model = Snapshots.scratchModel(in: temporary)
    let project = Project(name: "atlas", path: "/tmp/atlas")
    let branches = ["fix/cache", "docs/export", "feature/keyboard-navigation", "fix/layout", "perf/index"]
    var rows: [WorktreeSummary] = []
    var chats: [ThreadInfo] = []
    for (i, branch) in branches.enumerated() {
      let path = "/tmp/atlas.worktrees/" + branch.replacingOccurrences(of: "/", with: "__")
      var tree = GitWorktree(path: path)
      tree.branch = branch
      var row = WorktreeSummary(tree)
      row.base = "trunk"
      row.baseTip = "base"
      row.ahead = i == 0 ? 0 : 2
      row.behind = 1
      row.managed = true
      row.bytes = [2_400_000_000, 624_000_000, 3_120_000_000, 805_000_000, 966_000_000][i]
      row.merged = i == 0
      row.dirty = i == 3
      if i == 2 { row.conflicts = ["Sources/Navigation.swift", "Tests/KeyTests.swift"] }
      if i != 1 {
        var thread = ThreadInfo(projectID: project.id, agent: "codex", title: ["Fix disk cache", "", "Keyboard navigation",
          "Fix narrow windows", "Speed up the index"][i], cwd: path, branch: branch, isWorktree: true)
        thread.archived = i == 0
        chats.append(thread)
        row.users = [thread.id]
        row.owner = thread.id
        row.chat = thread.id
      }
      rows.append(row)
    }
    model.projects = [project]
    model.threads = chats
    model.selection = chats[1].id
    model.session(for: chats[3], cachedItems: []).status = .working
    let renderer = Snapshots.Renderer(dir: r.dir, model: model)
    func sidebar(_ open: Bool) -> SidebarView {
      var view = SidebarView(allProjectsOverride: false)
      view.worktreePreview = (rows, open)
      return view
    }
    renderer.shot("worktrees-collapsed", CGSize(width: Theme.sidebarDefaultWidth, height: 440)) { sidebar(false) }
    renderer.shot("worktrees-expanded", CGSize(width: Theme.sidebarDefaultWidth, height: 600)) { sidebar(true) }
    renderer.shot("worktrees-narrow", CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 600)) { sidebar(true) }
    var facts = MergePlan.Facts(worktree: rows[2].id, mainRepo: project.path)
    facts.branch = rows[2].name
    facts.base = "trunk"
    facts.mainBranch = facts.base
    facts.ahead = 2
    facts.tip = "branch"
    facts.baseTip = "base"
    facts.conflicts = rows[2].conflicts
    let plan = MergePlan(facts)
    let alert = AppModel.mergeAlert(plan, changed: false, hasChat: true)
    let noChat = AppModel.mergeAlert(plan, changed: false, hasChat: false)
    if alert.buttons.map(\.title) == ["Ask Agent to Resolve…", "Cancel"], noChat.buttons.map(\.title) == ["OK"],
      facts.conflicts.allSatisfy(alert.informativeText.contains) {
      print("PASS worktrees conflict confirmation")
    } else { Snapshots.record("FAIL worktrees conflict confirmation") }
    renderer.shot("worktrees-merge-confirmation", CGSize(width: 420, height: 214)) {
      VStack(alignment: .leading, spacing: 14) {
        Text(alert.messageText).font(.headline)
        Text(alert.informativeText).font(.body)
        HStack {
          Spacer()
          ForEach(alert.buttons.reversed(), id: \.title) { button in Button(button.title) {} }
        }
      }.padding(20)
    }
    let target = chats[1].id
    model.selection = chats[2].id
    model.insertIntoComposer("Keep my draft", thread: target, focus: false)
    model.openWorktreeChat(target, inserting: plan.resolutionRequest)
    let draft = model.drafts[target] ?? ""
    if model.selection == target, draft.hasPrefix("Keep my draft"), draft.contains("Do not push."),
      model.existingSession(target)?.isBusy != true {
      print("PASS worktrees resolution opens chat and preserves draft")
    } else { Snapshots.record("FAIL worktrees resolution draft") }
    model.store.flush()
  }
}
