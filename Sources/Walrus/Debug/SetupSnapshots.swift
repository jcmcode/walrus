import AppKit
import SwiftUI
import WalrusCore

/// The setup checklist for a Mac out of the box, one missing only tmux and one with
/// everything, plus the places that point to it.
@MainActor
enum SetupSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    func report(_ tools: [String: String], agents: [AgentSpec], node: String?) -> SetupReport {
      SetupCheck.run(
        installedAgents: agents,
        probe: SetupCheck.Probe(which: { tools[$0] }, hasDeveloperTools: { false }, nodeVersion: { node }))
    }
    let all = ["git": "/opt/homebrew/bin/git", "tmux": "/opt/homebrew/bin/tmux", "npm": "/opt/homebrew/bin/npm"]
    let agents = AgentSpec.defaults.filter { ["claude", "codex"].contains($0.id) }
    let bare = report(["git": "/usr/bin/git"], agents: [], node: nil)
    var noTmux = all
    noTmux["tmux"] = nil

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-setup-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let m = Snapshots.scratchModel(in: tmp)
    let pr = Snapshots.Renderer(dir: r.dir, model: m)

    m.setupReport = bare
    m.previewInstalledAgents([])
    pr.shot("setup-sheet-bare", CGSize(width: 540, height: 660)) { SetupSheet() }
    pr.shot("setup-welcome", CGSize(width: 760, height: 480)) { EmptyStateView() }
    let project = Project(name: "walrus", path: "/Users/dev/Projects/walrus")
    m.projects = [project]
    pr.shot("setup-new-thread-no-agent", CGSize(width: 520, height: 560)) { NewThreadSheet(project: project) }

    m.previewInstalledAgents(["claude", "codex"])
    m.setupReport = report(noTmux, agents: agents, node: "v24.1.0")
    pr.shot("setup-sheet-tmux", CGSize(width: 540, height: 540)) { SetupSheet() }
    pr.shot("setup-empty-project", CGSize(width: 760, height: 480)) { EmptyStateView() }

    var withGH = all
    withGH["gh"] = "/opt/homebrew/bin/gh"
    m.setupReport = report(withGH, agents: agents, node: "v24.1.0")
    pr.shot("setup-sheet-ready", CGSize(width: 540, height: 480)) { SetupSheet() }

    let command = SetupInstaller.command(bundledScript: "/Applications/Walrus.app/Contents/Resources/install.sh")
    print(command.hasSuffix("--deps-only") && !SetupInstaller.runInTerminal() ? "ok setup installer" : "FAIL setup installer")
  }
}
