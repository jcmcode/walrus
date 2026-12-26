import CryptoKit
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

  /// Without these tmux turns Shift+Return and Ctrl+Return into a bare Return, so an agent's TUI
  /// sends the prompt instead of starting a new line. Only programs that ask get the longer
  /// sequences, as `CSI u`: Codex reads no other form. Server-wide, so set on every attach like the
  /// copy-mode keys; the fixed index keeps repeats from piling up, `-q` skips what an old tmux lacks.
  static let keyOptions = [
    "set-option -sq extended-keys on",
    "set-option -sq extended-keys-format csi-u",
    "set-option -sq 'terminal-features[100]' 'xterm*:extkeys'",
  ]

  /// A tmux server keeps the folder it was started in, and tmux 3.8 starts every later pane there
  /// once that folder is deleted, whatever `-c` says. So start it where nothing gets removed.
  package static let serverDirectory = "/"

  static func copyModeKeysURL(in dir: URL) -> URL { dir.appendingPathComponent("tmux-copy-mode.conf") }

  /// Mouse scrolling and selection enter tmux copy mode, which intercepts typing without a visible
  /// status line. Keep mouse bindings but exit and forward keystrokes. Source server-wide key tables
  /// on every attach because -f only applies at server startup.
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

  /// Explicit overrides win. Only Walrus's socket defaults to supportDir. Private sockets use temp
  /// to protect installed config during tests.
  static func confDir(for socket: String, override: URL?) -> URL {
    if let override { return override }
    if socket == Self.socket { return Paths.supportDir }
    let key = String(socket.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "_" })
    return FileManager.default.temporaryDirectory
      .appendingPathComponent("walrus-tmux-\(key)", isDirectory: true)
  }

  /// Another tool may have started the server, bypassing -f. Create detached, set session options,
  /// then attach because commands after an attaching new-session wait for detach. Require confDir so
  /// tests can't overwrite app settings.
  public static func attachCommand(
    name: String, cwd: String, command: String? = nil, environment: [String: String] = [:],
    socket: String = Tmux.socket, confDir: URL, attachOnly: Bool = false, mcp: MCPLaunch? = nil
  ) -> String {
    ensureConf(in: confDir)
    let tmux = "\(Shell.quote(Shell.which("tmux") ?? "tmux")) -L \(socket)"
    let target = quotedTarget("=" + name)  // exact match
    let options = sessionOptions(name, confDir: confDir).joined(separator: " \\; ")
    // Set options in the creation call before short-lived commands exit. Keep environment
    // session-local with -e.
    let env = environment.sorted { $0.key < $1.key }.map { " -e " + Shell.quote($0.key + "=" + $0.value) }.joined()
    let new = "cd \(serverDirectory) && \(tmux) -f \(Shell.quote(confURL(in: confDir).path))"
      + " new-session -d -s \(Shell.quote(name)) -c \(Shell.quote(directoryArgument(cwd)))\(env)"
    // `-c` is ignored by a server that already lost its own folder, so the pane changes folder too.
    let program = command.flatMap { $0.isEmpty ? nil : $0 } ?? #"exec "$SHELL" -l"#
    let pane = "cd \(Shell.quote(cwd)) || exit 1; " + program
    // Stamp server IDs only on successful creation. Reattachment must preserve the original report.
    var run = " " + Shell.quote(pane) + " \\; " + options
    if let mcp, let data = try? JSONEncoder().encode(mcp) {
      run += " \\; set-option -t \(quotedTarget("=" + name + ":")) @walrus-mcp " + Shell.quote(data.base64EncodedString())
    }
    // Ghostty can report zero columns before layout, which tmux rejects. Use the default size until
    // attach resizes it.
    let create =
      "c=$(tput cols 2>/dev/null); l=$(tput lines 2>/dev/null);"
      + " if [ \"${c:-0}\" -gt 0 ] 2>/dev/null && [ \"${l:-0}\" -gt 0 ] 2>/dev/null;"
      + " then \(new) -x \"$c\" -y \"$l\"\(run); else \(new)\(run); fi"
    // A known session can expire before attach. Never replace the agent with a shell.
    let start = attachOnly ? "true" : "{ \(tmux) has-session -t \(target) 2>/dev/null || { \(create); }; }"
    return "cd \(Shell.quote(cwd)) && \(start)"
      // Exit quietly for short-lived commands so Ghostty shows completion instead of launch failure.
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
    ] + keyOptions
  }

  /// A path as `new-session -c` takes it: tmux expands `#` formats there.
  package static func directoryArgument(_ path: String) -> String {
    argument(path.replacingOccurrences(of: "#", with: "##"))
  }

  /// Single-quote exact targets because zsh expands bare =word as a command path.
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

  /// tmux 3.8 silently misses exact session options without the colon. Distinguish pending Ghostty
  /// startup (nil), legacy sessions without reports and empty server lists.
  package static func terminalMCP(_ name: String, socket: String = Tmux.socket) -> TerminalMCP? {
    let read = Shell.run(["tmux", "-L", socket, "show-options", "-qv", "-t", "=\(name):", "@walrus-mcp"], timeout: 3)
    guard read.ok else { return nil }
    // `-q` also succeeds for a session that doesn't exist.
    if read.stdout.isEmpty, !hasSession(name, socket: socket) { return nil }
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

  /// Require nonempty list-panes -F #{pane_dead} output with every value 1. Empty allSatisfy could
  /// kill a live session.
  package static func allPanesDead(_ output: String) -> Bool {
    let flags = output.split(separator: "\n")
    return !flags.isEmpty && flags.allSatisfy { $0 == "1" }
  }

  public static func kill(_ name: String) {
    Shell.run(["tmux", "-L", socket, "kill-session", "-t", "=\(name)"])
  }

  /// tmux treats a trailing semicolon as a command separator and decodes a final backslash-semicolon
  /// as literal. Escape it to preserve the argument and following commands.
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

  /// Wait up to timeout off-main because shell startup files can swallow keys. Omit Enter. False
  /// means nothing was typed.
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

  private static let shells: Set<String> = ["zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu", "login"]

  /// `command` is an interactive shell sitting at its prompt, so closing its terminal loses
  /// nothing running. Login shells show up as `-zsh`; a path is compared by its last component.
  public static func isShell(_ command: String) -> Bool {
    var name = (command as NSString).lastPathComponent
    if name.hasPrefix("-") { name.removeFirst() }
    return shells.contains(name)
  }

  public static func sessions() -> [String] {
    checkedSessions() ?? []
  }

  private static func isNoServer(_ r: Shell.Result) -> Bool {
    r.status == 1 && (r.stderr.hasPrefix("no server running on ")
      || (r.stderr.hasPrefix("error connecting to ") && r.stderr.contains("No such file or directory")))
  }

  /// Cleanup must distinguish an absent server from a failed query.
  package static func checkedSessions() -> [String]? {
    let r = Shell.run(["tmux", "-L", socket, "list-sessions", "-F", "#{session_name}"])
    if isNoServer(r) { return [] }
    guard r.ok, !r.truncated else { return nil }
    return r.stdout.split(separator: "\n").map(String.init)
  }

  /// Worktree setup needs the first ⌘J session before the panel opens. ⌘T scratch panes have
  /// separate sessions.
  public static func threadSessionName(_ thread: UUID) -> String {
    sessionName("t-" + thread.uuidString.lowercased())
  }

  /// The session behind the first tab of the terminal panel in a folder no chat works in. A
  /// hash, because tmux names can't hold a path, and names nothing when listed.
  public static func folderSessionName(_ path: String) -> String {
    let digest = SHA256.hash(data: Data(path.utf8)).prefix(10)
    return folderPrefix + digest.map { String(format: "%02x", $0) }.joined()
  }

  private static let folderPrefix = "f-"

  /// Query tmux for folder tabs under root because sessions outlive windows and paths can have
  /// aliases.
  public static func folderSessions(in root: String, socket: String = Tmux.socket) -> [String] {
    checkedFolderSessions(in: root, socket: socket) ?? []
  }

  package static func checkedFolderSessions(in root: String, socket: String = Tmux.socket) -> [String]? {
    // `-u`: without it tmux prints a path's non-ASCII letters as underscores.
    let r = Shell.run(["tmux", "-u", "-L", socket, "list-sessions", "-F", "#{session_name} #{session_path}"], timeout: 5)
    if isNoServer(r) { return [] }
    guard r.ok, !r.truncated else { return nil }
    return r.stdout.split(separator: "\n").compactMap { line in
      let parts = line.split(separator: " ", maxSplits: 1)
      guard parts.count == 2, parts[0].hasPrefix(folderPrefix), Git.path(String(parts[1]), isInside: root) else { return nil }
      return String(parts[0])
    }
  }

  // MARK: Typing a command

  /// Require an exact match to the captured empty prompt. Return may accept a zsh completion or
  /// expand !! without executing the line.
  public struct InputLine: Equatable, Sendable {
    /// The shell itself, so another one's prompt is never taken for this one's.
    public let pid: Int32
    /// The whole row, prompt included, and how far along it the cursor is: spaces at the end
    /// of a row aren't in its text.
    public let text: String
    public let cursor: Int
    public var isBlank: Bool { text.allSatisfy(\.isWhitespace) }
  }

  /// What session `name` would do with a line typed into it.
  public enum Prompt: Equatable, Sendable {
    case missing
    /// A program, script or `read` would get it, or the shell is somewhere else, or there is
    /// more under the input line.
    case busy
    /// Its shell is editing this line, which may already hold something.
    case editing(InputLine)
  }

  /// Check directory, terminal ownership and editing mode (echo and canonical input off). Scripts
  /// can appear as sh and read can block for input. Run off-main.
  public static func prompt(_ name: String, in directory: String, socket: String = Tmux.socket) -> Prompt {
    let target = "=\(name):"
    func show(_ format: String) -> [String] { ["display-message", "-p", "-t", target, format, ";"] }
    // One call, so that the cursor and the screen are of the same moment.
    let r = Shell.run(
      ["tmux", "-u", "-L", socket] + show("#{pane_pid} #{cursor_x} #{cursor_y}") + show("#{pane_tty}")
        + show("#{pane_current_command}") + show("#{pane_current_path}") + ["capture-pane", "-p", "-t", target], timeout: 2)
    let lines = r.stdout.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let numbers = lines.first?.split(separator: " ").compactMap { Int32($0) } ?? []
    // tmux answers with blanks for a session it doesn't have.
    guard numbers.count == 3 else { return hasSession(name, socket: socket) ? .busy : .missing }
    guard r.ok, lines.count > 4, isShell(lines[2]), Git.canonicalPath(lines[3]) == Git.canonicalPath(directory),
      editsLine(tty: lines[1])
    else { return .busy }
    let groups = Shell.run(["/bin/ps", "-o", "pgid=,tpgid=", "-p", "\(numbers[0])"], timeout: 2)
      .stdout.split(whereSeparator: \.isWhitespace)
    guard groups.count == 2, groups[0] == groups[1] else { return .busy }
    let screen = lines[4...], row = 4 + Int(numbers[2])
    // The rest of a longer input, or a list of completions.
    guard screen.dropFirst(Int(numbers[2]) + 1).allSatisfy({ $0.allSatisfy(\.isWhitespace) }) else { return .busy }
    return .editing(InputLine(pid: numbers[0], text: screen.indices.contains(row) ? screen[row] : "", cursor: Int(numbers[1])))
  }

  /// A line editor (zsh's, readline, fish) has the terminal: it reads key by key and draws what
  /// is typed itself.
  private static func editsLine(tty: String) -> Bool {
    let fd = open(tty, O_RDONLY | O_NOCTTY | O_NONBLOCK)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var mode = termios()
    return tcgetattr(fd, &mode) == 0 && mode.c_lflag & tcflag_t(ICANON | ECHO) == 0
  }

  /// Recheck the exact empty prompt immediately to avoid executing partial user input. Leave copy
  /// mode first and paste via stdin to avoid key interpretation and Foundation's Unicode
  /// decomposition of arguments. Append Return only for execute. Run off-main.
  public static func type(
    _ line: String, into name: String, in directory: String, empty: InputLine, execute: Bool,
    socket: String = Tmux.socket
  ) -> Bool {
    guard ProjectCommands.singleLine(line) != nil, let tmux = Shell.which("tmux"),
      prompt(name, in: directory, socket: socket) == .editing(empty)
    else { return false }
    let target = "=\(name):", buffer = "walrus-\(UUID().uuidString)"
    return Shell.runWithInput(
      tmux,
      ["-u", "-L", socket, "load-buffer", "-b", buffer, "-", ";",
       "if-shell", "-F", "-t", target, "#{pane_in_mode}", "send-keys -X -t '\(target)' cancel", ";",
       "paste-buffer", "-d", "-p", "-b", buffer, "-t", target]
        + (execute ? [";", "send-keys", "-t", target, "Enter"] : []),
      input: line, cwd: nil, timeout: 5
    ).ok
  }

  /// Capture rejoined plain lines including scrollback off-main. Missing sessions yield nil.
  /// Sanitize with ComposerSnippet.cleanTerminal.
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
