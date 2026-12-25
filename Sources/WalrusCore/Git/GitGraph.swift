import Foundation

// MARK: - Models

/// A branch, tag, or HEAD pointer attached directly to a commit in the graph.
public struct GitRef: Equatable, Hashable, Sendable, Identifiable {
  public enum Kind: String, Equatable, Hashable, Sendable {
    case head
    case local
    case remote
    case tag
  }

  public var kind: Kind
  public var name: String
  /// True when this ref is the currently checked-out local branch (`HEAD -> <name>`).
  public var isCurrent: Bool
  public var id: String { "\(kind.rawValue):\(name)" }

  public init(kind: Kind, name: String, isCurrent: Bool = false) {
    self.kind = kind
    self.name = name
    self.isCurrent = isCurrent
  }
}

/// One commit parsed from `git log`.
public struct GitGraphCommit: Equatable, Sendable, Identifiable {
  public var id: String { hash }
  public var hash: String
  public var shortHash: String
  public var parents: [String]
  public var subject: String
  public var body: String
  public var author: String
  public var date: Date
  public var refs: [GitRef]
  public var isHead: Bool
  public var isMerge: Bool { parents.count > 1 }

  public init(
    hash: String,
    shortHash: String? = nil,
    parents: [String] = [],
    subject: String,
    body: String = "",
    author: String = "",
    date: Date = Date(),
    refs: [GitRef] = [],
    isHead: Bool = false
  ) {
    self.hash = hash
    self.shortHash = shortHash ?? String(hash.prefix(7))
    self.parents = parents
    self.subject = subject
    self.body = body
    self.author = author
    self.date = date
    self.refs = refs
    self.isHead = isHead
  }
}

/// Per-file summary for a single commit (`git show --numstat` + `--name-status`).
public struct GitCommitFileStat: Equatable, Sendable, Identifiable {
  public var id: String { path }
  public var path: String
  /// Original path for renames/copies.
  public var origPath: String?
  /// Single-letter git status (`A`, `M`, `D`, `R`, `C`, ...).
  public var status: String
  /// Nil for binary files.
  public var added: Int?
  /// Nil for binary files.
  public var removed: Int?
  public var isBinary: Bool { added == nil && removed == nil }

  public init(
    path: String, origPath: String? = nil, status: String = "M", added: Int? = nil, removed: Int? = nil
  ) {
    self.path = path
    self.origPath = origPath
    self.status = status
    self.added = added
    self.removed = removed
  }
}

/// Detailed read-only inspection data loaded on demand for the selected commit.
public struct GitCommitDetail: Equatable, Sendable {
  public var hash: String
  public var files: [GitCommitFileStat]
  public var containingBranches: [String]

  public var totalAdded: Int { files.lazy.compactMap(\.added).reduce(0, +) }
  public var totalRemoved: Int { files.lazy.compactMap(\.removed).reduce(0, +) }

  public init(hash: String, files: [GitCommitFileStat] = [], containingBranches: [String] = []) {
    self.hash = hash
    self.files = files
    self.containingBranches = containingBranches
  }
}

/// A directed edge from a child commit row down to a parent commit row.
public struct GitGraphEdge: Equatable, Sendable, Identifiable {
  public var id: String { "\(fromRow):\(fromLane)->\(toRow):\(toLane):\(isMerge ? "m" : "p"):\(isTruncated ? "t" : "f")" }
  public var fromRow: Int
  public var fromLane: Int
  public var toRow: Int
  public var toLane: Int
  public var colorIndex: Int
  /// True when this edge connects a merge commit to its second (or later) parent.
  public var isMerge = false
  /// True when the parent commit lies beyond the loaded `commitCap`.
  public var isTruncated: Bool
}

/// A commit placed at a deterministic `(row, lane)` coordinate in the graph.
public struct GitGraphNode: Equatable, Sendable, Identifiable {
  public var id: String { commit.hash }
  public var commit: GitGraphCommit
  public var row: Int
  /// Lane 0 is reserved for the `main` spine; lanes 1+ hold offshoot branches.
  public var lane: Int
  /// Palette index: 0 = main spine accent, 1+ = offshoot branch colors.
  public var colorIndex: Int
  public var isOnMainSpine: Bool
  /// Branches (within the loaded graph) whose tip can reach this commit.
  public var reachableFromBranches: [String] = []
  /// The branch this commit's line belongs to, when a ref or a merge message names it.
  /// Commits with the same `colorIndex` are one line.
  public var lineName: String?
}

/// Summary of one branch tip shown in the legend / quick-jump bar.
public struct GitBranchSummary: Equatable, Sendable, Identifiable {
  public var id: String { "\(isRemote ? "r:" : "l:")\(name)" }
  public var name: String
  public var tipHash: String
  public var isCurrent: Bool
  public var isMain: Bool
  public var isRemote: Bool
  public var colorIndex: Int
  public var aheadOfMain: Int?
  public var behindMain: Int?
}

/// Complete, UI-ready graph state for one repository checkout.
public struct GitGraphData: Equatable, Sendable {
  public enum State: Equatable, Sendable {
    case loaded
    case notARepo
    case emptyRepo
    case error(String)
  }

  public var state: State
  public var repoRoot: String?
  public var mainBranch: String?
  public var currentBranch: String?
  public var headHash: String?
  public var isDetachedHead: Bool
  public var stagedCount: Int
  public var unstagedCount: Int
  public var untrackedCount: Int
  public var nodes: [GitGraphNode] = []
  public var edges: [GitGraphEdge] = []
  public var branches: [GitBranchSummary] = []
  /// Every branch in the repository, also those older than the loaded commits.
  public var allBranches: [GitBranchEntry] = []
  /// What was loaded, which is everything when the asked-for branch no longer exists.
  public var scope: GitGraphScope = .all
  public var laneCount = 1
  public var commitCap: Int
  public var wasTruncated = false
  /// A chat owns this folder and is recreated from its branch, so nothing may switch it.
  public var keepsBranch = false

  public var workingTreeDirty: Int { stagedCount + unstagedCount + untrackedCount }

  public init(
    state: State,
    repoRoot: String? = nil,
    mainBranch: String? = nil,
    currentBranch: String? = nil,
    headHash: String? = nil,
    isDetachedHead: Bool = false,
    stagedCount: Int = 0,
    unstagedCount: Int = 0,
    untrackedCount: Int = 0,
    commitCap: Int = GitGraph.defaultCommitCap
  ) {
    self.state = state
    self.repoRoot = repoRoot
    self.mainBranch = mainBranch
    self.currentBranch = currentBranch
    self.headHash = headHash
    self.isDetachedHead = isDetachedHead
    self.stagedCount = stagedCount
    self.unstagedCount = unstagedCount
    self.untrackedCount = untrackedCount
    self.commitCap = commitCap
  }
}

// MARK: - Graph Engine (Pure + Read-Only Git Queries)

public enum GitGraph {
  /// Maximum commits loaded per refresh so large repositories remain fast.
  public static let defaultCommitCap = 200

  /// NUL cannot occur in commit metadata. Keep all eight fields in previews,
  /// leaving decorations empty because the preview supplies its own labels.
  static func logFormat(decorations: Bool = true) -> String {
    ["%H", "%h", "%P", decorations ? "%D" : "", "%an", "%at", "%s", "%b"].joined(separator: "%x00")
  }

  static let logFieldCount = 8

  /// Validate a git object ID (4..64 hex characters) so forged text can never look like an option or shell token.
  package static func isValidHash(_ s: String) -> Bool {
    guard (4...64).contains(s.utf8.count) else { return false }
    return s.utf8.allSatisfy { b in
      (b >= 48 && b <= 57) || (b >= 65 && b <= 70) || (b >= 97 && b <= 102)
    }
  }

  /// Read-only git helper that avoids grabbing `.git/index.lock` (`--no-optional-locks`).
  private static func roGit(_ cwd: String, _ args: [String]) -> Shell.Result {
    Git.g(cwd, ["--no-optional-locks"] + args)
  }

  // MARK: - Pure Parsers

  /// Parse `git log -z --format=<logFormat>` output into commits.
  /// If `refsByHash` is supplied (from `for-each-ref`), it provides authoritative local/remote/tag
  /// classification; otherwise `%D` decorations are parsed directly.
  package static func parseLog(
    _ raw: String,
    headHash: String? = nil,
    currentBranch: String? = nil,
    refsByHash: [String: [GitRef]]? = nil
  ) -> [GitGraphCommit] {
    let tokens = raw.split(separator: "\0", omittingEmptySubsequences: false)
    var out: [GitGraphCommit] = []
    var seen = Set<String>()
    var idx = 0
    while idx + logFieldCount <= tokens.count {
      let hash = tokens[idx].trimmingCharacters(in: .whitespacesAndNewlines)
      let shortRaw = tokens[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
      let parentsRaw = tokens[idx + 2].trimmingCharacters(in: .whitespacesAndNewlines)
      let decRaw = String(tokens[idx + 3])
      let author = String(tokens[idx + 4])
      let epochStr = tokens[idx + 5].trimmingCharacters(in: .whitespacesAndNewlines)
      let subject = tokens[idx + 6].trimmingCharacters(in: .newlines)
      let body = tokens[idx + 7].trimmingCharacters(in: .whitespacesAndNewlines)
      idx += logFieldCount

      guard isValidHash(hash), seen.insert(hash).inserted else { continue }
      let shortHash = isValidHash(shortRaw) ? shortRaw : String(hash.prefix(7))
      let parents = parentsRaw.split(separator: " ").map(String.init).filter(isValidHash)
      let epoch = TimeInterval(epochStr) ?? 0

      let parsedDec = parseDecorations(decRaw, currentBranch: currentBranch)
      let isHead = hash == headHash || parsedDec.isHead
      // `for-each-ref` never lists HEAD itself, so only decorations can already carry it.
      var refs = refsByHash.map { $0[hash] ?? [] } ?? parsedDec.refs
      if isHead && currentBranch == nil && !refs.contains(where: { $0.kind == .head }) {
        refs.insert(GitRef(kind: .head, name: "HEAD", isCurrent: true), at: 0)
      }

      out.append(GitGraphCommit(
        hash: hash,
        shortHash: shortHash,
        parents: parents,
        subject: subject,
        body: body,
        author: author,
        date: Date(timeIntervalSince1970: epoch),
        refs: refs,
        isHead: isHead
      ))
    }
    return out
  }

  /// Parse `%D` decoration list, e.g. `"HEAD -> main, origin/main, tag: v1.0"`.
  package static func parseDecorations(
    _ raw: String, currentBranch: String? = nil
  ) -> (refs: [GitRef], isHead: Bool) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return ([], false) }
    var refs: [GitRef] = []
    var isHead = false
    for part in trimmed.split(separator: ",") {
      let token = part.trimmingCharacters(in: .whitespaces)
      guard !token.isEmpty else { continue }
      if token.hasPrefix("HEAD -> ") {
        isHead = true
        let name = String(token.dropFirst("HEAD -> ".count))
        refs.append(GitRef(kind: .local, name: name, isCurrent: true))
      } else if token == "HEAD" {
        isHead = true
        refs.append(GitRef(kind: .head, name: "HEAD", isCurrent: true))
      } else if token.hasPrefix("tag: ") {
        let name = String(token.dropFirst("tag: ".count))
        refs.append(GitRef(kind: .tag, name: name))
      } else if token.contains(" -> ") {
        // Symbolic remote HEAD like `origin/HEAD -> origin/main` — noisy, skip.
        continue
      } else if token.hasPrefix("origin/") || token.hasPrefix("upstream/") {
        if token.hasSuffix("/HEAD") { continue }
        refs.append(GitRef(kind: .remote, name: token))
      } else {
        refs.append(GitRef(kind: .local, name: token, isCurrent: token == currentBranch))
      }
    }
    return (refs, isHead)
  }

  /// Parse `git for-each-ref --format=%(refname)%09%(objectname)%09%(*objectname)%09%(symref)` into commit hash → refs.
  /// Symbolic refs (such as `refs/remotes/origin/HEAD`) are skipped via `%(symref)` rather than
  /// name suffix matching so real branches ending in `/HEAD` are preserved.
  package static func parseForEachRef(_ raw: String, currentBranch: String?) -> [String: [GitRef]] {
    var byHash: [String: [GitRef]] = [:]
    for line in raw.split(separator: "\n") {
      let parts = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
      guard parts.count >= 2, parts.count < 4 || parts[3].isEmpty else { continue }
      let fullRef = parts[0]
      let targetHash = String(parts.count >= 3 && !parts[2].isEmpty ? parts[2] : parts[1])
      guard isValidHash(targetHash) else { continue }

      if fullRef.hasPrefix("refs/heads/") {
        let name = String(fullRef.dropFirst("refs/heads/".count))
        byHash[targetHash, default: []].append(
          GitRef(kind: .local, name: name, isCurrent: name == currentBranch)
        )
      } else if fullRef.hasPrefix("refs/remotes/") {
        let name = String(fullRef.dropFirst("refs/remotes/".count))
        // Fallback if caller didn't pass 4th `%(symref)` column (legacy 3-column output)
        if parts.count < 4 && name.hasSuffix("/HEAD") { continue }
        byHash[targetHash, default: []].append(GitRef(kind: .remote, name: name))
      } else if fullRef.hasPrefix("refs/tags/") {
        let name = String(fullRef.dropFirst("refs/tags/".count))
        byHash[targetHash, default: []].append(GitRef(kind: .tag, name: name))
      }
    }
    // Keep refs deterministically ordered: current local branch, other locals, remotes, tags.
    for key in byHash.keys {
      byHash[key]?.sort { a, b in
        if a.isCurrent != b.isCurrent { return a.isCurrent }
        let order: (GitRef.Kind) -> Int = {
          switch $0 {
          case .head: 0
          case .local: 1
          case .remote: 2
          case .tag: 3
          }
        }
        if order(a.kind) != order(b.kind) { return order(a.kind) < order(b.kind) }
        return a.name < b.name
      }
    }
    return byHash
  }

  /// Parse `git show --format= --numstat -z` and `--name-status -z` into per-file stats.
  package static func parseCommitFiles(numstat: String, nameStatus: String) -> [GitCommitFileStat] {
    var statusMap: [String: (status: String, orig: String?)] = [:]
    var order: [String] = []
    var names = nameStatus.split(separator: "\0", omittingEmptySubsequences: false)[...]
    while let token = names.popFirst() {
      let status = String(token.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1))
      guard !status.isEmpty else { continue }
      guard var path = names.popFirst() else { break }
      var original: String?
      if status == "R" || status == "C", let destination = names.popFirst() {
        original = String(path)
        path = destination
      }
      let name = String(path)
      if statusMap[name] == nil { order.append(name) }
      statusMap[name] = (status, original)
    }

    var counts: [String: (Int?, Int?)] = [:]
    var tokens = numstat.split(separator: "\0", omittingEmptySubsequences: false)[...]
    while let token = tokens.popFirst() {
      guard let row = Git.numstatRow(token, rest: &tokens) else { continue }
      let path = row.path
      counts[path] = (Int(row.added.trimmingCharacters(in: .whitespacesAndNewlines)),
                      Int(row.removed.trimmingCharacters(in: .whitespacesAndNewlines)))
      if statusMap[path] == nil { order.append(path) }
    }

    return order.map { path in
      let st = statusMap[path]
      let c = counts[path]
      return GitCommitFileStat(
        path: path,
        origPath: st?.orig,
        status: st?.status ?? "M",
        added: c?.0,
        removed: c?.1
      )
    }
  }

  // MARK: - Pure Graph Layout Builder

  /// Build a laid-out `GitGraphData` with `main` pinned to lane 0 and offshoots in lanes 1+.
  public static func build(
    commits rawCommits: [GitGraphCommit],
    mainBranch preferredMain: String? = nil,
    currentBranch: String? = nil,
    headHash: String? = nil,
    isDetachedHead: Bool = false,
    repoRoot: String? = nil,
    status: GitStatus? = nil,
    commitCap: Int = defaultCommitCap,
    wasTruncated: Bool = false,
    branchListing: String? = nil
  ) -> GitGraphData {
    var counts: [GitFileChange.Area: Int] = [:]
    for file in status?.files ?? [] { counts[file.area, default: 0] += 1 }

    // Nodes follow commit order. Keep the first row for each hash even on malformed input.
    var rows: [String: Int] = [:]
    let commits = rawCommits.filter { commit in
      guard rows[commit.hash] == nil else { return false }
      rows[commit.hash] = rows.count
      return true
    }

    // What an empty repository reports; a loaded one fills in the rest below.
    var data = GitGraphData(
      state: .emptyRepo,
      repoRoot: repoRoot,
      mainBranch: preferredMain,
      currentBranch: currentBranch,
      headHash: headHash,
      isDetachedHead: isDetachedHead,
      stagedCount: counts[.staged] ?? 0,
      unstagedCount: counts[.unstaged] ?? 0,
      untrackedCount: counts[.untracked] ?? 0,
      commitCap: commitCap
    )
    guard !commits.isEmpty else { return data }

    // Keep the preferred branch's identity even if its tip fell outside the commit cap.
    let localTipByName = collectBranchTips(commits: commits, kind: .local)
    let remoteTipByName = collectBranchTips(commits: commits, kind: .remote)

    let resolvedMain: String? = {
      if let m = preferredMain {
        if localTipByName[m] != nil { return m }
        if remoteTipByName["origin/\(m)"] != nil { return "origin/\(m)" }
        return m
      }
      if localTipByName["main"] != nil { return "main" }
      if localTipByName["master"] != nil { return "master" }
      if let c = currentBranch, localTipByName[c] != nil { return c }
      if remoteTipByName["origin/main"] != nil { return "origin/main" }
      if remoteTipByName["origin/master"] != nil { return "origin/master" }
      return commits.lazy.flatMap(\.refs).first(where: { $0.kind == .local })?.name
        ?? commits.lazy.flatMap(\.refs).first(where: { $0.kind == .remote })?.name
    }()

    let mainTipHash: String? = {
      // Nil when the main branch exists in the repo, but its tip fell outside the commit cap.
      if let m = resolvedMain { return localTipByName[m] ?? remoteTipByName[m] }
      return headHash ?? commits.first?.hash
    }()

    // Reserve lane zero for the first-parent chain of main.
    var mainSpineSet = Set<String>()
    if var cur = mainTipHash {
      while let row = rows[cur], mainSpineSet.insert(cur).inserted {
        guard let firstParent = commits[row].parents.first else { break }
        cur = firstParent
      }
    }

    let reserveLaneZero = !mainSpineSet.isEmpty
    let start = reserveLaneZero ? 1 : 0
    var activeLanes: [String?] = reserveLaneZero ? [mainTipHash] : []
    var laneColors: [Int] = reserveLaneZero ? [0] : []
    var nextColorIndex = 1

    func allocateOffshootLane(expecting hash: String?) -> (lane: Int, color: Int) {
      let color = nextColorIndex
      nextColorIndex += 1
      if let idx = (start..<activeLanes.count).first(where: { activeLanes[$0] == nil }) {
        activeLanes[idx] = hash
        laneColors[idx] = color
        return (idx, color)
      }
      activeLanes.append(hash)
      laneColors.append(color)
      return (activeLanes.count - 1, color)
    }

    var nodes: [GitGraphNode] = []
    nodes.reserveCapacity(commits.count)
    var maxLane = 0

    for (row, commit) in commits.enumerated() {
      let onMain = mainSpineSet.contains(commit.hash)
      let lane: Int
      let color: Int

      if onMain {
        lane = 0
        color = 0
        // Any offshoot lane waiting on this main commit has now reconnected to the spine.
        for idx in 1..<activeLanes.count where activeLanes[idx] == commit.hash {
          activeLanes[idx] = nil
        }
        activeLanes[0] = commit.parents.first.flatMap { mainSpineSet.contains($0) ? $0 : nil }
      } else {
        if let existing = (start..<activeLanes.count).first(where: { activeLanes[$0] == commit.hash }) {
          lane = existing
          color = laneColors[existing]
          for idx in (existing + 1)..<activeLanes.count where activeLanes[idx] == commit.hash {
            activeLanes[idx] = nil
          }
        } else {
          (lane, color) = allocateOffshootLane(expecting: commit.hash)
        }

        // Keep this offshoot lane reserved until its first parent is reached (even when
        // the parent is on `main` or shared with another branch), so no intermediate node
        // is placed on top of the vertical segment dropping down to that parent.
        activeLanes[lane] = commit.parents.first.flatMap { rows[$0] != nil ? $0 : nil }
      }

      // Secondary parents get dedicated offshoot lanes when loaded and not already claimed.
      for parent in commit.parents.dropFirst()
        where rows[parent] != nil && !mainSpineSet.contains(parent) && !activeLanes.dropFirst(start).contains(parent)
      {
        _ = allocateOffshootLane(expecting: parent)
      }

      maxLane = max(maxLane, lane)
      nodes.append(GitGraphNode(
        commit: commit,
        row: row,
        lane: lane,
        colorIndex: color,
        isOnMainSpine: onMain
      ))
    }

    // A remote branch at the same commit as its local counterpart adds nothing.
    var tips = localTipByName.map { (name: $0.key, tip: $0.value, remote: false) }
    for (name, tip) in remoteTipByName where localTipByName[stripRemotePrefix(name)] != tip {
      tips.append((name, tip, true))
    }
    tips.sort { a, b in
      let aMain = a.name == resolvedMain, bMain = b.name == resolvedMain
      if aMain != bMain { return aMain }
      let aCur = a.name == currentBranch, bCur = b.name == currentBranch
      if aCur != bCur { return aCur }
      return a.name < b.name
    }

    func ancestors(of tip: String) -> Set<String> {
      var visited = Set<String>()
      var stack = [tip]
      while let hash = stack.popLast() {
        guard visited.insert(hash).inserted, let row = rows[hash] else { continue }
        for parent in commits[row].parents where rows[parent] != nil && !visited.contains(parent) {
          stack.append(parent)
        }
      }
      return visited
    }

    // Only report ahead/behind counts from the DAG when the graph isn't truncated,
    // so we never display an undercounted number as exact.
    let mainAncestors: Set<String> = (!wasTruncated ? mainTipHash : nil)
      .map { ancestors(of: $0) } ?? []
    var branchSummaries: [GitBranchSummary] = []
    for (name, tip, remote) in tips {
      let reachable = tip == mainTipHash && !mainAncestors.isEmpty ? mainAncestors : ancestors(of: tip)
      for hash in reachable {
        if let row = rows[hash] { nodes[row].reachableFromBranches.append(name) }
      }
      var summary = GitBranchSummary(
        name: name, tipHash: tip, isCurrent: !remote && name == currentBranch, isMain: name == resolvedMain,
        isRemote: remote, colorIndex: rows[tip].map { nodes[$0].colorIndex } ?? 0)
      if !summary.isMain, !mainAncestors.isEmpty {
        let shared = reachable.count(where: mainAncestors.contains)
        summary.aheadOfMain = reachable.count - shared
        summary.behindMain = mainAncestors.count - shared
      }
      branchSummaries.append(summary)
    }
    nameLines(&nodes, mainBranch: resolvedMain, rows: rows)

    // Nodes are already in row order. Draw lane zero last so it stays on top.
    var edges: [GitGraphEdge] = []
    var spine: [GitGraphEdge] = []
    for node in nodes {
      for (pIdx, parentHash) in node.commit.parents.enumerated() {
        let isMerge = pIdx > 0
        // A parent beyond the commit cap gets a stub one row down in the child's lane.
        let parent = rows[parentHash].map { nodes[$0] }
        // A lane change takes the parent's color for merges and for offshoots leaving `main`.
        var color = node.colorIndex
        if let parent, parent.lane != node.lane, isMerge || node.lane == 0 { color = parent.colorIndex }
        let edge = GitGraphEdge(
          fromRow: node.row,
          fromLane: node.lane,
          toRow: parent?.row ?? node.row + 1,
          toLane: parent?.lane ?? node.lane,
          colorIndex: color,
          isMerge: isMerge,
          isTruncated: parent == nil
        )
        if edge.fromLane == 0 && edge.toLane == 0 {
          spine.append(edge)
        } else {
          edges.append(edge)
        }
      }
    }
    edges.append(contentsOf: spine)

    branchSummaries.sort { a, b in
      if a.isMain != b.isMain { return a.isMain }
      if a.isCurrent != b.isCurrent { return a.isCurrent }
      if a.isRemote != b.isRemote { return !a.isRemote }
      let rowA = rows[a.tipHash] ?? Int.max
      let rowB = rows[b.tipHash] ?? Int.max
      if rowA != rowB { return rowA < rowB }
      return a.name < b.name
    }

    data.state = .loaded
    data.mainBranch = resolvedMain
    data.headHash = headHash ?? commits.first(where: \.isHead)?.hash
    data.nodes = nodes
    data.edges = edges
    data.branches = branchSummaries
    if let branchListing {
      data.allBranches = parseBranchEntries(branchListing, currentBranch: currentBranch, mainBranch: resolvedMain)
    } else {
      data.allBranches = sortedEntries(branchSummaries.map {
        GitBranchEntry(
          name: $0.name, isRemote: $0.isRemote, isCurrent: $0.isCurrent, isMain: $0.isMain, tipHash: $0.tipHash,
          date: rows[$0.tipHash].map { commits[$0].date })
      })
    }
    data.laneCount = maxLane + 1
    data.wasTruncated = wasTruncated
    return data
  }

  private static func collectBranchTips(commits: [GitGraphCommit], kind: GitRef.Kind) -> [String: String] {
    var tips: [String: String] = [:]
    for c in commits {
      for ref in c.refs where ref.kind == kind {
        if tips[ref.name] == nil { tips[ref.name] = c.hash }
      }
    }
    return tips
  }

  /// Strip `"origin/"` or another remote prefix from a remote-tracking branch name.
  package static func stripRemotePrefix(_ remoteBranch: String) -> String {
    guard let slash = remoteBranch.firstIndex(of: "/") else { return remoteBranch }
    return String(remoteBranch[remoteBranch.index(after: slash)...])
  }

  // MARK: - Read-Only Git Loader (call off the main thread)

  /// Load the repository's branch graph using read-only git commands via `Shell` / `Git`.
  public static func load(
    cwd: String, commitCap: Int = defaultCommitCap, scope: GitGraphScope = .all, includeRemotes: Bool = true
  ) -> GitGraphData {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
      return GitGraphData(
        state: .error("Directory no longer exists: \(cwd)"),
        commitCap: commitCap
      )
    }

    guard let root = Git.topLevel(cwd) else {
      return GitGraphData(state: .notARepo, commitCap: commitCap)
    }

    let currentBranch = Git.currentBranch(cwd)
    // Use directory-rollup status with --no-optional-locks so refresh never touches index.lock
    // or expands huge untracked folders.
    let status = Git.statusRaw(cwd).map(Git.parseStatus)

    let headHash = Git.output(roGit(cwd, ["rev-parse", "--verify", "--quiet", "HEAD"]))
      .flatMap { isValidHash($0) ? $0 : nil }
    let isDetached = headHash != nil && currentBranch == nil

    let refsRes = roGit(cwd, [
      "for-each-ref",
      "--format=\(refFormat)",
      "refs/heads", "refs/remotes", "refs/tags",
    ])
    let refsByHash = refsRes.ok ? parseForEachRef(refsRes.stdout, currentBranch: currentBranch) : nil

    // `--all` leaves out refs/stash so temporary stash commits don't clutter the graph, and
    // HEAD is explicit so a detached one stays visible alongside the branches.
    let cap = max(1, commitCap)
    let base = Git.baseBranch(cwd)
    let refNames = Set((refsRes.ok ? refsRes.stdout : "").split(separator: "\n").compactMap {
      $0.split(separator: "\t", maxSplits: 1).first.map(String.init)
    })
    func revisions(_ scope: GitGraphScope) -> [String]? {
      logRevisions(
        scope: scope, includeRemotes: includeRemotes, hasHead: headHash != nil, mainBranch: base, refs: refNames)
    }
    let scoped = revisions(scope)
    var logArgs = ["log"] + (scoped ?? revisions(.all) ?? [])
    logArgs += ["--topo-order", "-n", "\(cap + 1)", "-z", "--format=\(logFormat())"]

    let logRes = roGit(cwd, logArgs)
    // Unborn repo with zero commits exits non-zero from `git log`.
    if !logRes.ok && headHash != nil {
      return GitGraphData(
        state: .error(Git.fail(logRes).message),
        repoRoot: root,
        currentBranch: currentBranch,
        headHash: headHash,
        isDetachedHead: isDetached,
        commitCap: cap
      )
    }

    var commits = logRes.ok
      ? parseLog(logRes.stdout, headHash: headHash, currentBranch: currentBranch, refsByHash: refsByHash)
      : []
    if commits.isEmpty {
      // `build` reports an empty commit list as `.emptyRepo` with the working-tree counts.
      return build(
        commits: [], mainBranch: currentBranch ?? "main", currentBranch: currentBranch,
        repoRoot: root, status: status, commitCap: cap)
    }

    let truncated = commits.count > cap
    if truncated { commits = Array(commits.prefix(cap)) }
    // Newer commits on main can fill every row, and the branch that was asked for would be
    // missing. Then half the rows go to it. Topological order holds back a branch's ancestors
    // until the branch itself is listed, so none of the rows kept belong below the added ones.
    if truncated, let own = scoped?.first, case .branch = scope {
      let format = "--format=\(logFormat())"
      let ownRes = roGit(cwd, ["log", own, "--topo-order", "-n", "\(max(1, cap / 2))", "-z", format])
      let ownCommits = ownRes.ok
        ? parseLog(ownRes.stdout, headHash: headHash, currentBranch: currentBranch, refsByHash: refsByHash) : []
      if let tip = ownCommits.first, !commits.contains(where: { $0.hash == tip.hash }) {
        commits = Array(commits.prefix(max(0, cap - ownCommits.count))) + ownCommits
      }
    }

    var data = build(
      commits: commits,
      mainBranch: base,
      currentBranch: currentBranch,
      headHash: headHash,
      isDetachedHead: isDetached,
      repoRoot: root,
      status: status,
      commitCap: cap,
      wasTruncated: truncated,
      branchListing: refsRes.ok ? refsRes.stdout : nil
    )
    data.scope = scoped == nil ? .all : scope
    return data
  }

  /// Load per-file diff summary and full containing-branch list for one commit (read-only).
  public static func loadCommitDetail(cwd: String, hash: String) -> GitCommitDetail {
    guard isValidHash(hash) else { return GitCommitDetail(hash: hash) }
    // `--first-parent -m` shows the changes a merge commit brought into its target branch.
    // `--root` lists added files on the initial commit. `--` separates revisions from pathspecs.
    let numstatRes = roGit(cwd, [
      "show", "--format=", "--numstat", "-z", "-m", "--first-parent", "--root", "-M", hash, "--",
    ])
    let statusRes = roGit(cwd, [
      "show", "--format=", "--name-status", "-z", "-m", "--first-parent", "--root", "-M", hash, "--",
    ])
    let files = parseCommitFiles(
      numstat: numstatRes.ok ? numstatRes.stdout : "",
      nameStatus: statusRes.ok ? statusRes.stdout : ""
    )

    let branchRes = roGit(cwd, ["branch", "--format=%(refname:short)", "--contains", hash])
    let branches = branchRes.ok
      ? branchRes.stdout.split(separator: "\n").map(String.init)
      : []

    return GitCommitDetail(hash: hash, files: files, containingBranches: branches)
  }
}
