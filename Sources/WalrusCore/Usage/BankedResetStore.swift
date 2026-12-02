import Foundation
import Observation

/// Banked resets per agent for the usage panel. Reads happen only when the panel asks
/// (an agent's row is on screen), never in the background loop, because each Codex
/// read starts a short-lived `codex app-server`.
///
/// Spending is a two-step flow the store enforces: `requestConfirmation` issues a
/// `BankedResetConfirmation` describing exactly what will be spent, and `apply` accepts
/// only that pending confirmation. Nothing else here spends a reset.
@MainActor
@Observable
public final class BankedResetStore {
  public enum State: Equatable, Sendable {
    case idle
    case loading
    case loaded(BankedResets)
    case failed(String)
  }

  /// The end of an apply, kept until the next read or confirmation.
  public struct Result: Equatable, Sendable {
    public var ok: Bool
    public var message: String
    public var at: Date

    public init(ok: Bool, message: String, at: Date = Date()) {
      self.ok = ok
      self.message = message
      self.at = at
    }
  }

  public private(set) var states: [String: State] = [:]
  public private(set) var pending: [String: BankedResetConfirmation] = [:]
  public private(set) var applying: Set<String> = []
  public private(set) var results: [String: Result] = [:]

  @ObservationIgnored private let providers: [String: any BankedResetProvider]
  @ObservationIgnored private let hub: UsageHub?
  @ObservationIgnored private var lastRead: [String: Date] = [:]
  /// The read whose reply will be used, per agent (observed: the UI disables refresh).
  private var inFlight: [String: UUID] = [:]
  /// Confirmations whose spend was sent but not confirmed.
  @ObservationIgnored private var uncertain: [String: BankedResetConfirmation] = [:]
  /// Reads are reused for this long unless forced.
  @ObservationIgnored public var maxAge: TimeInterval = 300

  /// `hub` receives the fresh usage gauges a read returns (nil: don't report).
  public init(providers: [any BankedResetProvider]? = nil, hub: UsageHub? = nil) {
    var map: [String: any BankedResetProvider] = [:]
    for p in providers ?? BankedResetProviders.default() { map[p.agent] = p }
    self.providers = map
    self.hub = hub
  }

  /// Whether Walrus knows this agent at all (unknown agents get a generic tooltip).
  public func knows(_ agent: String) -> Bool { providers[agent] != nil }

  public func support(for agent: String) -> BankedResetSupport {
    providers[agent]?.support ?? .unsupported(reason: BankedResetProviders.unknownReason)
  }

  public func state(for agent: String) -> State { states[agent] ?? .idle }

  public var loaded: [String: BankedResets] {
    states.compactMapValues { if case .loaded(let r) = $0 { return r } else { return nil } }
  }

  /// Read `agent`'s resets unless a read or a spend is in flight, or the last read is
  /// recent enough.
  public func refresh(_ agent: String, force: Bool = false) async {
    guard providers[agent]?.support.canRead == true, inFlight[agent] == nil, !applying.contains(agent)
    else { return }
    if !force, let last = lastRead[agent], Date().timeIntervalSince(last) < maxAge { return }
    await read(agent)
  }

  public func isReading(_ agent: String) -> Bool { inFlight[agent] != nil }

  /// One read. A newer read (or a spend) supersedes it, so a stale reply never
  /// overwrites fresher state. Returns whether this read's reply was used.
  @discardableResult
  private func read(_ agent: String) async -> Bool {
    guard let provider = providers[agent] else { return false }
    let token = UUID()
    inFlight[agent] = token
    if case .loaded = states[agent] {} else { states[agent] = .loading }
    lastRead[agent] = Date()
    let result = await Task.detached(priority: .utility) { Result_(catching: provider.read) }.value
    guard inFlight[agent] == token else { return false }
    inFlight[agent] = nil
    switch result {
    case .success(let resets):
      states[agent] = .loaded(resets)
      if let usage = resets.usage, let hub {
        for g in usage.gauges { hub.report(agent: agent, gauge: g, at: usage.updated ?? Date()) }
      }
      settlePending(agent, resets)
      return true
    case .failure(let error):
      // Keep showing the last good read; a failed refresh only matters with nothing to show.
      if case .loaded = states[agent] {} else { states[agent] = .failed(String(describing: error)) }
      lastRead[agent] = nil
      return false
    }
  }

  /// Drop a confirmation whose credit is gone. If its spend was unconfirmed, the credit
  /// leaving means the spend most likely went through: say so instead of inviting a retry.
  private func settlePending(_ agent: String, _ resets: BankedResets) {
    guard let p = pending[agent], !applying.contains(agent) else { return }
    let gone = resets.available == 0 || (p.creditID.map { id in !resets.credits.contains { $0.id == id } } ?? false)
    guard gone else { return }
    pending[agent] = nil
    if uncertain[agent] == p {
      uncertain[agent] = nil
      results[agent] = Result(ok: false, message: Self.probablyAppliedMessage)
    }
  }

  static let probablyAppliedMessage =
    "The reset was probably applied: that credit is no longer available. Check usage before using another"
  static let uncertainCancelledMessage =
    "The last attempt may have gone through. Check usage before using another reset"

  /// Step one of spending: describe what will be spent. Returns nil when the agent can't
  /// apply resets or none are loaded.
  @discardableResult
  public func requestConfirmation(_ agent: String, agentName: String, usage: UsageSnapshot? = nil)
    -> BankedResetConfirmation?
  {
    guard support(for: agent).canApply, !applying.contains(agent),
      case .loaded(let resets) = state(for: agent),
      let c = resets.confirmation(agentName: agentName, usage: usage)
    else { return nil }
    // An unconfirmed spend keeps its confirmation (and idempotency key) until settled.
    if let p = pending[agent], uncertain[agent] == p { return p }
    results[agent] = nil
    pending[agent] = c
    return c
  }

  /// Dismiss the confirmation. Ignored while the spend is in flight.
  public func cancel(_ agent: String) {
    guard !applying.contains(agent), let p = pending[agent] else { return }
    pending[agent] = nil
    if uncertain[agent] == p {
      uncertain[agent] = nil
      results[agent] = Result(ok: false, message: Self.uncertainCancelledMessage)
    }
  }

  /// Step two: spend the reset the user just approved. Refuses anything but the pending
  /// confirmation. When the outcome is unknown (timeout, crash, unexpected reply), the
  /// confirmation stays pending so a retry reuses its idempotency key.
  @discardableResult
  public func apply(_ confirmation: BankedResetConfirmation) async -> Result? {
    let agent = confirmation.agent
    guard pending[agent] == confirmation, !applying.contains(agent),
      let provider = providers[agent], provider.support.canApply
    else { return nil }
    applying.insert(agent)
    inFlight[agent] = nil  // replies to reads started before the spend are now stale
    let key = confirmation.id.uuidString
    let credit = confirmation.creditID
    let outcome = await Task.detached(priority: .userInitiated) {
      Result_ { try provider.consume(creditID: credit, idempotencyKey: key) }
    }.value
    var result: Result
    switch outcome {
    case .success(let o) where !Self.isUnknown(o):
      pending[agent] = nil
      uncertain[agent] = nil
      result = Result(ok: o.spent, message: o.message)
    case .success(let o):
      uncertain[agent] = confirmation
      result = Result(ok: false, message: "\(o.message). Retrying is safe: it reuses the same request")
    case .failure(let error):
      uncertain[agent] = confirmation
      result = Result(
        ok: false,
        message: "Couldn't confirm the reset (\(error)). Retrying is safe: it can't spend a second reset")
    }
    results[agent] = result
    applying.remove(agent)
    let fresh = await read(agent)
    if result.ok, fresh, case .loaded(let r) = state(for: agent) {
      let left = r.available == 1 ? "1 reset left" : "\(r.available) resets left"
      result.message += " · \(left)"
      results[agent] = result
    }
    return results[agent]
  }

  private static func isUnknown(_ o: BankedResetOutcome) -> Bool {
    if case .other = o { return true }
    return false
  }

  /// Fixed state for design snapshots and tests.
  package func seed(
    _ agent: String, state: State, pending: BankedResetConfirmation? = nil, result: Result? = nil,
    applying: Bool = false
  ) {
    states[agent] = state
    self.pending[agent] = pending
    results[agent] = result
    if applying { self.applying.insert(agent) } else { self.applying.remove(agent) }
    lastRead[agent] = Date()
  }
}

/// `Swift.Result` with the store's nested `Result` out of the way.
private typealias Result_<T> = Swift.Result<T, any Error>
