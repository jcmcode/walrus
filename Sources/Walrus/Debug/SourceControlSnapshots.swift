import SwiftUI
import WalrusCore

/// Source Control over a throwaway repository: a branch with staged, edited and new files,
/// the main branch, and a folder without Git.
@MainActor
enum SourceControlSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let tmp = Snapshots.tempDirectory("scm")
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

    func shot(_ name: String, _ cwd: String, width: CGFloat, message: String = "", pr: PullRequest? = nil) {
      let changes = model.changes(in: cwd)
      changes.isStaticPreview = true
      if Snapshots.result(upTo: 15, step: 0.02, of: { await changes.refresh(force: true) }) == nil {
        Snapshots.fail("source control: no status")
      }
      changes.commitMessage = message
      let monitor = ChromeGitMonitor()
      monitor.preview(
        cwd: cwd, summary: changes.notRepo ? nil : GitSyncSummary(changes.status), pr: pr, mainBranch: "main")
      shots.shot(name, CGSize(width: width, height: 720)) {
        SourceControlPanel(cwd: cwd, threadID: nil).environment(monitor)
      }
    }

    write("App.swift", "let a = 10\n")
    git(["add", "App.swift"])
    write("Theme.swift", "let b = 20\n")
    write("Login.swift", "struct Login {}\n")
    shot("source-control", repo, width: 300, message: "Fix the login redirect")
    shot(
      "source-control-pr-checks", repo, width: 300, message: "Fix the login redirect",
      pr: PullRequest(
        number: 42, title: "Fix the login redirect", state: "OPEN",
        url: "https://github.com/example/walrus/pull/42", ci: .failing))
    shot("source-control-narrow", repo, width: 250)
    git(["add", "."])
    git(["commit", "-qm", "work"])
    git(["checkout", "-q", "main"])
    shot("source-control-main", repo, width: 300)
    shot("source-control-norepo", plain, width: 300)
  }
}
