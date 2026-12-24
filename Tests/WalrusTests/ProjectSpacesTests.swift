import Foundation
import WalrusCore

/// Project spaces: per-project layouts, migration from the single workspace, isolation.
func projectSpacesTests(_ t: T) throws {
  try projectSpacesMigrationTests(t)
  projectSpacesIsolationTests(t)
  projectSpacesPersistenceTests(t)
  projectSpacesHelperTests(t)
}

private let P1 = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
private let P2 = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
private let P3 = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
private let A = UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!
private let B = UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!
private let C = UUID(uuidString: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC")!
private let D = UUID(uuidString: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD")!
private let E = UUID(uuidString: "EEEEEEEE-EEEE-EEEE-EEEE-EEEEEEEEEEEE")!

/// Load the legacy fixture through a copy (Store.load backs up unreadable files beside them).
private func loadLegacyFixture() throws -> AppState {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-spaces-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("state.json")
  try FileManager.default.copyItem(at: fixturesDir.appendingPathComponent("state/legacy-workspace.json"), to: url)
  return Store(stateURL: url, threadsDir: dir.appendingPathComponent("threads")).load()
}

private func projectSpacesMigrationTests(_ t: T) throws {
  let state = try loadLegacyFixture()
  t.eq(state.projects.count, 3)
  t.eq(state.threads.count, 5)
  t.eq(state.workspaces == nil, true)
  t.eq(state.projects[0].color, nil)  // older indexes have no per-project fields
  t.eq(state.projects[0].defaultAgent, nil)

  let spaces = ProjectSpaces.restore(from: state)
  // The old active pane (B) was in "web", so web becomes the active project.
  t.eq(spaces.active, P2)
  t.eq(spaces.current.threadIDs, [B])
  t.eq(spaces.current.active, B)
  // "api" keeps A | C with the outer divider's id and fraction; B's split collapsed.
  let api = spaces.layout(for: P1)
  t.eq(api.threadIDs, [A, C])
  t.eq(api.active, A)
  if case .split(let id, let axis, let fraction, _, _) = api.root {
    t.eq(id, UUID(uuidString: "99999999-0000-0000-0000-000000000001")!)
    t.eq(axis, .horizontal)
    t.eq(fraction, 0.3)
  } else {
    t.fail("api layout should still be a split")
  }
  // "docs" has no threads: no layout. Archived D and subagent E are never panes.
  t.eq(spaces.layout(for: P3).root, nil)
  t.expect(!spaces.allThreadIDs.contains(D) && !spaces.allThreadIDs.contains(E))
  t.eq(spaces.allThreadIDs, [A, B, C])

  // Saving writes the per-project map and keeps the legacy key for older builds.
  var saved = state
  spaces.save(into: &saved)
  t.eq(saved.activeProject, P2)
  t.eq(Set(saved.workspaces?.keys.map { $0 } ?? []), [P1.uuidString, P2.uuidString])
  t.eq(saved.workspace?.threadIDs, [B])
  // Once migrated, the legacy key is ignored (it only mirrors the active project).
  saved.workspace = nil
  t.eq(ProjectSpaces.restore(from: saved), spaces)

  // A pre-spaces state with no layout at all: most recent eligible thread's project.
  var bare = state
  bare.workspace = nil
  let fresh = ProjectSpaces.restore(from: bare)
  // A project whose last chat was closed stays empty, unless something was saved on screen.
  t.eq(ProjectSpaces.restore(from: bare, leftEmpty: [P1]).layout(for: P1).root, nil)
  t.eq(ProjectSpaces.restore(from: saved, leftEmpty: [P1]).layout(for: P1), spaces.layout(for: P1))
  t.eq(fresh.active, P2)  // B (Jan 5) is the newest non-archived, non-subagent thread
  t.eq(fresh.layout(for: P1).threadIDs, [A])  // each project opens its most recent thread
  t.eq(fresh.layout(for: P2).threadIDs, [B])

  bare.projects.removeAll { $0.id == P2 }
  t.eq(ProjectSpaces.restore(from: bare).active, P1)
}

private func projectSpacesIsolationTests(_ t: T) {
  let a = UUID(), b = UUID(), c = UUID(), x = UUID()
  let p = UUID(), q = UUID()
  var spaces = ProjectSpaces()
  spaces.open(a, in: p)
  t.eq(spaces.active, p)
  t.expect(spaces.place(b, of: p, beside: a, edge: .trailing))
  t.eq(spaces.current.threadIDs, [a, b])
  // A thread from another project can't be dropped into this workspace.
  t.expect(!spaces.place(x, of: q, beside: a, edge: .leading))
  t.expect(!spaces.place(x, of: q, beside: b, edge: nil))
  t.eq(spaces.current.threadIDs, [a, b])

  // Opening another project's thread switches to that project; p's layout is kept.
  spaces.open(x, in: q)
  t.eq(spaces.active, q)
  t.eq(spaces.current.threadIDs, [x])
  t.eq(spaces.layout(for: p).threadIDs, [a, b])
  t.eq(spaces.allThreadIDs, [a, b, x])  // background panes stay "visible" for the reaper

  // Switching back restores the arrangement and the active pane.
  spaces.activate(p)
  t.eq(spaces.current.threadIDs, [a, b])
  t.eq(spaces.current.active, b)

  // Removing a background thread edits that project's layout only.
  spaces.remove(thread: x)
  t.eq(spaces.layout(for: q).root, nil)
  t.eq(spaces.current.threadIDs, [a, b])
  // An empty project opens its fallback when activated; a non-empty one ignores it.
  spaces.activate(q, fallback: c)
  t.eq(spaces.current.threadIDs, [c])
  spaces.activate(p, fallback: c)
  t.eq(spaces.current.threadIDs, [a, b])

  // Saved layouts holding another project's (or a dead) thread are repaired on load.
  var state = AppState()
  let pa = Project(name: "a", path: "/a"), pb = Project(name: "b", path: "/b")
  let ta = ThreadInfo(projectID: pa.id, agent: "claude", cwd: "/a")
  let tb = ThreadInfo(projectID: pb.id, agent: "claude", cwd: "/b")
  state.projects = [pa, pb]
  state.threads = [ta, tb]
  var wrong = WorkspaceLayout()
  wrong.open(ta.id)
  wrong.place(tb.id, beside: ta.id, edge: .trailing)
  wrong.place(UUID(), beside: ta.id, edge: .bottom)
  state.workspaces = [pa.id.uuidString: wrong, UUID().uuidString: wrong]
  state.activeProject = UUID()  // a removed project
  let repaired = ProjectSpaces.restore(from: state)
  t.eq(repaired.layout(for: pa.id).threadIDs, [ta.id])
  t.eq(repaired.layout(for: pb.id).threadIDs, [tb.id])
  t.eq(repaired.layouts.count, 2)
  t.expect(repaired.active == pa.id || repaired.active == pb.id)
}

private func projectSpacesPersistenceTests(_ t: T) {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-spaces-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: dir) }
  let store = makeStore(in: dir)
  var p = Project(name: "api", path: "/tmp/api")
  p.color = "teal"
  p.defaultAgent = "codex"
  p.lastAgent = "claude"
  let q = Project(name: "web", path: "/tmp/web")
  let a = ThreadInfo(projectID: p.id, agent: "claude", cwd: p.path)
  let b = ThreadInfo(projectID: p.id, agent: "codex", cwd: p.path)
  let c = ThreadInfo(projectID: q.id, agent: "agy", cwd: q.path)
  var spaces = ProjectSpaces()
  spaces.open(a.id, in: p.id)
  spaces.place(b.id, of: p.id, beside: a.id, edge: .bottom)
  spaces.open(c.id, in: q.id)
  var state = AppState()
  state.projects = [p, q]
  state.threads = [a, b, c]
  spaces.save(into: &state)
  store.save(state)
  store.flush()
  let loaded = store.load()
  t.eq(loaded.projects, [p, q])
  t.eq(loaded.activeProject, q.id)
  let back = ProjectSpaces.restore(from: loaded)
  t.eq(back, spaces)
  t.eq(back.layout(for: p.id).threadIDs, [a.id, b.id])
  t.eq(back.layout(for: p.id).active, b.id)
}

private func projectSpacesHelperTests(_ t: T) {
  // Removing a project hands focus to its neighbor: the next one, else the previous.
  let p = UUID(), q = UUID(), r = UUID()
  var spaces = ProjectSpaces()
  spaces.open(UUID(), in: q)
  spaces.removeProject(q, order: [p, q, r])
  t.eq(spaces.active, r)
  spaces.removeProject(r, order: [p, r])
  t.eq(spaces.active, p)
  spaces.removeProject(p, order: [p])
  t.eq(spaces.active, nil)
  // Removing a background project leaves the active one alone.
  spaces.open(UUID(), in: p)
  spaces.open(UUID(), in: q)
  spaces.removeProject(p, order: [p, q])
  t.eq(spaces.active, q)
  t.eq(spaces.layout(for: p).root, nil)

  // Cycling wraps both ways.
  t.eq(ProjectSpaces.cycle(from: p, order: [p, q, r], by: 1), q)
  t.eq(ProjectSpaces.cycle(from: r, order: [p, q, r], by: 1), p)
  t.eq(ProjectSpaces.cycle(from: p, order: [p, q, r], by: -1), r)
  t.eq(ProjectSpaces.cycle(from: nil, order: [p, q, r], by: 1), p)
  t.eq(ProjectSpaces.cycle(from: nil, order: [p, q, r], by: -1), r)
  t.eq(ProjectSpaces.cycle(from: p, order: [], by: 1), nil)

  // Activity per project: running, needs input, unread thread notifications.
  let pa = UUID(), pb = UUID()
  let t1 = ThreadInfo(projectID: pa, agent: "claude", cwd: "/a")
  let t2 = ThreadInfo(projectID: pa, agent: "codex", cwd: "/a")
  let t3 = ThreadInfo(projectID: pb, agent: "claude", cwd: "/b")
  var t4 = ThreadInfo(projectID: pb, agent: "claude", cwd: "/b")
  t4.archived = true
  var feed = NotificationFeed()
  feed.add(AppNotification(kind: .finished, title: "done", threadID: t3.id))
  feed.add(AppNotification(kind: .needsInput, title: "wait", threadID: t3.id))
  feed.add(AppNotification(kind: .ci, title: "ci", url: "https://example.com"))
  var read = AppNotification(kind: .finished, title: "old", threadID: t1.id)
  read.read = true
  feed.add(read)
  let live: [UUID: (busy: Bool, status: ThreadStatus)] = [
    t1.id: (true, .working), t2.id: (false, .needsInput), t3.id: (false, .idle), t4.id: (true, .working),
  ]
  let activity = ProjectActivity.summarize(
    threads: [t1, t2, t3, t4], state: { live[$0] }, notifications: feed)
  t.eq(activity[pa], ProjectActivity(running: 1, needsInput: 1, unread: 0))
  t.eq(activity[pb], ProjectActivity(running: 0, needsInput: 0, unread: 2))
  t.eq(ProjectActivity.summarize(threads: [t3], state: { _ in nil }, notifications: NotificationFeed()).isEmpty, true)

  // Colors: stable derived key, least-used for new projects, unknown keys ignored.
  var x = Project(name: "x", path: "/x")
  // A fixed id gives a fixed key (byte sum of the id), so it can't change between launches.
  x.id = UUID(uuidString: "00000000-0000-0000-0000-000000000005")!
  t.eq(ProjectColors.key(for: x), "teal")
  x.id = UUID(uuidString: "00000000-0000-0000-0000-000000000009")!
  t.eq(ProjectColors.key(for: x), "green")
  t.expect(ProjectColors.keys.contains(ProjectColors.key(for: x)))
  x.color = "nope"
  t.expect(ProjectColors.keys.contains(ProjectColors.key(for: x)))
  var used: [Project] = []
  for _ in ProjectColors.keys {
    var n = Project(name: "n", path: "/n")
    n.color = ProjectColors.next(for: used)
    used.append(n)
  }
  t.eq(Set(used.compactMap(\.color)), Set(ProjectColors.keys))  // all distinct before repeating

  // Agent preference: project default, then last used here, then global last/default.
  var proj = Project(name: "p", path: "/p")
  let enabled = ["claude", "codex", "agy"]
  t.eq(proj.preferredAgent(enabled: enabled, globalLast: "agy", globalDefault: "claude"), "agy")
  proj.lastAgent = "codex"
  t.eq(proj.preferredAgent(enabled: enabled, globalLast: "agy", globalDefault: "claude"), "codex")
  proj.defaultAgent = "claude"
  t.eq(proj.preferredAgent(enabled: enabled, globalLast: "agy", globalDefault: "agy"), "claude")
  // A disabled per-project choice falls through.
  t.eq(proj.preferredAgent(enabled: ["codex", "agy"], globalLast: "agy", globalDefault: nil), "codex")
  t.eq(proj.preferredAgent(enabled: ["agy"], globalLast: "x", globalDefault: "y"), "agy")
  t.eq(proj.preferredAgent(enabled: [], globalLast: "agy", globalDefault: nil), nil)

  // rememberLast = false ignores project/global lastAgent and uses globalDefault (still honoring project.defaultAgent).
  var fresh = Project(name: "fresh", path: "/fresh")
  fresh.lastAgent = "codex"
  t.eq(fresh.preferredAgent(enabled: enabled, globalLast: "agy", globalDefault: "claude", rememberLast: false), "claude")
  fresh.defaultAgent = "agy"
  t.eq(fresh.preferredAgent(enabled: enabled, globalLast: "codex", globalDefault: "claude", rememberLast: false), "agy")

  // Fresh install without a lastAgent falls back from an uninstalled globalDefault to the first available agent.
  let bare = Project(name: "bare", path: "/bare")
  t.eq(
    bare.preferredAgent(
      enabled: enabled, globalLast: nil, globalDefault: "claude", available: ["codex", "agy"],
      globalDefaultIsExplicit: false),
    "codex")
  t.eq(
    bare.preferredAgent(
      enabled: enabled, globalLast: nil, globalDefault: "claude", available: ["claude", "codex"],
      globalDefaultIsExplicit: false),
    "claude")
  // Empty availability set (nothing installed yet) keeps globalDefault rather than failing.
  t.eq(
    bare.preferredAgent(
      enabled: enabled, globalLast: nil, globalDefault: "claude", available: [],
      globalDefaultIsExplicit: false),
    "claude")
  // A saved default wins even when the only detected agent is different.
  t.eq(
    bare.preferredAgent(
      enabled: enabled, globalLast: "codex", globalDefault: "claude", rememberLast: false,
      available: ["agy"]),
    "claude")
  // An open sheet can use the factory fallback before readiness is known.
  t.eq(
    bare.preferredAgent(
      enabled: enabled, globalLast: "codex", globalDefault: "claude", rememberLast: false,
      globalDefaultIsExplicit: false),
    "claude")
  t.eq(
    bare.preferredAgent(
      enabled: enabled, globalLast: "codex", globalDefault: "claude", rememberLast: false,
      available: ["agy"], globalDefaultIsExplicit: false),
    "agy")
}
