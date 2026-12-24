import AppKit
import SwiftUI
import WalrusCore

/// Menu commands reach a transcript through here: prompt jumps and find act on the pane
/// the user is in, and each `TranscriptView` keeps its scroll state private.
///
/// A registry instead of model state so that opening a find bar or jumping to a prompt
/// invalidates nothing that observes `AppModel`.
@MainActor
final class TranscriptCommands {
  static let shared = TranscriptCommands()

  private struct Weak { weak var controller: TranscriptController? }
  /// A list per thread: a subagent can be on screen twice, docked as a pane and open in
  /// the viewer sheet, and closing one must leave the other reachable.
  private var controllers: [UUID: [Weak]] = [:]

  /// A message to show in a chat that isn't on screen yet; its transcript picks it up.
  private var request: (thread: UUID, item: String, query: String, made: TimeInterval)?
  /// Long enough to read the largest transcript from disk, short enough that a chat which
  /// never came up (it is in its Terminal UI) doesn't open its find bar much later.
  private static let requestLife: TimeInterval = 15

  /// The chats that must leave the keyboard alone while a message is being opened: its own, and
  /// the one a subagent's sheet comes up over. Until the find field has it, Return would
  /// otherwise go to a composer and send what was left there.
  ///
  /// It is only against what opening the message itself sets off (the pane it selects, the
  /// composers that appear). Whatever the user does next ends it.
  private var claim: (chats: Set<UUID>, made: TimeInterval)?
  private var opening = false

  /// Runs `body`, whose selections and focus requests are the message's and not the user's.
  func opening(_ body: () -> Void) {
    opening = true
    body()
    opening = false
  }

  /// The user selected a chat, clicked a composer or a pane, closed the sheet or left the
  /// Terminal UI. `thread` is the chat they went to, if they did: a message still waiting to
  /// be shown in another one is forgotten.
  func userActed(goingTo thread: UUID? = nil) {
    guard !opening else { return }
    guard let claim else { return }
    if let thread, !claim.chats.contains(thread) { request = nil }
    self.claim = nil
    // A bar on its way up shows the match, but no longer takes the keyboard.
    for chat in claim.chats {
      for entry in controllers[chat] ?? [] { entry.controller?.find.takesKeyboard = false }
    }
  }

  func claimsKeyboard(_ thread: UUID) -> Bool {
    guard let claim, claim.chats.contains(thread) else { return false }
    return ProcessInfo.processInfo.systemUptime - claim.made < Self.requestLife
  }

  /// The find field of `thread` has the keyboard, or has closed.
  func releaseKeyboard(_ thread: UUID) {
    if claim?.chats.contains(thread) == true { claim = nil }
  }

  func register(_ controller: TranscriptController) {
    controllers[controller.thread] = others(than: controller) + [Weak(controller: controller)]
    guard let request, request.thread == controller.thread else { return }
    self.request = nil
    guard ProcessInfo.processInfo.systemUptime - request.made < Self.requestLife else { return }
    controller.show(request.item, query: request.query, focused: claimsKeyboard(request.thread))
  }

  /// Open the find bar on `query` at the message `item`: now if the chat is `mounted`, else
  /// when its transcript appears. `root` is the chat whose pane it is in or comes up over.
  func show(_ item: String, query: String, in thread: UUID, over root: UUID, mounted: Bool) {
    request = nil
    claim = ([thread, root], ProcessInfo.processInfo.systemUptime)
    if mounted, let controller = controller(for: thread) { return controller.show(item, query: query, focused: true) }
    request = (thread, item, query, ProcessInfo.processInfo.systemUptime)
  }

  func unregister(_ controller: TranscriptController) {
    let rest = others(than: controller)
    controllers[controller.thread] = rest.isEmpty ? nil : rest
  }

  private func others(than controller: TranscriptController) -> [Weak] {
    (controllers[controller.thread] ?? []).filter { $0.controller != nil && $0.controller !== controller }
  }

  /// A mounted transcript by thread, for the debug harnesses.
  func controller(for thread: UUID) -> TranscriptController? {
    controllers[thread]?.last(where: { $0.controller != nil })?.controller
  }

  /// The transcript the keyboard is in. Nil unless it is in the key window, so a command
  /// never acts on a transcript behind a sheet or in a window the user has left: in the
  /// main window that is the selected thread's pane, in a sheet (the subagent viewer) the
  /// one transcript it shows. Nor while the command palette covers the main window: the
  /// keyboard is in the palette then. `underPalette` is for the palette's own entries,
  /// which act on the transcript beneath it once it has closed.
  func active(_ model: AppModel, underPalette: Bool = false) -> TranscriptController? {
    guard let key = NSApp.keyWindow, key.attachedSheet == nil else { return nil }
    let mounted = controllers.values.joined().compactMap(\.controller).filter { $0.window === key }
    if key.sheetParent != nil { return mounted.count == 1 ? mounted[0] : nil }
    guard underPalette || !model.showPalette, let id = activeThread(model) else { return nil }
    return mounted.first { $0.thread == id }
  }

  /// The thread whose transcript is in view for the active pane: the selected chat, or the
  /// chat owning the focused companion pane (a ⌘T terminal or browser shown beside it),
  /// unless hidden behind a zoomed pane or the markdown panel (`WorkspaceLayout.watchedPane`).
  func activeThread(_ model: AppModel) -> UUID? {
    guard model.githubProject == nil, model.gitGraphProject == nil,
      model.openRambleID == nil, !model.showingNewChat
    else { return nil }
    return model.watchedPane
      .flatMap { model.threadInfo(for: $0)?.id }
  }

  /// ⌘F. A note's own finder comes first, then the transcript in front; otherwise the
  /// main window comes forward and its transcript or, with none showing, the sidebar's
  /// filter takes it. Under a sheet that has no transcript of its own, or while the
  /// command palette is open, nothing does.
  func find(_ model: AppModel) {
    if model.showPalette, NSApp.keyWindow === model.mainWindow { return }
    if Self.noteFinder(.showFindInterface) { return }
    if let controller = active(model) { return controller.openFind() }
    guard !model.showPalette, NSApp.keyWindow?.sheetParent == nil, model.mainWindow?.attachedSheet == nil
    else { return }
    model.showMainWindow()
    if let controller = active(model) {
      controller.openFind()
    } else {
      model.sidebarFilterRequested = true
    }
  }

  /// ⌘G and Find Previous. With no bar open yet, the transcript opens one.
  func step(_ delta: Int, _ model: AppModel) {
    if Self.noteFinder(delta < 0 ? .previousMatch : .nextMatch) { return }
    active(model)?.step(delta)
  }

  /// ⇧⌘G belongs to GitHub Issues & PRs and is Find Previous while a find bar is open.
  /// The menu item keeps the key and asks here when it is pressed; re-keying two menu
  /// items as bars open and close would depend on the menu being rebuilt in time. Only
  /// the ⇧⌘G key press itself is a find step: choosing the menu item with the mouse, or
  /// with Return while it is highlighted, always means GitHub.
  func stepBackIfFinding(_ model: AppModel) -> Bool {
    guard let event = NSApp.currentEvent, Self.isFindPreviousKey(event) else { return false }
    if Self.noteEditor(findBarOnly: true) != nil { return Self.noteFinder(.previousMatch) }
    guard let controller = active(model), controller.find.open else { return false }
    controller.step(-1)
    return true
  }

  static func isFindPreviousKey(_ event: NSEvent) -> Bool {
    event.type == .keyDown && event.charactersIgnoringModifiers?.lowercased() == "g"
      && event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift]
  }

  /// ⎋ in a zoomed pane closes its find bar before the pane unzooms.
  func closeFindOnEscape(_ model: AppModel) -> Bool {
    guard let controller = active(model), controller.find.open else { return false }
    controller.closeFind()
    model.focusComposer(controller.thread)
    return true
  }

  /// A note or scratch editor in the key window has the keyboard, in its text or in the
  /// find bar AppKit put above it (whose field is then the first responder).
  private static func noteEditor(findBarOnly: Bool = false) -> ScratchTextView? {
    let responder = NSApp.keyWindow?.firstResponder
    if let editor = responder as? ScratchTextView {
      return !findBarOnly || editor.enclosingScrollView?.isFindBarVisible == true ? editor : nil
    }
    var view = (responder as? NSView)?.superview
    while let current = view {
      if let scroll = current as? NSScrollView, scroll.isFindBarVisible {
        return scroll.documentView as? ScratchTextView
      }
      view = current.superview
    }
    return nil
  }

  private static func noteFinder(_ action: NSTextFinder.Action) -> Bool {
    guard let editor = noteEditor() else { return false }
    let item = NSMenuItem()
    item.tag = action.rawValue
    editor.performTextFinderAction(item)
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
  /// The scheduled search hasn't read the rows yet, so it will see a change made now.
  private var waiting = false
  /// A new query's search hasn't shown its match yet. A re-run before it does (output
  /// arrived meanwhile) still has to pick a match and go to it.
  private var pendingMove = false
  /// The message the search for `query` should stop at, instead of the one nearest the reader.
  private var target: (item: String, query: String)?
  private var watch = 0

  /// Room for the find bar, so a row jumped to isn't hidden under it.
  private static let findBarHeight: CGFloat = 44
  /// Below this a search finishes well inside a frame's worth of typing.
  private static let debounceAbove = 300

  init(thread: UUID, scrolling: TranscriptScrolling) {
    self.thread = thread
    self.scrolling = scrolling
  }

  // MARK: Prompts

  /// The window the pane is in.
  var window: NSWindow? { scrolling?.window }

  /// The row the reader is on. Under an open find bar that is the row below the bar,
  /// which is where `reveal` puts one.
  func topRow() -> (index: Int, aligned: Bool)? {
    scrolling?.topRow(in: rows.map(\.id), margin: find.open ? Self.findBarHeight : 0)
  }

  func jumpToPrompt(_ direction: TranscriptNavigation.Direction) {
    let top = topRow()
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

  func openFind(focused: Bool = true) {
    find.takesKeyboard = focused
    if !find.open { find.open = true }
    if focused { find.focusRequests += 1 }
  }

  /// Open the bar on `query` with the message `item` as its current match. Not `focused` when
  /// the user has put the keyboard elsewhere since they picked it.
  func show(_ item: String, query: String, focused: Bool) {
    // The bar searches when it opens and when its query changes. A second search would have
    // no target left and could settle on another match.
    let searches = !find.open || find.query != query
    target = (item, query)
    find.query = query
    openFind(focused: focused)
    if !searches { runSearch(moving: true) }
  }

  func closeFind() {
    target = nil
    guard find.open else { return }
    TranscriptCommands.shared.releaseKeyboard(thread)
    stopSearch()
    find.open = false
    find.searching = false
    find.show([], current: nil)
  }

  private func stopSearch() {
    search?.cancel()
    search = nil
    waiting = false
    pendingMove = false
    watch += 1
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
    let moving = moving || pendingMove
    stopSearch()
    let query = find.query
    guard find.open, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      find.searching = false
      find.show([], current: nil)
      return
    }
    let wait = moving ? (rows.count > Self.debounceAbove ? 160 : 0) : 400
    find.searching = true
    pendingMove = moving
    waiting = true
    search = Task { [weak self] in
      if wait > 0 { try? await Task.sleep(for: .milliseconds(wait)) }
      guard !Task.isCancelled, let self else { return }
      // Read after the wait, so everything that arrived during it is searched.
      self.waiting = false
      let items = self.rows.map(\.item)
      // Watched from the moment the copy is taken: text streamed into the last row while
      // the match runs starts another search instead of being missed.
      self.watchLastRow()
      let found = await Self.matches(items: items, query: query)
      guard !Task.isCancelled, self.find.open, self.find.query == query else { return }
      self.find.searching = false
      self.pendingMove = false
      if moving {
        let aim = self.target.flatMap { target in
          target.query == query ? found.firstIndex { $0.id == target.item } : nil
        }
        self.target = nil
        self.find.show(found, current: aim ?? TranscriptSearch.initial(in: found, from: self.topRow()?.index))
        self.showCurrent()
      } else {
        let kept = self.find.currentMatch.flatMap { current in found.firstIndex { $0.id == current.id } }
        self.find.show(found, current: kept)
      }
    }
  }

  /// The transcript changed under the open bar: search again without moving the reader.
  /// A search still waiting to start is left alone, since it reads the rows when it
  /// does; restarting its wait on every change would put it off for a whole busy turn.
  func refresh() {
    guard find.open, !waiting else { return }
    runSearch(moving: false)
  }

  /// Text streams into the last row without the row count changing. Observation reports
  /// the first change only, so a reply costs one callback per search, not one per token;
  /// the watch is set again when the next search copies the rows.
  private func watchLastRow() {
    watch += 1
    guard find.open, let last = rows.last else { return }
    let token = watch
    withObservationTracking {
      _ = last.item
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self, self.watch == token else { return }
        self.refresh()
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
  /// Whether the bar takes the keyboard as it opens.
  @ObservationIgnored var takesKeyboard = true
  private(set) var matches: [TranscriptSearch.Match] = []
  private(set) var current: Int?

  @ObservationIgnored private var marks: [String: RowFindMark] = [:]
  @ObservationIgnored private var states: [String: RowFindMark.State] = [:]
  /// Rows find opened to show a match, with the disclosure each had before.
  @ObservationIgnored private var opened: [String: Bool?] = [:]

  /// Open a collapsed row while the current match is inside it, and put it back when the
  /// match moves on or the bar closes. Called as the row mounts too, so a row whose page
  /// was released while it was open is put back when it returns.
  func disclose(_ id: String, _ disclosure: RowDisclosure, expand: Bool) {
    if expand {
      guard disclosure.expanded != true else { return }
      opened.updateValue(disclosure.expanded, forKey: id)
      disclosure.expanded = true
    } else if let before = opened.removeValue(forKey: id), disclosure.expanded == true {
      // Not if the reader has closed it themselves since.
      disclosure.expanded = before
    }
  }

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
    background { if let find { RowFindTint(find: find, mark: find.mark(for: id), id: id, disclosures: disclosures) } }
  }
}

private struct RowFindTint: View {
  let find: TranscriptFind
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
      if let disclosures { find.disclose(id, disclosures[id], expand: expand) }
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
      focused = find.takesKeyboard
      // Reopened with the last query still in the field.
      if !find.query.isEmpty { controller.runSearch(moving: true) }
    }
    .onChange(of: find.focusRequests) { if find.takesKeyboard { focused = true } }
    .task(id: find.focusRequests) {
      // The palette and the pane this one replaced are still leaving, and SwiftUI drops the
      // focus with them. Hold on to it until it has stayed for a moment, or for two seconds
      // at most: a window the user has left may not give it at all.
      let commands = TranscriptCommands.shared
      var held = 0
      for _ in 0..<40 where held < 4 {
        guard commands.claimsKeyboard(controller.thread) else { return }
        held = focused ? held + 1 : 0
        if !focused { focused = true }
        do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
      }
      commands.releaseKeyboard(controller.thread)
    }
    .onChange(of: find.query) { controller.runSearch(moving: true) }
    .onChange(of: rowCount) { controller.refresh() }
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
    Button("Find Next") { TranscriptCommands.shared.step(1, model) }
      .keyboardShortcut("g")
    // No key of its own: ⇧⌘G is on GitHub Issues & PRs, which steps back instead while
    // a find bar is open (`stepBackIfFinding`).
    Button("Find Previous") { TranscriptCommands.shared.step(-1, model) }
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
    let hasPromptTarget = TranscriptCommands.shared.activeThread(model) != nil || thread != nil
    Button("Previous Prompt") { TranscriptCommands.shared.active(model)?.jumpToPrompt(.previous) }
      .keyboardShortcut(.upArrow, modifiers: [.control, .command])
      .disabled(!hasPromptTarget)
    Button("Next Prompt") { TranscriptCommands.shared.active(model)?.jumpToPrompt(.next) }
      .keyboardShortcut(.downArrow, modifiers: [.control, .command])
      .disabled(!hasPromptTarget)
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
  /// Command palette entries for the selected thread's (or focused companion's) transcript.
  func transcriptPaletteItems() -> [PaletteItem] {
    let watched = TranscriptCommands.shared.activeThread(self).flatMap(threadInfo(for:))
    guard selectedThread != nil || watched != nil else { return [] }
    var out: [PaletteItem] = []
    if let findThread = watched ?? selectedThread,
      TranscriptCommands.shared.active(self, underPalette: true) != nil
    {
      out.append(
        PaletteItem(
          id: "transcript-find", category: "Actions", title: "Find in Transcript",
          subtitle: findThread.title, symbol: "magnifyingglass", tint: Theme.accent, shortcut: "⌘F",
          searchText: "search",
          action: { [self] in TranscriptCommands.shared.find(self) }))
    }
    if let thread = selectedThread {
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
    }
    return out
  }
}
