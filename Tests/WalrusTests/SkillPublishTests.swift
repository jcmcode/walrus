import Foundation
import WalrusCore

private let copyPath = ".agents/skills/demo"
private let linkPath = ".claude/skills/demo"
private let reveal = "!/.agents/skills/demo/\n"

private func output(_ dir: URL, _ args: String...) throws -> String {
  let r = Shell.run(["git", "-c", "core.quotePath=false", "-C", dir.path] + args)
  guard r.ok else { throw GitError(r.stderr) }
  return r.stdout
}

private func chat(_ project: Project, _ path: String, archived: Bool = false) -> ThreadInfo {
  var thread = ThreadInfo(projectID: project.id, agent: "test", cwd: path, isWorktree: project.path != path)
  thread.archived = archived
  return thread
}

private extension SkillFixture {
  /// A second branch whose own ignore rules beat the shared info/exclude, left checked out.
  func switchToBranch(ignoring rules: String, in dir: URL? = nil) throws {
    let dir = dir ?? repo
    try git(dir, "checkout", "-qb", "reveal")
    try skillWrite(dir.appendingPathComponent(".gitignore"), rules)
    try git(dir, "add", ".gitignore")
    try git(dir, "commit", "-qm", "own rules")
  }
  func status(_ dir: URL) throws -> String { try output(dir, "status", "--porcelain", "--untracked-files=all") }
  var rules: String { (try? String(contentsOf: exclude, encoding: .utf8)) ?? "" }
  func has(_ dir: URL, _ path: String) -> Bool { (try? fm.attributesOfItem(atPath: dir.path + "/" + path)) != nil }
}

/// An unchanged copy skipped the ignore check, so a branch that re-includes its folder left it
/// for `git add -A`.
func skillExposureTests(_ t: T) throws {
  for how in ["refresh", "launch"] {
    try withDirectory("exposed") { base in
      let f = try SkillFixture(base)
      try f.add()
      _ = try f.refresh()
      try skillWrite(f.copy.appendingPathComponent("output/result.txt"), "generated")
      try f.switchToBranch(ignoring: reveal)
      t.expect(try f.status(f.repo).contains(copyPath), "the branch should show the copy to Git")
      if how == "launch" { try f.store.beforeLaunch(chat(f.project, f.repo.path), project: f.project) }
      else { t.expect(try f.refresh().issues.contains { $0.message.contains("ignore") }) }
      f.clean(t, f.repo)
      t.expect(!f.has(f.repo, copyPath) && !f.has(f.repo, linkPath), how)
      if how == "launch" { t.expect(f.store.warning(for: f.project.id)?.contains("ignore") == true) }
      // Back on the first branch the copy returns, with what its script had made.
      try git(f.repo, "checkout", "-q", "-")
      t.expect(try f.refresh().issues.isEmpty)
      t.eq(f.store.verifiedPaths(in: f.repo.path).count, 2)
      t.eq(try String(contentsOf: f.copy.appendingPathComponent("output/result.txt"), encoding: .utf8), "generated")
      f.clean(t, f.repo)
    }
  }
}

/// Only the checkout whose branch shows the skill gives it up, an edit is reported and kept,
/// and links and old generations are covered as well as copies.
func skillExposureScopeTests(_ t: T) throws {
  try withDirectory("one-branch") { base in
    let f = try SkillFixture(base)
    try f.add()
    let tree = URL(fileURLWithPath: try Git.addWorktree(from: f.repo.path, newBranch: "topic", root: "sibling").get().path)
    _ = try f.refresh()
    try f.switchToBranch(ignoring: reveal, in: tree)
    let row = try f.refresh()
    t.eq(row.issues.map(\.path), [Git.canonicalPath(tree.path)])
    t.expect(!f.has(tree, copyPath) && f.has(f.repo, copyPath))
    f.clean(t, tree)
    f.clean(t, f.repo)
    // Repeating it neither moves files nor flips the shared rules.
    let rules = f.rules
    t.eq(try f.refresh().issues.map(\.message), row.issues.map(\.message))
    t.eq(f.rules, rules)
    t.expect(f.has(f.repo, copyPath) && !f.has(tree, copyPath))
  }
  try withDirectory("edited") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    let file = f.copy.appendingPathComponent("SKILL.md")
    try skillWrite(file, skillMarkdown("demo", "my edit"))
    t.eq(try f.refresh().issues.map(\.message), ["Edited copy"])
    try f.switchToBranch(ignoring: reveal)
    let issue = try f.refresh().issues.first
    t.expect(issue?.edit != nil && issue?.message.contains("doesn’t ignore") == true, issue?.message ?? "none")
    t.eq(try String(contentsOf: file, encoding: .utf8), skillMarkdown("demo", "my edit"))
  }
  try withDirectory("link-only") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    try f.switchToBranch(ignoring: "!/.claude/skills/demo\n")
    t.expect(try !f.refresh().issues.isEmpty)
    t.expect(!f.has(f.repo, copyPath) && !f.has(f.repo, linkPath))
    f.clean(t, f.repo)
  }
  try withDirectory("generations") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    try skillWrite(f.original, skillMarkdown("demo", "two"))
    _ = try f.refresh()
    try f.switchToBranch(ignoring: "!/.agents/*\n")
    t.expect(try f.status(f.repo).contains(".walrus-"))
    t.expect(try f.refresh().issues.isEmpty)
    t.expect(f.has(f.repo, copyPath))
    f.clean(t, f.repo)
  }
  // Main's personal skill is linked into a worktree only where Git ignores the link.
  try withDirectory("personal-link") { base in
    let f = try SkillFixture(base)
    try f.add()
    try skillWrite(f.exclude, ".claude/\n")
    try skillWrite(f.repo.appendingPathComponent(".claude/skills/mine/SKILL.md"), skillMarkdown("mine"))
    let tree = URL(fileURLWithPath: try Git.addWorktree(from: f.repo.path, newBranch: "topic", root: "sibling").get().path)
    _ = try f.refresh()
    t.expect(f.has(tree, ".claude/skills/mine"))
    try f.switchToBranch(ignoring: "!.claude/\n", in: tree)
    t.expect(try f.status(tree).contains(".claude/skills/mine"))
    _ = try f.refresh()
    t.expect(!f.has(tree, ".claude/skills/mine"))
    f.clean(t, tree)
  }
}

/// A snapshot of all changes leaves Walrus's copies behind even when nothing has refreshed since
/// the switch, and still takes every skill of the user's own.
func skillBaselineTests(_ t: T) throws {
  func files(_ f: SkillFixture, _ wt: SubagentWorktreeResult) throws -> Set<String> {
    Set(try output(f.repo, "ls-tree", "-r", "--name-only", wt.baselineSHA).split(separator: "\n").map(String.init))
  }
  var count = 0
  func spawn(_ f: SkillFixture, from: String? = nil, skills: Bool = true) throws -> Set<String> {
    count += 1
    return try files(f, Git.createSubagentWorktree(parentCWD: from ?? f.repo.path, branch: "child\(count)", root: "sibling",
      changes: .all, skills: skills ? f.store : nil).get())
  }
  try withDirectory("baseline") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    try skillWrite(f.original, skillMarkdown("demo", "two"))
    _ = try f.refresh()
    try skillWrite(f.repo.appendingPathComponent(".agents/skills/team/SKILL.md"), "team")
    try git(f.repo, "add", "-f", ".agents/skills/team")
    try git(f.repo, "commit", "-qm", "team skill")
    try f.switchToBranch(ignoring: "!.agents/**\n!.claude/**\n")
    try skillWrite(f.repo.appendingPathComponent("notes.txt"), "notes")
    try skillWrite(f.repo.appendingPathComponent(".agents/skills/team/more.md"), "more")
    try skillWrite(f.repo.appendingPathComponent(".agents/skills/mine/SKILL.md"), "mine")
    try f.fm.createSymbolicLink(atPath: f.repo.path + "/.claude/skills/mine", withDestinationPath: "../../.agents/skills/mine")
    let mine: Set = [".gitignore", "notes.txt", ".agents/skills/team/SKILL.md", ".agents/skills/team/more.md",
      ".agents/skills/mine/SKILL.md", ".claude/skills/mine"]
    let index = try Data(contentsOf: f.repo.appendingPathComponent(".git/index"))
    t.expect(try spawn(f, skills: false).contains(copyPath + "/SKILL.md"), "the branch should show the copy")
    t.eq(try spawn(f), mine)
    let space = try HandoffWorkspace.prepare(source: chat(f.project, f.repo.path), newWorktree: true, root: "sibling",
      includeChanges: true, skills: f.store)
    t.eq(Set(try output(URL(fileURLWithPath: space.cwd), "ls-files").split(separator: "\n").map(String.init)), mine)
    t.eq(try Data(contentsOf: f.repo.appendingPathComponent(".git/index")), index)
    // An edit is still Walrus's copy: the row offers to keep it.
    try skillWrite(f.copy.appendingPathComponent("SKILL.md"), "edited")
    try skillWrite(f.copy.appendingPathComponent("output/result"), "generated")
    t.eq(try spawn(f), mine)
    t.expect(f.has(f.repo, copyPath + "/output/result"))
    // Brought back by a stash or a backup: new identity, so nothing proves it is Walrus's.
    try skillWrite(f.copy.appendingPathComponent("SKILL.md"), skillMarkdown("demo", "two"))
    let aside = base.appendingPathComponent("aside")
    try f.fm.moveItem(at: f.copy, to: aside)
    try f.fm.copyItem(at: aside, to: f.copy)
    try f.fm.removeItem(at: f.link)
    try f.fm.createSymbolicLink(atPath: f.link.path, withDestinationPath: "../../.agents/skills/demo")
    t.eq(try spawn(f), mine.union([copyPath + "/SKILL.md", copyPath + "/output/result", linkPath]))
    // The user's own skill in its place, under the same name, comes along.
    try f.fm.removeItem(at: f.copy)
    try skillWrite(f.copy.appendingPathComponent("SKILL.md"), "personal")
    t.eq(try spawn(f), mine.union([copyPath + "/SKILL.md", linkPath]))
    // One record from a newer build stops only the skill it is about.
    let settings = f.store.directory.appendingPathComponent("project-skills.json"), saved = try Data(contentsOf: settings)
    for (name, refuses) in [("elsewhere", false), ("mine", true)] {
      var json = try JSONSerialization.jsonObject(with: saved) as! [String: Any]
      json["copies"] = (json["copies"] as! [Any]) + [["name": name, "path": 7]]
      try JSONSerialization.data(withJSONObject: json).write(to: settings)
      t.eq((try? spawn(f)) == nil, refuses)
    }
    // Records that can't be read: refuse, and make no worktree.
    let trees = Git.worktrees(f.repo.path).count
    try skillWrite(f.store.directory.appendingPathComponent("project-skills.json"), "{")
    for _ in 0..<2 {
      do { _ = try spawn(f); t.fail("copied skills it couldn't identify") }
      catch { t.expect((error as? GitError)?.message.isEmpty == false) }
    }
    t.eq(Git.worktrees(f.repo.path).count, trees)
    // That only matters where Git shows a skill.
    try skillWrite(f.other.appendingPathComponent("a.txt"), "a")
    t.expect((try? Git.createSubagentWorktree(parentCWD: f.other.path, branch: "x", root: "sibling", changes: .all, skills: f.store).get()) != nil)
  }
  // A project below the repository's root, spawned from the root.
  try withDirectory("nested") { base in
    let f = try SkillFixture(base)
    try f.add()
    let pkg = Project(name: "pkg", path: f.repo.path + "/pkg")
    try skillWrite(f.repo.appendingPathComponent("pkg/a.txt"), "a")
    try f.store.choose(f.refresh(), scope: SkillScope(projects: [pkg.id]))
    _ = try f.store.refresh(projects: [pkg], threads: [])
    t.expect(f.has(f.repo, "pkg/" + copyPath))
    try f.switchToBranch(ignoring: "!.agents/**\n!/pkg/.agents/skills/demo\n!/pkg/.claude/skills/demo\n")
    t.expect(try spawn(f, skills: false).contains("pkg/" + copyPath + "/SKILL.md"))
    t.eq(try spawn(f), [".gitignore", "pkg/a.txt"])
  }
  // Moved with `git worktree move` before a refresh recorded the new place.
  try withDirectory("moved") { base in
    let f = try SkillFixture(base)
    try f.add()
    let tree = try Git.addWorktree(from: f.repo.path, newBranch: "topic", root: "sibling").get()
    _ = try f.refresh()
    try git(f.repo, "worktree", "move", tree.path, base.path + "/moved")
    try f.switchToBranch(ignoring: reveal, in: base.appendingPathComponent("moved"))
    t.eq(try spawn(f, from: base.path + "/moved"), [".gitignore"])
  }
}

/// Stage All and a commit of everything, right after a switch in a terminal: no refresh has
/// taken the copy back yet.
func skillStageAllTests(_ t: T) throws {
  func shown(_ body: (SkillFixture) throws -> Void) throws {
    try withDirectory("stage-all") { base in
      let f = try SkillFixture(base)
      try f.add()
      _ = try f.refresh()
      for (key, value) in [("user.name", "T"), ("user.email", "t@example.com"), ("commit.gpgSign", "false")] {
        try git(f.repo, "config", key, value)
      }
      Git.configureRemovalRecovery(beside: f.store.directory.appendingPathComponent("state.json"))
      defer { Git.configureRemovalRecovery(beside: f.fm.temporaryDirectory.appendingPathComponent("walrus-tests-\(UUID())/state")) }
      try f.switchToBranch(ignoring: "!.agents/**\n!.claude/**\n")
      t.expect(try f.status(f.repo).contains(copyPath), "the branch should show the copy")
      try body(f)
    }
  }
  func staged(_ f: SkillFixture) throws -> Set<String> {
    Set(try output(f.repo, "diff", "--cached", "--name-only").split(separator: "\n").map(String.init))
  }
  func message<V>(_ result: Result<V, GitError>) -> String? {
    if case .failure(let error) = result { return error.message }
    return nil
  }
  /// What it said, whether or not it went through.
  func message(_ result: Result<String?, GitError>) -> String? {
    switch result {
    case .success(let left): left
    case .failure(let error): error.message
    }
  }
  for (commits, worked) in [(false, false), (true, false), (false, true), (true, true)] {
    try shown { f in
      try skillWrite(f.repo.appendingPathComponent("notes.txt"), "notes")
      try skillWrite(f.repo.appendingPathComponent(".agents/skills/mine/SKILL.md"), "mine")
      try f.fm.createSymbolicLink(atPath: f.repo.path + "/.claude/skills/mine", withDestinationPath: "../../.agents/skills/mine")
      // Still Walrus's copy, but leaving out something made in it is never silent.
      if worked { try skillWrite(f.copy.appendingPathComponent("output/result.txt"), "generated") }
      let mine: Set = ["notes.txt", ".agents/skills/mine/SKILL.md", ".claude/skills/mine"]
      if commits {
        guard let seen = Git.status(f.repo.path) else { return t.fail("no status") }
        let said = message(Git.commit(f.repo.path, message: "work", reviewed: seen, stageAllIfNone: true))
        t.expect(worked ? said?.contains(copyPath) == true : said == nil, said ?? "silent")
        t.eq(Set(try output(f.repo, "show", "--name-only", "--format=", "HEAD").split(separator: "\n").map(String.init)), mine)
      } else {
        let said = message(Git.stageAll(f.repo.path))
        t.expect(worked ? said?.contains(copyPath) == true : said == nil, said ?? "silent")
        t.eq(try staged(f), mine)
      }
      t.expect(f.has(f.repo, copyPath) && f.has(f.repo, linkPath))
    }
  }
  // The user's own skill of that name, with the very same files.
  try shown { f in
    try f.fm.removeItem(at: f.copy)
    try f.fm.removeItem(at: f.link)
    try f.store.choose(f.refresh(), scope: SkillScope())
    _ = try f.refresh()
    try skillWrite(f.copy.appendingPathComponent("SKILL.md"), skillMarkdown("demo"))
    // It goes in, with a word that it could be a copy left behind.
    let said = message(Git.stageAll(f.repo.path))
    t.expect(said?.contains("Included " + copyPath) == true, said ?? "silent")
    t.eq(try staged(f), [copyPath + "/SKILL.md"])
    t.eq(message(Git.stageAll(f.repo.path)), nil)
  }
  // Nothing else to take: say why instead of Git's "nothing added to commit". An edit is named.
  try shown { f in
    guard let seen = Git.status(f.repo.path) else { return t.fail("no status") }
    let head = try output(f.repo, "rev-parse", "HEAD")
    t.eq(message(Git.stageAll(f.repo.path)), nil)
    let error = message(Git.commit(f.repo.path, message: "x", reviewed: seen, stageAllIfNone: true))
    t.expect(error?.contains("skill copies") == true, error ?? "staged")
    try skillWrite(f.copy.appendingPathComponent("SKILL.md"), "edited")
    let edited = message(Git.commit(f.repo.path, message: "x", reviewed: seen, stageAllIfNone: true))
    t.expect(edited?.contains(copyPath) == true, edited ?? "staged")
    t.eq(try output(f.repo, "rev-parse", "HEAD"), head)
    t.eq(try staged(f), [])
  }
  // Lost records prove nothing. The rest is staged, and the skill is named either way. One
  // Walrus never had is no question.
  for kind in ["missing", "damaged", "older"] {
    for refreshed in [false, true] {
      try shown { f in
        try skillWrite(f.repo.appendingPathComponent("notes.txt"), "notes")
        try skillWrite(f.repo.appendingPathComponent(".agents/skills/mine/SKILL.md"), "mine")
        let settings = f.store.directory.appendingPathComponent("project-skills.json")
        switch kind {
        case "missing": try f.fm.removeItem(at: settings)
        case "damaged": try skillWrite(settings, "{")
        default: try skillWrite(settings, "{}")
        }
        if refreshed { for _ in 0..<3 { _ = try? f.refresh() } }
        guard let seen = Git.status(f.repo.path) else { return t.fail("no status") }
        // Settings that can't be read may have named it. Without any there is nothing to go by.
        let mine: Set = ["notes.txt", ".agents/skills/mine/SKILL.md"]
        let taken = kind == "damaged" ? mine : mine.union([copyPath + "/SKILL.md", linkPath])
        for said in [message(Git.stageAll(f.repo.path)), try { () -> String? in
          t.eq(try staged(f), taken)
          try git(f.repo, "reset", "-q")
          return message(Git.commit(f.repo.path, message: "x", reviewed: seen, stageAllIfNone: true))
        }()] {
          t.expect(said?.contains(copyPath) == true && said?.contains("mine") == false, "\(kind): \(said ?? "silent")")
        }
        t.eq(Set(try output(f.repo, "show", "--name-only", "--format=", "HEAD").split(separator: "\n").map(String.init)), taken)
        // What was left out is still there to see.
        t.eq(Git.status(f.repo.path)?.files.contains { $0.path.hasPrefix(copyPath) }, kind == "damaged")
        t.expect(f.has(f.repo, copyPath + "/SKILL.md"))
      }
    }
  }
  // A folder of the user's in the link's place is named too.
  try shown { f in
    try f.fm.removeItem(at: f.store.directory.appendingPathComponent("project-skills.json"))
    try f.fm.removeItem(at: f.link)
    try skillWrite(f.link.appendingPathComponent("SKILL.md"), "mine")
    let said = message(Git.stageAll(f.repo.path))
    t.expect(said?.contains(copyPath) == true && said?.contains(linkPath) == true, said ?? "silent")
  }
  // Another project that never used Walrus's skills, with only its own.
  try shown { f in
    try skillWrite(f.store.directory.appendingPathComponent("project-skills.json"), "{")
    try skillWrite(f.other.appendingPathComponent(".agents/skills/mine/SKILL.md"), "mine")
    t.eq(message(Git.stageAll(f.other.path)), nil)
    t.eq(try output(f.other, "diff", "--cached", "--name-only"), ".agents/skills/mine/SKILL.md\n")
  }
  // A merge resolved to what was there has nothing to stage and still gets its commit.
  for edited in [false, true] { try shown { f in
    if edited { try skillWrite(f.copy.appendingPathComponent("SKILL.md"), "edited") }
    let file = f.repo.appendingPathComponent("a.txt")
    func save(_ text: String) throws {
      try skillWrite(file, text)
      try git(f.repo, "add", "a.txt")
      try git(f.repo, "commit", "-qm", text)
    }
    try save("base")
    try git(f.repo, "checkout", "-qb", "side")
    try save("side")
    try git(f.repo, "checkout", "-q", "reveal")
    try save("ours")
    _ = Shell.run(["git", "merge", "side"], cwd: f.repo.path)
    try skillWrite(file, "ours")
    try git(f.repo, "add", "a.txt")
    guard let seen = Git.status(f.repo.path) else { return t.fail("no status") }
    t.eq(message(Git.commit(f.repo.path, message: "merge", reviewed: seen, stageAllIfNone: true))?.contains(copyPath), edited ? true : nil)
    t.eq(try output(f.repo, "rev-list", "--parents", "-n1", "HEAD").split(separator: " ").count, 3)
  } }
  // Everything is staged by the time a hook fails, so the next commit has nothing to say.
  for alike in [false, true] { try shown { f in
    if alike {
      let aside = f.base.appendingPathComponent("aside")
      try f.fm.moveItem(at: f.copy, to: aside)
      try f.fm.copyItem(at: aside, to: f.copy)
    } else { try skillWrite(f.copy.appendingPathComponent("SKILL.md"), "edited") }
    try skillWrite(f.repo.appendingPathComponent("notes.txt"), "notes")
    try skillWrite(f.repo.appendingPathComponent(".git/hooks/pre-commit"), "#!/bin/sh\necho 'lint failed' >&2\nexit 1\n", mode: 0o755)
    guard let seen = Git.status(f.repo.path) else { return t.fail("no status") }
    guard case .failure(let error) = Git.commit(f.repo.path, message: "x", reviewed: seen, stageAllIfNone: true) else { return t.fail("the hook passed") }
    t.expect(error.message.contains("lint failed") && error.message.contains((alike ? "Included " : "Left out ") + copyPath), error.message)
  } }
  // Nothing can be staged for a change inside a submodule. That has nothing to do with skills.
  for placed in [false, true] { try shown { f in
    let repo = placed ? f.repo : f.other
    for (key, value) in [("user.name", "T"), ("user.email", "t@example.com"), ("commit.gpgSign", "false")] { try git(repo, "config", key, value) }
    let source = f.base.appendingPathComponent("source")
    try f.fm.createDirectory(at: source, withIntermediateDirectories: false)
    try git(source, "init", "-q")
    try skillWrite(source.appendingPathComponent("file"), "one")
    try git(source, "add", "file")
    try git(source, "commit", "-qm", "one")
    try git(repo, "-c", "protocol.file.allow=always", "submodule", "add", "-q", source.path, "sub")
    try git(repo, "commit", "-qm", "submodule")
    try skillWrite(repo.appendingPathComponent("sub/file"), "two")
    guard let seen = Git.status(repo.path) else { return t.fail("no status") }
    let said = message(Git.commit(repo.path, message: "x", reviewed: seen, stageAllIfNone: true))
    t.expect(said?.contains("sub") == true && said?.contains("skill copies") == false, said ?? "committed")
  } }
  // Every skill is named, not a count.
  try shown { f in
    let other = f.base.appendingPathComponent("other.md")
    try skillWrite(other, skillMarkdown("second"))
    try f.store.add(SkillImport(url: other), to: f.project.id)
    try skillWrite(f.repo.appendingPathComponent(".agents/skills/second/SKILL.md"), skillMarkdown("second"))
    try skillWrite(f.copy.appendingPathComponent("SKILL.md"), "edited")
    let said = message(Git.stageAll(f.repo.path))
    t.expect(said?.contains(copyPath) == true && said?.contains(".agents/skills/second") == true, said ?? "silent")
  }
}

/// The same snapshot is pushed when a chat or subagent starts on a device.
func skillDeviceBaselineTests(_ t: T) throws {
  try withDirectory("device-baseline") { dir in
    let f = try SkillFixture(dir.appendingPathComponent("here"))
    try withGitDevice(dir) { device, home, local in
      let project = Project(name: "Source", path: local.path)
      try f.add()
      try f.store.choose(f.refresh(), scope: SkillScope(projects: [project.id]))
      _ = try f.store.refresh(projects: [project], threads: [])
      let copy = try RemoteGit.createCopy(of: local.path, on: device, folder: "~/app").get()
      try f.switchToBranch(ignoring: reveal, in: local)
      try skillWrite(local.appendingPathComponent(".agents/skills/mine/SKILL.md"), "mine")
      func start(_ branch: String, skills: SkillStore?) -> Result<RemoteGit.Worktree, RemoteError> {
        RemoteGit.createWorktree(repo: local.path, copy: copy, device: device, branch: branch, changes: .all, skills: skills)
      }
      func files(_ wt: RemoteGit.Worktree) throws -> Set<String> {
        let there = URL(fileURLWithPath: wt.path)
        return Set(try output(there, "ls-tree", "-r", "--name-only", "HEAD").split(separator: "\n").map(String.init))
      }
      let mine: Set = [".gitignore", "file", ".agents/skills/mine/SKILL.md"]
      t.eq(try files(start("without", skills: nil).get()), mine.union([copyPath + "/SKILL.md"]))
      t.eq(try files(start("with", skills: f.store).get()), mine)
      try skillWrite(f.store.directory.appendingPathComponent("project-skills.json"), "{")
      t.expect((try? start("unsure", skills: f.store).get()) == nil, "pushed skills it couldn't identify")
      t.expect(!f.fm.fileExists(atPath: copy.location.path + ".worktrees/unsure"))
      t.expect((try? output(URL(fileURLWithPath: copy.location.path), "rev-parse", "--verify", "refs/heads/unsure")) == nil)
    }
  }
}

/// A folder that is one project's root and another's worktree goes by the project it is the
/// root of, whichever chat starts.
func skillSharedFolderTests(_ t: T) throws {
  try withDirectory("two-projects") { base in
    let f = try SkillFixture(base)
    try f.add()
    let tree = base.appendingPathComponent("tree")
    try git(f.repo, "worktree", "add", "-qb", "shared", tree.path)
    let other = Project(name: "Shared", path: tree.path)
    let first = chat(f.project, tree.path), second = ThreadInfo(projectID: other.id, agent: "test", cwd: tree.path)
    _ = try f.store.refresh(projects: [f.project, other], threads: [first, second])
    t.expect(!f.has(tree, copyPath))
    for _ in 0..<2 {
      try f.store.beforeLaunch(first, project: f.project)
      t.expect(!f.has(tree, copyPath), "another project's chat changed the folder's skills")
      try f.store.beforeLaunch(second, project: other)
      t.expect(!f.has(tree, copyPath))
    }
  }
}

/// Two projects with chats in one worktree, neither rooted there: it keeps the skills it has.
func skillSharedWorktreeTests(_ t: T) throws {
  try withDirectory("two-chats") { base in
    let f = try SkillFixture(base)
    try f.add()
    let pkg = Project(name: "pkg", path: f.repo.path + "/pkg")
    try f.fm.createDirectory(atPath: pkg.path, withIntermediateDirectories: true)
    let tree = base.appendingPathComponent("tree")
    try git(f.repo, "worktree", "add", "-qb", "shared", tree.path)
    let a = chat(f.project, tree.path), b = chat(pkg, tree.path)
    for threads in [[a, b], [b, a]] {
      _ = try f.store.refresh(projects: [f.project, pkg], threads: threads)
      t.expect(f.has(tree, copyPath))
      try f.store.beforeLaunch(b, project: pkg)
      t.expect(f.has(tree, copyPath))
      try f.store.beforeLaunch(a, project: f.project)
      t.expect(f.has(tree, copyPath))
    }
    // Once only the other project is left there, it goes by that one.
    _ = try f.store.refresh(projects: [f.project, pkg], threads: [b])
    t.expect(!f.has(tree, copyPath))
    try f.store.beforeLaunch(b, project: pkg)
    t.expect(!f.has(tree, copyPath))
  }
}

func skillLastDisableTests(_ t: T) throws {
  try withDirectory("archived") { base in
    let f = try SkillFixture(base)
    try f.add()
    let tree = try Git.addWorktree(from: f.repo.path, newBranch: "topic", root: "sibling").get()
    let row = try f.refresh([chat(f.project, tree.path)])
    t.eq(f.store.verifiedPaths(in: tree.path).count, 2)
    try git(f.repo, "worktree", "remove", tree.path)
    let archived = [chat(f.project, tree.path, archived: true)]
    try f.store.choose(row, scope: SkillScope())
    _ = try f.refresh(archived)
    t.expect(!f.rules.contains("Walrus"), f.rules)
    try skillWrite(f.copy.appendingPathComponent("SKILL.md"), "personal")
    t.expect(try f.status(f.repo).contains(copyPath), "Git still hides a personal skill")
  }
}

/// A receipt is only given up when Git agrees the worktree is gone and nothing can bring it back.
func skillRetireTests(_ t: T) throws {
  try withDirectory("retire") { base in
    let f = try SkillFixture(base)
    try f.add()
    let tree = try Git.addWorktree(from: f.repo.path, newBranch: "topic", root: "sibling").get()
    let thread = chat(f.project, tree.path, archived: true)
    _ = try f.refresh([thread])
    try skillWrite(f.original, skillMarkdown("demo", "two"))
    let row = try f.refresh([thread])
    t.eq(f.rules.components(separatedBy: ".walrus-").count, 3)
    // Still registered: the folder may only be away.
    let away = base.path + "/away"
    try f.fm.moveItem(atPath: tree.path, toPath: away)
    try f.store.choose(row, scope: SkillScope())
    let off = try f.refresh([thread])
    t.expect(f.rules.contains(copyPath))
    try f.fm.moveItem(atPath: away, toPath: tree.path)
    try f.store.choose(off, scope: SkillScope(projects: [f.project.id]))
    let on = try f.refresh([thread])
    try git(f.repo, "worktree", "remove", "--force", tree.path)
    try f.store.choose(on, scope: SkillScope())
    let gone = try f.refresh([thread])
    t.expect(!f.rules.contains("Walrus"), f.rules)
    // Restoring the chat brings the worktree back, and turning the skill on places it again.
    try git(f.repo, "worktree", "add", "-q", tree.path, "topic")
    try f.store.choose(gone, scope: SkillScope(projects: [f.project.id]))
    try f.store.beforeLaunch(chat(f.project, tree.path), project: f.project)
    t.eq(f.store.verifiedPaths(in: tree.path).count, 2)
    f.clean(t, URL(fileURLWithPath: tree.path))
  }
}

/// Quitting waits for the choice, not for the scan in front of it.
func skillQuitTests(_ t: T) throws {
  try withDirectory("quit") { base in
    let f = try SkillFixture(base)
    try f.add()
    let row = try f.refresh()
    // Each has a signal of its own: under load the scan can start after the change below.
    let work = SkillWork(), scan = DispatchSemaphore(value: 0), change = DispatchSemaphore(value: 0)
    let store = f.store, scanned = DispatchSemaphore(value: 0)
    work.scan { scan.wait(); scanned.signal() }
    work.change { try? store.choose(row, scope: nil) }
    let start = Date()
    t.expect(work.finishChanges(within: 3))
    t.expect(Date().timeIntervalSince(start) < 2)
    // What the next launch reads.
    t.expect(!f.fm.fileExists(atPath: f.original.path))
    let next = SkillStore(directory: f.store.directory)
    t.expect(try next.refresh(projects: [f.project], threads: [])[f.project.id]?.contains { $0.source == nil } != true)
    t.expect(!f.has(f.repo, copyPath))
    // A change that can't finish doesn't hold up quitting.
    work.change { change.wait() }
    t.expect(!work.finishChanges(within: 0.05))
    change.signal()
    scan.signal()
    t.expect(work.finishChanges(within: 10) && scanned.wait(timeout: .now() + 10) == .success, "something still waits")
  }
  // A scan that began before the change must not undo it.
  try withDirectory("overlap") { base in
    let f = try SkillFixture(base)
    try f.add()
    _ = try f.refresh()
    let work = SkillWork(), store = f.store, projects = [f.project, f.second]
    let done = DispatchSemaphore(value: 0)
    let extra = base.appendingPathComponent("extra.md")
    for i in 0..<12 {
      try skillWrite(extra, skillMarkdown("extra-\(i)"))
      let item = try SkillImport(url: extra)
      work.scan { _ = try? store.refresh(projects: projects, threads: []); done.signal() }
      work.change { try? store.add(item, to: projects[1].id) }
      t.expect(work.finishChanges(within: 5))
      done.wait()
    }
    let rows = try store.refresh(projects: projects, threads: [])[f.second.id] ?? []
    t.eq(rows.filter { $0.name.hasPrefix("extra-") && $0.scope?.enabled(f.second.id) == true }.count, 12)
  }
}

func skillDowngradeTests(_ t: T) throws {
  try withDirectory("downgrade") { base in
    let fm = FileManager.default
    let root = base.appendingPathComponent(".agents/skills")
    let bundle = base.appendingPathComponent("Walrus.app/Contents/Resources/walrus-subagents/SKILL.md")
    try skillWrite(bundle, "bundled")
    let agents = root.path + "/walrus-subagents", claude = base.path + "/.claude/skills/walrus-subagents"
    func link(_ path: String) -> String? { try? fm.destinationOfSymbolicLink(atPath: path) }
    func sync(_ on: Bool) throws {
      try SubagentSkill.syncGlobalSkill(
        config: WalrusConfig(subagentsSetupComplete: true, globalSubagentSkillEnabled: on), bundledFile: bundle, root: root)
    }
    try sync(true)
    t.expect(link(agents) != nil && link(claude) != nil)
    // The older build only knew the first link.
    try fm.removeItem(atPath: agents)
    try sync(false)
    t.eq(link(claude), nil)
    t.expect(!SubagentSkill.isGlobalSkillInstalled(root: root))
    // Someone's own skill, or a link of theirs, is never removed.
    try skillWrite(URL(fileURLWithPath: agents + "/SKILL.md"), "mine")
    try fm.createSymbolicLink(atPath: claude, withDestinationPath: "../../.agents/skills/walrus-subagents")
    try sync(false)
    t.eq(try String(contentsOfFile: claude + "/SKILL.md", encoding: .utf8), "mine")
    t.eq(link(claude), "../../.agents/skills/walrus-subagents")
  }
}
