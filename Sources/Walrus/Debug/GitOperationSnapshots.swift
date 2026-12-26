import SwiftUI
import WalrusCore

/// The review sheet and what the graph shows around an operation, with hand-made plans: nothing
/// here runs git.
extension GitGraphSnapshots {
  static func renderOperations(_ r: Snapshots.Renderer) {
    let dir = Snapshots.tempDirectory("gitops")
    let model = Snapshots.scratchModel(in: dir)
    let project = Project(name: "walrus", path: "/Users/dev/walrus")
    model.projects = [project]
    var config = WalrusConfig()
    let s = Snapshots.Renderer(dir: r.dir, model: model)
    defer { Theme.apply(r.model.config) }

    for theme in ["dark", "light"] {
      config.appearance = theme
      config.accentHex = ThemePalette.resolve(theme).accentHex
      model.config = config
      Theme.apply(config)
      sheets(s, project, theme)
      screens(s, project, theme)
    }
  }

  private static func chat(_ title: String, _ project: Project) -> ThreadInfo {
    ThreadInfo(projectID: project.id, agent: "claude", title: title, cwd: project.path)
  }

  // MARK: Sheets

  private static func sheets(_ s: Snapshots.Renderer, _ project: Project, _ theme: String) {
    func shot(_ name: String, height: CGFloat, width: CGFloat = 880, _ preview: GitOperationSheet.Preview, asking: GitOperation? = nil) {
      let operation = preview.plan?.operation ?? asking ?? .checkoutCommit("0")
      let request = GitOperationRequest(project: project.id, cwd: project.path, operation: operation)
      s.model.windowWidth = width
      s.shot("git-op-\(name)-\(theme)", CGSize(width: width, height: height), settle: 0.3) {
        GitOperationSheet(request: request, preview: preview)
      }
    }
    let login = chat("Fix the login redirect", project), docs = chat("Write the setup guide", project)

    shot("merge", height: 640, .init(plan: mergePlan(), surroundings: .init(chats: [login, docs], unsaved: ["Login.swift"])))
    if theme == "dark" {
      let wtChat = ThreadInfo(
        projectID: project.id, agent: "claude", title: "Fix the login redirect",
        cwd: project.path + ".worktrees/fix-login", branch: "fix-login", isWorktree: true)
      let archiveReq = GitOperationRequest(
        project: project.id, cwd: wtChat.cwd, operation: mergePlan().operation, sourceThreadID: wtChat.id)
      s.model.windowWidth = 880
      s.shot("git-op-merge-archive-\(theme)", CGSize(width: 880, height: 660), settle: 0.3) {
        GitOperationSheet(
          request: archiveReq,
          preview: .init(
            plan: mergePlan(),
            surroundings: .init(chats: [wtChat], archivableThread: wtChat, archiveEffect: .own)))
      }
    }
    shot("rebase", height: 700, .init(plan: rebasePlan(), surroundings: .init(chats: [login])))
    shot("choice", height: 560, .init(plan: fastForwardPlan(false)))
    shot("choice-label", height: 560, .init(plan: fastForwardPlan(true)))

    var conflict = rebasePlan()
    conflict.conflicts = .init(
      paths: ["Sources/Auth/Login.swift", "Sources/Auth/Session/SessionStore.swift"], commit: "Retry the token refresh once")
    conflict.after = nil
    conflict.marks = [:]
    shot("conflict", height: 680, .init(plan: conflict, surroundings: .init(chats: [login], resolvers: [login, docs])))

    var blocked = mergePlan()
    blocked.blocker = .init("main has uncommitted edits. Commit or discard them first.", fix: .reviewChanges(path: project.path))
    shot("blocked", height: 660, .init(plan: blocked))
    var done = mergePlan()
    done.after = nil
    done.marks = [:]
    done.consequences = []
    done.command = ""
    done.blocker = .init("Already up to date. main has everything in fix-login.", fix: .close)
    done.headline = ""
    shot("up-to-date", height: 420, .init(plan: done))

    shot("new-branch", height: 560, .init(plan: newBranchPlan("dark-mode"), name: "dark-mode"))
    shot("new-branch-empty", height: 520, .init(plan: newBranchPlan("")))
    shot("switch", height: 520, .init(plan: switchPlan()))
    shot("loading", height: 380, .init(), asking: .merge(.init("fix-login"), into: "main", fastForward: false))
    if theme == "dark" {
      shot("running", height: 600, .init(plan: mergePlan(), running: true))
      shot("changed", height: 660, .init(
        plan: mergePlan(), notice: "Something changed while this was open. Nothing was run. Review it again."))
      shot("failed", height: 600, .init(plan: mergePlan(), failure: "The commit hook failed: 2 files need formatting."))
      shot("long", height: 760, .init(plan: longPlan(), surroundings: .init(chats: [login, docs, login, docs])))
      shot("narrow", height: 860, width: 560, .init(plan: rebasePlan()))
    }
  }

  // MARK: The graph around an operation

  private static func screens(_ s: Snapshots.Renderer, _ project: Project, _ theme: String) {
    var (graph, details) = fixtureGraph()
    graph.repoRoot = project.path
    let model = s.model
    model.windowWidth = 1180
    var trees = [GitWorktree(path: project.path), GitWorktree(path: "/Users/dev/walrus.worktrees/acp-wake")]
    trees[0].branch = "feat/oauth-pkce"
    trees[1].branch = "fix/acp-wake"
    func shot(
      _ name: String, _ size: CGSize = CGSize(width: 1180, height: 720), selecting selection: String,
      cwd: String? = nil, tab: GitGraphInspectorTab = .commit, unfinished: GitUnfinishedOperation? = nil
    ) {
      s.shot("git-graph-\(name)-\(theme)", size, settle: 0.3) {
        GitGraphView(
          project: project, cwd: cwd ?? project.path, previewGraph: graph, previewDetails: details,
          initialSelection: selection, tab: tab, worktrees: trees, unfinished: unfinished)
      }
    }
    let current = "a4f91c2000000000000000000000000000000001", main = "8e7d6c5000000000000000000000000000000003"
    let elsewhere = "5f4e3d2000000000000000000000000000000006", plain = "4c3b2a1000000000000000000000000000000007"
    shot("branch-current", selecting: current)
    shot("branch-main", selecting: main)
    shot("branch-elsewhere", selecting: elsewhere, cwd: "/Users/dev/walrus.worktrees/oauth-work")
    shot("plain-commit", selecting: plain)
    shot("terminal-commands", selecting: current, tab: .commands)

    model.threads = [chat("Fix the login redirect", project)]
    shot("unfinished", CGSize(width: 1180, height: 420), selecting: current,
         unfinished: .init(name: "merge", branch: "feat/oauth-pkce", conflicts: ["Sources/Auth/PKCE.swift", "README.md"]))
    model.threads = []

    let plan = mergePlan()
    var result = GitOperationResult(
      message: "Merged fix-login into main. Not pushed.",
      undo: GitUndo(checkout: project.path, kind: .moveBranch("main", old: "a", new: "b"), title: "Undo Merge"))
    model.gitOperationOutcome = GitOperationOutcome(project: project.id, plan: plan, result: result)
    shot("outcome", CGSize(width: 1180, height: 420), selecting: main)
    result.warning = "The post-merge hook failed: npm install exited with 1."
    model.gitOperationOutcome = GitOperationOutcome(project: project.id, plan: plan, result: result)
    shot("outcome-warning", CGSize(width: 620, height: 640), selecting: main)
    model.gitOperationOutcome = nil
  }

  // MARK: Plans

  private static func id(_ n: Int) -> String { String(format: "%07x", 0xa10000 + n * 0x111) + String(repeating: "0", count: 33) }

  private static func graph(
    on current: String, _ commits: [(id: String, parents: [String], subject: String, branches: [String])]
  ) -> GitGraphData {
    let head = commits.first { $0.branches.contains(current) }?.id
    return GitGraph.build(
      commits: commits.map { c in
        GitGraphCommit(
          hash: c.id, parents: c.parents, subject: c.subject, author: "Maya Lin",
          refs: c.branches.map { name in
            name.hasPrefix("origin/")
              ? GitRef(kind: .remote, name: name) : GitRef(kind: .local, name: name, isCurrent: name == current)
          },
          isHead: c.id == head)
      },
      mainBranch: "main", currentBranch: current, headHash: head)
  }

  private typealias Row = (id: String, parents: [String], subject: String, branches: [String])
  /// main and fix-login, three commits apart from where they split.
  private static func login(_ branch: [String], old: Bool = false) -> [Row] {
    [
      (id(13), [id(12)], "Retry the token refresh once", branch),
      (id(12), [id(11)], "Keep the session in the keychain", []),
      (id(11), [id(1)], "Send people back where they were", []),
    ]
  }
  private static func mainRows(_ tip: [String], base: [String] = []) -> [Row] {
    [
      (id(3), [id(2)], "Cache the file index", tip),
      (id(2), [id(1)], "Speed up the diff view", []),
      (id(1), [id(0)], "Add workspace splits", base),
    ]
  }

  static func mergePlan() -> GitOperationPlan {
    var plan = GitOperationPlan(
      operation: .merge(.init("fix-login"), into: "main", fastForward: false), checkout: "/Users/dev/walrus",
      branch: "main", title: "Merge fix-login into main", headline: "Add fix-login's 3 commits to main.",
      actionTitle: "Merge into main", command: "git merge --no-ff fix-login")
    plan.mainBranch = "main"
    plan.before = graph(on: "main", login(["fix-login"]) + mainRows(["main", "origin/main"]))
    plan.after = graph(on: "main",
      [("preview:merge", [id(3), id(13)], "Merge fix-login into main", ["main"])] + login(["fix-login"])
        + mainRows(["origin/main"]))
    plan.marks = ["preview:merge": .new]
    plan.movedBranches = ["main"]
    plan.hiddenCommits = 41
    plan.consequences = [
      .init(.main, label: "main", "Moves forward by 1 merge commit, bringing in 3 commits.", important: true),
      .init(.branch, label: "fix-login", "Stays as it is."),
      .init(.history, label: "History", "No existing commits change."),
      .init(.files, label: "Files", "12 files change in ~/walrus."),
      .init(.remote, label: "Remote", "Nothing leaves this Mac."),
      .init(.undo, label: "Undo", "Undo puts main back at \(id(3).prefix(7))."),
    ]
    return plan
  }

  private static func rebasePlan() -> GitOperationPlan {
    var plan = GitOperationPlan(
      operation: .rebase("fix-login", onto: .init("main")), checkout: "/Users/dev/walrus.worktrees/fix-login",
      branch: "fix-login", title: "Rebase fix-login onto main",
      headline: "Replay fix-login's 2 commits on top of main.", actionTitle: "Rebase fix-login",
      command: "git rebase main")
    plan.mainBranch = "main"
    plan.before = graph(on: "fix-login", login(["fix-login"]) + mainRows(["main"]))
    plan.after = graph(on: "fix-login",
      [
        ("preview:2", ["preview:1"], "Retry the token refresh once", ["fix-login"]),
        ("preview:1", [id(3)], "Send people back where they were", []),
      ] + login([]) + mainRows(["main"]))
    plan.marks = ["preview:1": .copy, "preview:2": .copy, id(13): .replaced, id(12): .skipped, id(11): .replaced]
    plan.movedBranches = ["fix-login"]
    plan.hiddenCommits = 41
    plan.consequences = [
      .init(.main, label: "main", "Doesn't move."),
      .init(.branch, label: "fix-login", "Moves to the last copy, on top of main."),
      .init(.history, label: "History", "2 commits are replaced by copies with new IDs. 1 is already in main.", important: true),
      .init(.files, label: "Files", "5 files change in ~/walrus.worktrees/fix-login."),
      .init(.remote, label: "Remote", "Nothing leaves this Mac."),
      .init(.undo, label: "Undo", "Undo puts fix-login back at \(id(13).prefix(7))."),
    ]
    plan.warnings = ["2 of these commits are already on origin. After the rebase, the next push must be a force push."]
    return plan
  }

  private static func fastForwardPlan(_ fastForward: Bool) -> GitOperationPlan {
    var plan = GitOperationPlan(
      operation: .merge(.init("fix-login"), into: "main", fastForward: fastForward), checkout: "/Users/dev/walrus",
      branch: "main", title: "Merge fix-login into main", headline: "Add fix-login's 3 commits to main.",
      actionTitle: "Merge into main", command: fastForward ? "git merge --ff-only fix-login" : "git merge --no-ff fix-login")
    plan.mainBranch = "main"
    plan.canFastForward = true
    let base: [Row] = [(id(0), [], "Start the project", [])]
    let split: (String) -> [Row] = { [(id(1), [id(0)], "Add workspace splits", $0.isEmpty ? [] : [$0])] }
    plan.before = graph(on: "main", login(["fix-login"]) + split("main") + base)
    plan.after = fastForward
      ? graph(on: "main", login(["fix-login", "main"]) + split("") + base)
      : graph(on: "main",
          [("preview:merge", [id(1), id(13)], "Merge fix-login into main", ["main"])] + login(["fix-login"]) + split("") + base)
    plan.marks = fastForward ? [:] : ["preview:merge": .new]
    plan.movedBranches = ["main"]
    plan.consequences = [
      .init(.main, label: "main", fastForward ? "Moves forward by 3 commits." : "Moves forward by 1 merge commit, bringing in 3 commits.", important: true),
      .init(.history, label: "History", "No existing commits change."),
      .init(.files, label: "Files", "12 files change in ~/walrus."),
      .init(.remote, label: "Remote", "Nothing leaves this Mac."),
      .init(.undo, label: "Undo", "Undo puts main back at \(id(1).prefix(7))."),
    ]
    return plan
  }

  private static func newBranchPlan(_ name: String) -> GitOperationPlan {
    var plan = GitOperationPlan(
      operation: .newBranch(name: name, start: id(3)), checkout: "/Users/dev/walrus", branch: "main",
      title: "New branch", headline: "Start a new line of work from `\(id(3).prefix(7))`.",
      actionTitle: "Create Branch", command: "git switch -c \(name) \(id(3).prefix(7))")
    plan.mainBranch = "main"
    plan.before = graph(on: "main", mainRows(["main"]))
    if name.isEmpty {
      plan.blocker = .init("Enter a name for the branch.")
    } else {
      plan.after = graph(on: name, mainRows(["main", name]))
      plan.movedBranches = [name]
    }
    plan.consequences = [
      .init(.main, label: "main", "Doesn't move."),
      .init(.branch, label: "This folder", "Switches from main to the new branch."),
      .init(.files, label: "Files", "No files change."),
      .init(.remote, label: "Remote", "Nothing leaves this Mac."),
    ]
    plan.warnings = ["Your 3 uncommitted edits come with you."]
    return plan
  }

  private static func switchPlan() -> GitOperationPlan {
    var plan = GitOperationPlan(
      operation: .switchBranch(.init("fix-login")), checkout: "/Users/dev/walrus", branch: "main",
      title: "Switch to fix-login", headline: "Show fix-login in this folder instead of main.",
      actionTitle: "Switch to fix-login", command: "git switch fix-login")
    plan.mainBranch = "main"
    plan.before = graph(on: "main", login(["fix-login"]) + mainRows(["main"]))
    plan.after = graph(on: "fix-login", login(["fix-login"]) + mainRows(["main"]))
    plan.consequences = [
      .init(.main, label: "main", "Doesn't move."),
      .init(.files, label: "Files", "12 files change in ~/walrus."),
      .init(.undo, label: "Undo", "Switch back to main at any time."),
    ]
    return plan
  }

  /// Everything at its longest.
  private static func longPlan() -> GitOperationPlan {
    let branch = "feature/rework-session-restore-after-unexpected-shutdown"
    var plan = mergePlan()
    plan.operation = .merge(.init(branch), into: "main", fastForward: false)
    plan.title = "Merge \(branch) into main"
    plan.headline = "Add \(branch)'s 3 commits to main."
    plan.command = "git merge --no-ff \(branch)"
    let rows: [Row] = [
      (id(13), [id(12)], "Restore every open session, its split layout and its unsent drafts after a shutdown", [branch, "backup/restore", "origin/restore"]),
      (id(12), [id(11)], "Save drafts as they are typed", []), (id(11), [id(1)], "Send people back where they were", []),
    ]
    plan.before = graph(on: "main", rows + mainRows(["main", "origin/main"]))
    plan.after = graph(on: "main",
      [("preview:merge", [id(3), id(13)], "Merge \(branch) into main", ["main"])] + rows + mainRows(["origin/main"]))
    plan.consequences[1].label = branch
    plan.warnings = ["\(branch) has uncommitted edits. They won't be merged."]
    return plan
  }
}
