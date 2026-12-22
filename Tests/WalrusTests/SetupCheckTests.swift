import Foundation
import WalrusCore

func setupCheckTests(_ t: T) throws {
  func probe(_ tools: [String: String], developerTools: Bool = true, node: String? = nil) -> SetupCheck.Probe {
    SetupCheck.Probe(which: { tools[$0] }, hasDeveloperTools: { developerTools }, nodeVersion: { node })
  }
  let claude = AgentSpec.defaults.first { $0.id == "claude" }!
  let native = AgentSpec.defaults.first { $0.npmPackage == nil }!

  // A Mac out of the box: only Apple's git stub, which is not git.
  let bare = SetupCheck.run(
    installedAgents: [], probe: probe(["git": "/usr/bin/git"], developerTools: false))
  t.eq(bare.problems.map(\.tool), [.agent, .node, .git, .tmux, .gh])
  t.eq(bare.needsAttention.map(\.tool), [.agent, .node, .git, .tmux])
  t.expect(bare.isBlocked)
  t.eq(bare.headline, "Walrus needs a coding agent, Node.js 22+ and git")
  t.eq(bare.items.first { $0.tool == .git }?.fixCommand, "xcode-select --install")

  // The stub counts once the Command Line Tools are there; Homebrew's git always does.
  let all = ["git": "/usr/bin/git", "tmux": "/opt/homebrew/bin/tmux", "npm": "/opt/homebrew/bin/npm", "gh": "/opt/homebrew/bin/gh"]
  let ready = SetupCheck.run(installedAgents: [claude], probe: probe(all, node: "v24.1.0"))
  t.eq(ready.problems.map(\.tool), [])
  t.eq(ready.headline, nil)
  t.expect(!ready.isBlocked)
  t.eq(ready.items.first?.state, .ready("Claude"))
  let brewGit = SetupCheck.run(
    installedAgents: [claude], probe: probe(["git": "/opt/homebrew/bin/git"], developerTools: false))
  t.expect(brewGit.items.first { $0.tool == .git }?.isReady == true)

  // tmux alone is a nudge, not a block; gh alone is nothing.
  var noTmux = all
  noTmux["tmux"] = nil
  noTmux["gh"] = nil
  let nudge = SetupCheck.run(installedAgents: [claude], probe: probe(noTmux, node: "v22.0.0"))
  t.eq(nudge.needsAttention.map(\.tool), [.tmux])
  t.expect(!nudge.isBlocked)
  t.eq(nudge.headline, "Walrus works better with tmux")
  var noGH = all
  noGH["gh"] = nil
  t.eq(SetupCheck.run(installedAgents: [claude], probe: probe(noGH, node: "v22.0.0")).headline, nil)

  // Old Node, and Node without npm, both stop Claude's adapter.
  let old = SetupCheck.run(installedAgents: [claude], probe: probe(all, node: "v18.20.4"))
  t.eq(old.items.first { $0.tool == .node }?.state, .outdated("v18.20.4"))
  t.eq(old.items.first { $0.tool == .node }?.fixCommand, "brew upgrade node")
  t.expect(old.isBlocked)
  var noNpm = all
  noNpm["npm"] = nil
  t.eq(SetupCheck.run(installedAgents: [claude], probe: probe(noNpm, node: "v24.1.0")).items[1].state, .missing)

  // An agent that speaks ACP itself doesn't need Node.
  let nativeOnly = SetupCheck.run(installedAgents: [native], probe: probe(all))
  t.eq(nativeOnly.needsAttention.map(\.tool), [])
  t.expect(!nativeOnly.isBlocked)
}
