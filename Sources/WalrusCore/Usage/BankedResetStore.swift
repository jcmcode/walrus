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
  /// Reads are reused for this long unless forced.
  @ObservationIgnored public var maxAge: TimeInterval = 300

  /// `hub` receives the fresh usage gauges a read returns (nil: don't report).
  public init(providers: [any BankedResetProvider]? = nil, hub: UsageHub? = nil) {
    var map: [String: any BankedResetProvider] = [:]
    for p in providers ?? BankedResetProviders.default() { map[p.agent] = p }
    self.providers = map
    self.hub = hub
  }

  public func support(for agent: String) -> BankedResetSupport {
    providers[agent]?.support ?? .unsupported(reason: BankedResetProviders.unknownReason)
  }

  public func state(for agent: String) -> State { states[agent] ?? .idle }

  public var loaded: [String: BankedResets] {
    states.compactMapValues { if case .loaded(let r) = $0 { return r } else { return nil } }
  }

  /// Read `agent`'s resets unless a read is in flight or recent enough.
  public func refresh(_ agent: String, force: Bool = false) async {
    guard let provider = providers[agent], provider.support.canRead else { return }
    if states[agent] == .loading { return }
    if !force, let last = lastRead[agent], Date().timeIntervalSince(last) < maxAge { return }
    if case .loaded = states[agent] {} else { states[agent] = .loading }
    lastRead[agent] = Date()
    let result = await Task.detached(priority: .utility) { Result_(catching: provider.read) }.value
    switch result {
    case .success(let resets):
      states[agent] = .loaded(resets)
      if let usage = resets.usage, let hub {
        for g in usage.gauges { hub.report(agent: agent, gauge: g, at: usage.updated ?? Date()) }
      }
      // A confirmation built from an older read may describe a credit that is gone.
      if let p = pending[agent], let id = p.creditID, !resets.credits.contains(where: { $0.id == id }) {
        pending[agent] = nil
      }
    case .failure(let error):
      // Keep showing the last good read; a failed refresh only matters with nothing to show.
      if case .loaded = states[agent] {} else { states[agent] = .failed(String(describing: error)) }
      lastRead[agent] = nil
    }
  }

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
    results[agent] = nil
    pending[agent] = c
    return c
  }

  public func cancel(_ agent: String) {
    pending[agent] = nil
  }

  /// Step two: spend the reset the user just approved. Refuses anything but the pending
  /// confirmation. When the agent can't confirm the outcome (timeout, crash), the
  /// confirmation stays pending so a retry reuses its idempotency key.
  @discardableResult
  public func apply(_ confirmation: BankedResetConfirmation) async -> Result? {
    let agent = confirmation.agent
    guard pending[agent] == confirmation, !applying.contains(agent),
      let provider = providers[agent], provider.support.canApply
    else { return nil }
    applying.insert(agent)
    defer { applying.remove(agent) }
    let key = confirmation.id.uuidString
    let credit = confirmation.creditID
    let outcome = await Task.detached(priority: .userInitiated) {
      Result_ { try provider.consume(creditID: credit, idempotencyKey: key) }
    }.value
    let result: Result
    switch outcome {
    case .success(let o):
      pending[agent] = nil
      result = Result(ok: o.spent, message: o.message, at: Date())
    case .failure(let error):
      result = Result(
        ok: false,
        message: "Couldn't confirm the reset (\(error)). Retrying is safe: it can't spend a second reset",
        at: Date())
    }
    results[agent] = result
    await refresh(agent, force: true)
    if result.ok, case .loaded(let r) = state(for: agent) {
      let left = r.available == 1 ? "1 reset left" : "\(r.available) resets left"
      results[agent]?.message = "\(result.message) · \(left)"
    }
    return results[agent]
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
