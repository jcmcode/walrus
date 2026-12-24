import Foundation

/// Times as the console and request lists show them.
public enum BrowserClock {
  private static let formatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "HH:mm:ss.SSS"
    return f
  }()

  public static func time(_ date: Date) -> String { formatter.string(from: date) }
}

/// One finished `fetch` or `XMLHttpRequest`, as the page's hook reported it. It holds what
/// explains a failure and nothing that could carry a secret: no bodies, headers or query strings.
///
/// The page can post to the hook's handler itself, so everything is checked and cut again here.
public struct BrowserRequestRecord: Identifiable, Equatable, Sendable {
  public enum Outcome: Equatable, Sendable {
    case status(Int)
    /// No response: refused, offline, or blocked (CORS, mixed content). WebKit doesn't say which.
    case failed
    case timedOut
    /// The page aborted it, which is how apps drop requests they no longer need: not a failure.
    case cancelled
    /// A cross-origin response the page itself may not read, so its status is unknown.
    case opaque
  }

  public let id: Int
  public let date: Date
  public let method: String
  /// Origin and path only.
  public let url: String
  public let outcome: Outcome
  public let milliseconds: Int

  public static let maxURLCharacters = 300

  public init(id: Int, date: Date = Date(), method: String, url: String, outcome: Outcome, milliseconds: Int) {
    self.id = id
    self.date = date
    self.method = method
    self.url = url
    self.outcome = outcome
    self.milliseconds = milliseconds
  }

  /// A record from the hook's message, or nil if it isn't one.
  public init?(id: Int, date: Date = Date(), message: [String: Any]) {
    guard let url = (message["url"] as? String).flatMap(Self.shown), let kind = message["outcome"] as? String else {
      return nil
    }
    let outcome: Outcome
    switch kind {
    case "status":
      guard let code = (message["status"] as? NSNumber)?.intValue, (100...999).contains(code) else { return nil }
      outcome = .status(code)
    case "error": outcome = .failed
    case "timeout": outcome = .timedOut
    case "abort": outcome = .cancelled
    case "opaque": outcome = .opaque
    default: return nil
    }
    let method = (message["method"] as? String ?? "GET").uppercased()
    let token = method.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || $0 == "-") }
    let ms = (message["ms"] as? NSNumber)?.doubleValue ?? 0
    self.init(
      id: id, date: date, method: !method.isEmpty && method.count <= 16 && token ? method : "?", url: url,
      outcome: outcome, milliseconds: ms.isFinite ? Int(min(max(ms, 0), 86_400_000)) : 0)
  }

  /// The part of a URL that is safe to show. A `data:` or `blob:` URL holds content rather than
  /// an address, so only its scheme is kept.
  static func shown(_ raw: String) -> String? {
    guard raw.count <= 100_000, var parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased() else {
      return nil
    }
    guard scheme == "http" || scheme == "https" else { return scheme + ":" }
    guard let host = parts.host, !host.isEmpty else { return nil }
    parts.query = nil
    parts.fragment = nil
    parts.user = nil
    parts.password = nil
    guard let url = parts.string.map(ComposerSnippet.plain) else { return nil }
    return url.count > maxURLCharacters ? String(url.prefix(maxURLCharacters - 1)) + "…" : url
  }

  public var isFailure: Bool {
    switch outcome {
    case .status(let code): return code >= 400
    case .failed, .timedOut: return true
    case .cancelled, .opaque: return false
    }
  }

  /// `POST http://localhost:3000/api/cart → 500 (34 ms)`
  public var line: String {
    let result: String
    switch outcome {
    case .status(let code): result = "\(code)"
    case .failed: result = "failed, no response"
    case .timedOut: result = "timed out"
    case .cancelled: result = "cancelled by the page"
    case .opaque: result = "opaque response"
    }
    return "\(method) \(url) → \(result) (\(milliseconds) ms)"
  }
}
