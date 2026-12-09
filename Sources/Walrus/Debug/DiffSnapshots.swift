import SwiftUI
import WalrusCore

@MainActor
enum DiffSnapshots {
  /// Opt-in (`WALRUS_DIFF_LIVE=1` with `WALRUS_SNAPSHOT_ONLY=Diff`): drives a real `DiffModel`
  /// against a throwaway repo, because the model's refresh, branch review and per-hunk paths
  /// are app-side and the test executable can't reach them. Prints `ok diff live` or fails.
  static func checkLive() {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-diff-live-\(UUID().uuidString)").resolvingSymlinksInPath().path
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    func fail(_ what: String) -> Never {
      print("FAIL diff live: \(what)")
      try? FileManager.default.removeItem(atPath: dir)
      exit(EXIT_FAILURE)
    }
    func git(_ args: [String]) {
      let r = Shell.run(
        ["git", "-c", "user.email=fixture@example.invalid", "-c", "user.name=Fixture", "-c", "commit.gpgsign=false"]
          + args, cwd: dir)
      if !r.ok { fail("git \(args.joined(separator: " ")): \(r.stderr)") }
    }
    func write(_ name: String, _ text: String) {
      try? text.write(toFile: dir + "/" + name, atomically: true, encoding: .utf8)
    }
    func wait(_ what: String, _ done: () -> Bool) {
      let deadline = Date().addingTimeInterval(15)
      while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
      if !done() { fail(what) }
    }
    let original = (1...30).map { "line \($0)" }.joined(separator: "\n") + "\n"
    let edited = original.replacingOccurrences(of: "line 2\n", with: "line two\n")
      .replacingOccurrences(of: "line 28\n", with: "line twenty-eight\n")
    git(["init", "-q", "-b", "main"])
    write("f.txt", original)
    write("g.txt", "g\n")
    git(["add", "."])
    git(["commit", "-qm", "init"])
    git(["checkout", "-qb", "feat"])
    write("g.txt", "g\ncommitted on the branch\n")
    git(["commit", "-qam", "edit g"])
    write("f.txt", edited)

    let m = DiffModel(cwd: dir)
    func refresh() {
      var done = false
      Task {
        await m.refresh(force: true)
        done = true
      }
      wait("refresh") { done }
    }
    func hunkRows() -> [Int] { (m.diff?.rows ?? []).indices.filter { m.diff?.rows[$0].kind == .hunk } }
    func settle() { wait("git action") { !m.refreshing } }

    refresh()
    wait("first diff") { hunkRows().count == 2 }
    if m.branchBase?.label != "main" { fail("no base on a branch with a commit") }
    if m.selected?.id != "unstaged:f.txt" { fail("selection \(m.selection ?? "nil")") }

    // Stage the second hunk, then unstage it from the staged diff.
    m.applyHunk(at: hunkRows()[1], .stage)
    wait("stage hunk") { m.stagedCount == 1 && hunkRows().count == 1 }
    settle()
    guard let staged = m.sections[.staged]?.first else { fail("no staged row") }
    m.select(staged)
    wait("staged diff") { m.selected?.area == .staged && hunkRows().count == 1 }
    if m.diff?.rows.contains(where: { $0.text == "line twenty-eight" }) != true { fail("wrong hunk staged") }
    m.applyHunk(at: 0, .stage)
    if m.error == nil { fail("staging a staged hunk was allowed") }
    m.error = nil
    m.applyHunk(at: 0, .unstage)
    wait("unstage hunk") { m.stagedCount == 0 && m.selected?.area == .unstaged && hunkRows().count == 2 }
    settle()

    // Discard asks first; a patch that went stale fails and leaves the file alone.
    m.applyHunk(at: hunkRows()[0], .discard)
    guard let pending = m.pendingHunkDiscard else { fail("discard did not ask") }
    if (try? String(contentsOfFile: dir + "/f.txt", encoding: .utf8)) != edited { fail("discard ran unconfirmed") }
    let moved = edited.replacingOccurrences(of: "line two", with: "line II")
    write("f.txt", moved)
    m.discardHunk(pending)
    wait("stale discard error") { m.error != nil }
    if (try? String(contentsOfFile: dir + "/f.txt", encoding: .utf8)) != moved { fail("stale discard changed the file") }
    m.error = nil
    settle()
    wait("reloaded diff") { m.diff?.rows.contains { $0.text == "line II" } == true }
    m.pendingHunkDiscard = nil
    m.applyHunk(at: hunkRows()[0], .discard)
    guard let fresh = m.pendingHunkDiscard else { fail("discard did not ask again") }
    m.pendingHunkDiscard = nil
    m.discardHunk(fresh)
    wait("discard hunk") { hunkRows().count == 1 && m.error == nil }
    settle()
    if (try? String(contentsOfFile: dir + "/f.txt", encoding: .utf8))
      != original.replacingOccurrences(of: "line 28\n", with: "line twenty-eight\n")
    {
      fail("discard removed the wrong hunk")
    }

    // Branch review: committed and uncommitted files together, read-only.
    m.setMode(.branch)
    wait("branch list") { m.branchLoaded && m.branchFiles.map(\.path) == ["f.txt", "g.txt"] && m.diff != nil }
    guard let c = m.selected, let d = m.diff else { fail("no branch selection") }
    if m.hunkOps(c, d) != .none { fail("branch review offers hunk actions") }
    m.applyHunk(at: 0, .stage)
    if m.error == nil { fail("branch review staged a hunk") }
    m.error = nil
    m.select(m.branchFiles[1])
    wait("committed file diff") { m.diff?.rows.contains { $0.text == "committed on the branch" } == true }
    // Committing the rest leaves the working tree clean and the review intact.
    git(["commit", "-qam", "edit f"])
    refresh()
    wait("clean tree, branch kept") {
      m.status.files.isEmpty && m.mode == .branch && m.branchFiles.count == 2 && m.selected?.path == "g.txt"
    }
    m.setMode(.workingTree)
    if m.selected != nil || m.diff != nil { fail("working tree view kept a branch row") }
    m.setMode(.branch)
    wait("back to branch") { m.selected?.path == "g.txt" && m.diff != nil }
    // On the base branch there is nothing to review: the toggle goes and the mode falls back.
    git(["checkout", "-q", "main"])
    refresh()
    wait("no base on main") { m.branchBase == nil && m.mode == .workingTree }
    print("ok diff live")
  }

  static func render(_ r: Snapshots.Renderer) {
    if ProcessInfo.processInfo.environment["WALRUS_DIFF_LIVE"] != nil { checkLive() }
    let dm = DiffModel(cwd: "/Users/dev/walrus")
    dm.isStaticPreview = true
    dm.loaded = true
    dm.status = GitStatus()
    dm.status.branch = "feat/ui-polish"
    dm.status.ahead = 2
    dm.status.behind = 0
    dm.status.upstream = "origin/feat/ui-polish"
    dm.status.files = [
      GitFileChange(path: "Sources/Walrus/Theme/Theme.swift", area: .staged, status: "M"),
      GitFileChange(path: "Sources/Walrus/Views/Files/FilesPanel.swift", area: .staged, status: "A"),
      GitFileChange(path: "Sources/Walrus/Views/Chat/ComposerView.swift", area: .unstaged, status: "M"),
      GitFileChange(path: "Sources/Walrus/Views/SidebarView.swift", area: .unstaged, status: "M"),
      GitFileChange(path: "Sources/Walrus/Theme/SyntaxHighlight.swift", area: .untracked, status: "?"),
    ]
    dm.stats = [
      "staged:Sources/Walrus/Theme/Theme.swift": [34, 8],
      "staged:Sources/Walrus/Views/Files/FilesPanel.swift": [290, 0],
      "unstaged:Sources/Walrus/Views/Chat/ComposerView.swift": [86, 22],
      "unstaged:Sources/Walrus/Views/SidebarView.swift": [124, 41],
    ]
    dm.pr = PullRequest(
      number: 42, title: "Redesign dark dev-tool UI & add Files panel", state: "OPEN",
      url: "https://github.com/example/walrus/pull/42", ci: .passing)
    dm.selection = dm.firstChange?.id
    dm.commitMessage = "Polish dark theme tokens and Files panel"
    dm.diff = DiffPresentation(Git.parseDiff(
      """
      diff --git a/Sources/Walrus/Theme/Theme.swift b/Sources/Walrus/Theme/Theme.swift
      @@ -31,9 +31,12 @@ enum Theme {
         static let diffAddBg = Color(hex: 0x4ADE80).opacity(0.11)
         static let diffDelBg = Color(hex: 0xF87171).opacity(0.11)
      -  @MainActor static var accent = Color(hex: 0x7C9CFF)
      +  static let diffHunkBg = Color(hex: 0x60A5FA).opacity(0.09)
      +
      +  @MainActor static var accent: Color {
      +    get { ThemeState.shared.accent }
      +    set { ThemeState.shared.accent = newValue }
      +  }
      """))

    dm.branchBase = BranchBase(sha: "3f9c2d17a4b85e6019c7d2f4a8b3e5c6d7f80912", label: "main")

    r.shot("diff", CGSize(width: 460, height: 740)) {
      DiffPanel(model: dm)
    }

    // Branch review: the working tree is clean, the agent's commits are still readable.
    let bm = DiffModel(cwd: "/Users/dev/walrus")
    bm.isStaticPreview = true
    bm.loaded = true
    bm.status = GitStatus()
    bm.status.branch = "feat/ui-polish"
    bm.status.ahead = 3
    bm.branchBase = dm.branchBase
    bm.setMode(.branch)
    bm.branchFiles = [
      GitFileChange(path: "Sources/Walrus/Theme/Theme.swift", area: .unstaged, status: "M"),
      GitFileChange(path: "Sources/Walrus/Views/Files/FilesPanel.swift", area: .unstaged, status: "A"),
      GitFileChange(
        path: "Sources/Walrus/Views/Chat/ComposerBar.swift", origPath: "Sources/Walrus/Views/Chat/Composer.swift",
        area: .unstaged, status: "R"),
      GitFileChange(path: "Sources/Walrus/Views/OldPanel.swift", area: .unstaged, status: "D"),
      GitFileChange(path: "notes/todo.md", area: .untracked, status: "?"),
    ]
    bm.branchStats = [
      "unstaged:Sources/Walrus/Theme/Theme.swift": [34, 8],
      "unstaged:Sources/Walrus/Views/Files/FilesPanel.swift": [290, 0],
      "unstaged:Sources/Walrus/Views/Chat/ComposerBar.swift": [12, 4],
      "unstaged:Sources/Walrus/Views/OldPanel.swift": [0, 118],
    ]
    bm.branchLoaded = true
    bm.selection = bm.branchFiles.first?.id
    bm.diff = dm.diff
    bm.diffLoading = false
    r.shot("diff-branch", CGSize(width: 460, height: 560)) {
      DiffPanel(model: bm)
    }

    r.shot("diff-comment", CGSize(width: 380, height: 110)) {
      DiffCommentPreview()
    }

    let sampleFiles = [
      "Package.swift",
      "README.md",
      "Sources/Walrus/AppModel.swift",
      "Sources/Walrus/Theme/Theme.swift",
      "Sources/Walrus/Theme/SyntaxHighlight.swift",
      "Sources/Walrus/Views/Files/FilesPanel.swift",
      "Sources/Walrus/Views/Chat/ComposerView.swift",
      "Sources/WalrusCore/Files/FileIndex.swift",
    ]
    let sampleSwift = """
      import SwiftUI

      /// Design tokens for walrus: a dark, dense, dev-tool look.
      enum Theme {
        static let bg = Color(hex: 0x0D0D0F)
        static let sidebar = Color(hex: 0x111113)
        static let panel = Color(hex: 0x161618)

        static func agentColor(_ id: String) -> Color {
          switch id {
          case "claude": Color(hex: 0xE58A5C)
          case "codex": Color(hex: 0x5EC4B6)
          case "agy": Color(hex: 0xA78BFA)
          default: textDim
          }
        }
      }
      """
    r.shot("files", CGSize(width: 460, height: 740)) {
      FilesPanel(
        cwd: "/Users/dev/walrus", threadID: UUID(),
        previewFiles: sampleFiles,
        previewSelected: "Sources/Walrus/Theme/Theme.swift",
        previewContent: sampleSwift
      )
    }
  }
}
