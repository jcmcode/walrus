import Foundation
import WalrusCore

func gitGraphLineTests(_ t: T) throws {
  func c(_ hash: String, _ parents: [String] = [], _ subject: String = "x", refs: [GitRef] = []) -> GitGraphCommit {
    GitGraphCommit(hash: hash, parents: parents, subject: subject, refs: refs)
  }
  // main: m4 (merges u2) - m3 - m2 - m1. `ui` was deleted after its merge. b1 sits on a1.
  let graph = GitGraph.build(
    commits: [
      c("b111111", ["a111111"], refs: [GitRef(kind: .local, name: "feat/b")]),
      c("a111111", ["m333333"], refs: [GitRef(kind: .local, name: "feat/a")]),
      c("m444444", ["m333333", "e222222"], "Merge branch 'ui' into main",
        refs: [GitRef(kind: .local, name: "main"), GitRef(kind: .local, name: "same-as-main")]),
      c("e222222", ["e111111"]),
      c("e111111", ["m222222"]),
      c("m333333", ["m222222"]),
      c("m222222", ["m111111"]),
      c("m111111"),
    ], mainBranch: "main")
  func node(_ hash: String) -> GitGraphNode { graph.node(hash)! }

  // Names: from the merge message when the branch is gone, and the nearest one when stacked.
  t.eq(node("e111111").lineName, "ui")
  t.eq(node("b111111").lineName, "feat/b")
  t.eq(node("a111111").lineName, "feat/a")
  t.eq(node("m444444").lineName, "main")

  let merged = graph.connections(of: node("e111111"))
  t.eq(merged.commitCount, 2)
  t.eq(merged.startedFrom?.id, "m222222")
  t.eq(merged.mergedBy?.id, "m444444")
  t.eq(merged.children.map(\.id), ["e222222"])
  t.eq(graph.connections(of: node("a111111")).mergedBy, nil)
  let onMain = graph.connections(of: node("m333333"))
  t.eq(onMain.mergedBy, nil)
  t.eq(onMain.startedFrom, nil)
  t.eq(onMain.children.map(\.id), ["a111111", "m444444"])

  // The line's edges: its own commit, the fork into main and the merge into main.
  let ui = node("e111111")
  let edges = graph.edges(ofLine: ui.colorIndex)
  t.eq(edges.count, 3)
  t.eq(edges.filter(\.isMerge).count, 1)
  t.expect(graph.edges(ofLine: 0).allSatisfy { !$0.isMerge && $0.fromLane == 0 })

  // On main's third commit, the ui line passes by in its own lane; beyond the lanes is nothing.
  t.eq(graph.line(atRow: node("m333333").row, lane: ui.lane), ui.colorIndex)
  t.eq(graph.line(atRow: node("m333333").row, lane: 0), 0)
  t.eq(graph.line(atRow: node("m111111").row, lane: ui.lane), nil)
  t.eq(graph.line(atRow: 99, lane: 0), nil)

  t.eq(graph.neighborOnLine(of: node("m444444"), newer: false)?.id, "m333333")
  t.eq(graph.neighborOnLine(of: node("e222222"), newer: true), nil)

  // A later merge of the same branch is not what brought an older commit in.
  let twice = GitGraph.build(
    commits: [
      c("a000004", ["a000003", "b000002"], refs: [GitRef(kind: .local, name: "main")]),
      c("b000002", ["b000001"], refs: [GitRef(kind: .local, name: "dev")]),
      c("a000003", ["a000001", "b000001"]),
      c("b000001", ["a000001"]),
      c("a000001"),
    ], mainBranch: "main")
  t.eq(twice.connections(of: twice.node("b000001")!).mergedBy?.id, "a000003")
  t.eq(twice.connections(of: twice.node("b000002")!).mergedBy?.id, "a000004")

  t.eq(GitGraph.mergedBranchName(subject: "Merge pull request #12 from someone/feat/x"), "feat/x")
  t.eq(GitGraph.mergedBranchName(subject: "Merge remote-tracking branch 'origin/dev'"), "origin/dev")
  t.eq(GitGraph.mergedBranchName(subject: "Merge the terminal panel"), nil)

  // Cut-off history: the stub's parent isn't loaded and must not be looked up.
  let cut = GitGraph.build(
    commits: [c("a000002", ["a000001"], refs: [GitRef(kind: .local, name: "main")])],
    mainBranch: "main", wasTruncated: true)
  t.eq(cut.edges(ofLine: 0).count, 1)
  t.eq(cut.line(atRow: 0, lane: 1), nil)
  t.eq(cut.connections(of: cut.nodes[0]).startedFrom, nil)
  // A cut-off merge as the last row points one row past the end.
  let cutMerge = GitGraph.build(
    commits: [
      c("a000003", ["a000002"], refs: [GitRef(kind: .local, name: "main")]),
      c("a000002", ["a000001", "b000001"], "Merge branch 'gone'"),
    ], mainBranch: "main", wasTruncated: true)
  t.eq(cutMerge.edges(ofLine: 0).count, 2)
  t.eq(cutMerge.line(atRow: 1, lane: 1), nil)

  // Stacked branches with unlabeled commits: names and tips follow the nearest one above.
  let stacked = GitGraph.build(
    commits: [
      c("b000002", ["b000001"], refs: [GitRef(kind: .local, name: "top")]),
      c("b000001", ["a000002"]),
      c("a000002", ["a000001"], refs: [GitRef(kind: .local, name: "bottom")]),
      c("a000001", ["m000001"]),
      c("m000002", ["m000001"], refs: [GitRef(kind: .local, name: "main")]),
      c("m000001"),
    ], mainBranch: "main")
  t.eq(stacked.nodes.map(\.lineName), ["top", "top", "bottom", "bottom", "main", "main"])
  let line = stacked.nodes[0].colorIndex
  t.eq(stacked.branchTip(ofLine: line, atRow: 1)?.id, "b000002")
  t.eq(stacked.branchTip(ofLine: line, atRow: 4)?.id, "a000002")
  t.eq(stacked.branchTip(ofLine: 0, atRow: 5)?.id, "m000002")
}

func gitGraphScopeTests(_ t: T) throws {
  let refs: Set<String> = ["refs/heads/main", "refs/remotes/origin/main", "refs/heads/dev", "refs/remotes/origin/dev"]
  func revisions(_ scope: GitGraphScope, remotes: Bool = true, main: String? = "main") -> [String]? {
    GitGraph.logRevisions(scope: scope, includeRemotes: remotes, hasHead: true, mainBranch: main, refs: refs)
  }
  t.eq(revisions(.all), ["--exclude=refs/stash", "--exclude=refs/walrus/*", "--all", "HEAD"])
  t.eq(revisions(.all, remotes: false), ["--branches", "--tags", "refs/heads/main", "HEAD"])
  t.eq(
    revisions(.branch(name: "dev", isRemote: false)),
    ["refs/heads/dev", "refs/remotes/origin/dev", "refs/heads/main", "refs/remotes/origin/main"])
  t.eq(revisions(.branch(name: "dev", isRemote: false), remotes: false), ["refs/heads/dev", "refs/heads/main"])
  // Scoping to main names each ref once; a remote branch can't be shown while remotes are hidden.
  t.eq(revisions(.branch(name: "main", isRemote: false)), ["refs/heads/main", "refs/remotes/origin/main"])
  t.eq(revisions(.branch(name: "origin/dev", isRemote: true))?.first, "refs/remotes/origin/dev")
  t.eq(revisions(.branch(name: "origin/dev", isRemote: true), remotes: false), nil)
  // Nothing local yet: the remote branches are all there is.
  t.eq(
    GitGraph.logRevisions(
      scope: .all, includeRemotes: false, hasHead: false, mainBranch: nil, refs: ["refs/remotes/origin/x"]),
    ["--exclude=refs/stash", "--exclude=refs/walrus/*", "--all"])
  t.eq(revisions(.branch(name: "--output=/tmp/x", isRemote: false)), nil)

  let raw = [
    "refs/heads/old\t1111111\t\t\t100\t",
    "refs/heads/main\t2222222\t\t\t300\t/tmp/repo",
    "refs/heads/new\t3333333\t\t\t400\t/tmp/with\ttab",
    "refs/heads/here\t1111111\t\t\t50\t",
    "refs/remotes/origin/main\t2222222\t\t\t300\t",
    "refs/remotes/origin/new\t1111111\t\t\t100\t",
    "refs/remotes/origin/HEAD\t2222222\t\trefs/remotes/origin/main\t300\t",
    "refs/tags/v1\t2222222\t\t\t300\t",
  ].joined(separator: "\n")
  let entries = GitGraph.parseBranchEntries(raw, currentBranch: "here", mainBranch: "main")
  t.eq(entries.map(\.name), ["here", "main", "new", "old", "origin/new"])
  t.eq(entries[2].worktreePath, "/tmp/with\ttab")

  // Real repository: one branch and main, without the other branch.
  let dir = makeRepo()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  func commit(_ name: String) throws {
    try "x\n".write(toFile: dir + "/\(name)", atomically: true, encoding: .utf8)
    try git(dir, ["add", name])
    try git(dir, ["commit", "-m", name])
  }
  try commit("base")
  for branch in ["one", "two"] {
    try git(dir, ["checkout", "-b", branch, "main"])
    try commit(branch)
  }
  let all = GitGraph.load(cwd: dir)
  t.eq(all.nodes.count, 3)
  let scoped = GitGraph.load(cwd: dir, scope: .branch(name: "one", isRemote: false))
  t.eq(scoped.nodes.map(\.commit.subject), ["one", "base"])
  t.eq(scoped.scope, .branch(name: "one", isRemote: false))
  t.eq(Set(scoped.allBranches.map(\.name)), ["main", "one", "two"])
  // Deleted since it was picked: everything is shown, and the graph says so.
  let gone = GitGraph.load(cwd: dir, scope: .branch(name: "gone", isRemote: false))
  t.eq(gone.nodes.count, 3)
  t.eq(gone.scope, .all)
  // Enough newer commits on main to fill the graph must not hide the branch that was asked for.
  try git(dir, ["checkout", "main"])
  // Git dates to the second, and in the same one the branch could sort first by itself.
  Thread.sleep(forTimeInterval: 1.1)
  for i in 1...6 { try commit("newer\(i)") }
  try commit("newest")
  let crowded = GitGraph.load(cwd: dir, commitCap: 4, scope: .branch(name: "one", isRemote: false))
  t.eq(crowded.nodes.map(\.commit.subject), ["newest", "newer6", "one", "base"])
  t.expect(crowded.wasTruncated)
  t.expect(crowded.edges.contains { $0.fromRow == 1 && $0.isTruncated })
  // Branches older than the loaded commits are still listed.
  t.eq(GitGraph.load(cwd: dir, commitCap: 1).allBranches.count, 3)
}
