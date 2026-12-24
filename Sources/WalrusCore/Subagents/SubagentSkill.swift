import Darwin
import Foundation

/// Packaged `walrus-subagents` skill, MCP instructions, and per-session TUI plugin staging.
/// All staged files live under `Paths.bridgeSessionsDir/<threadID>/` (`0700` / `0600`) so
/// Walrus never modifies the user's global `~/.claude`, `~/.codex`, or `~/.gemini` configs.
public enum SubagentSkill {
  public static let skillName = "walrus-subagents"

  public static let skillDescription =
    "Spawn, message, and coordinate other Walrus-configured AI coding agents (Claude, Codex, Antigravity, Grok, Cursor, or custom ACP agents) as full persistent subagent sessions, and test web UIs in the built-in Walrus browser (browser_* tools)."

  public static let skillMarkdown: String = """
    ---
    name: walrus-subagents
    description: \(skillDescription)
    ---

    # Walrus Cross-Agent Subagents

    You are running inside **Walrus** with the `walrus` MCP server attached. Any enabled Walrus
    agent (e.g. `claude`, `codex`, `agy`, `grok`, `cursor`, or custom agents) can be launched as a **full, persistent
    subagent session** that can spawn its own subagents.

    ## Core Tools (`walrus` MCP)

    - `list_agents` — Discover all enabled agents (with the models, effort levels and modes each offers) and any subagents already spawned from this thread.
    - `spawn_agent` — Launch a subagent on any enabled agent (`agent`, `prompt`, optional `role`, `model`, `effort`, `mode`, `workspace`, `base`, `changes`, `wait`, `timeout_seconds`).
    - `set_agent_options` — Change an existing subagent's `model`, `effort` and/or `mode` for its next turns.
    - `send_to_agent` — Continue an existing subagent conversation (`subagent_id`, `message`, `wait`).
    - `wait_agents` — Wait for one or more background subagents (`subagent_ids`, `mode: "all" | "any"`). A subagent with status `needs_input` is blocked on a permission prompt only the user can answer: tell the user, or cancel it and respawn in an auto mode.
    - `agent_status` — Peek at live status, recent tool calls, and latest output preview without blocking.
    - `cancel_agent` — Stop a running subagent (`subagent_id`, optional `shutdown: true`).
    - `finish_agent_worktree` — Inspect, merge, or remove a worktree subagent's checkout (`subagent_id`, `action: "inspect" | "merge" | "remove"`).

    ## Best Practices

    1. **Run in parallel alongside native subagents:**
       When delegating multiple independent tasks (or running `agy` / `codex` alongside your own
       native subagents), launch each with `wait: false`, then gather results with `wait_agents`.
       Use `wait: true` (default) for a single quick blocking delegation.
    2. **Continue existing sessions instead of spawning duplicates:**
       Every spawned subagent is a persistent conversation. For follow-up questions, clarifications,
       or iterative fixes, call `send_to_agent(subagent_id, message)` rather than `spawn_agent`.
    3. **Choose `inherit` vs `worktree` deliberately and finish worktrees cleanly:**
       - Use `workspace: "inherit"` (default) for read-only reviews, investigations, or sequential edits in your own directory.
       - Use `workspace: "worktree"` whenever two or more agents will edit files concurrently, or when you want an isolated branch for a self-contained change.
       - By default, a new worktree branches from **your current checkout's `HEAD`** (not necessarily the main checkout) with **no uncommitted changes** (`changes: "none"`), and maps into the same subdirectory you are working in.
       - Pass `base` (ref/branch/SHA) to branch from a different commit, or `changes: "tracked"` (staged + unstaged tracked edits) / `changes: "all"` (tracked + untracked non-ignored files) to carry your in-progress edits into the child without touching your own index or working tree. Carried edits are recorded as a clean baseline commit so later diffs show only the child's contribution.
       - Tell worktree subagents to **commit their changes** on their branch before finishing.
       - Afterward, use `finish_agent_worktree(subagent_id, action)` to bring the work back:
         1. `action: "inspect"` — view commits and changed files since baseline plus any uncommitted edits.
         2. If uncommitted edits remain, ask the subagent to commit them via `send_to_agent`.
         3. `action: "merge"` — merge the child's branch into your own checkout (requires the child to be idle and clean, and your checkout to be clean; conflicts are reported and aborted cleanly).
         4. `action: "remove"` — remove the worktree directory once idle (the branch is kept; Walrus deletes it when your thread is archived or deleted, unless it has unmerged work).
    4. **Write self-contained prompts:**
       Give each subagent explicit file paths, concrete goals, and whether it should edit files or
       only report findings. The user can click any subagent in Walrus's strip above the chatbar to
       watch it live or message it directly.
    5. **Modes:**
       Subagents run in one of two modes: `auto` (the default: the agent's own auto mode) or
       `full-access` (no permission prompts; not every agent has one). There is no read-only
       mode: for reviews, tell the subagent not to edit files in its prompt.
    6. **Match model and effort to the task:**
       Subagents use their agent's default model and effort unless you pass `model` / `effort`.
       Use a smaller model or lower effort for quick lookups and mechanical edits, and a stronger
       model or higher effort for hard debugging or design work. Use `set_agent_options` to adjust
       a running subagent before sending it a follow-up rather than spawning a new one.
    7. **Delegate to orchestrators:**
       A subagent can spawn its own Walrus subagents, up to the nesting limit in Walrus Settings
       and only on agents the user lets start others. `list_agents` shows `can_spawn_subagents` for each agent you could launch.
       - Hand a large, separable piece of work to one subagent and tell it to orchestrate: split the
         work, spawn its own subagents with `spawn_agent`, check their results and report back once.
       - You can only message your direct subagents; ask an orchestrator about the agents below it.
       - If you are a subagent, call `wait_agents` for everything you started before you end your
         turn. Nothing wakes you when they finish, and your parent only sees your final reply.
       - An idle subagent with `running_subagents` stopped too early: use `send_to_agent` to have it
         wait for them and report. Cancelling a subagent also cancels everything below it.

    \(browserMarkdown)
    """

  /// The browser section of the skill. Also what agents read when only the browser is on.
  public static let browserMarkdown: String = """
    ## Walrus Browser (`browser_*` tools)

    Your session has its own small WebKit browser. The user can click the globe on your thread
    to watch you browse. To test the web UI you are building, start the dev
    server yourself (in the background), open it, click through the feature, and look at the result.

    - `browser_navigate` — Open a URL (`url`, e.g. `http://localhost:5173`), or `action: back | forward | reload`.
    - `browser_snapshot` — Read the page as an outline of roles, names, values and states, with a `[ref=eN]` on each element you can act on. Prefer it to screenshots for finding elements and checking text; take a new one after the page changes. On big pages pass a `selector` (e.g. `main`) or `ref` to outline just that part (it still replaces all refs).
    - `browser_click` / `browser_type` / `browser_press_key` — Act on an element by `ref` (or CSS `selector`). `browser_type` replaces the value (`clear: false` appends) and can `submit`.
    - `browser_hover` — Move the pointer over an element (`ref` or `selector`) to reveal hover-only menus, tooltips and row actions; CSS `:hover` applies. Snapshot afterwards to see what appeared.
    - `browser_wait_for` — Wait for `text`, `text_gone`, a visible `selector`, or `seconds`.
    - `browser_screenshot` — PNG of the viewport or one element, for layout and visual checks.
    - `browser_evaluate` — Run JavaScript in the page and get the result back as JSON text (an expression, a function, or statements that `return`).
    - `browser_console` — Console messages, uncaught errors, failed loads, navigations and dialogs.
    - `browser_close` — Close the browser and its pane when you are done.

    Notes:
    - Only local addresses (localhost, 127.0.0.1, [::1]; *.localhost on macOS 26+) open unless the user allowed other sites in Settings, and frames follow the same rule.
    - Elements inside iframes don't get refs; act on the frame's own page by opening its URL.
    - The browser has a fresh private profile: no cookies or logins from the user's browsers. Sign in through the app's own UI if a test needs it.
    - The user can take over the pane. Your actions then fail until they hand it back; snapshots and viewport screenshots still work.
    - `alert` / `confirm` / `prompt` dialogs are accepted automatically and recorded in `browser_console`.
    - Check `browser_console` after a failing interaction: errors there usually explain it.
    """

  /// The MCP `initialize` instructions for the tool families this caller gets, per `bridge/meta`.
  public static func instructions(
    enabledAgentsSummary: String, subagents: Bool = true, browser: Bool = false,
    meta: JSON? = nil
  ) -> String {
    var parts: [String] = []
    if subagents {
      parts.append(subagentInstructions(
        enabledAgentsSummary: enabledAgentsSummary, nesting: nestingInstructions(meta)))
    }
    if subagents, meta?["devices"]?.array?.isEmpty == false { parts.append(deviceInstructions) }
    if browser { parts.append(browserInstructions) }
    return parts.isEmpty ? "You are running inside Walrus (`walrus` MCP)." : parts.joined(separator: "\n\n")
  }

  /// Only for a caller whose project has a copy on a device. The skill itself never mentions
  /// devices: it is installed once for every project, most of which have none.
  public static let deviceInstructions = """
    This project also has a copy on another machine. Pass `device` (an id or name from \
    `list_agents`) to `spawn_agent` for extra compute or for tools installed there, with one of \
    that device's agents. It works in its own worktree there, without this Mac's services or \
    ignored files such as `.env`, and can't spawn subagents. Ask it to commit, then call \
    `finish_agent_worktree` with `action: "merge"` to bring its branch here.
    """

  public static let browserInstructions = """
    You also have a built-in Walrus browser (`browser_*` tools): a private WebKit page the user \
    can watch in a Walrus pane. Use it to test web UIs you build: open the local dev server with \
    `browser_navigate`, read the page with `browser_snapshot` (prefer it to screenshots), act on \
    elements by their `ref` with `browser_click` / `browser_type` / `browser_press_key` (and \
    `browser_hover` for hover-only menus and tooltips), use \
    `browser_wait_for` after actions that load, check `browser_console` for errors, take a \
    `browser_screenshot` for visual checks, and `browser_close` when done. Only local addresses \
    open unless the user allowed other sites.
    """

  /// What `bridge/meta` says about nesting below the caller. An agent told it can hand work to
  /// an orchestrator that gets no `spawn_agent` would plan around help that never comes.
  public static func nestingSummary(_ meta: JSON?) -> String {
    let agents = meta?["enabledAgents"]?.array ?? []
    // Hosts from before the flag say nothing per agent; the depth still rules it out for all.
    let flags = agents.map { $0["canSpawnSubagents"]?.bool }
    let atLimit = meta?["depth"]?.int.flatMap { d in meta?["maxDepth"]?.int.map { d + 1 >= $0 } } ?? false
    if atLimit || (!flags.isEmpty && flags.allSatisfy { $0 == false }) {
      return "The subagents you spawn can't spawn Walrus subagents of their own, so give each one work it can do alone."
    }
    let how = "so you can hand a large piece of work to an orchestrator that splits it up: say so in its prompt, "
      + "and ask it to wait for its subagents and report the combined result."
    if flags.contains(false) {
      let able = agents.filter { $0["canSpawnSubagents"]?.bool == true }.compactMap { $0["id"]?.string }
      return "Only these agents can spawn Walrus subagents of their own: \(able.joined(separator: ", ")). "
        + "One of them can be an orchestrator, " + how
    }
    return "Each subagent can also spawn its own subagents, " + how
  }

  static func nestingInstructions(_ meta: JSON?) -> String {
    let isSubagent = (meta?["depth"]?.int ?? 0) > 0
    return (isSubagent
      ? "You are a subagent yourself and may still delegate parts of your task to subagents of your own; "
        + "collect their results with `wait_agents` before you end your turn, because your parent only sees your final reply. "
      : "") + nestingSummary(meta)
  }

  static func subagentInstructions(enabledAgentsSummary: String, nesting: String) -> String {
    """
    You are running inside Walrus with cross-agent subagent support (`walrus` MCP). \
    Enabled agents you can spawn and interactively message as full persistent sessions: \
    \(enabledAgentsSummary). \
    \(nesting) \
    Guidelines: (1) Use `spawn_agent` with `wait: false` to run agents in parallel alongside your \
    own native subagents, then call `wait_agents`; use `wait: true` for single blocking delegations. \
    (2) Use `send_to_agent(subagent_id, message)` for follow-ups on the same session rather than \
    spawning a duplicate. \
    (3) Pass `workspace: "worktree"` when multiple agents edit files concurrently or for isolated \
    changes; keep `"inherit"` for reviews, research, or sequential work. By default, a worktree \
    starts from your checkout's HEAD without uncommitted changes—pass `changes: "tracked"` or \
    `"all"` to carry your in-progress edits into a clean baseline (or `base` for another ref), \
    ask the subagent to commit its work, and call `finish_agent_worktree` with `action: "inspect"`, \
    `"merge"`, or `"remove"` to review, merge back into your checkout, and clean up. \
    (4) Pick `model` / `effort` per task when spawning (`list_agents` shows what each agent offers), \
    and change them later with `set_agent_options`.
    """
  }

  // MARK: - Per-session TUI staging

  /// Stage a Claude Code plugin dir (`--plugin-dir <url>`) containing `.claude-plugin/plugin.json`,
  /// `.mcp.json`, and `skills/walrus-subagents/SKILL.md`.
  public static func stageClaudePlugin(
    threadID: UUID, socketPath: String, token: String, helperExecutable: String,
    baseDir: URL
  ) throws -> URL {
    let sessionDir = baseDir.appendingPathComponent(threadID.uuidString.lowercased())
    let pluginDir = sessionDir.appendingPathComponent("claude-plugin")
    let manifestDir = pluginDir.appendingPathComponent(".claude-plugin")
    let skillDir = pluginDir.appendingPathComponent("skills/\(skillName)")
    let fm = FileManager.default
    try fm.createDirectory(at: manifestDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: skillDir, withIntermediateDirectories: true)
    chmod(sessionDir.path, 0o700)

    let manifest: JSON = [
      "name": "walrus",
      "version": "0.1.0",
      "description": "Walrus cross-agent subagents",
    ]
    try writeSecretFile(manifest.pretty, to: manifestDir.appendingPathComponent("plugin.json"), secret: false)

    let mcpConfig = mcpServersFile(socketPath: socketPath, token: token, helperExecutable: helperExecutable)
    try writeSecretFile(mcpConfig.pretty, to: pluginDir.appendingPathComponent(".mcp.json"), secret: true)
    try writeSecretFile(skillMarkdown, to: skillDir.appendingPathComponent("SKILL.md"), secret: false)
    return pluginDir
  }

  /// Stage an Antigravity (`agy --add-dir <url>`) workspace overlay containing
  /// `.agents/plugins/walrus/{plugin.json, mcp_config.json, skills/walrus-subagents/SKILL.md}`.
  public static func stageAgyPlugin(
    threadID: UUID, socketPath: String, token: String, helperExecutable: String,
    baseDir: URL
  ) throws -> URL {
    let sessionDir = baseDir.appendingPathComponent(threadID.uuidString.lowercased())
    let rootDir = sessionDir.appendingPathComponent("agy-workspace")
    let pluginDir = rootDir.appendingPathComponent(".agents/plugins/walrus")
    let skillDir = pluginDir.appendingPathComponent("skills/\(skillName)")
    let fm = FileManager.default
    try fm.createDirectory(at: skillDir, withIntermediateDirectories: true)
    chmod(sessionDir.path, 0o700)

    let manifest: JSON = ["name": "walrus"]
    try writeSecretFile(manifest.pretty, to: pluginDir.appendingPathComponent("plugin.json"), secret: false)

    let mcpConfig = mcpServersFile(socketPath: socketPath, token: token, helperExecutable: helperExecutable)
    try writeSecretFile(mcpConfig.pretty, to: pluginDir.appendingPathComponent("mcp_config.json"), secret: true)
    try writeSecretFile(skillMarkdown, to: skillDir.appendingPathComponent("SKILL.md"), secret: false)
    return rootDir
  }

  /// The `mcpServers` file both plugin layouts use; it carries the token, so it's written `0600`.
  private static func mcpServersFile(socketPath: String, token: String, helperExecutable: String) -> JSON {
    [
      "mcpServers": [
        "walrus": [
          "command": .string(helperExecutable),
          "args": [],
          "env": [
            "WALRUS_BRIDGE_SOCK": .string(socketPath),
            "WALRUS_BRIDGE_TOKEN": .string(token),
          ],
        ]
      ]
    ]
  }

  /// Codex `-c` TOML override pairs injecting the `walrus` stdio MCP server per session.
  public static func codexConfigFlags(
    socketPath: String, token: String, helperExecutable: String
  ) -> [String] {
    [
      "-c", "mcp_servers.walrus.command=\(tomlString(helperExecutable))",
      "-c", "mcp_servers.walrus.args=[]",
      "-c",
      "mcp_servers.walrus.env={WALRUS_BRIDGE_SOCK=\(tomlString(socketPath)),WALRUS_BRIDGE_TOKEN=\(tomlString(token))}",
    ]
  }

  public static func cleanupStagedSession(threadID: UUID, baseDir: URL) {
    let dir = baseDir.appendingPathComponent(threadID.uuidString.lowercased())
    try? FileManager.default.removeItem(at: dir)
  }

  // MARK: - Global skill install (~/.agents/skills/walrus-subagents)

  /// The GUI and the installer helper both run from the installed app's Contents/MacOS directory.
  public static var bundledSkillFile: URL? {
    guard let bin = Bundle.main.executableURL?.deletingLastPathComponent(),
      bin.lastPathComponent == "MacOS" else { return nil }
    let file = bin.deletingLastPathComponent().appendingPathComponent("Resources/\(skillName)/SKILL.md")
    return FileManager.default.fileExists(atPath: file.path) ? file : nil
  }

  public static var defaultGlobalSkillsRoot: URL {
    URL(fileURLWithPath: Paths.home).appendingPathComponent(".agents/skills")
  }

  public static func globalSkillDir(root: URL = defaultGlobalSkillsRoot) -> URL {
    root.appendingPathComponent(skillName)
  }

  public static func isGlobalSkillInstalled(root: URL = defaultGlobalSkillsRoot) -> Bool {
    let file = globalSkillDir(root: root).appendingPathComponent("SKILL.md")
    let fm = FileManager.default
    // A link left by a moved app still records an installation and can be repaired.
    return fm.fileExists(atPath: file.path) || (try? fm.destinationOfSymbolicLink(atPath: file.path)) != nil
  }

  public static func installGlobalSkill(
    root: URL = defaultGlobalSkillsRoot, bundledFile: URL? = bundledSkillFile
  ) throws {
    let dir = globalSkillDir(root: root)
    let file = dir.appendingPathComponent("SKILL.md")
    let fm = FileManager.default
    // A symlinked skill directory belongs to its external manager.
    if (try? fm.destinationOfSymbolicLink(atPath: dir.path)) != nil, fm.fileExists(atPath: file.path) { return }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    guard let bundledFile else {
      // An unbundled development build can still install the skill explicitly from Settings.
      try writeSecretFile(skillMarkdown, to: file, secret: false)
      return
    }
    if (try? fm.destinationOfSymbolicLink(atPath: file.path)) == bundledFile.path { return }
    // Sparkle replaces the app at the same path, including for an update installed on quit.
    // Rename the link over the old copy atomically so readers always see a complete skill.
    let link = dir.appendingPathComponent(".SKILL-\(UUID().uuidString)")
    try fm.createSymbolicLink(at: link, withDestinationURL: bundledFile)
    if rename(link.path, file.path) != 0 {
      let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      try? fm.removeItem(at: link)
      throw error
    }
  }

  /// Older versions only recorded the setup choice through the presence of the installed file.
  public static func syncGlobalSkill(
    config: WalrusConfig, bundledFile: URL, root: URL = defaultGlobalSkillsRoot
  ) throws {
    let enabled = config.globalSubagentSkillEnabled
      ?? (!config.subagentsSetupComplete || isGlobalSkillInstalled(root: root))
    if enabled { try installGlobalSkill(root: root, bundledFile: bundledFile) }
  }

  public static func uninstallGlobalSkill(root: URL = defaultGlobalSkillsRoot) throws {
    let dir = globalSkillDir(root: root)
    if (try? FileManager.default.destinationOfSymbolicLink(atPath: dir.path)) != nil {
      try FileManager.default.removeItem(at: dir)
      return
    }
    let file = dir.appendingPathComponent("SKILL.md")
    if unlink(file.path) != 0 && errno != ENOENT {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    // Remove the directory only if it is empty. Users can keep other files alongside SKILL.md.
    _ = rmdir(dir.path)
  }

  private static func writeSecretFile(_ content: String, to url: URL, secret: Bool) throws {
    let data = Data(content.utf8)
    if (try? Data(contentsOf: url)) != data { try data.write(to: url, options: .atomic) }
    if secret { chmod(url.path, 0o600) }
  }

  static func tomlString(_ s: String) -> String {
    var out = "\""
    for ch in s {
      switch ch {
      case "\\": out += "\\\\"
      case "\"": out += "\\\""
      case "\n": out += "\\n"
      case "\r": out += "\\r"
      case "\t": out += "\\t"
      default: out.append(ch)
      }
    }
    out += "\""
    return out
  }
}
