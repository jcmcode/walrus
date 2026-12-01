import Foundation

/// Running external commands. GUI apps launched from Finder get a minimal PATH,
/// so we capture the user's login-shell PATH once and use it everywhere.
public enum Shell {
  public struct Result: Sendable {
    public var status: Int32
    public var stdout: String
    public var stderr: String
    public var ok: Bool { status == 0 }

    package init(status: Int32, stdout: String, stderr: String) {
      self.status = status
      self.stdout = stdout
      self.stderr = stderr
    }
  }

  /// Environment for child processes: the app's env with the login shell's PATH.
  public static let environment: [String: String] = {
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = loginPath()
    env.removeValue(forKey: "CLAUDECODE")  // don't make agents think they're nested
    return env
  }()

  private static func loginPath() -> String {
    let fallback = [
      "\(Paths.home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
      "/usr/sbin", "/sbin",
    ]
    let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    var found: String?
    let r = capture(
      shell, ["-lic", "printf '__WALRUS_PATH__%s__WALRUS_END__' \"$PATH\""], env: nil,
      cwd: nil, timeout: 3)
    if let a = r.stdout.range(of: "__WALRUS_PATH__"),
      let b = r.stdout.range(of: "__WALRUS_END__", range: a.upperBound..<r.stdout.endIndex)
    {
      found = String(r.stdout[a.upperBound..<b.lowerBound])
    }
    var parts = (found ?? "").split(separator: ":").map(String.init)
    for f in fallback where !parts.contains(f) { parts.append(f) }
    return parts.joined(separator: ":")
  }

  /// Resolve a program name against our PATH.
  public static func which(_ name: String) -> String? {
    which(name, path: nil)
  }

  static func which(_ name: String, path: String?) -> String? {
    func executable(_ path: String) -> Bool {
      var isDirectory: ObjCBool = false
      let fm = FileManager.default
      return fm.fileExists(atPath: path, isDirectory: &isDirectory)
        && !isDirectory.boolValue && fm.isExecutableFile(atPath: path)
    }
    if name.contains("/") { return executable(name) ? name : nil }
    for dir in (path ?? environment["PATH"] ?? "").split(separator: ":") {
      let p = "\(dir)/\(name)"
      if executable(p) { return p }
    }
    return nil
  }

  /// Run a program synchronously and capture output. Don't call on the main thread
  /// for anything slow.
  @discardableResult
  public static func run(_ args: [String], cwd: String? = nil, timeout: TimeInterval = 30)
    -> Result
  {
    run(args, cwd: cwd, timeout: timeout, path: nil)
  }

  static func run(_ args: [String], cwd: String? = nil, timeout: TimeInterval, path: String?) -> Result {
    guard let first = args.first, let exe = which(Paths.expand(first), path: path) else {
      return Result(status: 127, stdout: "", stderr: "not found: \(args.first ?? "")")
    }
    var env = environment
    if let path { env["PATH"] = path }
    return capture(exe, Array(args.dropFirst()), env: env, cwd: cwd, timeout: timeout)
  }

  /// Run with ONE deadline covering exit and output draining. On timeout the child
  /// is terminated (then killed) and whatever output arrived is returned.
  static func capture(
    _ exe: String, _ args: [String], env: [String: String]?, cwd: String?,
    timeout: TimeInterval
  ) -> Result {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    if let env { p.environment = env }
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    let out = Pipe()
    let err = Pipe()
    p.standardOutput = out
    p.standardError = err
    p.standardInput = FileHandle.nullDevice

    let lock = NSLock()
    var outData = Data()
    var errData = Data()
    let drained = DispatchGroup()
    for (pipe, isOut) in [(out, true), (err, false)] {
      drained.enter()
      pipe.fileHandleForReading.readabilityHandler = { h in
        let chunk = h.availableData
        if chunk.isEmpty {
          h.readabilityHandler = nil
          drained.leave()
          return
        }
        lock.lock()
        if isOut { outData.append(chunk) } else { errData.append(chunk) }
        lock.unlock()
      }
    }
    let exited = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in exited.signal() }
    do { try p.run() } catch {
      out.fileHandleForReading.readabilityHandler = nil
      err.fileHandleForReading.readabilityHandler = nil
      return Result(status: 126, stdout: "", stderr: error.localizedDescription)
    }
    let deadline = DispatchTime.now() + timeout
    var timedOut = false
    if exited.wait(timeout: deadline) == .timedOut {
      timedOut = true
      p.terminate()
      if exited.wait(timeout: .now() + 1) == .timedOut {
        kill(p.processIdentifier, SIGKILL)
        _ = exited.wait(timeout: .now() + 1)
      }
    }
    // Descendants may hold the pipes open; don't wait on them forever.
    _ = drained.wait(timeout: timedOut ? .now() + 0.2 : max(deadline, .now() + 0.5))
    out.fileHandleForReading.readabilityHandler = nil
    err.fileHandleForReading.readabilityHandler = nil
    lock.lock()
    defer { lock.unlock() }
    return Result(
      status: timedOut ? 124 : p.terminationStatus,
      stdout: String(decoding: outData, as: UTF8.self),
      stderr: String(decoding: errData, as: UTF8.self))
  }

  public static func quote(_ s: String) -> String {
    if !s.isEmpty && s.allSatisfy({ $0.isLetter || $0.isNumber || "-_./:@=+,".contains($0) }) {
      return s
    }
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }
}
