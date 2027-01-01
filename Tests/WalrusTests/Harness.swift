import Foundation
import WalrusCore

/// Minimal test harness (no XCTest needed). Each suite is a function taking `T`.
final class T {
  var failures = 0
  var checks = 0
  let suite: String

  init(_ suite: String) { self.suite = suite }

  func expect(_ cond: @autoclosure () throws -> Bool, _ msg: @autoclosure () -> String = "",
    file: StaticString = #filePath, line: UInt = #line)
  {
    checks += 1
    do {
      if try !cond() { fail("expectation failed \(msg())", file: file, line: line) }
    } catch { fail("threw \(error) \(msg())", file: file, line: line) }
  }

  func eq<V: Equatable>(_ a: @autoclosure () throws -> V, _ b: @autoclosure () throws -> V,
    file: StaticString = #filePath, line: UInt = #line)
  {
    checks += 1
    do {
      let x = try a(), y = try b()
      if x != y { fail("\(x) != \(y)", file: file, line: line) }
    } catch { fail("threw \(error)", file: file, line: line) }
  }

  func expectPrivateFile(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
    eq(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600,
      file: file, line: line)
  }

  /// Hands the error to `check`. A success is a failure described by `unexpected`; only the
  /// checks inside `check` are counted.
  func failure<V, E: Error>(_ result: Result<V, E>, _ unexpected: String,
    file: StaticString = #filePath, line: UInt = #line, _ check: (E) throws -> Void) rethrows
  {
    switch result {
    case .failure(let error): try check(error)
    case .success: fail(unexpected, file: file, line: line)
    }
  }

  func fail(_ msg: String, file: StaticString = #filePath, line: UInt = #line) {
    failures += 1
    let f = URL(fileURLWithPath: "\(file)").lastPathComponent
    print("  ✗ [\(suite)] \(f):\(line): \(msg)")
  }
}

/// Directory with test fixtures (Tests/Fixtures), resolved from this source file.
let fixturesDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
  .deletingLastPathComponent().appendingPathComponent("Fixtures")

/// Runs `body` in a new temporary folder (symlinks resolved, so paths compare equal to git's
/// output) and removes it afterwards.
func withDirectory(_ label: String, _ body: (URL) throws -> Void) throws {
  let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    .appendingPathComponent("walrus-\(label)-\(UUID())")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  try body(dir)
}

/// A file's text, nil when it can't be read.
func fileText(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

/// Writes an executable, making its folder first.
func writeScript(_ path: String, _ text: String) throws {
  try FileManager.default.createDirectory(
    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
  try text.write(toFile: path, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
}

/// `writeScript` for the lines of a `/bin/sh` script.
func shellScript(_ path: String, _ body: String) throws { try writeScript(path, "#!/bin/sh\n" + body + "\n") }

/// Git in `dir` with a fixed identity and literal pathspecs, for file names git would glob.
func git(_ dir: URL, _ args: String...) throws { try git(dir, args) }

func git(_ dir: URL, _ args: [String]) throws {
  let r = Shell.run(["git", "--literal-pathspecs", "-C", dir.path,
    "-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgSign=false"] + args)
  guard r.ok else { throw GitError(r.stderr) }
}

/// A store laid out in `dir` the way the app's is: `state.json` beside `threads/`.
func makeStore(in dir: URL) -> Store {
  Store(stateURL: dir.appendingPathComponent("state.json"), threadsDir: dir.appendingPathComponent("threads"))
}

extension Store {
  /// Puts an index holding only `project` and `threads` on disk.
  func seed(_ project: Project, _ threads: [ThreadInfo]) {
    var index = AppState()
    index.projects = [project]
    index.threads = threads
    save(index)
    flush()
  }
}

/// Spins the main run loop in 5 ms steps until `done` holds or `timeout` passes.
@discardableResult
func spin(_ timeout: TimeInterval = 5, until done: () -> Bool) -> Bool {
  let deadline = Date().addingTimeInterval(timeout)
  while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
  return done()
}

/// Shared in-memory `SubagentHost` double for bridge, browser, worktree and removal suites.
@MainActor
final class FakeSubagentHost: SubagentHost {
  var config: WalrusConfig
  var threads: [ThreadInfo] = []
  var sessions: [UUID: ThreadSession] = [:]
  var projects: [String] = []
  var projectRecords: [Project] = []
  var removed: [WorktreeRemovedNotice] = []
  var setup: (setup: WorktreeSetup, source: String)?
  var notices: [WorktreeSetupNotice] = []
  var coordinator: SubagentCoordinator?
  var onExistingSessionLookup: ((ThreadSession) -> Void)?
  var onNewSession: ((ThreadSession, ThreadInfo) -> Void)?

  init(config: WalrusConfig, coordinator: SubagentCoordinator? = nil, projects: [String] = [],
       setup: (setup: WorktreeSetup, source: String)? = nil) {
    self.config = config
    self.coordinator = coordinator
    self.projects = projects
    self.setup = setup
    coordinator?.host = self
  }

  func threadInfo(for id: UUID) -> ThreadInfo? { threads.first { $0.id == id } }
  func childThreads(of parentID: UUID) -> [ThreadInfo] {
    threads.filter { $0.parentThreadID == parentID }.sorted { $0.created < $1.created }
  }
  func allThreads() -> [ThreadInfo] { threads }
  func projectPaths() -> [String] { projects }
  func subagentProjects() -> [Project] { projectRecords }
  func storeRemoteSubagent(_ thread: ThreadInfo) { threads.append(thread) }
  func noteWorktreeRemoved(_ notice: WorktreeRemovedNotice) { removed.append(notice) }
  func worktreeSetup(forProject id: UUID) -> (setup: WorktreeSetup, source: String)? { setup }
  func reportWorktreeSetup(_ notice: WorktreeSetupNotice) { notices.append(notice) }

  func createSubagentThread(
    parent: ThreadInfo, agent: String, title: String, role: String?, cwd: String,
    branch: String?, isWorktree: Bool, worktreePath: String?, worktreeBaseSHA: String?,
    worktreeBaselineSHA: String?, model: String?, mode: String?, settings: [String: String]?
  ) -> ThreadInfo {
    var child = ThreadInfo(
      projectID: parent.projectID, agent: agent, title: title, cwd: cwd,
      branch: branch, isWorktree: isWorktree, worktreePath: worktreePath,
      worktreeBaseSHA: worktreeBaseSHA, worktreeBaselineSHA: worktreeBaselineSHA,
      parentThreadID: parent.id, subagentDepth: (parent.subagentDepth ?? 0) + 1,
      subagentRole: role)
    child.model = model
    child.mode = mode
    child.settings = settings
    threads.append(child)
    return child
  }

  func sessionForSubagent(_ thread: ThreadInfo) -> ThreadSession {
    if let s = sessions[thread.id] {
      onExistingSessionLookup?(s)
      return s
    }
    guard let spec = config.agent(thread.agent) else {
      preconditionFailure("FakeSubagentHost: unknown agent \(thread.agent)")
    }
    let s = ThreadSession(thread: thread, spec: spec)
    onNewSession?(s, thread)
    sessions[thread.id] = s
    return s
  }

  func existingSession(_ id: UUID) -> ThreadSession? { sessions[id] }
  var saved: [UUID: [ChatItem]] = [:]
  func savedTranscript(_ id: UUID) async -> [ChatItem] { saved[id] ?? [] }

  func shutdownAll() {
    for s in sessions.values { s.terminateNow(grace: 0.5) }
    coordinator?.bridge.stop()
    coordinator?.flushCatalog()
  }
}

/// The sessions a window keeps for the threads a session host delivers to it, one a thread.
@MainActor
final class Mirrors {
  var sessions: [UUID: ThreadSession] = [:]

  /// Answers `client`'s deliveries. `spec` is the agent a new mirror runs, nil to refuse the
  /// thread; `made` sees each mirror once.
  func serve(
    _ client: SessionHostClient, cached: @escaping (ThreadInfo) -> [ChatItem] = { _ in [] },
    spec: @escaping (ThreadInfo) -> AgentSpec?, made: @escaping (ThreadSession) -> Void = { _ in }
  ) {
    client.sessionForDelivery = { [weak client] info in
      if let s = self.sessions[info.id] { return s }
      guard let client, let spec = spec(info) else { return nil }
      let s = client.session(info, spec: spec, cached: cached(info))
      made(s)
      self.sessions[info.id] = s
      return s
    }
  }
}

func runSuites(_ suites: [(String, (T) throws -> Void)]) -> Never {
  let filter = CommandLine.arguments.dropFirst().first
  var failed = 0
  var total = 0
  for (name, body) in suites where filter == nil || name.contains(filter!) {
    let t = T(name)
    do { try body(t) } catch { t.fail("suite threw \(error)") }
    total += t.checks
    failed += t.failures
    print("\(t.failures == 0 ? "✓" : "✗") \(name) (\(t.checks) checks)")
  }
  print(failed == 0 ? "\nAll \(total) checks passed." : "\n\(failed) of \(total) checks FAILED.")
  exit(failed == 0 ? 0 : 1)
}
