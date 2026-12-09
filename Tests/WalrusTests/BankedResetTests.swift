import Foundation
import WalrusCore

/// Banked resets: Codex app-server parsing, summaries, the confirm-then-apply store, and
/// the stdio transport against a fake server. No test ever talks to a real agent, so no
/// real reset can be spent here.
func bankedResetTests(_ t: T) throws {
  let data = try Data(contentsOf: fixturesDir.appendingPathComponent("usage/codex-rate-limits-read.json"))
  let fixture = try JSONSerialization.jsonObject(with: data)
  let now = Date(timeIntervalSince1970: 1_796_083_200)  // 2026-12-01, before every expiry
  let day: TimeInterval = 86400

  // MARK: parsing (scrubbed capture of `account/rateLimits/read`)
  let r = try CodexResets.parseRead(fixture, now: now)
  t.eq(r.agent, "codex")
  t.eq(r.available, 2)
  t.eq(r.credits.map(\.id), ["credit-example-sooner", "credit-example-later"])
  t.eq(r.next?.title, "Full reset")
  t.eq(r.next?.expiresAt, Date(timeIntervalSince1970: 1_796_515_200))
  t.eq(r.usage?.gauges, [UsageGauge(label: "7d", percent: 60, resetsAt: Date(timeIntervalSince1970: 1_796_169_600))])
  t.eq(r.summary(now: now), "2 resets · 1 expires in 5d")

  // Count only (background reads skip details), missing summary, expired and spent credits.
  let countOnly = try CodexResets.parseRead(["rateLimitResetCredits": ["availableCount": 3, "credits": NSNull()]], now: now)
  t.eq(countOnly.available, 3)
  t.eq(countOnly.credits, [])
  t.eq(countOnly.summary(now: now), "3 resets")
  t.eq(try CodexResets.parseRead(["rateLimitResetCredits": NSNull()], now: now).available, 0)
  t.eq(try CodexResets.parseRead([String: Any](), now: now).summary(now: now), "No banked resets")
  let mixed = try CodexResets.parseRead(
    [
      "rateLimitResetCredits": [
        "availableCount": 3,
        "credits": [
          ["id": "old", "status": "available", "expiresAt": now.timeIntervalSince1970 - 60],
          ["id": "busy", "status": "redeeming", "expiresAt": now.timeIntervalSince1970 + day],
          ["id": "ok", "status": "available", "resetType": "codexRateLimits", "expiresAt": NSNull()],
          ["status": "available"],
        ],
      ]
    ], now: now)
  t.eq(mixed.credits.map(\.id), ["ok"])
  t.eq(mixed.available, 2)  // the expired credit no longer counts
  t.eq(mixed.next?.expiresAt, nil)
  t.eq(mixed.summary(now: now), "2 resets")
  t.expect((try? CodexResets.parseRead("nope", now: now)) == nil, "non-object read reply should throw")

  // MARK: summaries
  func resets(_ expiries: [TimeInterval?], available: Int? = nil) -> BankedResets {
    BankedResets(
      agent: "codex", available: available ?? expiries.count,
      credits: expiries.enumerated().map { i, e in
        BankedReset(id: "c\(i)", title: "Full reset", expiresAt: e.map { now.addingTimeInterval($0) })
      },
      updated: now)
  }
  t.eq(resets([18 * 3600]).summary(now: now), "1 reset · expires in 18h")
  t.eq(resets([5 * day + 60, 5 * day + 120]).summary(now: now), "2 resets · 2 expire in 5d")
  t.eq(resets([nil, 2 * day + 60]).summary(now: now), "2 resets · 1 expires in 2d")
  t.eq(resets([nil]).summary(now: now), "1 reset")
  t.eq(resets([600]).summary(now: now), "1 reset · expires in 10m")
  t.eq(resets([], available: 0).summary(now: now), "No banked resets")
  t.eq(resets([1 * day]).expiresSoon(now: now), true)
  t.eq(resets([3 * day]).expiresSoon(now: now), false)
  t.eq(resets([nil]).expiresSoon(now: now), false)
  t.eq(BankedResets(agent: "codex", available: 1, credits: [BankedReset(id: "a"), BankedReset(id: "b")], updated: now).available, 2)

  // MARK: confirmation wording: says what is spent, what is left, and that it's final
  let c = try require(t, r.confirmation(agentName: "Codex", now: now))
  t.eq(c.title, "Use 1 of 2 Codex resets?")
  t.eq(c.creditID, "credit-example-sooner")
  t.expect(c.message.contains("“Full reset”"), c.message)
  t.expect(c.message.contains("Current weekly usage: 60%"), c.message)
  t.expect(c.message.contains("1 will be left. This can't be undone."), c.message)
  let only = try require(t, resets([nil]).confirmation(agentName: "Codex", now: now))
  t.eq(only.title, "Use your only Codex reset?")
  t.expect(only.message.contains("No resets will be left"), only.message)
  let low = UsageSnapshot(agent: "codex", gauges: [UsageGauge(label: "5h", percent: 12)], updated: now)
  t.expect(
    resets([nil]).confirmation(agentName: "Codex", usage: low, now: now)?.message.contains("Most of that limit is still unused") == true)
  let picked = try require(t, countOnly.confirmation(agentName: "Codex", now: now))
  t.eq(picked.creditID, nil)
  t.expect(picked.message.contains("chosen by Codex"), picked.message)
  t.eq(resets([], available: 0).confirmation(agentName: "Codex", now: now), nil)
  t.expect(r.confirmation(agentName: "Codex", now: now)?.id != c.id, "each confirmation gets its own idempotency key")

  // MARK: outcomes
  t.eq(try CodexResets.parseConsume(["outcome": "reset"]), .reset)
  t.eq(try CodexResets.parseConsume(["outcome": "nothingToReset"]), .nothingToReset)
  t.eq(try CodexResets.parseConsume(["outcome": "noCredit"]), .noCredit)
  t.eq(try CodexResets.parseConsume(["outcome": "alreadyRedeemed"]), .alreadyRedeemed)
  t.eq(try CodexResets.parseConsume(["outcome": "later"]), .other("later"))
  t.expect((try? CodexResets.parseConsume(["nope": 1])) == nil)
  t.eq(BankedResetOutcome.reset.spent, true)
  t.eq(BankedResetOutcome.nothingToReset.spent, false)

  // Millisecond timestamps are scaled before the range check.
  let ms = try CodexResets.parseRead(
    ["rateLimitResetCredits": ["availableCount": 1, "credits": [["id": "m", "expiresAt": 1_796_515_200_000.0]]]],
    now: now)
  t.eq(ms.next?.expiresAt, Date(timeIntervalSince1970: 1_796_515_200))

  // The confirmation quotes the newer gauges, rolled past their reset time.
  let stale = UsageSnapshot(
    agent: "codex", gauges: [UsageGauge(label: "5h", percent: 80, resetsAt: now.addingTimeInterval(-60))],
    updated: now.addingTimeInterval(-600))
  let olderRead = BankedResets(
    agent: "codex", available: 1, credits: [BankedReset(id: "a")],
    usage: UsageSnapshot(agent: "codex", gauges: [UsageGauge(label: "5h", percent: 70)], updated: now.addingTimeInterval(-900)),
    updated: now)
  let quoted = olderRead.confirmation(agentName: "Codex", usage: stale, now: now)?.message ?? ""
  t.expect(quoted.contains("Current 5-hour usage: 0%"), quoted)

  // MARK: support matrix
  let defaults = Dictionary(uniqueKeysWithValues: BankedResetProviders.default().map { ($0.agent, $0.support) })
  t.eq(defaults["codex"], .apply)
  t.eq(defaults["claude"]?.canRead, false)
  t.eq(defaults["agy"]?.canRead, false)
  t.expect(defaults["claude"]?.reason?.contains("/limit-reset") == true)
  t.expect(defaults["agy"]?.reason?.contains("/usage") == true)
  t.eq(BankedResetSupport.readOnly(reason: "x").canRead, true)
  t.eq(BankedResetSupport.readOnly(reason: "x").canApply, false)
}

/// The store: reads never spend, and apply only accepts the confirmation it issued.
func bankedResetStoreTests(_ t: T) throws {
  try MainActor.assumeIsolated {
    let now = Date()
    let fake = FakeResetProvider(
      resets: BankedResets(
        agent: "codex", available: 2,
        credits: [
          BankedReset(id: "later", title: "Full reset", expiresAt: now.addingTimeInterval(9 * 86400)),
          BankedReset(id: "sooner", title: "Full reset", expiresAt: now.addingTimeInterval(5 * 86400)),
        ],
        usage: UsageSnapshot(agent: "codex", gauges: [UsageGauge(label: "7d", percent: 90)], updated: now),
        updated: now))
    let hub = UsageHub()
    let store = BankedResetStore(
      providers: [fake, UnsupportedResetProvider(agent: "claude", reason: "nope")], hub: hub)

    run { await store.refresh("codex") }
    guard case .loaded(let loaded) = store.state(for: "codex") else {
      t.fail("expected loaded, got \(store.state(for: "codex"))")
      return
    }
    t.eq(loaded.available, 2)
    t.eq(fake.reads, 1)
    t.eq(fake.consumed.count, 0)
    t.eq(hub.live["codex"]?.gauges.first?.percent, 90)  // fresh usage reaches the gauges
    run { await store.refresh("codex") }
    t.eq(fake.reads, 1)  // recent read reused
    run { await store.refresh("codex", force: true) }
    t.eq(fake.reads, 2)

    // Apply without (or with a forged) confirmation does nothing.
    let forged = try require(t, loaded.confirmation(agentName: "Codex"))
    t.eq(run { await store.apply(forged) }, nil)
    t.eq(fake.consumed.count, 0)

    // Unsupported agents never offer a confirmation or read.
    t.eq(store.requestConfirmation("claude", agentName: "Claude"), nil)
    run { await store.refresh("claude") }
    t.eq(store.state(for: "claude"), .idle)
    t.eq(store.support(for: "claude"), .unsupported(reason: "nope"))
    t.eq(store.support(for: "other").canRead, false)

    // Confirm, cancel: nothing spent.
    t.expect(store.requestConfirmation("codex", agentName: "Codex") != nil)
    store.cancel("codex")
    t.eq(store.pending["codex"], nil)
    t.eq(fake.consumed.count, 0)

    // Confirm, apply: exactly one consume of the soonest credit with the confirmation's key.
    let c = try require(t, store.requestConfirmation("codex", agentName: "Codex"))
    fake.afterConsume = BankedResets(
      agent: "codex", available: 1,
      credits: [BankedReset(id: "later", title: "Full reset", expiresAt: now.addingTimeInterval(9 * 86400))],
      updated: now)
    let result = run { await store.apply(c) }
    t.eq(fake.consumed.count, 1)
    t.eq(fake.consumed.first?.credit, "sooner")
    t.eq(fake.consumed.first?.key, c.id.uuidString)
    t.eq(result?.ok, true)
    t.expect(result?.message.contains("1 reset left") == true, result?.message ?? "")
    t.eq(store.pending["codex"], nil)
    t.eq(run { await store.apply(c) }, nil)  // a used confirmation can't be replayed
    t.eq(fake.consumed.count, 1)

    // Unconfirmed outcome: the confirmation stays so a retry reuses its idempotency key.
    let c2 = try require(t, store.requestConfirmation("codex", agentName: "Codex"))
    fake.failNext = true
    let failed = run { await store.apply(c2) }
    t.eq(failed?.ok, false)
    t.eq(store.pending["codex"], c2)
    _ = run { await store.apply(c2) }
    t.eq(fake.consumed.map(\.key).suffix(2), [c2.id.uuidString, c2.id.uuidString])

    // A "nothing to reset" reply is reported as not spent.
    fake.outcome = .nothingToReset
    let c3 = try require(t, store.requestConfirmation("codex", agentName: "Codex"))
    t.eq(run { await store.apply(c3) }?.ok, false)

    // An unexpected reply is unconfirmed too: the confirmation (and key) stays.
    fake.outcome = .other("later")
    let c4 = try require(t, store.requestConfirmation("codex", agentName: "Codex"))
    _ = run { await store.apply(c4) }
    t.eq(store.pending["codex"], c4)
    t.eq(store.requestConfirmation("codex", agentName: "Codex"), c4)  // no new key while unsettled
    // Cancelling an unconfirmed spend warns instead of silently forgetting it.
    store.cancel("codex")
    t.eq(store.pending["codex"], nil)
    t.expect(store.results["codex"]?.message.contains("may have gone through") == true)

    // Unconfirmed spend whose credit then disappears: probably applied, no retry offered.
    fake.outcome = .reset
    let laterOnly = BankedResets(
      agent: "codex", available: 2,
      credits: [
        BankedReset(id: "x", expiresAt: now.addingTimeInterval(86400)),
        BankedReset(id: "y", expiresAt: now.addingTimeInterval(9 * 86400)),
      ], updated: now)
    fake.afterConsume = nil
    fake.set(laterOnly)
    run { await store.refresh("codex", force: true) }
    let c5 = try require(t, store.requestConfirmation("codex", agentName: "Codex"))
    t.eq(c5.creditID, "x")
    fake.failNext = true
    fake.set(BankedResets(agent: "codex", available: 1, credits: [laterOnly.credits[1]], updated: now))
    _ = run { await store.apply(c5) }
    t.eq(store.pending["codex"], nil)
    t.eq(store.results["codex"]?.message.contains("probably applied") == true, true)

    // A read started before a spend can't overwrite the post-spend state.
    fake.set(laterOnly)
    run { await store.refresh("codex", force: true) }
    let gate = DispatchSemaphore(value: 0)
    fake.readGate = gate
    let before = fake.reads
    Task { @MainActor in await store.refresh("codex", force: true) }  // blocks in read()
    let until = Date().addingTimeInterval(3)
    while fake.reads == before, Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    t.expect(store.isReading("codex"))
    run { await store.refresh("codex", force: true) }  // ignored: one read at a time
    t.eq(fake.reads, before + 1)
    let c6 = try require(t, store.requestConfirmation("codex", agentName: "Codex"))
    fake.readGate = nil
    fake.afterConsume = BankedResets(agent: "codex", available: 1, credits: [laterOnly.credits[1]], updated: now)
    let applied = run { await store.apply(c6) }
    t.eq(applied?.message, "Reset applied · 1 reset left")
    gate.signal()  // the stale read finishes now and must be dropped
    let settle = Date().addingTimeInterval(0.3)
    while Date() < settle { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    if case .loaded(let r) = store.state(for: "codex") { t.eq(r.available, 1) } else { t.fail("not loaded") }
    t.eq(store.isReading("codex"), false)

    // Count-only confirmation is dropped once the count reaches zero.
    fake.afterConsume = nil
    fake.set(BankedResets(agent: "codex", available: 1, credits: [], updated: now))
    run { await store.refresh("codex", force: true) }
    t.expect(store.requestConfirmation("codex", agentName: "Codex")?.creditID == nil)
    fake.set(BankedResets(agent: "codex", available: 0, credits: [], updated: now))
    run { await store.refresh("codex", force: true) }
    t.eq(store.pending["codex"], nil)
  }
}

/// `CodexResetProvider` over stdio against a fake `codex app-server`.
func bankedResetTransportTests(_ t: T) throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-resets-\(UUID())")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let script = dir.appendingPathComponent("fake_codex_app_server.py")
  try fakeCodexAppServer.write(to: script, atomically: true, encoding: .utf8)
  let log = dir.appendingPathComponent("consumed.jsonl")
  let fixture = fixturesDir.appendingPathComponent("usage/codex-rate-limits-read.json").path
  func provider(_ mode: String, timeout: TimeInterval = 10) -> CodexResetProvider {
    CodexResetProvider(command: ["/usr/bin/python3", "-I", script.path, fixture, log.path, mode], timeout: timeout)
  }

  let read = try provider("ok").read()
  t.eq(read.available, 2)
  t.eq(read.next?.id, "credit-example-sooner")
  t.eq(read.usage?.gauges.first?.label, "7d")

  t.eq(try provider("ok").consume(creditID: "credit-example-sooner", idempotencyKey: "key-1"), .reset)
  t.eq(try provider("ok").consume(creditID: nil, idempotencyKey: "key-2"), .reset)
  let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
  let logged = lines.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
  t.eq(logged.count, 2)
  t.eq(logged.first?["idempotencyKey"] as? String, "key-1")
  t.eq(logged.first?["creditId"] as? String, "credit-example-sooner")
  t.eq(logged.last?["creditId"] as? String, nil)
  t.eq(logged.first?["initialized"] as? Bool, true)  // handshake completed before the request

  do {
    _ = try provider("error").read()
    t.fail("rpc error should throw")
  } catch let e as BankedResetError {
    t.eq(e, .rpc("not signed in"))
  }
  do {
    _ = try provider("exit").read()
    t.fail("early exit should throw")
  } catch let e as BankedResetError {
    t.eq(e, .exited)
  }
  let start = Date()
  do {
    _ = try provider("hang", timeout: 1).read()
    t.fail("hang should time out")
  } catch let e as BankedResetError {
    t.eq(e, .timeout(stage: "account/rateLimits/read"))
  }
  t.expect(Date().timeIntervalSince(start) < 5, "timeout should be honored")
  let rpc = try StdioRPC(argv: ["/usr/bin/python3", "-I", script.path, fixture, log.path, "ok"], cwd: nil, env: nil)
  let before = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
  do {
    _ = try rpc.request("account/rateLimitResetCredit/consume", ["idempotencyKey": "late"], deadline: Date())
    t.fail("expired deadline should throw")
  } catch let e as BankedResetError {
    t.eq(e, .timeout(stage: "account/rateLimitResetCredit/consume"))
  }
  rpc.close()
  Thread.sleep(forTimeInterval: 0.3)
  t.eq((try? String(contentsOf: log, encoding: .utf8)) ?? "", before)  // never sent
  do {
    _ = try CodexResetProvider(command: [dir.appendingPathComponent("missing").path]).read()
    t.fail("missing binary should throw")
  } catch let e as BankedResetError {
    t.eq(e, .notInstalled("missing"))
  }
}

// MARK: helpers

private func require<V>(_ t: T, _ v: V?, file: StaticString = #filePath, line: UInt = #line) throws -> V {
  guard let v else {
    t.fail("unexpected nil", file: file, line: line)
    throw BankedResetError.malformed("nil")
  }
  return v
}

/// Run main-actor async work to completion from a synchronous test.
@MainActor private func run<R>(_ body: @escaping @MainActor () async -> R) -> R {
  var out: R?
  Task { @MainActor in out = await body() }
  let until = Date().addingTimeInterval(10)
  while out == nil, Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
  return out!
}

/// Counts reads and consumes; never touches a real agent.
private final class FakeResetProvider: BankedResetProvider, @unchecked Sendable {
  let agent = "codex"
  var support: BankedResetSupport { .apply }
  private let lock = NSLock()
  private var current: BankedResets
  private(set) var reads = 0
  private(set) var consumed: [(credit: String?, key: String)] = []
  var afterConsume: BankedResets?
  /// When set, reads block until it is signalled (to race a read against a spend).
  var readGate: DispatchSemaphore?
  var failNext = false
  var outcome = BankedResetOutcome.reset

  init(resets: BankedResets) { current = resets }

  func read() throws -> BankedResets {
    lock.lock()
    let gate = readGate
    reads += 1
    let snapshot = current
    lock.unlock()
    gate?.wait()
    return snapshot
  }

  func set(_ resets: BankedResets) {
    lock.lock()
    current = resets
    lock.unlock()
  }

  func consume(creditID: String?, idempotencyKey: String) throws -> BankedResetOutcome {
    lock.lock()
    defer { lock.unlock() }
    consumed.append((creditID, idempotencyKey))
    if failNext {
      failNext = false
      throw BankedResetError.timeout(stage: "consume")
    }
    if let afterConsume { current = afterConsume }
    return outcome
  }
}

/// Stand-in `codex app-server`: argv <read-reply.json> <consume-log> <mode>.
/// Modes: ok, error (rpc error on read), exit (dies after initialize), hang (never replies).
private let fakeCodexAppServer = #"""
import sys, json, time
reply_file, log_file, mode = sys.argv[1], sys.argv[2], sys.argv[3]
initialized = False
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
for line in sys.stdin:
    msg = json.loads(line)
    method, i = msg.get("method"), msg.get("id")
    if method == "initialize":
        send({"id": i, "result": {"userAgent": "fake"}})
        if mode == "exit": sys.exit(0)
    elif method == "initialized":
        initialized = True
    elif method == "account/rateLimits/read":
        if mode == "hang": continue
        send({"method": "account/rateLimits/updated", "params": {}})
        if mode == "error":
            send({"id": i, "error": {"code": -32000, "message": "not signed in"}})
        else:
            reply = json.load(open(reply_file))
            # The transport reads against today's clock. Keep the fixture's expiry order.
            credits = reply["rateLimitResetCredits"]["credits"]
            shift = int(time.time()) + 86400 - min(c["expiresAt"] for c in credits)
            for credit in credits:
                credit["expiresAt"] += shift
                credit["grantedAt"] += shift
            send({"id": i, "result": reply})
    elif method == "account/rateLimitResetCredit/consume":
        p = dict(msg.get("params") or {}); p["initialized"] = initialized
        open(log_file, "a").write(json.dumps(p) + "\n")
        send({"id": i, "result": {"outcome": "reset"}})
    else:
        send({"id": i, "error": {"code": -32600, "message": "unknown"}})
"""#
