import SwiftUI
import WalrusCore

@MainActor
enum DiffSnapshots {
  static func render(_ r: Snapshots.Renderer) {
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
