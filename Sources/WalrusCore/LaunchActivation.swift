import Darwin
import Foundation

/// Whether a freshly launched Walrus should take focus. Agents build and launch Walrus to check
/// their work while the user is busy in another app or Space. A launch that comes to the front
/// pulls the user away (and switches Spaces), so anything an agent starts stays in the background
/// by default, with no instructions needed.
///
/// The signal is the process tree rather than an environment marker: it needs no cooperation
/// from whichever Walrus build (or other tool) started the agent, and unlike an environment
/// variable it can't leak into the user's own shells through the shared tmux server.
public enum LaunchActivation {
  /// Explicit override: `0` brings a launch forward, any other non-empty value keeps it back.
  public static let backgroundOverride = "WALRUS_BACKGROUND"
  /// Set on Terminal UI agents' tmux sessions only (`new-session -e`), for agent CLIs the name
  /// list doesn't know: their process tree ends at the tmux server, not at Walrus. Session
  /// scoped, it can't reach the server's global environment or the user's own panes.
  public static let agentMarker = "WALRUS_AGENT"

  /// Executable (or script) names of coding agents and their ACP adapters. `walrus-mcp` is the
  /// session host that runs Walrus's own agents. Lowercased, without extension.
  static let agentNames: Set<String> = [
    "claude", "claude-agent-acp", "claude-code-acp", "codex", "codex-acp", "cursor-agent", "agent",
    "agy", "antigravity", "grok", "gemini", "opencode", "amp", "aider", "goose", "droid", "qwen",
    "copilot", "crush", "walrus-mcp",
  ]
  static let interpreters: Set<String> = ["node", "bun", "deno", "python", "python3"]

  /// True if a bare binary (`swift run Walrus`) should activate itself. Bundled builds never
  /// need to: LaunchServices activates them, and forcing it would defeat `open -g`.
  /// `ancestors` is each parent process's argv, nearest first.
  public static func shouldActivate(env: [String: String], bundled: Bool, ancestors: [[String]]) -> Bool {
    if bundled { return false }
    switch env[backgroundOverride] {
    case "0": return true
    case let v? where !v.isEmpty: return false
    default:
      if let v = env[agentMarker], !v.isEmpty { return false }
      return !ancestors.contains(where: isAgent)
    }
  }

  /// An agent process: its executable, or the script an interpreter runs (`node …/codex.js`).
  static func isAgent(_ argv: [String]) -> Bool {
    func name(_ s: String) -> String {
      let base = (s as NSString).lastPathComponent.lowercased()
      for ext in [".js", ".mjs", ".cjs", ".py"] where base.hasSuffix(ext) { return String(base.dropLast(ext.count)) }
      return base
    }
    guard let first = argv.first else { return false }
    let exe = name(first)
    if agentNames.contains(exe) { return true }
    guard interpreters.contains(exe), let script = argv.dropFirst().first(where: { !$0.hasPrefix("-") }) else {
      return false
    }
    if agentNames.contains(name(script)) { return true }
    // `node …/node_modules/@scope/claude-code-acp/dist/index.js`: the package names the agent.
    let parts = script.split(separator: "/").map(String.init)
    guard let i = parts.lastIndex(of: "node_modules"), i + 1 < parts.count else { return false }
    let package = parts[i + 1].hasPrefix("@") && i + 2 < parts.count ? parts[i + 2] : parts[i + 1]
    return agentNames.contains(package.lowercased())
  }

  /// argv of every ancestor of `pid`, nearest first, stopping at launchd.
  public static func ancestorCommands(of pid: pid_t = getpid()) -> [[String]] {
    var result: [[String]] = []
    var current = parent(of: pid)
    while let p = current, p > 1, result.count < 64 {
      result.append(arguments(of: p))
      current = parent(of: p)
    }
    return result
  }

  static func parent(of pid: pid_t) -> pid_t? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
    return info.kp_eproc.e_ppid
  }

  /// KERN_PROCARGS2 layout: argc (Int32), the executable path, NUL padding, then argv strings.
  static func arguments(of pid: pid_t) -> [String] {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }
    let argc = buffer.withUnsafeBytes { Int($0.load(as: Int32.self)) }
    var i = MemoryLayout<Int32>.size
    while i < size && buffer[i] != 0 { i += 1 }  // executable path
    while i < size && buffer[i] == 0 { i += 1 }  // padding
    var args: [String] = []
    while args.count < argc && i < size {
      let start = i
      while i < size && buffer[i] != 0 { i += 1 }
      args.append(String(decoding: buffer[start..<i], as: UTF8.self))
      i += 1
    }
    return args
  }
}

/// Commands Walrus puts first on its agents' PATH. Today that's only `open`, which adds `-g`
/// so an app, page or document an agent opens never comes to the front. macOS activates a
/// bundle before any of its own code runs, so the app can't refuse focus itself.
/// An agent that really needs the foreground can call `/usr/bin/open` directly.
public enum AgentShims {
  static let openScript = """
    #!/bin/sh
    # Walrus: apps an agent opens stay in the background so they don't steal the user's focus.
    for a in "$@"; do case "$a" in -g|--background) exec /usr/bin/open "$@" ;; esac; done
    exec /usr/bin/open -g "$@"

    """

  /// The shim directory, created on first use in the per-user temporary folder (so isolated
  /// runs never write to the real support folder). Nil if it can't be written.
  public static func directory() -> String? {
    let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("walrus-agent-bin")
    let file = (dir as NSString).appendingPathComponent("open")
    let fm = FileManager.default
    if (try? String(contentsOfFile: file, encoding: .utf8)) == openScript, fm.isExecutableFile(atPath: file) {
      return dir
    }
    do {
      try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
      try openScript.write(toFile: file, atomically: true, encoding: .utf8)
      try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
      return dir
    } catch {
      return nil
    }
  }

  /// Config key that pins Codex's command PATH. Codex runs each command in a login shell
  /// (`zsh -lc`) that rebuilds PATH from the user's profile, dropping an inherited prefix; a
  /// value set through its own `shell_environment_policy` survives. Dotted, so the rest of
  /// the user's policy table is kept.
  static let codexPathKey = "shell_environment_policy.set.PATH"

  /// Give an agent process the shims: first on PATH for agents that keep the environment
  /// they're given (Claude, …), and through `CODEX_CONFIG` (read by codex-acp, ignored by
  /// everything else) for Codex. Any `CODEX_CONFIG` the user configured is kept.
  public static func apply(to env: inout [String: String]) {
    guard directory() != nil, let path = prepending(to: env["PATH"]) else { return }
    env["PATH"] = path
    var config: [String: Any] = [:]
    if let raw = env["CODEX_CONFIG"], !raw.isEmpty {
      // Unreadable user config is left exactly as it was rather than replaced.
      guard let parsed = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else { return }
      config = parsed
    }
    config[codexPathKey] = path
    if let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]) {
      env["CODEX_CONFIG"] = String(decoding: data, as: UTF8.self)
    }
  }

  /// The same pin as `codex … -c` arguments, for Codex's own TUI.
  public static func codexFlags(path: String) -> [String] {
    ["-c", codexPathKey + "=" + tomlString(path)]
  }

  static func tomlString(_ s: String) -> String {
    "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
  }

  /// `path` with the shim directory first (unchanged if the shims can't be written).
  public static func prepending(to path: String?) -> String? {
    guard let dir = directory() else { return path }
    let rest = (path ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").filter { $0 != dir }
    return ([dir] + rest.map(String.init)).joined(separator: ":")
  }
}
