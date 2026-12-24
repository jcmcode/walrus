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
    model.worktreeChanges.pending = [Git.RemovalNotice(project: project.path, path: project.path + ".worktrees/topic",
      message: "Move the other folder aside, then choose Try Again.", reveal: project.path + ".worktrees"),
      Git.RemovalNotice(project: project.path, path: project.path + ".worktrees/deleted",
        message: "If it is gone for good, choose Dismiss.", reveal: project.path, record: "synthetic"),
      Git.RemovalNotice(project: project.path, path: project.path + ".worktrees/on-a-disk",
        message: "Check that the right disk is connected.", reveal: project.path + "-disk", record: "synthetic", diskMissing: true)]
    renderer.shot("worktrees-recovery", CGSize(width: Theme.sidebarWidthRange.lowerBound, height: 560)) { sidebar(false) }
    model.worktreeChanges.pending = []
    var facts = MergePlan.Facts(worktree: rows[2].id, mainRepo: project.path)
    facts.branch = rows[2].name
    facts.base = "trunk"
    facts.mainBranch = facts.base
    facts.ahead = 2
    facts.tip = "branch"
    facts.baseTip = "base"
    facts.conflicts = rows[2].conflicts
    let plan = MergePlan(facts)
    var review = GitGraphSnapshots.mergePlan()
    review.conflicts = .init(paths: facts.conflicts)
    review.after = nil
    review.marks = [:]
    let request = GitOperationRequest(project: project.id, cwd: project.path, operation: review.operation)
    let resolver = ThreadInfo(projectID: project.id, agent: "codex", title: "Fix login", cwd: project.path + ".worktrees/fix-login",
                              branch: "fix-login", isWorktree: true)
    model.gitOperationRequest = request
    let noChat = model.conflictResolvers(review).isEmpty
    model.threads.append(resolver)
    let resolvers = model.conflictResolvers(review)
    if noChat, !review.canRun, resolvers.map(\.id) == [resolver.id], let draft = ConflictRequest(review),
      facts.conflicts.allSatisfy(draft.text.contains) {
      print("PASS worktrees conflict confirmation")
    } else { Snapshots.record("FAIL worktrees conflict confirmation") }
    model.windowWidth = 880
    renderer.shot("worktrees-merge-confirmation", CGSize(width: 880, height: 680)) {
      GitOperationSheet(request: request, preview: .init(plan: review, surroundings: .init(resolvers: resolvers)))
    }
    model.gitOperationRequest = nil
    model.threads.removeLast()
    let target = chats[1].id
    model.selection = chats[2].id
    model.insertIntoComposer("Keep my draft", thread: target, focus: false)
    facts.conflicts = []
    if model.resolveWorktreeConflict(MergePlan(facts), chat: target)?.contains("no longer") == true,
      model.drafts[target] == "Keep my draft", model.selection == chats[2].id {
      print("PASS worktrees stale conflict feedback")
    } else { Snapshots.record("FAIL worktrees stale conflict") }
    _ = model.resolveWorktreeConflict(plan, chat: target)
    let draft = model.drafts[target] ?? ""
    if model.selection == target, draft.hasPrefix("Keep my draft"), draft.contains("Do not push."),
      model.existingSession(target)?.isBusy != true {
      print("PASS worktrees resolution opens chat and preserves draft")
    } else { Snapshots.record("FAIL worktrees resolution draft") }
    var child = ThreadInfo(projectID: project.id, agent: "codex", cwd: rows[0].id,
                           parentThreadID: chats[0].id, subagentDepth: 1)
    child.archived = true
    model.threads.append(child)
    model.openWorktreeChat(child.id)
    if model.threadInfo(for: chats[0].id)?.archived == false, model.threadInfo(for: child.id)?.archived == false,
      SubagentNavigator.shared.ownerThreadID == chats[0].id {
      print("PASS worktrees archived child and owner")
    } else { Snapshots.record("FAIL worktrees archived child") }
    SubagentNavigator.shared.close()

    let changes = model.worktreeChanges
    let before = changes.membership
    let unrelated = UUID()
    changes.repositories[project.id] = "atlas"
    changes.repositories[unrelated] = "other"
    let woke = DispatchSemaphore(value: 0)
    withObservationTracking { _ = changes[project: project.id] } onChange: { woke.signal() }
    let other = ThreadInfo(projectID: unrelated, agent: "codex", cwd: rows[0].id, isWorktree: true)
    model.threads.append(other)
    model.threads[model.threads.count - 1].title = "Updated title"
    let added = changes.membership == before + 1
    model.threads[model.threads.count - 1].cwd = rows[1].id
    model.threads.removeLast()
    changes.refresh(unrelated)
    let first = WorktreeMeasurement(), second = WorktreeMeasurement()
    withObservationTracking { _ = first.bytes } onChange: { woke.signal() }
    second.bytes = 500
    if added, changes.membership == before + 3, woke.wait(timeout: .now()) == .timedOut {
      print("PASS worktrees cross-project membership, scoped counts and sizes")
    } else { Snapshots.record("FAIL worktrees refresh scope") }
    changes.repositories[unrelated] = "atlas"
    changes.refresh(unrelated)
    if woke.wait(timeout: .now()) == .success {
      print("PASS worktrees shared repository refresh")
    } else { Snapshots.record("FAIL worktrees shared repository refresh") }
    model.store.flush()
  }
}
