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

  public var totalAdded: Int { files.compactMap(\.added).reduce(0, +) }
  public var totalRemoved: Int { files.compactMap(\.removed).reduce(0, +) }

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
  public var isMerge: Bool
  /// True when the parent commit lies beyond the loaded `commitCap`.
  public var isTruncated: Bool

  public init(
    fromRow: Int, fromLane: Int, toRow: Int, toLane: Int,
    colorIndex: Int, isMerge: Bool = false, isTruncated: Bool = false
  ) {
    self.fromRow = fromRow
    self.fromLane = fromLane
    self.toRow = toRow
    self.toLane = toLane
    self.colorIndex = colorIndex
    self.isMerge = isMerge
    self.isTruncated = isTruncated
  }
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
  public var reachableFromBranches: [String]
  /// The branch this commit's line belongs to, when a ref or a merge message names it.
  /// Commits with the same `colorIndex` are one line.
  public var lineName: String?

  public init(
    commit: GitGraphCommit,
    row: Int,
    lane: Int,
    colorIndex: Int,
    isOnMainSpine: Bool,
    reachableFromBranches: [String] = []
  ) {
    self.commit = commit
    self.row = row
    self.lane = lane
    self.colorIndex = colorIndex
    self.isOnMainSpine = isOnMainSpine
    self.reachableFromBranches = reachableFromBranches
  }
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

  public init(
    name: String,
    tipHash: String,
    isCurrent: Bool = false,
    isMain: Bool = false,
    isRemote: Bool = false,
    colorIndex: Int = 0,
    aheadOfMain: Int? = nil,
    behindMain: Int? = nil
  ) {
    self.name = name
    self.tipHash = tipHash
    self.isCurrent = isCurrent
    self.isMain = isMain
    self.isRemote = isRemote
    self.colorIndex = colorIndex
    self.aheadOfMain = aheadOfMain
    self.behindMain = behindMain
  }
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
  public var nodes: [GitGraphNode]
  public var edges: [GitGraphEdge]
  public var branches: [GitBranchSummary]
  /// Every branch in the repository, also those older than the loaded commits.
  public var allBranches: [GitBranchEntry] = []
  /// What was loaded, which is everything when the asked-for branch no longer exists.
  public var scope: GitGraphScope = .all
  public var laneCount: Int
  public var commitCap: Int
  public var wasTruncated: Bool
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
    nodes: [GitGraphNode] = [],
    edges: [GitGraphEdge] = [],
    branches: [GitBranchSummary] = [],
    laneCount: Int = 1,
    commitCap: Int = GitGraph.defaultCommitCap,
    wasTruncated: Bool = false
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
    self.nodes = nodes
    self.edges = edges
    self.branches = branches
    self.laneCount = laneCount
    self.commitCap = commitCap
    self.wasTruncated = wasTruncated
  }
}

// MARK: - Graph Engine (Pure + Read-Only Git Queries)

public enum GitGraph {
  /// Maximum commits loaded per refresh so large repositories remain fast.
  public static let defaultCommitCap = 200

  /// NUL-framed format for `git log -z`. Git commit metadata cannot contain NUL bytes,
  /// so splitting by `\0` is immune to arbitrary characters in author names or commit bodies.
  /// Each commit emits 8 fields followed by `-z`'s trailing NUL (9th empty/boundary).
  static let logFormat = "%H%x00%h%x00%P%x00%D%x00%an%x00%at%x00%s%x00%b"
  static let logFieldCount = 8

  /// Validate a git object ID (4..64 hex characters) so forged text can never look like an option or shell token.
  package static func isValidHash(_ s: String) -> Bool {
    guard s.count >= 4, s.count <= 64 else { return false }
    return s.utf8.allSatisfy { b in
      (b >= 48 && b <= 57) || (b >= 65 && b <= 70) || (b >= 97 && b <= 102)
    }
  }

  /// Read-only git helper that avoids grabbing `.git/index.lock` (`--no-optional-locks`).
  private static func roGit(_ cwd: String, _ args: [String], timeout: TimeInterval = 30) -> Shell.Result {
    Shell.run(
      ["git", "--no-optional-locks", "-c", "core.quotepath=off", "-C", cwd] + args,
      timeout: timeout
    )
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
    guard !raw.isEmpty else { return [] }
    let tokens = raw.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
    var out: [GitGraphCommit] = []
    var seen = Set<String>()
    var idx = 0
    while idx + logFieldCount <= tokens.count {
      let hash = tokens[idx].trimmingCharacters(in: .whitespacesAndNewlines)
      let shortRaw = tokens[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
      let parentsRaw = tokens[idx + 2].trimmingCharacters(in: .whitespacesAndNewlines)
      let decRaw = tokens[idx + 3]
      let author = tokens[idx + 4]
      let epochStr = tokens[idx + 5].trimmingCharacters(in: .whitespacesAndNewlines)
      let subject = tokens[idx + 6].trimmingCharacters(in: .newlines)
      let body = tokens[idx + 7].trimmingCharacters(in: .whitespacesAndNewlines)
      idx += logFieldCount

      guard isValidHash(hash), seen.insert(hash).inserted else { continue }
      let shortHash = isValidHash(shortRaw) ? shortRaw : String(hash.prefix(7))
      let parents = parentsRaw.isEmpty
        ? []
        : parentsRaw.split(separator: " ").map(String.init).filter(isValidHash)
      let epoch = TimeInterval(epochStr) ?? 0

      let parsedDec = parseDecorations(decRaw, currentBranch: currentBranch)
      let isHead = (headHash != nil && hash == headHash) || parsedDec.isHead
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
    _ raw: String,
    currentBranch: String? = nil,
    remoteNames: Set<String> = ["origin", "upstream"]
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
      } else if let slash = token.firstIndex(of: "/"),
        remoteNames.contains(String(token[..<slash]))
      {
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
      let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
      guard parts.count >= 2 else { continue }
      let fullRef = String(parts[0])
      let directHash = String(parts[1])
      let peeledHash = parts.count >= 3 ? String(parts[2]) : ""
      let symref = parts.count >= 4 ? String(parts[3]) : ""
      // Skip symbolic aliases like `refs/remotes/origin/HEAD`.
      if !symref.isEmpty { continue }
      let targetHash = peeledHash.isEmpty ? directHash : peeledHash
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
    let nsTokens = nameStatus.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
    var i = 0
    while i < nsTokens.count {
      let tok = nsTokens[i].trimmingCharacters(in: .whitespacesAndNewlines)
      i += 1
      guard !tok.isEmpty else { continue }
      let letter = String(tok.prefix(1))
      if (letter == "R" || letter == "C") && i + 1 < nsTokens.count {
        let oldPath = nsTokens[i]
        let newPath = nsTokens[i + 1]
        i += 2
        if statusMap[newPath] == nil { order.append(newPath) }
        statusMap[newPath] = (letter, oldPath)
      } else if i < nsTokens.count {
        let path = nsTokens[i]
        i += 1
        if statusMap[path] == nil { order.append(path) }
        statusMap[path] = (letter, nil)
      }
    }

    var counts: [String: (Int?, Int?)] = [:]
    let numTokens = numstat.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
    var j = 0
    while j < numTokens.count {
      let entry = numTokens[j]
      j += 1
      let fields = entry.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
      guard fields.count == 3 else { continue }
      let addStr = String(fields[0]).trimmingCharacters(in: .whitespacesAndNewlines)
      let delStr = String(fields[1]).trimmingCharacters(in: .whitespacesAndNewlines)
      let added = addStr == "-" ? nil : Int(addStr)
      let removed = delStr == "-" ? nil : Int(delStr)
      let path: String
      if fields[2].isEmpty {
        guard j + 1 < numTokens.count else { break }
        path = numTokens[j + 1]
        j += 2
      } else {
        path = String(fields[2])
      }
      counts[path] = (added, removed)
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
    wasTruncated: Bool = false
  ) -> GitGraphData {
    let staged = status?.files.filter { $0.area == .staged }.count ?? 0
    let unstaged = status?.files.filter { $0.area == .unstaged }.count ?? 0
    let untracked = status?.files.filter { $0.area == .untracked }.count ?? 0

    // Deduplicate defensively so malformed caller data can never crash Dictionary creation.
    var seenHashes = Set<String>()
    let commits = rawCommits.filter { seenHashes.insert($0.hash).inserted }

    // What an empty repository reports; a loaded one fills in the rest below.
    var data = GitGraphData(
      state: .emptyRepo,
      repoRoot: repoRoot,
      mainBranch: preferredMain,
      currentBranch: currentBranch,
      headHash: headHash,
      isDetachedHead: isDetachedHead,
      stagedCount: staged,
      unstagedCount: unstaged,
      untrackedCount: untracked,
      commitCap: commitCap
    )
    guard !commits.isEmpty else { return data }

    let commitByHash = Dictionary(uniqueKeysWithValues: commits.map { ($0.hash, $0) })

    // 1. Choose the main spine branch.
    // If an explicit `preferredMain` was provided (e.g. `main`), keep its identity even if
    // its tip was sliced past the commit cap rather than mislabeling a feature branch as main.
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

    // 2. Trace the first-parent chain from `main`'s tip so lane 0 is always a straight vertical spine.
    var mainSpineSet = Set<String>()
    if var cur = mainTipHash {
      while let c = commitByHash[cur], mainSpineSet.insert(cur).inserted {
        guard let firstParent = c.parents.first else { break }
        cur = firstParent
      }
    }

    // 3. Assign lanes row by row (top = newest, bottom = oldest).
    // Lane 0 is exclusively reserved for `mainSpineSet` whenever `mainSpineSet` is non-empty.
    let reserveLaneZero = !mainSpineSet.isEmpty
    var activeLanes: [String?] = reserveLaneZero ? [mainTipHash] : []
    var laneColors: [Int] = reserveLaneZero ? [0] : []
    var nextColorIndex = 1

    func allocateOffshootLane(expecting hash: String?) -> (lane: Int, color: Int) {
      let color = nextColorIndex
      nextColorIndex += 1
      let start = reserveLaneZero ? 1 : 0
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
        // Secondary parents (merged feature branches) get dedicated offshoot lanes when loaded.
        for mergeParent in commit.parents.dropFirst()
          where commitByHash[mergeParent] != nil && !mainSpineSet.contains(mergeParent)
        {
          if !activeLanes.dropFirst().contains(mergeParent) {
            _ = allocateOffshootLane(expecting: mergeParent)
          }
        }
      } else {
        let start = reserveLaneZero ? 1 : 0
        if let existing = (start..<activeLanes.count).first(where: { activeLanes[$0] == commit.hash }) {
          lane = existing
          color = laneColors[existing]
          for idx in (existing + 1)..<activeLanes.count where activeLanes[idx] == commit.hash {
            activeLanes[idx] = nil
          }
        } else {
          let fresh = allocateOffshootLane(expecting: commit.hash)
          lane = fresh.lane
          color = fresh.color
        }

        // Keep this offshoot lane reserved until its first parent is reached (even when
        // the parent is on `main` or shared with another branch), so no intermediate node
        // is placed on top of the vertical segment dropping down to that parent.
        activeLanes[lane] = commit.parents.first.flatMap { commitByHash[$0] != nil ? $0 : nil }

        // Secondary parents inside an offshoot branch also reserve lanes if unclaimed and loaded.
        for mergeParent in commit.parents.dropFirst()
          where commitByHash[mergeParent] != nil && !mainSpineSet.contains(mergeParent)
        {
          if !(start..<activeLanes.count).contains(where: { activeLanes[$0] == mergeParent }) {
            _ = allocateOffshootLane(expecting: mergeParent)
          }
        }
      }

      if lane > maxLane { maxLane = lane }
      nodes.append(GitGraphNode(
        commit: commit,
        row: row,
        lane: lane,
        colorIndex: color,
        isOnMainSpine: onMain
      ))
    }

    // 4. Compute which branches can reach each commit within the loaded DAG.
    let nodeIndexByHash = Dictionary(uniqueKeysWithValues: nodes.enumerated().map { ($1.commit.hash, $0) })
    let reachableByHash = computeBranchReachability(
      commits: commits,
      commitByHash: commitByHash,
      localTips: localTipByName,
      remoteTips: remoteTipByName,
      mainBranch: resolvedMain,
      currentBranch: currentBranch
    )
    for i in nodes.indices {
      nodes[i].reachableFromBranches = reachableByHash[nodes[i].commit.hash] ?? []
    }

    nameLines(&nodes, mainBranch: resolvedMain)

    // 5. Build edges between every node and its parents, pre-sorted with main-spine edges on top.
    var edges: [GitGraphEdge] = []
    for node in nodes {
      for (pIdx, parentHash) in node.commit.parents.enumerated() {
        let isMerge = pIdx > 0
        // A parent beyond the commit cap gets a stub one row down in the child's lane.
        let parent = nodeIndexByHash[parentHash].map { nodes[$0] }
        // A lane change takes the parent's color for merges and for offshoots leaving `main`.
        var color = node.colorIndex
        if let parent, parent.lane != node.lane, isMerge || node.lane == 0 { color = parent.colorIndex }
        edges.append(GitGraphEdge(
          fromRow: node.row,
          fromLane: node.lane,
          toRow: parent?.row ?? node.row + 1,
          toLane: parent?.lane ?? node.lane,
          colorIndex: color,
          isMerge: isMerge,
          isTruncated: parent == nil
        ))
      }
    }
    edges.sort { a, b in
      let aMain = a.fromLane == 0 && a.toLane == 0
      let bMain = b.fromLane == 0 && b.toLane == 0
      if aMain != bMain { return !aMain }
      return a.fromRow < b.fromRow
    }

    // 6. Build branch summaries for the legend / quick-jump bar.
    // Only report ahead/behind counts from the DAG when the graph isn't truncated,
    // so we never display an undercounted number as exact.
    let mainAncestors: Set<String> = (!wasTruncated ? mainTipHash : nil)
      .map { ancestors(of: $0, in: commitByHash) } ?? []
    func makeSummary(name: String, tip: String, isRemote: Bool) -> GitBranchSummary {
      let tipNode = nodeIndexByHash[tip].map { nodes[$0] }
      let isMain = name == resolvedMain
      let isCur = !isRemote && name == currentBranch
      var ahead: Int?
      var behind: Int?
      if !isMain, !wasTruncated, !mainAncestors.isEmpty {
        let branchAnc = ancestors(of: tip, in: commitByHash)
        ahead = branchAnc.subtracting(mainAncestors).count
        behind = mainAncestors.subtracting(branchAnc).count
      }
      return GitBranchSummary(
        name: name,
        tipHash: tip,
        isCurrent: isCur,
        isMain: isMain,
        isRemote: isRemote,
        colorIndex: tipNode?.colorIndex ?? 0,
        aheadOfMain: ahead,
        behindMain: behind
      )
    }

    var branchSummaries = localTipByName.map { makeSummary(name: $0.key, tip: $0.value, isRemote: false) }
    // A remote branch at the same commit as its local counterpart adds nothing.
    for (name, tip) in remoteTipByName where localTipByName[stripRemotePrefix(name)] != tip {
      branchSummaries.append(makeSummary(name: name, tip: tip, isRemote: true))
    }

    branchSummaries.sort { a, b in
      if a.isMain != b.isMain { return a.isMain }
      if a.isCurrent != b.isCurrent { return a.isCurrent }
      if a.isRemote != b.isRemote { return !a.isRemote }
      let rowA = nodeIndexByHash[a.tipHash] ?? Int.max
      let rowB = nodeIndexByHash[b.tipHash] ?? Int.max
      if rowA != rowB { return rowA < rowB }
      return a.name < b.name
    }

    data.state = .loaded
    data.mainBranch = resolvedMain
    data.headHash = headHash ?? commits.first(where: \.isHead)?.hash
    data.nodes = nodes
    data.edges = edges
    data.branches = branchSummaries
    data.allBranches = sortedEntries(branchSummaries.map {
      GitBranchEntry(
        name: $0.name, isRemote: $0.isRemote, isCurrent: $0.isCurrent, isMain: $0.isMain, tipHash: $0.tipHash,
        date: commitByHash[$0.tipHash]?.date)
    })
    data.laneCount = max(1, maxLane + 1)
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

  private static func ancestors(of tip: String, in byHash: [String: GitGraphCommit]) -> Set<String> {
    var visited = Set<String>()
    var stack = [tip]
    while let cur = stack.popLast() {
      guard visited.insert(cur).inserted, let c = byHash[cur] else { continue }
      for p in c.parents where byHash[p] != nil && !visited.contains(p) {
        stack.append(p)
      }
    }
    return visited
  }

  private static func computeBranchReachability(
    commits: [GitGraphCommit],
    commitByHash: [String: GitGraphCommit],
    localTips: [String: String],
    remoteTips: [String: String],
    mainBranch: String?,
    currentBranch: String?
  ) -> [String: [String]] {
    var orderedNames: [(name: String, tip: String)] = localTips.map { ($0.key, $0.value) }
    // Include remote branches that either have no local counterpart or point to a different tip.
    for (name, tip) in remoteTips where localTips[stripRemotePrefix(name)] != tip {
      orderedNames.append((name, tip))
    }
    orderedNames.sort { a, b in
      let aMain = a.name == mainBranch
      let bMain = b.name == mainBranch
      if aMain != bMain { return aMain }
      let aCur = a.name == currentBranch
      let bCur = b.name == currentBranch
      if aCur != bCur { return aCur }
      return a.name < b.name
    }

    var result: [String: [String]] = [:]
    for (name, tip) in orderedNames {
      for hash in ancestors(of: tip, in: commitByHash) { result[hash, default: []].append(name) }
    }
    return result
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
    let statusRes = roGit(cwd, ["status", "--porcelain=v2", "--branch", "-z"])
    let status = statusRes.ok ? Git.parseStatus(statusRes.stdout) : nil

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
      $0.split(separator: "\t").first.map(String.init)
    })
    func revisions(_ scope: GitGraphScope) -> [String]? {
      logRevisions(
        scope: scope, includeRemotes: includeRemotes, hasHead: headHash != nil, mainBranch: base, refs: refNames)
    }
    let scoped = revisions(scope)
    var logArgs = ["log"] + (scoped ?? revisions(.all) ?? [])
    logArgs += ["--topo-order", "-n", "\(cap + 1)", "-z", "--format=\(logFormat)"]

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
    if truncated, scoped != nil, let own = scoped?.first, case .branch = scope {
      let format = "--format=\(logFormat)"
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
      wasTruncated: truncated
    )
    data.scope = scoped == nil ? .all : scope
    if refsRes.ok {
      data.allBranches = parseBranchEntries(
        refsRes.stdout, currentBranch: currentBranch, mainBranch: data.mainBranch)
    }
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
      ? branchRes.stdout.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
      : []

    return GitCommitDetail(hash: hash, files: files, containingBranches: branches)
  }
}
