import Foundation
import WalrusCore

/// The sidebar's Threads tab: every project's open threads, newest first.
func threadListTests(_ t: T) throws {
  let api = Project(name: "api", path: "/tmp/api")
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
  let asking = thread("Asking", api, updated: 10)
  var archived = thread("Archived", docs, updated: 400)
  archived.archived = true
  var child = thread("Child", docs, updated: 500)
  child.parentThreadID = old.id
  let orphan = thread("Orphan", Project(name: "gone", path: "/tmp/gone"), updated: 600)
  let threads = [old, new, between, asking, archived, child, orphan]
  func titles(_ filter: String = "") -> [String] {
    ThreadList.recent(threads, projects: [api, docs], matching: filter).map(\.title)
  }

  // Projects interleave by activity; what a thread is doing doesn't move it.
  t.eq(titles(), ["New", "Between", "Old", "Asking"])

  // Threads updated in the same moment keep one order, however they arrive.
  let twins = [thread("A", api, updated: 5), thread("B", docs, updated: 5)]
  t.eq(
    ThreadList.recent(twins, projects: [api, docs]).map(\.id),
    ThreadList.recent(twins.reversed(), projects: [docs, api]).map(\.id))

  // The filter reads titles, branches, agents and project names, a word at a time.
  t.eq(titles("links"), ["Between"])
  t.eq(titles("DOCS claude"), ["Between"])
  t.eq(titles("api"), ["New", "Old", "Asking"])
  t.eq(titles("docs new"), [])
  t.eq(titles("  "), ["New", "Between", "Old", "Asking"])

  t.eq(ThreadList.needingYou(threads, projects: [api, docs]) { $0.id == asking.id ? .needsInput : .idle }, 1)
  t.eq(ThreadList.needingYou([old], projects: [api]) { _ in .error }, 1)
  t.eq(ThreadList.needingYou([old], projects: [api]) { _ in .working }, 0)
  t.eq(ThreadList.needingYou([archived, child, orphan], projects: [api, docs]) { _ in .needsInput }, 0)

  // An index saved when projects had a session board still loads.
  var saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(api)) as! [String: Any]
  saved["kanban"] = ["overrides": [old.id.uuidString, "done"], "order": [old.id.uuidString]]
  t.eq(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: saved)), api)
}
