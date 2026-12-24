import AppKit
import SwiftUI
import WalrusCore

/// How long the code map keeps the main thread busy: idle, with the pointer moving over the
/// boxes, and going into each kind of level (part of `WALRUS_SNAPSHOT_ONLY=CodeMap`; prints
/// `code map soak: ok`). `WALRUS_CODEMAP_SOAK=/some/repo` measures that checkout, and `5000`
/// makes a repository of so many files.
@MainActor
enum CodeMapSoak {
  /// Going somewhere may take this much of the main thread, in seconds of CPU (debug build).
  private static let move = 1.0

  static func run(cwd: String) {
    let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("walrus-map-soak-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    var folder = cwd
    if let asked = ProcessInfo.processInfo.environment["WALRUS_CODEMAP_SOAK"] {
      folder = Int(asked).map { made(files: $0, in: tmp.appendingPathComponent("big")) } ?? asked
    }
    let project = Project(name: "soak", path: folder)
    let m = Snapshots.scratchModel(in: tmp)
    m.projects = [project]
    let size = NSSize(width: 1380, height: 860)
    // On screen, or SwiftUI skips the passes a busy view would make. Never seen or clicked.
    let window = LayoutSoakSnapshots.soakWindow(size: size, styleMask: [.borderless])
    let host = NSHostingView(rootView: RootView(git: ChromeGitMonitor()).environment(m).environment(\.colorScheme, Theme.isLight ? .light : .dark))
    host.frame = NSRect(origin: .zero, size: size)
    window.contentView = host
    window.orderFrontRegardless()
    defer {
      window.contentView = nil
      window.close()
    }
    Snapshots.spin(0.5)

    var failures: [String] = []
    var lines: [String] = []
    func note(_ what: String, _ busy: Double, most: Double) {
      lines.append(String(format: "  %@: %.0f ms", what, busy * 1000))
      if busy > most { failures.append(String(format: "%@ took %.0f ms of the main thread", what, busy * 1000)) }
    }
    let begun = Date()
    note("reading, on the main thread", cpu {
      m.openCodeMap(project)
      Snapshots.wait(upTo: 300, step: 0.02) { m.codeMap?.loading == false }
    }, most: 2 * move)
    guard let model = m.codeMap, let map = model.map else { return Snapshots.record("code map soak: nothing read") }
    let took = Date().timeIntervalSince(begun)

    // Every kind of level, by its fullest: the project, a folder, a file, a part, a function.
    func go(_ what: String, _ place: CodeMapPlace?) {
      guard let place else { return }
      note(what, cpu {
        model.go(to: place)
        Snapshots.wait(upTo: 60, step: 0.02) { model.trail.last == place }
        Snapshots.spin(0.3)
      }, most: move)
    }
    func biggest(_ pick: (CodeMapScope.Node) -> Bool) -> CodeMapPlace? { model.scope.nodes.filter { $0.side == .inside && pick($0) }.max { $0.size < $1.size }?.place }
    go("the biggest folder", biggest { $0.kind == nil })
    let file = map.files.indices.filter { !map.files[$0].isTest }.max { map.files[$0].symbols.count < map.files[$1].symbols.count }
    go("the biggest file", file.map { map.place(ofFile: $0) })
    hover("a file")
    go("its biggest part", biggest { if case .part = $0.place { true } else { false } })
    let longest = map.symbols.indices.filter { map.symbols[$0].kind == .function }.max { map.symbols[$0].endLine - map.symbols[$0].line < map.symbols[$1].endLine - map.symbols[$1].line }
    go("the longest function", longest.map { map.place(of: $0) })
    idle("a function")
    note("searching", cpu {
      model.query = "set"
      Snapshots.spin(0.6)
    }, most: move)
    model.query = ""
    go("back to the project", .root)
    hover("the project")
    idle("the project")

    func idle(_ what: String) {
      Snapshots.spin(1)
      let share = cpu { Snapshots.spin(2) } / 2
      lines.append(String(format: "  idle on %@: %.1f%%", what, share * 100))
      if share > LayoutSoakSnapshots.idleBudget { failures.append(String(format: "idle on %@ keeps the main thread %.0f%% busy", what, share * 100)) }
    }
    /// Each box in turn lit, as the pointer lights them on its way across.
    func hover(_ what: String) {
      let boxes = model.scope.nodes.map(\.id)
      let busy = cpu {
        for n in 0..<100 {
          model.hovered = boxes[n % boxes.count]
          Snapshots.spin(0.016)
        }
        model.hovered = nil
      }
      lines.append(String(format: "  pointer over %@ (%d boxes): %.1f ms a box", what, boxes.count, busy * 10))
      if busy / 100 > 0.015 { failures.append(String(format: "hovering over %@ takes %.0f ms a box", what, busy * 10)) }
    }

    print("code map soak: \(map.files.count) files, \(map.symbols.count) symbols, \(map.links.count) links, read in \(Int(took * 1000)) ms")
    lines.forEach { print($0) }
    if failures.isEmpty { return print("code map soak: ok") }
    for f in failures {
      print("FAIL code map soak: \(f)")
      Snapshots.record("code map soak: \(f)")
    }
  }

  /// Seconds the main thread ran, which other work on the Mac doesn't change much.
  private static func cpu(_ body: () -> Void) -> Double {
    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    body()
    return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
  }

  private static func made(files: Int, in folder: URL) -> String {
    for n in 0..<files {
      let url = folder.appendingPathComponent("src/area\(n % 40)/part\(n % 7)/file\(n).ts")
      if n < 280 { try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
      var text = ""
      for k in 1...4 {
        let to = (n * 7 + k * 131) % files
        text += "import { f\(to)x\(k) } from '../../area\(to % 40)/part\(to % 7)/file\(to)'\n"
      }
      for k in 0..<10 { text += "export function f\(n)x\(k)(a: number) {\n  return f\(n)x\((k + 1) % 10)(a)\(k > 0 && k < 5 ? " + f\((n * 7 + k * 131) % files)x\(k)(a)" : "")\n}\n" }
      try? Data(text.utf8).write(to: url)
    }
    return folder.path
  }
}
