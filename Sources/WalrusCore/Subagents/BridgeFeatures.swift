import Foundation

/// Bridge capabilities that `walrus-mcp` must not offer unless the host it talks to has them.
///
/// After an app update the session host from the previous build can keep running while
/// agents it launches pick up the new `walrus-mcp`. An old host rejects tools it doesn't know
/// and silently ignores parameters it doesn't read, so a `changes: "all"` spawn would quietly
/// produce a clean worktree. The host lists what it supports in `bridge/meta`; the shim hides
/// the rest and refuses calls that depend on it.
public enum BridgeFeatures {
  /// `spawn_agent` honours worktree `base` and `changes`.
  public static let worktreeBaseChanges = "worktree_base_changes"
  /// An older host ignores the device argument and would silently spawn on this Mac.
  public static let deviceSpawn = "device_spawn"
  /// The `finish_agent_worktree` tool exists.
  public static let finishAgentWorktree = "finish_agent_worktree"
  /// The `browser_*` tools exist.
  public static let browser = "browser"
  /// `cancel_agent` also stops the agents below the one it names.
  public static let cancelDescendants = "cancel_descendants"

  /// The tools in `BrowserTools.pageTools` exist.
  public static let browserPageTools = "browser_page_tools"

  /// Everything this build's coordinator supports (advertised in `bridge/meta`).
  public static let all = [worktreeBaseChanges, finishAgentWorktree, browser, browserPageTools, cancelDescendants, deviceSpawn]

  /// What a host advertises: `all`, less the browser tools the window in front of it can't run.
  public static func offered(pageTools: Bool) -> [String] {
    pageTools ? all : all.filter { $0 != browserPageTools }
  }

  /// Features a host advertised; a host from before this list existed advertises none.
  public static func advertised(in meta: JSON?) -> Set<String> {
    Set(meta?["features"]?.array?.compactMap(\.string) ?? [])
  }

  /// How long `walrus-mcp` waits for `bridge/meta` before it carries on without it. A host whose
  /// main actor is stuck never answers, and `initialize` / `tools/list` block the agent's whole
  /// MCP stdin loop meanwhile; a few seconds covers a busy host without freezing the agent.
  /// `initialize` plus `tools/list` must fit Codex's 10 s MCP startup timeout, so the second
  /// wait is shorter.
  public static let metaTimeout: TimeInterval = 4
  public static let listMetaTimeout: TimeInterval = 3

  /// Pauses between background `bridge/meta` retries after a listing was served without meta;
  /// the schedule ends (about two minutes) rather than spinning for the life of the session.
  public static let metaRetryDelays: [TimeInterval] = [1, 2, 4, 8, 15, 30, 30, 30]

  /// Whether a recovered meta warrants `notifications/tools/list_changed`: only when the client
  /// was given the no-meta listing and the real one now differs from it.
  public static func shouldNotifyListChanged(servedWithoutMeta: Bool, recovered: [JSON]) -> Bool {
    servedWithoutMeta && !recovered.isEmpty
  }

  /// The families `bridge/meta` grants a caller. No meta (timeout, dropped bridge) grants nothing:
  /// the caller may be a browser-only token, and offering it the subagent tools would be wrong,
  /// so the unknown case takes the most restrictive listing. A later `tools/list` that gets meta
  /// shows the real set. Hosts from before the browser send neither flag and always offered
  /// the subagent tools.
  public static func grants(_ meta: JSON?) -> (subagents: Bool, browser: Bool) {
    guard let meta else { return (false, false) }
    return (meta["subagentTools"]?.bool != false, meta["browser"]?.bool == true)
  }

  /// The `tools/list` result for a caller: the families `bridge/meta` grants it, minus what
  /// the host can't honour. Without meta nothing is listed (see `grants`); calls still reach the
  /// coordinator, which checks the token at dispatch.
  public static func tools(subagent: [JSON], browser browserTools: [JSON], meta: JSON?) -> [JSON] {
    guard let meta else { return [] }
    let granted = grants(meta)
    var listed = granted.subagents ? subagent : []
    if granted.browser { listed += browserTools }
    return filter(tools: listed, supported: advertised(in: meta))
  }

  /// Drop tools and parameters the host can't honour from a `tools/list` result.
  public static func filter(tools: [JSON], supported: Set<String>) -> [JSON] {
    tools.compactMap { tool in
      let name = tool["name"]?.string
      if name == "finish_agent_worktree", !supported.contains(finishAgentWorktree) { return nil }
      if let name, BrowserTools.isBrowserTool(name), !supported.contains(browser) { return nil }
      if let name, BrowserTools.pageTools.contains(name), !supported.contains(browserPageTools) { return nil }
      guard name == "spawn_agent",
        case .object(var t) = tool, case .object(var schema)? = t["inputSchema"],
        case .object(var props)? = schema["properties"]
      else { return tool }
      if !supported.contains(worktreeBaseChanges) {
        props.removeValue(forKey: "base")
        props.removeValue(forKey: "changes")
      }
      if !supported.contains(deviceSpawn) { props.removeValue(forKey: "device") }
      schema["properties"] = .object(props)
      t["inputSchema"] = .object(schema)
      return .object(t)
    }
  }

  /// Why a call can't be forwarded to this host, or nil if it can.
  public static func unsupported(tool: String, arguments: JSON, supported: Set<String>) -> String? {
    let updating = "Walrus is finishing an update; restart this thread (or Walrus) to use it."
    if tool == "finish_agent_worktree", !supported.contains(finishAgentWorktree) {
      return "finish_agent_worktree isn't available yet. \(updating)"
    }
    if BrowserTools.isBrowserTool(tool), !supported.contains(browser) {
      return "The Walrus browser isn't available yet. \(updating)"
    }
    if BrowserTools.pageTools.contains(tool), !supported.contains(browserPageTools) {
      return "\(tool) isn't available yet. \(updating)"
    }
    if tool == "spawn_agent", arguments["device"] != nil, arguments["device"] != .null, !supported.contains(deviceSpawn) {
      return "The session host hasn’t confirmed device support. \(updating)"
    }
    if tool == "spawn_agent", !supported.contains(worktreeBaseChanges) {
      for key in ["base", "changes"] where arguments[key] != nil && arguments[key] != .null {
        return "spawn_agent's '\(key)' isn't available yet. \(updating)"
      }
    }
    return nil
  }
}
