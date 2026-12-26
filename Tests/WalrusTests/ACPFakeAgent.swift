import Foundation
import WalrusCore

/// A scriptable stand-in ACP agent (Python) for ThreadSession robustness tests.
/// argv: <pidfile> [--ignore-term] [--linger]. Prompt text picks the behavior:
/// "reject" refuses one prompt, "crash" exits mid-turn, "closein" and "closeout"
/// close one side of the transport while the process stays alive, "perm2"
/// asks two permissions (ids "a" and 7) and echoes the answers, "count" reports
/// how many prompts it has received, "opts" reports "model=<m> effort=<e>";
/// "crashonce" exits mid-turn the first time and replies "recovered" after that;
/// --image advertises inline images; --log appends each method received to <pidfile>.log;
/// --steer advertises `_session/steering`: "hold" then waits for one steer and answers
/// "steered=<text>" (a steer "refuse" is refused and the turn answers "held"), and a steer
/// that arrives between turns gets `promptRequired` (a `<pidfile>.steer` file does the same as --steer);
/// a `<pidfile>.busy` file makes loading "s1" fail as open in another client (--busy-once: only
/// the first time), --fork advertises `session/fork`, which a `<pidfile>.nofork` file refuses,
/// --no-load-copy refuses to load a copy and closes it, as codex-acp does, a `<pidfile>.slowfork`
/// file makes copying take a second, and `<pidfile>.gone` makes every load fail;
/// "hang" never answers, not even a Stop; "background" ends its turn with a background subagent
/// running, "bgdenied" fails to launch one, "subfail" is refused with a foreground one running; a `<pidfile>.hang` file makes
/// `initialize` hang and --no-load can't load sessions;
/// "drip" streams one reply in two chunks a second apart;
/// anything else replies "pong mode=<mode>". set_mode "bad" fails (and
/// "full-access" with --refuse-full), "slow" answers; --no-modes advertises no modes (Grok)
/// after 0.5s. Config options: `model` ("small" / "big", named "Small Model" /
/// "Big Model") and `reasoning_effort` (thought_level: low, high, plus "max" on big).
let fakeAgentScript = #"""
import sys, os, json, time, signal
pidfile = sys.argv[1]
if "--ignore-term" in sys.argv: signal.signal(signal.SIGTERM, signal.SIG_IGN)
open(pidfile, "w").write(str(os.getpid()))
mode = "manual" if "--manual" in sys.argv else "auto"
offered_modes = ["manual", "safe"] if mode == "manual" else ["auto", "safe", "bad", "slow", "full-access"]
if "--refuse-auto" in sys.argv: offered_modes.append("auto")
if "--plan" in sys.argv: offered_modes.append("plan")
closed = set(); forks = 0; prompts = 0; model = "small"; effort = "low"
legacy_models = "--legacy-models" in sys.argv
def config():
    levels = ["low", "high"] + (["max"] if model == "big" else [])
    options = [
        {"id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": model,
         "options": [{"value": "small", "name": "Small Model"}, {"value": "big", "name": "Big Model"}]},
        {"id": "reasoning_effort", "name": "Reasoning Effort", "category": "thought_level", "type": "select",
         "currentValue": effort, "options": [{"value": v, "name": v.title()} for v in levels]}]
    return options[1:] if legacy_models else options
MODES = {"availableModes": [{"id": m, "name": m.title()} for m in offered_modes]}
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def reply(i, result): send({"jsonrpc": "2.0", "id": i, "result": result})
def chunk(sid, text):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}})
while True:
    line = sys.stdin.readline()
    if not line:
        if "--linger" in sys.argv: time.sleep(30)
        break
    m = json.loads(line); meth = m.get("method"); p = m.get("params") or {}
    if "--log" in sys.argv:
        with open(pidfile + ".log", "a") as f: f.write("%s\n" % meth)
    if meth == "initialize":
        if os.path.exists(pidfile + ".hang"): time.sleep(60)
        caps = {"loadSession": "--no-load" not in sys.argv}
        caps["promptCapabilities"] = {"image": "--image" in sys.argv, "embeddedContext": "--embedded" in sys.argv}
        res = {"protocolVersion": 1, "agentCapabilities": caps}
        if "--fork" in sys.argv: caps["sessionCapabilities"] = {"fork": {}}
        if "--steer" in sys.argv or os.path.exists(pidfile + ".steer"): res["_meta"] = {"steering": {"supported": True}}
        if "--claude" in sys.argv: res["agentInfo"] = {"name": "@agentclientprotocol/claude-agent-acp", "version": "0.113.0"}
        if "--codex" in sys.argv: res["agentInfo"] = {"name": "@agentclientprotocol/codex-acp", "version": "2.12.1"}
        reply(m["id"], res)
    elif meth == "session/load" and p["sessionId"] == "s1" and os.path.exists(pidfile + ".busy"):
        if "--busy-once" in sys.argv: os.remove(pidfile + ".busy")
        send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32600, "message": "in use", "data": {
            "reason": "thread_active_writer", "details": "thread s1 already has an active writer"}}})
    elif meth == "session/load" and "--no-load-copy" in sys.argv and p["sessionId"].startswith("s1-copy"):
        closed.add(p["sessionId"])
        send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32000, "message": "load refused"}})
    elif meth == "session/load" and os.path.exists(pidfile + ".gone"):
        send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32002, "message": "Session not found"}})
    elif meth == "session/fork":
        if os.path.exists(pidfile + ".nofork"):
            send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32000, "message": "fork refused"}})
        else:
            forks += 1
            if os.path.exists(pidfile + ".slowfork"): time.sleep(1)
            reply(m["id"], {"sessionId": p["sessionId"] + "-copy" + ("" if forks == 1 else str(forks)),
                            "configOptions": config(), "modes": dict(MODES, currentModeId=mode)})
    elif meth == "session/prompt" and p["sessionId"] in closed:
        send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32002, "message": "Session not found"}})
    elif meth in ("session/new", "session/load"):
        if "--gate-session" in sys.argv:
            while not os.path.exists(pidfile + ".ready"): time.sleep(0.01)
        if meth == "session/load" and "--replay" in sys.argv and os.path.exists(pidfile + ".history"):
            with open(pidfile + ".history") as f:
                for n, line in enumerate(f):
                    prompt = json.loads(line)
                    for block in prompt:
                        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": p["sessionId"],
                            "update": {"sessionUpdate": "user_message_chunk", "messageId": str(n), "content": block}}})
                    chunk(p["sessionId"], "pong mode=auto")
        res = {"sessionId": p.get("sessionId", "s1"), "configOptions": config()}
        if "--no-modes" not in sys.argv: res["modes"] = dict(MODES, currentModeId=mode)
        if legacy_models:
            res["models"] = {"currentModelId": model, "availableModels": [
                {"modelId": value, "name": value.title()} for value in ("small", "big")]}
        reply(m["id"], res)
    elif meth in ("session/set_config_option", "session/set_model"):
        if meth == "session/set_model" or p["configId"] == "model":
            model = p.get("modelId", p.get("value"))
            if model != "big" and effort == "max": effort = "high"
        else: effort = p["value"]
        reply(m["id"], {"configOptions": config()})
    elif meth == "session/set_mode":
        if p["modeId"] == "bad" or (p["modeId"] == "auto" and "--refuse-auto" in sys.argv) \
                or (p["modeId"] == "full-access" and "--refuse-full" in sys.argv):
            send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32000, "message": "mode refused"}})
        else:
            if p["modeId"] == "slow": time.sleep(0.5)
            mode = p["modeId"]; reply(m["id"], {})
    elif meth == "_session/steering":
        reply(m["id"], {"outcome": "promptRequired", "reason": "noRunningTurn"})
    elif meth == "session/prompt":
        prompts += 1
        if "--replay" in sys.argv:
            with open(pidfile + ".history", "a") as f: f.write(json.dumps(p["prompt"]) + "\n")
        said = [b for b in p["prompt"] if not b.get("text", "").startswith("<walrus-handoff>")]
        text = said[0].get("text", ""); sid = p["sessionId"]
        if text == "crash":
            sys.stderr.write("boom crash\n"); sys.stderr.flush(); os._exit(9)
        elif text == "crashonce" and not os.path.exists(pidfile + ".crashed"):
            open(pidfile + ".crashed", "w").close(); os._exit(9)
        elif text == "crashonce":
            chunk(sid, "recovered"); reply(m["id"], {"stopReason": "end_turn"})
        elif text == "hang":
            time.sleep(60)
        elif text in ("background", "bgdenied", "subfail"):
            background = text != "subfail"
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "tool_call", "toolCallId": text, "title": "Task", "status": "pending",
                "_meta": {"claudeCode": {"toolName": "Agent"}},
                "rawInput": {"description": text, "prompt": "p", "run_in_background": background}}}})
            if text == "bgdenied": send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid,
                "update": {"sessionUpdate": "tool_call_update", "toolCallId": text, "status": "failed"}}})
            if background: reply(m["id"], {"stopReason": "end_turn"})
            else: send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32000, "message": "usage limit"}})
        elif text == "reject":
            send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32000, "message": "prompt refused"}})
        elif text == "closein":
            os.close(0)
            reply(m["id"], {"stopReason": "end_turn"})
            time.sleep(30)
            break
        elif text == "closeout":
            sys.stdout.close(); os.close(1); time.sleep(30)
        elif text == "perm2":
            got = {}
            for pid in ["a", 7]:
                send({"jsonrpc": "2.0", "id": pid, "method": "session/request_permission", "params": {"sessionId": sid, "toolCall": {"toolCallId": "tc-%s" % pid, "title": "Do %s" % pid}, "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"}, {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]}})
            for _ in range(2):
                r = json.loads(sys.stdin.readline())
                got[str(r["id"])] = r["result"]["outcome"].get("optionId", "cancelled")
            chunk(sid, "a=%s,7=%s" % (got.get("a"), got.get("7")))
            reply(m["id"], {"stopReason": "end_turn"})
        elif text == "hold":
            later = []  # settings asked for mid-turn are answered once it is over
            while True:
                r = json.loads(sys.stdin.readline())
                if r.get("method") == "session/cancel":
                    reply(m["id"], {"stopReason": "cancelled"}); break
                if r.get("method") == "session/set_mode": later.append(r)
                if r.get("method") != "_session/steering": continue
                said = r["params"]["prompt"][0].get("text", "")
                if said == "refuse":
                    send({"jsonrpc": "2.0", "id": r["id"], "error": {"code": -32000, "message": "not now"}})
                    chunk(sid, "held")
                else:
                    if "--replay" in sys.argv:
                        with open(pidfile + ".history", "a") as f: f.write(json.dumps(r["params"]["prompt"]) + "\n")
                    reply(r["id"], {"outcome": "injected"}); chunk(sid, "steered=%s" % said)
                reply(m["id"], {"stopReason": "end_turn"}); break
            for r in later: mode = r["params"]["modeId"]; reply(r["id"], {})
        elif text == "drip":
            chunk(sid, "drip one "); time.sleep(1.0); chunk(sid, "drip two")
            reply(m["id"], {"stopReason": "end_turn"})
        elif text == "empty":
            reply(m["id"], {"stopReason": "end_turn"})
        elif text == "partial":
            chunk(sid, "incomplete brief"); reply(m["id"], {"stopReason": "max_tokens"})
        elif text == "opts":
            chunk(sid, "model=%s effort=%s" % (model, effort)); reply(m["id"], {"stopReason": "end_turn"})
        elif text == "count":
            chunk(sid, "prompts=%d" % prompts); reply(m["id"], {"stopReason": "end_turn"})
        elif text == "sleep":
            time.sleep(2.5)
            chunk(sid, "woke"); reply(m["id"], {"stopReason": "end_turn"})
        else:
            chunk(sid, "pong mode=%s" % mode); reply(m["id"], {"stopReason": "end_turn"})
"""#

@MainActor
final class FakeAgentRig {
  let dir: URL
  let script: URL
  let python: String
  var pidCounter = 0

  init?() {
    guard let py = Shell.which("python3") else { return nil }
    python = py
    dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-fake-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    script = dir.appendingPathComponent("fake_agent.py")
    try? fakeAgentScript.write(to: script, atomically: true, encoding: .utf8)
  }

  func cleanup() { try? FileManager.default.removeItem(at: dir) }

  /// A fresh session plus the pidfile its agent will write.
  func session(flags: [String] = [], mode: String? = nil, subagent: Bool = false) -> (ThreadSession, String) {
    pidCounter += 1
    let pidfile = dir.appendingPathComponent("agent-\(pidCounter).pid").path
    let spec = AgentSpec(id: "fake", name: "Fake", command: [python, script.path, pidfile] + flags)
    var info = ThreadInfo(projectID: UUID(), agent: "fake", cwd: dir.path)
    info.mode = mode
    if subagent { info.parentThreadID = UUID() }
    return (ThreadSession(thread: info, spec: spec), pidfile)
  }

  /// Spin the main run loop until `cond` holds or `timeout` passes.
  @discardableResult
  func wait(_ timeout: TimeInterval = 10, _ cond: () -> Bool) -> Bool {
    spin(timeout, until: cond)
  }

  static func alive(_ pid: Int32?) -> Bool {
    guard let pid else { return false }
    return kill(pid, 0) == 0
  }
}

/// Runs `body` on the main actor with the scripted fake agent. Without python3 that is a
/// failure, or with `optional` only a note.
func withFakeAgent(_ t: T, optional: Bool = false, _ body: @MainActor (FakeAgentRig) throws -> Void) rethrows {
  try MainActor.assumeIsolated {
    guard let rig = FakeAgentRig() else {
      return optional ? print("  (skipped: no python3)") : t.fail("python3 required")
    }
    defer { rig.cleanup() }
    try body(rig)
  }
}

func acpRobustnessTests(_ t: T) throws {
  withFakeAgent(t, optional: true) { rig in
    @MainActor func lastText(_ s: ThreadSession) -> String? { s.items.last { $0.kind == .assistant }?.text }

    // A prompt error is reported before its queued successors run on the same connection.
    do {
      let (s, _) = rig.session(subagent: true)
      defer { s.terminateNow() }
      var events: [String] = []
      s.onError = { [unowned s] _, msg in
        events.append(msg)
        t.eq(s.status, .error)
        t.eq(s.lastError, msg)
        t.eq(s.items.last?.kind, .error)
        t.expect(s.isConnected)
        t.eq(s.queued, ["hello", "count"])
      }
      s.onTurnEnd = { [unowned s] _, reason in
        events.append(lastText(s) ?? "")
        t.eq(reason, "end_turn")
        t.eq(s.status, .idle)
        t.eq(s.lastError, nil)
      }
      s.send("reject")
      s.send("hello")
      s.send("count")
      t.expect(rig.wait { events.count == 3 }, "queued turns progress after a refusal")
      t.eq(events, ["prompt refused", "pong mode=auto", "prompts=3"])
      t.expect(!s.isBusy && s.queued.isEmpty)
    }

    // An agent with no modes (Grok) runs a subagent asked for generic "auto" on its default,
    // but still refuses a full-access request it has nothing to map to.
    do {
      let (s, _) = rig.session(flags: ["--no-modes"], mode: "auto", subagent: true)
      defer { s.terminateNow() }
      var ended = false
      s.onTurnEnd = { _, _ in ended = true }
      s.send("hello")
      t.expect(rig.wait { ended || s.lastError != nil }, "auto on a mode-less agent settles")
      t.eq(s.lastError, nil)
      t.eq(lastText(s), "pong mode=auto")
      t.eq(s.thread.mode, nil)
    }
    do {
      let (s, _) = rig.session(flags: ["--no-modes"], mode: "full-access", subagent: true)
      defer { s.terminateNow() }
      s.send("hello")
      t.expect(rig.wait { s.lastError != nil }, "full-access on a mode-less agent is refused")
      t.expect(s.lastError?.contains("wasn't started") == true)
    }

    // A failed write is fatal even when the adapter process is still alive. Waiters
    // must see the empty queue and disconnected state in the error callback itself.
    do {
      let (s, _) = rig.session(subagent: true)
      defer { s.terminateNow() }
      var events: [String] = []
      var pid: Int32?
      s.onTurnEnd = { [unowned s] _, reason in
        pid = s.agentPID
        events.append(reason ?? "")
        t.eq(s.queued, ["count", "hello"])
      }
      s.onError = { [unowned s] _, _ in
        events.append("error")
        t.eq(s.status, .error)
        t.expect(!s.isBusy && !s.isConnected && s.queued.isEmpty)
      }
      s.send("closein")
      s.send("count")
      s.send("hello")
      t.expect(rig.wait { events.contains("error") }, "closed input settles queued turns")
      t.expect(pid != nil && rig.wait { !FakeAgentRig.alive(pid) }, "broken adapter stopped")
      t.eq(events, ["end_turn", "error"])
      t.eq(s.items.filter { $0.kind == .error }.count, 1)
    }

    // #4: crash mid-prompt reports once, unwedges, and a later send reconnects.
    do {
      let (s, _) = rig.session()
      var errors = 0
      var ends = 0
      s.onError = { _, _ in errors += 1 }
      s.onTurnEnd = { _, _ in ends += 1 }
      s.send("crash")
      t.expect(rig.wait { s.status == .error }, "crash -> error")
      rig.wait(0.3) { false }
      t.eq(errors, 1)
      t.eq(s.items.filter { $0.kind == .error }.count, 1)
      t.expect(s.lastError?.contains("boom crash") == true, s.lastError ?? "nil")
      t.expect(!s.isBusy && !s.isConnected)
      s.send("hello")
      t.expect(rig.wait { ends == 1 }, "turn after reconnect")
      t.eq(lastText(s), "pong mode=auto")
      t.eq(s.status, .idle)
      s.shutdown()
    }

    // #1: saved mode can't be restored -> prompts held, picker shows confirmed mode.
    do {
      let (s, _) = rig.session(mode: "bad")
      var ends = 0
      s.onTurnEnd = { _, _ in ends += 1 }
      s.send("hi")
      t.expect(rig.wait { s.modeRestoreFailed && s.status == .error }, "mode restore failure")
      rig.wait(0.3) { false }
      t.eq(s.queued, ["hi"])
      t.eq(ends, 0)
      t.eq(s.currentMode, "auto")
      t.expect(s.items.contains { $0.kind == .error && $0.text.contains("on hold") })
      s.setMode("safe")
      t.expect(rig.wait { ends == 1 }, "held prompt runs after picking a mode")
      t.eq(lastText(s), "pong mode=safe")
      t.expect(!s.modeRestoreFailed)
      t.eq(s.thread.mode, "safe")
      // A refused change reverts the picker and keeps the saved preference.
      s.setMode("bad")
      t.eq(s.currentMode, "bad")  // optimistic
      t.expect(rig.wait { s.currentMode == "safe" }, "reverted")
      t.eq(s.thread.mode, "safe")
      t.expect(s.items.contains { $0.text.hasPrefix("Couldn't change mode") })
      // A prompt sent during a mode change runs after it, in the new mode.
      s.setMode("slow")
      s.send("after")
      t.expect(rig.wait { ends == 2 }, "turn after slow mode change")
      t.eq(lastText(s), "pong mode=slow")
      s.shutdown()
    }

    // A requested mode named by intent/case resolves to the agent's id and runs.
    do {
      let (s, _) = rig.session(mode: "Full Access", subagent: true)
      var ends = 0
      s.onTurnEnd = { _, _ in ends += 1 }
      s.send("hi")
      t.expect(rig.wait { ends == 1 }, "fuzzy mode match runs the task")
      t.eq(lastText(s), "pong mode=full-access")
      t.eq(s.thread.mode, "full-access")
      t.eq(s.modes.map(\.id), ["auto", "full-access"])  // subagents: auto or full access only
      s.shutdown()
    }

    // A subagent's saved mode that subagents no longer get (an old manual / plan
    // pick) falls back to auto instead of stalling.
    do {
      let (s, _) = rig.session(mode: "safe", subagent: true)
      var ends = 0
      s.onTurnEnd = { _, _ in ends += 1 }
      s.send("hi")
      t.expect(rig.wait { ends == 1 }, "legacy subagent mode runs in auto")
      t.eq(lastText(s), "pong mode=auto")
      t.eq(s.thread.mode, nil)  // cleared; the agent was already in auto
      t.eq(s.currentMode, "auto")
      s.shutdown()
    }


    // A subagent asked for a mode the agent lacks fails fast and settles,
    // instead of holding its task for a human who isn't there.
    do {
      let (s, _) = rig.session(mode: "read-only", subagent: true)
      var errors = 0
      var ends = 0
      s.onError = { _, _ in errors += 1 }
      s.onTurnEnd = { _, _ in ends += 1 }
      s.send("hi")
      t.expect(rig.wait { s.status == .error }, "unknown subagent mode -> error")
      rig.wait(0.3) { false }
      t.eq(s.queued, [])
      t.eq(ends, 0)
      t.eq(errors, 1)
      t.expect(!s.isBusy)
      t.expect(s.modeRestoreFailed)  // send_to_agent rejects follow-ups on this
      t.expect(s.lastError?.contains("offers: auto, full-access") == true, s.lastError ?? "nil")
      // Picking a valid mode recovers it and clears the error.
      s.setMode("full-access")
      t.expect(rig.wait { !s.modeRestoreFailed && s.status == .idle }, "recovers after a valid mode")
      t.eq(s.lastError, nil)
      s.shutdown()
    }

    // #3: two permission prompts are answered in order, each surfaced once.
    do {
      let (s, _) = rig.session()
      var asks: [String] = []
      var ends = 0
      s.onTurnEnd = { _, _ in ends += 1 }
      s.onNeedsInput = { _ in
        guard let p = s.permission else { return }
        asks.append(p.id)
        DispatchQueue.main.async {
          if asks.first == p.id {
            s.respond(optionID: "bogus")  // not an option: ignored
            t.eq(s.permission?.id, p.id)
            s.respond(optionID: "allow")
          } else {
            s.respond(promptID: p.id, optionID: "deny")
            s.respond(promptID: p.id, optionID: "deny")  // already answered: ignored
          }
        }
      }
      s.send("perm2")
      t.expect(rig.wait { ends == 1 }, "perm turn ended")
      // The session's own ids, not the adapter's request ids ("a" and 7).
      t.expect(asks.count == 2 && Set(asks).count == 2 && asks.allSatisfy { UUID(uuidString: $0) != nil })
      t.eq(lastText(s), "a=allow,7=deny")
      t.eq(s.permission, nil)
      s.shutdown()
    }

    // #5: cancel before the prompt is written drops it (never sent).
    do {
      let (s, _) = rig.session()
      var reasons: [String?] = []
      s.onTurnEnd = { _, r in reasons.append(r) }
      s.connect()
      t.expect(rig.wait { s.isConnected }, "connected")
      s.send("dropped")
      s.cancel()
      t.expect(rig.wait { reasons.count == 1 }, "dropped turn ended")
      t.eq(reasons.first ?? nil, "cancelled")
      s.send("count")
      t.expect(rig.wait { reasons.count == 2 }, "count turn")
      t.eq(lastText(s), "prompts=1")
      s.shutdown()
    }

    // #6: shutdown right after connect never leaves a process behind.
    do {
      let (s, pidfile) = rig.session()
      s.connect()
      s.shutdown()
      rig.wait(1) { false }
      t.expect(!FileManager.default.fileExists(atPath: pidfile), "agent never spawned")
      t.eq(s.status, .idle)
      t.expect(!s.isConnected)
    }

    // #9: a setter completing after shutdown doesn't touch the transcript.
    do {
      let (s, _) = rig.session()
      s.connect()
      t.expect(rig.wait { s.isConnected }, "connected")
      s.setMode("slow")
      s.shutdown()
      var saves = 0
      s.onItemsChange = { _ in saves += 1 }
      let before = s.items
      rig.wait(1) { false }
      t.eq(saves, 0)
      t.eq(s.items, before)
    }

    // #8: terminateNow is synchronous, escalating to SIGKILL when SIGTERM is ignored.
    for flags in [[String](), ["--ignore-term", "--linger"]] {
      let (s, _) = rig.session(flags: flags)
      s.connect()
      t.expect(rig.wait { s.isConnected }, "connected \(flags)")
      let pid = s.agentPID
      t.expect(FakeAgentRig.alive(pid))
      let start = Date()
      s.terminateNow(grace: 0.5)
      t.expect(!FakeAgentRig.alive(pid), "dead right after terminateNow \(flags)")
      t.expect(Date().timeIntervalSince(start) < 4)
      t.eq(s.agentPID, nil)
    }

    // #10: stdout closed while the process lives -> killed, then reported.
    do {
      let (s, _) = rig.session()
      s.connect()
      t.expect(rig.wait { s.isConnected }, "connected")
      let pid = s.agentPID
      s.send("closeout")
      t.expect(rig.wait(8) { s.status == .error }, "broken transport reported")
      t.expect(!FakeAgentRig.alive(pid), "child stopped")
      t.expect(!s.isBusy)
    }

    // B: handed off to the terminal -> no agent, explanatory notice; resumeHere restores.
    do {
      let (s, pidfile) = rig.session()
      var ends = 0
      s.onTurnEnd = { _, _ in ends += 1 }
      s.handedOff = true
      s.send("x")
      s.connect()
      rig.wait(0.5) { false }
      t.expect(!FileManager.default.fileExists(atPath: pidfile))
      t.eq(s.queued, [])
      t.expect(s.items.last?.text.contains("open in the terminal") == true)
      s.resumeHere()
      s.send("y")
      t.expect(rig.wait { ends == 1 }, "works after resumeHere")
      // A: a new spec applies on the next connect.
      s.updateSpec(AgentSpec(id: "fake", name: "Renamed", command: s.spec.command))
      t.eq(s.spec.name, "Renamed")
      s.shutdown()
    }
  }
}
