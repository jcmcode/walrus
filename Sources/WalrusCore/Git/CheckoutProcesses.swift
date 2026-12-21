import Foundation

/// Which processes are running inside a folder (their working directory is in it). Asked
/// before a worktree is removed while its threads stay: an agent told to stop takes a moment
/// to exit, the session host may run one this window never opened, and anything still writing
/// would leave files behind in a folder git has just deleted.
public enum CheckoutProcesses {
  public struct Running: Equatable, Sendable {
    public var pid: Int32
    public var command: String
  }

  /// The user's processes whose working directory is `root` or inside it, other than this
  /// one. Nil when that couldn't be read: "couldn't tell" must never pass for "nothing runs".
  public static func running(in root: String, timeout: TimeInterval = 5) -> [Running]? {
    // `-F pcn`: one field per line, a process's `p` and `c` lines before its files' `n` lines.
    let r = Shell.run(["/usr/sbin/lsof", "-a", "-u", NSUserName(), "-d", "cwd", "-F", "pcn"], timeout: timeout)
    // lsof exits 1 when some file couldn't be read, with the rest listed. This process always
    // has a working directory, so a listing without it was cut short or never produced.
    let own = ProcessInfo.processInfo.processIdentifier
    guard r.stdout.split(separator: "\n").contains(where: { $0 == "p\(own)" }) else { return nil }
    return parse(r.stdout, root: root).filter { $0.pid != own }
  }

  static func parse(_ output: String, root: String) -> [Running] {
    let base = Git.canonicalPath(root)
    var found: [Running] = []
    var pid: Int32?
    var command = ""
    for line in output.split(separator: "\n") {
      guard let kind = line.first else { continue }
      let value = String(line.dropFirst())
      switch kind {
      case "p":
        pid = Int32(value)
        command = ""
      case "c": command = value
      case "n":
        if let pid, value == base || value.hasPrefix(base + "/") { found.append(Running(pid: pid, command: command)) }
      default: break
      }
    }
    return found
  }

  /// Poll until nothing runs in `root`. Nil once it is empty; otherwise, after `timeout`,
  /// why the checkout must be left alone: what still runs there, or that it couldn't be checked.
  public static func waitUntilEmpty(_ root: String, timeout: TimeInterval = 8) async -> String? {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
      let left = running(in: root, timeout: max(1, min(5, deadline.timeIntervalSinceNow)))
      if left?.isEmpty == true { return nil }
      if Date() >= deadline {
        guard let left else { return "Walrus couldn't check whether anything is still running in the worktree (lsof failed)." }
        let names = left.prefix(3).map { "\($0.command) (\($0.pid))" }.joined(separator: ", ")
        return "Still running in it: \(names)\(left.count > 3 ? " and \(left.count - 3) more" : "")."
      }
      try? await Task.sleep(for: .milliseconds(300))
    }
  }
}
