import Foundation

/// Codex banked resets through `codex app-server`, the JSON-RPC (one object per line)
/// server behind Codex's own clients. It handles the ChatGPT login itself, so Walrus
/// never touches Codex credentials. Each read or consume is one short-lived server.
public struct CodexResetProvider: BankedResetProvider {
  public let agent = "codex"
  public var support: BankedResetSupport { .apply }
  /// argv of the server; nil resolves `codex app-server` on the login PATH.
  let command: [String]?
  let timeout: TimeInterval

  public init() {
    self.init(command: nil)
  }

  /// `command` stands in for `codex app-server` (tests use a fake server).
  package init(command: [String]?, timeout: TimeInterval = 25) {
    self.command = command
    self.timeout = timeout
  }

  public func read() throws -> BankedResets {
    try session { rpc, deadline in
      let result = try rpc.request("account/rateLimits/read", [:], deadline: deadline)
      return try CodexResets.parseRead(result, now: Date())
    }
  }

  public func consume(creditID: String?, idempotencyKey: String) throws -> BankedResetOutcome {
    var params: [String: Any] = ["idempotencyKey": idempotencyKey]
    if let creditID { params["creditId"] = creditID }
    return try session { rpc, deadline in
      let result = try rpc.request("account/rateLimitResetCredit/consume", params, deadline: deadline)
      return try CodexResets.parseConsume(result)
    }
  }

  private func session<R>(_ body: (StdioRPC, Date) throws -> R) throws -> R {
    let argv: [String]
    if let command {
      argv = command
    } else {
      guard let exe = Shell.which("codex") else { throw BankedResetError.notInstalled("Codex CLI") }
      argv = [exe, "app-server"]
    }
    let dir = UsageProbe.probeDir
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let rpc = try StdioRPC(argv: argv, cwd: dir, env: Shell.environment)
    defer { rpc.close() }
    let deadline = Date().addingTimeInterval(timeout)
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    _ = try rpc.request(
      "initialize",
      ["clientInfo": ["name": "walrus", "title": "Walrus", "version": version], "capabilities": NSNull()],
      deadline: deadline)
    rpc.notify("initialized")
    return try body(rpc, deadline)
  }
}

/// Pure parsing of `codex app-server` replies. The types are GetAccountRateLimitsResponse,
/// RateLimitResetCredit and ConsumeAccountRateLimitResetCreditResponse in the protocol
/// that `codex app-server generate-ts --out <dir>` prints.
public enum CodexResets {
  public static func parseRead(_ result: Any, now: Date) throws -> BankedResets {
    guard let obj = result as? [String: Any] else { throw BankedResetError.malformed("rate limits") }
    var count = 0
    var credits: [BankedReset] = []
    if let summary = obj["rateLimitResetCredits"] as? [String: Any] {
      count = UsageReaders.num(summary["availableCount"]).flatMap { Int(exactly: $0.rounded(.down)) } ?? 0
      for c in summary["credits"] as? [[String: Any]] ?? [] {
        guard let id = c["id"] as? String, !id.isEmpty else { continue }
        // Only spendable credits count; "redeeming"/"redeemed" are already on their way out.
        if let status = c["status"] as? String, status != "available" { continue }
        if let type = c["resetType"] as? String, type != "codexRateLimits" { continue }
        credits.append(
          BankedReset(
            id: id, title: nonEmpty(c["title"]), detail: nonEmpty(c["description"]),
            grantedAt: seconds(c["grantedAt"]), expiresAt: seconds(c["expiresAt"])))
      }
    }
    // Expired credits can't be spent, whatever the count says.
    let live = credits.filter { ($0.expiresAt ?? .distantFuture) > now }
    let expired = credits.count - live.count
    return BankedResets(
      agent: "codex", available: max(0, count - expired), credits: live,
      usage: parseUsage(obj["rateLimits"], now: now), updated: now)
  }

  /// The `rateLimits` snapshot in the same reply: fresher than the rollout logs, which
  /// only update when Codex runs a turn (so a spent reset shows right away).
  static func parseUsage(_ value: Any?, now: Date) -> UsageSnapshot? {
    guard let rl = value as? [String: Any] else { return nil }
    var gauges: [UsageGauge] = []
    for key in ["primary", "secondary"] {
      guard let w = rl[key] as? [String: Any], let pct = UsageReaders.num(w["usedPercent"]),
        (0...100).contains(pct)
      else { continue }
      var label = key
      if let mins = UsageReaders.num(w["windowDurationMins"]).flatMap({ Int(exactly: $0) }), mins > 0 {
        label = UsageReaders.windowLabel(minutes: mins)
      }
      gauges.append(UsageGauge(label: label, percent: pct, resetsAt: seconds(w["resetsAt"])))
    }
    guard !gauges.isEmpty else { return nil }
    return UsageSnapshot(agent: "codex", gauges: UsageMerge.sorted(gauges), updated: now)
  }

  public static func parseConsume(_ result: Any) throws -> BankedResetOutcome {
    guard let obj = result as? [String: Any], let raw = obj["outcome"] as? String else {
      throw BankedResetError.malformed("consume")
    }
    return BankedResetOutcome(raw: raw)
  }

  private static func nonEmpty(_ v: Any?) -> String? {
    guard let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
    return s
  }

  private static func seconds(_ v: Any?) -> Date? {
    guard let raw = UsageReaders.num(v), raw > 0 else { return nil }
    let n = raw > 1e11 ? raw / 1000 : raw  // milliseconds
    guard n < 253_402_300_800 else { return nil }
    return Date(timeIntervalSince1970: n)
  }
}

/// A child process spoken to with newline-delimited JSON-RPC: requests by id, server
/// notifications ignored. Blocking, with one deadline per request.
package final class StdioRPC: @unchecked Sendable {
  private let process = Process()
  private let stdin = Pipe()
  private let stdout = Pipe()
  private let lock = NSLock()
  private var buffer = Data()
  private var replies: [Int: [String: Any]] = [:]
  private var eof = false
  private var nextID = 1
  private let arrived = DispatchSemaphore(value: 0)

  /// A server that exits early must not kill the app when we write to its stdin.
  private static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

  package init(argv: [String], cwd: URL?, env: [String: String]?) throws {
    guard let exe = argv.first else { throw BankedResetError.notInstalled("server") }
    _ = Self.ignoreSIGPIPE
    process.executableURL = URL(fileURLWithPath: exe)
    process.arguments = Array(argv.dropFirst())
    if let env { process.environment = env }
    if let cwd { process.currentDirectoryURL = cwd }
    process.standardInput = stdin
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice
    stdout.fileHandleForReading.readabilityHandler = { [weak self] h in
      self?.received(h.availableData)
    }
    do { try process.run() } catch {
      stdout.fileHandleForReading.readabilityHandler = nil
      throw BankedResetError.notInstalled(URL(fileURLWithPath: exe).lastPathComponent)
    }
  }

  private func received(_ chunk: Data) {
    lock.lock()
    if chunk.isEmpty {
      eof = true
      stdout.fileHandleForReading.readabilityHandler = nil
    } else {
      buffer.append(chunk)
      while let nl = buffer.firstIndex(of: 0x0A) {
        let line = buffer[buffer.startIndex..<nl]
        buffer.removeSubrange(buffer.startIndex...nl)
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
          let id = obj["id"] as? Int, obj["method"] == nil
        else { continue }
        replies[id] = obj
      }
    }
    lock.unlock()
    arrived.signal()
  }

  private func write(_ obj: [String: Any]) throws {
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else {
      throw BankedResetError.malformed("request")
    }
    do {
      try stdin.fileHandleForWriting.write(contentsOf: data + Data([0x0A]))
    } catch {
      throw BankedResetError.exited
    }
  }

  package func notify(_ method: String) {
    try? write(["method": method])
  }

  /// Send a request and wait for its reply's `result`.
  package func request(_ method: String, _ params: Any, deadline: Date) throws -> Any {
    // Never send a request (a consume above all) whose reply we wouldn't wait for.
    guard deadline.timeIntervalSinceNow > 0 else { throw BankedResetError.timeout(stage: method) }
    lock.lock()
    let id = nextID
    nextID += 1
    lock.unlock()
    try write(["id": id, "method": method, "params": params])
    while true {
      lock.lock()
      let reply = replies.removeValue(forKey: id)
      let closed = eof
      lock.unlock()
      if let reply {
        if let err = reply["error"] as? [String: Any] {
          throw BankedResetError.rpc((err["message"] as? String) ?? "\(method) failed")
        }
        return reply["result"] ?? NSNull()
      }
      if closed { throw BankedResetError.exited }
      let left = deadline.timeIntervalSinceNow
      guard left > 0 else { throw BankedResetError.timeout(stage: method) }
      _ = arrived.wait(timeout: .now() + min(left, 0.5))
    }
  }

  package func close() {
    try? stdin.fileHandleForWriting.close()
    stdout.fileHandleForReading.readabilityHandler = nil
    guard process.isRunning else { return }
    process.terminate()
    let pid = process.processIdentifier
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [process] in
      if process.isRunning { kill(pid, SIGKILL) }
    }
  }
}
