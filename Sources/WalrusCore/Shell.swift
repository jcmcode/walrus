import Foundation

/// Running external commands. GUI apps launched from Finder get a minimal PATH,
/// so we capture the user's login-shell PATH once and use it everywhere.
public enum Shell {
  public struct Result: Sendable {
    public var status: Int32
    public var stdout: String
    public var stderr: String
    public var ok: Bool { status == 0 }
    /// Set by `runBounded` when the program was stopped for printing more than the cap; the
    /// status is then the signal's, not the program's own.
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

  /// Compute `environment` on a background thread, so the first main-actor read (a login
  /// shell can take up to 3 s to print its PATH) finds it ready. A static `let` initializes
  /// once under a lock: a read that races the warm-up waits for that one computation
  /// instead of starting a second login shell.
  public static func warmEnvironment() {
    DispatchQueue.global(qos: .utility).async { _ = environment }
  }

  /// The variables Git reads to pick a repository, index or object store itself (the
  /// `git rev-parse --local-env-vars` list without the `GIT_CONFIG*` settings). A Walrus
  /// started from a hook, or by an agent inside one, can inherit them, and they override the
  /// `-C` folder every call names, so a call would read or write another repository.
  package static let repositoryVariables: Set<String> = [
    "GIT_DIR", "GIT_WORK_TREE", "GIT_IMPLICIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_COMMON_DIR", "GIT_NAMESPACE", "GIT_PREFIX",
    "GIT_GRAFT_FILE", "GIT_SHALLOW_FILE", "GIT_NO_REPLACE_OBJECTS", "GIT_REPLACE_REF_BASE",
  ]

  /// Removes `repositoryVariables` from this process. A Walrus started from a Git hook, or by
  /// an agent inside one, inherits them, and no GUI app or session host has a use for them:
  /// they would only point every Git command its agents run at the hook's repository. Call it
  /// first thing at launch, before anything spawns a process.
  public static func dropInheritedRepositoryVariables() {
    for name in repositoryVariables { unsetenv(name) }
  }

  /// `base` without `repositoryVariables`: the default environment of `run`, `runBytes` and
  /// `runWithInput` (Git, `gh`, which runs Git, and the helpers around them). It is defence in
  /// depth: the app and the session host also remove the variables from their own process
  /// at launch (`dropInheritedRepositoryVariables`), and `environment`, which agents and
  /// terminals start from, leaves them out too. A caller that wants one of them (a throwaway
  /// `GIT_INDEX_FILE`) sets it on top of this.
  package static func repositoryNeutral(_ base: [String: String] = environment) -> [String: String] {
    base.filter { !repositoryVariables.contains($0.key) }
  }

  /// `environment` for the Git calls whose output or effect has to have a known shape (the
  /// diffs hunk buttons cut patches from, and `git apply`). Variables Git reads after its
  /// command line would otherwise reshape them: `GIT_DIFF_OPTS=--unified=0` overrides
  /// `--unified=3`, `GIT_EXTERNAL_DIFF` replaces the diff, `GIT_CONFIG_*` adds settings,
  /// and an inherited `GIT_DIR`, `GIT_WORK_TREE` or `GIT_INDEX_FILE` points Git at another
  /// repository or index than the `-C` folder's.
  package static func gitEnvironment(_ base: [String: String] = environment) -> [String: String] {
    let names: Set<String> = [
      "GIT_DIFF_OPTS", "GIT_EXTERNAL_DIFF", "GIT_DIFF_PATH_COUNTER", "GIT_DIFF_PATH_TOTAL",
      "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
      "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE",
    ]
    return base.filter { key, _ in
      !names.contains(key) && !repositoryVariables.contains(key) && !key.hasPrefix("GIT_CONFIG_KEY_") && !key.hasPrefix("GIT_CONFIG_VALUE_")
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

  /// `base` is the environment before `repositoryNeutral`; tests pass one that carries `GIT_DIR`.
  package static func run(
    _ args: [String], cwd: String? = nil, timeout: TimeInterval, path: String?,
    base: [String: String] = environment
  ) -> Result {
    guard let first = args.first, let exe = which(Paths.expand(first), path: path) else {
      return Result(status: 127, stdout: "", stderr: "not found: \(args.first ?? "")")
    }
    var env = repositoryNeutral(base)
    if let path { env["PATH"] = path }
    return capture(exe, Array(args.dropFirst()), env: env, cwd: cwd, timeout: timeout)
  }

  /// Feed a CLI its prompt or Git its index entries without blocking the caller on stdin.
  public static func runWithInput(
    _ exe: String, _ args: [String], input: String, cwd: String?, timeout: TimeInterval
  ) -> Result {
    capture(exe, args, env: repositoryNeutral(), cwd: cwd, timeout: timeout, input: input)
  }

  /// `runWithInput` with an environment of the caller's choosing (`gitEnvironment`).
  package static func runWithInput(
    _ exe: String, _ args: [String], input: String, cwd: String?, timeout: TimeInterval, env: [String: String]
  ) -> Result {
    capture(exe, args, env: env, cwd: cwd, timeout: timeout, input: input)
  }

  /// `run`, with stdout as the bytes the program wrote. `Result.stdout` is decoded with
  /// replacement characters, so it can't tell a file that isn't UTF-8 from one that really
  /// contains U+FFFD.
  package static func runBytes(
    _ args: [String], cwd: String? = nil, timeout: TimeInterval = 30, env: [String: String]? = nil
  ) -> (result: Result, stdout: Data) {
    guard let first = args.first, let exe = which(Paths.expand(first)) else {
      return (Result(status: 127, stdout: "", stderr: "not found: \(args.first ?? "")"), Data())
    }
    return captureBytes(exe, Array(args.dropFirst()), env: env ?? repositoryNeutral(), cwd: cwd, timeout: timeout)
  }

  /// `run` that keeps at most `maxStdoutBytes` of stdout: past that the program is terminated,
  /// so a huge output (a monorepo's whole `git diff`) is never held in memory just to be cut.
  /// `Result.truncated` says it happened.
  package static func runBounded(
    _ args: [String], cwd: String? = nil, timeout: TimeInterval = 30, maxStdoutBytes: Int
  ) -> Result {
    guard let first = args.first, let exe = which(Paths.expand(first)) else {
      return Result(status: 127, stdout: "", stderr: "not found: \(args.first ?? "")")
    }
    return autoreleasepool {
      captureProcess(
        exe, Array(args.dropFirst()), env: repositoryNeutral(), cwd: cwd, timeout: timeout, input: nil,
        maxStdout: max(0, maxStdoutBytes)).result
    }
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
    timeout: TimeInterval, input: String? = nil
  ) -> (result: Result, stdout: Data) {
    // A merge can run many Git commands in a single task. Drain Foundation's pipes
    // after each capture so later commands can still open their own descriptors.
    autoreleasepool {
      captureProcess(exe, args, env: env, cwd: cwd, timeout: timeout, input: input)
    }
  }

  private static func captureProcess(
    _ exe: String, _ args: [String], env: [String: String]?, cwd: String?,
    timeout: TimeInterval, input: String?, maxStdout: Int? = nil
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
      // A tool may exit before consuming its prompt. Keep EPIPE local to this writer,
      // and let cancellation close it even if a descendant inherited the reading end.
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
    // EOF may never come when a grandchild inherits a writer. A semaphore can time out
    // without leaving a group permanently entered by a cancelled readability handler.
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
