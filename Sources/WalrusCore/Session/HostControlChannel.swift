import Foundation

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
/// A reply that is a delivery: acknowledging requests after it name its sequence.
package protocol HostDeliveryReply {
  var deliverySequence: Int { get }
}

extension SessionDelivery: HostDeliveryReply {
  package var deliverySequence: Int { sequence }
}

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

  package init(sequence: Int, transport: @escaping Transport) {
    received = sequence
    self.transport = transport
  }

  /// Whether a request has been issued whose outcome the main actor hasn't seen yet.
  package var hasOutstanding: Bool { lock.withLock { outstanding > 0 } }

  /// Queue a request behind every earlier one. `decode` runs off the main actor;
  /// `completion` runs on it, after the completions of every earlier request.
  package func submit<T>(_ method: String, params: [String: JSON] = [:], acknowledge: Bool = false,
    timeout: TimeInterval?, decode: @escaping @Sendable (JSON) throws -> T,
    completion: @escaping @MainActor (Result<T, Error>) -> Void) {
    lock.withLock { outstanding += 1 }
    queue.async { [self] in
      let result = run(method, params, acknowledge, timeout, decode)
      post {
        completion(result)
      }
    }
  }

  /// Queue a request whose reply is a session delivery.
  func submitDelivery(_ method: String, params: [String: JSON] = [:], timeout: TimeInterval?,
    completion: @escaping @MainActor (Result<SessionDelivery, Error>) -> Void) {
    submit(method, params: params, acknowledge: true, timeout: timeout,
      decode: { try $0.unpack(SessionDelivery.self) }, completion: completion)
  }

  /// Wait on the main actor for a request that has to answer synchronously (launch, Quit,
  /// update handoff). It still goes out after everything queued before it, and the main
  /// actor applies those earlier replies before this one returns. The wait is bounded.
  @MainActor
  package func call<T>(_ method: String, params: [String: JSON] = [:], acknowledge: Bool = false,
    timeout: TimeInterval, decode: @escaping @Sendable (JSON) throws -> T) throws -> T {
    let box = Box<Result<T, Error>>()
    let done = DispatchSemaphore(value: 0)
    queue.async { [self] in
      box.value = run(method, params, acknowledge, timeout, decode)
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

  /// The newest delivery sequence received, for requests that report it themselves.
  package func noteReceived(_ sequence: Int) {
    queue.async { [self] in received = max(received, sequence) }
  }

  private func run<T>(_ method: String, _ params: [String: JSON], _ acknowledge: Bool,
    _ timeout: TimeInterval?, _ decode: (JSON) throws -> T) -> Result<T, Error> {
    var params = params
    if acknowledge { params["after"] = .int(received) }
    do {
      let value = try decode(try transport(method, params, timeout))
      if let delivery = value as? HostDeliveryReply { received = max(received, delivery.deliverySequence) }
      return .success(value)
    } catch {
      if case SubagentBridgeServer.BridgeError.timedOut = error { onStall?() }
      return .failure(error)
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
