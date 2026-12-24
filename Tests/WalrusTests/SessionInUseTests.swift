import Foundation
import WalrusCore

/// A saved session that another client has open must not cost the chat its memory.
func sessionInUseTests(_ t: T) throws {
  MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return print("  (skipped: no python3)") }
    defer { rig.cleanup() }

    /// A chat with one finished turn whose agent has stopped, ready to be reopened.
    @MainActor func chat(_ flags: [String]) -> (ThreadSession, String) {
      let (s, pidfile) = rig.session(flags: ["--replay", "--log"] + flags)
      s.send("hello")
      t.expect(rig.wait { s.status == .idle && s.items.contains { $0.kind == .assistant } }, "first turn")
      t.eq(s.thread.acpSessionID, "s1")
      s.shutdown()
      try? FileManager.default.removeItem(atPath: pidfile + ".log")
      return (s, pidfile)
    }
    func mark(_ path: String) { FileManager.default.createFile(atPath: path, contents: nil) }
    func calls(_ pidfile: String) -> [String] {
      ((try? String(contentsOfFile: pidfile + ".log", encoding: .utf8)) ?? "")
        .split(separator: "\n").map(String.init).filter { ["session/new", "session/load", "session/fork"].contains($0) }
    }
    @MainActor func said(_ s: ThreadSession) -> [String] { s.items.filter { $0.kind == .user }.map(\.text) }
    @MainActor func notices(_ s: ThreadSession) -> [String] { s.items.filter { $0.kind == .info }.map(\.text) }

    // Still open elsewhere: the chat continues in a copy, with turns added there, and the
    // prompt sent meanwhile goes to the copy.
    do {
      let (s, pidfile) = chat(["--fork"])
      defer { s.terminateNow() }
      mark(pidfile + ".busy")
      let elsewhere = #"[{"type": "text", "text": "from the other app"}]"# + "\n"
      if let h = FileHandle(forWritingAtPath: pidfile + ".history") {
        h.seekToEndOfFile(); h.write(Data(elsewhere.utf8)); try? h.close()
      }
      s.send("again")
      t.expect(rig.wait { s.status == .idle && s.items.last?.kind == .assistant && said(s).contains("again") }, "copy answers")
      t.eq(s.thread.acpSessionID, "s1-copy")
      t.eq(calls(pidfile), ["session/load", "session/load", "session/load", "session/fork", "session/load"])
      t.eq(said(s), ["hello", "from the other app", "again"])
      t.eq(notices(s).count, 1)
      t.expect(notices(s).first?.contains("full history") == true, notices(s).first ?? "no notice")

      // The copy is the chat's own: the next time it loads like any other.
      s.shutdown()
      try? FileManager.default.removeItem(atPath: pidfile + ".log")
      s.connect()
      t.expect(rig.wait { s.isConnected }, "copy reopens")
      t.eq(calls(pidfile), ["session/load"])
      t.eq(notices(s).count, 1)
    }

    // Released within a moment (this chat's own old process): the same session, no copy.
    do {
      let (s, pidfile) = chat(["--fork", "--busy-once"])
      defer { s.terminateNow() }
      mark(pidfile + ".busy")
      s.connect()
      t.expect(rig.wait { s.isConnected }, "loads once released")
      t.eq(s.thread.acpSessionID, "s1")
      t.eq(calls(pidfile), ["session/load", "session/load"])
      t.eq(notices(s), [])
    }

    // The copy can't be loaded, which closes it: another one takes its place and answers.
    do {
      let (s, pidfile) = chat(["--fork", "--no-load-copy"])
      defer { s.terminateNow() }
      mark(pidfile + ".busy")
      s.send("again")
      t.expect(rig.wait { !s.isBusy && s.items.last?.kind == .assistant && said(s).count == 2 }, "second copy answers")
      t.eq(s.lastError, nil)
      t.eq(s.thread.acpSessionID, "s1-copy2")
      t.eq(said(s), ["hello", "again"])
      t.expect(notices(s).last?.contains("aren't shown") == true)
    }

    // Stopping the chat while it waits or copies leaves no process, and the session as it was.
    for slowFork in [false, true] {
      let (s, pidfile) = chat(["--fork"])
      mark(pidfile + ".busy")
      if slowFork { mark(pidfile + ".slowfork") }
      s.connect()
      let until = slowFork ? "session/fork" : "session/load"
      t.expect(rig.wait { calls(pidfile).last == until }, "reached \(until)")
      let pid = s.agentPID
      s.shutdown()
      t.expect(pid != nil && rig.wait { !FakeAgentRig.alive(pid) }, "agent stopped")
      rig.wait(1.2) { false }
      t.eq(s.thread.acpSessionID, "s1")
      t.eq(calls(pidfile).last, until)
      t.eq(notices(s), [])
      t.expect(!s.isConnected && s.status != .error)
    }

    // It can't be copied: the session is kept, the prompt waits for Retry, and that works once
    // the session is free. Never an empty session in its place.
    for flags in [["--fork"], []] {
      let (s, pidfile) = chat(flags)
      defer { s.terminateNow() }
      mark(pidfile + ".busy")
      mark(pidfile + ".nofork")
      s.send("again")
      t.expect(rig.wait { s.status == .error }, "in use and not copied is an error")
      t.eq(s.thread.acpSessionID, "s1")
      t.expect(!calls(pidfile).contains("session/new"), "no empty session")
      t.expect(s.lastError?.contains("open in another app") == true, s.lastError ?? "nil")
      try? FileManager.default.removeItem(atPath: pidfile + ".busy")
      guard let id = s.retryItemID else { t.expect(false, "Retry is offered"); continue }
      s.retry(errorID: id)
      t.expect(rig.wait { s.status == .idle && s.items.last?.kind == .assistant }, "Retry answers")
      t.eq(s.thread.acpSessionID, "s1")
    }

    // A session that is really gone still starts over, and says so.
    do {
      let (s, pidfile) = chat(["--fork"])
      defer { s.terminateNow() }
      mark(pidfile + ".gone")
      s.connect()
      t.expect(rig.wait { s.isConnected }, "starts over")
      t.eq(calls(pidfile), ["session/load", "session/new"])
      t.expect(notices(s).last?.contains("Started a new one") == true)
    }
  }
}
