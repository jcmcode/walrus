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
    func spin(_ timeout: TimeInterval = 5, _ cond: () -> Bool) -> Bool {
      let deadline = Date().addingTimeInterval(timeout)
      while !cond() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
      return cond()
    }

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
    t.expect(!mirror.matches(Array(items.prefix(1))), "a row count difference resends everything")
    var edited = items
    edited[1].text = "hello there"
    t.expect(!mirror.matches(edited), "a different last row resends everything")
    edited = items
    edited[1].id = "c"
    t.expect(!mirror.matches(edited))
    t.expect(!TranscriptFingerprint([]).matches([]), "an empty transcript has nothing to skip")
    // Older hosts ignore the field; older GUIs omit it, and the host then sends every row.
    let decoded = try? JSONDecoder().decode(TranscriptFingerprint.self, from: JSONEncoder().encode(mirror))
    t.eq(decoded, mirror)
  }
}
