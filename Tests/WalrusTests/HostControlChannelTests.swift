import CryptoKit
import Foundation
import WalrusCore

/// The GUI's controls reach the session host one at a time and in order, deliveries are
/// acknowledged as they arrive, and a stalled host can't hold the main thread.
func hostControlChannelTests(_ t: T) throws {
  MainActor.assumeIsolated {
    final class Wire: @unchecked Sendable {
      let lock = NSLock()
      var calls: [(method: String, after: Int?)] = []
      var inFlight = 0
      var overlapped = false
    }
    struct Delivery: HostDeliveryReply { let deliverySequence: Int }

    let wire = Wire()
    let channel = HostControlChannel(sequence: 4) { method, params, _ in
      let after = params["after"]?.int
      wire.lock.withLock {
        wire.calls.append((method, after))
        wire.inFlight += 1
        if wire.inFlight > 1 { wire.overlapped = true }
      }
      // Uneven host latency: an unserialized client would let later requests overtake.
      usleep(UInt32.random(in: 0...3000))
      wire.lock.withLock { wire.inFlight -= 1 }
      if method == "slow" { usleep(1_000_000) }
      // Like the host: a new delivery follows the one acknowledged.
      return method.hasPrefix("drain") ? .int((after ?? 0) + 1) : .string(method)
    }
    var stalls = 0
    channel.onStall = { DispatchQueue.main.async { stalls += 1 } }

    // Controls, including ones that return deliveries, go out and complete in issue order.
    var completed: [String] = []
    let issued = (0..<24).map { i in i % 3 == 0 ? "drain\(i)" : "control\(i)" }
    for method in issued {
      let drain = method.hasPrefix("drain")
      channel.submit(method, acknowledge: drain, timeout: 5, decode: { json -> Any in
        drain ? Delivery(deliverySequence: json.int ?? 0) : json
      }) { _ in
        completed.append(method)
      }
    }
    t.expect(channel.hasOutstanding)
    t.expect(spin { completed.count == issued.count })
    t.eq(completed, issued)
    t.eq(wire.lock.withLock { wire.calls.map(\.method) }, issued)
    t.expect(!wire.lock.withLock { wire.overlapped }, "one request on the wire at a time")
    t.expect(!channel.hasOutstanding)
    // Each acknowledgement names the newest delivery received before it went out.
    let acks = wire.lock.withLock { wire.calls.compactMap(\.after) }
    t.eq(acks, Array(4..<(4 + acks.count)))

    // A call the main thread waits on still goes out after earlier controls, and their
    // completions run before it returns.
    completed.removeAll()
    channel.submit("first", timeout: 5, decode: { $0 }) { _ in completed.append("first") }
    channel.submit("second", timeout: 5, decode: { $0 }) { _ in completed.append("second") }
    let reply = try? channel.call("third", timeout: 5)
    t.eq(reply?.string, "third")
    t.eq(completed, ["first", "second"])
    t.eq(wire.lock.withLock { wire.calls.suffix(3).map(\.method) }, ["first", "second", "third"])

    // A completion that waits on a call (and so flushes again) can't reorder later replies.
    completed.removeAll()
    channel.submit("outer", timeout: 5, decode: { $0 }) { _ in
      completed.append("outer")
      _ = try? channel.call("nested", timeout: 5)
      completed.append("outer done")
    }
    channel.submit("after", timeout: 5, decode: { $0 }) { _ in completed.append("after") }
    t.expect(spin { completed.count == 3 })
    t.eq(completed, ["outer", "after", "outer done"])

    // Simulate a delivery expensive enough to miss a frame. The following replies are
    // already waiting when it lands, but a queued UI event must get a turn in between.
    completed.removeAll()
    let ready = DispatchSemaphore(value: 0)
    channel.submit("batch", timeout: 5, decode: { $0 }) { _ in
      completed.append("batch")
      DispatchQueue.main.async { completed.append("input") }
      usleep(20_000)
    }
    channel.submit("next", timeout: 5, decode: { $0 }) { _ in completed.append("next") }
    channel.submit("last", timeout: 5, decode: { ready.signal(); return $0 }) { _ in completed.append("last") }
    t.expect(ready.wait(timeout: .now() + 2) == .success)
    t.expect(spin { completed.count == 4 })
    t.eq(completed, ["batch", "input", "next", "last"])
    t.expect(!channel.hasOutstanding)

    // While callbacks in one burst are running, a second burst joins the
    // inbox. A synchronous flush must still see both in issue order.
    do {
      let link = HostControlChannel(sequence: 0) { _, _, _ in .null }
      var received: [Int] = []
      for i in 0..<512 {
        link.submit("change", timeout: 2, decode: { $0 }) { _ in
          received.append(i)
          if i == 32 {
            for j in 512..<1024 {
              link.submit("change", timeout: 2, decode: { $0 }) { _ in received.append(j) }
            }
            link.settle(timeout: 5)
          }
        }
      }
      link.settle(timeout: 5)
      t.eq(received, Array(0..<1024))
      t.expect(!link.hasOutstanding)
    }

    // Both the control itself and a failed long poll can report the same
    // disconnection. Neither may overtake replies waiting for another slice.
    for pollFailedFirst in [false, true] {
      let sent = DispatchSemaphore(value: 0)
      let link = HostControlChannel(sequence: 0) { method, _, _ in
        if method == "lost" { throw SubagentBridgeServer.BridgeError.closed }
        if method == "second" { sent.signal() }
        return .null
      }
      var order: [String] = []
      link.onConnectionLost = { _ in order.append("disconnected") }
      link.submit("first", timeout: 2, decode: { $0 }) { _ in
        order.append("first")
        usleep(8_000)
      }
      link.submit("second", timeout: 2, decode: { $0 }) { _ in order.append("second") }
      t.expect(sent.wait(timeout: .now() + 2) == .success)
      if pollFailedFirst { link.connectionLost(SubagentBridgeServer.BridgeError.closed) }
      link.submit("lost", timeout: 2, decode: { $0 }) { result in
        if case .failure = result { order.append("failed") }
      }
      link.connectionLost(SubagentBridgeServer.BridgeError.closed)
      t.expect(spin { !link.hasOutstanding })
      t.eq(order, ["first", "second", "disconnected", "failed"])
    }

    // A host that doesn't answer in time: the wait ends and the connection is reported stalled.
    let started = Date()
    do {
      _ = try channel.call("slow", timeout: 0.1)
      t.fail("a stalled call should time out")
    } catch {
      t.expect("\(error)".contains("slow"))
    }
    t.expect(Date().timeIntervalSince(started) < 0.4, "the main thread waited only for the timeout")
    t.expect(spin { stalls >= 1 })
    channel.settle(timeout: 5)

    // The same file decoded on both sides: the host may skip resending the rows.
    let items = [ChatItem(id: "a", kind: .user, text: "hi"), ChatItem(id: "b", kind: .assistant, text: "hello")]
    let mirror = TranscriptFingerprint(items)
    t.expect(mirror.matches(items))
    t.expect(mirror.matches(TranscriptFingerprint(items.map { $0 })), "an identical transcript skips")
    // The other side can be another build: the digest stays the SHA-256 of the whole array.
    let sorted = JSONEncoder()
    sorted.outputFormatting = [.sortedKeys]
    t.eq(mirror.digest, (try? sorted.encode(items)).map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() })
    t.expect(!mirror.matches(Array(items.prefix(1))), "a row count difference resends everything")
    var edited = items
    edited[1].text = "hello there"
    t.expect(!mirror.matches(edited), "a different last row resends everything")
    edited = items
    edited[1].id = "c"
    t.expect(!mirror.matches(edited))
    // Same count, same last row, same last length: only an earlier row differs.
    edited = items
    edited[0].text = "ho"
    t.expect(!mirror.matches(edited), "a different earlier row resends everything")
    var tool = ChatItem(id: "t", kind: .tool, text: "")
    tool.tool = ToolInfo(id: "t", title: "Run", kind: "execute", status: "in_progress")
    var finished = tool
    finished.tool?.status = "completed"
    t.expect(!TranscriptFingerprint([tool] + items).matches([finished] + items),
      "an earlier tool row that finished resends everything")
    t.expect(!TranscriptFingerprint([]).matches([]), "an empty transcript has nothing to skip")
    // The digest is stable across processes (no per-process hash seed) and survives the wire.
    let decoded = try? JSONDecoder().decode(TranscriptFingerprint.self, from: JSONEncoder().encode(mirror))
    t.eq(decoded, mirror)
    t.eq(mirror.digest.count, 64)
    // A cache from before digests doesn't decode, and the host then sends every row.
    let legacy = #"{"count":2,"lastID":"b","lastLength":5}"#
    t.expect((try? JSONDecoder().decode(TranscriptFingerprint.self, from: Data(legacy.utf8))) == nil)
  }

  hostControlFailureTests(t)
}

/// A lost connection fails every later control; a call that waited too long never goes out.
private func hostControlFailureTests(_ t: T) {
  MainActor.assumeIsolated {
    final class Wire: @unchecked Sendable {
      let lock = NSLock()
      var sent: [String] = []
      var lost = 0
    }
    let wire = Wire()
    let channel = HostControlChannel(sequence: 0) { method, _, _ in
      wire.lock.withLock { wire.sent.append(method) }
      if method == "refused" { throw RPCError(code: RPCError.invalidParams, message: "no") }
      if method == "dropped" { throw SubagentBridgeServer.BridgeError.closed }
      if method == "slow" { usleep(400_000) }
      if method == "garbled" { return .string("not a packet") }
      return .string(method)
    }
    channel.onConnectionLost = { _ in wire.lock.withLock { wire.lost += 1 } }
    var results: [String: Bool] = [:]
    /// For each failure, whether it reached the host (nil: can't tell).
    var reached: [String: Bool?] = [:]
    func submit(_ method: String) {
      channel.submit(method, timeout: 5, decode: { json -> JSON in
        if json.string == "not a packet" { throw RPCError(code: RPCError.invalidParams, message: "Invalid session host packet") }
        return json
      }) { result in
        if case .failure(let error) = result { reached[method] = HostControlChannel.reachedHost(error) }
        if case .success = result { results[method] = true } else { results[method] = false }
      }
    }

    // A host refusing one request is not a lost connection.
    submit("refused")
    submit("after refusal")
    channel.settle(timeout: 5)
    t.eq(results["refused"], false)
    t.eq(results["after refusal"], true)
    t.eq(wire.lock.withLock { wire.lost }, 0)
    t.eq(reached["refused"], .some(false))  // the host did not take it
    // A reply that can't be read still came from a host that acted on the control, even
    // when the decode failure looks like a refusal.
    submit("garbled")
    channel.settle(timeout: 5)
    t.eq(reached["garbled"], .some(true))

    // Queued controls behind the drop (a send after a mode switch) fail without going out.
    submit("dropped")
    submit("mode")
    submit("send")
    channel.settle(timeout: 5)
    t.eq(results["dropped"], false)
    t.eq(results["mode"], false)
    t.eq(results["send"], false)
    submit("later")
    channel.settle(timeout: 5)
    t.eq(results["later"], false)
    // The drop happened after "dropped" was written: the host may have it. The rest were
    // never written at all.
    t.eq(reached["dropped"], .some(nil))
    t.eq(reached["mode"], .some(false))
    t.eq(reached["later"], .some(false))
    t.eq(HostControlChannel.reachedHost(SubagentBridgeServer.BridgeError.timedOut("x")), nil)
    t.eq(HostControlChannel.reachedHost(SubagentBridgeServer.BridgeError.connectFailed("x")), false)
    t.eq(wire.lock.withLock { wire.sent.suffix(1) }, ["dropped"])
    t.eq(wire.lock.withLock { wire.lost }, 1)  // reported once
    // Quit and handoff still go out: they are how the window lets go of its agents.
    t.eq((try? channel.call("quit", timeout: 5))?.string, "quit")

    // A call whose caller gave up before it reached the front of the queue is dropped.
    let fresh = HostControlChannel(sequence: 0) { method, _, _ in
      wire.lock.withLock { wire.sent.append(method) }
      if method == "slow" { usleep(400_000) }
      return .string(method)
    }
    var slowDone = false
    fresh.submit("slow", timeout: 5, decode: { $0 }) { _ in slowDone = true }
    let started = Date()
    t.expect((try? fresh.call("handoff", timeout: 0.1)) == nil, "the wait times out")
    t.expect(Date().timeIntervalSince(started) < 0.35)
    t.expect(spin { slowDone })
    fresh.settle(timeout: 5)
    t.expect(!wire.lock.withLock { wire.sent.contains("handoff") }, "a timed-out call never reaches the host")
  }
}
