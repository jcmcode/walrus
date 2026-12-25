import SwiftUI
import WalrusCore

/// Source Control over a throwaway repository: a branch with staged, edited and new files,
/// the main branch, and a folder without Git.
@MainActor
enum SourceControlSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let tmp = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-scm-\(UUID().uuidString)").resolvingSymlinksInPath()
    defer { try? FileManager.default.removeItem(at: tmp) }
    let repo = tmp.appendingPathComponent("demo").path
    let plain = tmp.appendingPathComponent("plain").path
    func write(_ name: String, _ text: String) {
      try? text.write(toFile: repo + "/" + name, atomically: true, encoding: .utf8)
    }
    func git(_ args: [String]) {
      do { try Snapshots.git(repo, args) } catch { Snapshots.fail("source control: \(error)") }
    }
    for dir in [repo, plain] { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
    git(["init", "-q", "-b", "main"])
    write("App.swift", "let a = 1\n")
    write("Theme.swift", "let b = 2\n")
    git(["add", "."])
    git(["commit", "-qm", "init"])
    git(["checkout", "-qb", "fix-login"])

    let model = Snapshots.scratchModel(in: tmp.appendingPathComponent("state"))
    let project = Project(name: "demo", path: repo)
    model.projects = [project]
    model.threads = []
    let shots = Snapshots.Renderer(dir: r.dir, model: model)

    func shot(_ name: String, _ cwd: String, width: CGFloat, message: String = "") {
      let changes = model.changes(in: cwd)
      changes.isStaticPreview = true
      var done = false
      Task {
        await changes.refresh(force: true)
        done = true
      }
      if !Snapshots.wait(upTo: 15, step: 0.02, until: { done }) { Snapshots.fail("source control: no status") }
      changes.commitMessage = message
      let monitor = ChromeGitMonitor()
      monitor.preview(
        cwd: cwd, summary: changes.notRepo ? nil : GitSyncSummary(changes.status), pr: nil, mainBranch: "main")
      shots.shot(name, CGSize(width: width, height: 720)) {
        SourceControlPanel(cwd: cwd, threadID: nil).environment(monitor)
      }
    }

    write("App.swift", "let a = 10\n")
    git(["add", "App.swift"])
    write("Theme.swift", "let b = 20\n")
    write("Login.swift", "struct Login {}\n")
    shot("source-control", repo, width: 300, message: "Fix the login redirect")
    shot("source-control-narrow", repo, width: 250)
    git(["add", "."])
    git(["commit", "-qm", "work"])
    git(["checkout", "-q", "main"])
    shot("source-control-main", repo, width: 300)
    shot("source-control-norepo", plain, width: 300)
  }
}
