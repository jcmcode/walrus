import Foundation
@testable import WalrusCore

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

func configTests(_ t: T) throws {
  let cfg = try JSONDecoder().decode(WalrusConfig.self, from: Data(#"{"defaultAgent":"codex"}"#.utf8))
  t.eq(cfg.defaultAgent, "codex")
  t.eq(cfg.agents.count, 3)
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
