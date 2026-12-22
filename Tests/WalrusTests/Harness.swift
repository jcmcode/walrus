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

/// Git in `dir` with a fixed identity and literal pathspecs, for file names git would glob.
func git(_ dir: URL, _ args: String...) throws {
  let r = Shell.run(["git", "--literal-pathspecs", "-C", dir.path,
    "-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgSign=false"] + args)
  guard r.ok else { throw GitError(r.stderr) }
}

/// A store laid out in `dir` the way the app's is: `state.json` beside `threads/`.
func makeStore(in dir: URL) -> Store {
  Store(stateURL: dir.appendingPathComponent("state.json"), threadsDir: dir.appendingPathComponent("threads"))
}

extension Store {
  /// Saves an index holding only `project` and `threads`.
  func seed(_ project: Project, _ threads: [ThreadInfo]) {
    var index = AppState()
    index.projects = [project]
    index.threads = threads
    save(index)
  }
}

/// Spins the main run loop in 5 ms steps until `done` holds or `timeout` passes.
@discardableResult
func spin(_ timeout: TimeInterval = 5, until done: () -> Bool) -> Bool {
  let deadline = Date().addingTimeInterval(timeout)
  while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
  return done()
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
