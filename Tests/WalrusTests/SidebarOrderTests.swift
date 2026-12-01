import Foundation
import WalrusCore

func sidebarOrderTests(_ t: T) throws {
  var project = Project(name: "Walrus", path: "/tmp/walrus")
  func makeThread(_ time: TimeInterval) -> ThreadInfo {
    var thread = ThreadInfo(projectID: project.id, agent: "codex", cwd: project.path)
    thread.created = Date(timeIntervalSince1970: time)
    thread.updated = thread.created
    return thread
  }

  let a = makeThread(1), b = makeThread(2), c = makeThread(3)
  var archived = makeThread(4)
  archived.archived = true
  let other = ThreadInfo(projectID: UUID(), agent: "claude", cwd: "/tmp/other")
  var threads = [a, b, c, archived, other]
  t.eq(project.orderedThreads(threads).map(\.id), [c.id, b.id, a.id])
  t.expect(project.moveThread(a.id, relativeTo: c.id, after: false, threads: threads))
  t.eq(project.threadOrder, [a.id, c.id, b.id])
  t.expect(project.moveThread(a.id, relativeTo: c.id, after: true, threads: threads))
  t.eq(project.threadOrder, [c.id, a.id, b.id])
  t.expect(!project.moveThread(c.id, relativeTo: c.id, after: true, threads: threads))
  t.expect(!project.moveThread(archived.id, relativeTo: b.id, after: false, threads: threads))
  t.expect(!project.moveThread(b.id, relativeTo: other.id, after: true, threads: threads))
  t.expect(!project.moveThread(other.id, relativeTo: a.id, after: true, threads: threads))
  t.eq(project.threadOrder, [c.id, a.id, b.id])

  threads[1].updated = Date(timeIntervalSince1970: 100)
  t.eq(project.orderedThreads(threads).map(\.id), [c.id, a.id, b.id])
  let new = makeThread(5)
  threads.append(new)
  threads.removeAll { $0.id == c.id }
  t.eq(project.orderedThreads(threads).map(\.id), [new.id, a.id, b.id])
  let restored = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
  t.eq(restored.orderedThreads(threads).map(\.id), [new.id, a.id, b.id])
  let legacy = Data(#"{"id":"00000000-0000-0000-0000-000000000000","name":"old","path":"/tmp"}"#.utf8)
  t.eq(try JSONDecoder().decode(Project.self, from: legacy).threadOrder, nil)
}
