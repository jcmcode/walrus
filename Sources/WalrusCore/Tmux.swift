import Foundation

/// tmux on a dedicated socket so we never touch the user's own tmux server.
public enum Tmux {
  public static let socket = "walrus"

  public static var available: Bool { Shell.which("tmux") != nil }

  static func confURL(in dir: URL) -> URL { dir.appendingPathComponent("tmux.conf") }

  /// Minimal config for our socket: no status bar (the app shows context), mouse on.
  static let conf = """
    set -g status off
    set -g mouse on
    set -g escape-time 0
    set -g history-limit 50000
    set -g default-terminal "xterm-256color"
    set -as terminal-features ",xterm-ghostty:RGB"
    set -g set-clipboard on
    set -g remain-on-exit off
    set -g focus-events on
    set -g set-titles on
    set -g set-titles-string "\(titleFormat)"
    """

  static func copyModeKeysURL(in dir: URL) -> URL { dir.appendingPathComponent("tmux-copy-mode.conf") }

  /// Copy mode as a terminal's scrollback, not a mode with keys of its own.
  ///
  /// With `mouse on`, scrolling up or dragging a selection puts the pane in tmux's copy mode,
  /// and in copy mode every key belongs to tmux: letters are cursor motions, prompts or
  /// nothing at all, so the shell or agent stopped receiving what the user typed until they
  /// happened to scroll back to the very bottom (and the pane shows no status line saying
  /// why). Here every key leaves copy mode and goes on to the program, as typing does in
  /// Terminal or iTerm; only the mouse keeps tmux's bindings for scrolling and selecting.
  /// Key tables are server-wide, so this is sourced on each attach (`sessionOptions`) rather
  /// than relying on `conf`, which only applies when Walrus started the server.
  static let copyModeKeys = ["copy-mode", "copy-mode-vi"].map { table in
    """
    unbind -a -T \(table)
    bind -T \(table) Any { send -X cancel ; send }
    bind -T \(table) MouseDown1Pane select-pane
    bind -T \(table) MouseDrag1Pane { select-pane ; send -X begin-selection }
    bind -T \(table) MouseDragEnd1Pane send -X copy-pipe-and-cancel
    bind -T \(table) WheelUpPane { select-pane ; send -X -N 5 scroll-up }
    bind -T \(table) WheelDownPane { select-pane ; send -X -N 5 scroll-down }
    bind -T \(table) DoubleClick1Pane { select-pane ; send -X select-word ; run -d 0.3 ; send -X copy-pipe-and-cancel }
    bind -T \(table) TripleClick1Pane { select-pane ; send -X select-line ; run -d 0.3 ; send -X copy-pipe-and-cancel }

    """
  }.joined()

  static func ensureConf(in dir: URL) {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for (url, text) in [(confURL(in: dir), conf), (copyModeKeysURL(in: dir), copyModeKeys)]
    where (try? String(contentsOf: url, encoding: .utf8)) != text {
      try? text.write(to: url, atomically: true, encoding: .utf8)
    }
  }

  /// Resolves the tmux config directory for `socket`. An explicit `override` always wins;
  /// otherwise Walrus's own socket uses `Paths.supportDir`, and any private socket gets a
  /// folder under temp so a test socket can never overwrite the installed app's config.
  static func confDir(for socket: String, override: URL?) -> URL {
    if let override { return override }
    if socket == Self.socket { return Paths.supportDir }
    let key = String(socket.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "_" })
    return FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-tmux-\(key)", isDirectory: true)
  }

  /// Shell command that attaches to (creating if needed) session `name` in `cwd`,
  /// running `command` when the session is first created. Use as the command for an
  /// embedded Ghostty surface.
  ///
  /// `-f` only applies when this call starts the server. Another tool on the same socket
  /// may have started it with its own globals (a status bar, remain-on-exit), so the
  /// session is created detached, given Walrus's options, and only then attached
  /// (commands chained after an attaching `new-session` wait until the client detaches).
  /// `confDir` is required (no default) so tests can't write into `Paths.supportDir` by accident.
  public static func attachCommand(
    name: String, cwd: String, command: String? = nil, environment: [String: String] = [:],
    socket: String = Tmux.socket, confDir: URL, attachOnly: Bool = false, mcp: MCPLaunch? = nil
  ) -> String {
    ensureConf(in: confDir)
    let tmux = "\(Shell.quote(Shell.which("tmux") ?? "tmux")) -L \(socket)"
    let target = quotedTarget("=" + name)  // exact match
    let options = sessionOptions(name, confDir: confDir).joined(separator: " \\; ")
    // tmux expands formats in `-c`, so never pass the path there: cd first and let
    // new-session inherit the working directory. The options ride along in the same call,
    // so they're set before a command that exits at once could take the session down.
    // `-e` sets variables on this session only, never the server's global environment.
    let env = environment.sorted { $0.key < $1.key }.map { " -e " + Shell.quote($0.key + "=" + $0.value) }.joined()
    let new = "\(tmux) -f \(Shell.quote(confURL(in: confDir).path)) new-session -d -s \(Shell.quote(name))\(env)"
    // Only the successful new-session command can stamp this report. In
    // particular a later attach must never update an older agent's server IDs.
    var run = (command?.isEmpty == false ? " " + Shell.quote(command!) : "") + " \\; " + options
    if let mcp, let data = try? JSONEncoder().encode(mcp) {
      run += " \\; set-option -t \(target) @walrus-mcp " + Shell.quote(data.base64EncodedString())
    }
    // Start at the terminal's size when it reports one. Ghostty can launch before the pane
    // is laid out (0 columns), which tmux rejects; then use tmux's default size, and the
    // attach below resizes the session to the pane.
    let create =
      "c=$(tput cols 2>/dev/null); l=$(tput lines 2>/dev/null);"
      + " if [ \"${c:-0}\" -gt 0 ] 2>/dev/null && [ \"${l:-0}\" -gt 0 ] 2>/dev/null;"
      + " then \(new) -x \"$c\" -y \"$l\"\(run); else \(new)\(run); fi"
    // A known session may end between discovery and attach. Do not
    // accidentally create an interactive shell in place of the agent.
    let start = attachOnly ? "true" : "{ \(tmux) has-session -t \(target) 2>/dev/null || { \(create); }; }"
    return "cd \(Shell.quote(cwd)) && \(start)"
      // A command that exited at once already took its session with it; end quietly so the
      // pane shows its "ended" state rather than Ghostty's launch-failure page.
      + " && { \(tmux) \(options) >/dev/null 2>&1; \(tmux) attach-session -t \(target) 2>/dev/null || true; }"
  }

  /// tmux arguments (shell-quoted, `\;`-joinable) giving session `name` Walrus's look and
  /// behavior whatever the server's global options are. `=name:` is an exact-match target.
  static func sessionOptions(_ name: String, confDir: URL) -> [String] {
    let target = quotedTarget("=" + name + ":")
    return [
      "set-option -t \(target) status off",
      "set-option -t \(target) mouse on",
      "set-option -t \(target) set-titles on",
      "set-option -t \(target) set-titles-string \(Shell.quote(titleFormat))",
      "set-option -w -t \(target) remain-on-exit off",
      "source-file \(Shell.quote(copyModeKeysURL(in: confDir).path))",
    ]
  }

  /// Always single-quoted: zsh (which runs these commands) expands a bare `=word` to the
  /// path of command `word` and fails ("word not found").
  static func quotedTarget(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  /// Window title: the running command (unless it's the shell) and the directory.
  static let titleFormat = "#{?#{m:*sh,#{pane_current_command}},,#{pane_current_command} · }#{b:pane_current_path}"

  public static func hasSession(_ name: String, socket: String = Tmux.socket) -> Bool {
    Shell.run(["tmux", "-L", socket, "has-session", "-t", "=\(name)"]).ok
  }

  package enum TerminalMCP: Equatable, Sendable {
    case launched(MCPLaunch)
    case unknown

    package func notice(for thread: ThreadInfo, servers: [SharedMCPServer]) -> String? {
      switch self {
      case .launched(let launch): return launch.notice(for: thread, servers: servers)
      case .unknown: return "MCP Servers · Restart Terminal UI to use the current settings."
      }
    }
  }

  /// Nil while Ghostty hasn't started tmux yet. A live pre-report session
  /// is different from an agent launched with an empty server list.
  package static func terminalMCP(_ name: String, socket: String = Tmux.socket) -> TerminalMCP? {
    let read = Shell.run(["tmux", "-L", socket, "show-options", "-qv", "-t", "=\(name)", "@walrus-mcp"], timeout: 3)
    guard read.ok else { return nil }
    guard let data = Data(base64Encoded: read.stdout.trimmingCharacters(in: .newlines)),
      let report = try? JSONDecoder().decode(MCPLaunch.self, from: data)
    else { return .unknown }
    return .launched(report)
  }

  /// True when session `name` exists but its process has exited (a pane kept by remain-on-exit).
  public static func isDead(_ name: String) -> Bool {
    let r = Shell.run(["tmux", "-L", socket, "list-panes", "-t", "=\(name)", "-F", "#{pane_dead}"])
    return r.ok && allPanesDead(r.stdout)
  }

  /// Parses `list-panes -F #{pane_dead}` output. Empty output says nothing about the panes
  /// (`allSatisfy` on no lines would be vacuously true and have callers kill a live
  /// session), so only at least one pane with every pane reporting `1` counts as dead.
  package static func allPanesDead(_ output: String) -> Bool {
    let flags = output.split(separator: "\n")
    return !flags.isEmpty && flags.allSatisfy { $0 == "1" }
  }

  public static func kill(_ name: String) {
    Shell.run(["tmux", "-L", socket, "kill-session", "-t", "=\(name)"])
  }

  /// One argument of a program tmux is to run (`new-session prog arg…`), safe to pass as it
  /// is. tmux reads an argument that ends in `;` as the end of its own command and turns a
  /// final `\;` back into `;`, so a user's `npm ci;` would otherwise lose its semicolon and
  /// everything after it.
  package static func argument(_ s: String) -> String {
    s.hasSuffix(";") ? String(s.dropLast()) + "\\;" : s
  }

  /// True while window `id` (`@3`) exists in session `session`. Both are asked for: an id
  /// is only unique while the server lives, and after a restart can be another session's window.
  package static func hasWindow(_ id: String, in session: String, socket: String = Tmux.socket) -> Bool {
    let r = Shell.run(["tmux", "-L", socket, "list-windows", "-t", "=" + session, "-F", "#{window_id}"])
    return r.ok && r.stdout.split(separator: "\n").contains { $0 == id }
  }

  /// Kill window `id`, but only if it is one of `session`'s.
  package static func killWindow(_ id: String, in session: String, socket: String = Tmux.socket) {
    guard hasWindow(id, in: session, socket: socket) else { return }
    Shell.run(["tmux", "-L", socket, "kill-window", "-t", "=" + session + ":" + id])
  }

  /// The program in the foreground of session `name`'s active pane (`zsh`, `vim`, `npm`…), or
  /// nil when tmux can't say in `timeout` seconds. Blocks: call off the main thread.
  public static func foregroundCommand(_ name: String, socket: String = socket, timeout: TimeInterval = 0.5) -> String? {
    let r = Shell.run(
      ["tmux", "-L", socket, "display-message", "-p", "-t", "=\(name):", "#{pane_current_command}"], timeout: timeout)
    let command = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return r.ok && !command.isEmpty ? command : nil
  }

  /// Only one plain line can be typed for the user to look over: a line break would run it, and
  /// other control or invisible characters would do something it doesn't show.
  package static func canType(_ text: String) -> Bool {
    !text.isEmpty && !text.unicodeScalars.contains {
      CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
    }
  }

  /// Types `text` at the prompt of session `name`, without Enter. A session just made for a new
  /// terminal is waited for, up to `timeout`: keys sent before the shell has read its startup
  /// files can be swallowed by them. False when nothing was typed. Blocks: call off the main thread.
  package static func type(
    _ text: String, into name: String, socket: String = socket, timeout: TimeInterval = 8
  ) -> Bool {
    guard canType(text) else { return false }
    let deadline = Date().addingTimeInterval(timeout)
    var last: String?
    while true {
      let r = Shell.run(
        ["tmux", "-L", socket, "display-message", "-p", "-t", "=\(name):",
         "#{cursor_x} #{cursor_y} #{pane_current_command}"], timeout: 2)
      let state = r.ok ? r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""
      let fields = state.split(separator: " ", maxSplits: 2)
      let atShell = fields.count == 3 && isShell(String(fields[2]))
      // A prompt has been drawn and nothing moved since the last look.
      if atShell, fields[0] != "0", state == last { break }
      if Date() >= deadline {
        // A shell with an empty prompt never moves the cursor.
        if atShell { break }
        return false
      }
      last = state
      Thread.sleep(forTimeInterval: 0.15)
    }
    return Shell.run(
      ["tmux", "-L", socket, "send-keys", "-t", "=\(name):", "-l", "--", argument(text)], timeout: 5).ok
  }

  /// `command` is an interactive shell sitting at its prompt, so closing its terminal loses
  /// nothing running. Login shells show up as `-zsh`; a path is compared by its last component.
  public static func isShell(_ command: String) -> Bool {
    var name = (command as NSString).lastPathComponent
    if name.hasPrefix("-") { name.removeFirst() }
    return ["zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu", "login"].contains(name)
  }

  public static func sessions() -> [String] {
    checkedSessions() ?? []
  }

  /// Cleanup must distinguish an absent server from a failed query.
  package static func checkedSessions() -> [String]? {
    let r = Shell.run(["tmux", "-L", socket, "list-sessions", "-F", "#{session_name}"])
    if r.status == 1, r.stderr.hasPrefix("no server running on ")
      || (r.stderr.hasPrefix("error connecting to ") && r.stderr.contains("No such file or directory")) { return [] }
    guard r.ok, !r.truncated else { return nil }
    return r.stdout.split(separator: "\n").map(String.init)
  }

  /// The session behind the first tab of a thread's terminal drawer (⌘J). Core needs the name
  /// too: a new worktree's setup command starts there before the user has opened the drawer.
  /// (A terminal opened beside a chat with ⌘T is a scratch pane with a session of its own.)
  public static func threadSessionName(_ thread: UUID) -> String {
    sessionName("t-" + thread.uuidString.lowercased())
  }

  /// The last `lines` lines of session `name`'s active pane, scrollback included, as plain
  /// text (wrapped lines rejoined, no colors). Nil when the session doesn't exist. Raw: pass
  /// it through `ComposerSnippet.cleanTerminal`. Synchronous: call off the main thread.
  public static func capture(_ name: String, lines: Int = 200, socket: String = Tmux.socket) -> String? {
    // `-S -N` starts N lines above the visible screen, so the dump is the history plus the
    // screen; the caller keeps the tail once the blank rows under the prompt are gone.
    let r = Shell.run(
      ["tmux", "-L", socket, "capture-pane", "-p", "-J", "-S", "-\(max(1, lines))", "-t", "=\(name):"],
      timeout: 5)
    return r.ok ? r.stdout : nil
  }

  /// tmux session names can't contain '.' or ':'.
  public static func sessionName(_ raw: String) -> String {
    String(raw.map { ".:".contains($0) ? "_" : $0 })
  }
}
