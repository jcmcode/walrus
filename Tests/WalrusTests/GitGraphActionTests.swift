import Foundation
import WalrusCore

/// Which operations the branch graph offers for a branch, by what is checked out in the folder.
func gitGraphActionTests(_ t: T) throws {
  let base = "aaaaaaa", mainTip = "bbbbbbb", loginTip = "ccccccc", docsTip = "ddddddd", remoteTip = "eeeeeee"
  func graph(on current: String?) -> GitGraphData {
    func local(_ name: String) -> GitRef { GitRef(kind: .local, name: name, isCurrent: name == current) }
    return GitGraph.build(
      commits: [
        GitGraphCommit(hash: remoteTip, parents: [base], subject: "e", refs: [GitRef(kind: .remote, name: "origin/theme")]),
        GitGraphCommit(hash: docsTip, parents: [mainTip], subject: "d", refs: [local("docs")]),
        GitGraphCommit(hash: loginTip, parents: [base], subject: "c", refs: [local("login")]),
        GitGraphCommit(hash: mainTip, parents: [base], subject: "b", refs: [local("main")]),
        GitGraphCommit(hash: base, subject: "a", refs: [local("old")], isHead: current == nil),
      ],
      mainBranch: "main", currentBranch: current, isDetachedHead: current == nil)
  }
  func tree(_ path: String, _ branch: String?) -> GitWorktree {
    var w = GitWorktree(path: path)
    w.branch = branch
    return w
  }
  func actions(_ name: String, on current: String?, _ trees: [GitWorktree] = []) -> [GitGraphAction] {
    let g = graph(on: current)
    return GitGraphActions.branch(
      g.branches.first { $0.name == name }!, in: g, worktrees: trees.isEmpty ? [tree("/r", current)] : trees)
  }
  func titles(_ name: String, on current: String?, _ trees: [GitWorktree] = []) -> [String] {
    actions(name, on: current, trees).map(\.title)
  }
  let new = ["New Branch…", "New Worktree…"]

  t.eq(titles("login", on: "main"),
       ["Merge login into main…", "Switch to login…", "Rebase login onto main…"] + new)
  t.eq(titles("main", on: "login"),
       ["Update login from main…", "Rebase login onto main…", "Switch to main…"] + new)
  t.eq(titles("login", on: "login"), ["Merge login into main…", "Rebase login onto main…"] + new)
  t.eq(titles("login", on: "docs"),
       ["Merge login into docs…", "Switch to login…", "Rebase docs onto login…", "Merge login into main…", "Rebase login onto main…"] + new)
  t.eq(titles("main", on: "main"), new)
  t.eq(titles("origin/theme", on: "login"), ["Check Out theme…", "Merge origin/theme into login…"] + new)
  t.eq(titles("login", on: nil), ["Merge login into main…", "Switch to login…", "Rebase login onto main…"] + new)

  // Nothing to do is not offered: docs already has main, and main already has old.
  t.eq(titles("docs", on: "docs"), ["Merge docs into main…"] + new)
  t.eq(titles("main", on: "docs"), ["Switch to main…"] + new)
  t.eq(titles("old", on: "main"), ["Switch to old…", "Rebase old onto main…"] + new)

  // main is never rebased, whatever is selected.
  for current in ["main", "login", "docs", nil] {
    for name in ["main", "login", "docs", "old", "origin/theme"] {
      for action in actions(name, on: current) {
        if case .review(.rebase("main", _)) = action.kind { t.expect(false, "offered to rebase main") }
      }
    }
  }

  // Into main keeps a merge commit, into another branch fast-forwards when it can.
  t.eq(actions("login", on: "main").first?.kind, .review(.merge(.init("login"), into: "main", fastForward: false)))
  t.eq(actions("main", on: "login").first?.kind, .review(.merge(.init("main"), into: "login", fastForward: true)))

  // Open in another folder: go there, and only a linked folder can be removed.
  let trees = [tree("/r", "main"), tree("/w/login", "login")]
  let linked = actions("login", on: "main", trees)
  t.expect(linked.contains { $0.kind == .goTo(path: "/w/login") } && !linked.contains { $0.title.hasPrefix("Switch") })
  t.expect(linked.contains { $0.kind == .removeWorktree(path: "/w/login") })
  t.expect(linked.contains { $0.kind == .review(.newWorktree(branch: "", start: loginTip)) })
  t.expect(!actions("main", on: "login", trees).contains { $0.title == "Remove Worktree…" })
  t.expect(actions("docs", on: "main", trees).contains { $0.kind == .review(.newWorktree(branch: "docs", start: nil)) })

  let g = graph(on: "main")
  t.eq(GitGraphActions.commit(g.nodes[4].commit, in: g).map(\.title),
       ["New Branch Here…", "New Worktree Here…", "Check Out This Commit…"])
  let detached = graph(on: nil)
  t.eq(GitGraphActions.commit(detached.nodes[4].commit, in: detached).map(\.title), ["New Branch Here…", "New Worktree Here…"])

  // A chat's own folder keeps its branch: nothing that would switch it, merging and rebasing stay.
  var owned = graph(on: "login")
  owned.keepsBranch = true
  let main = owned.branches.first { $0.name == "main" }!
  t.eq(GitGraphActions.branch(main, in: owned, worktrees: [tree("/r", "login")]).map(\.title),
       ["Update login from main…", "Rebase login onto main…", "New Worktree…"])
  t.eq(GitGraphActions.commit(owned.nodes[4].commit, in: owned).map(\.title), ["New Worktree Here…"])
}
