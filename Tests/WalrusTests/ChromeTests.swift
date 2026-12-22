import CoreGraphics
import Foundation
import WalrusCore

func chromeTests(_ t: T) throws {
  // Wide window: full-size search centered over the content column, title gets the rest.
  let wide = TopBarLayout.compute(width: 1440, contentStart: 260, trailingWidth: 200)
  t.eq(wide.searchWidth, 340)
  t.eq(wide.searchCenterX, 260 + (1440 - 200 - 260) / 2)
  t.eq(wide.leadingMaxWidth, wide.searchCenterX - 170 - 12 - 260)
  t.expect(wide.leadingMaxWidth >= 220)

  // Medium: search slides right and shrinks; the title keeps exactly minLeading.
  let mid = TopBarLayout.compute(width: 1000, contentStart: 260, trailingWidth: 200)
  t.eq(mid.searchWidth, 296)
  t.eq(mid.leadingMaxWidth, 220)
  // The field never overlaps the trailing cluster.
  t.expect(mid.searchCenterX + (mid.searchWidth ?? 0) / 2 <= 1000 - 200)

  // Narrow: field collapses, title gets the whole content column.
  let narrow = TopBarLayout.compute(width: 880, contentStart: 260, trailingWidth: 200)
  t.eq(narrow.searchWidth, nil)
  t.eq(narrow.leadingMaxWidth, 880 - 200 - 260 - 12)

  // Degenerate widths don't go negative.
  let tiny = TopBarLayout.compute(width: 100, contentStart: 260, trailingWidth: 200)
  t.eq(tiny.searchWidth, nil)
  t.eq(tiny.leadingMaxWidth, 0)

  // Git summary
  var s = GitStatus()
  s.branch = "feat/x"
  s.upstream = "origin/feat/x"
  s.ahead = 2
  s.behind = 1
  s.files = [
    GitFileChange(path: "a", area: .staged, status: "M"),
    GitFileChange(path: "a", area: .unstaged, status: "M"),
    GitFileChange(path: "b", area: .unstaged, status: "M"),
    GitFileChange(path: "c", area: .untracked, status: "?"),
  ]
  let g = GitSyncSummary(s)
  t.eq(g.changed, 3)
  t.eq(g.staged, 1)
  t.eq(g.unstaged, 2)
  t.eq(g.untracked, 1)
  t.eq(g.syncLabel, "↑2 ↓1")
  t.expect(g.canPush && g.canPull && g.canCommit)

  var clean = GitStatus()
  clean.branch = "main"
  clean.upstream = "origin/main"
  let c = GitSyncSummary(clean)
  t.eq(c.syncLabel, "")
  t.expect(!c.canPush && !c.canPull && !c.canCommit)

  var unpublished = GitStatus()
  unpublished.branch = "new"
  let u = GitSyncSummary(unpublished)
  t.eq(u.syncLabel, "unpublished")
  t.expect(u.canPush && !u.canPull)

  var detached = GitStatus()
  detached.head = "abc1234"
  let d = GitSyncSummary(detached)
  t.eq(d.syncLabel, "detached")
  t.eq(d.branch, "(abc1234)")
  t.expect(!d.canPush && !d.canPull)

  t.eq(GitSyncSummary.badge(0), "")
  t.eq(GitSyncSummary.badge(7), "7")
  t.eq(GitSyncSummary.badge(120), "99+")

  // Font stepping clamps to range and snaps to whole points.
  t.eq(FontSizeStep.next(13, up: true), 14)
  t.eq(FontSizeStep.next(13.4, up: false), 12)
  t.eq(FontSizeStep.next(20, up: true), 20)
  t.eq(FontSizeStep.next(10, up: false), 10)
}

/// Pull/fetch against a local bare remote.
func chromeGitSyncTests(_ t: T) throws {
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent("walrus-sync-\(UUID().uuidString)")
    .resolvingSymlinksInPath()
  try fm.createDirectory(at: base, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: base) }
  let remote = base.appendingPathComponent("remote.git").path
  let a = base.appendingPathComponent("a").path
  let b = base.appendingPathComponent("b").path
  func git(_ cwd: String, _ args: [String]) { Shell.run(["git", "-C", cwd] + args) }
  func config(_ dir: String) {
    git(dir, ["config", "user.email", "t@example.com"])
    git(dir, ["config", "user.name", "T"])
    git(dir, ["config", "commit.gpgsign", "false"])
  }
  Shell.run(["git", "init", "-q", "--bare", "-b", "main", remote])
  Shell.run(["git", "clone", "-q", remote, a])
  config(a)
  try "one\n".write(toFile: a + "/f.txt", atomically: true, encoding: .utf8)
  git(a, ["add", "."])
  git(a, ["commit", "-q", "-m", "one"])
  git(a, ["push", "-q", "-u", "origin", "HEAD:main"])
  Shell.run(["git", "clone", "-q", remote, b])
  config(b)

  // a gets ahead, pushes; b fetches → behind 1 → pull fast-forwards.
  try "two\n".write(toFile: a + "/f.txt", atomically: true, encoding: .utf8)
  git(a, ["commit", "-q", "-am", "two"])
  if case .failure(let e) = Git.push(a) { t.fail("push failed: \(e.message)") }

  t.expect((try? Git.fetch(b).get()) != nil)
  let before = GitSyncSummary(Git.status(b) ?? GitStatus())
  t.eq(before.behind, 1)
  t.expect(before.canPull)
  switch Git.pull(b) {
  case .success: break
  case .failure(let e): t.fail("pull failed: \(e.message)")
  }
  t.eq(try String(contentsOfFile: b + "/f.txt", encoding: .utf8), "two\n")
  t.eq(GitSyncSummary(Git.status(b) ?? GitStatus()).behind, 0)

  // No upstream → pull fails cleanly.
  git(b, ["checkout", "-q", "-b", "local-only"])
  if case .success = Git.pull(b) { t.fail("pull without upstream should fail") }
}

/// Sidebar ages: short, never negative, and steady at each boundary.
func compactAgeTests(_ t: T) throws {
  let now = Date(timeIntervalSince1970: 1_000_000_000)
  let minute = 60.0, hour = 3600.0, day = 86_400.0
  let cases: [(Double, String)] = [
    (-30, "now"), (0, "now"), (59, "now"), (minute, "1m"), (59 * minute + 59, "59m"), (hour, "1h"),
    (day - 1, "23h"), (day, "1d"), (14 * day - 1, "13d"), (14 * day, "2w"), (364 * day, "52w"), (365 * day, "1y"),
  ]
  for (age, text) in cases { t.eq(CompactAge.text(since: now.addingTimeInterval(-age), now: now), text) }
}
