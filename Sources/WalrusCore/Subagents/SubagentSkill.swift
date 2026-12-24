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
         4. `action: "remove"` — remove the worktree directory once idle (the branch is kept by default).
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

  /// The MCP `initialize` instructions for the tool families this caller gets.
  public static func instructions(enabledAgentsSummary: String, subagents: Bool = true, browser: Bool = false) -> String {
    var parts: [String] = []
    if subagents { parts.append(subagentInstructions(enabledAgentsSummary: enabledAgentsSummary)) }
    if browser { parts.append(browserInstructions) }
    return parts.isEmpty ? "You are running inside Walrus (`walrus` MCP)." : parts.joined(separator: "\n\n")
  }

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

  static func subagentInstructions(enabledAgentsSummary: String) -> String {
    """
    You are running inside Walrus with cross-agent subagent support (`walrus` MCP). \
    Enabled agents you can spawn and interactively message as full persistent sessions: \
    \(enabledAgentsSummary). \
    Each subagent can also spawn its own subagents. \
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
    threadID: UUID, socketPath: String, token: String?, helperExecutable: String,
    baseDir: URL, entries: [String: JSON] = [:]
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

    let mcpConfig = mcpServersFile(socketPath: socketPath, token: token, helperExecutable: helperExecutable, entries: entries)
    try writeSecretFile(mcpConfig.pretty, to: pluginDir.appendingPathComponent(".mcp.json"), secret: true)
    if token != nil {
      try writeSecretFile(skillMarkdown, to: skillDir.appendingPathComponent("SKILL.md"), secret: false)
    } else {
      try? fm.removeItem(at: skillDir.appendingPathComponent("SKILL.md"))
    }
    return pluginDir
  }

  /// Stage an Antigravity (`agy --add-dir <url>`) workspace overlay containing
  /// `.agents/plugins/walrus/{plugin.json, mcp_config.json, skills/walrus-subagents/SKILL.md}`.
  public static func stageAgyPlugin(
    threadID: UUID, socketPath: String, token: String?, helperExecutable: String,
    baseDir: URL, entries: [String: JSON] = [:]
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

    let mcpConfig = mcpServersFile(socketPath: socketPath, token: token, helperExecutable: helperExecutable, entries: entries)
    try writeSecretFile(mcpConfig.pretty, to: pluginDir.appendingPathComponent("mcp_config.json"), secret: true)
    if token != nil {
      try writeSecretFile(skillMarkdown, to: skillDir.appendingPathComponent("SKILL.md"), secret: false)
    } else {
      try? fm.removeItem(at: skillDir.appendingPathComponent("SKILL.md"))
    }
    return rootDir
  }

  /// The `mcpServers` file both plugin layouts use; it carries the token, so it's written `0600`.
  private static func mcpServersFile(
    socketPath: String, token: String?, helperExecutable: String, entries: [String: JSON]
  ) -> JSON {
    var servers = entries
    if let token {
      servers["walrus"] = [
        "command": .string(helperExecutable), "args": [],
        "env": ["WALRUS_BRIDGE_SOCK": .string(socketPath), "WALRUS_BRIDGE_TOKEN": .string(token)],
      ]
    }
    return ["mcpServers": .object(servers)]
  }

  /// Codex exposes every -c override in ps. Give it only paths and IDs,
  /// including for Walrus's own per-thread bridge credential.
  package static func codexConfigFlags(
    threadID: UUID, socketPath: String, token: String?, helperExecutable: String,
    baseDir: URL, servers: [SharedMCPServer]
  ) throws -> [String] {
    var flags: [String] = []
    func add(_ name: String, _ args: [String]) {
      let prefix = "mcp_servers.\(name)."
      flags += ["-c", prefix + "command=" + tomlString(helperExecutable),
        "-c", prefix + "args=[" + args.map(tomlString).joined(separator: ",") + "]"]
    }
    if let token {
      let dir = baseDir.appendingPathComponent(threadID.uuidString.lowercased())
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let file = dir.appendingPathComponent("codex-bridge.json")
      let env: JSON = ["WALRUS_BRIDGE_SOCK": .string(socketPath), "WALRUS_BRIDGE_TOKEN": .string(token)]
      try writeSecretFile(env.compact, to: file, secret: true)
      add("walrus", ["--codex-bridge", file.path])
    }
    for server in servers { add(server.name, server.helperArgs()) }
    return flags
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

  private static func roots(_ root: URL) -> [URL] {
    // Claude only discovers its own home directory. Derive both paths from the
    // injected root so tests and nonstandard roots never leak into the real home.
    let parent = root.deletingLastPathComponent()
    guard parent.lastPathComponent == ".agents", root.lastPathComponent == "skills" else { return [root] }
    return [root, parent.deletingLastPathComponent().appendingPathComponent(".claude/skills")]
  }

  private static func link(_ url: URL) -> String? {
    try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
  }

  private static func bundled(_ path: String) -> Bool {
    path.hasSuffix(".app/Contents/Resources/\(skillName)")
  }

  private static func legacyFile(_ file: URL) -> Bool {
    if let target = link(file) {
      return target.hasSuffix("/SKILL.md") && bundled(String(target.dropLast(9)))
    }
    guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
      let text = try? String(contentsOf: file, encoding: .utf8) else { return false }
    return text == skillMarkdown
  }

  public static func isGlobalSkillInstalled(root: URL = defaultGlobalSkillsRoot) -> Bool {
    roots(root).contains { root in
      let dir = globalSkillDir(root: root)
      if let target = link(dir) { return bundled(target) }
      return legacyFile(dir.appendingPathComponent("SKILL.md"))
    }
  }

  public static func installGlobalSkill(
    root: URL = defaultGlobalSkillsRoot, bundledFile: URL? = bundledSkillFile
  ) throws {
    let fm = FileManager.default
    let bases = roots(root)
    // Preflight both locations before changing either. A personal skill at
    // one path must not be shadowed by a different version at the other.
    func replaceable(_ dir: URL) throws -> Bool {
      if let target = link(dir) { return bundled(target) }
      var directory: ObjCBool = false
      guard fm.fileExists(atPath: dir.path, isDirectory: &directory) else { return true }
      guard directory.boolValue else { return false }
      return try fm.contentsOfDirectory(atPath: dir.path).isEmpty || legacyFile(dir.appendingPathComponent("SKILL.md"))
    }
    for base in bases where try !replaceable(globalSkillDir(root: base)) { return }
    for base in bases {
      let dir = globalSkillDir(root: base)
      let file = dir.appendingPathComponent("SKILL.md")
      try fm.createDirectory(at: base, withIntermediateDirectories: true)
      guard try replaceable(dir) else { return }
      let previous = link(dir)
      guard let bundledFile else {
        if previous != nil { continue }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if link(file) == nil { try writeSecretFile(skillMarkdown, to: file, secret: false) }
        continue
      }
      if previous == bundledFile.deletingLastPathComponent().path { continue }
      // Keep any accompanying files outside discovery, even if they appeared
      // during the swap. The staged path is already the permanent backup.
      let backups = base.deletingLastPathComponent().appendingPathComponent("walrus-skill-backups")
      try fm.createDirectory(at: backups, withIntermediateDirectories: true)
      let staged = backups.appendingPathComponent(UUID().uuidString)
      try fm.createSymbolicLink(at: staged, withDestinationURL: bundledFile.deletingLastPathComponent())
      let replacing = previous != nil || fm.fileExists(atPath: dir.path)
      guard renamex_np(staged.path, dir.path, UInt32(replacing ? RENAME_SWAP : RENAME_EXCL)) == 0 else {
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        unlink(staged.path)
        throw error
      }
      if replacing {
        try removeOwned(staged)
        _ = rmdir(staged.path)
      }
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
    for base in roots(root) { try removeOwned(globalSkillDir(root: base)) }
  }

  private static func removeOwned(_ dir: URL) throws {
    let path: String
    if let target = link(dir) {
      guard bundled(target) else { return }
      path = dir.path
    } else {
      let file = dir.appendingPathComponent("SKILL.md")
      guard legacyFile(file) else { return }
      path = file.path
    }
    if unlink(path) != 0 && errno != ENOENT {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    if path != dir.path { _ = rmdir(dir.path) }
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
