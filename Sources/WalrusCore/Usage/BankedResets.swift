import Foundation

/// Banked usage resets: one-off credits that refill an agent's plan limits when spent.
///
/// What each agent exposes (investigated Dec 2026 with codex-cli 0.172, Claude Code
/// 2.1.333 and agy 1.5.21; everything read-only, no reset was ever spent):
///
/// - **Codex: read + apply.** `codex app-server` (JSON-RPC over stdio, the same server
///   Codex's own clients use) answers `account/rateLimits/read` with
///   `rateLimitResetCredits {availableCount, credits: [{id, title, grantedAt, expiresAt,…}]}`
///   and spends one with `account/rateLimitResetCredit/consume {idempotencyKey, creditId}`,
///   whose outcome is `reset`, `nothingToReset`, `noCredit` or `alreadyRedeemed`. The
///   rollout logs that feed the usage gauges don't carry resets. See `CodexResets`.
/// - **Claude: unsupported.** Claude Code has a hidden `/limit-reset` command, enabled per
///   account by a server-side flag and only in its interactive terminal UI. Its data comes
///   from the private `api/oauth/usage` endpoint, which needs the user's OAuth token from
///   the Keychain, and Walrus never reads credentials.
/// - **Antigravity (agy): unsupported.** agy has banked quota resets
///   (`QuotaSummary.banked_resets`: reset_id, display_label, expire_time, claimable,
///   remaining_count) behind a server flag. It lists and claims them only in its
///   interactive `/usage` panel; print mode (`agy -p "/usage" --output-format json`) has no
///   banked-reset field, and claiming goes through agy's internal language server.
///
/// Nothing here ever spends a reset by itself: `BankedResetStore.apply` only accepts the
/// `BankedResetConfirmation` it issued for the user to approve.
public struct BankedReset: Equatable, Sendable, Identifiable {
  /// The agent's opaque credit id.
  public var id: String
  /// Display title from the agent ("Full reset").
  public var title: String?
  public var detail: String?
  public var grantedAt: Date?
  /// nil: never expires.
  public var expiresAt: Date?

  public init(id: String, title: String? = nil, detail: String? = nil, grantedAt: Date? = nil, expiresAt: Date? = nil) {
    self.id = id
    self.title = title
    self.detail = detail
    self.grantedAt = grantedAt
    self.expiresAt = expiresAt
  }
}

/// One agent's banked resets, as last read.
public struct BankedResets: Equatable, Sendable {
  public var agent: String
  /// How many resets the account holds. Can exceed `credits.count`: the agent may cap
  /// the detail rows or skip them.
  public var available: Int
  /// Available credits with details, soonest-expiring first.
  public var credits: [BankedReset]
  /// Fresh plan usage read alongside the resets (Codex returns both in one call).
  public var usage: UsageSnapshot?
  public var updated: Date

  public init(agent: String, available: Int, credits: [BankedReset], usage: UsageSnapshot? = nil, updated: Date) {
    self.agent = agent
    self.available = max(0, available, credits.count)
    self.credits = BankedResets.sorted(credits)
    self.usage = usage
    self.updated = updated
  }

  /// Soonest expiry first; resets that never expire last.
  static func sorted(_ credits: [BankedReset]) -> [BankedReset] {
    credits.sorted { a, b in
      switch (a.expiresAt, b.expiresAt) {
      case let (x?, y?): return x != y ? x < y : a.id < b.id
      case (.some, nil): return true
      case (nil, .some): return false
      case (nil, nil): return a.id < b.id
      }
    }
  }

  /// The credit to spend next: the one that expires soonest.
  public var next: BankedReset? { credits.first }

  /// "2 resets · 1 expires in 5d", "1 reset · expires in 18h", "No banked resets".
  public func summary(now: Date = Date()) -> String {
    guard available > 0 else { return "No banked resets" }
    let count = available == 1 ? "1 reset" : "\(available) resets"
    guard let soonest = next?.expiresAt else { return count }
    let n = credits.filter { $0.expiresAt.map { BankedResets.sameExpiry($0, soonest) } ?? false }.count
    let when = soonest <= now ? "expired" : "expires in \(BankedResets.expiresIn(soonest, now: now))"
    if available == 1 { return "\(count) · \(when)" }
    return "\(count) · \(n) \(n == 1 ? when : when.replacingOccurrences(of: "expires", with: "expire"))"
  }

  /// Whether the next reset expires within `window` (the UI warns about it).
  public func expiresSoon(now: Date = Date(), within window: TimeInterval = 2 * 86400) -> Bool {
    guard let e = next?.expiresAt else { return false }
    return e.timeIntervalSince(now) < window
  }

  /// Coarse countdown for expiries: "5d", "18h", "40m".
  public static func expiresIn(_ date: Date, now: Date = Date()) -> String {
    let s = max(0, date.timeIntervalSince(now))
    if s >= 86400 { return "\(Int(s / 86400))d" }
    if s >= 3600 { return "\(Int(s / 3600))h" }
    return "\(max(1, Int(s / 60)))m"
  }

  /// Within an hour of each other counts as "the same" expiry for the summary.
  private static func sameExpiry(_ a: Date, _ b: Date) -> Bool { abs(a.timeIntervalSince(b)) < 3600 }

  /// What the user approves before a reset is spent, or nil when there is nothing to spend.
  /// `usage` (the agent's current gauges) lets the message say how much is being refilled.
  public func confirmation(agentName: String, usage current: UsageSnapshot? = nil, now: Date = Date())
    -> BankedResetConfirmation?
  {
    guard available > 0 else { return nil }
    let credit = next
    var lines: [String] = []
    let title = available == 1 ? "Use your only \(agentName) reset?" : "Use 1 of \(available) \(agentName) resets?"
    let kind = credit?.title.map { "“\($0)”" } ?? "reset"
    var spend = "Spends one \(kind)"
    if let e = credit?.expiresAt {
      spend += " (expires \(e.formatted(.dateTime.month(.abbreviated).day())))"
    } else if credit == nil {
      spend += ", chosen by \(agentName)"
    }
    spend += " to refill \(agentName)'s usage limits now."
    lines.append(spend)
    // The newer of the panel's gauges and the ones read with the resets, rolled to `now`.
    let newest = [usage, current].compactMap { $0 }.max { ($0.updated ?? .distantPast) < ($1.updated ?? .distantPast) }
    let rolled = newest.map { s in
      UsageSnapshot(agent: s.agent, gauges: s.gauges.map { UsageMerge.rolled($0, now: now) }, updated: s.updated)
    }
    if let head = rolled.flatMap(UsageMerge.headline) {
      let pct = Int(head.percent.rounded())
      let window = UsageMerge.windowName(UsageMerge.split(head.label).window)
      lines.append("Current \(window) usage: \(pct)%." + (pct < 50 ? " Most of that limit is still unused." : ""))
    }
    let left = available - 1
    lines.append(left == 0 ? "No resets will be left. This can't be undone." : "\(left) will be left. This can't be undone.")
    return BankedResetConfirmation(
      agent: agent, creditID: credit?.id, title: title, message: lines.joined(separator: " "))
  }
}

/// The user-facing description of one reset about to be spent. Its `id` doubles as the
/// idempotency key, so retrying the same confirmation can never spend two resets.
public struct BankedResetConfirmation: Equatable, Sendable, Identifiable {
  public let id: UUID
  public let agent: String
  /// nil: let the agent pick (it only reported a count).
  public let creditID: String?
  public let title: String
  public let message: String
  public var actionLabel: String { "Use reset" }

  package init(id: UUID = UUID(), agent: String, creditID: String?, title: String, message: String) {
    self.id = id
    self.agent = agent
    self.creditID = creditID
    self.title = title
    self.message = message
  }
}

/// What the agent said after a consume request.
public enum BankedResetOutcome: Equatable, Sendable {
  case reset, nothingToReset, noCredit, alreadyRedeemed
  case other(String)

  public init(raw: String) {
    switch raw {
    case "reset": self = .reset
    case "nothingToReset": self = .nothingToReset
    case "noCredit": self = .noCredit
    case "alreadyRedeemed": self = .alreadyRedeemed
    default: self = .other(raw)
    }
  }

  /// Did this spend a reset?
  public var spent: Bool { self == .reset }

  public var message: String {
    switch self {
    case .reset: return "Reset applied"
    case .nothingToReset: return "Nothing to reset, so no reset was used"
    case .noCredit: return "No reset was available, so nothing was used"
    case .alreadyRedeemed: return "That reset was already used"
    case .other(let raw): return "Unexpected reply “\(raw)”. Check usage before retrying"
    }
  }
}

/// How far Walrus can go with an agent's resets.
public enum BankedResetSupport: Equatable, Sendable {
  /// List and spend resets.
  case apply
  /// List only; `reason` says why they can't be spent from Walrus.
  case readOnly(reason: String)
  /// Not readable; `reason` explains (shown as a tooltip).
  case unsupported(reason: String)

  public var canRead: Bool {
    if case .unsupported = self { return false }
    return true
  }

  public var canApply: Bool { self == .apply }

  public var reason: String? {
    switch self {
    case .apply: return nil
    case .readOnly(let r), .unsupported(let r): return r
    }
  }
}

public enum BankedResetError: Error, Equatable, Sendable, CustomStringConvertible {
  case notInstalled(String)
  case timeout(stage: String)
  case exited
  case rpc(String)
  case malformed(String)
  case unsupported

  public var description: String {
    switch self {
    case .notInstalled(let cli): return "\(cli) isn't installed"
    case .timeout(let stage): return "Timed out (\(stage))"
    case .exited: return "The agent's server exited early"
    case .rpc(let m): return m
    case .malformed(let what): return "Unexpected reply (\(what))"
    case .unsupported: return "Not supported for this agent"
    }
  }
}

/// Reads and spends one agent's banked resets. Implementations block; call them off the
/// main thread (the store does).
public protocol BankedResetProvider: Sendable {
  var agent: String { get }
  var support: BankedResetSupport { get }
  func read() throws -> BankedResets
  /// Spends a reset. Only `BankedResetStore.apply` calls this, with a confirmation the
  /// user accepted.
  func consume(creditID: String?, idempotencyKey: String) throws -> BankedResetOutcome
}

/// An agent whose resets Walrus can't read; `reason` is the tooltip.
public struct UnsupportedResetProvider: BankedResetProvider {
  public let agent: String
  public let reason: String

  public init(agent: String, reason: String) {
    self.agent = agent
    self.reason = reason
  }

  public var support: BankedResetSupport { .unsupported(reason: reason) }
  public func read() throws -> BankedResets { throw BankedResetError.unsupported }
  public func consume(creditID: String?, idempotencyKey: String) throws -> BankedResetOutcome {
    throw BankedResetError.unsupported
  }
}

public enum BankedResetProviders {
  public static let claudeReason =
    "Claude Code offers limit resets only in its own terminal UI (/limit-reset), when your account has them. "
    + "The reset data comes from a private endpoint that needs your Claude login token, which Walrus never reads. "
    + "Switch the thread to Terminal UI mode and run /limit-reset there."
  public static let agyReason =
    "Antigravity lists and claims banked resets only in its interactive /usage panel. "
    + "Its scriptable output doesn't include them, so Walrus can't read or apply them. "
    + "Open /usage in agy's Terminal UI mode to claim one."

  public static func `default`() -> [any BankedResetProvider] {
    [
      CodexResetProvider(),
      UnsupportedResetProvider(agent: "claude", reason: claudeReason),
      UnsupportedResetProvider(agent: "agy", reason: agyReason),
    ]
  }

  static let unknownReason = "Walrus doesn't know how to read banked resets for this agent."
}
