import Foundation

/// Decides whether a managed adapter may run the user's installed CLI instead of the one
/// npm bundled with it (`ACPAgent.installedCLIOverrides`).
package enum InstalledCLI {
  /// Claude's adapter only gets a CLI at least as new as the one its SDK bundles. An older
  /// one would drop models the bundled CLI lists, and Walrus asks it to read MCP servers and
  /// settings over stdin (`ACPAgent.claudeStdinDelivery`), which a stale CLI refuses at
  /// startup (2.1.323: "too old to read MCP servers from the initialize request"). When
  /// either version can't be read, the adapter keeps its bundled CLI. Codex has no floor.
  nonisolated package static func accepts(agent: String, cli: String, adapter: String, path: String?) -> Bool {
    guard agent == "claude" else { return true }
    guard let bundled = bundledClaudeCodeVersion(adapter: adapter),
      let installed = version(of: cli, path: path)
    else { return false }
    return isAtLeast(installed, bundled)
  }

  /// `claudeCodeVersion` from the SDK package beside the adapter: hoisted next to it in
  /// `node_modules`, or nested under the adapter when npm couldn't hoist it.
  nonisolated package static func bundledClaudeCodeVersion(adapter: String) -> String? {
    let modules = URL(fileURLWithPath: adapter).deletingLastPathComponent().deletingLastPathComponent()
    let sdk = "@anthropic-ai/claude-agent-sdk/package.json"
    for url in [
      modules.appendingPathComponent(sdk),
      modules.appendingPathComponent("@agentclientprotocol/claude-agent-acp/node_modules/\(sdk)"),
    ] {
      guard let data = try? Data(contentsOf: url),
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let version = object["claudeCodeVersion"] as? String
      else { continue }
      return version
    }
    return nil
  }

  /// `cli --version`'s leading version ("2.1.354 (Claude Code)" → "2.1.354"), run with the
  /// launch's PATH so a `#!/usr/bin/env node` wrapper finds the node the agent will use. Not
  /// cached: it costs ~70 ms off the main thread per launch, and a version-manager shim
  /// (asdf, mise, volta) can switch versions behind an unchanged file.
  nonisolated package static func version(of cli: String, path: String?) -> String? {
    let r = Shell.run([cli, "--version"], timeout: 5, path: path)
    return r.status == 0 ? parseVersion(r.stdout) : nil
  }

  /// The first dotted number in `output`.
  package static func parseVersion(_ output: String) -> String? {
    output.range(of: #"\d+(\.\d+)+"#, options: .regularExpression).map { String(output[$0]) }
  }

  /// Numeric comparison by component ("2.1.40" ≥ "2.1.331" is false); a missing
  /// component counts as 0 and a suffix such as "-beta" is ignored.
  package static func isAtLeast(_ version: String, _ floor: String) -> Bool {
    func parts(_ v: String) -> [Int] {
      v.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
    }
    let a = parts(version), b = parts(floor)
    for i in 0..<max(a.count, b.count) {
      let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
      if x != y { return x > y }
    }
    return true
  }
}
