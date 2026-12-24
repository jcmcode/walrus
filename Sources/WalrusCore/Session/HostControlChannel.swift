import Foundation

/// A reply that is a delivery: acknowledging requests after it name its sequence.
package protocol HostDeliveryReply {
  var deliverySequence: Int { get }
}

extension SessionDelivery: HostDeliveryReply {
  package var deliverySequence: Int { sequence }
}

/// Every request the GUI makes of its session host, deliveries included, crosses the socket
/// one at a time on a background queue, in the order the main actor issued it. The host
/// answers each request in its own task, so sending the next one only after the previous
/// reply is what keeps a send from overtaking an earlier mode change, or a permission answer
/// from overtaking its own connect. Replies are decoded on that queue (a first connect can
/// carry a whole transcript) and handed to the main actor in the same order.
///
/// Each acknowledging request carries the newest delivery sequence this queue has received.
/// The host only builds delivery N+1 once a request acknowledges N, so deliveries reach the
/// main actor strictly in sequence and one that is not newer than the last applied is a
/// repeat that can be skipped.
package final class HostControlChannel: @unchecked Sendable {
  package typealias Transport = @Sendable (_ method: String, _ params: [String: JSON],
    _ timeout: TimeInterval?) throws -> JSON

  private let queue = DispatchQueue(label: "walrus.host.control", qos: .userInitiated)
  private let transport: Transport
  /// Only touched on `queue`.
  private var received: Int
  private let lock = NSLock()
  private var inbox: [@MainActor () -> Void] = []
  private var flushScheduled = false
  private var outstanding = 0
  /// Called on the control queue when a request times out. The client drops its connection
  /// there, so the delivery loop's long poll fails and reports the host as disconnected.
  package var onStall: (@Sendable () -> Void)?
  /// Set (on `queue`) by the first request that failed for want of a connection rather than
  /// because the host refused it. Later controls were issued assuming the earlier ones
  /// landed (a send after a Plan-mode switch), so they fail with it instead of quietly
  /// running on a new connection in a context the user never saw. Only a new client (a
  /// reattach) clears it.
  private var lostConnection: Error?
  /// Called once, on the control queue, when the connection is first found lost.
  package var onConnectionLost: (@Sendable (Error) -> Void)?

  package init(sequence: Int, transport: @escaping Transport) {
    received = sequence
    self.transport = transport
  }

  /// Whether a request has been issued whose outcome the main actor hasn't seen yet.
  package var hasOutstanding: Bool { lock.withLock { outstanding > 0 } }

  /// Queue a request behind every earlier one. `decode` runs off the main actor;
  /// `completion` runs on it, after the completions of every earlier request.
  /// `extra` adds parameters that are costly to build (a transcript digest), on the queue.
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

  /// Queue a request whose reply is a session delivery.
  func submitDelivery(_ method: String, params: [String: JSON] = [:], timeout: TimeInterval?,
    extra: (@Sendable () -> [String: JSON])? = nil,
    completion: @escaping @MainActor (Result<SessionDelivery, Error>) -> Void) {
    submit(method, params: params, acknowledge: true, timeout: timeout, extra: extra,
      decode: { try $0.unpack(SessionDelivery.self) }, completion: completion)
  }

  /// Wait on the main actor for a request that has to answer synchronously (launch, Quit,
  /// update handoff). It still goes out after everything queued before it, and the main
  /// actor applies those earlier replies before this one returns. The wait is bounded, and so
  /// is the request: one that reaches the front of the queue after its caller gave up is
  /// dropped, and one sent late only gets what is left of the wait. Otherwise a handoff
  /// stuck behind a stalled control could report failure and then release the host anyway.
  /// Lifecycle calls go out even after the connection was lost: Quit and handoff are how
  /// this window lets go of its agents, whatever state earlier controls left.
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

  /// The link was found lost elsewhere (the delivery poll): fail later controls as well.
  package func connectionLost(_ error: Error) {
    queue.async { [self] in
      if lostConnection == nil { lostConnection = error }
    }
  }

  /// Whether a control that failed reached the host. False: it was never written (the link
  /// was already lost, or could not be dialled) or the host refused it. True: the host
  /// answered, but the reply could not be read. Nil: written, then the link dropped or the
  /// reply was late, so the host may or may not have acted on it.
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

  /// What a send that failed with `error` tells the user once its prompt is back in the
  /// composer (`reached` from `reachedHost`).
  package static func unsentNotice(_ error: Error, reached: Bool?) -> String {
    var reason = error.localizedDescription
    if reason.hasSuffix(".") { reason.removeLast() }
    return reached == false
      ? "Not sent: \(reason). Your message is back in the composer."
      : "\(reason). The session host may have received your message before the connection "
        + "dropped. It is back in the composer: check the transcript before sending it again."
  }

  /// A control failed without being written, for the reason `underlying`.
  package struct NotSent: LocalizedError {
    package let underlying: Error
    package init(_ underlying: Error) { self.underlying = underlying }
    package var errorDescription: String? { underlying.localizedDescription }
  }

  /// The host answered, but not in a form this window reads.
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
      reply = try transport(method, params, timeout)
    } catch {
      if case SubagentBridgeServer.BridgeError.timedOut = error { onStall?() }
      // An RPC error is the host refusing this one request; anything else lost the link.
      if !(error is RPCError), lostConnection == nil {
        lostConnection = error
        onConnectionLost?(error)
      }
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
    if schedule {
      DispatchQueue.main.async { MainActor.assumeIsolated { self.flush() } }
    }
  }

  /// One completion at a time, so a completion that waits on `call` (and flushes again)
  /// can't run later replies ahead of the earlier ones still in this pass.
  @MainActor
  package func flush() {
    while let next = lock.withLock({ () -> (@MainActor () -> Void)? in
      guard !inbox.isEmpty else {
        flushScheduled = false
        return nil
      }
      outstanding -= 1
      return inbox.removeFirst()
    }) {
      next()
    }
  }

  private final class Box<V>: @unchecked Sendable {
    var value: V?
  }
}
