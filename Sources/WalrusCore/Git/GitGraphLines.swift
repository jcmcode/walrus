import Foundation

// What the drawing alone doesn't say: which branch a line belongs to, where the line left
// another one, and which merge brought it back.

/// Which branches the graph loads.
public enum GitGraphScope: Equatable, Sendable {
  case all
  /// One branch beside the main branch, so the graph shows only how those two relate.
  case branch(name: String, isRemote: Bool)
}

/// A branch of the repository, listed whether or not its commits are among the loaded ones.
public struct GitBranchEntry: Equatable, Sendable, Identifiable {
  public var id: String { "\(isRemote ? "r:" : "l:")\(name)" }
  public var name: String
  public var isRemote: Bool
  public var isCurrent: Bool
  public var isMain: Bool
  public var tipHash: String
  public var date: Date?
  /// Where the branch is checked out, if anywhere.
  public var worktreePath: String?

  public init(
    name: String, isRemote: Bool = false, isCurrent: Bool = false, isMain: Bool = false, tipHash: String,
    date: Date? = nil, worktreePath: String? = nil
  ) {
    self.name = name
    self.isRemote = isRemote
    self.isCurrent = isCurrent
    self.isMain = isMain
    self.tipHash = tipHash
    self.date = date
    self.worktreePath = worktreePath
  }
}

/// How a commit and the line it sits on join the rest of the graph.
public struct GitGraphConnections: Equatable, Sendable {
  /// Nil when no loaded ref or merge message names the line.
  public var branchName: String?
  /// Commits on the line, among the loaded ones.
  public var commitCount: Int
  /// The commit on another line that this one grew from.
  public var startedFrom: GitGraphNode?
  /// The merge that took this commit into another line. Nil while it is unmerged.
  public var mergedBy: GitGraphNode?
  /// Commits made directly on top of this one, on any line.
  public var children: [GitGraphNode]
}

extension GitGraphData {
  public func node(_ hash: String) -> GitGraphNode? { nodes.first { $0.commit.hash == hash } }

  public func connections(of node: GitGraphNode) -> GitGraphConnections {
    let line = nodes.filter { $0.colorIndex == node.colorIndex }
    let hashesAbove = Set(line.filter { $0.row <= node.row }.map(\.commit.hash))
    // The closest merge above is the one that brought this commit in; later ones of the same
    // branch only added newer work.
    let merge = node.isOnMainSpine ? nil : nodes.last { candidate in
      candidate.row < node.row && candidate.colorIndex != node.colorIndex
        && candidate.commit.parents.dropFirst().contains(where: hashesAbove.contains)
    }
    let origin = line.last?.commit.parents.first.flatMap { self.node($0) }
    return GitGraphConnections(
      branchName: node.lineName,
      commitCount: line.count,
      startedFrom: origin.flatMap { $0.colorIndex == node.colorIndex ? nil : $0 },
      mergedBy: merge,
      children: nodes.filter { $0.commit.parents.contains(node.commit.hash) })
  }

  /// The edges that make up one line: its own commits, where it forked, and where it merged.
  public func edges(ofLine line: Int) -> [GitGraphEdge] {
    edges.filter { edge in
      guard edge.isMerge else { return nodes[edge.fromRow].colorIndex == line }
      return !edge.isTruncated && nodes[edge.toRow].colorIndex == line
        && nodes[edge.fromRow].colorIndex != line
    }
  }

  /// The line drawn at a spot of the rail, which on most rows is one passing by without a commit.
  public func line(atRow row: Int, lane: Int) -> Int? {
    guard nodes.indices.contains(row) else { return nil }
    if nodes[row].lane == lane { return nodes[row].colorIndex }
    return edges.first { edge in
      guard !edge.isTruncated, row > edge.fromRow, row < edge.toRow else { return false }
      // The same rule the drawing follows: a fork stays in its own lane until it reaches the
      // parent, everything else moves to the parent's lane right away.
      let staysInOwnLane = edge.fromLane > edge.toLane && !edge.isMerge
      return (staysInOwnLane ? edge.fromLane : edge.toLane) == lane
    }.map { nodes[$0.isMerge ? $0.toRow : $0.fromRow].colorIndex }
  }

  /// The latest commit of the branch a line belongs to at a given height. A branch on top of
  /// another shares its line, so below the lower one's tip the answer is that tip, not the top.
  public func branchTip(ofLine line: Int, atRow row: Int) -> GitGraphNode? {
    let commits = nodes.filter { $0.colorIndex == line }
    guard let top = commits.first, !top.isOnMainSpine else { return commits.first }
    return commits.last { node in
      node.row <= row && node.commit.refs.contains { $0.kind == .local || $0.kind == .remote }
    } ?? top
  }

  /// The next commit along the same line: up is newer. Stops at the line's ends.
  public func neighborOnLine(of node: GitGraphNode, newer: Bool) -> GitGraphNode? {
    newer
      ? nodes.last { $0.row < node.row && $0.colorIndex == node.colorIndex }
      : nodes.first { $0.row > node.row && $0.colorIndex == node.colorIndex }
  }
}

extension GitGraph {
  /// The branch a merge commit's message says it merged. Messages are free text, so this only
  /// names a line that no ref names any more, usually because the branch was deleted.
  package static func mergedBranchName(subject: String) -> String? {
    for prefix in ["Merge branch '", "Merge remote-tracking branch '"] where subject.hasPrefix(prefix) {
      let name = subject.dropFirst(prefix.count).prefix { $0 != "'" }
      return name.isEmpty ? nil : String(name)
    }
    guard subject.hasPrefix("Merge pull request #"), let from = subject.range(of: " from ") else { return nil }
    // GitHub writes owner/branch.
    let name = stripRemotePrefix(String(subject[from.upperBound...]).trimmingCharacters(in: .whitespaces))
    return name.isEmpty ? nil : name
  }

  /// Name every commit's line. A branch on top of another shares its line, so a commit takes
  /// the nearest name at or above it rather than the one at the line's top.
  static func nameLines(_ nodes: inout [GitGraphNode], mainBranch: String?) {
    var names: [Int: String] = [:]
    let rows = Dictionary(uniqueKeysWithValues: nodes.enumerated().map { ($1.commit.hash, $0) })
    for i in nodes.indices {
      let commit = nodes[i].commit
      let line = nodes[i].colorIndex
      if nodes[i].isOnMainSpine {
        nodes[i].lineName = mainBranch
      } else {
        let locals = commit.refs.filter { $0.kind == .local }
        if let ref = locals.first(where: \.isCurrent) ?? locals.first ?? commit.refs.first(where: { $0.kind == .remote }) {
          names[line] = ref.name
        }
        nodes[i].lineName = names[line]
      }
      // Merges are above what they merged, so the name is ready when its line begins.
      if commit.parents.count == 2, let merged = rows[commit.parents[1]], !nodes[merged].isOnMainSpine,
        nodes[merged].colorIndex != line, names[nodes[merged].colorIndex] == nil {
        names[nodes[merged].colorIndex] = mergedBranchName(subject: commit.subject)
      }
    }
  }

  static let refFormat =
    "%(refname)%09%(objectname)%09%(*objectname)%09%(symref)%09%(committerdate:unix)%09%(worktreepath)"

  /// Every branch in `for-each-ref --format=<refFormat>` output, the ones people look for first:
  /// checked out, main, then local and remote ones by latest commit. A remote branch at the same
  /// commit as its local one adds nothing.
  package static func parseBranchEntries(
    _ raw: String, currentBranch: String?, mainBranch: String?
  ) -> [GitBranchEntry] {
    var out: [GitBranchEntry] = []
    for line in raw.split(separator: "\n") {
      let parts = line.split(separator: "\t", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
      guard parts.count == 6, parts[3].isEmpty, isValidHash(parts[1]) else { continue }
      let isRemote = parts[0].hasPrefix("refs/remotes/")
      guard isRemote || parts[0].hasPrefix("refs/heads/") else { continue }
      let name = String(parts[0].dropFirst(isRemote ? "refs/remotes/".count : "refs/heads/".count))
      out.append(GitBranchEntry(
        name: name, isRemote: isRemote, isCurrent: !isRemote && name == currentBranch,
        isMain: name == mainBranch, tipHash: parts[1],
        date: TimeInterval(parts[4]).map(Date.init(timeIntervalSince1970:)),
        worktreePath: parts[5].isEmpty ? nil : parts[5]))
    }
    return sortedEntries(out)
  }

  static func sortedEntries(_ entries: [GitBranchEntry]) -> [GitBranchEntry] {
    let localTips = Dictionary(
      entries.filter { !$0.isRemote }.map { ($0.name, $0.tipHash) }, uniquingKeysWith: { a, _ in a })
    return entries
      .filter { !$0.isRemote || localTips[stripRemotePrefix($0.name)] != $0.tipHash }
      .sorted { a, b in
        if a.isCurrent != b.isCurrent { return a.isCurrent }
        if a.isMain != b.isMain { return a.isMain }
        if a.isRemote != b.isRemote { return !a.isRemote }
        if a.date != b.date { return (a.date ?? .distantPast) > (b.date ?? .distantPast) }
        return a.name < b.name
      }
  }

  /// The revisions `git log` starts from. Full ref names that exist, so a name that looks like
  /// an option or was deleted meanwhile can't reach git. Nil when the scoped branch is gone or
  /// is a hidden remote one.
  package static func logRevisions(
    scope: GitGraphScope, includeRemotes: Bool, hasHead: Bool, mainBranch: String?, refs: Set<String>
  ) -> [String]? {
    let head = hasHead ? ["HEAD"] : []
    /// The local branch, then its copies on any remote.
    func copies(_ name: String) -> [String] {
      ["refs/heads/\(name)"].filter(refs.contains) + refs.filter {
        $0.hasPrefix("refs/remotes/") && stripRemotePrefix(String($0.dropFirst("refs/remotes/".count))) == name
      }.sorted()
    }
    let mainRefs = mainBranch.map(copies) ?? []
    switch scope {
    case .all:
      // With nothing local yet, hiding the remote branches would leave an empty graph.
      let anyLocal = hasHead || refs.contains { $0.hasPrefix("refs/heads/") }
      if includeRemotes || !anyLocal { return ["--exclude=refs/stash", "--exclude=refs/walrus/*", "--all"] + head }
      // Without its local branch, main's only copy is the remote one, and the graph hangs off it.
      return ["--branches", "--tags"] + mainRefs.prefix(1) + head
    case .branch(let name, let isRemote):
      let own = isRemote ? "refs/remotes/\(name)" : "refs/heads/\(name)"
      guard refs.contains(own), includeRemotes || !isRemote else { return nil }
      let all = [own] + (isRemote || !includeRemotes ? [] : copies(name))
        + (includeRemotes ? mainRefs : Array(mainRefs.prefix(1)))
      var seen = Set<String>()
      return all.filter { seen.insert($0).inserted }
    }
  }
}
