import Foundation

/// Installs npm-distributed ACP adapters into the managed adapters dir on demand.
public enum AdapterInstaller {
  /// `@agentclientprotocol/claude-agent-acp` declares `engines.node >= 22`.
  public static let minimumNodeMajor = 22

  public struct InstallError: Error, CustomStringConvertible {
    public var description: String
  }

  /// `"v22.14.0"` → `22`.
  package static func parseNodeMajor(_ raw: String) -> Int? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let pattern = #"\A[vV]?([0-9]+)\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z"#
    guard trimmed.range(of: pattern, options: .regularExpression) != nil else { return nil }
    return Int(trimmed.drop(while: { $0 == "v" || $0 == "V" }).prefix(while: { $0 != "." }))
  }

  /// Probe the same PATH that the adapter's shebang and npm use.
  static func nodeVersion(path: String?) throws -> (raw: String, major: Int) {
    let r = Shell.run(["node", "--version"], timeout: 5, path: path)
    guard r.ok else {
      let detail = switch r.status {
      case 127 where r.stderr == "not found: node": "node was not found on PATH"
      case 124: "'node --version' timed out"
      default: "'node --version' failed (status \(r.status))"
      }
      throw InstallError(description: detail)
    }
    let raw = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let major = parseNodeMajor(raw) else {
      let detail = raw.isEmpty ? "no version output" : "an invalid version: \(raw.prefix(120))"
      throw InstallError(description: "'node --version' returned \(detail)")
    }
    return (raw, major)
  }

  static func hasSupportedNode(path: String?) -> Bool {
    guard let v = try? nodeVersion(path: path) else { return false }
    return v.major >= minimumNodeMajor
  }

  package static func validateNodeRuntime(
    for spec: AgentSpec,
    requireNpm: Bool = false,
    nodeVersionProvider: (() throws -> (raw: String, major: Int))? = nil,
    hasNpm: (() -> Bool)? = nil
  ) throws {
    guard spec.npmPackage != nil else { return }
    let path = spec.env["PATH"].map(Paths.expand)
    let v: (raw: String, major: Int)
    do {
      v = try nodeVersionProvider?() ?? nodeVersion(path: path)
    } catch {
      throw InstallError(
        description:
          "Node.js \(minimumNodeMajor)+ is required for \(spec.name) (\(error)). Install Node.js or check your PATH.")
    }
    if v.major < minimumNodeMajor {
      throw InstallError(
        description:
          "Node.js \(minimumNodeMajor)+ is required for \(spec.name) (found \(v.raw)). Upgrade Node.js via `brew upgrade node` or your Node version manager.")
    }
    if requireNpm && !(hasNpm?() ?? (Shell.which("npm", path: path) != nil)) {
      throw InstallError(
        description:
          "npm was not found on PATH. Install npm or update your PATH to install the ACP adapter for \(spec.name).")
    }
  }

  /// An install already running for its package counts: npm links the binary before it finishes (or
  /// rolls back), so it isn't safe to launch yet.
  public static func needsInstall(_ spec: AgentSpec, dir: URL = Paths.adaptersDir) -> Bool {
    guard let pkg = spec.npmPackage else { return false }
    let key = InstallKey(dir: dir, package: pkg)
    return lock.withLock { inFlight[key] != nil } || ACPAgent.resolve(spec) == nil
  }

  /// Blocking; call off the main thread.
  public static func install(_ spec: AgentSpec, dir: URL = Paths.adaptersDir) throws {
    guard let pkg = spec.npmPackage else { return }
    if let reason = refusal { throw InstallError(description: reason) }
    try validateNodeRuntime(for: spec, requireNpm: true)
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let manifest = dir.appendingPathComponent("package.json")
    if !fm.fileExists(atPath: manifest.path) {
      let json = #"{ "name": "walrus-adapters", "private": true, "dependencies": {} }"# + "\n"
      try json.write(to: manifest, atomically: true, encoding: .utf8)
    }
    let r = Shell.run(
      ["npm", "i", "--save-exact", "--no-fund", "--no-audit", pkg], cwd: dir.path, timeout: 600,
      path: spec.env["PATH"].map(Paths.expand))
    guard r.ok else {
      let tail = (r.stderr.isEmpty ? r.stdout : r.stderr).split(separator: "\n").suffix(8)
        .joined(separator: "\n")
      throw InstallError(description: "npm install \(pkg) failed (status \(r.status))\n\(tail)")
    }
  }

  private static let lock = NSLock()
  private struct InstallKey: Hashable {
    let dir: URL
    let package: String
  }
  private static var inFlight: [InstallKey: Task<Void, Error>] = [:]
  nonisolated(unsafe) private static var refusalReason: String?

  /// Set in isolated runs: installs fail with `reason` instead of running npm in the user's real
  /// folder.
  public static func refuseInstalls(_ reason: String?) { lock.withLock { refusalReason = reason } }
  static var refusal: String? { lock.withLock { refusalReason } }

  /// One npm run at a time (concurrent installs into one dir race on package.json), off the Swift
  /// cooperative pool since `npm` blocks for up to minutes.
  private static let npmQueue = DispatchQueue(label: "walrus.adapter-installer", qos: .utility)

  /// Callers asking for a package that's already installing join that install.
  public static func ensure(_ spec: AgentSpec, dir: URL = Paths.adaptersDir) async throws {
    guard let pkg = spec.npmPackage else { return }
    let key = InstallKey(dir: dir, package: pkg)
    let task: Task<Void, Error>? = try lock.withLock {
      if let running = inFlight[key] { return running }
      guard ACPAgent.resolve(spec) == nil else { return nil }
      if let reason = refusalReason { throw InstallError(description: reason) }
      let t = Task<Void, Error> {
        defer { _ = lock.withLock { inFlight.removeValue(forKey: key) } }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
          npmQueue.async {
            do {
              if ACPAgent.resolve(spec) == nil { try install(spec, dir: dir) }
              c.resume()
            } catch { c.resume(throwing: error) }
          }
        }
      }
      inFlight[key] = t
      return t
    }
    guard let task else { return }
    try await task.value
    if ACPAgent.resolve(spec) == nil {
      throw InstallError(
        description: "Installed \(pkg) but \(Paths.expand(spec.command.first ?? "")) is still missing.")
    }
  }

  /// Installs in the background so a new thread connects at once. The session reports failures.
  public static func prewarm(_ specs: [AgentSpec], replacing previous: [AgentSpec] = []) {
    let missing = specs.filter { spec in
      guard spec.enabled, spec.npmPackage != nil else { return false }
      guard let old = previous.first(where: { $0.id == spec.id }) else { return true }
      return !old.enabled || old.npmPackage != spec.npmPackage
    }
    guard !missing.isEmpty, refusal == nil else { return }
    Task.detached(priority: .utility) {
      for spec in missing where needsInstall(spec) {
        try? await ensure(spec)
      }
    }
  }
}
