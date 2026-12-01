import Foundation

/// Installs npm-distributed ACP adapters (claude-agent-acp, codex-acp) into the
/// managed adapters dir on demand.
public enum AdapterInstaller {
  public struct InstallError: Error, CustomStringConvertible {
    public var description: String
  }

  /// Whether `spec` needs installing before it can be launched.
  /// An install already running for its package counts: npm links the binary
  /// before it finishes (or rolls back), so it isn't safe to launch yet.
  public static func needsInstall(_ spec: AgentSpec) -> Bool {
    guard let pkg = spec.npmPackage else { return false }
    return isInstalling(pkg) || ACPAgent.resolve(spec) == nil
  }

  static func isInstalling(_ pkg: String) -> Bool {
    lock.withLock { inFlight[pkg] != nil }
  }

  /// Run `npm i --save-exact <pkg>` in the adapters dir. Blocking; call off the main thread.
  public static func install(_ spec: AgentSpec, dir: URL = Paths.adaptersDir) throws {
    guard let pkg = spec.npmPackage else { return }
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let manifest = dir.appendingPathComponent("package.json")
    if !fm.fileExists(atPath: manifest.path) {
      let json = #"{ "name": "walrus-adapters", "private": true, "dependencies": {} }"# + "\n"
      try json.write(to: manifest, atomically: true, encoding: .utf8)
    }
    guard Shell.which("npm") != nil else {
      throw InstallError(description: "npm not found on PATH; install Node.js to use \(spec.name).")
    }
    let r = Shell.run(
      ["npm", "i", "--save-exact", "--no-fund", "--no-audit", pkg], cwd: dir.path, timeout: 600)
    guard r.ok else {
      let tail = (r.stderr.isEmpty ? r.stdout : r.stderr).split(separator: "\n").suffix(8)
        .joined(separator: "\n")
      throw InstallError(description: "npm install \(pkg) failed (status \(r.status))\n\(tail)")
    }
  }

  private static let lock = NSLock()
  private static var inFlight: [String: Task<Void, Error>] = [:]
  /// One npm run at a time (concurrent installs into one dir race on package.json),
  /// off the Swift cooperative pool since `npm` blocks for up to minutes.
  private static let npmQueue = DispatchQueue(label: "walrus.adapter-installer", qos: .utility)

  /// Install `spec`'s adapter if it's missing. Callers asking for a package
  /// that's already installing join that install.
  public static func ensure(_ spec: AgentSpec) async throws {
    guard let pkg = spec.npmPackage else { return }
    let task: Task<Void, Error>? = lock.withLock {
      if let running = inFlight[pkg] { return running }
      guard ACPAgent.resolve(spec) == nil else { return nil }
      let t = Task<Void, Error> {
        defer { _ = lock.withLock { inFlight.removeValue(forKey: pkg) } }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
          npmQueue.async {
            do {
              if ACPAgent.resolve(spec) == nil { try install(spec) }
              c.resume()
            } catch { c.resume(throwing: error) }
          }
        }
      }
      inFlight[pkg] = t
      return t
    }
    guard let task else { return }
    try await task.value
    if ACPAgent.resolve(spec) == nil {
      throw InstallError(
        description: "Installed \(pkg) but \(Paths.expand(spec.command.first ?? "")) is still missing.")
    }
  }

  /// Install missing adapters for `specs` in the background so a new thread
  /// connects straight away. Failures are left for the session to report.
  public static func prewarm(_ specs: [AgentSpec]) {
    let missing = specs.filter { $0.npmPackage != nil }
    guard !missing.isEmpty else { return }
    Task.detached(priority: .utility) {
      for spec in missing where needsInstall(spec) {
        try? await ensure(spec)
      }
    }
  }
}
