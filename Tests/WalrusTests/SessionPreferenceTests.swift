import Foundation
import WalrusCore

/// Matching requested models / effort levels to what agents advertise, and
/// re-applying the chosen ones on reconnect.
func sessionPreferenceTests(_ t: T) throws {
  // Each agent's effort option has a different id but the same category.
  func effortOption(_ id: String) -> SessionSetting {
    SessionSetting(
      id: id, name: id == "effort" ? "Effort" : "Reasoning", current: "high",
      choices: ["low", "medium", "high"].map { SessionChoice(id: $0, name: $0.capitalized) },
      category: "thought_level")
  }
  let fast = SessionSetting(
    id: "fast", name: "Fast", current: "off",
    choices: [SessionChoice(id: "off", name: "Off"), SessionChoice(id: "on", name: "On")],
    category: "speed")
  for id in ["effort", "reasoning_effort", "thought_level"] {
    let settings = [fast, effortOption(id)]
    t.eq(ThreadSession.matchSetting("effort", in: settings)?.id, id)
    t.eq(ThreadSession.matchSetting("Reasoning Effort", in: settings)?.id, id)
    t.eq(ThreadSession.matchSetting(id, in: settings)?.id, id)
  }
  t.eq(ThreadSession.matchSetting("speed", in: [fast])?.id, "fast")  // by category
  t.eq(ThreadSession.matchSetting("effort", in: [fast])?.id, nil)
  t.eq(ThreadSession.matchSetting("", in: [fast])?.id, nil)

  let models = [
    SessionChoice(id: "opus", name: "Opus"),
    SessionChoice(id: "claude-sonnet-5", name: "Claude Sonnet 5"),
    SessionChoice(id: "gpt-6.2-sol", name: "GPT-6.2 Sol"),
  ]
  t.eq(ThreadSession.matchChoice("opus", in: models), "opus")
  t.eq(ThreadSession.matchChoice("OPUS", in: models), "opus")
  t.eq(ThreadSession.matchChoice("Claude Sonnet 5", in: models), "claude-sonnet-5")
  t.eq(ThreadSession.matchChoice("gpt-6.2-SOL", in: models), "gpt-6.2-sol")
  t.eq(ThreadSession.matchChoice("haiku", in: models), nil)
  t.eq(ThreadSession.matchChoice("--", in: models), nil)

  // Old state files have no `settings`.
  let legacy = #"{"id":"6B1C1F43-7A55-4A8E-9C55-2B1E8E0F5A11","projectID":"6B1C1F43-7A55-4A8E-9C55-2B1E8E0F5A12","agent":"claude","title":"t","cwd":"/tmp","isWorktree":false,"created":0,"updated":0,"archived":false}"#
  let decoded = try JSONDecoder().decode(ThreadInfo.self, from: Data(legacy.utf8))
  t.eq(decoded.settings, nil)

  MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else { return print("  (skipped: no python3)") }
    defer { rig.cleanup() }
    @MainActor func lastText(_ s: ThreadSession) -> String? { s.items.last { $0.kind == .assistant }?.text }

    // A user thread's effort choice survives a reconnect (it used to reset).
    do {
      let (s, _) = rig.session()
      var ends = 0
      s.onTurnEnd = { _, _ in ends += 1 }
      s.connect()
      t.expect(rig.wait { s.isConnected && s.status == .idle }, "connect")
      t.eq(s.effortSetting?.id, "reasoning_effort")
      s.setSetting("reasoning_effort", value: "high")
      t.expect(rig.wait { s.thread.settings?["reasoning_effort"] == "high" }, "effort saved")
      s.shutdown()
      s.send("opts")
      t.expect(rig.wait { ends == 1 }, "turn after reconnect")
      t.eq(lastText(s), "model=small effort=high")
      s.shutdown()
    }

    // A stale saved effort on a user thread is dropped quietly; the turn runs.
    do {
      let (s, _) = rig.session()
      s.updateThread { $0.settings = ["effort": "ultra"] }
      var ends = 0
      s.onTurnEnd = { _, _ in ends += 1 }
      s.send("opts")
      t.expect(rig.wait { ends == 1 }, "turn with stale effort")
      t.eq(lastText(s), "model=small effort=low")
      t.eq(s.thread.settings, nil)
      t.eq(s.status, .idle)
      s.shutdown()
    }

    @MainActor func apply(
      _ s: ThreadSession, model: String? = nil, mode: String? = nil, _ settings: [String: String] = [:]
    ) -> String? {
      var failed: String?
      var finished = false
      Task {
        do { try await s.applyRequestedOptions(model: model, mode: mode, settings: settings) } catch {
          failed = error.localizedDescription
        }
        finished = true
      }
      t.expect(rig.wait { finished }, "apply returned")
      return failed
    }

    // A connected agent with no modes (Grok) takes a live generic "auto" as a no-op and
    // publishes no mode, but still refuses full-access.
    do {
      let (s, _) = rig.session(flags: ["--no-modes"], mode: "auto", subagent: true)
      var ends = 0
      s.onTurnEnd = { _, _ in ends += 1 }
      s.send("hello")
      t.expect(rig.wait { ends == 1 }, "mode-less turn")
      t.eq(s.currentMode, nil)
      t.eq(apply(s, mode: "auto"), nil)
      t.eq(s.currentMode, nil)
      t.eq(s.thread.mode, nil)
      t.expect(apply(s, mode: "full-access") != nil, "full-access refused")
      s.shutdown()
    }
    // After a refused full-access holds the queue, a generic "auto" releases it; a request
    // that fails validation elsewhere leaves the saved mode alone.
    do {
      let (s, _) = rig.session(flags: ["--no-modes"], mode: "full-access", subagent: true)
      s.send("hello")
      t.expect(rig.wait { s.lastError != nil }, "full-access refused at connect")
      t.expect(apply(s, model: "nope", mode: "auto") != nil, "bad model refused")
      t.eq(s.thread.mode, "full-access")
      var ends = 0
      s.onTurnEnd = { _, _ in ends += 1 }
      t.eq(apply(s, mode: "auto"), nil)
      t.expect(!s.modeRestoreFailed)
      s.send("hello")
      t.expect(rig.wait { ends == 1 }, "follow-up runs after auto")
      t.eq(s.thread.mode, nil)
      s.shutdown()
    }

    // A mode change abandoned by a disconnect must not wedge later prompts
    // (its stale completion used to drive the pending-mode count negative).
    do {
      let (s, _) = rig.session()
      var ends = 0
      s.onTurnEnd = { _, _ in ends += 1 }
      s.connect()
      t.expect(rig.wait { s.isConnected && s.status == .idle }, "connect")
      s.setMode("slow")
      s.shutdown()
      rig.wait(0.8) { false }  // let the abandoned set_mode finish
      s.send("hi")
      t.expect(rig.wait { ends == 1 }, "prompt after abandoned mode change")
      s.shutdown()
    }

    // Model + effort, then a model without that effort: the saved effort follows
    // what the agent moved to, so a reconnect doesn't ask for a missing level.
    do {
      let (s, _) = rig.session(subagent: true)
      s.connect()
      t.expect(rig.wait { s.isConnected && s.status == .idle }, "connect")
      t.eq(apply(s, model: "big", ["effort": "max"]), nil)
      t.eq(s.thread.settings, ["reasoning_effort": "max"])
      t.eq(apply(s, model: "small"), nil)
      t.eq(s.thread.settings, ["reasoning_effort": "high"])

      // A level the new model lacks is refused and the old model is put back.
      t.eq(apply(s, model: "big", ["effort": "max"]), nil)
      let refused = apply(s, model: "small", ["effort": "max"])
      t.expect(refused?.contains("offered: low, high") == true, refused ?? "nil")
      t.eq(s.currentModel, "big")
      t.eq(s.effortSetting?.current, "max")

      // While stopped, an "effort" request replaces the saved option-id key.
      s.shutdown()
      t.eq(apply(s, ["effort": "low"]), nil)
      t.eq(s.thread.settings, ["reasoning_effort": "low"])
      var ends = 0
      s.onTurnEnd = { _, _ in ends += 1 }
      s.send("opts")
      t.expect(rig.wait { ends == 1 }, "turn after reconnect")
      t.eq(lastText(s), "model=big effort=low")
      s.shutdown()
    }

    do {
      let (session, _) = rig.session(flags: ["--legacy-models"])
      var observed: [String: [String]] = [:]
      session.onOptionsChange = { changed in
        if let model = changed.currentModel { observed[model] = changed.effortSetting?.choices.map(\.id) }
      }
      session.connect()
      t.expect(rig.wait { session.isConnected && session.status == .idle }, "legacy-model agent connects")
      t.eq(observed["small"], ["low", "high"])
      session.setModel("big")
      t.expect(rig.wait { observed["big"] == ["low", "high", "max"] }, "model switch refreshes model-specific efforts")
      session.setSetting("reasoning_effort", value: "max")
      t.expect(rig.wait { session.thread.settings?["reasoning_effort"] == "max" }, "newly offered effort applies")
      session.setModel("small")
      t.expect(rig.wait { session.thread.settings?["reasoning_effort"] == "high" }, "agent's new effort is saved")
      t.eq(session.effortSetting?.choices.map(\.id), ["low", "high"])
      session.shutdown()
    }

    // applyRequestedOptions validates before touching anything.
    do {
      let (s, _) = rig.session(subagent: true)
      s.connect()
      t.expect(rig.wait { s.isConnected && s.status == .idle }, "connect")
      var failed: String?
      var finished = false
      Task {
        do {
          try await s.applyRequestedOptions(model: "huge", settings: ["effort": "high"])
        } catch { failed = error.localizedDescription }
        finished = true
      }
      t.expect(rig.wait { finished }, "apply returned")
      t.expect(failed?.contains("offered: small, big") == true, failed ?? "nil")
      t.eq(s.effortSetting?.current, "low")  // effort untouched by the failed request
      s.shutdown()
    }
  }
}
