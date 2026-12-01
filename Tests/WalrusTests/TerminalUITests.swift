import Foundation
import WalrusCore

func terminalUITests(_ t: T) throws {
  t.eq(ClaudeSessions.slug("/Users/dev/My Repo.git"), "-Users-dev-My-Repo-git")

  let root = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-claude-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: root) }
  let cwd = "/tmp/proj.x"
  let dir = root.appendingPathComponent(ClaudeSessions.slug(cwd))
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  func make(_ id: String, _ created: Date) throws {
    let url = dir.appendingPathComponent(id + ".jsonl")
    try Data("{}\n".utf8).write(to: url)
    try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path)
  }
  let start = Date()
  try make("old", start.addingTimeInterval(-600))
  try make("mine", start.addingTimeInterval(5))
  try make("other-thread", start.addingTimeInterval(9))
  try Data().write(to: dir.appendingPathComponent("notes.txt"))

  t.eq(ClaudeSessions.newest(cwd: cwd, since: start, excluding: ["other-thread"], in: root), "mine")
  t.eq(ClaudeSessions.newest(cwd: cwd, since: start, in: root), "other-thread")
  t.eq(ClaudeSessions.newest(cwd: cwd, since: start.addingTimeInterval(60), in: root), nil)
  t.eq(ClaudeSessions.newest(cwd: "/nowhere", since: start, in: root), nil)
  t.expect(ClaudeSessions.exists(id: "mine", cwd: cwd, in: root), "saved conversation exists")
  t.expect(!ClaudeSessions.exists(id: "never-saved", cwd: cwd, in: root), "unsaved ACP id does not")

  // Terminal UI mode is the persisted handoff flag: a fresh thread never starts in it.
  try MainActor.assumeIsolated {
    let spec = AgentSpec.defaults[0]
    let fresh = ThreadSession(thread: ThreadInfo(projectID: UUID(), agent: spec.id, cwd: "/tmp"), spec: spec)
    t.expect(!fresh.handedOff, "new threads open in chat")
    var info = ThreadInfo(projectID: UUID(), agent: spec.id, cwd: "/tmp")
    info.terminalHandoff = true
    let decoded = try JSONDecoder().decode(ThreadInfo.self, from: JSONEncoder().encode(info))
    t.expect(ThreadSession(thread: decoded, spec: spec).handedOff, "terminal UI mode survives relaunch")
  }
}
