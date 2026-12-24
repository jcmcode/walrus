import Foundation
import WalrusCore

private func write(_ text: String, _ path: String) {
  let dir = (path as NSString).deletingLastPathComponent
  try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  try? text.write(toFile: path, atomically: true, encoding: .utf8)
}

private func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

/// The copy only ever moves files from inside the main checkout to inside the new worktree,
/// and never replaces what the checkout already has.
func worktreeSetupCopyTests(_ t: T) throws {
  let fm = FileManager.default
  let outside = scratchDir("setup-outside")
  let src = scratchDir("setup-src")
  let dst = scratchDir("setup-dst")
  defer { for d in [outside, src, dst] { try? fm.removeItem(atPath: d) } }

  write("SECRET=1\n", src + "/.env")
  write("LOCAL=1\n", src + "/.env.local")
  write("main\n", src + "/config/app.local.json")
  write("other\n", src + "/config/other.txt")
  write("a\n", src + "/vendor/pkg/a.txt")
  write("b\n", src + "/vendor/pkg/deep/b.txt")
  write("[core]\n", src + "/.git/config")
  write("stolen\n", outside + "/secret.txt")
  write("tracked\n", dst + "/config/other.txt")

  // Plain files, a glob, a missing file, a folder.
  let setup = WorktreeSetup(copy: [".env*", "config/app.local.json", "nope.txt", "  ", "vendor", "config/other.txt"])
  let report = setup.apply(from: src, to: dst)
  t.eq(read(dst + "/.env"), "SECRET=1\n")
  t.eq(read(dst + "/.env.local"), "LOCAL=1\n")
  t.eq(read(dst + "/config/app.local.json"), "main\n")
  t.eq(read(dst + "/vendor/pkg/deep/b.txt"), "b\n")
  t.eq(read(dst + "/config/other.txt"), "tracked\n")  // never overwritten
  t.eq(report.kept, ["config/other.txt"])
  t.eq(Set(report.copied), [".env", ".env.local", "config/app.local.json", "vendor/pkg/a.txt", "vendor/pkg/deep/b.txt"])
  t.expect(report.problems.isEmpty, "a missing source is skipped quietly: \(report.problems)")
  t.expect(report.summary().contains("Copied"), "the summary says what arrived")

  // Running it again changes nothing and overwrites nothing.
  write("edited\n", dst + "/.env")
  let again = setup.apply(from: src, to: dst)
  t.eq(read(dst + "/.env"), "edited\n")
  t.expect(again.copied.isEmpty, "second run copies nothing: \(again.copied)")

  // Entries that could leave the project are refused before the disk is touched.
  let other = scratchDir("setup-dst2")
  defer { try? fm.removeItem(atPath: other) }
  let escapes = WorktreeSetup(copy: [
    "../" + (outside as NSString).lastPathComponent + "/secret.txt", outside + "/secret.txt", "~/.ssh/id_rsa",
    "config/../../x", ".git/config", ".g*/config", ".", "/",
  ])
  let refused = escapes.apply(from: src, to: other)
  t.expect(refused.copied.isEmpty, "nothing copied: \(refused.copied)")
  t.eq((try? fm.contentsOfDirectory(atPath: other)) ?? ["?"], [])
  // `.g*/config` matches nothing copyable and says nothing; the seven literal ones are named.
  t.eq(refused.problems.count, 7)
  t.expect(WorktreeSetup.refusal(for: "a/../b") != nil && WorktreeSetup.refusal(for: "a/b.txt") == nil, "refusal rules")
  t.expect(WorktreeSetup.refusal(for: "sub/.GIT/hooks") != nil, ".git is refused at any depth and case")

  // Symlinks in the source: one inside the project is followed, one leading out is refused,
  // whether named directly or reached through a linked folder.
  try fm.createSymbolicLink(atPath: src + "/shared.env", withDestinationPath: ".env")
  try fm.createSymbolicLink(atPath: src + "/leak.txt", withDestinationPath: outside + "/secret.txt")
  try fm.createSymbolicLink(atPath: src + "/leakdir", withDestinationPath: outside)
  try fm.createSymbolicLink(atPath: src + "/vendor/pkg/abs", withDestinationPath: src + "/.env")
  try fm.createSymbolicLink(atPath: src + "/vendor/pkg/rel", withDestinationPath: "a.txt")
  try fm.createSymbolicLink(atPath: src + "/vendor/pkg/out", withDestinationPath: "../../../" + (outside as NSString).lastPathComponent + "/secret.txt")
  try fm.createSymbolicLink(atPath: src + "/vendor/pkg/gone", withDestinationPath: "missing.txt")
  let links = WorktreeSetup(copy: ["shared.env", "leak.txt", "leakdir/secret.txt", "leakdir", "vendor"])
    .apply(from: src, to: other)
  t.eq(read(other + "/shared.env"), "SECRET=1\n")
  t.expect(!fm.fileExists(atPath: other + "/leak.txt") && !fm.fileExists(atPath: other + "/leakdir"), "links out of the project aren't copied")
  t.eq(try? fm.destinationOfSymbolicLink(atPath: other + "/vendor/pkg/rel"), "a.txt")
  t.eq(read(other + "/vendor/pkg/rel"), "a\n")
  for name in ["abs", "out", "gone"] {
    var st = stat()
    t.expect(lstat(other + "/vendor/pkg/" + name, &st) != 0, "link '\(name)' isn't recreated")
  }
  // leak.txt, leakdir/secret.txt, leakdir, vendor/pkg/abs, vendor/pkg/out (the dangling one is quiet).
  t.eq(links.problems.count, 5)
  t.eq(read(outside + "/secret.txt"), "stolen\n")

  // Symlinks in the destination: a tracked link to elsewhere must not be written through.
  let third = scratchDir("setup-dst3")
  defer { try? fm.removeItem(atPath: third) }
  try fm.createSymbolicLink(atPath: third + "/config", withDestinationPath: outside)
  try fm.createSymbolicLink(atPath: third + "/.env", withDestinationPath: outside + "/not-yet")
  let through = WorktreeSetup(copy: ["config/app.local.json", ".env"]).apply(from: src, to: third)
  t.expect(through.copied.isEmpty, "nothing written through a link: \(through.copied)")
  t.expect(!fm.fileExists(atPath: outside + "/app.local.json") && !fm.fileExists(atPath: outside + "/not-yet"), "outside untouched")
  t.eq(through.kept, [".env"])  // a dangling link is still something already there
  t.eq(through.problems.count, 1)

  // The rules hold for where a path leads, not for how it is spelled: a link into .git has
  // an innocent name, as a file and as a folder.
  let fourth = scratchDir("setup-dst4")
  defer { try? fm.removeItem(atPath: fourth) }
  write("#!/bin/sh\n", src + "/.git/hooks/pre-commit")
  try fm.createSymbolicLink(atPath: src + "/meta", withDestinationPath: ".git")
  try fm.createSymbolicLink(atPath: src + "/settings.ini", withDestinationPath: ".git/config")
  try fm.createSymbolicLink(atPath: src + "/vendor/pkg/gitcfg", withDestinationPath: "../../.git/config")
  let aliased = WorktreeSetup(copy: ["meta", "meta/config", "meta/hooks", "settings.ini", "vendor/pkg/gitcfg", "vendor"])
    .apply(from: src, to: fourth)
  t.expect(!fm.fileExists(atPath: fourth + "/meta") && !fm.fileExists(atPath: fourth + "/settings.ini"),
    "nothing reached through an alias of .git is copied")
  var gitLink = stat()
  t.expect(lstat(fourth + "/vendor/pkg/gitcfg", &gitLink) != 0, "nor a link into .git recreated")
  // meta, meta/config, meta/hooks, settings.ini, vendor/pkg/gitcfg named directly, and again
  // inside vendor, with vendor's two links that leave the project (abs, out).
  t.eq(aliased.problems.count, 8)
  t.expect(aliased.problems.contains { $0.hasPrefix("meta/config:") && $0.contains("Git's own files") }, "says why: \(aliased.problems)")
  t.eq(read(fourth + "/vendor/pkg/a.txt"), "a\n")

  // A relative link is judged from where it will live. `tools` is a real folder in the main
  // checkout and a link to elsewhere in the worktree, so `../shared.txt` stays inside the
  // project there and leaves the worktree here.
  let fifth = scratchDir("setup-dst5")
  let elsewhere = scratchDir("setup-elsewhere")
  defer { for d in [fifth, elsewhere] { try? fm.removeItem(atPath: d) } }
  write("shared\n", src + "/kit/shared.txt")
  write("x\n", src + "/kit/tools/x.txt")
  try fm.createSymbolicLink(atPath: src + "/kit/tools/up", withDestinationPath: "../shared.txt")
  try fm.createSymbolicLink(atPath: src + "/kit/tools/side", withDestinationPath: "x.txt")
  write("private\n", elsewhere + "/shared.txt")
  try fm.createDirectory(atPath: elsewhere + "/deep", withIntermediateDirectories: true)
  try fm.createDirectory(atPath: fifth + "/kit", withIntermediateDirectories: true)
  try fm.createSymbolicLink(atPath: fifth + "/kit/tools", withDestinationPath: elsewhere + "/deep")
  let moved = WorktreeSetup(copy: ["kit/tools"]).apply(from: src, to: fifth)
  t.expect(moved.copied.isEmpty, "nothing is written through the worktree's link: \(moved.copied)")
  t.eq((try? fm.contentsOfDirectory(atPath: elsewhere + "/deep")) ?? ["?"], [])
  // The same link in a worktree where the folder is real is recreated and still works.
  let sixth = scratchDir("setup-dst6")
  defer { try? fm.removeItem(atPath: sixth) }
  let plainLinks = WorktreeSetup(copy: ["kit"]).apply(from: src, to: sixth)
  t.eq(read(sixth + "/kit/tools/up"), "shared\n")
  t.eq(try? fm.destinationOfSymbolicLink(atPath: sixth + "/kit/tools/side"), "x.txt")
  t.expect(plainLinks.problems.isEmpty, "\(plainLinks.problems)")
  // Where a link would land, with the folder it lives in swapped for a link.
  try fm.createDirectory(atPath: fifth + "/real/sub", withIntermediateDirectories: true)
  try fm.createSymbolicLink(atPath: fifth + "/real/jump", withDestinationPath: elsewhere + "/deep")
  t.eq(WorktreeSetup.resolve("../x.txt", from: fifth + "/real/sub"), fifth + "/real/x.txt")
  t.eq(WorktreeSetup.resolve("./not/yet/../there", from: fifth + "/real"), fifth + "/real/not/there")
  t.eq(WorktreeSetup.resolve("jump/../shared.txt", from: fifth + "/real"), try URL(fileURLWithPath: elsewhere).resourceValues(forKeys: [.canonicalPathKey]).canonicalPath.map { $0 + "/shared.txt" })

  // The name is created, never opened: a link that appears at it is neither followed nor replaced.
  let seventh = scratchDir("setup-dst7")
  defer { try? fm.removeItem(atPath: seventh) }
  try fm.createSymbolicLink(atPath: seventh + "/.env", withDestinationPath: outside + "/created-through-link")
  try fm.createSymbolicLink(atPath: seventh + "/.env.local", withDestinationPath: outside + "/secret.txt")
  let exclusive = WorktreeSetup(copy: [".env", ".env.local"]).apply(from: src, to: seventh)
  t.eq(exclusive.kept, [".env", ".env.local"])
  t.eq(read(outside + "/secret.txt"), "stolen\n")
  t.expect(!fm.fileExists(atPath: outside + "/created-through-link"), "no file made through a dangling link")
  // A copy keeps the file's mode.
  write("#!/bin/sh\n", src + "/run.sh")
  try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: src + "/run.sh")
  _ = WorktreeSetup(copy: ["run.sh"]).apply(from: src, to: seventh)
  t.eq((try fm.attributesOfItem(atPath: seventh + "/run.sh")[.posixPermissions] as? NSNumber)?.intValue, 0o755)

  // Without clones (another volume): the same rules and the same result.
  WorktreeSetup.clonesFiles = false
  defer { WorktreeSetup.clonesFiles = true }
  let ninth = scratchDir("setup-dst9")
  defer { try? fm.removeItem(atPath: ninth) }
  try fm.createSymbolicLink(atPath: ninth + "/.env.local", withDestinationPath: outside + "/secret.txt")
  write("mine\n", ninth + "/config/other.txt")
  let plainCopy = WorktreeSetup(copy: [".env*", "run.sh", "config/other.txt", "kit"]).apply(from: src, to: ninth)
  t.eq(read(ninth + "/.env"), "SECRET=1\n")
  t.eq(Set(plainCopy.kept), [".env.local", "config/other.txt"])
  t.eq(read(outside + "/secret.txt"), "stolen\n")
  t.eq(read(ninth + "/config/other.txt"), "mine\n")
  t.eq(read(ninth + "/kit/tools/up"), "shared\n")
  t.eq((try fm.attributesOfItem(atPath: ninth + "/run.sh")[.posixPermissions] as? NSNumber)?.intValue, 0o755)
  t.expect(plainCopy.problems.isEmpty, "\(plainCopy.problems)")

  // A pipe matched by an entry, alone or inside a folder, is never opened: a read would
  // wait for a writer that never comes, and the setup (and deleting its thread) with it.
  t.eq(mkfifo(src + "/events.pipe", 0o644), 0)
  t.eq(mkfifo(src + "/kit/tools/log.pipe", 0o644), 0)
  let tenth = scratchDir("setup-dst10")
  defer { try? fm.removeItem(atPath: tenth) }
  let pipeStart = Date()
  let piped = WorktreeSetup(copy: ["events.pipe", "*.pipe", "kit"]).apply(from: src, to: tenth)
  t.expect(Date().timeIntervalSince(pipeStart) < 5, "a pipe doesn't hold the copy")
  t.expect(!fm.fileExists(atPath: tenth + "/events.pipe") && !fm.fileExists(atPath: tenth + "/kit/tools/log.pipe"), "and isn't copied")
  t.eq(read(tenth + "/kit/tools/x.txt"), "x\n")
  t.expect(piped.problems.isEmpty, "\(piped.problems)")
  try fm.removeItem(atPath: src + "/events.pipe")
  try fm.removeItem(atPath: src + "/kit/tools/log.pipe")
  // The plain copy writes under a name of its own first; nothing of that is left behind.
  let strays = (fm.enumerator(atPath: ninth)?.allObjects as? [String] ?? []).filter { $0.contains(".walrus-setup-") }
  t.eq(strays, [])

  // Every step is taken from the opened root, one name at a time, links followed by hand:
  // through a link that stays inside (relative or absolute), never through one that
  // leaves, and never above the root.
  let eleventh = scratchDir("setup-dst11")
  defer { try? fm.removeItem(atPath: eleventh) }
  write("deep\n", src + "/a/b/c/deep.txt")
  try fm.createSymbolicLink(atPath: src + "/a/short", withDestinationPath: "b/c")
  try fm.createSymbolicLink(atPath: src + "/a/absolute", withDestinationPath: src + "/a/b")
  try fm.createSymbolicLink(atPath: src + "/a/climb", withDestinationPath: "../../" + (outside as NSString).lastPathComponent)
  try fm.createSymbolicLink(atPath: src + "/a/loop", withDestinationPath: "loop")
  try fm.createSymbolicLink(atPath: src + "/a/updown", withDestinationPath: "b/../b/c/deep.txt")
  try fm.createDirectory(atPath: eleventh + "/real", withIntermediateDirectories: true)
  try fm.createSymbolicLink(atPath: eleventh + "/inside", withDestinationPath: "real")
  try fm.createSymbolicLink(atPath: eleventh + "/away", withDestinationPath: "../" + (outside as NSString).lastPathComponent)
  let walked = WorktreeSetup(copy: [
    "a/short/deep.txt", "a/absolute/c/deep.txt", "a/updown", "a/climb/secret.txt", "a/loop/x", "a/b/../b/c/deep.txt",
  ]).apply(from: src, to: eleventh)
  t.eq(read(eleventh + "/a/short/deep.txt"), "deep\n")
  t.eq(read(eleventh + "/a/absolute/c/deep.txt"), "deep\n")
  t.eq(read(eleventh + "/a/updown"), "deep\n")
  // a/climb leaves the project and ".." is refused before the disk is touched. A link to
  // itself matches nothing, like any name that can't be reached.
  t.eq(walked.problems.count, 2)
  t.expect(!fm.fileExists(atPath: eleventh + "/a/climb"), "nothing from outside")
  // In the worktree: a folder that is a link to another folder inside it is written
  // through; one that leads out is not, and nothing is created out there.
  write("in\n", src + "/inside/new/in.txt")
  write("out\n", src + "/away/new/out.txt")
  let placed = WorktreeSetup(copy: ["inside", "away"]).apply(from: src, to: eleventh)
  t.eq(read(eleventh + "/real/new/in.txt"), "in\n")
  t.eq(placed.copied, ["inside/new/in.txt"])
  t.expect(!fm.fileExists(atPath: outside + "/new"), "no folder is made outside the worktree")
  t.eq(placed.problems.count, 1)

  // A cancelled setup stops copying.
  let eighth = scratchDir("setup-dst8")
  defer { try? fm.removeItem(atPath: eighth) }
  let stopped = WorktreeSetup(copy: [".env", "vendor"]).apply(from: src, to: eighth, cancelled: { true })
  t.expect(stopped.copied.isEmpty && stopped.problems.isEmpty, "cancelled before the first file")

  // Missing trees report instead of trapping.
  t.eq(setup.apply(from: src + "/nope", to: dst).problems.count, 1)
  t.expect(WorktreeSetup().apply(from: src, to: dst) == WorktreeSetup.Report(), "an empty setup does nothing")
}

/// The setting lives in the user's state and must survive whatever is in it.
func worktreeSetupDecodeTests(_ t: T) throws {
  func project(_ setup: String) throws -> Project {
    let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"demo","path":"/tmp/demo"\#(setup)}"#
    return try JSONDecoder().decode(Project.self, from: Data(json.utf8))
  }
  t.expect(try project("").worktreeSetup == nil, "older indexes omit it")
  t.eq(try project(#","worktreeSetup":{"copy":[".env"],"command":"npm install"}"#).worktreeSetup,
    WorktreeSetup(copy: [".env"], command: "npm install"))
  t.eq(try project(#","worktreeSetup":{"copy":".env","command":7}"#).worktreeSetup, WorktreeSetup())
  t.eq(try project(#","worktreeSetup":{}"#).worktreeSetup, WorktreeSetup())
  // A garbled value costs the setting, not the project.
  t.eq(try project(#","worktreeSetup":"npm install""#).name, "demo")
  t.expect(try project(#","worktreeSetup":[1,2]"#).worktreeSetup == nil, "garbled reads as unset")

  var p = Project(name: "demo", path: "/tmp/demo")
  p.worktreeSetup = WorktreeSetup(copy: [".env"], command: "make deps")
  let back = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p))
  t.eq(back.worktreeSetup, p.worktreeSetup)

  // Threads setup is withheld from: optional, tolerant, and kept when nothing else is set.
  let fork = UUID()
  t.eq(try project(#","worktreeSetup":{"copy":[".env"],"withheld":["\#(fork.uuidString)"]}"#).worktreeSetup?.withheld, [fork])
  t.eq(try project(#","worktreeSetup":{"copy":[".env"],"withheld":"all"}"#).worktreeSetup, WorktreeSetup(copy: [".env"]))
  var only = WorktreeSetup()
  only.withhold(fork)
  only.withhold(fork)
  t.eq(only.withheld, [fork])
  t.expect(only.isEmpty && !only.isBlank && WorktreeSetup().isBlank, "nothing to run, but something to remember")
  t.eq(only.normalized.withheld, [fork])
  p.worktreeSetup = only
  t.eq(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)).worktreeSetup, only)
  // It follows the code: a subagent of the fork's thread, and that subagent's own, however
  // the chain is reached, and even after the fork's thread itself was deleted.
  let project = UUID()
  let forkThread = ThreadInfo(id: fork, projectID: project, agent: "claude", cwd: "/tmp/demo")
  let child = ThreadInfo(projectID: project, agent: "claude", cwd: "/tmp/demo", parentThreadID: fork)
  let grandchild = ThreadInfo(projectID: project, agent: "codex", cwd: "/tmp/demo", parentThreadID: child.id)
  let unrelated = ThreadInfo(projectID: project, agent: "claude", cwd: "/tmp/demo")
  let orphan = ThreadInfo(projectID: project, agent: "claude", cwd: "/tmp/demo", parentThreadID: UUID())
  let index = [forkThread, child, grandchild, unrelated, orphan]
  let all: (UUID) -> ThreadInfo? = { id in index.first { $0.id == id } }
  let afterDelete: (UUID) -> ThreadInfo? = { id in id == fork ? nil : all(id) }
  for thread in [forkThread, child, grandchild] {
    t.expect(only.isWithheld(for: thread, lookup: all), "withheld down the chain")
  }
  t.expect(only.isWithheld(for: child, lookup: afterDelete) && only.isWithheld(for: grandchild, lookup: afterDelete), "the parent's id is enough")
  t.expect(!only.isWithheld(for: unrelated, lookup: all) && !only.isWithheld(for: orphan, lookup: all), "nobody else")
  t.expect(!WorktreeSetup(copy: [".env"]).isWithheld(for: forkThread, lookup: all), "nothing withheld by default")
  var looping = child
  looping.parentThreadID = looping.id
  t.expect(!WorktreeSetup(withheld: [UUID()]).isWithheld(for: looping, lookup: { _ in looping }), "a looping index ends")
  var crowded = WorktreeSetup()
  for _ in 0..<(WorktreeSetup.maxWithheld + 5) { crowded.withhold(UUID()) }
  crowded.withhold(fork)
  t.expect(crowded.withheld?.count == WorktreeSetup.maxWithheld && crowded.withheld?.last == fork, "bounded, newest kept")
  // Past the cap only marks of threads that are gone are dropped: a live thread's mark stays.
  var live = WorktreeSetup()
  let alive = (0..<WorktreeSetup.maxWithheld).map { _ in UUID() }
  for id in alive { live.withhold(id) }
  let gone = UUID()
  let living = Set(alive)
  live.withhold(gone) { living.contains($0) || $0 == gone }  // over the cap, nobody gone yet: it grows
  t.eq(live.withheld?.count, WorktreeSetup.maxWithheld + 1)
  let newest = UUID()
  live.withhold(newest) { living.contains($0) }
  t.eq(live.withheld?.count, WorktreeSetup.maxWithheld + 1)
  t.expect(live.withheld?.contains(gone) == false && live.withheld?.contains(newest) == true, "the dead mark went")
  t.expect(alive.allSatisfy { live.withheld?.contains($0) == true }, "every live mark kept")

  // A pull request cached before Walrus recorded where it comes from is not known to be the
  // repository's own.
  let cachedPR = #"{"kind":"pullRequest","number":7,"title":"t","createdAt":0}"#
  let old = try JSONDecoder().decode(GitHubItem.self, from: Data(cachedPR.utf8))
  t.expect(!old.isCrossRepository && !old.crossRepositoryKnown && old.mayBeFromFork, "unknown origin counts as a fork")
  let stillOld = try JSONDecoder().decode(GitHubItem.self, from: JSONEncoder().encode(old))
  t.expect(stillOld.mayBeFromFork, "and saving it again doesn't make it known")
  let own = try JSONDecoder().decode(GitHubItem.self, from: Data(cachedPR.replacingOccurrences(of: "}", with: #","isCrossRepository":false}"#).utf8))
  t.expect(own.crossRepositoryKnown && !own.mayBeFromFork, "recorded as the repository's own")
  t.expect(GitHubItem(kind: .pullRequest, number: 1, title: "t", isCrossRepository: true).mayBeFromFork)
  t.expect(!GitHubItem(kind: .pullRequest, number: 1, title: "t").mayBeFromFork && !GitHubItem(kind: .issue, number: 1, title: "t", isCrossRepository: true).mayBeFromFork)

  let messy = WorktreeSetup(copy: ["  .env ", "", "\t"], command: "  \n")
  t.eq(messy.normalized, WorktreeSetup(copy: [".env"], command: nil))
  t.expect(WorktreeSetup(copy: [" "], command: " ").isEmpty && !messy.isEmpty, "blank entries don't count")
}

/// Git notes each worktree it creates and hands a single-use token back to the creator:
/// setup runs once for the launch that made the checkout and never for one that reuses it.
func worktreeSetupFreshTests(_ t: T) throws {
  let repo = makeRepo()
  let root = scratchDir("setup-root")
  defer {
    try? FileManager.default.removeItem(atPath: repo)
    try? FileManager.default.removeItem(atPath: root)
  }
  try "x\n".write(toFile: repo + "/a.txt", atomically: true, encoding: .utf8)
  try git(repo, ["add", "-A"])
  try git(repo, ["commit", "-q", "-m", "init"])

  let made = try Git.addWorktreeWithReceipt(repo: repo, branch: "feature/one", root: root).get()
  t.expect(made.freshToken != nil, "creation hands back a receipt token")
  t.expect(!FreshWorktrees.claim(nil, at: made.path), "claiming without a token fails and does not steal the claim")
  t.expect(!FreshWorktrees.claim(made.freshToken, at: repo), "a token only matches the checkout it was issued for")
  t.expect(FreshWorktrees.claim(made.freshToken, at: made.path), "a worktree Walrus just made is fresh for its creator")
  t.expect(!FreshWorktrees.claim(made.freshToken, at: made.path), "only once")
  t.expect(!FreshWorktrees.claim(nil, at: repo), "the main checkout never is")

  let first = try Git.addOrReuseWorktree(from: repo, newBranch: "task-two", root: root).get()
  // A second launch reuses the checkout BEFORE the creator claims it: it gets no token
  // and cannot steal the creator's claim.
  let second = try Git.addOrReuseWorktree(from: repo, newBranch: "task-two", root: root).get()
  t.expect(second.reused && second.worktree.freshToken == nil, "reuse gets no token")
  t.expect(!FreshWorktrees.claim(second.worktree.freshToken, at: second.worktree.path), "reuse can't steal an unclaimed checkout")
  t.expect(!first.reused && FreshWorktrees.claim(first.worktree.freshToken, at: first.worktree.path), "creator still holds its claim")

  // A wrong token (from another checkout) can't consume someone else's receipt either.
  let recA = try Git.addWorktreeRecordingStart(repo: repo, branch: "rec-a", root: root).get()
  let recB = try Git.addWorktreeRecordingStart(repo: repo, branch: "rec-b", root: root).get()
  t.expect(!FreshWorktrees.claim(recB.freshToken, at: recA.path), "foreign token refused")
  t.expect(FreshWorktrees.claim(recA.freshToken, at: recA.path), "recA's claim still intact")
  t.expect(FreshWorktrees.claim(recB.freshToken, at: recB.path), "recB's claim still intact")

  // HandoffWorkspace: new worktree gets a token; sharing an existing checkout gets none.
  let sourceThread = ThreadInfo(projectID: UUID(), agent: "claude", cwd: recA.path, branch: "rec-a", isWorktree: true)
  let sharedHandoff = try HandoffWorkspace.prepare(source: sourceThread, newWorktree: false, root: root)
  t.expect(sharedHandoff.freshWorktree == nil, "shared handoff gets no token")
  let freshHandoff = try HandoffWorkspace.prepare(source: sourceThread, newWorktree: true, root: root)
  t.expect(freshHandoff.freshWorktree != nil, "new handoff worktree gets a token")
  t.expect(FreshWorktrees.claim(freshHandoff.freshWorktree, at: freshHandoff.worktreePath ?? freshHandoff.cwd))

  // GitHubAssign: creation gets a token; reuse gets nil and cannot steal an unclaimed creation.
  let ghIssue = GitHubItem(kind: .issue, number: 77, title: "Token check")
  let ghFirst = try GitHubAssign.prepareWorkspace(repo: repo, item: ghIssue, branch: "issue-77", worktree: true, root: root).get()
  let ghReuse = try GitHubAssign.prepareWorkspace(repo: repo, item: ghIssue, branch: "issue-77", worktree: true, root: root).get()
  t.expect(ghReuse.freshWorktree == nil && !FreshWorktrees.claim(ghReuse.freshWorktree, at: ghReuse.cwd))
  t.expect(FreshWorktrees.claim(ghFirst.freshWorktree, at: ghFirst.cwd), "GitHub creator keeps its claim")

  // An abandoned launch must still be able to discard its checkout: nothing is copied
  // before a thread claims it.
  let third = try Git.addOrReuseWorktree(from: repo, newBranch: "task-three", root: root).get()
  if case .failure(let e) = Git.discardUnusedWorktree(third.worktree) { t.fail("unclaimed checkout stays pristine: \(e.message)") }
  // …and its note goes with it: a checkout made later at the same path, outside Walrus, is
  // not new to Walrus and must not get the setup the abandoned launch never ran.
  try git(repo, ["worktree", "add", "-q", "-b", "task-three", third.worktree.path])
  t.expect(!FreshWorktrees.claim(third.worktree.freshToken, at: third.worktree.path), "a rolled-back launch leaves no claim behind")

  // Even a note nobody removed is for the folder that was made, not for whatever is at its path.
  let fourth = try Git.addWorktreeWithReceipt(repo: repo, branch: "task-four", root: root).get()
  try git(repo, ["worktree", "remove", "--force", fourth.path])
  try git(repo, ["worktree", "add", "-q", fourth.path, "task-four"])
  t.expect(!FreshWorktrees.claim(fourth.freshToken, at: fourth.path), "a different checkout at the same path can't inherit the claim")
  let fifth = try Git.addWorktreeWithReceipt(repo: repo, branch: "task-five", root: root).get()
  FreshWorktrees.forget(fifth.path, token: fifth.freshToken)
  t.expect(!FreshWorktrees.claim(fifth.freshToken, at: fifth.path), "forgotten")

  // The claim hands over which folder was claimed, for setup to check every later step against.
  let sixth = try Git.addWorktreeWithReceipt(repo: repo, branch: "task-six", root: root).get()
  t.eq(FreshWorktrees.claimedFolder(sixth.freshToken, at: sixth.path), FreshWorktrees.Folder(sixth.path))

  try subagentWorktreeSetupNoticeTests(t)
}

/// Exercise approval's git entry point against a private state directory. A claim is the
/// observable setup decision, so these cases never copy project files or start a command.
func rambleSetupRecoveryTests(_ t: T) throws {
  let fm = FileManager.default
  let repo = makeRepo()
  let root = scratchDir("ramble-recovery")
  let stateURL = URL(fileURLWithPath: root).appendingPathComponent("state.json")
  defer {
    try? fm.removeItem(atPath: repo)
    try? fm.removeItem(atPath: root)
  }
  try git(repo, ["commit", "--allow-empty", "-m", "initial"])

  func checkout(_ branch: String, _ recovery: FreshWorktrees.Recovery) throws -> (worktree: Git.NewWorktree, reused: Bool) {
    try Git.addOrReuseWorktree(from: repo, newBranch: branch, root: root, recovery: recovery).get()
  }
  let launchID = UUID()
  let recovery = FreshWorktrees.Recovery(launchID: launchID, stateURL: stateURL)
  let other = FreshWorktrees.Recovery(launchID: UUID(), stateURL: stateURL)
  let branch = "ramble/interrupted"
  var board = Ramble(projectID: UUID())
  var task = RambleTask(key: "k", title: "Task", prompt: "Work", agent: "claude", branch: branch, status: .launching)
  task.worktreeLaunchID = launchID
  board.tasks = [task]
  let store = Store(stateURL: stateURL, threadsDir: stateURL.deletingLastPathComponent().appendingPathComponent("threads"))
  var state = AppState()
  state.rambles = [board]
  store.save(state)
  store.flush()
  let original = try checkout(branch, recovery)
  t.expect(!original.reused && original.worktree.freshToken != nil)
  let path = original.worktree.path
  guard let folder = FreshWorktrees.Folder(path) else { return t.fail("missing original folder") }
  FreshWorktrees.forget(path)  // lose all in-process notes

  guard var restored = store.load().rambles?.first else { return t.fail("interrupted Ramble was not saved") }
  t.eq(restored.task("k")?.status, .proposed)
  t.eq(restored.task("k")?.worktreeLaunchID, launchID)
  RamblePlanner.apply(RambleProposal(tasks: [RambleTask(key: "k", title: "Task", prompt: "Work", agent: "claude")]),
    to: &restored, agents: ["claude"], defaultAgent: "claude")
  guard let retryID = restored.task("k")?.worktreeLaunchID else { return t.fail("retry lost its launch ID") }
  let retry = FreshWorktrees.Recovery(launchID: retryID, stateURL: stateURL)
  let recovered = try checkout(branch, retry)
  t.expect(recovered.reused && recovered.worktree.freshToken != nil)
  t.expect(try checkout(branch, other).worktree.freshToken == nil, "another approval cannot steal this receipt")
  t.eq(retry.recover(at: repo, branch: branch), nil)
  t.eq(retry.recover(at: path, branch: "other"), nil)
  let link = root + "/alias"
  try fm.createSymbolicLink(atPath: link, withDestinationPath: path)
  t.expect(retry.recover(at: link, branch: branch) == nil, "a symlink to the original directory cannot claim it")
  t.eq(FreshWorktrees.claimedFolder(recovered.worktree.freshToken, at: path), folder)
  t.expect(!FreshWorktrees.claim(original.worktree.freshToken, at: path), "the creator shares the same single use")
  t.expect(try checkout(branch, retry).worktree.freshToken == nil, "even a stale copy of the task cannot replay setup")

  // The saved launch preceded git. A manual checkout at exactly the expected branch and
  // path must remain usable by the task, including tasks migrated from timestamp-only state.
  let legacy = try JSONDecoder().decode(RambleTask.self, from: Data(
    #"{"key":"manual","branch":"manual","status":"launching","launchStarted":"2001-01-01T00:00:00Z"}"#.utf8))
  t.eq(legacy.worktreeLaunchID, nil)
  let malformed = try JSONDecoder().decode(RambleTask.self, from: Data(#"{"key":"k","worktreeLaunchID":1}"#.utf8))
  t.eq(malformed.worktreeLaunchID, nil)
  let manualPath = (path as NSString).deletingLastPathComponent + "/manual"
  try git(repo, ["worktree", "add", "-b", "manual", manualPath])
  let manual = try checkout("manual", other)
  t.expect(manual.reused && manual.worktree.freshToken == nil, "an interrupted launch ID alone proves nothing")

  // Replace a receipted checkout while Walrus is down, after another retry already read
  // the receipt. Both recovery and the later claim must check the original identity.
  let replaced = try checkout("replace", other).worktree
  let previouslyRead = try checkout("replace", other).worktree.freshToken
  t.expect(previouslyRead != nil)
  try git(repo, ["worktree", "remove", replaced.path])
  try git(repo, ["worktree", "add", replaced.path, "replace"])
  let replacement = try checkout("replace", other)
  t.expect(replacement.reused && replacement.worktree.freshToken == nil)
  t.eq(FreshWorktrees.claimedFolder(previouslyRead, at: replaced.path), nil)

  // A retry that actually creates a new checkout gets normal setup, even after an earlier
  // git failure. Abandoning it before the setup claim revokes live and recovered tokens.
  try git(repo, ["branch", "retry"])
  t.expect((try? checkout("retry", other)) == nil)
  try git(repo, ["branch", "-d", "retry"])
  let fresh = try checkout("retry", other)
  t.expect(!fresh.reused)
  let secondReader = try checkout("retry", other).worktree.freshToken
  let claimants = [fresh.worktree.freshToken, secondReader]
  let lock = NSLock()
  var claims = 0
  DispatchQueue.concurrentPerform(iterations: 8) { i in
    if FreshWorktrees.claim(claimants[i % claimants.count], at: fresh.worktree.path) {
      lock.withLock { claims += 1 }
    }
  }
  t.eq(claims, 1)
  t.eq(try checkout("retry", other).worktree.freshToken, nil)
  let abandoned = try checkout("abandon", other).worktree
  other.discard()
  t.eq(FreshWorktrees.claimedFolder(abandoned.freshToken, at: abandoned.path), nil)
  t.eq(try checkout("abandon", other).worktree.freshToken, nil)

  // A partial or unreadable receipt cannot be reconstructed from the live checkout.
  let damagedID = UUID()
  let damaged = FreshWorktrees.Recovery(launchID: damagedID, stateURL: stateURL)
  _ = try checkout("damaged", damaged)
  let records = stateURL.deletingLastPathComponent()
    .appendingPathComponent("ramble-worktree-receipts").appendingPathComponent(damagedID.uuidString)
  guard let record = try fm.contentsOfDirectory(at: records, includingPropertiesForKeys: nil).first else {
    return t.fail("missing creation receipt")
  }
  try Data("{".utf8).write(to: record)
  let reused = try checkout("damaged", damaged)
  t.expect(reused.reused && reused.worktree.freshToken == nil)

  // Storage unavailable at creation: the live creator can claim, but there is no
  // authority for a later retry even if private state becomes writable again.
  let obstruction = URL(fileURLWithPath: root).appendingPathComponent("regular-file")
  try Data().write(to: obstruction)
  let blocked = obstruction.appendingPathComponent("state.json")
  let unavailable = FreshWorktrees.Recovery(launchID: UUID(), stateURL: blocked)
  let volatile = try checkout("volatile", unavailable).worktree
  try fm.removeItem(at: obstruction)
  t.eq(try checkout("volatile", unavailable).worktree.freshToken, nil)
  t.expect(FreshWorktrees.claim(volatile.freshToken, at: volatile.path))
}

/// A failed or superseded index save must leave both git and any earlier creation receipt
/// alone. Repairing the index lets the same card retry the original checkout.
func rambleSavedLaunchTests(_ t: T) throws {
  let fm = FileManager.default
  let repo = makeRepo()
  let root = scratchDir("ramble-saved-launch")
  defer {
    try? fm.removeItem(atPath: repo)
    try? fm.removeItem(atPath: root)
  }
  try git(repo, ["commit", "--allow-empty", "-m", "initial"])
  let dir = URL(fileURLWithPath: root)
  let store = makeStore(in: dir)
  let project = Project(name: "Fixture", path: repo)
  var board = Ramble(projectID: project.id)
  let branch = "ramble/saved"
  let launchID = UUID()
  let receipt = FreshWorktrees.Recovery(launchID: launchID, stateURL: store.stateURL)
  var task = RambleTask(key: "k", title: "Task", prompt: "Work", agent: "claude", branch: branch, status: .launching)
  task.worktreeLaunchID = launchID
  func save(_ savedTask: RambleTask) {
    board.tasks = [savedTask]
    var state = AppState()
    state.projects = [project]
    state.rambles = [board]
    store.save(state)
  }
  func launch() throws -> (worktree: Git.NewWorktree, reused: Bool)? {
    try store.withSavedRambleLaunch(launchID, task: task.key, in: board.id, branch: branch, project: project) {
      Git.addOrReuseWorktree(from: repo, newBranch: branch, root: root, recovery: receipt)
    }?.get()
  }

  // A directory in place of state.json makes the real atomic write fail.
  try fm.createDirectory(at: store.stateURL, withIntermediateDirectories: false)
  save(task)
  t.expect(try launch() == nil)
  t.eq(try git(repo, ["branch", "--list", branch]), "")
  try fm.removeItem(at: store.stateURL)

  for change: (inout RambleTask) -> Void in [
    { $0.worktreeLaunchID = UUID() }, { $0.key = "other" }, { $0.branch = "other" }, { $0.status = .proposed },
  ] {
    var superseding = task
    change(&superseding)
    save(task)
    save(superseding)
    t.expect(try launch() == nil, "only the matching persisted launch may start git")
  }
  t.eq(try git(repo, ["branch", "--list", branch]), "")

  save(task)
  guard let created = try launch(), !created.reused else { return t.fail("verified launch should create its worktree") }
  try fm.removeItem(at: store.stateURL)
  try fm.createDirectory(at: store.stateURL, withIntermediateDirectories: false)
  save(task)
  t.expect(try launch() == nil)
  task.retryUnsavedLaunch(launchID, branch: branch)
  t.eq(task.status, .proposed)
  t.eq(task.worktreeLaunchID, launchID)
  t.eq(task.branch, branch)
  try fm.removeItem(at: store.stateURL)
  task.status = .launching
  save(task)
  guard let retry = try launch(), retry.reused else { return t.fail("repaired save should reuse the checkout") }
  guard let original = FreshWorktrees.Folder(created.worktree.path) else { return t.fail("missing original worktree") }
  t.eq(FreshWorktrees.claimedFolder(retry.worktree.freshToken, at: retry.worktree.path), original)
  t.expect(!FreshWorktrees.claim(created.worktree.freshToken, at: created.worktree.path))
}

/// The command runs in the thread's tmux session where the user can watch it, and leaves a
/// shell behind; its exit status comes back for the failure notice.
func worktreeSetupCommandTests(_ t: T) throws {
  t.eq(WorktreeSetup(copy: [".env"]).startCommand(session: "unused", cwd: "/tmp"), .none)
  guard Tmux.available else { return }
  let socket = "walrus-test-\(UUID().uuidString.prefix(8))"
  let tmux = Shell.which("tmux") ?? "tmux"
  let src = scratchDir("setup-cmd-src")
  let dst = scratchDir("setup-cmd-dst")
  let confDir = URL(fileURLWithPath: scratchDir("setup-cmd-tmux"))
  defer {
    let socketPath = Shell.run([tmux, "-L", socket, "display", "-p", "#{socket_path}"]).stdout
      .trimmingCharacters(in: .whitespacesAndNewlines)
    Shell.run([tmux, "-L", socket, "kill-server"])
    if !socketPath.isEmpty { try? FileManager.default.removeItem(atPath: socketPath) }
    try? FileManager.default.removeItem(atPath: src)
    try? FileManager.default.removeItem(atPath: dst)
    try? FileManager.default.removeItem(at: confDir)
  }
  write("SECRET=1\n", src + "/.env")
  guard let dstFolder = FreshWorktrees.Folder(dst) else { return t.fail("the worktree's identity") }

  // Whatever the user's shell is, tmux must not hand it the wrapper to parse: fish reads
  // quoting differently. A stand-in shell records how it is started; only the script's own
  // two uses of `$SHELL` (run the command, leave a shell) may show up, never a `-c` from tmux.
  let shellLog = src + "/shell.log"
  let fakeShell = src + "/fakesh"
  write("#!/bin/sh\nprintf '%s\\n' \"$1\" >> '\(shellLog)'\nexec /bin/zsh \"$@\"\n", fakeShell)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeShell)
  Shell.run([tmux, "-L", socket, "-f", "/dev/null", "new-session", "-d", "-s", "keepalive", "sleep", "600"])
  Shell.run([tmux, "-L", socket, "set-option", "-g", "default-shell", fakeShell])

  let session = Tmux.threadSessionName(UUID())
  // Quotes, a backslash and a trailing semicolon: all of it must reach the shell as typed.
  let setup = WorktreeSetup(copy: [".env"], command: #"pwd > where.txt; echo "it's-setup-\output"; printf '%s' 'a\b' > raw.txt; (exit 3);"#)
  let run = setup.run(from: src, to: dst, session: session, socket: socket, confDir: confDir)
  t.expect(
    FileManager.default.fileExists(atPath: confDir.appendingPathComponent("tmux.conf").path)
      && FileManager.default.fileExists(atPath: confDir.appendingPathComponent("tmux-copy-mode.conf").path),
    "tmux config written in confDir")
  t.eq(run.report.copied, [".env"])
  guard case .started(let first) = run.command else {
    t.fail("command started in a new session: \(run.command)")
    return
  }
  let (statusFile, window) = (first.statusFile, first.window)
  t.expect(!first.inBackground && first.session == session, "a new terminal's first window is in front")
  t.eq(WorktreeSetup.waitForExit(first, timeout: 30, socket: socket), .exited(3))
  t.expect(!FileManager.default.fileExists(atPath: statusFile), "status file cleaned up")
  // The shell reports the real path (/private/var/… for /var/…).
  t.expect(read(dst + "/where.txt")?.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(dst) == true, "runs in the worktree")
  t.eq(read(dst + "/raw.txt"), #"a\b"#)
  let shown = ComposerSnippet.cleanTerminal(Tmux.capture(session, socket: socket) ?? "")
  t.expect(shown.contains("Copied .env.") && shown.contains("it's-setup-") && shown.contains("exit status 3"),
    "the terminal shows the copy, the output and the status: \(shown)")
  t.expect(shown.contains("(exit 3);"), "the header shows the command whole: \(shown)")
  t.expect(Shell.run([tmux, "-L", socket, "has-session", "-t", "=" + session]).ok, "a shell stays behind")
  t.eq(read(shellLog), "-lic\n-l\n")
  t.eq(Tmux.argument("npm ci;"), #"npm ci\;"#)
  t.eq(Tmux.argument(#"a\;"#), #"a\\;"#)
  t.eq(Tmux.argument("a;b"), "a;b")

  // The terminal already exists (the user opened it first). Nothing is typed into its
  // shell, which may be anywhere by now: setup gets its own window, in the worktree.
  func panes() -> String {
    Shell.run([tmux, "-L", socket, "list-panes", "-s", "-t", "=" + session, "-F", "#{window_id}"]).stdout
  }
  let userWindow = panes().trimmingCharacters(in: .whitespacesAndNewlines)
  t.eq(userWindow, window)
  // The user's shell has moved to another folder and has half a command on its line.
  Shell.run([tmux, "-L", socket, "send-keys", "-t", "=" + session + ":", "-l", "cd / ; echo half-typed"])
  // Someone is looking at that terminal (a client is attached, as the app's pane is).
  let client = attach(tmux: tmux, socket: socket, session: session)
  defer { client?.terminate() }
  func attached() -> Bool {
    Shell.run([tmux, "-L", socket, "display", "-p", "-t", "=" + session + ":", "#{session_attached}"]).stdout
      .trimmingCharacters(in: .whitespacesAndNewlines) == "1"
  }
  let attaching = Date().addingTimeInterval(10)
  while !attached(), Date() < attaching { Thread.sleep(forTimeInterval: 0.1) }
  t.expect(attached(), "a client attached to the thread's terminal")
  func activeWindow() -> String {
    Shell.run([tmux, "-L", socket, "display", "-p", "-t", "=" + session + ":", "#{window_id}"]).stdout
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
  let second = WorktreeSetup(command: "pwd > second.txt; touch second-marker").startCommand(
    session: session, cwd: dst, socket: socket, confDir: confDir)
  guard case .started(let secondRun) = second else { return t.fail("second window started: \(second)") }
  let (secondFile, secondWindow) = (secondRun.statusFile, secondRun.window)
  t.expect(secondWindow != userWindow && panes().contains(secondWindow), "its own window: \(panes())")
  // They are not switched away mid-keystroke: the new window stays behind theirs.
  t.expect(secondRun.inBackground && activeWindow() == userWindow, "created behind the user's window: \(activeWindow())")
  t.eq(WorktreeSetup.waitForExit(secondRun, timeout: 30, socket: socket), .exited(0))
  t.expect(read(dst + "/second.txt")?.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(dst) == true,
    "runs in the worktree, not where the user's shell went")
  t.eq(activeWindow(), userWindow)
  let userPane = Shell.run([tmux, "-L", socket, "capture-pane", "-p", "-J", "-t", userWindow]).stdout
  // (Their prompt may wrap the line.)
  t.expect(userPane.filter { !$0.isNewline }.contains("half-typed") && !userPane.contains("second-marker"), "the user's line is untouched: \(userPane)")
  // It ends as a shell of its own; leaving that returns to the user's window.
  let setupPane = Shell.run([tmux, "-L", socket, "capture-pane", "-p", "-J", "-t", secondWindow]).stdout
  t.expect(setupPane.contains("second-marker") && setupPane.contains("exit status 0") && setupPane.contains("Ctrl-D"),
    "the setup window shows the run and how to leave: \(setupPane)")
  // A window is only ever touched as one of its own session's: the id alone could be
  // another thread's window after the tmux server restarted.
  t.expect(Tmux.hasWindow(secondWindow, in: session, socket: socket) && !Tmux.hasWindow(secondWindow, in: "keepalive", socket: socket), "known by session and id")
  Tmux.killWindow(secondWindow, in: "keepalive", socket: socket)
  t.expect(Tmux.hasWindow(secondWindow, in: session, socket: socket), "not killed through another session")
  var stranger = secondRun
  stranger.session = "keepalive"
  stranger.statusFile += ".other"
  t.eq(WorktreeSetup.waitForExit(stranger, timeout: 10, socket: socket), .windowClosed)
  Tmux.killWindow(secondWindow, in: session, socket: socket)
  t.expect(!Tmux.hasWindow(secondWindow, in: session, socket: socket) && Tmux.hasWindow(userWindow, in: session, socket: socket), "the user's window stays")

  // With the terminal open in tmux but nobody attached, there is no one to interrupt: the
  // setup window comes to the front for whoever opens the terminal next.
  client?.terminate()
  let detaching = Date().addingTimeInterval(10)
  while attached(), Date() < detaching { Thread.sleep(forTimeInterval: 0.1) }
  let third = WorktreeSetup(command: "true").startCommand(session: session, cwd: dst, socket: socket, confDir: confDir)
  guard case .started(let thirdRun) = third else { return t.fail("third window started: \(third)") }
  t.expect(!thirdRun.inBackground && activeWindow() == thirdRun.window, "in front when unattended: \(activeWindow())")
  t.eq(WorktreeSetup.waitForExit(thirdRun, timeout: 30, socket: socket), .exited(0))

  // A window that goes away ends the wait.
  let gone = WorktreeSetup(command: "sleep 60").startCommand(session: "t-gone", cwd: dst, socket: socket, confDir: confDir)
  guard case .started(let goneRun) = gone else { return t.fail("second session started: \(gone)") }
  let goneFile = goneRun.statusFile
  Shell.run([tmux, "-L", socket, "kill-session", "-t", "=t-gone"])
  t.eq(WorktreeSetup.waitForExit(goneRun, timeout: 10, socket: socket), .windowClosed)
  t.expect(!FileManager.default.fileExists(atPath: goneFile), "and no status file left")

  // A command that outlives its waiter: the wait says so, and when the command does end it
  // has no status file to leave behind.
  let slow = WorktreeSetup(command: "sleep 2; touch slow-done").startCommand(
    session: "t-slow", cwd: dst, socket: socket, confDir: confDir)
  guard case .started(let slowRun) = slow else { return t.fail("slow session started: \(slow)") }
  t.expect(FileManager.default.fileExists(atPath: slowRun.statusFile), "the status file exists from the start")
  t.eq(WorktreeSetup.waitForExit(slowRun, timeout: 0.5, socket: socket), .timedOut)
  let slowEnd = Date().addingTimeInterval(20)
  while !FileManager.default.fileExists(atPath: dst + "/slow-done"), Date() < slowEnd { Thread.sleep(forTimeInterval: 0.1) }
  Thread.sleep(forTimeInterval: 0.5)
  t.expect(FileManager.default.fileExists(atPath: dst + "/slow-done") && !FileManager.default.fileExists(atPath: slowRun.statusFile),
    "a late finish writes no status file")
  // The tracked run reports it as a failure worth a notice.
  let late = UUID()
  let lateReports = Reported()
  WorktreeSetupRuns.commandTimeout = 0.5
  WorktreeSetupRuns.start(
    thread: late, setup: WorktreeSetup(command: "sleep 3"), from: src, to: dst, folder: dstFolder,
    session: Tmux.threadSessionName(late), socket: socket, confDir: confDir
  ) { lateReports.add($0) }
  let lateEnd = Date().addingTimeInterval(20)
  while WorktreeSetupRuns.isRunning(late) || lateReports.updates.isEmpty, Date() < lateEnd { Thread.sleep(forTimeInterval: 0.1) }
  WorktreeSetupRuns.commandTimeout = 3600
  t.expect(lateReports.updates.count == 1 && lateReports.updates.first?.isFailure == true
    && lateReports.lines.first?.contains("still running") == true, "a timeout is reported: \(lateReports.lines)")

  // Deleting the thread: its setup is cancelled and has ended before the terminal sweep,
  // and takes the window it made with it. Nothing is reported for it.
  let doomed = UUID()
  let doomedSession = Tmux.threadSessionName(doomed)
  let reported = Reported()
  WorktreeSetupRuns.start(
    thread: doomed, setup: WorktreeSetup(command: "sleep 60; exit 4"), from: src, to: dst, folder: dstFolder,
    session: doomedSession, socket: socket, confDir: confDir
  ) { reported.add($0) }
  let up = Date().addingTimeInterval(10)
  while !Shell.run([tmux, "-L", socket, "has-session", "-t", "=" + doomedSession]).ok, Date() < up { Thread.sleep(forTimeInterval: 0.1) }
  t.expect(WorktreeSetupRuns.isRunning(doomed), "tracked while it runs")
  let waited = DispatchSemaphore(value: 0)
  Task.detached {
    await WorktreeSetupRuns.cancelAndWait([doomed])
    waited.signal()
  }
  t.expect(waited.wait(timeout: .now() + 10) == .success, "the wait ends promptly")
  t.expect(!WorktreeSetupRuns.isRunning(doomed), "and the setup has ended")
  t.expect(!Shell.run([tmux, "-L", socket, "has-session", "-t", "=" + doomedSession]).ok, "its terminal is gone")
  t.eq(reported.lines, [])

  // A setup that runs to the end reports a failing command once, and leaves nothing tracked.
  let failing = UUID()
  WorktreeSetupRuns.start(
    thread: failing, setup: WorktreeSetup(copy: ["../nope"], command: "exit 5"), from: src, to: dst, folder: dstFolder,
    session: Tmux.threadSessionName(failing), socket: socket, confDir: confDir
  ) { reported.add($0) }
  let ended = Date().addingTimeInterval(20)
  while WorktreeSetupRuns.isRunning(failing), Date() < ended { Thread.sleep(forTimeInterval: 0.1) }
  t.expect(!WorktreeSetupRuns.isRunning(failing), "finished")
  t.expect(reported.lines.count == 2 && reported.lines.first?.hasPrefix("../nope:") == true
    && reported.lines.last?.contains("status 5") == true, "copy problems, then the command's: \(reported.lines)")
  // The terminal was open and attended: the user is told where the command went.
  let busy = UUID()
  let busySession = Tmux.threadSessionName(busy)
  Shell.run([tmux, "-L", socket, "new-session", "-d", "-s", busySession, "sleep", "600"])
  let watcher = attach(tmux: tmux, socket: socket, session: busySession)
  defer { watcher?.terminate() }
  let watching = Date().addingTimeInterval(10)
  while Shell.run([tmux, "-L", socket, "display", "-p", "-t", "=" + busySession + ":", "#{session_attached}"]).stdout
    .trimmingCharacters(in: .whitespacesAndNewlines) != "1", Date() < watching { Thread.sleep(forTimeInterval: 0.1) }
  let notices = Reported()
  WorktreeSetupRuns.start(
    thread: busy, setup: WorktreeSetup(command: "true"), from: src, to: dst, folder: dstFolder, session: busySession,
    socket: socket, confDir: confDir
  ) { notices.add($0) }
  let noticed = Date().addingTimeInterval(20)
  while WorktreeSetupRuns.isRunning(busy), Date() < noticed { Thread.sleep(forTimeInterval: 0.1) }
  t.expect(notices.updates.count == 1 && notices.updates.first?.isFailure == false
    && notices.lines.first?.contains("second tmux window") == true, "a notice says where it runs: \(notices.lines)")

  // The worktree was moved after its claim and its old path now leads to another folder:
  // nothing is copied there, and the command never runs in it.
  let fm = FileManager.default
  let other = scratchDir("setup-cmd-other")
  let claimed = scratchDir("setup-cmd-claimed")
  defer { for path in [other, claimed, claimed + "-moved"] { try? fm.removeItem(atPath: path) } }
  guard let claimedFolder = FreshWorktrees.Folder(claimed) else { return t.fail("the claimed folder's identity") }
  try fm.moveItem(atPath: claimed, toPath: claimed + "-moved")
  try fm.createSymbolicLink(atPath: claimed, withDestinationPath: other)
  let swapped = WorktreeSetup(copy: [".env"], command: "touch ran.txt").run(
    from: src, to: claimed, folder: claimedFolder, session: Tmux.threadSessionName(UUID()), socket: socket,
    confDir: confDir)
  t.expect(swapped.report.folderReplaced && swapped.report.copied.isEmpty, "\(swapped.report)")
  t.eq(swapped.command, .none)
  t.expect(!fm.fileExists(atPath: other + "/.env") && !fm.fileExists(atPath: other + "/ran.txt"))
  let bare = WorktreeSetup(command: "touch ran.txt").run(
    from: src, to: claimed, folder: claimedFolder, session: Tmux.threadSessionName(UUID()), socket: socket,
    confDir: confDir)
  t.expect(bare.report.folderReplaced && bare.command == .none, "with nothing to copy too: \(bare)")
  // A link back to the folder that was claimed still leads to the worktree, which is set up.
  try fm.removeItem(atPath: claimed)
  try fm.createSymbolicLink(atPath: claimed, withDestinationPath: claimed + "-moved")
  t.eq(WorktreeSetup(copy: [".env"]).apply(from: src, to: claimed, folder: claimedFolder).copied, [".env"])
  // The wrapper checks for itself, after tmux has resolved the path again.
  let wrapped = WorktreeSetup(command: "touch ran.txt").startCommand(
    session: Tmux.threadSessionName(UUID()), cwd: other, folder: claimedFolder, socket: socket, confDir: confDir)
  guard case .started(let wrongRun) = wrapped else { return t.fail("wrapper started: \(wrapped)") }
  t.eq(WorktreeSetup.waitForExit(wrongRun, timeout: 20, socket: socket), .folderReplaced)
  t.expect(!fm.fileExists(atPath: other + "/ran.txt"), "the command didn't run in the other folder")
  // That window closes the moment it has written its answer. Whenever the wait looks, the
  // answer counts, not the closed window: start waiting at different points around the end.
  var answers: [WorktreeSetup.Exit] = []
  for step in 0..<24 {
    let quick = WorktreeSetup(command: "true").startCommand(
      session: Tmux.threadSessionName(UUID()), cwd: other, folder: claimedFolder, socket: socket, confDir: confDir)
    guard case .started(let run) = quick else { return t.fail("wrapper started: \(quick)") }
    Thread.sleep(forTimeInterval: Double(step) * 0.0015)
    answers.append(WorktreeSetup.waitForExit(run, timeout: 20, socket: socket))
  }
  t.expect(answers.allSatisfy { $0 == .folderReplaced }, "every answer is read: \(answers)")
  let rightStart = WorktreeSetup(command: "touch ran.txt").startCommand(
    session: Tmux.threadSessionName(UUID()), cwd: claimed, folder: claimedFolder, socket: socket, confDir: confDir)
  guard case .started(let rightRun) = rightStart else { return t.fail("wrapper started: \(rightStart)") }
  t.eq(WorktreeSetup.waitForExit(rightRun, timeout: 20, socket: socket), .exited(0))
  t.expect(fm.fileExists(atPath: claimed + "-moved/ran.txt"), "and does in the claimed one")
  let replacedRun = UUID()
  let replacedReports = Reported()
  WorktreeSetupRuns.start(
    thread: replacedRun, setup: WorktreeSetup(command: "true"), from: src, to: other, folder: claimedFolder,
    session: Tmux.threadSessionName(replacedRun), socket: socket, confDir: confDir
  ) { replacedReports.add($0) }
  let replacedEnd = Date().addingTimeInterval(20)
  while WorktreeSetupRuns.isRunning(replacedRun), Date() < replacedEnd { Thread.sleep(forTimeInterval: 0.1) }
  t.expect(replacedReports.lines.first?.contains("moved or replaced") == true, "reported: \(replacedReports.lines)")

  let left = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
  for file in [statusFile, secondFile, goneFile, slowRun.statusFile, thirdRun.statusFile] {
    t.expect(!left.contains((file as NSString).lastPathComponent), "no status file left behind")
  }

  t.expect(Tmux.capture("no-such-session", socket: socket) == nil, "capturing a missing session is nil")
}

private final class Reported: @unchecked Sendable {
  private let lock = NSLock()
  private var all: [WorktreeSetupRuns.Update] = []
  var updates: [WorktreeSetupRuns.Update] { lock.withLock { all } }
  var lines: [String] { updates.flatMap(\.lines) }
  func add(_ update: WorktreeSetupRuns.Update) { lock.withLock { all.append(update) } }
}

/// A tmux client attached to `session` on a pseudo-terminal, as the app's terminal pane is.
private func attach(tmux: String, socket: String, session: String) -> Process? {
  var primary: Int32 = 0
  var replica: Int32 = 0
  var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
  guard openpty(&primary, &replica, nil, nil, &size) == 0 else { return nil }
  let p = Process()
  p.executableURL = URL(fileURLWithPath: tmux)
  p.arguments = ["-L", socket, "attach-session", "-t", "=" + session]
  var env = ProcessInfo.processInfo.environment
  env["TERM"] = "xterm-256color"
  env["TMUX"] = nil
  p.environment = env
  let tty = FileHandle(fileDescriptor: replica, closeOnDealloc: true)
  p.standardInput = tty
  p.standardOutput = tty
  p.standardError = tty
  // Kept open for the client's lifetime; its output is never read (a few screens at most).
  let keep = FileHandle(fileDescriptor: primary, closeOnDealloc: true)
  p.terminationHandler = { _ in try? keep.close() }
  do { try p.run() } catch { return nil }
  return p
}

/// What the user sends to the composer from a terminal or the browser console.
func composerSnippetTests(_ t: T) throws {
  let esc = "\u{1B}"
  let raw = "\n\(esc)[1;32m$ swift build\(esc)[0m   \n\(esc)]0;title\u{07}error: \(esc)[31mboom\(esc)[m\u{07}\r\n  at line 3\t\n\n\n   \n"
  t.eq(ComposerSnippet.cleanTerminal(raw), "$ swift build\nerror: boom\n  at line 3")
  t.eq(ComposerSnippet.stripANSI("\(esc)]8;;https://example.com\(esc)\\link\(esc)]8;;\(esc)\\ \(esc)(Bx\u{08}"), "link x")

  let many = (1...500).map { "line \($0)" }.joined(separator: "\n") + "\n\n"
  let tail = ComposerSnippet.cleanTerminal(many, maxLines: 200)
  t.eq(tail.split(separator: "\n").count, 200)
  t.expect(tail.hasPrefix("line 301\n") && tail.hasSuffix("line 500"), "keeps the newest lines")

  let capped = ComposerSnippet.cleanTerminal(many, maxLines: 500, maxBytes: 100)
  t.expect(capped.utf8.count <= 100 && capped.hasPrefix("… (earlier output trimmed)\n") && capped.hasSuffix("line 500"), "byte cap trims from the top, marker included: \(capped)")
  let one = ComposerSnippet.cleanTerminal(String(repeating: "x", count: 5_000), maxBytes: 400)
  t.expect(one.utf8.count == 400 && one.hasSuffix("xxx"), "a single huge line is cut too")
  // The caps are bytes, not characters: four-byte emoji, and one character made of many.
  let emoji = ComposerSnippet.cleanTerminal(String(repeating: "🦭", count: 5_000), maxBytes: 400)
  t.expect(emoji.utf8.count <= 400 && emoji.utf8.count > 390 && emoji.hasSuffix("🦭"), "cut by bytes: \(emoji.utf8.count)")
  let family = "👨‍👩‍👧‍👦"
  let families = ComposerSnippet.cleanTerminal(String(repeating: family, count: 400), maxBytes: 400)
  t.expect(families.utf8.count <= 400 && families.hasSuffix(family), "on a character boundary: \(families.utf8.count)")
  t.expect(ComposerSnippet.cleanTerminal(String(repeating: "é", count: 200), maxBytes: 400) == String(repeating: "é", count: 200), "exactly the cap is untouched")
  let mixed = (1...300).map { "ligne \($0) é🦭" }.joined(separator: "\n")
  t.expect(ComposerSnippet.cleanTerminal(mixed, maxLines: 500, maxBytes: 1_000).utf8.count <= 1_000, "many lines within the cap")
  // However small the cap, marker and all.
  for cap in [0, 1, 8, 27, 28, 29, 30, 40, 100] {
    for sample in [many, String(repeating: "x", count: 500), String(repeating: "🦭", count: 200), mixed] {
      let cut = ComposerSnippet.cleanTerminal(sample, maxLines: 500, maxBytes: cap)
      t.expect(cut.utf8.count <= cap, "never over \(cap) bytes: \(cut.utf8.count)")
    }
  }
  t.eq(ComposerSnippet.cleanTerminal(String(repeating: "x", count: 500), maxBytes: 8), "xxxxxxxx")
  t.eq(String(ComposerSnippet.prefix("a🦭b", maxBytes: 4)), "a")
  t.eq(String(ComposerSnippet.prefix("a🦭b", maxBytes: 5)), "a🦭")
  t.eq(String(ComposerSnippet.suffix("a🦭b", maxBytes: 4)), "b")
  t.eq(String(ComposerSnippet.suffix("a🦭b", maxBytes: 0)), "")
  t.eq(String(ComposerSnippet.prefix(family + "x", maxBytes: 8)), "")

  t.expect(ComposerSnippet.terminal(" \n\n") == nil, "nothing to send from an empty terminal")
  t.eq(ComposerSnippet.terminal("a\nb\n", name: "Terminal 2"), "Terminal 2 output (last 2 lines):\n```\na\nb\n```\n\n")
  // Output containing a fence can't close the block.
  t.eq(ComposerSnippet.fenced("x\n````\ny", title: "T:"), "T:\n`````\nx\n````\ny\n`````\n\n")

  t.expect(ComposerSnippet.consoleErrors([], url: "http://localhost:3000/") == nil, "no errors, no snippet")
  t.expect(ComposerSnippet.consoleErrors(["  "], url: nil) == nil, "blank errors don't count")
  t.eq(ComposerSnippet.consoleErrors(["TypeError: x is undefined\n  at app.js:3"], url: "http://localhost:3000/a"),
    "1 browser console error from the page at http://localhost:3000/a:\n```\nTypeError: x is undefined\n  at app.js:3\n```\n\n")
  let flood = (1...30).map { "error \($0)" } + [String(repeating: "y", count: 5_000)]
  let text = ComposerSnippet.consoleErrors(flood, url: nil) ?? ""
  t.expect(text.hasPrefix("31 browser console errors from the page:\n```\n… (11 earlier errors not shown)\nerror 12\n"), "keeps the newest: \(text.prefix(120))")
  t.expect(text.utf8.count < 2_000 && text.contains("… (cut)"), "long errors are cut")
  let wide = ComposerSnippet.consoleErrors([String(repeating: "🦭", count: 500), String(repeating: "é", count: 500)], url: nil) ?? ""
  let rows = wide.split(separator: "\n")
  t.expect(rows.count == 5 && rows[2].utf8.count <= ComposerSnippet.consoleErrorBytes && rows[2].hasSuffix("🦭 … (cut)"),
    "500 emoji are 2,000 bytes and are cut to the cap: \(rows.count > 2 ? rows[2].utf8.count : -1)")
  t.eq(String(rows[3]), String(repeating: "é", count: 500))
}

@MainActor
private final class SetupNoticeHost: SubagentHost {
  var config: WalrusConfig
  var threads: [UUID: ThreadInfo] = [:]
  var sessions: [UUID: ThreadSession] = [:]
  var projectPath: String
  var setup: WorktreeSetup
  var notices: [WorktreeSetupNotice] = []

  init(config: WalrusConfig, projectPath: String, setup: WorktreeSetup) {
    self.config = config
    self.projectPath = projectPath
    self.setup = setup
  }

  func threadInfo(for id: UUID) -> ThreadInfo? { threads[id] }
  func childThreads(of parentID: UUID) -> [ThreadInfo] { threads.values.filter { $0.parentThreadID == parentID } }
  func allThreads() -> [ThreadInfo] { Array(threads.values) }
  func projectPaths() -> [String] { [projectPath] }
  func worktreeSetup(forProject id: UUID) -> (setup: WorktreeSetup, source: String)? { (setup, projectPath) }
  func reportWorktreeSetup(_ notice: WorktreeSetupNotice) { notices.append(notice) }

  func createSubagentThread(
    parent: ThreadInfo, agent: String, title: String, role: String?, cwd: String,
    branch: String?, isWorktree: Bool, worktreePath: String?, worktreeBaseSHA: String?,
    worktreeBaselineSHA: String?, model: String?, mode: String?, settings: [String: String]?
  ) -> ThreadInfo {
    let child = ThreadInfo(
      projectID: parent.projectID, agent: agent, title: title, cwd: cwd, branch: branch,
      isWorktree: isWorktree, worktreePath: worktreePath, worktreeBaseSHA: worktreeBaseSHA,
      worktreeBaselineSHA: worktreeBaselineSHA, parentThreadID: parent.id,
      subagentDepth: (parent.subagentDepth ?? 0) + 1, subagentRole: role)
    threads[child.id] = child
    return child
  }

  func sessionForSubagent(_ thread: ThreadInfo) -> ThreadSession {
    if let s = sessions[thread.id] { return s }
    let s = ThreadSession(thread: thread, spec: config.agent(thread.agent)!)
    sessions[thread.id] = s
    return s
  }

  func existingSession(_ id: UUID) -> ThreadSession? { sessions[id] }
}

/// Subagent worktree setup failures and fork-PR skips surface through `SubagentHost`
/// directly and across the session-host socket (gated on `worktreeSetupNotices`).
private func subagentWorktreeSetupNoticeTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    let repo = makeRepo()
    let wtRoot = scratchDir("subagent-setup-wt")
    defer {
      try? FileManager.default.removeItem(atPath: repo)
      try? FileManager.default.removeItem(atPath: wtRoot)
    }
    try "x\n".write(toFile: repo + "/a.txt", atomically: true, encoding: .utf8)
    try git(repo, ["add", "-A"])
    try git(repo, ["commit", "-q", "-m", "init"])

    let childPID = rig.dir.appendingPathComponent("child.pid").path
    let childSpec = AgentSpec(id: "child", name: "Child", command: [rig.python, rig.script.path, childPID])
    var config = WalrusConfig()
    config.agents = [childSpec]
    config.subagentsEnabled = true
    config.worktreeRoot = wtRoot

    // 1. Direct SubagentCoordinator path (in-process GUI).
    let projectID = UUID()
    let parent = ThreadInfo(projectID: projectID, agent: "child", title: "Owner", cwd: repo)
    let forkParent = ThreadInfo(projectID: projectID, agent: "child", title: "Fork PR", cwd: repo)
    var setup = WorktreeSetup(copy: ["../nope"])
    setup.withhold(forkParent.id)

    let host = SetupNoticeHost(config: config, projectPath: repo, setup: setup)
    host.threads[parent.id] = parent
    host.threads[forkParent.id] = forkParent
    let directSock = "/tmp/walrus-setup-direct-\(UUID()).sock"
    let directBridge = SubagentBridgeServer(
      socketPath: directSock, keyFileURL: rig.dir.appendingPathComponent("direct.key"))
    let coord = SubagentCoordinator(
      bridge: directBridge, catalogURL: nil,
      stagingBaseDir: rig.dir.appendingPathComponent("bridge-sessions"))
    coord.installedCheck = { _ in true }
    coord.host = host
    try directBridge.start()
    defer {
      for s in host.sessions.values { s.shutdown() }
      directBridge.stop()
    }
    directBridge.register(threadID: parent.id, depth: 0)
    directBridge.register(threadID: forkParent.id, depth: 0)

    @MainActor func spawnVia(_ bridge: SubagentBridgeServer, from caller: UUID, title: String) -> Bool {
      let client = SubagentBridgeClient(socketPath: bridge.socketPath, token: bridge.token(for: caller))
      defer { client.close() }
      var done = false
      var ok = false
      Task {
        let reply = try? await client.request("bridge/call", params: [
          "tool": "spawn_agent",
          "arguments": [
            "agent": "child", "title": .string(title), "prompt": "hi", "workspace": "worktree", "wait": false,
          ],
        ])
        ok = reply != nil
        done = true
      }
      return rig.wait(10) { done } && ok
    }

    t.expect(spawnVia(directBridge, from: parent.id, title: "FailChild"), "direct spawn with bad copy")
    t.expect(rig.wait(10) { host.notices.contains { $0.isFailure && $0.thread.parentThreadID == parent.id } },
      "direct subagent copy failure reported: \(host.notices)")
    let directFailure = host.notices.first { $0.isFailure && $0.thread.parentThreadID == parent.id }
    t.expect(directFailure?.lines?.first?.contains("../nope") == true)

    t.expect(spawnVia(directBridge, from: forkParent.id, title: "ForkChild"), "direct spawn from fork PR")
    t.expect(rig.wait(10) { host.notices.contains { $0.isForkSkip && $0.thread.parentThreadID == forkParent.id } },
      "direct subagent fork skip reported: \(host.notices)")

    // 2. Hosted SessionHost + SessionHostClient path, with new and legacy window features.
    let helper = Bundle.main.executableURL!
    let store = Store(
      stateURL: rig.dir.appendingPathComponent("state.json"),
      threadsDir: rig.dir.appendingPathComponent("threads"))
    let handoffs = rig.dir.appendingPathComponent("handoffs")
    let hostBridge = "/tmp/walrus-setup-host-\(UUID()).sock"
    var project = Project(id: projectID, name: "SetupRepo", path: repo)
    project.worktreeSetup = setup
    store.seed(project, [parent, forkParent])
    store.flush()

    var mirrors: [UUID: ThreadSession] = [:]
    var hostedNotices: [WorktreeSetupNotice] = []
    @MainActor func connectHost(windowFeatures: [String]? = nil) throws -> SessionHostClient {
      let c = try SessionHostClient(
        helper: helper, store: store, handoffs: handoffs, bridgePath: hostBridge,
        guiBuild: "1", windowFeatures: windowFeatures)
      c.sessionForDelivery = { [weak c] info in
        if let s = mirrors[info.id] { return s }
        guard let c, let spec = config.agent(info.agent) else { return nil }
        let s = c.session(info, spec: spec, cached: [])
        mirrors[info.id] = s
        return s
      }
      c.onWorktreeSetupNotice = { hostedNotices.append($0) }
      try c.start()
      try c.configure(config, projects: [project])
      c.startDrain()
      return c
    }

    let keys = SubagentBridgeServer(
      socketPath: hostBridge, keyFileURL: rig.dir.appendingPathComponent("bridge.key"))
    let hosted = try connectHost()
    defer { try? hosted.quit() }
    t.expect(spawnVia(keys, from: parent.id, title: "HostedFail"), "hosted spawn with bad copy")
    t.expect(rig.wait(10) { hostedNotices.contains { $0.isFailure && $0.thread.parentThreadID == parent.id } },
      "hosted subagent setup failure delivered: \(hostedNotices)")
    t.expect(spawnVia(keys, from: forkParent.id, title: "HostedFork"), "hosted spawn from fork PR")
    t.expect(rig.wait(10) { hostedNotices.contains { $0.isForkSkip && $0.thread.parentThreadID == forkParent.id } },
      "hosted subagent fork skip delivered: \(hostedNotices)")
    try hosted.quit()

    // Older window without `worktreeSetupNotices` receives no setupNotices and keeps decoding.
    mirrors.removeAll()
    hostedNotices.removeAll()
    let legacy = try connectHost(windowFeatures: [])
    defer { try? legacy.quit() }
    let beforeMirrors = mirrors.count
    t.expect(spawnVia(keys, from: forkParent.id, title: "LegacyFork"), "hosted spawn for legacy window")
    t.expect(rig.wait(10) { mirrors.count > beforeMirrors }, "legacy window still receives the subagent delivery")
    legacy.settle()
    t.expect(hostedNotices.isEmpty, "older window without feature receives no setupNotices")
    try legacy.quit()
  }
}
