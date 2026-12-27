import Foundation

/// Which processes have their working directory inside a folder. Asked before a worktree is removed
/// while its threads stay: a stopped agent takes a moment to exit, the session host may run one
/// this window never opened, and anything still writing would leave files in a folder git has just
/// deleted.
public enum CheckoutProcesses {
  public struct Running: Equatable, Sendable {
    public var pid: Int32
    public var command: String
  }

  /// The user's processes in `root`, other than this one. Nil when that couldn't be read: "couldn't
  /// tell" must never pass for "nothing runs".
  public static func running(in root: String, timeout: TimeInterval = 5) -> [Running]? {
    listing(snapshot(timeout: timeout), root: root, own: ProcessInfo.processInfo.processIdentifier)
  }

  /// For the bulk confirmation. The removal asks again per checkout.
  package static func snapshot(timeout: TimeInterval = 5) -> Shell.Result {
    // One field per line: a process's `p` and `c` lines before its files' `n` lines.
    return Shell.run(["/usr/sbin/lsof", "-a", "-u", NSUserName(), "-d", "cwd", "-F", "pcn"], timeout: timeout)
  }

  /// Nil when the run says nothing reliable.
  package static func listing(_ r: Shell.Result, root: String, own: Int32) -> [Running]? {
    // lsof exits 1 when some file couldn't be read, with the rest listed. Anything else is no
    // listing: not found (127), timeout (124), killed by a signal.
    guard r.status == 0 || r.status == 1, !r.truncated else { return nil }
    // This process always has a working directory, so a listing without it was cut short.
    guard r.stdout.split(separator: "\n").contains(where: { $0 == "p\(own)" }) else { return nil }
    return parse(r.stdout, root: root).filter { $0.pid != own }
  }

  package static func parse(_ output: String, root: String) -> [Running] {
    // lsof may spell the path differently: byte matching for ambiguous escapes, a volume-aware
    // comparison for case.
    let path = Git.canonicalPath(root)
    let folds = Git.volumeIgnoresCase(path)
    let key = Git.checkoutKey(path, ignoringCase: folds)
    func matchesAlias(_ value: Substring) -> Bool {
      guard folds else { return false }
      let name = value.contains("\\") || value.contains("^")
        ? String(decoding: lsofReadings(value).map { $0[0] }.joined(), as: UTF8.self) : String(value)
      return Git.containsCheckoutKey(key, Git.checkoutKey(name, ignoringCase: true))
    }
    let bases = Set([path, path.precomposedStringWithCanonicalMapping, path.decomposedStringWithCanonicalMapping].map {
      var bytes = Array($0.utf8)
      while bytes.last == UInt8(ascii: "/") { bytes.removeLast() }
      return bytes
    })
    var found: [Running] = []
    var pid: Int32?
    var command = ""
    for line in output.split(separator: "\n") {
      guard let kind = line.first else { continue }
      let value = line.dropFirst()
      switch kind {
      case "p":
        pid = Int32(value)
        command = ""
      case "c": command = String(decoding: lsofReadings(value).map { $0[0] }.joined(), as: UTF8.self)
      case "n":
        if let pid, bases.contains(where: { lsofName(value, isAt: $0) }) || matchesAlias(value) {
          found.append(Running(pid: pid, command: command))
        }
      default: break
      }
    }
    return found
  }

  /// The bytes an `lsof -F` value stands for, as one list of readings per escape. lsof writes `\\`
  /// for a backslash, `\b \f \n \r \t` for those controls, `^@` to `^_` for the other controls
  /// below a space, and `\xHH` for any other byte it won't print. It doesn't escape `^` itself, so
  /// `^A` reads as the control (first) or as the two characters.
  static func lsofReadings(_ value: Substring) -> [[[UInt8]]] {
    let bytes = Array(value.utf8)
    func hex(_ b: UInt8) -> UInt8? {
      switch b {
      case 48...57: return b - 48
      case 65...70: return b - 55
      case 97...102: return b - 87
      default: return nil
      }
    }
    let named: [UInt8: UInt8] = [UInt8(ascii: "\\"): 0x5C, UInt8(ascii: "b"): 0x08, UInt8(ascii: "f"): 0x0C,
                                 UInt8(ascii: "n"): 0x0A, UInt8(ascii: "r"): 0x0D, UInt8(ascii: "t"): 0x09]
    var out: [[[UInt8]]] = []
    var i = 0
    while i < bytes.count {
      let c = bytes[i], next = i + 1 < bytes.count ? bytes[i + 1] : nil
      if c == UInt8(ascii: "\\"), let next, let byte = named[next] {
        out.append([[byte]])
        i += 2
      } else if c == UInt8(ascii: "\\"), next == UInt8(ascii: "x"), i + 3 < bytes.count,
        let high = hex(bytes[i + 2]), let low = hex(bytes[i + 3])
      {
        out.append([[high << 4 | low]])
        i += 4
      } else if c == UInt8(ascii: "^"), let next, (0x40...0x5F).contains(next) {
        out.append([[next - 0x40], [c, next]])
        i += 2
      } else {
        out.append([[c]])
        i += 1
      }
    }
    return out
  }

  static func lsofName(_ value: Substring, isAt base: [UInt8]) -> Bool {
    guard !value.isEmpty else { return false }
    // How much of `base` each reading has matched; `inside` once a `/` followed all of it.
    let inside = Int.max
    var states: Set<Int> = [0]
    for readings in lsofReadings(value) {
      var next: Set<Int> = []
      for state in states {
        guard state != inside else { next.insert(inside); continue }
        reading: for reading in readings {
          var at = state
          for byte in reading where at != inside {
            if at < base.count, base[at] == byte {
              at += 1
            } else if at == base.count, byte == UInt8(ascii: "/") {
              at = inside
            } else {
              continue reading
            }
          }
          next.insert(at)
        }
      }
      if next.isEmpty { return false }
      states = next
    }
    return states.contains(base.count) || states.contains(inside)
  }

  /// A process still in a checkout, told apart from a later one given the same number.
  public struct Leftover: Equatable, Sendable {
    public var pid: Int32
    public var command: String
    /// With its arguments: "node" alone doesn't tell the user what they would be stopping.
    public var arguments: String
    package var started: UInt64
  }

  public enum Remaining: Equatable, Sendable {
    case none
    case unknown
    case some([Running])
  }

  /// What still runs in `root` once it is empty or `timeout` has passed.
  public static func remaining(in root: String, timeout: TimeInterval = 8) async -> Remaining {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
      let left = running(in: root, timeout: max(1, min(5, deadline.timeIntervalSinceNow)))
      if left?.isEmpty == true { return .none }
      if Date() >= deadline { return left.map(Remaining.some) ?? .unknown }
      try? await Task.sleep(for: .milliseconds(300))
    }
  }

  /// Nil once nothing runs in `root`; otherwise, after `timeout`, why the checkout must be left
  /// alone.
  public static func waitUntilEmpty(_ root: String, timeout: TimeInterval = 8) async -> String? {
    message(for: await remaining(in: root, timeout: timeout))
  }

  public static func message(for remaining: Remaining) -> String? {
    switch remaining {
    case .none: return nil
    case .unknown: return "Walrus couldn't check whether anything is still running in the worktree (lsof failed)."
    case .some(let left):
      let names = left.prefix(3).map { "\($0.command) (\($0.pid))" }.joined(separator: ", ")
      return "Still running in it: \(names)\(left.count > 3 ? " and \(left.count - 3) more" : "")."
    }
  }

  /// Leaves out a process that has exited since it was listed.
  public static func leftovers(_ running: [Running]) -> [Leftover] {
    running.compactMap { process in
      guard let started = startTime(process.pid) else { return nil }
      let args = Shell.run(["/bin/ps", "-ww", "-o", "args=", "-p", "\(process.pid)"], timeout: 5).stdout
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return Leftover(pid: process.pid, command: process.command, arguments: args.isEmpty ? process.command : args,
                      started: started)
    }
  }

  /// Stops only the processes the user was shown, and only while they are still in `root`. Nil once
  /// nothing runs there; anything that started meanwhile is left alone and named.
  public static func stop(_ confirmed: [Leftover], in root: String, grace: TimeInterval = 3) async -> String? {
    signal(SIGTERM, confirmed, in: root)
    if case .none = await remaining(in: root, timeout: grace) { return nil }
    // Interactive shells ignore SIGTERM.
    signal(SIGKILL, confirmed, in: root)
    return await waitUntilEmpty(root, timeout: grace)
  }

  private static func signal(_ number: Int32, _ confirmed: [Leftover], in root: String) {
    for process in running(in: root) ?? [] {
      guard let known = confirmed.first(where: { $0.pid == process.pid }), startTime(process.pid) == known.started
      else { continue }
      kill(process.pid, number)
    }
  }

  /// Microseconds since 1970.
  private static func startTime(_ pid: Int32) -> UInt64? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
  }
}
