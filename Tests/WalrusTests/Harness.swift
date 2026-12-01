import Foundation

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
