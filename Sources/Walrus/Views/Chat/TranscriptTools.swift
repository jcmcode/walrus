import AppKit
import SwiftUI
import WalrusCore

/// Routes menu commands to the transcript the user is in. A registry instead of model state, so
/// using them invalidates nothing that observes `AppModel`.
@MainActor
final class TranscriptCommands {
  static let shared = TranscriptCommands()

  private struct Weak { weak var controller: TranscriptController? }
  /// A list: a subagent can be on screen twice, and closing one must leave the other reachable.
  private var controllers: [UUID: [Weak]] = [:]

  /// A message to show in a chat that isn't on screen yet; its transcript picks it up.
  private var request: (thread: UUID, item: String, query: String, made: TimeInterval)?
  /// Long enough to read the largest transcript, short enough not to open a find bar much later.
  private static let requestLife: TimeInterval = 15

  /// Chats that must leave the keyboard alone while a message is being opened: until the find field
  /// has it, Return would go to a composer and send what was left there. Whatever the user does
  /// next ends it.
  private var claim: (chats: Set<UUID>, made: TimeInterval)?
  private var opening = false

  /// Runs `body`, whose selections and focus requests are the message's, not the user's.
  func opening(_ body: () -> Void) {
    opening = true
    body()
    opening = false
  }

  /// `thread` is the chat the user went to, if any: a message waiting for another is forgotten.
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

  /// Opens the find bar on `query` at the message `item`: now if the chat is `mounted`, else when
  /// its transcript appears. `root` is the chat whose pane it is in or comes up over.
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

  /// The transcript of `thread` in `window`: a subagent can also be on screen in its parent's sheet.
  func controller(for thread: UUID, in window: NSWindow?) -> TranscriptController? {
    controllers[thread]?.last { $0.controller != nil && $0.controller?.window === window }?.controller
  }

  /// For the debug harnesses.
  func controller(for thread: UUID) -> TranscriptController? {
    controllers[thread]?.last(where: { $0.controller != nil })?.controller
  }

  /// The transcript the keyboard is in. Nil unless it is in the key window, so a command never acts
  /// behind a sheet or in a window the user has left, nor while the palette has the keyboard.
  /// `underPalette` is for the palette's own entries, which act once it has closed.
  func active(_ model: AppModel, underPalette: Bool = false) -> TranscriptController? {
    guard let key = NSApp.keyWindow, key.attachedSheet == nil else { return nil }
    let mounted = controllers.values.joined().compactMap(\.controller).filter { $0.window === key }
    if key.sheetParent != nil { return mounted.count == 1 ? mounted[0] : nil }
    guard underPalette || !model.showPalette, let id = activeThread(model) else { return nil }
    return mounted.first { $0.thread == id }
  }

  /// The selected chat, or the one owning the focused companion, unless hidden behind a zoomed pane
  /// or the markdown panel (`WorkspaceLayout.watchedPane`).
  func activeThread(_ model: AppModel) -> UUID? {
    guard model.githubProject == nil, model.gitGraphProject == nil,
      model.openRambleID == nil, !model.showingNewChat
    else { return nil }
    return model.watchedPane
      .flatMap { model.threadInfo(for: $0)?.id }
  }

  /// ⌘F. A note's own finder comes first, then the transcript in front; otherwise the main window
  /// comes forward and its transcript or, with none showing, the sidebar's filter takes it. Under a
  /// sheet without a transcript, or while the command palette is open, nothing does.
  func find(_ model: AppModel) {
    if model.showPalette, NSApp.keyWindow === model.mainWindow { return }
    if Self.noteFinder(.showFindInterface) { return }
    if NSApp.keyWindow === model.mainWindow, model.findInReader() { return }
    if NSApp.keyWindow === model.mainWindow, model.findInEditor() { return }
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

  /// ⌘G and Find Previous. With no bar open, the transcript opens one.
  func step(_ delta: Int, _ model: AppModel) {
    if Self.noteFinder(delta < 0 ? .previousMatch : .nextMatch) { return }
    active(model)?.step(delta)
  }

  /// ⇧⌘G belongs to GitHub Issues & PRs and is Find Previous while a find bar is open. The menu
  /// item asks here when pressed: re-keying two items would depend on the menu being rebuilt in
  /// time. Choosing the item with the mouse or Return always means GitHub.
  func stepBackIfFinding(_ model: AppModel) -> Bool {
    guard let event = NSApp.currentEvent, Self.isFindPreviousKey(event) else { return false }
    if Self.noteFinder(.previousMatch, findBarOnly: true) { return true }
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

  /// In a note's text or in AppKit's find bar above it (whose field is the first responder).
  private static func noteEditor(findBarOnly: Bool) -> ScratchTextView? {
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

  private static func noteFinder(_ action: NSTextFinder.Action, findBarOnly: Bool = false) -> Bool {
    guard let editor = noteEditor(findBarOnly: findBarOnly) else { return false }
    let item = NSMenuItem()
    item.tag = action.rawValue
    editor.performTextFinderAction(item)
    return true
  }
}

@MainActor
final class TranscriptController {
  let thread: UUID
  /// The pane's scroll state owns this controller.
  private(set) weak var scrolling: TranscriptScrolling?
  /// For the layout soak, which outlives neither.
  var scrollState: TranscriptScrolling { scrolling! }
  /// Snapshots open the bar on this query, since they can't press ⌘F.
  static var previewQuery: String?
  let find = TranscriptFind()
  /// Refreshed by the view on each pass; plain storage, so nothing observes it.
  var rows: [TranscriptRow] = []
  private var search: Task<Void, Never>?
  /// The scheduled search hasn't read the rows yet, so it will see a change made now.
  private var waiting = false
  /// A re-run before a new query's match is shown still has to pick one and go to it.
  private var pendingMove = false
  /// The message the search for `query` should stop at, instead of the one nearest the reader.
  private var target: (item: String, query: String)?
  private var watch = 0

  /// Room for the find bar, so a row jumped to isn't hidden under it.
  private static let findBarHeight: CGFloat = 44
  /// Below this many rows a search finishes well within a frame.
  private static let debounceAbove = 300

  init(thread: UUID, scrolling: TranscriptScrolling) {
    self.thread = thread
    self.scrolling = scrolling
  }

  // MARK: Prompts

  var window: NSWindow? { scrolling?.window }

  /// Under an open find bar, the row below the bar, where `reveal` puts one.
  func topRow() -> (index: Int, aligned: Bool)? {
    scrolling?.topRow(in: rows, margin: find.open ? Self.findBarHeight : 0)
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

  /// Makes `item` the current match. Not `focused` when the user has moved the keyboard since.
  func show(_ item: String, query: String, focused: Bool) {
    // The bar searches on opening and on a new query; a second search would lose the target.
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

  /// Searches off the main thread. `moving` picks a match near the reader and scrolls to it (a new
  /// query); otherwise the current match stays put (the transcript changed under an open bar).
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
      // From the moment the copy is taken, so text streamed in meanwhile starts another search.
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

  /// The transcript changed under the open bar: search again without moving the reader. A search
  /// still waiting to start is left alone, since it reads the rows when it does; restarting its
  /// wait on every change would put it off for a whole busy turn.
  func refresh() {
    guard find.open, !waiting else { return }
    runSearch(moving: false)
  }

  /// Text streams into the last row without the row count changing. Observation reports only the
  /// first change, so a reply costs one callback per search, not one per token.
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

  /// Nonisolated async: runs off the main actor, and the search task's cancellation reaches it.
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
/// Rows never read this object's observed properties. Each holds its own `RowFindMark`, so typing
/// in the bar re-renders the bar and the rows whose mark changed, not the transcript.
@MainActor
@Observable
final class TranscriptFind {
  var open = false
  var query = ""
  var searching = false
  /// Bumped by ⌘F so an already open bar takes the keyboard again.
  var focusRequests = 0
  @ObservationIgnored var takesKeyboard = true
  private(set) var matches: [TranscriptSearch.Match] = []
  private(set) var current: Int?

  @ObservationIgnored private var marks: [String: RowFindMark] = [:]
  @ObservationIgnored private var states: [String: RowFindMark.State] = [:]
  /// Rows find opened to show a match, with the disclosure each had before.
  @ObservationIgnored private var opened: [String: Bool?] = [:]

  /// Put back when the match moves on or the bar closes. Also called as the row mounts, for a row
  /// whose page was released while it was open.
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
  /// Tints a matching row and opens a collapsed tool row when the current match is inside it. A
  /// background, so the row's own body and text views are left alone.
  func transcriptFindMark(_ find: TranscriptFind?, row id: String, disclosures: TranscriptDisclosures) -> some View {
    background { if let find { RowFindTint(find: find, mark: find.mark(for: id), id: id, disclosures: disclosures) } }
  }
}

private struct RowFindTint: View {
  let find: TranscriptFind
  let mark: RowFindMark
  let id: String
  let disclosures: TranscriptDisclosures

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
      find.disclose(id, disclosures[id], expand: expand)
    }
  }
}

/// Prompt jumps and find: registers the pane, marks rows and overlays the find bar.
struct TranscriptTools: ViewModifier {
  @Environment(AppModel.self) private var model
  let thread: UUID
  let scrolling: TranscriptScrolling
  let rows: [TranscriptRow]

  func body(content: Content) -> some View {
    // Owned by the scroll state, so rows get their find marks as they mount.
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
  /// Replaced if the pane is reused for another thread.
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
      transcriptButton("chevron.up", help: "Previous match (⇧⏎)") { controller.step(-1) }
        .disabled(find.matches.isEmpty)
      transcriptButton("chevron.down", help: "Next match (⏎)") { controller.step(1) }
        .disabled(find.matches.isEmpty)
      transcriptButton("xmark", help: "Close (⎋)", action: close)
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
      // The closing palette or replaced pane makes SwiftUI drop the focus. Hold on until it has
      // stayed for a moment, two seconds at most: a window the user has left may not give it.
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
}

// MARK: - Menus

/// Edit menu, after Find.
struct TranscriptFindCommands: View {
  let model: AppModel

  var body: some View {
    Button("Find Next") { TranscriptCommands.shared.step(1, model) }
      .keyboardShortcut("g")
    // No key: ⇧⌘G is on GitHub Issues & PRs, which steps back while finding (`stepBackIfFinding`).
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
    let thread = model.chromeThread
    let hasPromptTarget = TranscriptCommands.shared.activeThread(model) != nil || thread != nil
    Button("Previous Prompt") { TranscriptCommands.shared.active(model)?.jumpToPrompt(.previous) }
      .keyboardShortcut(.upArrow, modifiers: [.control, .command])
      .disabled(!hasPromptTarget)
    Button("Next Prompt") { TranscriptCommands.shared.active(model)?.jumpToPrompt(.next) }
      .keyboardShortcut(.downArrow, modifiers: [.control, .command])
      .disabled(!hasPromptTarget)
    Button("Attach Files…") { model.attachFiles() }
      .disabled(!model.canAttachFiles)
    Button("Copy Transcript as Markdown") { if let thread { model.copyTranscript(thread) } }
      .disabled(thread == nil)
    Button("Export Transcript…") { if let thread { model.exportTranscript(thread) } }
      .disabled(thread == nil)
  }
}

/// For the sidebar.
struct TranscriptExportMenuItems: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo

  var body: some View {
    Button("Copy Transcript as Markdown") { model.copyTranscript(thread) }
    Button("Export Transcript…") { model.exportTranscript(thread) }
  }
}

extension AppModel {
  /// Command palette entries for the active chat's (or focused companion's) transcript.
  func transcriptPaletteItems() -> [PaletteItem] {
    var out: [PaletteItem] = []
    if canAttachFiles {
      out.append(
        PaletteItem(
          id: "attach-files", category: "Actions", title: "Attach Files…",
          symbol: "paperclip", tint: Theme.accent, searchText: "add image picture screenshot upload",
          action: { [self] in attachFiles() }))
    }
    let watched = TranscriptCommands.shared.activeThread(self).flatMap(threadInfo(for:))
    guard chromeThread != nil || watched != nil else { return out }
    if let findThread = watched ?? chromeThread,
      TranscriptCommands.shared.active(self, underPalette: true) != nil
    {
      out.append(
        PaletteItem(
          id: "transcript-find", category: "Actions", title: "Find in Transcript",
          subtitle: findThread.title, symbol: "magnifyingglass", tint: Theme.accent, shortcut: "⌘F",
          searchText: "search",
          action: { [self] in TranscriptCommands.shared.find(self) }))
      out.append(
        PaletteItem(
          id: "transcript-prev-prompt", category: "Navigation", title: "Previous Prompt",
          subtitle: findThread.title, symbol: "arrow.up", shortcut: "⌃⌘↑",
          searchText: "message jump transcript",
          action: { [self] in TranscriptCommands.shared.active(self)?.jumpToPrompt(.previous) }))
      out.append(
        PaletteItem(
          id: "transcript-next-prompt", category: "Navigation", title: "Next Prompt",
          subtitle: findThread.title, symbol: "arrow.down", shortcut: "⌃⌘↓",
          searchText: "message jump transcript",
          action: { [self] in TranscriptCommands.shared.active(self)?.jumpToPrompt(.next) }))
    }
    if let thread = chromeThread {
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
