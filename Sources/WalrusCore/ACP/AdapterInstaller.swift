import Foundation

/// Installs npm-distributed ACP adapters (claude-agent-acp, codex-acp) into the
/// managed adapters dir on demand.
public enum AdapterInstaller {
  public struct InstallError: Error, CustomStringConvertible {
    public var description: String
  }

  /// Whether `spec` needs installing before it can be launched.
  public static func needsInstall(_ spec: AgentSpec) -> Bool {
    guard spec.npmPackage != nil else { return false }
    return ACPAgent.resolve(spec) == nil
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
    if ACPAgent.resolve(spec) == nil {
      throw InstallError(
        description: "Installed \(pkg) but \(Paths.expand(spec.command.first ?? "")) is still missing.")
    }
  }

  /// Async wrapper that runs the install on a background thread.
  public static func ensure(_ spec: AgentSpec) async throws {
    guard needsInstall(spec) else { return }
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      DispatchQueue.global().async {
        do {
          try install(spec)
          c.resume()
        } catch { c.resume(throwing: error) }
      }
    }
  }
}
