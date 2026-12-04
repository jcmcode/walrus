import Foundation
import WalrusCore

func sessionKanbanTests(_ t: T) throws {
  var project = Project(name: "api", path: "/tmp/api")
  let otherProject = Project(name: "docs", path: "/tmp/docs")
  func thread(_ title: String, updated: TimeInterval) -> ThreadInfo {
    var thread = ThreadInfo(projectID: project.id, agent: "codex", title: title, cwd: project.path)
    thread.created = Date(timeIntervalSince1970: 0)
    thread.updated = Date(timeIntervalSince1970: updated)
    return thread
  }
  let newer = thread("Newer", updated: 300)
  let older = thread("Older", updated: 200)
  let active = thread("Active", updated: 100)
  var archived = thread("Archived", updated: 400)
  archived.archived = true
  var helper = thread("Helper", updated: 500)
  helper.isStatusAgent = true
  var child = thread("Child", updated: 600)
  child.parentThreadID = active.id
  var unrelated = ThreadInfo(projectID: otherProject.id, agent: "claude", cwd: otherProject.path)
  unrelated.created = Date(timeIntervalSince1970: 0)
  unrelated.updated = unrelated.created
  let threads = [older, archived, helper, active, child, unrelated, newer]
  var statuses: [UUID: ThreadStatus] = [active.id: .working]
  func status(_ thread: ThreadInfo) -> ThreadStatus { statuses[thread.id] ?? .idle }
  func cards(_ col: SessionKanbanColumn, in project: Project) -> [UUID] {
    (project.kanbanColumns(threads: threads, status: status)[col] ?? []).map(\.id)
  }

  t.eq(SessionKanbanColumn.derived(for: active, status: .idle), .ready)
  t.eq(SessionKanbanColumn.derived(for: active, status: .starting), .working)
  t.eq(SessionKanbanColumn.derived(for: active, status: .working), .working)
  t.eq(SessionKanbanColumn.derived(for: active, status: .needsInput), .needsInput)
  t.eq(SessionKanbanColumn.derived(for: active, status: .error), .needsInput)
  t.eq(SessionKanbanColumn.derived(for: archived, status: .working), .done)
  t.eq(cards(.ready, in: project), [newer.id, older.id])
  t.eq(cards(.working, in: project), [active.id])
  t.eq(cards(.done, in: project), [archived.id])
  t.eq(cards(.ready, in: otherProject), [unrelated.id])

  project.moveKanbanThread(older.id, from: .ready, to: .ready, before: newer.id, threads: threads, status: status)
  t.eq(cards(.ready, in: project), [older.id, newer.id])
  t.eq(project.kanban?.overrides[older.id], nil)
  statuses[older.id] = .needsInput
  t.eq(cards(.needsInput, in: project), [older.id])
  project.moveKanbanThread(older.id, from: .ready, to: .ready, threads: threads, status: status)
  t.expect(project.kanban?.overrides[older.id] == nil, "a stale reorder does not pin an automatic card")
  statuses[older.id] = .idle
  t.eq(cards(.ready, in: project), [older.id, newer.id])

  statuses[active.id] = .idle
  project.moveKanbanThread(active.id, from: .working, to: .ready, before: newer.id, threads: threads, status: status)
  t.expect(
    project.kanban?.overrides[active.id] == .ready,
    "a cross-column drag pins even after the card arrives automatically")
  statuses[active.id] = .needsInput
  t.eq(cards(.ready, in: project), [older.id, active.id, newer.id])
  t.eq(cards(.needsInput, in: project), [])
  project.moveKanbanThread(newer.id, from: .ready, to: .done, threads: threads, status: status)
  t.eq(cards(.done, in: project), [archived.id, newer.id])
  t.expect(!newer.archived)
  project.moveKanbanThread(archived.id, from: .done, to: .done, threads: threads, status: status)
  t.eq(cards(.done, in: project), [newer.id, archived.id])
  project.pinKanbanThread(older, to: .ready)
  t.eq(project.kanban?.overrides[older.id], .ready)
  t.eq(cards(.ready, in: project), [older.id, active.id])

  let arranged = project
  project.moveKanbanThread(active.id, from: .ready, to: .done, before: older.id, threads: threads, status: status)
  project.moveKanbanThread(active.id, from: .ready, to: .ready, before: active.id, threads: threads, status: status)
  project.moveKanbanThread(unrelated.id, from: .ready, to: .done, threads: threads, status: status)
  project.moveKanbanThread(helper.id, from: .ready, to: .done, threads: threads, status: status)
  t.eq(project, arranged)

  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-kanban-\(UUID())")
  defer { try? FileManager.default.removeItem(at: dir) }
  let store = Store(stateURL: dir.appendingPathComponent("state.json"), threadsDir: dir.appendingPathComponent("threads"))
  var state = AppState()
  state.projects = [project, otherProject]
  state.threads = threads
  store.save(state)
  store.flush()
  let loaded = store.load()
  t.eq(loaded.projects, state.projects)
  t.eq(loaded.threads, threads)
  if var restored = loaded.projects.first {
    t.eq(cards(.ready, in: restored), [older.id, active.id])
    t.eq(cards(.done, in: restored), [newer.id, archived.id])
    restored.followKanbanStatus(active.id)
    t.eq(cards(.needsInput, in: restored), [active.id])
    restored.removeFromKanban([newer.id])
    t.eq(restored.kanban?.overrides[newer.id], nil)
    t.eq(cards(.done, in: restored), [archived.id])
  }

  let legacyURL = dir.appendingPathComponent("legacy.json")
  try FileManager.default.copyItem(at: fixturesDir.appendingPathComponent("state/legacy-workspace.json"), to: legacyURL)
  let legacy = Store(stateURL: legacyURL, threadsDir: store.threadsDir).load()
  t.eq(legacy.projects.map(\.name), ["api", "web", "docs"])
  t.expect(legacy.projects.allSatisfy { $0.kanban == nil })
  if let api = legacy.projects.first {
    let columns = api.kanbanColumns(threads: legacy.threads) { _ in .idle }
    t.eq(columns[.ready]?.map(\.title), ["API auth", "API docs"])
    t.eq(columns[.done]?.map(\.title), ["Old spike"])
  }
}
