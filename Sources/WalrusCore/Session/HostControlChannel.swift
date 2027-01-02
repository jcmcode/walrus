import Foundation

/// A reply that is a delivery: acknowledging requests after it name its sequence.
package protocol HostDeliveryReply {
  var deliverySequence: Int { get }
}

extension SessionDelivery: HostDeliveryReply {
  package var deliverySequence: Int { sequence }
}

/// Every request the GUI makes of its session host crosses the socket one at a time on a background
/// queue, in the order the main actor issued it. The host answers each in its own task, so waiting
/// for each reply is what keeps a send from overtaking an earlier mode change. Replies reach the
/// main actor in the same order.
///
/// An acknowledging request carries the newest delivery sequence received. The host builds delivery
/// N+1 only once N is acknowledged, so a delivery not newer than the last applied is a repeat.
package final class HostControlChannel: @unchecked Sendable {
  package typealias Transport = @Sendable (_ method: String, _ params: [String: JSON],
    _ wait: Wait) throws -> JSON

  package struct Wait: Sendable {
    package var timeout: TimeInterval?
    /// Nothing is held up on the main actor, so a host that is slow but alive may take longer.
    package var extends: Bool
  }

  private let queue = DispatchQueue(label: "walrus.host.control", qos: .userInitiated)
  private let transport: Transport
  /// Only touched on `queue`.
  private var received: Int
  private let lock = NSLock()
  private var inbox: [@MainActor () -> Void] = []
  /// Reverse each batch once. Removing its first remaining reply then takes
  /// constant time, even after a UI stall has left a long queue.
  private var delivering: [@MainActor () -> Void] = []
  private var flushScheduled = false
  private var outstanding = 0
  /// Called on the control queue when a request times out. The client drops its connection, so the
  /// delivery loop's long poll fails and reports the host as disconnected.
  package var onStall: (@Sendable () -> Void)?
  /// Set (on `queue`) by the first request that failed for want of a connection. Later controls
  /// assumed the earlier ones landed (a send after a Plan-mode switch), so they fail too. Only a
  /// new client clears it.
  private var lostConnection: Error?
  /// Ordered with the replies. Otherwise a delivery left in the inbox after
  /// a yield could put a stopped chat back into its working state.
  package var onConnectionLost: (@MainActor (Error) -> Void)?

  package init(sequence: Int, transport: @escaping Transport) {
    received = sequence
    self.transport = transport
  }

  /// Whether the main actor has yet to see the outcome of an issued request.
  package var hasOutstanding: Bool { lock.withLock { outstanding > 0 } }

  /// `decode` runs off the main actor; `completion` on it, after every earlier request's. `extra`
  /// adds parameters that are costly to build (a transcript digest), on the queue.
  package func submit<T>(_ method: String, params: [String: JSON] = [:], acknowledge: Bool = false,
    timeout: TimeInterval?, extra: (@Sendable () -> [String: JSON])? = nil,
    decode: @escaping @Sendable (JSON) throws -> T,
    completion: @escaping @MainActor (Result<T, Error>) -> Void) {
    lock.withLock { outstanding += 1 }
    queue.async { [self] in
      var params = params
      if let extra, lostConnection == nil { params.merge(extra()) { _, new in new } }
      let result = run(method, params, acknowledge, timeout, decode)
      post { completion(result) }
    }
  }

  func submitDelivery(_ method: String, params: [String: JSON] = [:], timeout: TimeInterval?,
    extra: (@Sendable () -> [String: JSON])? = nil,
    completion: @escaping @MainActor (Result<SessionDelivery, Error>) -> Void) {
    submit(method, params: params, acknowledge: true, timeout: timeout, extra: extra,
      decode: { try $0.unpack(SessionDelivery.self) }, completion: completion)
  }

  /// Wait (bounded) on the main actor for a request that has to answer synchronously (launch, Quit,
  /// update handoff), after everything queued before it. A request whose caller gave up is dropped,
  /// and a late one gets only the rest of the wait: a handoff stuck behind a stalled control must
  /// not report failure and then release the host anyway. Lifecycle calls go out even after the
  /// connection was lost: they are how this window lets go of its agents.
  @MainActor
  package func call<T>(_ method: String, params: [String: JSON] = [:], acknowledge: Bool = false,
    timeout: TimeInterval, decode: @escaping @Sendable (JSON) throws -> T) throws -> T {
    let box = Box<Result<T, Error>>()
    let done = DispatchSemaphore(value: 0)
    let deadline = Date().addingTimeInterval(timeout)
    queue.async { [self] in
      let left = deadline.timeIntervalSinceNow
      if left > 0 {
        box.value = run(method, params, acknowledge, left, decode, lifecycle: true)
      }
      done.signal()
    }
    let answered = done.wait(timeout: .now() + timeout + 0.1) == .success
    flush()
    guard answered, let result = box.value else {
      onStall?()
      throw SubagentBridgeServer.BridgeError.timedOut(method)
    }
    return try result.get()
  }

  @MainActor
  package func call(_ method: String, params: [String: JSON] = [:], acknowledge: Bool = false,
    timeout: TimeInterval) throws -> JSON {
    try call(method, params: params, acknowledge: acknowledge, timeout: timeout) { $0 }
  }

  /// Wait (bounded) until everything issued so far has been answered and applied.
  @MainActor
  package func settle(timeout: TimeInterval) {
    let done = DispatchSemaphore(value: 0)
    queue.async { done.signal() }
    _ = done.wait(timeout: .now() + timeout)
    flush()
  }

  /// The delivery poll found the link lost: fail later controls as well.
  package func connectionLost(_ error: Error) {
    queue.async { [self] in markLost(error) }
  }

  /// Both a dropped poll and an unsuccessful control can report the same loss.
  /// Serialize them so closing a timed-out socket keeps the original diagnosis.
  private func markLost(_ error: Error) {
    guard lostConnection == nil else { return }
    lostConnection = error
    guard let notify = onConnectionLost else { return }
    lock.withLock { outstanding += 1 }
    post { notify(error) }
  }

  /// Whether a failed control reached the host. False: never written, or refused. True: answered,
  /// but unreadably. Nil: written, then the link dropped or the reply was late, so the host may
  /// have acted.
  package static func reachedHost(_ error: Error) -> Bool? {
    switch error {
    case is NotSent, is RPCError: return false
    case is UnreadableReply: return true
    case SubagentBridgeServer.BridgeError.connectFailed, SubagentBridgeServer.BridgeError.socketFailed,
      SubagentBridgeServer.BridgeError.pathTooLong:
      return false  // dialling failed: nothing was written
    default: return nil
    }
  }

  /// What the user is told once the prompt of a failed send is back in the composer.
  package static func unsentNotice(_ error: Error, reached: Bool?) -> String {
    var reason = error.localizedDescription
    if reason.hasSuffix(".") { reason.removeLast() }
    return reached == false
      ? "Not sent: \(reason). Your message is back in the composer."
      : "\(reason). The session host may have received your message before the connection "
        + "dropped. It is back in the composer: check the transcript before sending it again."
  }

  package struct NotSent: LocalizedError {
    package let underlying: Error
    package init(_ underlying: Error) { self.underlying = underlying }
    package var errorDescription: String? { underlying.localizedDescription }
  }

  struct UnreadableReply: LocalizedError {
    let underlying: Error
    var errorDescription: String? { underlying.localizedDescription }
  }

  private func run<T>(_ method: String, _ params: [String: JSON], _ acknowledge: Bool,
    _ timeout: TimeInterval?, _ decode: (JSON) throws -> T, lifecycle: Bool = false) -> Result<T, Error> {
    if let lostConnection, !lifecycle { return .failure(NotSent(lostConnection)) }
    var params = params
    if acknowledge { params["after"] = .int(received) }
    let reply: JSON
    do {
      reply = try transport(method, params, Wait(timeout: timeout, extends: !lifecycle))
    } catch {
      if case SubagentBridgeServer.BridgeError.timedOut = error { onStall?() }
      // An RPC error is the host refusing this one request; anything else lost the link.
      if !(error is RPCError) { markLost(error) }
      return .failure(error)
    }
    do {
      let value = try decode(reply)
      if let delivery = value as? HostDeliveryReply { received = max(received, delivery.deliverySequence) }
      return .success(value)
    } catch {
      return .failure(UnreadableReply(underlying: error))
    }
  }

  private func post(_ work: @escaping @MainActor () -> Void) {
    let schedule = lock.withLock { () -> Bool in
      inbox.append(work)
      defer { flushScheduled = true }
      return !flushScheduled
    }
    if schedule { scheduleFlush() }
  }

  /// Leave time for input between expensive replies. A delivery stays atomic, and
  /// lifecycle callers still drain *all* earlier replies before they return.
  private func scheduleFlush() {
    DispatchQueue.main.async {
      MainActor.assumeIsolated { self.flush(until: .now + .milliseconds(4)) }
      // Only the scheduled callback can release its slot. A synchronous call may
      // have emptied the inbox while this callback was still in the main queue.
      let more = self.lock.withLock {
        self.flushScheduled = !self.delivering.isEmpty || !self.inbox.isEmpty
        return self.flushScheduled
      }
      if more { self.scheduleFlush() }
    }
  }

  /// One completion at a time, so one that waits on `call` (and flushes again) can't run later
  /// replies ahead of earlier ones.
  @MainActor
  private func flush(until deadline: ContinuousClock.Instant? = nil) {
    while let next = lock.withLock({ () -> (@MainActor () -> Void)? in
      if delivering.isEmpty {
        guard !inbox.isEmpty else { return nil }
        swap(&inbox, &delivering)
        delivering.reverse()
      }
      outstanding -= 1
      return delivering.removeLast()
    }) {
      next()
      if let deadline, .now >= deadline { return }
    }
  }

  private final class Box<V>: @unchecked Sendable {
    var value: V?
  }
}
