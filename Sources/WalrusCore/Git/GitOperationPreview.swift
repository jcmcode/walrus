import Foundation

/// The commits around two lines of history, cropped for the review sheet's pictures.
/// Newest first, children before parents, in the order the pictures use: anything on top,
/// the source's own commits, the target's own commits, then where they part.
package struct GitPreviewHistory {
  /// Commits only the source has, newest first. Up to `loaded` of them; the pictures show
  /// the first `sourceShown`.
  var source: [GitGraphCommit] = []
  /// Commits only the target has, newest first, already cropped.
  var target: [GitGraphCommit] = []
  /// Where the lines part, a little context below it, and `main` when it is further back.
  var tail: [GitGraphCommit] = []
  /// The main branch's newest commit, when it belongs to neither line nor their past.
  var top: [GitGraphCommit] = []
  var sourceShown = 0
  var sourceCount = 0
  var targetCount = 0
  /// Nil when the lines share no history.
  var fork: String?
  /// Commits left out of either line.
  var hidden = 0
  /// `top` doesn't come from the fork either.
  var topIsUnrelated = false

  var before: [GitGraphCommit] { top + source.prefix(sourceShown) + target + tail }

  /// `rows` is a target, not a promise: the tips are always kept, whatever they cost.
  static func load(_ cwd: String, source: String, target: String, main: String?, rows: Int, loaded: Int = 0)
    -> GitPreviewHistory
  {
    var h = GitPreviewHistory()
    h.fork = source == target ? source : Git.output(Git.g(cwd, ["merge-base", source, target]))
    if source != target {
      let counts = Git.g(cwd, ["rev-list", "--left-right", "--count", "\(source)...\(target)"]).stdout
        .split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
      if counts.count == 2 { (h.sourceCount, h.targetCount) = (counts[0], counts[1]) }
    }

    let mainNeedsRow = main != nil && main != source && main != target && main != h.fork
    var available = max(2, rows - 1 - (mainNeedsRow ? 1 : 0))
    // Saying that one commit is left out takes as much room as showing it.
    if h.sourceCount + h.targetCount == available + 1 { available += 1 }
    h.sourceShown = min(h.sourceCount, max(available - h.targetCount, (available + 1) / 2))
    let targetShown = min(h.targetCount, max(1, available - h.sourceShown))
    let sourceLoaded = max(h.sourceShown, min(h.sourceCount, loaded))
    if sourceLoaded > 0 { h.source = commits(cwd, ["-n", "\(sourceLoaded)", "\(target)..\(source)"]) }
    if targetShown > 0 { h.target = commits(cwd, ["-n", "\(targetShown)", "\(source)..\(target)"]) }
    h.hidden = h.sourceCount - h.sourceShown + h.targetCount - targetShown

    // Main's own commit, when neither line shows it. It can be a commit cropped out of one
    // of them, older than their fork, or a line of its own.
    var mainBelow: String?, mainBeforeFork: String?
    let shown = Set(h.before.map(\.hash) + [h.fork].compactMap { $0 })
    if let main, !shown.contains(main) {
      if let fork = h.fork, Git.g(cwd, ["merge-base", "--is-ancestor", main, fork]).ok {
        mainBelow = main
      } else if Git.output(Git.g(cwd, ["rev-list", "-n", "1", main, "--not", source, target])) == nil {
        mainBeforeFork = main
        h.hidden -= 1
      } else {
        h.top = commits(cwd, ["-n", "1", main])
        h.topIsUnrelated = h.fork.map { !Git.g(cwd, ["merge-base", "--is-ancestor", $0, main]).ok } ?? true
      }
    }
    if let mainBeforeFork { h.tail += commits(cwd, ["-n", "1", mainBeforeFork]) }
    if let fork = h.fork {
      // A new branch at the current commit would otherwise be a picture of one dot.
      let context = mainBelow == nil ? max(1, 4 - h.before.count) : 1
      h.tail += commits(cwd, ["--first-parent", "-n", "\(context)", fork])
    }
    if let mainBelow { h.tail += commits(cwd, ["-n", "1", mainBelow]) }
    return h
  }

  /// Commits without refs: the pictures put their own few labels on.
  package static func commits(_ cwd: String, _ args: [String]) -> [GitGraphCommit] {
    let r = Git.g(cwd, ["log", "-z", "--no-show-signature", "--topo-order", "--format=\(GitGraph.logFormat)"] + args + ["--"])
    return r.ok ? GitGraph.parseLog(r.stdout, refsByHash: [:]).map { var c = $0; c.isHead = false; c.refs = []; return c } : []
  }
}

/// Where the few labels in a picture point. `after` is `before` with some of them moved.
struct GitPreviewLabels {
  var local: [String: String] = [:]
  var remote: [String: String] = [:]
  /// The checked-out branch and commit of the folder the picture is about.
  var current: String?
  var head: String?

  mutating func set(_ branch: GitBranchName, to commit: String) {
    if branch.remote { remote[branch.name] = commit } else { local[branch.name] = commit }
  }

  func picture(_ rows: [GitGraphCommit], of history: GitPreviewHistory, main: String?, root: String) -> GitGraphData {
    var refs: [String: [GitRef]] = [:]
    if let head, current == nil { refs[head] = [GitRef(kind: .head, name: "HEAD", isCurrent: true)] }
    for (name, commit) in local.sorted(by: { ($0.key == current ? 0 : 1, $0.key) < ($1.key == current ? 0 : 1, $1.key) }) {
      refs[commit, default: []].append(GitRef(kind: .local, name: name, isCurrent: name == current))
    }
    for (name, commit) in remote.sorted(by: { $0.key < $1.key }) {
      refs[commit, default: []].append(GitRef(kind: .remote, name: name))
    }
    // A line cut short is laid out as if it reached the fork, which keeps its lane free of
    // the other line. Its edge is then turned back into the stub of a commit left out.
    let forkRow = rows.firstIndex { $0.hash == history.fork }
    let ids = Set(rows.map(\.hash))
    var cut: [Int: [String]] = [:]
    let commits = rows.enumerated().map { i, row in
      var c = row
      c.refs = refs[c.hash] ?? []
      c.isHead = c.hash == head
      if let forkRow, i < forkRow, let parent = c.parents.first, !ids.contains(parent),
        !(history.topIsUnrelated && history.top.contains { $0.hash == c.hash })
      {
        cut[i] = c.parents
        c.parents[0] = rows[forkRow].hash
      }
      return c
    }
    var graph = GitGraph.build(
      commits: commits, mainBranch: main, currentBranch: current, headHash: head,
      isDetachedHead: head != nil && current == nil, repoRoot: root, wasTruncated: history.hidden > 0)
    for (row, parents) in cut { graph.nodes[row].commit.parents = parents }
    for i in graph.edges.indices {
      let edge = graph.edges[i]
      guard cut[edge.fromRow] != nil, edge.toRow == forkRow, !edge.isMerge else { continue }
      graph.edges[i] = GitGraphEdge(
        fromRow: edge.fromRow, fromLane: edge.fromLane, toRow: edge.fromRow + 1, toLane: edge.fromLane,
        colorIndex: graph.nodes[edge.fromRow].colorIndex, isTruncated: true)
    }
    return graph
  }
}

/// A rebase tried out in the object database. No checkout, index or ref is touched.
package struct GitRebasePrediction {
  /// The commits that get a copy, oldest first.
  var copied: [String] = []
  /// The tree after every copy, nil when a conflict or an old Git stops the prediction.
  package var tree: String?
  /// The tree of each copy, for finding files that are in the way at any step.
  var steps: [String] = []
  var conflicts: GitOperationPlan.Conflicts?
  var failed = false

  /// `range` is `onto..tip`, newest first, with no merges in it.
  package static func predict(_ cwd: String, onto: String, tip: String, range: [GitGraphCommit]) -> GitRebasePrediction {
    var p = GitRebasePrediction()
    // The same choice `git rebase` makes: commits whose change is already in the target
    // are left out before anything is replayed. Not the ones that were empty to begin with:
    // those all look alike to Git, which copies them anyway.
    let picks = Git.g(
      cwd,
      ["rev-list", "--reverse", "--topo-order", "--no-merges", "--cherry-mark", "--right-only", "\(onto)...\(tip)", "--"],
      timeout: 120)
    let trees = Git.g(cwd, ["log", "--no-show-signature", "--no-walk=unsorted", "--format=%T", onto, "--"])
    guard picks.ok, let ontoTree = Git.output(trees) else {
      p.failed = true
      return p
    }
    // Each commit's own tree and its parent's, to know which were empty to begin with.
    var treeOf: [String: String] = [:]
    let listed = Git.g(cwd, ["log", "--no-show-signature", "--boundary", "--format=%H %T", "\(onto)..\(tip)", "--"])
    for line in listed.stdout.split(separator: "\n") {
      let f = line.split(separator: " ").map(String.init)
      if f.count == 2 { treeOf[f[0]] = f[1] }
    }
    let commit = Dictionary(range.map { ($0.hash, $0) }, uniquingKeysWith: { a, _ in a })
    func isEmpty(_ id: String) -> Bool {
      guard let own = treeOf[id], let parent = commit[id]?.parents.first else { return false }
      return own == treeOf[parent]
    }
    // Each ID follows its mark, `=` for a change the target has.
    let order = picks.stdout.split(separator: "\n").filter { $0.first != "=" || isEmpty(String($0.dropFirst())) }
      .map { String($0.drop { !$0.isHexDigit }) }
    var tree = ontoTree
    for (i, id) in order.enumerated() {
      guard let c = commit[id], let parent = c.parents.first else {
        p.failed = true
        return p
      }
      guard case .success(let step) = Git.prospectiveMerge(cwd, onto: tree, incoming: id, mergeBase: parent) else {
        p.failed = true
        p.copied += order[i...]
        return p
      }
      if !step.conflicts.isEmpty {
        p.conflicts = .init(paths: step.conflicts.sorted(), commit: c.subject)
        // Draw what the rebase would give once resolved: nobody knows yet whether a later
        // commit would turn out empty.
        p.copied += order[i...]
        return p
      }
      // Git drops a commit that became empty, and keeps one that always was.
      if step.tree == tree, !isEmpty(id) { continue }
      tree = step.tree
      p.copied.append(id)
      p.steps.append(tree)
    }
    p.tree = tree
    return p
  }
}
