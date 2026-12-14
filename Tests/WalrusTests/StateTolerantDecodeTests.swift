import Foundation
import WalrusCore

private let pa = "11111111-1111-1111-1111-111111111111"
private let pb = "22222222-2222-2222-2222-222222222222"
private let ta = "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"

private func project(_ id: String, _ extra: String = "") -> String {
  "{\"id\":\"\(id)\",\"name\":\"p\",\"path\":\"/tmp/walrus-fixture/\(id.prefix(2))\"\(extra)}"
}

private func pane(_ id: String) -> String { "{\"root\":{\"pane\":{\"_0\":\"\(id)\"}},\"active\":\"\(id)\"}" }

/// Loads `json` through a real `Store` in a throwaway directory. Returns the state, and how
/// many `.bad-` backups appeared beside the file.
private func load(_ json: String) throws -> (AppState, backups: Int) {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-tolerant-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("state.json")
  try Data(json.utf8).write(to: url)
  let state = Store(stateURL: url, threadsDir: dir.appendingPathComponent("threads")).load()
  let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
  return (state, files.filter { $0.contains(".bad-") }.count)
}

func stateTolerantDecodeTests(_ t: T) throws {
  // A wrongly typed project field costs that field only.
  var (s, backups) = try load(
    "{\"projects\":[\(project(pa, ",\"color\":7,\"threadOrder\":\"x\",\"defaultAgent\":[1]")),\(project(pb, ",\"color\":\"blue\""))]}")
  t.eq(s.projects.count, 2)
  t.eq(s.projects[0].color, nil)
  t.eq(s.projects[0].threadOrder, nil)
  t.eq(s.projects[0].defaultAgent, nil)
  t.eq(s.projects[1].color, "blue")
  t.eq(backups, 1)

  // A malformed layout resets only that project's layout.
  (s, backups) = try load(
    "{\"projects\":[\(project(pa)),\(project(pb))],\"workspaces\":{\"\(pa)\":{\"root\":\"nonsense\"},\"\(pb)\":\(pane(ta))}}")
  t.eq(s.projects.count, 2)
  t.eq(s.workspaces?[pa], WorkspaceLayout())
  t.eq(s.workspaces?[pb]?.threadIDs, [UUID(uuidString: ta)!])
  t.eq(backups, 1)

  // A project missing its identity is dropped alone; a bad thread likewise.
  (s, backups) = try load(
    "{\"projects\":[\(project(pa)),{\"id\":\"not-a-uuid\",\"name\":\"x\",\"path\":\"/x\"},{\"name\":1},\(project(pb))],"
      + "\"threads\":[{\"id\":\"\(ta)\"},{\"id\":\"\(ta)\",\"projectID\":\"\(pa)\",\"agent\":\"claude\",\"title\":\"t\",\"cwd\":\"/tmp\","
      + "\"isWorktree\":false,\"created\":\"2026-01-01T10:00:00Z\",\"updated\":\"2026-01-01T10:00:00Z\",\"archived\":false}]}")
  t.eq(s.projects.map { $0.id.uuidString }, [pa, pb])
  t.eq(s.threads.count, 1)
  t.eq(backups, 1)

  // A bad ramble task is dropped; the ramble, its other tasks and the other ramble stay.
  let rid = "33333333-3333-3333-3333-333333333333"
  (s, backups) = try load(
    "{\"projects\":[\(project(pa))],\"rambles\":["
      + "{\"id\":\"\(rid)\",\"projectID\":\"\(pa)\",\"title\":5,\"archived\":\"yes\","
      + "\"tasks\":[{\"key\":\"t1\",\"title\":\"one\",\"model\":3,\"dispatched\":\"no\"},{\"title\":\"no key\"},{\"key\":\"t2\"}],"
      + "\"entries\":[{\"id\":\"bad\"}]},"
      + "{\"id\":\"44444444-4444-4444-4444-444444444444\",\"projectID\":\"\(pa)\"},{\"id\":1}]}")
  t.eq(s.rambles?.count, 2)
  let ramble = s.rambles?.first
  t.eq(ramble?.title, "Ramble")
  t.eq(ramble?.archived, false)
  t.eq(ramble?.tasks.map(\.key), ["t1", "t2"])
  t.eq(ramble?.tasks.first?.title, "one")
  t.eq(ramble?.tasks.first?.model, nil)
  t.eq(ramble?.entries.count, 0)
  t.eq(backups, 1)

  // A bad legacy `workspace` is dropped without failing the rest.
  (s, backups) = try load("{\"projects\":[\(project(pa))],\"workspace\":{\"root\":[1]},\"lastAgent\":\"codex\"}")
  t.eq(s.workspace == nil, true)
  t.eq(s.lastAgent, "codex")
  t.eq(backups, 1)

  // A clean file loads with no backup, and encoding is unchanged by a round trip.
  let clean = "{\"projects\":[\(project(pa, ",\"color\":\"red\""))],\"workspaces\":{\"\(pa)\":\(pane(ta))}}"
  (s, backups) = try load(clean)
  t.eq(backups, 0)
  t.eq(s.projects[0].color, "red")
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.sortedKeys]
  let once = try encoder.encode(s)
  let again = try encoder.encode(try JSONDecoder().decode(AppState.self, from: once))
  t.eq(once, again)

  // A file that isn't JSON at all still starts empty and keeps a backup.
  (s, backups) = try load("not json")
  t.eq(s.projects.count, 0)
  t.eq(backups, 1)
}

/// The launch path (`loadReportingLoss`) is what keeps the backup and tells the caller not to
/// prune; the merge paths must not treat a lossy read as complete.
func stateLossyEntryPointTests(_ t: T) throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-lossy-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("state.json")
  let store = Store(stateURL: url, threadsDir: dir.appendingPathComponent("threads"))
  func backups() -> Int {
    ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.contains(".bad-") }.count
  }

  t.expect(!store.loadReportingLoss().readable, "missing file")
  t.eq(backups(), 0)

  try Data("{\"projects\":[\(project(pa, ",\"color\":1")),{\"name\":2}]}".utf8).write(to: url)
  t.expect(store.loadIfReadable() == nil, "a lossy read is not complete")
  t.eq(backups(), 0)  // reading for a merge check alone makes no copy
  let loaded = store.loadReportingLoss()
  t.expect(loaded.readable && loaded.lossy && !loaded.isComplete)
  t.eq(loaded.state.projects.count, 1)
  t.eq(backups(), 1)
  t.eq(store.loadMergeable()?.projects.count, 1)

  try Data("{\"projects\":[\(project(pa))]}".utf8).write(to: url)
  let clean = store.loadReportingLoss()
  t.expect(clean.isComplete)
  t.expect(store.loadIfReadable() != nil)
}
