import AppKit
import Observation
import SwiftUI
import WalrusCore

/// State for the code map; retained by `AppModel` across close so jumping to the editor preserves position.
@MainActor
@Observable
final class CodeMapModel {
  let cwd: String
  private(set) var map: CodeMap?
  private(set) var outline = CodeMapOutline()
  /// Timestamp of the last read, used to detect stale files.
  @ObservationIgnored private var readAt = Date.distantFuture
  private(set) var loading = false
  private(set) var place = CodeMapPlace.root
  /// Atomic screen snapshot so scope, layout, and trail always match.
  private(set) var shown = Shown()
  /// Incremented on every `shown` replacement to invalidate stale node IDs.
  private(set) var revision = 0
  /// Incremented on user navigation to reclaim focus (refreshes don't).
  private(set) var moves = 0
  private(set) var history: [CodeMapPlace] = []
  var selected: Int?
  /// Incremented on keyboard/up navigation to trigger scroll-to-node (pointer clicks only set `selected`).
  private(set) var reveals = 0
  private(set) var revealed: Int?
  var hovered: Int?
  var tests = false { didSet { if tests != oldValue { arrange() } } }
  private(set) var showsAll = false
  var query = "" { didSet { if query != oldValue { search() } } }
  private(set) var matches: [CodeMap.Match] = []
  var match = 0
  /// User zoom override; nil fits the viewport.
  var zoom: CGFloat?
  /// Fit-to-viewport scale computed by the canvas.
  var fit: CGFloat = 1

  var scope: CodeMapScope { shown.scope }
  var layout: CodeMapLayout { shown.layout }
  var trail: [CodeMapPlace] { shown.trail }

  @ObservationIgnored private var reading: Task<Void, Never>?
  @ObservationIgnored private var arranging: Task<Void, Never>?
  @ObservationIgnored private var searching: Task<Void, Never>?

  struct Shown: Sendable {
    var scope = CodeMapScope()
    var layout = CodeMapLayout(CodeMapScope())
    var focus: CodeMapFocus?
    var trail: [CodeMapPlace] = [.root]
    var summary = CodeMap.Summary()
    var source: [String] = []
    /// True if the file was modified after `readAt`.
    var isStale = false

    init() {}

    init(_ map: CodeMap, _ outline: CodeMapOutline, _ place: CodeMapPlace, cwd: String, readAt: Date, tests: Bool, all: Bool) {
      trail = map.trail(to: place, outline, tests: tests)
      if let n = map.symbol(at: place) {
        focus = CodeMapFocus(map, n, tests: tests)
        let symbol = map.symbols[n]
        let path = map.files[symbol.file].path
        source = Self.lines(path, cwd: cwd, from: symbol.line, to: symbol.endLine)
        let written = try? FileManager.default.attributesOfItem(atPath: cwd + "/" + path)[.modificationDate] as? Date
        isStale = written.map { $0 > readAt } ?? true
      } else {
        scope = map.scope(place, outline, tests: tests, all: all)
        layout = CodeMapLayout(scope)
        summary = map.summary(place, outline, tests: tests)
      }
    }

    /// Split at the byte: to Swift, a Windows line ending is one character and not a newline.
    static func lines(_ path: String, cwd: String, from: Int, to: Int) -> [String] {
      guard let data = CodeMap.contents(path, in: cwd) else { return [] }
      let last = min(to, from + CodeMapModel.mostSource - 1)
      return data.split(separator: 10, maxSplits: last, omittingEmptySubsequences: false).prefix(last).dropFirst(from - 1)
        .map { String(decoding: $0.last == 13 ? $0.dropLast() : $0, as: UTF8.self) }
    }
  }

  nonisolated static let mostSource = 400
  /// Link count threshold above which layout runs off the main thread.
  var mostAtOnce = 200_000

  init(cwd: String) { self.cwd = cwd }

  /// For snapshots: only the source of a function in focus is read from disk.
  init(cwd: String, map: CodeMap, at place: CodeMapPlace = .root) {
    self.cwd = cwd
    self.map = map
    self.place = place
    outline = Self.outline(map, cwd: cwd)
    shown = Shown(map, outline, place, cwd: cwd, readAt: readAt, tests: false, all: false)
  }

  private nonisolated static func outline(_ map: CodeMap, cwd: String) -> CodeMapOutline {
    CodeMapOutline(map) { path in CodeMap.contents(path, in: cwd).map { String(decoding: $0, as: UTF8.self) } }
  }

  /// Cross-thread cancellation flag polled during parallel checkout reads.
  private final class Stop: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    var isSet: Bool { lock.withLock { stopped } }
    func set() { lock.withLock { stopped = true } }
  }

  func refresh() {
    reading?.cancel()
    loading = true
    let cwd = cwd, stop = Stop(), begun = Date()
    reading = Task { [weak self] in
      let read = await withTaskCancellationHandler {
        await Task.detached(priority: .userInitiated) { CodeMap.read(cwd: cwd) { stop.isSet }.map { ($0, Self.outline($0, cwd: cwd)) } }.value
      } onCancel: {
        stop.set()
      }
      guard let self, let (map, outline) = read, !Task.isCancelled else { return }
      var place = place
      if !map.has(place, outline) { place = trail.last { map.has($0, outline) } ?? .root }
      let tests = tests, all = showsAll, target = place
      let shown = await Task.detached(priority: .userInitiated) { Shown(map, outline, target, cwd: cwd, readAt: begun, tests: tests, all: all) }.value
      guard !Task.isCancelled else { return }
      loading = false
      let moved = self.map != nil && (self.tests != tests || self.showsAll != all || (self.place != target && map.has(self.place, outline)))
      self.map = map
      self.outline = outline
      readAt = begun
      history.removeAll { !map.has($0, outline) }
      if !query.isEmpty { search() }
      // Re-arrange if the user navigated or toggled filters while reading.
      if moved { return arrange() }
      self.place = target
      show(shown)
    }
  }

  func cancel() {
    reading?.cancel()
    searching?.cancel()
    loading = false
  }

  func go(to place: CodeMapPlace) {
    guard place != self.place, map?.has(place, outline) == true else { return }
    history.append(self.place)
    move(to: place)
  }

  func back() {
    guard let last = history.popLast() else { return }
    move(to: last, selecting: place)
  }

  /// Navigates up one level, selecting the exited node.
  func up() {
    guard let map, place != .root else { return }
    // Recompute trail if `shown` is still from the previous place during an async arrange.
    let from = place, trail = trail.last == place ? trail : map.trail(to: place, outline, tests: tests)
    history.append(from)
    move(to: trail.count > 1 ? trail[trail.count - 2] : .root, selecting: from)
  }

  func toggleAll() {
    showsAll.toggle()
    arrange()
  }

  private func move(to place: CodeMapPlace, selecting: CodeMapPlace? = nil) {
    self.place = place
    showsAll = false
    query = ""
    zoom = nil
    selected = nil
    moves += 1
    arrange(selecting: selecting)
  }

  private func arrange(selecting: CodeMapPlace? = nil) {
    arranging?.cancel()
    guard let map else { return }
    guard map.links.count > mostAtOnce else {
      return arrived(Shown(map, outline, place, cwd: cwd, readAt: readAt, tests: tests, all: showsAll), selecting: selecting)
    }
    let place = place, cwd = cwd, tests = tests, all = showsAll, outline = outline, readAt = readAt
    arranging = Task { [weak self] in
      let shown = await Task.detached(priority: .userInitiated) { Shown(map, outline, place, cwd: cwd, readAt: readAt, tests: tests, all: all) }.value
      guard !Task.isCancelled else { return }
      self?.arrived(shown, selecting: selecting)
    }
  }

  /// Displays `new`, clearing source and triggering a refresh if the file changed on disk.
  private func arrived(_ new: Shown, selecting: CodeMapPlace?) {
    var new = new
    if new.isStale {
      new.source = []
      if !loading { refresh() }
    }
    show(new, selecting: selecting)
  }

  private func show(_ new: Shown, selecting: CodeMapPlace? = nil) {
    // Preserve selection across re-indexed node IDs.
    let kept = selectedNode
    shown = new
    revision += 1
    revealed = nil
    if let selecting {
      selected = scope.nodes.first { $0.side == .inside && $0.place == selecting }?.id
      reveal()
    } else {
      selected = kept.flatMap { kept in scope.nodes.first { $0.place == kept.place && $0.side == kept.side }?.id }
    }
  }

  var selectedNode: CodeMapScope.Node? { selected.flatMap { scope.nodes.indices.contains($0) ? scope.nodes[$0] : nil } }

  private func search() {
    searching?.cancel()
    match = 0
    guard let map, !query.isEmpty else {
      matches = []
      return
    }
    guard map.symbols.count > mostAtOnce / 4 else {
      matches = map.matches(query)
      return
    }
    let query = query
    searching = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 80_000_000)
      guard !Task.isCancelled else { return }
      let found = await Task.detached(priority: .userInitiated) { map.matches(query) }.value
      if !Task.isCancelled { self?.matches = found }
    }
  }

  func openMatch() {
    guard matches.indices.contains(match) else { return }
    let place = matches[match].place
    query = ""
    if place == self.place { moves += 1 } else { go(to: place) }
  }

  // MARK: The map

  func neighbors(of node: Int) -> Set<Int> {
    var out: Set<Int> = [node]
    for edge in scope.edges {
      if edge.from == node { out.insert(edge.to) }
      if edge.to == node { out.insert(edge.from) }
    }
    return out
  }

  private func reveal() {
    revealed = selected
    reveals += 1
  }

  func move(_ direction: MoveCommandDirection) {
    defer { reveal() }
    let spots = layout.spots
    guard let from = selected.flatMap({ spots[$0] }) else {
      selected = spots.min { ($0.value.column, $0.value.row) < ($1.value.column, $1.value.row) }?.key
      return
    }
    func cost(_ s: CodeMapLayout.Spot) -> Double? {
      let columns = Double(s.column - from.column), rows: Double = s.row - from.row
      switch direction {
      case .left: return columns < 0 ? -columns * 100 + abs(rows) : nil
      case .right: return columns > 0 ? columns * 100 + abs(rows) : nil
      case .up: return columns == 0 && rows < 0 ? -rows : nil
      case .down: return columns == 0 && rows > 0 ? rows : nil
      @unknown default: return nil
      }
    }
    if let next = spots.compactMap({ spot in cost(spot.value).map { (spot.key, $0) } }).min(by: { $0.1 < $1.1 }) { selected = next.0 }
  }
}

extension AppModel {
  /// Shares the branch graph screen (`graphShowsCode`), so closing either closes both.
  func openCodeMap(_ project: Project, cwd: String? = nil) {
    if refusesRemote(project.isRemote) { return }
    openGitGraph(project, cwd: cwd)
    graphShowsCode = true
    let folder = gitGraphCWD ?? project.path
    if codeMap?.cwd != folder { codeMap = CodeMapModel(cwd: folder) }
    codeMap?.refresh()
  }

  func toggleCodeMap(_ project: Project?, cwd: String? = nil) {
    if codeMapShown { closeGitGraph() } else if let project { openCodeMap(project, cwd: cwd) }
  }

  var codeMapShown: Bool { gitGraphProject != nil && graphShowsCode }
  var branchGraphShown: Bool { gitGraphProject != nil && !graphShowsCode }
}
