import Foundation
import WalrusCore

/// A repository in a temporary folder, with short helpers for growing history.
private struct PlanRepo {
  let dir: URL
  /// Commits get increasing dates, so nothing in a picture depends on the clock.
  private static nonisolated(unsafe) var clock = 1_700_000_000

  init(_ dir: URL) throws {
    self.dir = dir
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try git(dir, "init", "-q", "-b", "main")
    for (key, value) in [("user.name", "T"), ("user.email", "t@example.com"), ("commit.gpgSign", "false")] {
      try git(dir, "config", key, value)
    }
  }

  func write(_ file: String, _ text: String, in folder: URL? = nil) throws {
    let url = (folder ?? dir).appendingPathComponent(file)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
  }

  @discardableResult
  func commit(_ subject: String, _ files: [String: String], in folder: URL? = nil) throws -> String {
    let at = folder ?? dir
    for (file, text) in files { try write(file, text, in: at) }
    try git(at, "add", "-A")
    Self.clock += 60
    let r = Shell.run(
      ["env", "GIT_AUTHOR_DATE=\(Self.clock) +0000", "GIT_COMMITTER_DATE=\(Self.clock) +0000",
       "git", "-C", at.path, "commit", "-q", "--allow-empty", "-m", subject])
    guard r.ok else { throw GitError(r.stderr) }
    return try id("HEAD", in: at)
  }

  func id(_ rev: String, in folder: URL? = nil) throws -> String {
    let r = Shell.run(["git", "-C", (folder ?? dir).path, "rev-parse", "--verify", rev])
    guard r.ok else { throw GitError(r.stderr) }
    return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Runs the plan's own command where it says to.
  func type(_ plan: GitOperationPlan) -> Shell.Result {
    Shell.run(["sh", "-c", plan.command], cwd: plan.checkout)
  }

  func plan(_ operation: GitOperation, from folder: URL? = nil) -> GitOperationPlan {
    Git.planOperation(operation, cwd: (folder ?? dir).path)
  }
}

private extension GitOperationPlan {
  func line(_ topic: Consequence.Topic) -> String? { consequences.first { $0.topic == topic }?.text }
}

private extension GitGraphData {
  var subjects: [String] { nodes.map(\.commit.subject) }
  func node(_ id: String) -> GitGraphNode? { nodes.first { $0.id == id } }
  /// The subject of the commit that carries `label`.
  func at(_ label: String) -> String? {
    nodes.first { $0.commit.refs.contains { $0.name == label } }?.commit.subject
  }
}

/// What every pair of pictures has to satisfy, whatever the operation.
private func checkPictures(_ t: T, _ plan: GitOperationPlan, line: UInt = #line) {
  for graph in [plan.before, plan.after].compactMap({ $0 }) {
    let ids = graph.nodes.map(\.id)
    t.expect(graph.state == .loaded, "loaded", line: line)
    t.expect(Set(ids).count == ids.count, "unique ids", line: line)
    t.expect(ids.count <= 12, "cropped, got \(ids.count)", line: line)
    let row = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0.row) })
    for node in graph.nodes {
      for parent in node.commit.parents where row[parent] != nil {
        t.expect(row[parent]! > node.row, "\(node.commit.subject) above its parent", line: line)
      }
      if node.commit.hash.hasPrefix("preview:") {
        t.expect(!node.commit.shortHash.hasPrefix("preview"), "a short ID to show", line: line)
      }
    }
    if let main = plan.mainBranch, let node = graph.nodes.first(where: { $0.commit.refs.contains { $0.name == main } }) {
      t.expect(node.lane == 0, "main in lane 0", line: line)
    }
  }
  t.expect(plan.before?.nodes.allSatisfy { !$0.id.hasPrefix("preview:") } ?? true, "before is real", line: line)
  let drawn = Set(((plan.before?.nodes ?? []) + (plan.after?.nodes ?? [])).map(\.id))
  t.expect(plan.marks.keys.allSatisfy(drawn.contains), "marks are drawn", line: line)
  let order: [GitOperationPlan.Consequence.Topic] = [.main, .branch, .history, .files, .remote, .undo]
  let said = plan.consequences.map { order.firstIndex(of: $0.topic)! }
  t.expect(said == said.sorted() && Set(said).count == said.count, "consequences in order", line: line)
}

/// `withDirectory`, spelled like git spells it: on macOS `/var` is a link to `/private/var`.
private func withRepoFolder(_ label: String, _ body: (URL) throws -> Void) throws {
  try withDirectory(label) { dir in
    guard let real = realpath(dir.path, nil) else { throw GitError("no real path") }
    defer { free(real) }
    try body(URL(fileURLWithPath: String(cString: real)))
  }
}

func gitOperationPlanTests(_ t: T) throws {
  try withRepoFolder("plan-merge") { try mergePlans(t, $0) }
  try withRepoFolder("plan-rebase") { try rebasePlans(t, $0) }
  try withRepoFolder("plan-rebase-edges") { try rebaseEdgePlans(t, $0) }
  try withRepoFolder("plan-move") { try movePlans(t, $0) }
  try withRepoFolder("plan-new") { try newPlans(t, $0) }
  try withRepoFolder("plan-edges") { try unusualRepositoryPlans(t, $0) }
  try withRepoFolder("plan-crop") { try croppedPlans(t, $0) }
  try withRepoFolder("plan-run") { try plannedRuns(t, $0) }
  try withRepoFolder("plan-unfinished") { try unfinishedOperations(t, $0) }
}

private func mergePlans(_ t: T, _ dir: URL) throws {
  let r = try PlanRepo(dir.appendingPathComponent("repo"))
  let root = try r.commit("base", ["a": "1\n", "b": "1\n"])
  try git(r.dir, "switch", "-qc", "fix-login")
  try r.commit("f1", ["f1": "x"])
  let tip = try r.commit("f2", ["f2": "x"])
  let merge = GitOperation.merge(.init("fix-login"), into: "main", fastForward: false)

  // main isn't checked out anywhere yet.
  let nowhere = r.plan(merge)
  t.eq(nowhere.blocker?.fix, .instead(.switchBranch(.init("main")), title: "Switch to main"))
  t.expect(nowhere.before != nil && nowhere.after != nil)
  t.eq(nowhere.checkout, r.dir.path)
  checkPictures(t, nowhere)

  // Fast-forward is available and left to the caller.
  try git(r.dir, "switch", "-q", "main")
  let kept = r.plan(merge)
  checkPictures(t, kept)
  t.expect(kept.canRun && kept.canFastForward, kept.blocker?.message ?? "")
  t.eq(kept.title, "Merge fix-login into main")
  t.eq(kept.headline, "Add fix-login's 2 commits to main.")
  t.eq(kept.command, "git merge --no-ff fix-login")
  t.eq(kept.after?.subjects, ["Merge branch 'fix-login'", "f2", "f1", "base"])
  t.eq(kept.before?.subjects, ["f2", "f1", "base"])
  t.eq(kept.marks, ["preview:1": .new])
  t.eq(kept.after?.at("main"), "Merge branch 'fix-login'")
  t.eq(kept.after?.at("fix-login"), "f2")
  t.eq(kept.before?.at("main"), "base")
  t.eq(kept.movedBranches, ["main"])
  t.eq(kept.tips, ["HEAD": root, "refs/heads/main": root, "refs/heads/fix-login": tip])
  t.eq(kept.consequences.first?.label, "main")
  t.expect(kept.consequences.first?.important == true)
  t.eq(kept.line(.main), "Moves forward by 1 merge commit, bringing in 2 commits.")
  t.expect(kept.line(.files)?.hasPrefix("2 files change in ") == true)
  t.eq(kept.line(.undo), "Undo puts main back at \(root.prefix(7)).")
  t.eq(kept, r.plan(merge))

  let forward = r.plan(.merge(.init("fix-login"), into: "main", fastForward: true))
  checkPictures(t, forward)
  t.eq(forward.command, "git merge --ff-only fix-login")
  t.eq(forward.after?.at("main"), "f2")
  t.eq(forward.after?.headHash, tip)
  t.expect(forward.marks.isEmpty)

  // Diverged, and the user is looking from another folder. The merge still runs in main's.
  let moved = try r.commit("m1", ["m1": "x"])
  t.expect(r.plan(merge) != kept, "a commit landed")
  let linked = dir.appendingPathComponent("fix")
  try git(r.dir, "worktree", "add", "-q", linked.path, "fix-login")
  let clean = r.plan(merge, from: linked)
  checkPictures(t, clean)
  t.eq(clean.checkout, r.dir.path)
  t.eq(clean.branch, "main")
  t.expect(clean.canRun && !clean.canFastForward)
  t.eq(clean.before?.subjects, ["f2", "f1", "m1", "base"])
  t.eq(clean.after?.node("preview:1")?.commit.parents, [moved, tip])
  t.eq(r.plan(.merge(.init("fix-login"), into: "main", fastForward: true)).command, "git merge --no-ff fix-login")

  // Work that isn't committed: the source's is a warning, the target's is a blocker.
  try r.write("scratch", "x", in: linked)
  t.eq(r.plan(merge).warnings, ["fix-login has uncommitted edits. They won't be merged."])
  try FileManager.default.removeItem(at: linked.appendingPathComponent("scratch"))
  try r.write("a", "edited\n")
  let dirty = r.plan(merge)
  t.eq(dirty.blocker, .init("main has uncommitted edits. Commit or discard them first.", fix: .reviewChanges(path: r.dir.path)))
  t.expect(dirty.after != nil)
  try git(r.dir, "checkout", "-q", "--", "a")

  // An ignored file where the merge adds one: git merge would replace it without a word.
  try r.write(".git/info/exclude", "f1\n")
  try r.write("f1", "mine")
  t.expect(r.plan(merge).blocker?.message.contains("overwritten: f1") == true)
  try FileManager.default.removeItem(at: r.dir.appendingPathComponent("f1"))

  // A tag of the same name must not become what is merged.
  try git(r.dir, "tag", "fix-login", root)
  let tagged = r.plan(merge)
  t.eq(tagged.command, "git merge --no-ff refs/heads/fix-login")
  t.eq(tagged.tips["refs/heads/fix-login"], tip)

  // main into the branch, which runs in the branch's folder.
  let update = r.plan(.merge(.init("main"), into: "fix-login", fastForward: false))
  checkPictures(t, update)
  t.eq(update.headline, "Bring main's 1 newer commit into fix-login.")
  t.eq(update.checkout, linked.path)
  t.eq(update.line(.main), "Doesn't move.")
  t.eq(update.line(.branch), "Moves forward by 1 merge commit, bringing in 1 commit.")

  // Conflict.
  try r.commit("f3", ["a": "theirs\n"], in: linked)
  try r.commit("m2", ["a": "ours\n"])
  let conflict = r.plan(merge)
  checkPictures(t, conflict)
  t.eq(conflict.conflicts, .init(paths: ["a"]))
  t.expect(!conflict.canRun && conflict.blocker == nil && conflict.after != nil)
  t.eq(conflict.line(.files), nil)
  t.eq(conflict, r.plan(merge))

  // What the command makes has the shape the picture promised.
  try git(r.dir, "branch", "easy", moved)
  let easy = dir.appendingPathComponent("easy")
  try git(r.dir, "worktree", "add", "-q", easy.path, "easy")
  try r.commit("e1", ["e1": "x"], in: easy)
  let real = r.plan(.merge(.init("easy"), into: "main", fastForward: false))
  t.expect(real.canRun)
  t.expect(r.type(real).ok)
  t.eq(try r.id("HEAD^1"), real.after?.node("preview:1")?.commit.parents.first)
  t.eq(try r.id("HEAD^2"), real.after?.node("preview:1")?.commit.parents.last)
  let done = r.plan(.merge(.init("easy"), into: "main", fastForward: false))
  t.eq(done.blocker, .init("Already up to date. main has everything in easy.", fix: .close))
  t.expect(done.before != nil && done.after == nil)
  checkPictures(t, done)

  t.eq(r.plan(.merge(.init("nope"), into: "main", fastForward: false)).blocker?.message, "There's no branch named nope.")
  t.eq(r.plan(.merge(.init("main"), into: "main", fastForward: false)).blocker?.message, "main can't be merged into itself.")
}

private func rebasePlans(_ t: T, _ dir: URL) throws {
  let r = try PlanRepo(dir.appendingPathComponent("repo"))
  let base = try r.commit("base", ["a": "1\n2\n3\n4\n5\n", "b": "1\n"])
  try git(r.dir, "switch", "-qc", "topic")
  let t1 = try r.commit("t1", ["t1": "x"])
  let t2 = try r.commit("t2", ["a": "1\n2\n3\n4\nfive\n"])
  let same = try r.commit("same", ["same": "x"])
  try r.commit("empty", [:])
  let old = try r.id("HEAD")
  try git(r.dir, "switch", "-q", "main")
  try r.commit("same on main", ["same": "x"])
  let onto = try r.commit("m2", ["a": "one\n2\n3\n4\n5\n"])
  let topic = dir.appendingPathComponent("topic")
  try git(r.dir, "worktree", "add", "-q", topic.path, "topic")
  let rebase = GitOperation.rebase("topic", onto: .init("main"))

  // Clean, with one commit main already has.
  let plan = r.plan(rebase)
  checkPictures(t, plan)
  t.expect(plan.canRun, plan.blocker?.message ?? "\(String(describing: plan.conflicts))")
  t.eq(plan.checkout, topic.path)
  t.eq(plan.title, "Rebase topic onto main")
  t.eq(plan.headline, "Replay topic's 3 commits on top of main.")
  t.eq(plan.command, "git rebase main")
  t.eq(plan.tips, ["HEAD": old, "refs/heads/topic": old, "refs/heads/main": onto])
  t.eq(plan.marks[same], .skipped)
  t.eq(plan.marks[t2], .replaced)
  t.eq(plan.marks["preview:3"], .copy)
  t.eq(plan.after?.at("topic"), "empty")
  t.eq(plan.after?.nodes.first?.id, "preview:3")
  t.eq(plan.after?.node("preview:1")?.commit.parents, [onto])
  t.eq(plan.after?.node(t2)?.commit.refs, [])
  t.eq(plan.before?.at("topic"), "empty")
  t.eq(plan.line(.main), "Doesn't move.")
  t.eq(
    plan.line(.history),
    "3 commits are replaced by copies with new IDs. 1 commit is left out: main already has the change.")
  t.expect(plan.warnings.isEmpty)
  t.eq(plan, r.plan(rebase))
  t.expect(plan.hiddenCommits == 0 || plan.before!.wasTruncated)

  // Another branch on these commits, and a remote that has some of them.
  try git(r.dir, "branch", "stacked", t2)
  try git(r.dir, "update-ref", "refs/remotes/origin/topic", t1)
  let shared = r.plan(rebase)
  checkPictures(t, shared)
  t.eq(shared.warnings, [
    "1 of these commits is already on origin. After the rebase, the next push must be a force push.",
    "stacked also starts from these commits. It keeps the old ones until it is rebased too.",
  ])
  t.eq(shared.after?.at("stacked"), "t2")
  try git(r.dir, "branch", "-D", "stacked")
  try git(r.dir, "update-ref", "-d", "refs/remotes/origin/topic")

  // A tag named like the target.
  try git(r.dir, "tag", "main", base)
  t.eq(r.plan(rebase).command, "git rebase refs/heads/main")
  t.eq(r.plan(rebase).tips["refs/heads/main"], onto)
  try git(r.dir, "tag", "-d", "main")

  // Dirty.
  try r.write("b", "edited", in: topic)
  t.eq(r.plan(rebase).blocker?.fix, .reviewChanges(path: topic.path))
  try git(topic, "checkout", "-q", "--", "b")

  // The real thing gives the tree, the commits and the number of files it promised.
  let predicted = GitRebasePrediction.predict(
    r.dir.path, onto: onto, tip: old, range: GitPreviewHistory.commits(r.dir.path, ["\(onto)..\(old)"]))
  let promised = plan.after!.nodes.filter { $0.id.hasPrefix("preview:") }.map(\.commit.subject)
  t.expect(r.type(plan).ok)
  t.eq(try r.id("topic^{tree}"), predicted.tree ?? "")
  let subjects = Shell.run(["git", "-C", topic.path, "log", "--format=%s", "main..topic"]).stdout
    .split(separator: "\n").map(String.init)
  t.eq(Array(subjects.prefix(promised.count)), promised)
  t.eq(subjects.count, 3)
  let changed = Shell.run(["git", "-C", topic.path, "diff", "--name-only", old, "topic"]).stdout.split(separator: "\n").count
  t.expect(plan.line(.files)?.hasPrefix("\(changed) file") == true, plan.line(.files) ?? "")

  let done = r.plan(rebase)
  t.eq(done.blocker?.fix, .close)
  t.expect(done.before != nil && done.after == nil)
}

private func rebaseEdgePlans(_ t: T, _ dir: URL) throws {
  let r = try PlanRepo(dir.appendingPathComponent("repo"))
  let base = try r.commit("base", ["a": "1\n"])
  try git(r.dir, "switch", "-qc", "behind")
  try git(r.dir, "switch", "-qc", "clash")
  try r.commit("fine", ["c1": "x"])
  try r.commit("collides", ["a": "clash\n"])
  try r.commit("later", ["c2": "x"])
  try git(r.dir, "switch", "-qc", "merged", base)
  try r.commit("w1", ["w1": "x"])
  try git(r.dir, "merge", "-q", "--no-ff", "-m", "merge in", "clash")
  try git(r.dir, "switch", "-qc", "ported", base)
  try r.commit("p1", ["p": "x"])
  try git(r.dir, "switch", "-q", "main")
  let main = try r.commit("p1 again", ["p": "x", "a": "main\n"])
  try r.commit("p1 exactly", ["q": "x"])

  try git(r.dir, "switch", "-q", "clash")
  let conflict = r.plan(.rebase("clash", onto: .init("main")))
  checkPictures(t, conflict)
  t.eq(conflict.conflicts, .init(paths: ["a"], commit: "collides"))
  t.expect(conflict.blocker == nil && !conflict.canRun)
  t.eq(conflict.after?.at("clash"), "later")
  t.eq(conflict.line(.files), nil)

  let merges = r.plan(.rebase("merged", onto: .init("main")))
  t.eq(merges.blocker, .init(
    "merged contains merge commits, which a rebase would flatten.",
    fix: .instead(.merge(.init("main"), into: "merged", fastForward: false), title: "Merge main into merged")))
  t.expect(merges.before != nil && merges.after == nil)
  checkPictures(t, merges)

  // Nothing of its own: the branch only moves forward.
  try git(r.dir, "switch", "-q", "behind")
  let behind = r.plan(.rebase("behind", onto: .init("main")))
  checkPictures(t, behind)
  t.expect(behind.canRun && behind.marks.isEmpty, behind.blocker?.message ?? "")
  t.eq(behind.after?.at("behind"), "p1 exactly")
  t.eq(behind.line(.history), "No existing commits change.")

  // Everything it has becomes empty on main, so nothing is copied.
  try git(r.dir, "switch", "-q", "ported")
  let ported = r.plan(.rebase("ported", onto: .init("main")))
  checkPictures(t, ported)
  t.eq(ported.after?.at("ported"), "p1 exactly")
  t.eq(Set(ported.marks.values.map(\.rawValue)), ["skipped"])
  t.expect(r.type(ported).ok)
  t.eq(try r.id("ported"), try r.id("main"))

  // A file only a middle step has, over an ignored one of the user's.
  try git(r.dir, "switch", "-qc", "middle", base)
  try r.commit("add temp", ["temp": "x"])
  try git(r.dir, "rm", "-q", "temp")
  try r.commit("drop temp", ["kept": "x"])
  try r.write(".git/info/exclude", "temp\n")
  try r.write("temp", "mine")
  t.expect(r.plan(.rebase("middle", onto: .init("main"))).blocker?.message.contains("temp") == true)
  try FileManager.default.removeItem(at: r.dir.appendingPathComponent("temp"))
  t.expect(r.plan(.rebase("middle", onto: .init("main"))).canRun)

  let never = r.plan(.rebase("main", onto: .init("middle")))
  t.expect(never.blocker?.message.hasPrefix("main is the main branch.") == true)

  // No shared history, and one commit too many to try out.
  try git(r.dir, "switch", "-q", "--orphan", "island")
  try r.commit("island", ["i": "x"])
  let island = r.plan(.rebase("island", onto: .init("main")))
  t.expect(island.blocker?.message.contains("share no history") == true)
  t.expect(r.plan(.merge(.init("island"), into: "main", fastForward: false)).blocker?.message.contains("share no history") == true)
  checkPictures(t, island)

  let tree = try r.id("\(base)^{tree}")
  let chain = Shell.run(["sh", "-c", """
    set -e; p=\(base); for i in $(seq 201); do p=$(git commit-tree \(tree) -p $p -m "c$i"); done; git branch long $p
    """], cwd: r.dir.path)
  t.expect(chain.ok, chain.stderr)
  try git(r.dir, "switch", "-q", "long")
  let long = r.plan(.rebase("long", onto: .init("main")))
  t.eq(long.blocker?.message, "long has 201 commits of its own. Walrus previews at most 200.")
  checkPictures(t, long)
  t.expect(main != base)
}

private func movePlans(_ t: T, _ dir: URL) throws {
  let r = try PlanRepo(dir.appendingPathComponent("repo"))
  let base = try r.commit("base", ["a": "1\n", "b": "1\n"])
  try git(r.dir, "switch", "-qc", "feature/x")
  let feature = try r.commit("x1", ["a": "x\n"])
  try git(r.dir, "switch", "-q", "main")
  let head = try r.commit("m1", ["m": "x"])
  let go = GitOperation.switchBranch(.init("feature/x"))

  let plan = r.plan(go)
  checkPictures(t, plan)
  t.expect(plan.canRun)
  t.eq(plan.headline, "Show feature/x in this folder instead of main.")
  t.eq(plan.command, "git switch feature/x")
  t.eq(plan.branch, "main")
  t.eq(plan.before?.currentBranch, "main")
  t.eq(plan.after?.currentBranch, "feature/x")
  t.eq(plan.after?.headHash, feature)
  t.eq(plan.before?.subjects, plan.after?.subjects)
  t.expect(plan.movedBranches.isEmpty)
  t.eq(plan.line(.main), "Doesn't move.")
  t.expect(plan.line(.files)?.hasPrefix("2 files change in ") == true)

  // Edits that come along, and one that can't.
  try r.write("b", "edited\n")
  try r.write("new", "x")
  t.eq(r.plan(go).warnings, ["Your 2 uncommitted edits come with you."])
  t.expect(r.plan(go).canRun)
  try r.write("a", "edited\n")
  t.eq(r.plan(go).blocker, .init(
    "a has uncommitted edits and is different in feature/x. Commit or discard them first.",
    fix: .reviewChanges(path: r.dir.path)))
  t.expect(!r.type(r.plan(go)).ok, "git refuses too")
  try git(r.dir, "reset", "-q", "--hard")
  try git(r.dir, "clean", "-qfd")

  // Open somewhere else, or already here.
  let linked = dir.appendingPathComponent("x")
  try git(r.dir, "worktree", "add", "-q", linked.path, "feature/x")
  t.eq(r.plan(go).blocker?.fix, .goTo(path: linked.path))
  t.eq(r.plan(.switchBranch(.init("main"))).blocker?.fix, .close)

  // A folder with edits and ignored files, removed. Its branch stays.
  try r.write(".git/info/exclude", "build\n")
  let removal = r.plan(.removeWorktree(path: linked.path))
  checkPictures(t, removal)
  t.expect(removal.canRun && removal.warnings.isEmpty)
  t.eq(removal.checkout, linked.path)
  t.eq(removal.branch, "feature/x")
  t.eq(removal.after?.at("feature/x"), "x1")
  try r.write("build", "x", in: linked)
  try r.write("draft", "x", in: linked)
  t.eq(r.plan(.removeWorktree(path: linked.path)).warnings, [
    "Ignored files without a verified identical copy in the main checkout: \"build\"",
    "1 uncommitted edit is saved to a recovery branch first.", "Ignored files, such as builds and .env, are deleted.",
  ])
  try FileManager.default.removeItem(at: linked.appendingPathComponent("draft"))
  t.expect(r.type(removal).ok)
  t.expect(!FileManager.default.fileExists(atPath: linked.path))
  t.expect(r.plan(.removeWorktree(path: r.dir.path)).blocker?.message.contains("main folder") == true)
  t.eq(r.plan(.removeWorktree(path: linked.path)).blocker?.fix, .close)

  // A remote branch becomes a local one.
  try git(r.dir, "remote", "add", "origin", "https://example.com/r.git")
  try git(r.dir, "update-ref", "refs/remotes/origin/topic", feature)
  let remote = r.plan(.switchBranch(.init("origin/topic", remote: true)))
  checkPictures(t, remote)
  t.eq(remote.title, "Switch to topic")
  t.eq(remote.after?.currentBranch, "topic")
  t.eq(remote.after?.at("topic"), "x1")
  t.eq(remote.movedBranches, ["topic"])
  t.expect(r.type(remote).ok)
  t.eq(Git.currentBranch(r.dir.path), "topic")
  t.eq(
    r.plan(.switchBranch(.init("origin/topic", remote: true))).blocker?.fix,
    .instead(.switchBranch(.init("topic")), title: "Switch to topic"))
  t.eq(r.plan(.switchBranch(.init("main"))).canRun, true)
  try git(r.dir, "config", "branch.topic.remote", "origin")
  try git(r.dir, "branch", "-qm", "topic", "mine")
  t.eq(
    r.plan(.switchBranch(.init("origin/topic", remote: true))).blocker,
    .init("mine already follows origin/topic.", fix: .instead(.switchBranch(.init("mine")), title: "Switch to mine")))
  try git(r.dir, "switch", "-q", "main")

  // A commit without a branch, there and back.
  let look = r.plan(.checkoutCommit(base))
  checkPictures(t, look)
  t.expect(look.canRun)
  t.eq(look.command, "git switch --detach \(base)")
  t.eq(look.warnings, ["New commits here belong to no branch. Create a branch first to keep them."])
  t.eq(look.after?.at("HEAD"), "base")
  t.expect(look.after?.isDetachedHead == true && look.before?.isDetachedHead == false)
  t.eq(look.tips["HEAD"], head)
  t.expect(r.type(look).ok)
  t.eq(r.plan(.checkoutCommit(base)).blocker?.fix, .close)
  try r.commit("loose", ["loose": "x"])
  let back = r.plan(go)
  checkPictures(t, back)
  t.eq(back.branch, nil)
  t.eq(back.before?.at("HEAD"), "loose")
  let loose = try r.id("HEAD")
  t.eq(back.blocker, .init(
    "1 commit here belongs to no branch. Create a branch first to keep it.",
    fix: .instead(.newBranch(name: "", start: loose), title: "New Branch…")))
  t.expect(r.plan(.newBranch(name: "kept", start: loose)).canRun)
  t.expect(r.plan(.checkoutCommit("--force")).blocker != nil)
  t.expect(r.plan(.checkoutCommit("deadbeef")).blocker != nil)
}

private func newPlans(_ t: T, _ dir: URL) throws {
  let r = try PlanRepo(dir.appendingPathComponent("repo"))
  let base = try r.commit("base", ["a": "1\n"])
  let head = try r.commit("m1", ["m": "x"])
  try git(r.dir, "branch", "Taken")
  func named(_ name: String) -> GitOperationPlan { r.plan(.newBranch(name: name, start: base)) }

  let plan = named("idea")
  checkPictures(t, plan)
  t.expect(plan.canRun)
  t.eq(plan.headline, "Start a new line of work from \(base.prefix(7)).")
  t.eq(plan.command, "git switch -c idea \(base)")
  t.eq(plan.after?.at("idea"), "base")
  t.eq(plan.after?.currentBranch, "idea")
  t.eq(plan.before?.at("main"), "m1")
  t.eq(plan.tips["HEAD"], head)

  let typing = named("")
  t.eq(typing.blocker, .init("Enter a name."))
  t.expect(typing.before != nil && typing.after != nil)
  checkPictures(t, typing)
  for bad in ["a b", "-x", "HEAD", "@{-1}", "x..y", "x.lock"] {
    t.expect(named(bad).blocker?.message.contains("isn't a valid branch name") == true, bad)
  }
  t.eq(named("taken").blocker?.fix, .instead(.switchBranch(.init("Taken")), title: "Switch to Taken"))
  t.expect(named("main/x").blocker?.message.hasPrefix("Git can't have both") == true)
  t.eq(named("it's").command, "git switch -c 'it'\\''s' \(base)")

  // A new folder: nothing here moves, and edits here stay.
  try r.write("a", "edited\n")
  let tree = r.plan(.newWorktree(branch: "side", start: base))
  checkPictures(t, tree)
  t.expect(tree.canRun)
  t.eq(tree.warnings, ["Your 1 uncommitted edit stays in this folder."])
  t.eq(tree.after?.at("side"), "base")
  t.eq(tree.checkout, r.dir.path)
  t.eq(tree.line(.undo), nil)
  t.eq(r.plan(.newWorktree(branch: "", start: base)).blocker, .init("Enter a name."))
  t.expect(r.plan(.newWorktree(branch: "", start: base)).before != nil)
  t.expect(r.type(tree).ok)
  t.eq(r.plan(.newWorktree(branch: "side", start: nil)).blocker?.fix, .goTo(path: r.dir.path + ".worktrees/side"))
  let existing = r.plan(.newWorktree(branch: "Taken", start: nil))
  checkPictures(t, existing)
  t.expect(existing.canRun)
  t.expect(r.type(existing).ok)
  t.eq(r.plan(.newWorktree(branch: "gone", start: nil)).blocker?.message, "There's no branch named gone.")
}

private func unusualRepositoryPlans(_ t: T, _ dir: URL) throws {
  let all: [GitOperation] = [
    .switchBranch(.init("x")), .checkoutCommit("abcdef1"), .newBranch(name: "n", start: "abcdef1"),
    .newWorktree(branch: "n", start: "abcdef1"), .removeWorktree(path: dir.path),
    .merge(.init("x"), into: "main", fastForward: false), .rebase("x", onto: .init("main")),
  ]
  for operation in all {
    let plan = Git.planOperation(operation, cwd: dir.path)
    t.eq(plan.blocker, .init("This folder isn't in a Git repository."))
    t.expect(!plan.title.isEmpty && !plan.command.isEmpty && !plan.actionTitle.isEmpty && !plan.headline.isEmpty)
  }
  let r = try PlanRepo(dir.appendingPathComponent("repo"))
  for operation in all {
    t.eq(r.plan(operation).blocker?.message, "This repository has no commits yet. Make the first one, then try again.")
  }
  try r.commit("base", ["a": "1\n"])
  try git(r.dir, "branch", "x")
  try git(r.dir, "switch", "-q", "--orphan", "fresh")
  t.eq(
    r.plan(.switchBranch(.init("x"))).blocker?.message,
    "The branch in this folder has no commits yet. Make the first one, then try again.")
}

/// Long lines are cut, and the labels that matter survive it.
private func croppedPlans(_ t: T, _ dir: URL) throws {
  let r = try PlanRepo(dir.appendingPathComponent("repo"))
  try r.commit("base", ["a": "1\n"])
  try git(r.dir, "switch", "-qc", "left")
  for i in 1...9 { try r.commit("l\(i)", ["l\(i)": "x"]) }
  try git(r.dir, "switch", "-qc", "right", "main")
  for i in 1...8 { try r.commit("r\(i)", ["r\(i)": "x"]) }
  try git(r.dir, "switch", "-q", "main")
  for i in 1...3 { try r.commit("m\(i)", ["m\(i)": "x"]) }
  try git(r.dir, "switch", "-q", "right")

  for operation in [
    GitOperation.merge(.init("left"), into: "right", fastForward: false), .rebase("right", onto: .init("left")),
    .switchBranch(.init("left")),
  ] {
    let start = Date()
    let plan = r.plan(operation)
    t.expect(Date().timeIntervalSince(start) < 5, "took \(Date().timeIntervalSince(start)) s")
    checkPictures(t, plan)
    t.expect(plan.canRun, plan.blocker?.message ?? "")
    t.expect(plan.hiddenCommits > 0)
    for graph in [plan.before!, plan.after!] {
      for label in ["main", "left", "right"] { t.expect(graph.at(label) != nil, label) }
    }
  }
  // Two lines cut short don't share a lane, and say that something is missing.
  let cut = r.plan(.switchBranch(.init("left"))).before!
  func lane(_ label: String) -> Int? { cut.nodes.first { $0.commit.refs.contains { $0.name == label } }?.lane }
  t.expect(lane("left") != lane("right"))
  t.eq(cut.nodes.last?.commit.subject, "base")
  t.eq(cut.edges.filter { $0.isTruncated }.count, 3)

  // Main further back than the fork.
  try git(r.dir, "branch", "-f", "main", "left~8")
  let behind = r.plan(.switchBranch(.init("left")))
  checkPictures(t, behind)
  t.expect(behind.before?.at("main") != nil)
}

/// Plan, run and undo for real. The runner plans again from the folder it runs in, so this
/// also proves that a plan doesn't depend on which folder it was made from.
private func plannedRuns(_ t: T, _ dir: URL) throws {
  let r = try PlanRepo(dir.appendingPathComponent("repo"))
  let base = try r.commit("base", ["a": "1\n"])
  try git(r.dir, "switch", "-qc", "topic")
  try r.commit("t1", ["t1": "x"])
  let topic = try r.commit("t2", ["t2": "x"])
  try git(r.dir, "branch", "ahead", topic)
  try git(r.dir, "switch", "-q", "main")
  try r.commit("m1", ["m1": "x"])
  try git(r.dir, "branch", "stale", base)
  // Tags named like the branches: nothing may ever take them for the branch.
  try git(r.dir, "tag", "main", base)
  try git(r.dir, "tag", "topic", base)
  let linked = dir.appendingPathComponent("topic"), stale = dir.appendingPathComponent("stale")
  try git(r.dir, "worktree", "add", "-q", linked.path, "topic")
  try git(r.dir, "worktree", "add", "-q", stale.path, "stale")

  /// Runs `operation` as planned from `folder` and checks that `after` came true.
  func runs(_ operation: GitOperation, from folder: URL, undo: Bool = true, line: UInt = #line) throws -> GitOperationResult? {
    let plan = r.plan(operation, from: folder)
    checkPictures(t, plan, line: line)
    t.eq(plan.blocker, nil, line: line)
    let result: GitOperationResult
    switch Git.runOperation(plan, repo: r.dir.path, root: "sibling") {
    case .failure(let failure):
      t.fail("\(plan.title): \(failure)", line: line)
      return nil
    case .success(let done): result = done
    }
    t.eq(result.warning, nil, line: line)
    for node in plan.after?.nodes ?? [] {
      for ref in node.commit.refs where ref.kind == .local {
        let subject = Shell.run(["git", "-C", r.dir.path, "log", "-1", "--format=%s", "refs/heads/" + ref.name]).stdout
        t.eq(subject.trimmingCharacters(in: .newlines), node.commit.subject, line: line)
      }
    }
    let promised = plan.line(.undo).map { $0.hasPrefix("Undo ") } ?? false
    t.eq(result.undo != nil, promised, line: line)
    if undo, let step = result.undo {
      if case .failure(let error) = Git.undoOperation(step) { t.fail("undo: \(error.message)", line: line) }
      // Everything is back, so the same question has the same answer.
      if case .newBranch = operation {} else { t.eq(r.plan(operation, from: folder), plan, line: line) }
    }
    return result
  }

  _ = try runs(.merge(.init("topic"), into: "main", fastForward: false), from: linked)
  _ = try runs(.merge(.init("main"), into: "topic", fastForward: false), from: r.dir)
  _ = try runs(.merge(.init("ahead"), into: "stale", fastForward: true), from: r.dir)
  _ = try runs(.merge(.init("ahead"), into: "stale", fastForward: false), from: r.dir)
  _ = try runs(.rebase("topic", onto: .init("main")), from: r.dir)
  _ = try runs(.rebase("stale", onto: .init("main")), from: r.dir)
  _ = try runs(.switchBranch(.init("ahead")), from: r.dir)
  _ = try runs(.checkoutCommit(base), from: r.dir)
  // A short ID is made whole, which is all the runner takes.
  _ = try runs(.newBranch(name: "idea", start: String(base.prefix(9))), from: r.dir)
  t.expect(r.plan(.newBranch(name: "idea", start: base)).blocker != nil)

  // Moving to a commit a remote already has can't be undone, and the plan says so.
  try git(r.dir, "remote", "add", "origin", "https://example.com/r.git")
  try git(r.dir, "update-ref", "refs/remotes/origin/ahead", topic)
  let published = r.plan(.merge(.init("ahead"), into: "stale", fastForward: true))
  t.eq(published.line(.undo), "Not available: origin/ahead already has the commit stale moves to.")
  _ = try runs(.merge(.init("ahead"), into: "stale", fastForward: true), from: r.dir)

  // Folders have no undo.
  let side = try runs(.newWorktree(branch: "side", start: base), from: linked)
  t.eq(side?.worktree?.path, r.dir.path + ".worktrees/side")
  _ = try runs(.newWorktree(branch: "ahead", start: nil), from: r.dir)
  for path in [side?.worktree?.path ?? "", linked.path] {
    _ = try runs(.removeWorktree(path: path), from: r.dir)
    t.expect(!FileManager.default.fileExists(atPath: path))
  }

  // Something landed between the review and the click.
  let old = r.plan(.merge(.init("topic"), into: "main", fastForward: false))
  let moved = try r.commit("m2", ["m2": "x"])
  if case .failure(.changed) = Git.runOperation(old, repo: r.dir.path, root: "sibling") {} else { t.fail("ran a stale plan") }
  t.eq(try r.id("refs/heads/main"), moved)
}

private func unfinishedOperations(_ t: T, _ dir: URL) throws {
  let r = try PlanRepo(dir.appendingPathComponent("repo"))
  try r.commit("base", ["a": "1\n"])
  try git(r.dir, "switch", "-qc", "x")
  try r.commit("x1", ["a": "x\n"])
  try git(r.dir, "switch", "-qc", "y", "main")
  try r.commit("y1", ["a": "y\n"])
  t.eq(Git.unfinishedOperation(r.dir.path), nil)
  try? git(r.dir, "merge", "x")
  t.eq(Git.unfinishedOperation(r.dir.path), .init(name: "merge", branch: "y", conflicts: ["a"]))
  t.expect(r.plan(.switchBranch(.init("x"))).blocker?.message.hasPrefix("A merge isn't finished in ") == true)
  try git(r.dir, "merge", "--abort")
  try? git(r.dir, "cherry-pick", "x")
  t.eq(Git.unfinishedOperation(r.dir.path)?.name, "cherry-pick")
  try git(r.dir, "cherry-pick", "--abort")

  let linked = dir.appendingPathComponent("y")
  try git(r.dir, "switch", "-q", "main")
  try git(r.dir, "worktree", "add", "-q", linked.path, "y")
  try? git(linked, "rebase", "x")
  t.eq(Git.unfinishedOperation(linked.path), .init(name: "rebase", branch: "y", conflicts: ["a"]))
  // Git still holds the branch, though no folder shows it as checked out.
  for operation in [
    GitOperation.switchBranch(.init("y")), .merge(.init("x"), into: "y", fastForward: false), .rebase("y", onto: .init("x")),
  ] {
    let plan = r.plan(operation)
    t.expect(plan.blocker?.message.hasPrefix("A rebase isn't finished in ") == true, plan.blocker?.message ?? "none")
    t.eq(plan.blocker?.fix, .goTo(path: linked.path))
  }
}
