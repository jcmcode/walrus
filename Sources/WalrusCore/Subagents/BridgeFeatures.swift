import Foundation

/// Bridge capabilities that `walrus-mcp` must not offer unless its host has them.
///
/// After an update the previous build's host can keep running while its agents pick up the new
/// `walrus-mcp`. An old host rejects unknown tools and silently ignores unknown parameters, so a
/// `changes: "all"` spawn would quietly produce a clean worktree. The host lists its features in
/// `bridge/meta`; the shim hides the rest and refuses calls that depend on them.
public enum BridgeFeatures {
  /// `spawn_agent` honours worktree `base` and `changes`.
  public static let worktreeBaseChanges = "worktree_base_changes"
  /// An older host ignores the device argument and would silently spawn on this Mac.
  public static let deviceSpawn = "device_spawn"
  public static let finishAgentWorktree = "finish_agent_worktree"
  public static let browser = "browser"
  /// `cancel_agent` also stops the agents below the one it names.
  public static let cancelDescendants = "cancel_descendants"

  public static let browserPageTools = "browser_page_tools"

  /// Advertised in `bridge/meta`.
  public static let all = [worktreeBaseChanges, finishAgentWorktree, browser, browserPageTools, cancelDescendants, deviceSpawn]

  /// `all`, less the browser tools the current window can't run.
  public static func offered(pageTools: Bool) -> [String] {
    pageTools ? all : all.filter { $0 != browserPageTools }
  }

  /// Empty for a host from before this list.
  public static func advertised(in meta: JSON?) -> Set<String> {
    Set(meta?["features"]?.array?.compactMap(\.string) ?? [])
  }

  /// A host whose main actor is stuck never answers `bridge/meta`, and `initialize` / `tools/list`
  /// block the agent's whole MCP stdin loop. Both waits together must fit Codex's 10 s MCP startup
  /// timeout.
  public static let metaTimeout: TimeInterval = 4
  public static let listMetaTimeout: TimeInterval = 3

  /// Pauses between background `bridge/meta` retries; ends after about two minutes.
  public static let metaRetryDelays: [TimeInterval] = [1, 2, 4, 8, 15, 30, 30, 30]

  /// Only when the client was given the no-meta listing and the real one differs.
  public static func shouldNotifyListChanged(servedWithoutMeta: Bool, recovered: [JSON]) -> Bool {
    servedWithoutMeta && !recovered.isEmpty
  }

  /// No meta (timeout, dropped bridge) grants nothing, since the caller may be a browser-only
  /// token; a later `tools/list` shows the real set. Hosts from before the browser send neither
  /// flag and always offered the subagent tools.
  public static func grants(_ meta: JSON?) -> (subagents: Bool, browser: Bool) {
    guard let meta else { return (false, false) }
    return (meta["subagentTools"]?.bool != false, meta["browser"]?.bool == true)
  }

  /// The `tools/list` result: the families granted, minus what the host can't honour. Calls still
  /// reach the coordinator, which checks the token at dispatch.
  public static func tools(subagent: [JSON], browser browserTools: [JSON], meta: JSON?) -> [JSON] {
    guard let meta else { return [] }
    let granted = grants(meta)
    var listed = granted.subagents ? subagent : []
    if granted.browser { listed += browserTools }
    return filter(tools: listed, supported: advertised(in: meta))
  }

  /// Drops tools and parameters the host can't honour.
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
