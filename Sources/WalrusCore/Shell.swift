import Foundation

/// Cache the login shell's PATH because Finder launches with a minimal one.
public enum Shell {
  public struct Result: Sendable {
    public var status: Int32
    public var stdout: String
    public var stderr: String
    public var ok: Bool { status == 0 }
    /// On overflow the status reflects the terminating signal.
    public var truncated = false
    package var interrupted = false

    package init(status: Int32, stdout: String, stderr: String) {
      self.status = status
      self.stdout = stdout
      self.stderr = stderr
    }
  }

  /// Environment for child processes: the app's env with the login shell's PATH.
  public static let environment: [String: String] = {
    var env = ProcessInfo.processInfo.environment
    for name in repositoryVariables { env.removeValue(forKey: name) }
    env["PATH"] = loginPath()
    env.removeValue(forKey: "CLAUDECODE")  // don't make agents think they're nested
    return env
  }()

  /// Warm PATH off-main because login shells can take 3 s. Static initialization serializes racing
  /// reads so only one shell runs.
  public static func warmEnvironment() {
    DispatchQueue.global(qos: .utility).async { _ = environment }
  }

  /// Git hook variables override -C and can redirect reads or writes to another checkout. Use git
  /// rev-parse --local-env-vars excluding GIT_CONFIG*.
  package static let repositoryVariables: Set<String> = [
    "GIT_DIR", "GIT_WORK_TREE", "GIT_IMPLICIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_COMMON_DIR", "GIT_NAMESPACE", "GIT_PREFIX",
    "GIT_GRAFT_FILE", "GIT_SHALLOW_FILE", "GIT_NO_REPLACE_OBJECTS", "GIT_REPLACE_REF_BASE",
  ]

  /// Strip hook variables at launch before the GUI or host spawns anything that might inherit them.
  public static func dropInheritedRepositoryVariables() {
    for name in repositoryVariables { unsetenv(name) }
  }

  /// Also sanitize command defaults for Git, gh and helpers independently of launch and agent
  /// cleanup. Add intentional overrides such as a temporary GIT_INDEX_FILE afterward.
  package static func repositoryNeutral(_ base: [String: String] = environment) -> [String: String] {
    base.filter { !repositoryVariables.contains($0.key) }
  }

  private static let gitFormatVariables: Set<String> = [
    "GIT_DIFF_OPTS", "GIT_EXTERNAL_DIFF", "GIT_DIFF_PATH_COUNTER", "GIT_DIFF_PATH_TOTAL",
    "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
  ]

  /// Keep hunk diffs and git apply consistent. GIT_DIFF_OPTS=--unified=0 overrides --unified=3,
  /// GIT_EXTERNAL_DIFF replaces output and GIT_CONFIG_* injects settings. Repository variables can
  /// redirect the checkout or index despite -C.
  package static func gitEnvironment(_ base: [String: String] = environment) -> [String: String] {
    repositoryNeutral(base).filter { key, _ in
      !gitFormatVariables.contains(key) && !key.hasPrefix("GIT_CONFIG_KEY_") && !key.hasPrefix("GIT_CONFIG_VALUE_")
    }
  }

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

  /// Run slow commands off-main. path controls lookup and child PATH. base precedes repository
  /// cleanup.
  @discardableResult
  public static func run(
    _ args: [String], cwd: String? = nil, timeout: TimeInterval = 30, path: String? = nil,
    base: [String: String] = environment
  ) -> Result {
    guard let first = args.first, let exe = which(Paths.expand(first), path: path) else {
      return Result(status: 127, stdout: "", stderr: "not found: \(args.first ?? "")")
    }
    var env = repositoryNeutral(base)
    if let path { env["PATH"] = path }
    return capture(exe, Array(args.dropFirst()), env: env, cwd: cwd, timeout: timeout)
  }

  /// Feed stdin without blocking the caller.
  public static func runWithInput(
    _ exe: String, _ args: [String], input: String, cwd: String?, timeout: TimeInterval, env: [String: String]? = nil
  ) -> Result {
    capture(exe, args, env: env ?? repositoryNeutral(), cwd: cwd, timeout: timeout, input: input)
  }

  /// Decoded stdout can't distinguish invalid UTF-8 from a literal U+FFFD.
  package static func runBytes(
    _ args: [String], cwd: String? = nil, timeout: TimeInterval = 30, env: [String: String]? = nil,
    maxStdout: Int? = nil
  ) -> (result: Result, stdout: Data) {
    guard let first = args.first, let exe = which(Paths.expand(first)) else {
      return (Result(status: 127, stdout: "", stderr: "not found: \(args.first ?? "")"), Data())
    }
    return captureBytes(
      exe, Array(args.dropFirst()), env: env ?? repositoryNeutral(), cwd: cwd, timeout: timeout, maxStdout: maxStdout)
  }

  /// Terminate on overflow and flag truncation to bound memory even for monorepo diffs.
  package static func runBounded(
    _ args: [String], cwd: String? = nil, timeout: TimeInterval = 30, maxStdoutBytes: Int
  ) -> Result {
    runBytes(args, cwd: cwd, timeout: timeout, maxStdout: max(0, maxStdoutBytes)).result
  }

  /// On timeout the child is terminated (then killed) and whatever output arrived is returned.
  package static func capture(
    _ exe: String, _ args: [String], env: [String: String]?, cwd: String?,
    timeout: TimeInterval, input: String? = nil
  ) -> Result {
    captureBytes(exe, args, env: env, cwd: cwd, timeout: timeout, input: input).result
  }

  private static func captureBytes(
    _ exe: String, _ args: [String], env: [String: String]?, cwd: String?,
    timeout: TimeInterval, input: String? = nil, maxStdout: Int? = nil
  ) -> (result: Result, stdout: Data) {
    // Drain pipes after each command to avoid exhausting file descriptors during merges.
    autoreleasepool {
      captureProcess(exe, args, env: env, cwd: cwd, timeout: timeout, input: input, maxStdout: maxStdout)
    }
  }

  private static func captureProcess(
    _ exe: String, _ args: [String], env: [String: String]?, cwd: String?,
    timeout: TimeInterval, input: String?, maxStdout: Int?
  ) -> (result: Result, stdout: Data) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    if let env { p.environment = env }
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    let out = Pipe()
    let err = Pipe()
    p.standardOutput = out
    p.standardError = err
    let stdin = input.map { _ in Pipe() }
    if let stdin {
      p.standardInput = stdin
      let fd = stdin.fileHandleForWriting.fileDescriptor
      // Localize EPIPE on early exit and allow cancellation even if descendants inherited stdin.
      let flags = fcntl(fd, F_GETFL)
      guard flags != -1, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1,
        fcntl(fd, F_SETNOSIGPIPE, 1) != -1 else {
        return (Result(status: 126, stdout: "", stderr: String(cString: strerror(errno))), Data())
      }
    } else {
      p.standardInput = FileHandle.nullDevice
    }

    let exited = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in exited.signal() }
    do { try p.run() } catch {
      p.terminationHandler = nil
      return (Result(status: 126, stdout: "", stderr: error.localizedDescription), Data())
    }
    let deadline = DispatchTime.now() + timeout
    let lock = NSLock()
    var outData = Data()
    var errData = Data()
    var truncated = false
    // Descendants can delay EOF indefinitely. A semaphore allows timeout even if the handler is
    // cancelled.
    let drained = DispatchSemaphore(value: 0)
    for (pipe, isOut) in [(out, true), (err, false)] {
      pipe.fileHandleForReading.readabilityHandler = { h in
        let chunk = h.availableData
        if chunk.isEmpty {
          h.readabilityHandler = nil
          drained.signal()
          return
        }
        let overflow = lock.withLock { () -> Bool in
          guard isOut else { errData.append(chunk); return false }
          outData.append(chunk)
          guard let maxStdout, outData.count > maxStdout else { return false }
          outData.removeSubrange(maxStdout...)
          truncated = true
          return true
        }
        if overflow {
          h.readabilityHandler = nil
          drained.signal()
          if p.isRunning { p.terminate() }
        }
      }
    }
    let writer = input.flatMap { text in stdin.map { write(text, to: $0.fileHandleForWriting) } }
    defer { writer?.cancel() }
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
    let drainDeadline = timedOut ? .now() + 0.2 : min(max(deadline, .now() + 0.2), .now() + 2)
    for _ in 0..<2 { _ = drained.wait(timeout: drainDeadline) }
    out.fileHandleForReading.readabilityHandler = nil
    err.fileHandleForReading.readabilityHandler = nil
    lock.lock()
    defer { lock.unlock() }
    var result = Result(
      status: timedOut ? 124 : p.terminationStatus,
      stdout: String(decoding: outData, as: UTF8.self),
      stderr: String(decoding: errData, as: UTF8.self))
    result.truncated = truncated
    result.interrupted = timedOut || p.terminationReason == .uncaughtSignal
    return (result, outData)
  }

  private static func write(_ input: String, to handle: FileHandle) -> DispatchSourceWrite {
    let fd = handle.fileDescriptor
    let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: .global(qos: .utility))
    let data = Data(input.utf8)
    var offset = 0
    source.setEventHandler {
      data.withUnsafeBytes { bytes in
        while offset < bytes.count, !source.isCancelled {
          let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
          if n > 0 {
            offset += n
          } else if n == -1 && errno == EINTR {
            continue
          } else if n == -1 && errno == EAGAIN {
            return  // resume on the next writable event
          } else {
            break
          }
        }
        source.cancel()
      }
    }
    source.setCancelHandler { try? handle.close() }
    source.resume()
    return source
  }

  public static func quote(_ s: String) -> String {
    if !s.isEmpty && s.allSatisfy({ $0.isLetter || $0.isNumber || "-_./:@=+,".contains($0) }) {
      return s
    }
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }
}
