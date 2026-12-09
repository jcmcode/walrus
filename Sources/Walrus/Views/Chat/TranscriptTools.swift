import AppKit
import SwiftUI
import WalrusCore

/// Menu commands reach a transcript through here: prompt jumps and find act on the pane
/// the user is in, and each `TranscriptView` keeps its scroll state private.
///
/// A registry instead of model state so that opening a find bar or jumping to a prompt
/// invalidates nothing that observes `AppModel`.
@MainActor
@Observable
final class TranscriptCommands {
  static let shared = TranscriptCommands()

  private struct Weak { weak var controller: TranscriptController? }
  @ObservationIgnored private var controllers: [UUID: Weak] = [:]
  /// Threads whose find bar is open. The menu reads it to hand ⇧⌘G to Find Previous.
  private(set) var finding: Set<UUID> = []

  func register(_ controller: TranscriptController) {
    controllers[controller.thread] = Weak(controller: controller)
  }

  func unregister(_ controller: TranscriptController) {
    guard controllers[controller.thread]?.controller === controller else { return }
    controllers[controller.thread] = nil
    setFinding(false, thread: controller.thread)
  }

  func setFinding(_ on: Bool, thread: UUID) {
    guard finding.contains(thread) != on else { return }
    if on { finding.insert(thread) } else { finding.remove(thread) }
  }

  /// A mounted transcript by thread, for the debug harnesses.
  func controller(for thread: UUID) -> TranscriptController? { controllers[thread]?.controller }

  /// The transcript of the pane the user is in, when the workspace is what's showing.
  func active(_ model: AppModel) -> TranscriptController? {
    guard let id = activeThread(model) else { return nil }
    return controllers[id]?.controller
  }

  func isFinding(_ model: AppModel) -> Bool {
    activeThread(model).map(finding.contains) ?? false
  }

  private func activeThread(_ model: AppModel) -> UUID? {
    guard model.githubProject == nil, model.gitGraphProject == nil, model.kanbanProject == nil,
      model.openRambleID == nil
    else { return nil }
    return model.selectedThread?.id
  }

  /// ⌘F. False when no transcript is in front, so the caller can fall back.
  func find(_ model: AppModel) -> Bool {
    guard let controller = active(model) else { return false }
    controller.openFind()
    return true
  }
}

/// One mounted transcript's scroll state, rows and find state.
@MainActor
final class TranscriptController {
  let thread: UUID
  /// The pane's scroll state owns this controller.
  private weak var scrolling: TranscriptScrolling?
  /// For the layout soak, which outlives neither.
  var scrollState: TranscriptScrolling { scrolling! }
  /// Snapshots open the bar on this query, since nothing can press ⌘F in them.
  static var previewQuery: String?
  let find = TranscriptFind()
  /// Refreshed by the view on each pass; plain storage, so nothing observes it.
  var rows: [TranscriptRow] = []
  private var search: Task<Void, Never>?

  /// Room for the find bar, so a row jumped to isn't hidden under it.
  private static let findBarHeight: CGFloat = 44
  /// Below this a search finishes well inside a frame's worth of typing.
  private static let debounceAbove = 300

  init(thread: UUID, scrolling: TranscriptScrolling) {
    self.thread = thread
    self.scrolling = scrolling
  }

  // MARK: Prompts

  func jumpToPrompt(_ direction: TranscriptNavigation.Direction) {
    let top = scrolling?.topRow(in: rows.map(\.id))
    let target = TranscriptNavigation.prompt(
      direction, isPrompt: rows.map { $0.item.kind == .user }, top: top?.index, aligned: top?.aligned ?? false)
    if let target {
      reveal(target)
    } else if direction == .next {
      scrolling?.jumpToLatest()
    }
  }

  private func reveal(_ index: Int, fraction: Double = 0) {
    guard rows.indices.contains(index) else { return }
    let place = TranscriptNavigation.location(of: index, rowCount: rows.count)
    scrolling?.reveal(
      row: rows[index].id, page: place.page, estimate: place.fraction, fraction: fraction,
      margin: find.open ? Self.findBarHeight : 0)
  }

  // MARK: Find

  func openFind() {
    if !find.open {
      find.open = true
      TranscriptCommands.shared.setFinding(true, thread: thread)
    }
    find.focusRequests += 1
  }

  func closeFind() {
    guard find.open else { return }
    search?.cancel()
    find.open = false
    find.show([], current: nil)
    TranscriptCommands.shared.setFinding(false, thread: thread)
  }

  func step(_ delta: Int) {
    guard find.open else { return openFind() }
    guard let next = TranscriptSearch.step(from: find.current, by: delta, count: find.matches.count) else { return }
    find.show(find.matches, current: next)
    showCurrent()
  }

  /// Search the model off the main thread. `moving` picks a match near the reader and
  /// scrolls to it (a new query); otherwise the current match is kept where it is (the
  /// transcript changed under an open bar).
  func runSearch(moving: Bool) {
    search?.cancel()
    let query = find.query
    guard find.open, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      find.searching = false
      find.show([], current: nil)
      return
    }
    let items = rows.map(\.item)
    let wait = moving ? (items.count > Self.debounceAbove ? 160 : 0) : 400
    find.searching = true
    search = Task { [weak self] in
      if wait > 0 { try? await Task.sleep(for: .milliseconds(wait)) }
      guard !Task.isCancelled else { return }
      let found = await Self.matches(items: items, query: query)
      guard !Task.isCancelled, let self, self.find.open, self.find.query == query else { return }
      self.find.searching = false
      if moving {
        let top = self.scrolling?.topRow(in: self.rows.map(\.id))?.index
        self.find.show(found, current: TranscriptSearch.initial(in: found, from: top))
        self.showCurrent()
      } else {
        let kept = self.find.currentMatch.flatMap { current in found.firstIndex { $0.id == current.id } }
        self.find.show(found, current: kept)
      }
    }
  }

  /// A nonisolated async function runs off the main actor; cancelling the search task
  /// reaches it because it is the same task.
  private nonisolated static func matches(items: [ChatItem], query: String) async -> [TranscriptSearch.Match] {
    TranscriptSearch.matches(items: items, query: query) { Task.isCancelled }
  }

  private func showCurrent() {
    guard let match = find.currentMatch else { return }
    // The search ran on a copy; the row may have moved or gone since.
    guard let index = rows.indices.contains(match.index) && rows[match.index].id == match.id
      ? match.index : rows.firstIndex(where: { $0.id == match.id })
    else { return }
    reveal(index, fraction: match.fraction)
  }
}

/// What the find bar shows, and which rows are marked.
///
/// Rows never read this object's observed properties. Each mounted row holds its own
/// `RowFindMark`, so typing in the bar re-renders the bar and the handful of rows whose
/// mark changed, not the transcript.
@MainActor
@Observable
final class TranscriptFind {
  var open = false
  var query = ""
  var searching = false
  /// Bumped by ⌘F so an already open bar takes the keyboard again.
  var focusRequests = 0
  private(set) var matches: [TranscriptSearch.Match] = []
  private(set) var current: Int?

  @ObservationIgnored private var marks: [String: RowFindMark] = [:]
  @ObservationIgnored private var states: [String: RowFindMark.State] = [:]

  var currentMatch: TranscriptSearch.Match? {
    current.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
  }

  /// A row asks for its mark when it mounts, which may be long after the search ran.
  func mark(for id: String) -> RowFindMark {
    if let mark = marks[id] { return mark }
    let mark = RowFindMark(states[id] ?? .none)
    marks[id] = mark
    return mark
  }

  func show(_ found: [TranscriptSearch.Match], current index: Int?) {
    var next: [String: RowFindMark.State] = [:]
    next.reserveCapacity(found.count)
    for (i, match) in found.enumerated() {
      next[match.id] = i == index ? .current(expand: match.inDetail) : .match
    }
    for id in states.keys where next[id] == nil { marks[id]?.set(.none) }
    for (id, state) in next { marks[id]?.set(state) }
    states = next
    if matches != found { matches = found }
    if current != index { current = index }
  }
}

@MainActor
@Observable
final class RowFindMark {
  enum State: Equatable {
    case none, match
    /// `expand`: the text is in a tool's output, so its collapsed row has to open.
    case current(expand: Bool)
  }
  private(set) var state: State

  init(_ state: State) { self.state = state }

  /// Observation notifies on every write, equal or not.
  func set(_ new: State) { if state != new { state = new } }
}

private struct TranscriptFindKey: EnvironmentKey {
  static let defaultValue: TranscriptFind? = nil
}

extension EnvironmentValues {
  var transcriptFind: TranscriptFind? {
    get { self[TranscriptFindKey.self] }
    set { self[TranscriptFindKey.self] = newValue }
  }
}

extension View {
  /// Tints a transcript row that matches the find query and opens a collapsed tool row
  /// when the current match is inside it. A background, so the row's own body and its
  /// text views are left alone.
  func transcriptFindMark(_ find: TranscriptFind?, row id: String, disclosures: TranscriptDisclosures?) -> some View {
    background { if let find { RowFindTint(mark: find.mark(for: id), id: id, disclosures: disclosures) } }
  }
}

private struct RowFindTint: View {
  let mark: RowFindMark
  let id: String
  let disclosures: TranscriptDisclosures?

  var body: some View {
    let state = mark.state
    let current = state != .none && state != .match
    ZStack(alignment: .leading) {
      if state != .none {
        RoundedRectangle(cornerRadius: Theme.corner(6))
          .fill(Theme.amber.opacity(current ? 0.2 : 0.07))
        if current {
          RoundedRectangle(cornerRadius: 1).fill(Theme.amber).frame(width: 2.5)
        }
      }
    }
    .padding(.horizontal, -10).padding(.vertical, -4)
    .allowsHitTesting(false)
    .onChange(of: state == .current(expand: true), initial: true) { _, expand in
      if expand { disclosures?[id].expanded = true }
    }
  }
}

/// Everything a transcript needs for prompt jumps and find: registers the pane with
/// `TranscriptCommands`, hands rows their find marks and overlays the find bar.
struct TranscriptTools: ViewModifier {
  @Environment(AppModel.self) private var model
  let thread: UUID
  let scrolling: TranscriptScrolling
  let rows: [TranscriptRow]

  func body(content: Content) -> some View {
    // Owned by the pane's scroll state, so it exists on the first pass: rows get their
    // find marks as they mount, not in a second pass after `onAppear`.
    let controller = scrolling.tools(for: thread)
    let _ = (controller.rows = rows)
    content
      .environment(\.transcriptFind, controller.find)
      .overlay(alignment: .topTrailing) {
        if controller.find.open {
          TranscriptFindBar(controller: controller, rowCount: rows.count) {
            controller.closeFind()
            model.focusComposer(thread)
          }
          .padding(.top, 6).padding(.trailing, 12)
          .transition(.opacity)
        }
      }
      .onAppear { TranscriptCommands.shared.register(controller) }
      .onChange(of: thread) { TranscriptCommands.shared.register(scrolling.tools(for: thread)) }
      .onDisappear {
        controller.closeFind()
        TranscriptCommands.shared.unregister(controller)
      }
  }
}

extension TranscriptScrolling {
  /// The pane's controller, replaced if the pane is reused for another thread.
  func tools(for thread: UUID) -> TranscriptController {
    if let tools, tools.thread == thread { return tools }
    if let tools {
      tools.closeFind()
      TranscriptCommands.shared.unregister(tools)
    }
    let made = TranscriptController(thread: thread, scrolling: self)
    if let query = TranscriptController.previewQuery {
      made.find.query = query
      made.find.open = true
    }
    tools = made
    return made
  }
}

struct TranscriptFindBar: View {
  let controller: TranscriptController
  /// New output re-runs the search without moving the reader.
  let rowCount: Int
  let close: () -> Void
  @FocusState private var focused: Bool

  var body: some View {
    @Bindable var find = controller.find
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 10.5))
        .foregroundStyle(Theme.textMuted)
      TextField("Find in transcript", text: $find.query)
        .textFieldStyle(.plain)
        .font(Theme.ui(12))
        .foregroundStyle(Theme.text)
        .focused($focused)
        .onSubmit { controller.step(1) }
        .onKeyPress(.return, phases: .down) { press in
          guard press.modifiers.contains(.shift) else { return .ignored }
          controller.step(-1)
          return .handled
        }
        .onKeyPress(.escape) {
          close()
          return .handled
        }
      Text(Self.status(find))
        .font(Theme.mono(10.5))
        .foregroundStyle(Theme.textMuted)
        .monospacedDigit()
        .fixedSize()
      button("chevron.up", help: "Previous match (⇧⏎)") { controller.step(-1) }
        .disabled(find.matches.isEmpty)
      button("chevron.down", help: "Next match (⏎)") { controller.step(1) }
        .disabled(find.matches.isEmpty)
      button("xmark", help: "Close (⎋)", action: close)
    }
    .padding(.horizontal, 9)
    .frame(width: 330, height: 30)
    .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay(
      RoundedRectangle(cornerRadius: Theme.radius)
        .stroke(focused ? Theme.accent : Theme.borderStrong, lineWidth: focused ? 1.5 : 1)
    )
    .shadow(color: Theme.shadow(0.3), radius: 8, y: 3)
    .onAppear {
      focused = true
      // Reopened with the last query still in the field.
      if !find.query.isEmpty { controller.runSearch(moving: true) }
    }
    .onChange(of: find.focusRequests) { focused = true }
    .onChange(of: find.query) { controller.runSearch(moving: true) }
    .onChange(of: rowCount) { controller.runSearch(moving: false) }
  }

  static func status(_ find: TranscriptFind) -> String {
    if find.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "" }
    if find.matches.isEmpty { return find.searching ? "…" : "No matches" }
    guard let current = find.current else { return "\(find.matches.count) found" }
    return "\(current + 1) of \(find.matches.count)"
  }

  private func button(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundStyle(Theme.textMuted)
        .frame(width: 18, height: 18)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help)
  }
}

// MARK: - Menus

/// Edit menu, after Find.
struct TranscriptFindCommands: View {
  let model: AppModel

  var body: some View {
    // GitHub Issues & PRs owns ⇧⌘G; it gives the key up while a find bar is open.
    let finding = TranscriptCommands.shared.isFinding(model)
    Button("Find Next") { TranscriptCommands.shared.active(model)?.step(1) }
      .keyboardShortcut("g")
    Button("Find Previous") { TranscriptCommands.shared.active(model)?.step(-1) }
      .keyboardShortcut(finding ? KeyboardShortcut("g", modifiers: [.command, .shift]) : nil)
    Button("Filter Threads") {
      model.showMainWindow()
      model.sidebarFilterRequested = true
    }
    .keyboardShortcut("f", modifiers: [.command, .shift])
  }
}

/// Thread menu.
struct TranscriptThreadCommands: View {
  let model: AppModel

  var body: some View {
    let thread = model.selectedThread
    Button("Previous Prompt") { TranscriptCommands.shared.active(model)?.jumpToPrompt(.previous) }
      .keyboardShortcut(.upArrow, modifiers: [.control, .command])
      .disabled(thread == nil)
    Button("Next Prompt") { TranscriptCommands.shared.active(model)?.jumpToPrompt(.next) }
      .keyboardShortcut(.downArrow, modifiers: [.control, .command])
      .disabled(thread == nil)
    Button("Copy Transcript as Markdown") { if let thread { model.copyTranscript(thread) } }
      .disabled(thread == nil)
    Button("Export Transcript…") { if let thread { model.exportTranscript(thread) } }
      .disabled(thread == nil)
  }
}

/// A thread's context menu (sidebar).
struct TranscriptExportMenuItems: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo

  var body: some View {
    Button("Copy Transcript as Markdown") { model.copyTranscript(thread) }
    Button("Export Transcript…") { model.exportTranscript(thread) }
  }
}

extension AppModel {
  /// Command palette entries for the selected thread's transcript.
  func transcriptPaletteItems() -> [PaletteItem] {
    guard let thread = selectedThread else { return [] }
    var out: [PaletteItem] = []
    if TranscriptCommands.shared.active(self) != nil {
      out.append(
        PaletteItem(
          id: "transcript-find", category: "Actions", title: "Find in Transcript",
          subtitle: thread.title, symbol: "magnifyingglass", tint: Theme.accent, shortcut: "⌘F",
          searchText: "search",
          action: { [self] in _ = TranscriptCommands.shared.find(self) }))
    }
    out.append(
      PaletteItem(
        id: "transcript-copy", category: "Actions", title: "Copy Transcript as Markdown",
        subtitle: thread.title, symbol: "doc.on.doc", tint: Theme.accent,
        searchText: "export conversation clipboard",
        action: { [self] in copyTranscript(thread) }))
    out.append(
      PaletteItem(
        id: "transcript-export", category: "Actions", title: "Export Transcript…",
        subtitle: thread.title, symbol: "square.and.arrow.up", tint: Theme.accent,
        searchText: "save markdown conversation file",
        action: { [self] in exportTranscript(thread) }))
    return out
  }
}
