import Foundation
import WalrusCore

func storeTests(_ t: T) throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store = Store(stateURL: dir.appendingPathComponent("state.json"), threadsDir: dir.appendingPathComponent("threads"))
  var s = AppState()
  let p = Project(name: "api", path: "/tmp/api")
  s.projects = [p]
  s.threads = [ThreadInfo(projectID: p.id, agent: "claude", cwd: "/tmp/api")]
  store.save(s)
  store.saveTranscript(s.threads[0].id, [ChatItem(kind: .user, text: "hi")])
  store.flush()
  let loaded = store.load()
  t.eq(loaded.projects, s.projects)
  t.eq(loaded.threads.first?.agent, "claude")
  t.eq(store.loadTranscript(s.threads[0].id).first?.text, "hi")
}

func scratchSaveAsTests(_ t: T) throws {
  let fm = FileManager.default
  let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: dir) }
  let note = dir.appendingPathComponent("draft.md")
  let upper = dir.appendingPathComponent("DRAFT.MD")
  try "original".write(to: note, atomically: true, encoding: .utf8)

  try ScratchFile.saveAs("same path", to: note, movingNoteFrom: note)
  t.eq(try String(contentsOf: note, encoding: .utf8), "same path")
  let caseInsensitive = fm.fileExists(atPath: upper.path)
  try ScratchFile.saveAs("case variant", to: upper, movingNoteFrom: note)
  t.eq(try String(contentsOf: upper, encoding: .utf8), "case variant")
  t.eq(fm.fileExists(atPath: note.path), caseInsensitive)

  // These names share an inode before the atomic write and refer to distinct files afterwards.
  let destination = dir.appendingPathComponent("moved.md")
  try fm.linkItem(at: upper, to: destination)
  try ScratchFile.saveAs("moved", to: destination, movingNoteFrom: upper)
  t.eq(try String(contentsOf: destination, encoding: .utf8), "moved")
  t.expect(!fm.fileExists(atPath: upper.path))

  // A dangling note symlink has a directory entry but no target identity to compare.
  try fm.createSymbolicLink(atPath: note.path, withDestinationPath: "missing.md")
  try ScratchFile.saveAs("edited", to: destination, movingNoteFrom: note)
  t.eq(try fm.destinationOfSymbolicLink(atPath: note.path), "missing.md")
  t.eq(try String(contentsOf: destination, encoding: .utf8), "edited")
}

func configTests(_ t: T) throws {
  let cfg = try JSONDecoder().decode(WalrusConfig.self, from: Data(#"{"defaultAgent":"codex"}"#.utf8))
  t.eq(cfg.defaultAgent, "codex")
  t.eq(cfg.agents.count, 3)

  let huge = try JSONDecoder().decode(WalrusConfig.self, from: Data(#"{"usageRefresh":1e300}"#.utf8))
  t.eq(huge.usageRefreshDisplaySeconds, "1e+300")
  t.eq(UsageMonitor.refreshInterval(huge.usageRefresh), cfg.usageRefresh)
  let limit = Double(UInt64.max) / 1_000_000_000
  t.eq(UsageMonitor.refreshInterval(limit), cfg.usageRefresh)
  t.eq(UsageMonitor.refreshInterval(limit.nextDown), limit.nextDown)
  let custom = WalrusConfig(usageRefresh: 45.75)
  t.eq(custom.usageRefreshDisplaySeconds, "45")
  t.eq(UsageMonitor.refreshInterval(custom.usageRefresh), 45.75)
  t.eq(UsageMonitor.refreshInterval(1), 5)
}

func shellTests(_ t: T) throws {
  t.eq(Shell.quote("abc"), "abc")
  t.eq(Shell.quote("a b"), "'a b'")
  t.eq(Shell.quote("it's"), "'it'\\''s'")
  t.expect(Shell.which("git") != nil, "git on PATH")
  let start = Date()
  let r = Shell.run(["sleep", "5"], timeout: 0.5)
  t.eq(r.status, 124)
  t.expect(Date().timeIntervalSince(start) < 3, "timeout honored")
  // A child that leaves a background descendant holding stdout must not hang us.
  let r2 = Shell.run(["sh", "-c", "sleep 5 & echo hi"], timeout: 2)
  t.eq(r2.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "hi")
  t.expect(Date().timeIntervalSince(start) < 6, "descendant doesn't block")
  t.expect(Shell.environment["PATH"]?.contains("/opt/homebrew/bin") == true, "login PATH")
}
