import Foundation

/// Public API list prices, used to say what subscription usage would have cost on the API.
/// Bundled rather than fetched, so the usage page never touches the network. Costs are worked
/// out when shown, so a corrected price also corrects the past.
public struct ModelPrice: Equatable, Sendable {
  /// Dollars per million tokens.
  public var input: Double
  public var output: Double
  public var cached: Double
  /// Above `Long.above` prompt tokens the whole request is billed at a higher rate.
  public struct Long: Equatable, Sendable {
    public var above: Int
    public var input: Double
    public var output: Double
  }
  public var long: Long?
  /// What Claude's fast mode or Codex's (OpenAI's priority tier) multiplies the price by.
  public var fast: Double

  /// Every vendor here charges 1.25x input to write the cache, and Anthropic 2x for the
  /// one-hour cache.
  static let cacheWrite = 1.25
  static let cacheWriteHour = 2.0

  init(_ input: Double, _ output: Double, cached: Double, long: Long? = nil, fast: Double = 2) {
    self.input = input
    self.output = output
    self.cached = cached
    self.long = long
    self.fast = fast
  }

  /// When the table below was last checked against the vendors' published prices.
  public static let checked = "December 2026"

  /// Prompt sizes at which some model's price changes. The ledger sums requests on either
  /// side of these separately.
  static let promptTiers = [100_000, 200_000, 272_000]

  /// The price on `day`, which matters for models launched at a temporary discount.
  public static func of(_ model: String, on day: Date) -> ModelPrice? {
    if let early = introductory[model], day < early.until { return early.price }
    return table[model]
  }

  public func cost(_ t: TokenCounts, fast: Bool = false, promptAbove: Int = 0) -> Double {
    var inRate = input, outRate = output, cacheRate = cached
    if let long, promptAbove >= long.above {
      inRate *= long.input
      cacheRate *= long.input
      outRate *= long.output
    }
    let dollars =
      Double(t.input) * inRate + Double(t.cached) * cacheRate + Double(t.output) * outRate
      + Double(t.cacheWrite) * inRate * Self.cacheWrite + Double(t.cacheWriteHour) * inRate * Self.cacheWriteHour
    return dollars / 1_000_000 * (fast ? self.fast : 1)
  }

  private static let gptLong = Long(above: 272_000, input: 2, output: 1.5)
  private static let geminiLong = Long(above: 200_000, input: 2, output: 1.5)

  private static let introductory: [String: (until: Date, price: ModelPrice)] = {
    let newYear = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2027, month: 1, day: 1)) ?? .distantPast
    let flash = ModelPrice(0.75, 3.75, cached: 0.075)
    return ["gemini-3.8-flash": (newYear, flash), "gemini-3.6-flash": (newYear, flash)]
  }()

  private static let table: [String: ModelPrice] = [
    "claude-fable-5-2": .init(8, 40, cached: 0.2),
    "claude-fable-5-1": .init(10, 50, cached: 0.25),
    "claude-fable-5": .init(10, 50, cached: 1),
    "claude-opus-5-6": .init(4, 20, cached: 0.2),
    "claude-opus-5-5": .init(4, 20, cached: 0.2),
    "claude-opus-5": .init(5, 25, cached: 0.5),
    "claude-opus-4-8": .init(5, 25, cached: 0.5),
    "claude-opus-4-7": .init(5, 25, cached: 0.5),
    "claude-opus-4-6": .init(5, 25, cached: 0.5),
    "claude-opus-4-5": .init(5, 25, cached: 0.5),
    "claude-sonnet-5-6": .init(2, 10, cached: 0.1),
    "claude-sonnet-5-5": .init(2, 10, cached: 0.1),
    "claude-sonnet-5": .init(2, 10, cached: 0.2),
    "claude-sonnet-4-6": .init(3, 15, cached: 0.3),
    "claude-sonnet-4-5": .init(3, 15, cached: 0.3),
    "claude-haiku-5-5": .init(0.1, 0.5, cached: 0.01, long: .init(above: 100_000, input: 5, output: 5)),
    "claude-haiku-4-5": .init(1, 5, cached: 0.1),

    "gpt-6.3-astra": .init(8, 40, cached: 0.4, long: gptLong),
    "gpt-6.2-astra": .init(8, 40, cached: 0.4, long: gptLong),
    "gpt-6-astra": .init(10, 50, cached: 1, long: gptLong),
    "gpt-6.2-sol": .init(2, 10, cached: 0.1, long: gptLong),
    "gpt-6.1-sol": .init(2, 10, cached: 0.1, long: gptLong),
    "gpt-6-sol": .init(2, 10, cached: 0.2, long: gptLong),
    "gpt-6.1-terra": .init(1, 5, cached: 0.05, long: gptLong),
    "gpt-6-luna": .init(0.1, 0.5, cached: 0.01, long: gptLong),
    "gpt-5.6": .init(5, 30, cached: 0.5, long: gptLong),
    "gpt-5.6-sol": .init(5, 30, cached: 0.5, long: gptLong),
    "gpt-5.6-terra": .init(2, 12, cached: 0.2, long: gptLong),
    "gpt-5.6-luna": .init(0.2, 1.2, cached: 0.02, long: gptLong),
    "gpt-5.5": .init(5, 30, cached: 0.5, long: gptLong, fast: 2.5),
    "gpt-5.4": .init(2.5, 15, cached: 0.25, long: gptLong),
    "gpt-5.4-mini": .init(0.75, 4.5, cached: 0.075),
    "gpt-5.3-codex": .init(1.75, 14, cached: 0.175),

    "gemini-4-carbon": .init(4, 20, cached: 0.2),
    "gemini-4-argon": .init(4, 20, cached: 0.2),
    "gemini-4-neon": .init(3, 15, cached: 0.15),
    "gemini-4-hydrogen": .init(1.5, 7.5, cached: 0.075),
    // Google sells it as gemini-helium; Antigravity logs it with the 4.
    "gemini-helium": .init(1.5, 7.5, cached: 0.075),
    "gemini-4-helium": .init(1.5, 7.5, cached: 0.075),
    "gemini-3.8-flash": .init(1.5, 7.5, cached: 0.15),
    "gemini-3.7-flash": .init(1.5, 7.5, cached: 0.15),
    "gemini-3.6-flash": .init(1.5, 7.5, cached: 0.15),
    "gemini-3.5-flash": .init(1.5, 9, cached: 0.15),
    "gemini-3.1-pro-preview": .init(2, 12, cached: 0.2, long: geminiLong),
  ]
}
