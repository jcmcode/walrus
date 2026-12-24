import SwiftUI
import WalrusCore

/// Offscreen design snapshots for the branch graph and its rail entry.
@MainActor
enum GitGraphSnapshots: SnapshotArea {
  static func render(_ r: Snapshots.Renderer) {
    let project = Project(name: "walrus", path: "/Users/dev/Projects/walrus")
    let (graph, details) = fixtureGraph()
    let authTip = "a4f91c2000000000000000000000000000000001"
    func graphView(
      _ graph: GitGraphData?, _ details: [String: GitCommitDetail] = [:], selecting selection: String? = nil,
      query: String = "", tab: GitGraphInspectorTab = .commit, cwd: String? = nil
    ) -> GitGraphView {
      GitGraphView(
        project: project, cwd: cwd ?? project.path, previewGraph: graph, previewDetails: details,
        initialSelection: selection, query: query, tab: tab)
    }

    // 1. Main view: checked-out branch's tip selected (HEAD -> feat/oauth-pkce)
    r.shot("git-graph-offshoot", CGSize(width: 1180, height: 740), settle: 0.2) {
      graphView(graph, details, selecting: authTip)
    }

    // 2. Merge commit on main selected
    r.shot("git-graph-merge", CGSize(width: 1180, height: 740), settle: 0.2) {
      graphView(graph, details, selecting: "8e7d6c5000000000000000000000000000000003")
    }

    // 3. Detached HEAD state
    let detached = detachedFixture()
    r.shot("git-graph-detached", CGSize(width: 1080, height: 640), settle: 0.2) {
      graphView(detached.graph, detached.details, selecting: detached.graph.headHash)
    }

    // 4. Empty repository state
    let emptyGraph = GitGraphData(state: .emptyRepo, repoRoot: project.path, mainBranch: "main", currentBranch: "main")
    r.shot("git-graph-empty", CGSize(width: 980, height: 540), settle: 0.2) {
      graphView(emptyGraph)
    }

    r.shot("git-graph-commands", CGSize(width: 1180, height: 740), settle: 0.2) {
      graphView(graph, details, selecting: authTip, tab: .commands)
    }
    r.shot("git-graph-filter", CGSize(width: 900, height: 420), settle: 0.2) {
      graphView(graph, details, selecting: "8e7d6c5000000000000000000000000000000003", query: "theme")
    }
    r.shot("git-graph-no-match", CGSize(width: 900, height: 420), settle: 0.2) {
      graphView(graph, details, selecting: authTip, query: "websocket")
    }
    r.shot("git-graph-not-a-repo", CGSize(width: 900, height: 480), settle: 0.2) {
      graphView(GitGraphData(state: .notARepo))
    }
    r.shot("git-graph-error", CGSize(width: 900, height: 360), settle: 0.2) {
      graphView(GitGraphData(state: .error("fatal: bad object HEAD")))
    }
    r.shot("git-graph-loading", CGSize(width: 900, height: 360), settle: 0.2) { graphView(nil) }
    r.shot("git-graph-key", CGSize(width: 330, height: 350)) { GitGraphKey(graph: graph) }

    // The pointer on the purple line, two rows below its last commit.
    if let line = graph.line(atRow: 6, lane: 1) {
      r.shot("git-graph-hover", CGSize(width: 260, height: 430), settle: 0.2) {
        ZStack(alignment: .topLeading) {
          GitGraphCanvas(graph: graph, selectedHash: authTip)
          GitGraphRailHover(
            graph: graph, selected: graph.node(authTip), spot: .init(line: line, row: 6, lane: 1), onSelect: { _ in }, onFollow: { _ in })
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      }
    }
    GitGraphChecks.run()
    r.shot("git-graph-branches", CGSize(width: 376, height: 200), settle: 0.2) {
      GitBranchList(branches: graph.allBranches, graph: graph, onGo: { _ in }, onScope: { _ in })
    }

    // Long names, a crowded commit, many files and a worktree, at both ends of the width range.
    let crowded = crowdedFixture()
    for (name, width, height) in [("wide", 1180.0, 740.0), ("medium", 760, 640), ("narrow", 520, 760)] {
      r.shot("git-graph-crowded-\(name)", CGSize(width: width, height: height), settle: 0.2) {
        graphView(
          crowded.graph, crowded.details, selecting: crowded.graph.headHash,
          cwd: "/Users/dev/Projects/walrus.worktrees/rework-session-restore-after-unexpected-shutdown")
      }
    }

    // Opt-in: a real repository, because tidy fixtures hide what many branches do to the graph.
    if let live = ProcessInfo.processInfo.environment["WALRUS_GRAPH_LIVE"], !live.isEmpty {
      let data = GitGraph.load(cwd: live)
      for (name, width) in [("wide", 1240.0), ("medium", 820)] {
        r.shot("git-graph-live-\(name)", CGSize(width: width, height: 1000), settle: 0.3) {
          graphView(data, selecting: data.headHash, cwd: live)
        }
      }
      let branch = data.currentBranch ?? data.mainBranch ?? "main"
      let scoped = GitGraph.load(cwd: live, scope: .branch(name: branch, isRemote: false))
      r.shot("git-graph-live-scoped", CGSize(width: 1240, height: 1000), settle: 0.3) {
        graphView(scoped, selecting: scoped.headHash, cwd: live)
      }
      r.shot("git-graph-live-branches", CGSize(width: 376, height: 440), settle: 0.2) {
        GitBranchList(branches: data.allBranches, graph: data, onGo: { _ in }, onScope: { _ in })
      }
    }

    // 5. ActivityRail showing the Git Branch Graph icon below commit/push/pull
    let thread = ThreadInfo(
      projectID: project.id, agent: "claude",
      title: "Add OAuth PKCE flow", cwd: project.path, branch: "feat/oauth-pkce"
    )
    let tmp = FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-gitgraph-snap-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let railModel = Snapshots.scratchModel(in: tmp)
    railModel.projects = [project]
    railModel.threads = [thread]
    railModel.selection = thread.id
    railModel.gitGraphProject = project.id
    railModel.gitGraphCWD = project.path

    var st = GitStatus()
    st.branch = "feat/oauth-pkce"
    st.upstream = "origin/feat/oauth-pkce"
    st.ahead = 2
    st.files = [
      GitFileChange(path: "Sources/Auth/PKCE.swift", area: .staged, status: "M"),
      GitFileChange(path: "Sources/Auth/TokenStore.swift", area: .unstaged, status: "M"),
    ]
    let git = ChromeGitMonitor()
    git.preview(cwd: project.path, summary: GitSyncSummary(st), pr: nil)

    Snapshots.Renderer(dir: r.dir, model: railModel).shot(
      "git-graph-with-rail", CGSize(width: 1240, height: 740), settle: 0.25
    ) {
      HStack(spacing: 0) {
        graphView(graph, details, selecting: authTip)
        Hairline(vertical: true)
        ActivityRail(git: git, thread: thread)
      }
    }
    renderOperations(r)
  }

  /// Fixture graph with linear `main`, 3 other branches (one merged, two active), tags, remotes & HEAD.
  static func fixtureGraph() -> (GitGraphData, [String: GitCommitDetail]) {
    let now = Date()
    func ago(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3600) }

    let hAuth2 = "a4f91c2000000000000000000000000000000001"
    let hAuth1 = "b7c3e10000000000000000000000000000000002"
    let hMainMerge = "8e7d6c5000000000000000000000000000000003"
    let hUi2 = "d2e4f68000000000000000000000000000000004"
    let hUi1 = "9a1b3c5000000000000000000000000000000005"
    let hFix1 = "5f4e3d2000000000000000000000000000000006"
    let hMain3 = "4c3b2a1000000000000000000000000000000007"
    let hMain2 = "2b1a9f8000000000000000000000000000000008"
    let hMain1 = "1a0f8e7000000000000000000000000000000009"

    let commits: [GitGraphCommit] = [
      GitGraphCommit(
        hash: hAuth2, shortHash: "a4f91c2", parents: [hAuth1],
        subject: "Add PKCE verifier and token refresh retry",
        body: "Uses S256 code challenge for desktop OAuth flows and retries once on 401 before prompting.",
        author: "Maya Lin", date: ago(1.2),
        refs: [
          GitRef(kind: .local, name: "feat/oauth-pkce", isCurrent: true),
          GitRef(kind: .remote, name: "origin/feat/oauth-pkce"),
        ],
        isHead: true
      ),
      GitGraphCommit(
        hash: hAuth1, shortHash: "b7c3e10", parents: [hMainMerge],
        subject: "Scaffold OAuth session store and keychain wrapper",
        author: "Maya Lin", date: ago(3.5)
      ),
      GitGraphCommit(
        hash: hMainMerge, shortHash: "8e7d6c5", parents: [hMain3, hUi2],
        subject: "Merge pull request #148 from feat/theme-polish",
        body: "Brings crisp border contrast and theme-aware diff pills into main.",
        author: "Alex Rivera", date: ago(6.0),
        refs: [
          GitRef(kind: .local, name: "main"),
          GitRef(kind: .remote, name: "origin/main"),
          GitRef(kind: .tag, name: "v0.9.4"),
        ]
      ),
      GitGraphCommit(
        hash: hUi2, shortHash: "d2e4f68", parents: [hUi1],
        subject: "Tune light-mode contrast for branch badges",
        author: "Sam Patel", date: ago(9.0),
        refs: [GitRef(kind: .local, name: "feat/theme-polish")]
      ),
      GitGraphCommit(
        hash: hUi1, shortHash: "9a1b3c5", parents: [hMain2],
        subject: "Unify header pill spacing across panels",
        author: "Sam Patel", date: ago(14.0)
      ),
      GitGraphCommit(
        hash: hFix1, shortHash: "5f4e3d2", parents: [hMain2],
        subject: "Avoid ACP reconnect race when Mac wakes from sleep",
        author: "Jordan Kim", date: ago(18.0),
        refs: [
          GitRef(kind: .local, name: "fix/acp-wake"),
          GitRef(kind: .remote, name: "origin/fix/acp-wake"),
        ]
      ),
      GitGraphCommit(
        hash: hMain3, shortHash: "4c3b2a1", parents: [hMain2],
        subject: "Cache file index scans per working directory",
        author: "Alex Rivera", date: ago(26.0)
      ),
      GitGraphCommit(
        hash: hMain2, shortHash: "2b1a9f8", parents: [hMain1],
        subject: "Add workspace split persistence in state.json",
        author: "Maya Lin", date: ago(52.0),
        refs: [GitRef(kind: .tag, name: "v0.9.3")]
      ),
      GitGraphCommit(
        hash: hMain1, shortHash: "1a0f8e7", parents: [],
        subject: "Initial Walrus workspace & ACP client architecture",
        author: "Alex Rivera", date: ago(120.0)
      ),
    ]

    var dirty = GitStatus()
    dirty.files = [
      GitFileChange(path: "Sources/Auth/PKCE.swift", area: .staged, status: "M"),
      GitFileChange(path: "Sources/Auth/TokenStore.swift", area: .unstaged, status: "M"),
    ]

    let graph = GitGraph.build(
      commits: commits,
      mainBranch: "main",
      currentBranch: "feat/oauth-pkce",
      headHash: hAuth2,
      repoRoot: "/Users/dev/Projects/walrus",
      status: dirty
    )

    let details: [String: GitCommitDetail] = [
      hAuth2: GitCommitDetail(
        hash: hAuth2,
        files: [
          GitCommitFileStat(path: "Sources/WalrusCore/Auth/PKCEChallenge.swift", status: "A", added: 84, removed: 0),
          GitCommitFileStat(path: "Sources/WalrusCore/Auth/OAuthClient.swift", status: "M", added: 39, removed: 11),
          GitCommitFileStat(path: "Tests/WalrusTests/OAuthTests.swift", status: "A", added: 62, removed: 0),
        ],
        containingBranches: ["feat/oauth-pkce"]
      ),
      hMainMerge: GitCommitDetail(
        hash: hMainMerge,
        files: [
          GitCommitFileStat(path: "Sources/Walrus/Theme/Theme.swift", status: "M", added: 24, removed: 9),
          GitCommitFileStat(path: "Sources/Walrus/Views/Chrome/TopBar.swift", status: "M", added: 15, removed: 12),
          GitCommitFileStat(path: "Sources/Walrus/Views/Diff/DiffPanel.swift", status: "M", added: 8, removed: 4),
        ],
        containingBranches: ["main", "feat/oauth-pkce"]
      ),
    ]

    return (graph, details)
  }

  /// Everything that strains the layout: names longer than any label, more refs on a commit
  /// than fit, a parent outside the loaded commits, and more files than the panel shows.
  private static func crowdedFixture() -> (graph: GitGraphData, details: [String: GitCommitDetail]) {
    func hash(_ i: Int) -> String { String(format: "%07x", 0xc0de00 + i) + String(repeating: "0", count: 33) }
    let now = Date()
    let long = "feature/rework-session-restore-after-unexpected-shutdown"
    func commit(_ i: Int, _ subject: String, parents: [Int], refs: [GitRef] = [], head: Bool = false) -> GitGraphCommit {
      GitGraphCommit(
        hash: hash(i), parents: parents.map(hash), subject: subject,
        author: i.isMultiple(of: 2) ? "Maya Lin" : "Alexandria Montgomery-Rivera",
        date: now.addingTimeInterval(-Double(i * i) * 40_000), refs: refs, isHead: head)
    }
    let commits = [
      commit(0, "Restore every open session, its split layout and its unsent drafts after an unexpected shutdown", parents: [2],
             refs: [
              GitRef(kind: .local, name: long, isCurrent: true), GitRef(kind: .local, name: "backup/restore"),
              GitRef(kind: .remote, name: "origin/\(long)"), GitRef(kind: .remote, name: "upstream/session-restore"),
              GitRef(kind: .tag, name: "v2.0.0-beta.4"),
             ], head: true),
      commit(1, "Merge branch 'fix/acp-wake'", parents: [4, 3],
             refs: [GitRef(kind: .local, name: "main"), GitRef(kind: .remote, name: "origin/main")]),
      commit(2, "Save drafts as they are typed", parents: [4]),
      commit(3, "Reconnect after sleep", parents: [6], refs: [GitRef(kind: .remote, name: "origin/fix/acp-wake")]),
      commit(4, "Cache file index scans", parents: [6]),
      commit(5, "Try a ring buffer", parents: [6], refs: [GitRef(kind: .local, name: "spike/ring-buffer")]),
      commit(6, "Persist workspace splits", parents: [9], refs: [GitRef(kind: .tag, name: "v1.9.0")]),
    ]
    let graph = GitGraph.build(
      commits: commits, mainBranch: "main", currentBranch: long, headHash: hash(0),
      repoRoot: "/Users/dev/Projects/walrus", commitCap: 7, wasTruncated: true)
    let files = (1...31).map { i in
      GitCommitFileStat(
        path: "Sources/WalrusCore/Session/Restore/RestoreStep\(i).swift", status: i % 5 == 0 ? "D" : i % 3 == 0 ? "A" : "M",
        added: i % 5 == 0 ? 0 : i * 7, removed: i % 3 == 0 ? 0 : i * 2)
    } + [GitCommitFileStat(path: "docs/restore.png", status: "A")]
    return (graph, [hash(0): GitCommitDetail(hash: hash(0), files: files, containingBranches: [long, "backup/restore"])])
  }

  private static func detachedFixture() -> (graph: GitGraphData, details: [String: GitCommitDetail]) {
    let now = Date()
    let h3 = "9c8b7a6000000000000000000000000000000010"
    let h2 = "6f5e4d3000000000000000000000000000000011"
    let h1 = "3c2b1a0000000000000000000000000000000012"

    let commits = [
      GitGraphCommit(
        hash: h3, shortHash: "9c8b7a6", parents: [h2],
        subject: "Ship streaming transcript reducer",
        author: "Alex Rivera", date: now.addingTimeInterval(-3600),
        refs: [GitRef(kind: .local, name: "main")]
      ),
      GitGraphCommit(
        hash: h2, shortHash: "6f5e4d3", parents: [h1],
        subject: "Add parser benchmarks",
        author: "Maya Lin", date: now.addingTimeInterval(-7200),
        refs: [GitRef(kind: .head, name: "HEAD", isCurrent: true)],
        isHead: true
      ),
      GitGraphCommit(
        hash: h1, shortHash: "3c2b1a0", parents: [],
        subject: "Initial commit",
        author: "Alex Rivera", date: now.addingTimeInterval(-86400)
      ),
    ]

    let graph = GitGraph.build(
      commits: commits,
      mainBranch: "main",
      headHash: h2,
      isDetachedHead: true,
      repoRoot: "/Users/dev/Projects/walrus"
    )
    let details = [
      h2: GitCommitDetail(
        hash: h2,
        files: [GitCommitFileStat(path: "Tests/WalrusTests/BenchmarkTests.swift", status: "A", added: 48, removed: 0)],
        containingBranches: ["main"]
      )
    ]
    return (graph, details)
  }
}
