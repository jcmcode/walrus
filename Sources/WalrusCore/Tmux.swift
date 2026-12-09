import Foundation

/// tmux on a dedicated socket so we never touch the user's own tmux server.
public enum Tmux {
  public static let socket = "walrus"

  public static var available: Bool { Shell.which("tmux") != nil }

  static var confURL: URL { Paths.supportDir.appendingPathComponent("tmux.conf") }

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

  static func ensureConf() {
    try? FileManager.default.createDirectory(at: Paths.supportDir, withIntermediateDirectories: true)
    if (try? String(contentsOf: confURL, encoding: .utf8)) != conf {
      try? conf.write(to: confURL, atomically: true, encoding: .utf8)
    }
  }

  /// Shell command that attaches to (creating if needed) session `name` in `cwd`,
  /// running `command` when the session is first created. Use as the command for an
  /// embedded Ghostty surface.
  ///
  /// `-f` only applies when this call starts the server. Another tool on the same socket
  /// may have started it with its own globals (a status bar, remain-on-exit), so the
  /// session is created detached, given Walrus's options, and only then attached
  /// (commands chained after an attaching `new-session` wait until the client detaches).
  public static func attachCommand(
    name: String, cwd: String, command: String? = nil, environment: [String: String] = [:],
    socket: String = Tmux.socket
  ) -> String {
    ensureConf()
    let tmux = "\(Shell.quote(Shell.which("tmux") ?? "tmux")) -L \(socket)"
    let target = quotedTarget("=" + name)  // exact match
    let options = sessionOptions(name).joined(separator: " \\; ")
    // tmux expands formats in `-c`, so never pass the path there: cd first and let
    // new-session inherit the working directory. The options ride along in the same call,
    // so they're set before a command that exits at once could take the session down.
    // `-e` sets variables on this session only, never the server's global environment.
    let env = environment.sorted { $0.key < $1.key }.map { " -e " + Shell.quote($0.key + "=" + $0.value) }.joined()
    let new = "\(tmux) -f \(Shell.quote(confURL.path)) new-session -d -s \(Shell.quote(name))\(env)"
    let run = (command?.isEmpty == false ? " " + Shell.quote(command!) : "") + " \\; " + options
    // Start at the terminal's size when it reports one. Ghostty can launch before the pane
    // is laid out (0 columns), which tmux rejects; then use tmux's default size, and the
    // attach below resizes the session to the pane.
    let create =
      "c=$(tput cols 2>/dev/null); l=$(tput lines 2>/dev/null);"
      + " if [ \"${c:-0}\" -gt 0 ] 2>/dev/null && [ \"${l:-0}\" -gt 0 ] 2>/dev/null;"
      + " then \(new) -x \"$c\" -y \"$l\"\(run); else \(new)\(run); fi"
    return "cd \(Shell.quote(cwd)) && { \(tmux) has-session -t \(target) 2>/dev/null || { \(create); }; }"
      // A command that exited at once already took its session with it; end quietly so the
      // pane shows its "ended" state rather than Ghostty's launch-failure page.
      + " && { \(tmux) \(options) >/dev/null 2>&1; \(tmux) attach-session -t \(target) 2>/dev/null || true; }"
  }

  /// tmux arguments (shell-quoted, `\;`-joinable) giving session `name` Walrus's look and
  /// behavior whatever the server's global options are. `=name:` is an exact-match target.
  static func sessionOptions(_ name: String) -> [String] {
    let target = quotedTarget("=" + name + ":")
    return [
      "set-option -t \(target) status off",
      "set-option -t \(target) mouse on",
      "set-option -t \(target) set-titles on",
      "set-option -t \(target) set-titles-string \(Shell.quote(titleFormat))",
      "set-option -w -t \(target) remain-on-exit off",
    ]
  }

  /// Always single-quoted: zsh (which runs these commands) expands a bare `=word` to the
  /// path of command `word` and fails ("word not found").
  static func quotedTarget(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  /// Window title: the running command (unless it's the shell) and the directory.
  static let titleFormat = "#{?#{m:*sh,#{pane_current_command}},,#{pane_current_command} · }#{b:pane_current_path}"

  public static func hasSession(_ name: String) -> Bool {
    Shell.run(["tmux", "-L", socket, "has-session", "-t", "=\(name)"]).ok
  }

  /// True when session `name` exists but its process has exited (a pane kept by remain-on-exit).
  public static func isDead(_ name: String) -> Bool {
    let r = Shell.run(["tmux", "-L", socket, "list-panes", "-t", "=\(name)", "-F", "#{pane_dead}"])
    return r.ok && r.stdout.split(separator: "\n").allSatisfy { $0 == "1" }
  }

  public static func kill(_ name: String) {
    Shell.run(["tmux", "-L", socket, "kill-session", "-t", "=\(name)"])
  }

  /// The program in the foreground of session `name`'s active pane (`zsh`, `vim`, `npm`…), or
  /// nil when tmux can't say in `timeout` seconds. Blocks: call off the main thread.
  public static func foregroundCommand(_ name: String, socket: String = socket, timeout: TimeInterval = 0.5) -> String? {
    let r = Shell.run(
      ["tmux", "-L", socket, "display-message", "-p", "-t", "=\(name):", "#{pane_current_command}"], timeout: timeout)
    let command = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return r.ok && !command.isEmpty ? command : nil
  }

  /// `command` is an interactive shell sitting at its prompt, so closing its terminal loses
  /// nothing running. Login shells show up as `-zsh`; a path is compared by its last component.
  public static func isShell(_ command: String) -> Bool {
    var name = (command as NSString).lastPathComponent
    if name.hasPrefix("-") { name.removeFirst() }
    return ["zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu", "login"].contains(name)
  }

  public static func sessions() -> [String] {
    let r = Shell.run(["tmux", "-L", socket, "list-sessions", "-F", "#{session_name}"])
    guard r.ok else { return [] }
    return r.stdout.split(separator: "\n").map(String.init)
  }

  /// tmux session names can't contain '.' or ':'.
  public static func sessionName(_ raw: String) -> String {
    String(raw.map { ".:".contains($0) ? "_" : $0 })
  }
}
