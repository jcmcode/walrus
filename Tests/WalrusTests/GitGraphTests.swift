import Foundation
import WalrusCore

func gitGraphParserTests(_ t: T) throws {
  // 1. Parse decorations: HEAD -> main, remote, tag, symbolic origin/HEAD ignored
  let dec = GitGraph.parseDecorations("HEAD -> main, origin/main, origin/HEAD, tag: v1.2.0, feat/ui")
  t.expect(dec.isHead)
  t.eq(dec.refs.count, 4)
  t.expect(dec.refs.contains(GitRef(kind: .local, name: "main", isCurrent: true)))
  t.expect(dec.refs.contains(GitRef(kind: .remote, name: "origin/main")))
  t.expect(dec.refs.contains(GitRef(kind: .tag, name: "v1.2.0")))
  t.expect(dec.refs.contains(GitRef(kind: .local, name: "feat/ui")))

  // Detached HEAD decoration
  let det = GitGraph.parseDecorations("HEAD, tag: rc1")
  t.expect(det.isHead)
  t.expect(det.refs.contains(GitRef(kind: .head, name: "HEAD", isCurrent: true)))
  t.expect(det.refs.contains(GitRef(kind: .tag, name: "rc1")))

  // 2. Parse for-each-ref with 4th %(symref) column: skips symbolic origin/HEAD, keeps real team/HEAD
  let refOut = [
    "refs/heads/main\t1111111\t\t",
    "refs/heads/feat/auth\t2222222\t\t",
    "refs/remotes/origin/main\t1111111\t\t",
    "refs/remotes/origin/HEAD\t1111111\t\trefs/remotes/origin/main",
    "refs/remotes/origin/team/HEAD\t2222222\t\t",
    "refs/tags/v1.0\t9999999\t1111111\t",
  ].joined(separator: "\n")
  let parsedRefs = GitGraph.parseForEachRef(refOut, currentBranch: "feat/auth")
  t.eq(parsedRefs["1111111"]?.count, 3)  // main, origin/main, v1.0 (symbolic origin/HEAD skipped)
  t.eq(parsedRefs["2222222"]?.count, 2)  // feat/auth + non-symbolic origin/team/HEAD
  t.expect(parsedRefs["2222222"]?.contains(GitRef(kind: .remote, name: "origin/team/HEAD")) == true)

  // 3. Parse NUL-framed git log: immune to 0x1e / 0x1f bytes inside commit body/author & rejects forged hashes
  let rawLog = [
    "aaaa111", "aaaa111", "bbbb222 cccc333", "HEAD -> main", "Alice\u{1f}Smith", "1700000100",
    "Merge branch 'feat'", "Body with \u{1e}record\u{1f}control bytes\nline two",
    "--output=/tmp/bad", "--bad", "", "", "Evil", "1700000050", "Forged option", "",
    "aaaa111", "aaaa111", "", "", "Dup", "1700000050", "Duplicate hash ignored", "",
    "bbbb222", "bbbb222", "", "", "Bob", "1700000000", "Initial commit", "",
  ].joined(separator: "\0") + "\0"
  let commits = GitGraph.parseLog(rawLog, headHash: "aaaa111", currentBranch: "main")
  t.eq(commits.count, 2)
  t.eq(commits[0].hash, "aaaa111")
  t.eq(commits[0].parents, ["bbbb222", "cccc333"])
  t.eq(commits[0].author, "Alice\u{1f}Smith")
  t.expect(commits[0].isMerge)
  t.expect(commits[0].isHead)
  t.eq(commits[0].body, "Body with \u{1e}record\u{1f}control bytes\nline two")
  t.eq(commits[1].hash, "bbbb222")
  t.eq(commits[1].parents, [])
  t.expect(!commits[1].isHead)

  // Hash validation
  t.expect(GitGraph.isValidHash("a4f91c2"))
  t.expect(!GitGraph.isValidHash("--output=/tmp/x"))
  t.expect(!GitGraph.isValidHash("abc; rm -rf /"))

  // 4. Parse commit files (numstat + name-status with rename and binary)
  let numstat = "12\t3\tSources/App.swift\0-\t-\tAssets/icon.png\04\t1\t\0Old.swift\0New.swift\0"
  let nameStatus = "M\0Sources/App.swift\0A\0Assets/icon.png\0R100\0Old.swift\0New.swift\0"
  let files = GitGraph.parseCommitFiles(numstat: numstat, nameStatus: nameStatus)
  t.eq(files.count, 3)
  t.eq(files[0], GitCommitFileStat(path: "Sources/App.swift", status: "M", added: 12, removed: 3))
  t.eq(files[1], GitCommitFileStat(path: "Assets/icon.png", status: "A", added: nil, removed: nil))
  t.expect(files[1].isBinary)
  t.eq(files[2], GitCommitFileStat(path: "New.swift", origPath: "Old.swift", status: "R", added: 4, removed: 1))
}

func gitGraphLayoutTests(_ t: T) throws {
  func c(
    _ hash: String, parents: [String] = [], subject: String = "",
    refs: [GitRef] = [], isHead: Bool = false
  ) -> GitGraphCommit {
    GitGraphCommit(
      hash: hash, shortHash: String(hash.prefix(7)), parents: parents,
      subject: subject.isEmpty ? "Commit \(hash)" : subject,
      author: "Dev", date: Date(timeIntervalSince1970: 1_700_000_000),
      refs: refs, isHead: isHead)
  }

  // 1. Empty commit list -> emptyRepo
  let empty = GitGraph.build(commits: [])
  t.eq(empty.state, .emptyRepo)
  t.eq(empty.nodes.count, 0)

  // 2. Single linear main branch (including defensive deduplication of duplicate commits)
  let linear = GitGraph.build(
    commits: [
      c("c333333", parents: ["c222222"], refs: [GitRef(kind: .local, name: "main", isCurrent: true)], isHead: true),
      c("c333333", parents: ["c222222"]),
      c("c222222", parents: ["c111111"]),
      c("c111111", parents: []),
    ],
    mainBranch: "main", currentBranch: "main", headHash: "c333333"
  )
  t.eq(linear.state, .loaded)
  t.eq(linear.nodes.count, 3)
  t.eq(linear.laneCount, 1)
  t.expect(linear.nodes.allSatisfy { $0.lane == 0 && $0.isOnMainSpine && $0.colorIndex == 0 })
  t.eq(linear.edges.count, 2)

  // 3. Main spine + merged feature branch + 2 unmerged branches
  let complexCommits = [
    c("f222222", parents: ["f111111"], refs: [GitRef(kind: .local, name: "feat/auth", isCurrent: true)], isHead: true),
    c("f111111", parents: ["m333333"]),
    c("m444444", parents: ["m333333", "u222222"], refs: [GitRef(kind: .local, name: "main")]),
    c("u222222", parents: ["u111111"]),
    c("u111111", parents: ["m222222"]),
    c("g111111", parents: ["m222222"], refs: [GitRef(kind: .local, name: "fix/race")]),
    c("m333333", parents: ["m222222"]),
    c("m222222", parents: ["m111111"]),
    c("m111111", parents: []),
  ]
  let graph = GitGraph.build(
    commits: complexCommits, mainBranch: "main", currentBranch: "feat/auth", headHash: "f222222"
  )
  let byHash = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.commit.hash, $0) })

  for h in ["m444444", "m333333", "m222222", "m111111"] {
    t.eq(byHash[h]?.lane, 0)
    t.eq(byHash[h]?.isOnMainSpine, true)
    t.eq(byHash[h]?.colorIndex, 0)
  }
  for h in ["f222222", "f111111", "u222222", "u111111", "g111111"] {
    t.expect((byHash[h]?.lane ?? 0) >= 1)
    t.eq(byHash[h]?.isOnMainSpine, false)
  }
  t.eq(byHash["f222222"]?.lane, byHash["f111111"]?.lane)
  t.eq(byHash["f222222"]?.colorIndex, byHash["f111111"]?.colorIndex)
  t.eq(byHash["u222222"]?.lane, byHash["u111111"]?.lane)
  t.eq(byHash["u222222"]?.colorIndex, byHash["u111111"]?.colorIndex)
  t.expect(byHash["g111111"]?.lane != byHash["u111111"]?.lane)
  t.expect(byHash["g111111"]?.lane != byHash["f111111"]?.lane)

  let mergeEdge = graph.edges.first {
    $0.fromRow == byHash["m444444"]?.row && $0.toRow == byHash["u222222"]?.row
  }
  t.expect(mergeEdge != nil)
  t.eq(mergeEdge?.isMerge, true)

  // Reachability
  t.eq(byHash["f222222"]?.reachableFromBranches, ["feat/auth"])
  t.expect(byHash["m111111"]?.reachableFromBranches.contains("main") == true)
  t.expect(byHash["m111111"]?.reachableFromBranches.contains("feat/auth") == true)
  t.expect(byHash["m111111"]?.reachableFromBranches.contains("fix/race") == true)

  // Branch summaries: main first, current second, exact ahead/behind when not truncated
  t.eq(graph.branches.first?.name, "main")
  t.eq(graph.branches.dropFirst().first?.name, "feat/auth")
  let authSummary = graph.branches.first { $0.name == "feat/auth" }
  t.eq(authSummary?.aheadOfMain, 2)
  t.eq(authSummary?.behindMain, 3)  // m4, u2, u1

  // 4. Truncated history: emits truncated stub edge, keeps preferred mainBranch name, and omits partial counts
  let truncated = GitGraph.build(
    commits: [
      c("f999999", parents: ["f888888"], refs: [GitRef(kind: .local, name: "feat/x", isCurrent: true)], isHead: true)
    ],
    mainBranch: "main", currentBranch: "feat/x", headHash: "f999999", commitCap: 1, wasTruncated: true
  )
  t.expect(truncated.wasTruncated)
  t.eq(truncated.mainBranch, "main")  // never silently renamed to feat/x
  t.eq(truncated.branches.first?.aheadOfMain, nil)
  t.eq(truncated.edges.count, 1)
  t.eq(truncated.edges[0].isTruncated, true)
}

func gitGraphCommandTests(_ t: T) throws {
  func c(
    _ hash: String, parents: [String] = [], refs: [GitRef] = [], isHead: Bool = false
  ) -> GitGraphCommit {
    GitGraphCommit(hash: hash, shortHash: String(hash.prefix(7)), parents: parents, subject: "msg", refs: refs, isHead: isHead)
  }

  var dirtyStatus = GitStatus()
  dirtyStatus.files = [
    GitFileChange(path: "a.swift", area: .staged, status: "M"),
    GitFileChange(path: "b.swift", area: .unstaged, status: "M"),
  ]

  let graph = GitGraph.build(
    commits: [
      c("f222222", parents: ["f111111"], refs: [GitRef(kind: .local, name: "feat/login")]),
      c("f111111", parents: ["m111111"]),  // historical non-tip commit on slash-named branch `feat/login`
      c("r111111", parents: ["m111111"], refs: [GitRef(kind: .remote, name: "origin/feat/remote")]),
      c("m222222", parents: ["m111111", "u111111"], refs: [GitRef(kind: .local, name: "main", isCurrent: true)], isHead: true),
      c("u111111", parents: ["m111111"]),
      c("m111111", parents: []),
    ],
    mainBranch: "main", currentBranch: "main", headHash: "m222222", status: dirtyStatus
  )

  let byHash = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.commit.hash, $0) })

  // Offshoot branch tip node
  let featCmds = GitGraphCommands.suggestions(for: byHash["f222222"]!, in: graph)
  let featStrings = featCmds.map(\.command)
  t.expect(featStrings.contains("git show f222222"))
  t.expect(featStrings.contains("git diff f222222..HEAD"))
  t.expect(featStrings.contains("git diff main...feat/login"))
  t.expect(featStrings.contains("git switch feat/login"))
  t.expect(featStrings.contains("git merge feat/login"))
  t.expect(featStrings.contains("git rebase main feat/login"))
  t.expect(featStrings.contains("git cherry-pick f222222"))
  t.expect(featCmds.allSatisfy { !$0.explanation.isEmpty })

  // Historical non-tip node on slash-named branch `feat/login` still resolves `feat/login`!
  let histCmds = GitGraphCommands.suggestions(for: byHash["f111111"]!, in: graph)
  t.expect(histCmds.map(\.command).contains("git diff main...feat/login"))
  t.expect(histCmds.map(\.command).contains("git merge feat/login"))

  // Remote-only branch node
  let remoteCmds = GitGraphCommands.suggestions(for: byHash["r111111"]!, in: graph)
  t.expect(remoteCmds.map(\.command).contains("git switch -c feat/remote --track origin/feat/remote"))

  // HEAD merge commit with dirty working tree: no cherry-pick
  let headCmds = GitGraphCommands.suggestions(for: byHash["m222222"]!, in: graph)
  t.expect(headCmds.map(\.command).contains("git diff"))
  t.expect(headCmds.map(\.command).contains("git diff --staged"))
  t.expect(!headCmds.map(\.command).contains { $0.hasPrefix("git cherry-pick") })

  // Detached HEAD
  let detachedGraph = GitGraph.build(
    commits: [
      c("d111111", parents: [], refs: [GitRef(kind: .head, name: "HEAD", isCurrent: true)], isHead: true),
    ],
    mainBranch: nil, currentBranch: nil, headHash: "d111111", isDetachedHead: true
  )
  let detNode = detachedGraph.nodes[0]
  let detCmds = GitGraphCommands.suggestions(for: detNode, in: detachedGraph)
  t.expect(detCmds.map(\.command).contains("git switch -c save-work"))
  t.expect(GitGraphCommands.explain(node: detNode, in: detachedGraph).lowercased().contains("detached"))

  // Shell quoting and option-like ref protection
  t.eq(GitGraphCommands.shellQuote("feat/login-2"), "feat/login-2")
  t.eq(GitGraphCommands.shellQuote("weird branch"), "'weird branch'")
  t.eq(GitGraphCommands.refArg("-weird"), "-- -weird")
  t.eq(GitGraphCommands.refArg("feat/ok"), "feat/ok")
}

func gitGraphRepoTests(_ t: T) throws {
  // 0. Non-existent directory returns .error (not .notARepo)
  let missing = GitGraph.load(cwd: "/tmp/walrus-definitely-missing-\(UUID().uuidString)")
  if case .error = missing.state { t.expect(true) } else { t.expect(false, "expected .error for missing dir") }

  // 1. Not a git repository
  let plain = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-not-repo-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: plain) }
  let notRepo = GitGraph.load(cwd: plain.path)
  t.eq(notRepo.state, .notARepo)

  // 2. Empty repo (git init, zero commits)
  let dir = makeRepo()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  let empty = GitGraph.load(cwd: dir)
  t.eq(empty.state, .emptyRepo)
  t.eq(empty.currentBranch, "main")

  // 3. Populate repo with main, a merged branch, an unmerged branch, and a dirty file
  try "v1\n".write(toFile: dir + "/README.md", atomically: true, encoding: .utf8)
  try git(dir, ["add", "README.md"])
  try git(dir, ["commit", "-m", "Initial commit"])
  let rootHash = try git(dir, ["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)

  // Merged branch `feat/ui`
  try git(dir, ["checkout", "-b", "feat/ui"])
  try "ui\n".write(toFile: dir + "/ui.swift", atomically: true, encoding: .utf8)
  try git(dir, ["add", "ui.swift"])
  try git(dir, ["commit", "-m", "Add UI panel"])

  // Advance main and merge feat/ui with --no-ff
  try git(dir, ["checkout", "main"])
  try "core\n".write(toFile: dir + "/core.swift", atomically: true, encoding: .utf8)
  try git(dir, ["add", "core.swift"])
  try git(dir, ["commit", "-m", "Add core engine"])
  try git(dir, ["merge", "--no-ff", "feat/ui", "-m", "Merge feat/ui into main"])
  let mergeHash = try git(dir, ["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)

  // Unmerged branch `feat/auth`
  try git(dir, ["checkout", "-b", "feat/auth"])
  try "auth\n".write(toFile: dir + "/auth.swift", atomically: true, encoding: .utf8)
  try git(dir, ["add", "auth.swift"])
  try git(dir, ["commit", "-m", "Add auth middleware"])

  // Uncommitted working tree change
  try "wip\n".write(toFile: dir + "/wip.txt", atomically: true, encoding: .utf8)

  let loaded = GitGraph.load(cwd: dir)
  t.eq(loaded.state, .loaded)
  t.eq(loaded.mainBranch, "main")
  t.eq(loaded.currentBranch, "feat/auth")
  t.eq(loaded.isDetachedHead, false)
  t.eq(loaded.nodes.count, 5)
  t.eq(loaded.untrackedCount, 1)
  t.expect(loaded.laneCount >= 2)

  // Verify main spine stays on lane 0
  let mainNodes = loaded.nodes.filter(\.isOnMainSpine)
  t.eq(mainNodes.count, 3)  // Initial, Add core engine, Merge feat/ui
  t.expect(mainNodes.allSatisfy { $0.lane == 0 })

  // Verify commit detail for feat/auth tip, root commit, and merge commit (first-parent diff)
  let headNode = loaded.nodes.first { $0.commit.isHead }!
  t.eq(headNode.commit.subject, "Add auth middleware")
  let detail = GitGraph.loadCommitDetail(cwd: dir, hash: headNode.commit.hash)
  t.eq(detail.files.count, 1)
  t.eq(detail.files[0].path, "auth.swift")
  t.eq(detail.files[0].status, "A")
  t.eq(detail.files[0].added, 1)
  t.expect(detail.containingBranches.contains("feat/auth"))

  let rootDetail = GitGraph.loadCommitDetail(cwd: dir, hash: rootHash)
  t.eq(rootDetail.files.count, 1)
  t.eq(rootDetail.files[0].path, "README.md")
  t.eq(rootDetail.files[0].status, "A")

  let mergeDetail = GitGraph.loadCommitDetail(cwd: dir, hash: mergeHash)
  t.eq(mergeDetail.files.count, 1)
  t.eq(mergeDetail.files[0].path, "ui.swift")
  t.eq(mergeDetail.files[0].status, "A")

  // Invalid hash safely returns empty detail without invoking options
  let bogusDetail = GitGraph.loadCommitDetail(cwd: dir, hash: "--output=/tmp/nope")
  t.eq(bogusDetail.files.count, 0)

  // Verify commit cap truncation
  let capped = GitGraph.load(cwd: dir, commitCap: 2)
  t.eq(capped.nodes.count, 2)
  t.eq(capped.wasTruncated, true)

  // Verify detached HEAD
  try git(dir, ["checkout", "--detach", "HEAD~1"])
  let detached = GitGraph.load(cwd: dir)
  t.eq(detached.state, .loaded)
  t.eq(detached.isDetachedHead, true)
  t.eq(detached.currentBranch, nil)
  t.expect(detached.nodes.contains { $0.commit.isHead })
}
