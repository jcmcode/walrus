import Foundation

/// Whether an adapter may run the user's installed CLI instead of its npm-bundled one
/// (`ACPAgent.installedCLIOverrides`).
package enum InstalledCLI {
  /// Claude's CLI must be at least as new as the bundled one. An older one would drop models, and
  /// refuses at startup to read MCP servers over stdin (`ACPAgent.claudeStdinDelivery`; 2.1.323:
  /// "too old to read MCP servers from the initialize request"). If either version can't be read,
  /// the bundled CLI stays. Codex has no floor.
  nonisolated package static func accepts(agent: String, cli: String, adapter: String, path: String?) -> Bool {
    guard agent == "claude" else { return true }
    guard let bundled = bundledClaudeCodeVersion(adapter: adapter),
      let installed = version(of: cli, path: path)
    else { return false }
    return isAtLeast(installed, bundled)
  }

  /// `claudeCodeVersion` from the SDK package: hoisted beside the adapter in `node_modules`, or
  /// nested under it when npm couldn't hoist it.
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

  /// "2.1.354 (Claude Code)" → "2.1.354", run with the launch's PATH so a `#!/usr/bin/env node`
  /// wrapper finds the agent's node. Not cached: it costs ~70 ms off the main thread, and a
  /// version-manager shim (asdf, mise, volta) can switch versions behind an unchanged file.
  nonisolated package static func version(of cli: String, path: String?) -> String? {
    let r = Shell.run([cli, "--version"], timeout: 5, path: path)
    return r.status == 0 ? parseVersion(r.stdout) : nil
  }

  package static func parseVersion(_ output: String) -> String? {
    output.range(of: #"\d+(\.\d+)+"#, options: .regularExpression).map { String(output[$0]) }
  }

  /// Numeric by component ("2.1.40" < "2.1.331"); a missing component is 0 and a suffix such as
  /// "-beta" is ignored.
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
