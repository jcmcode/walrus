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
  /// The `finish_agent_worktree` tool exists.
  public static let finishAgentWorktree = "finish_agent_worktree"

  /// Everything this build's coordinator supports (advertised in `bridge/meta`).
  public static let all = [worktreeBaseChanges, finishAgentWorktree]

  /// Features a host advertised; a host from before this list existed advertises none.
  public static func advertised(in meta: JSON?) -> Set<String> {
    Set(meta?["features"]?.array?.compactMap(\.string) ?? [])
  }

  /// Drop tools and parameters the host can't honour from a `tools/list` result.
  public static func filter(tools: [JSON], supported: Set<String>) -> [JSON] {
    tools.compactMap { tool in
      let name = tool["name"]?.string
      if name == "finish_agent_worktree", !supported.contains(finishAgentWorktree) { return nil }
      guard name == "spawn_agent", !supported.contains(worktreeBaseChanges),
        case .object(var t) = tool, case .object(var schema)? = t["inputSchema"],
        case .object(var props)? = schema["properties"]
      else { return tool }
      props.removeValue(forKey: "base")
      props.removeValue(forKey: "changes")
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
    if tool == "spawn_agent", !supported.contains(worktreeBaseChanges) {
      for key in ["base", "changes"] where arguments[key] != nil && arguments[key] != .null {
        return "spawn_agent's '\(key)' isn't available yet. \(updating)"
      }
    }
    return nil
  }
}
