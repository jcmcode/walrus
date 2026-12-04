import Foundation
import WalrusCore

func handoffSummarizerTests(_ t: T) throws {
  MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return t.fail("python3 required") }
    defer { rig.cleanup() }
    @MainActor func run(
      _ prompt: String, flags: [String] = ["--plan"], timeout: Duration = .seconds(10),
      cancel: Bool = false, modeUpdate: JSON? = nil, reply: String? = nil, failure: String? = nil
    ) {
      let (session, pidFile) = rig.session(flags: flags)
      var sent = 0
      session.onTrace = { incoming, line in
        if !incoming, (try? JSON.parse(Data(line.utf8)))?["method"]?.string == "session/prompt" { sent += 1 }
      }
      var done = false
      var result: String?
      var error: Error?
      let job = Task {
        defer { done = true }
        do {
          result = try await HandoffSummary.run(
            session: session, prompt: prompt, sourceDirectory: rig.dir.path, timeout: timeout)
        } catch let e { error = e }
      }
      if let modeUpdate {
        t.expect(rig.wait { sent > 0 })
        session.handleUpdate("s1", modeUpdate)
      }
      if cancel {
        t.expect(rig.wait { sent > 0 })
        job.cancel()
      }
      t.expect(rig.wait { done }, "summarizer settled")
      t.eq(result, reply)
      if cancel { t.expect(error is CancellationError) }
      else if let failure { t.expect(error?.localizedDescription.contains(failure) == true, "\(String(describing: error))") }
      else { t.expect(error == nil) }
      t.expect(!session.isConnected)
      t.expect(!session.isBusy)
      if flags.isEmpty { t.eq(sent, 0) }
      if flags.contains("--linger") {
        let pid = (try? String(contentsOfFile: pidFile, encoding: .utf8)).flatMap(Int32.init)
        t.expect(pid != nil && !FakeAgentRig.alive(pid), "helper must be reaped before the draft releases it")
      }
    }
    run("brief", reply: "pong mode=plan")
    run("brief", flags: ["--plan", "--ignore-term", "--linger"], reply: "pong mode=plan")
    run("brief", flags: ["--no-modes", "--ignore-term", "--linger"], failure: "no read-only mode")
    run("perm2", reply: "a=deny,7=deny")
    run("brief", flags: [], failure: "no read-only mode")
    run("empty", failure: "empty brief")
    run("partial", failure: "max_tokens")
    run("crash", failure: "boom crash")
    run("sleep", timeout: .milliseconds(100), failure: "timed out")
    run("sleep", cancel: true)
    run("sleep", modeUpdate: ["sessionUpdate": "current_mode_update", "currentModeId": "auto"],
      failure: "left read-only mode")
    run("sleep", modeUpdate: ["sessionUpdate": "config_option_update",
      "configOptions": [["id": "mode", "category": "mode", "currentValue": "auto"]]],
      failure: "left read-only mode")
  }
}
