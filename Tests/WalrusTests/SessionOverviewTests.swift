import Foundation
import WalrusCore

/// The Sessions view: every project's sessions together, or one project's.
func sessionOverviewTests(_ t: T) throws {
  var api = Project(name: "api", path: "/tmp/api")
  let docs = Project(name: "docs", path: "/tmp/docs")
  func thread(_ title: String, _ project: Project, updated: TimeInterval, agent: String = "codex") -> ThreadInfo {
    var thread = ThreadInfo(projectID: project.id, agent: agent, title: title, cwd: project.path)
    thread.updated = Date(timeIntervalSince1970: updated)
    return thread
  }
  let old = thread("Old", api, updated: 100)
  let new = thread("New", api, updated: 300)
  var between = thread("Between", docs, updated: 200, agent: "claude")
  between.branch = "fix/links"
  let busy = thread("Busy", docs, updated: 50)
  let asking = thread("Asking", api, updated: 10)
  var archived = thread("Archived", docs, updated: 400)
  archived.archived = true
  var child = thread("Child", docs, updated: 500)
  child.parentThreadID = busy.id
  let threads = [old, new, between, busy, asking, archived, child]
  func status(_ thread: ThreadInfo) -> ThreadStatus {
    thread.id == busy.id ? .working : thread.id == asking.id ? .needsInput : .idle
  }
  func titles(_ projects: [Project], _ column: SessionKanbanColumn, _ filter: String = "") -> [String] {
    (SessionOverview.columns(projects: projects, threads: threads, matching: filter, status: status)[column] ?? [])
      .map(\.title)
  }

  // Across projects: newest first, whichever project they are in, and no subagents.
  t.eq(titles([api, docs], .ready), ["New", "Between", "Old"])
  t.eq(titles([api, docs], .working), ["Busy"])
  t.eq(titles([api, docs], .needsInput), ["Asking"])
  t.eq(titles([api, docs], .done), ["Archived"])
  t.eq(SessionOverview.columnOrder.count, SessionKanbanColumn.allCases.count)

  // One project keeps the order the user gave it; a kept column counts in both.
  api.moveKanbanThread(old.id, from: .ready, to: .ready, before: new.id, threads: threads, status: status)
  api.moveKanbanThread(asking.id, from: .needsInput, to: .done, threads: threads, status: status)
  t.eq(titles([api], .ready), ["Old", "New"])
  t.eq(titles([api, docs], .ready), ["New", "Between", "Old"])
  t.eq(titles([api, docs], .done), ["Archived", "Asking"])

  // Counts follow what sessions are doing, not where their cards were put.
  let counts = SessionOverview.counts(threads: threads, status: status)
  t.eq(counts.needsYou, 1)
  t.eq(counts.working, 1)
  t.eq(SessionOverview.counts(threads: [old], status: { _ in .error }).needsYou, 1)
  t.eq(SessionOverview.counts(threads: [archived, child], status: { _ in .needsInput }).needsYou, 0)

  // Keeping a card in a column leaves the project's order unset, so it still sorts by activity.
  var kept = Project(name: "kept", path: "/tmp/kept")
  let first = thread("First", kept, updated: 1), second = thread("Second", kept, updated: 2)
  kept.pinKanbanThread(first, to: .done)
  let later = thread("Later", kept, updated: 3)
  let columns = SessionOverview.columns(projects: [kept], threads: [first, second, later], status: { _ in .idle })
  t.eq(columns[.ready]?.map(\.title), ["Later", "Second"])
  t.eq(columns[.done]?.map(\.title), ["First"])

  // The filter reads titles, branches, agents and project names, a word at a time.
  t.eq(titles([api, docs], .ready, "links"), ["Between"])
  t.eq(titles([api, docs], .ready, "DOCS claude"), ["Between"])
  t.eq(titles([api, docs], .ready, "api"), ["New", "Old"])
  t.eq(titles([api, docs], .ready, "docs new"), [])
  t.eq(titles([api, docs], .ready, "  "), ["New", "Between", "Old"])

  // The list: what waits first, then what works, then newest. No archived or subagents.
  t.eq(SessionOverview.rows(in: api, threads: threads, status: status).map(\.title), ["Asking", "New", "Old"])
  t.eq(SessionOverview.rows(in: docs, threads: threads, status: status).map(\.title), ["Busy", "Between"])

  t.expect(SessionScope.all.includes(api.id) && SessionScope.project(api.id).includes(api.id), "scope includes")
  t.expect(!SessionScope.project(api.id).includes(docs.id), "scope excludes")
}
