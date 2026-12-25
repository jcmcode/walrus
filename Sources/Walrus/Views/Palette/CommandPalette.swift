import AppKit
import SwiftUI
import WalrusCore

struct PaletteItem: Identifiable {
  let id: String
  var category: String
  var title: String
  var subtitle: String = ""
  var symbol: String
  /// When set, the row shows this agent's logo instead of `symbol`.
  var agent: String? = nil
  var tint: Color = Theme.textMuted
  var shortcut: String? = nil
  var status: ThreadStatus? = nil
  /// Extra text the query matches against but which isn't shown (labels, author, branch…).
  var searchText: String = ""
  /// Bare number ("42") that an exact "42" / "#42" query jumps straight to.
  var number: Int? = nil
  /// Only listed once the user has typed something (keeps bulk entries out of the empty list).
  var needsQuery = false
  /// Added to the fuzzy score; negative sinks bulk entries below threads/commands.
  var bias = 0
  /// Archived threads read as set aside until picking one restores it.
  var dimmed = false
  /// A message found in a chat: the row gets a second line with the words around the match.
  var message: MessageMatch? = nil
  var action: @MainActor () -> Void
  /// ⌘⏎ (or the row's context menu): open beside the active pane instead of in it.
  var split: (@MainActor (PaneEdge) -> Void)? = nil
}

/// Subsequence fuzzy matcher: higher is better, nil = no match.
private enum Fuzzy {
  static func score(_ query: [Character], in text: String) -> Int? {
    var qi = 0
    var score = 0
    var length = 0
    var previous: Character = " "
    var lastMatch = -2
    for c in text.lowercased() {
      if qi < query.count, c == query[qi] {
        score += 1
        if length == lastMatch + 1 { score += 3 }  // consecutive
        if !previous.isLetter && !previous.isNumber { score += 4 }  // word start
        lastMatch = length
        qi += 1
      }
      previous = c
      length += 1
    }
    return qi == query.count ? score - length / 8 : nil
  }
}

extension AppModel {
  func paletteFiles(_ query: String, named: Bool = false) -> FileSearch? {
    guard !query.isEmpty, let cwd = workPlace?.cwd else { return nil }
    return FileSearch(cwd: cwd, paths: fileIndex[cwd] ?? [], query: query, limit: 8, named: named)
  }
}

struct CommandPalette: View {
  @Environment(AppModel.self) private var model
  @Environment(\.openSettings) private var openSettings
  @State private var notes: [ScratchNotes.Note] = []
  /// Snapshots open the palette on this, since nothing can type in them.
  static var previewQuery = ""
  /// Every height the footer has had, for a check that it never wraps.
  static var footerHeights: Set<CGFloat> = []

  var body: some View {
    PaletteSearch(base: model.paletteScope == .files ? [] : baseItems())
      .task {
        guard !Snapshots.isIsolatedRun else { return }
        notes = await ScratchNotes.recent()
      }
      .task(id: model.workPlace?.cwd) {
        model.refreshProjectCommands()
        if let cwd = model.workPlace?.cwd, model.fileIndex[cwd] == nil {
          model.refreshFileIndex(for: cwd)
        }
      }
  }
}

/// Typing only ranks the current catalog. Moving the selection only updates the panel.
private struct PaletteSearch: View {
  @Environment(AppModel.self) private var model
  let base: [PaletteItem]
  @State private var query = CommandPalette.previewQuery
  @State private var searchResults = FileSearch.Results()
  @State private var messageResults = MessageResults()

  /// The query, once it is worth searching messages for. Not in a palette without the usual
  /// entries: it is asking for something else.
  private var messageQuery: String? {
    let q = query.trimmingCharacters(in: .whitespaces)
    return !base.isEmpty && MessageSearch.isSearchable(q) ? q : nil
  }

  private var searching: Bool { messageQuery != nil && messageQuery != messageResults.query }

  /// Messages come last, so nothing above moves when they arrive.
  private var allItems: [PaletteItem] {
    let items = items
    guard let q = messageQuery else { return items }
    let messages = messageResults.shown(for: q).compactMap { model.paletteItem(for: $0, query: q) }
    return items + messages
  }

  private var fileSearch: FileSearch? {
    model.paletteFiles(query.trimmingCharacters(in: .whitespaces), named: !base.isEmpty)
  }

  private var items: [PaletteItem] {
    let q = query.trimmingCharacters(in: .whitespaces)
    if q.isEmpty && model.paletteScope != .files { return base.filter { !$0.needsQuery } }

    // "42" / "#42" → exact issue/PR number.
    let wantNumber = Int(q.trimmingPrefix("#"))
    let characters = Array(q.lowercased())
    // Beside messages, what merely has the query's letters somewhere is in the way. Chats still
    // match as loosely as ever, and so do files when they are all that is searched.
    func isNamed(_ item: PaletteItem) -> Bool {
      base.isEmpty || item.agent != nil || (wantNumber != nil && item.number == wantNumber)
        || PaletteFilter.names(q, title: item.title, details: item.subtitle + " " + item.searchText)
    }
    var scored: [(PaletteItem, Int)] = base.compactMap { item in
      var text = item.title + " " + item.subtitle
      if !item.searchText.isEmpty { text += " " + item.searchText }
      guard var s = Fuzzy.score(characters, in: text) else { return nil }
      s += 2 + item.bias
      if let n = wantNumber, item.number == n { s += 1000 }
      guard isNamed(item) else { return nil }
      return (item, s)
    }
    // Also fuzzy-search files in the working checkout
    if let cwd = model.workPlace?.cwd {
      let hits = q.isEmpty ? FileIndex.matches(model.fileIndex[cwd] ?? [], query: "", limit: 8, showInitial: true)
        : searchResults.matches(for: fileSearch)
      for hit in hits {
        let path = hit.path
        let name = (path as NSString).lastPathComponent
        let dir = (path as NSString).deletingLastPathComponent
        scored.append((
          PaletteItem(
            id: "f-" + path,
            category: "Files",
            title: name,
            subtitle: dir,
            symbol: FileIcon.symbol(for: path),
            tint: FileIcon.color(for: path),
            action: { [model] in model.openFile(path, in: cwd) }
          ),
          hit.score
        ))
      }
    }
    // Stable: equal scores keep their listed order.
    scored.sort { $0.1 > $1.1 }
    return scored.map(\.0)
  }

  var body: some View {
    PalettePanel(query: $query, items: allItems, searching: searching)
      .fileSearch(fileSearch, results: $searchResults)
      .messageSearch(messageQuery, results: $messageResults)
  }
}

private struct PalettePanel: View {
  @Environment(AppModel.self) private var model
  @Binding var query: String
  let items: [PaletteItem]
  /// Messages are still being searched, so an empty list doesn't mean no matches yet.
  let searching: Bool
  @State private var selectedID: String?
  @FocusState private var focused: Bool
  /// The rows as last drawn, for the key handlers. SwiftUI can go on calling the text field's
  /// `onSubmit` from an earlier pass, which had the rows from before the messages arrived:
  /// Return then opened another row than the one highlighted.
  @State private var shown = ShownItems()
  private final class ShownItems {
    var items: [PaletteItem] = []
    var retryFolder: String?
  }
  /// Where the first message row is in the list, once the list has made one.
  @State private var firstMessage: (id: String, y: CGFloat)?
  /// Goes up to bring the messages into view.
  @State private var messagesWanted = 0
  private static let messagesID = "messages"
  private static let rowHeight: CGFloat = 32
  private static let spacing: CGFloat = 2
  private static let listHeight: CGFloat = 390
  /// The panel at its tallest. Kept free for it, so the search field stays put as results
  /// come and go.
  private static let height = listHeight + 76

  /// How many messages were found, while none of them is in view.
  private var messagesBelow: Int {
    guard let first = items.first(where: { $0.message != nil }) else { return 0 }
    if let firstMessage, firstMessage.id == first.id, firstMessage.y < listHeight - 24 { return 0 }
    return items.reduce(0) { $1.message == nil ? $0 : $0 + 1 }
  }

  private var listHeight: CGFloat {
    let stride = Self.rowHeight + Self.spacing
    return min(Self.listHeight, CGFloat(max(items.count, 1) + 1) * stride + messagesHeight)
  }

  var body: some View {
    let index = index(in: items)
    let failure = items.isEmpty && !searching ? model.workPlace.flatMap { model.fileIndexErrors[$0.cwd] } : nil
    let _ = (shown.items = items)
    let _ = (shown.retryFolder = failure == nil ? nil : model.workPlace?.cwd)
    ZStack {
      Theme.scrim
        .ignoresSafeArea()
        .onTapGesture { close() }

      VStack(spacing: 0) {
        HStack(spacing: 10) {
          Image(systemName: "magnifyingglass")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(Theme.accent)
          TextField(model.paletteScope == .files ? "Go to File…" : "Jump to thread, message, file, issue or PR, or run a command…", text: $query)
            .textFieldStyle(.plain)
            .font(Theme.ui(15))
            .foregroundStyle(Theme.text)
            .focused($focused)
            .onSubmit {
              if let item = current {
                submit(item, split: Self.commandHeld)
              } else if let cwd = shown.retryFolder, model.showPalette, model.workPlace?.cwd == cwd {
                Task { _ = await model.loadFileIndex(for: cwd, force: true) }
              }
            }
          KeyHint("⎋")
        }
        .padding(.horizontal, 14).padding(.vertical, 12)

        Hairline()

        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(alignment: .leading, spacing: Self.spacing) {
              if items.isEmpty {
                VStack(spacing: 6) {
                  Text(query.isEmpty ? "No files" : "No matches for “\(query)”")
                    .font(Theme.ui(12.5)).foregroundStyle(Theme.textMuted)
                    .lineLimit(1).truncationMode(.middle)
                  if let failure {
                    Label("Couldn’t list files in this folder.", systemImage: "exclamationmark.triangle")
                      .font(Theme.ui(11)).foregroundStyle(Theme.amber).help(failure)
                  }
                }
                .frame(maxWidth: .infinity).frame(height: listHeight - 12)
                .opacity(searching ? 0 : 1)
              } else {
                ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                  if query.isEmpty && (i == 0 || items[i - 1].category != item.category) {
                    SectionLabel(item.category)
                      .padding(.horizontal, 10)
                      .padding(.top, i == 0 ? 4 : 10)
                      .padding(.bottom, 2)
                  }
                  if item.message != nil && (i == 0 || items[i - 1].message == nil) {
                    SectionLabel(item.category)
                      .padding(.horizontal, 10)
                      .padding(.top, i == 0 ? 4 : 10)
                      .padding(.bottom, 2)
                      .id(Self.messagesID)
                      .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.messagesID)).maxY } action: {
                        firstMessage = (item.id, $0)
                      }
                      .onDisappear {
                        // Above the list it was scrolled past, and the rest are in view.
                        if firstMessage?.id == item.id, let y = firstMessage?.y, y > 0 { firstMessage = nil }
                      }
                  }
                  row(item, selected: i == index)
                    .id(item.id)
                    .onTapGesture {
                      run(item)
                    }
                    .contextMenu {
                      if let split = item.split {
                        Button("Open") { run(item) }
                        Button("Split Right") { close(); split(.trailing) }
                        Button("Split Below") { close(); split(.bottom) }
                      }
                    }
                }
              }
            }
            .padding(6)
          }
          .coordinateSpace(name: Self.messagesID)
          .frame(height: listHeight)
          .onChange(of: index) { _, i in
            if i < items.count { proxy.scrollTo(items[i].id) }
          }
          .onChange(of: messagesWanted) {
            // The list only guesses how tall the rows it hasn't made are, so the first scroll can
            // fall short. By the next pass it has made them.
            proxy.scrollTo(Self.messagesID, anchor: .top)
            DispatchQueue.main.async { proxy.scrollTo(Self.messagesID, anchor: .top) }
          }
        }

        Hairline()
        HStack(spacing: 14) {
          if failure != nil {
            footerHint("⏎", "retry file search")
          } else if items.isEmpty {
            footerHint("⎋", "close")
          } else {
            footerHint("↑↓", "navigate")
            footerHint("⏎", "select")
          }
          if items.indices.contains(index), items[index].split != nil {
            footerHint("⌘⏎", "split right")
          }
          Spacer()
          let below = messagesBelow
          if below > 0 {
            Button {
              selectedID = items.first { $0.message != nil }?.id
              messagesWanted += 1
              focused = true
            } label: {
              Text(below == 1 ? "1 message ↓" : "\(below) messages ↓").font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted)
            }
            .buttonStyle(.plain)
            .help("Show the messages found")
          } else if model.workPlace != nil {
            Text(model.paletteScope == .files ? "Type to search files" : "Search files, threads, messages & actions")
              .font(Theme.mono(10))
              .foregroundStyle(Theme.textFaint)
              .lineLimit(1)
          }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { CommandPalette.footerHeights.insert($0.rounded()) }
        .background(Theme.sidebar)
      }
      .frame(width: 580)
      .outlined(SurfaceRole.popover.fill, stroke: Theme.borderStrong, radius: Theme.corner(12))
      .clipShape(RoundedRectangle(cornerRadius: Theme.corner(12)))
      .surfaceGlass(.popover, in: RoundedRectangle(cornerRadius: Theme.corner(12)))
      .shadow(color: Theme.floatShadow(0.5), radius: 28, y: 12)
      .frame(height: Self.height, alignment: .top)
      .padding(.bottom, 64)
    }
    .onAppear { focused = true }
    .task {
      // SwiftUI can drop the first request, and what is typed then goes into the chat behind the
      // palette. Ask until it has stayed for a moment, or for two seconds, as the find bar does.
      var held = 0
      for _ in 0..<40 where held < 4 {
        guard model.showPalette else { return }
        held = focused ? held + 1 : 0
        if !focused { focused = true }
        do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
      }
    }
    .onChange(of: query) { _, _ in selectedID = nil }
    .onChange(of: model.paletteScope) { selectedID = nil }
    .onKeyPress(.downArrow) {
      moveSelection(by: 1)
      return .handled
    }
    .onKeyPress(.upArrow) {
      moveSelection(by: -1)
      return .handled
    }
    .onKeyPress(.escape) {
      close()
      return .handled
    }
    .onKeyPress(.return, phases: .down) { press in
      guard press.modifiers == .command, let item = current, item.split != nil else { return .ignored }
      submit(item, split: true)
      return .handled
    }
    .onKeyPress(characters: CharacterSet(charactersIn: "nj"), phases: .down) { press in
      guard press.modifiers == .control else { return .ignored }
      moveSelection(by: 1)
      return .handled
    }
    .onKeyPress(characters: CharacterSet(charactersIn: "pk"), phases: .down) { press in
      guard press.modifiers == .control else { return .ignored }
      moveSelection(by: -1)
      return .handled
    }
  }

  /// What the message rows need beyond an ordinary row's height, with their heading.
  private var messagesHeight: CGFloat {
    let count = items.reduce(0) { $1.message == nil ? $0 : $0 + 1 }
    return count == 0 ? 0 : CGFloat(count) * (MessageMatchLabel.height - Self.rowHeight) + 26
  }

  private func footerHint(_ key: String, _ label: String) -> some View {
    HStack(spacing: 4) {
      KeyHint(key)
      Text(label).font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted)
    }
  }

  private func row(_ item: PaletteItem, selected: Bool) -> some View {
    HStack(spacing: 10) {
      Group {
        if let agent = item.agent {
          AgentLogo(agent: agent, size: 12)
        } else {
          Image(systemName: item.symbol)
            .font(.system(size: 12))
            .foregroundStyle(item.tint)
        }
      }
      .frame(width: 18)
      if let message = item.message {
        MessageMatchLabel(title: item.title, match: message, selected: selected)
      } else {
        Text(item.title)
          .font(Theme.ui(12.5, selected ? .medium : .regular))
          .foregroundStyle(selected ? Theme.text : Theme.textDim)
          .lineLimit(1)
      }
      if !item.subtitle.isEmpty {
        Text(item.subtitle)
          .font(Theme.mono(11))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1).truncationMode(.middle)
      }
      if item.message == nil { Spacer(minLength: 4) }
      if let st = item.status { StatusDot(status: st) }
      if let sc = item.shortcut { KeyHint(sc) }
    }
    .opacity(item.dimmed ? 0.6 : 1)
    .padding(.horizontal, 10).padding(.vertical, 6.5)
    .frame(height: item.message == nil ? Self.rowHeight : MessageMatchLabel.height)
    .background(selected ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay(alignment: .leading) {
      if selected {
        RoundedRectangle(cornerRadius: Theme.corner(1))
          .fill(Theme.accent)
          .frame(width: 2, height: 16)
          .padding(.leading, 2)
      }
    }
    .contentShape(Rectangle())
  }

  private func index(in items: [PaletteItem]) -> Int {
    selectedID.flatMap { id in items.firstIndex { $0.id == id } } ?? 0
  }

  /// The highlighted row, for a key pressed now.
  private var current: PaletteItem? {
    let index = index(in: shown.items)
    return shown.items.indices.contains(index) ? shown.items[index] : nil
  }

  private func moveSelection(by step: Int) {
    guard !shown.items.isEmpty else { return }
    selectedID = shown.items[min(max(0, index(in: shown.items) + step), shown.items.count - 1)].id
  }

  private func close() { model.showPalette = false }

  private func run(_ item: PaletteItem) {
    close()
    item.action()
  }

  /// ⏎ runs the item; ⌘⏎ opens it split to the right when it can join the workspace. The
  /// field's `onSubmit` is what reliably sees the return (the field editor takes it before an
  /// ancestor's `onKeyPress` does), so it reads the modifier from the event. The `onKeyPress`
  /// path stays for when it does fire first; whichever runs closes the palette, so the other
  /// finds it closed and does nothing.
  private func submit(_ item: PaletteItem, split: Bool) {
    guard model.showPalette else { return }
    if split, let action = item.split {
      close()
      action(.trailing)
    } else {
      run(item)
    }
  }

  /// The return that submitted the field was ⌘⏎.
  private static var commandHeld: Bool {
    guard let event = NSApp.currentEvent, event.type == .keyDown else { return false }
    return event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command)
  }
}

private extension CommandPalette {
  // MARK: Items

  /// Opening a thread beside the active pane, when it can join this workspace.
  func splitAction(_ id: UUID) -> (@MainActor (PaneEdge) -> Void)? {
    guard model.canPlace(id), let target = model.selection, target != id else { return nil }
    return { [model] edge in _ = model.placeThread(id, beside: target, edge: edge) }
  }

  func baseItems() -> [PaletteItem] {
    var out: [PaletteItem] = []
    // The active project's threads first; picking another project's thread switches to it.
    let active = model.activeProjectID
    let projectNames = Dictionary(model.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    func subtitle(_ t: ThreadInfo) -> String {
      let device = model.deviceLabel(t).map { " on \($0)" } ?? ""
      let branch = t.branch.map { " · \($0)" } ?? ""
      return "\(projectNames[t.projectID] ?? "") · \(model.agentName(t.agent))\(device)\(branch)"
    }

    let threads = model.threads.filter { !$0.archived && !$0.isHidden }.sorted {
      ($0.projectID == active) != ($1.projectID == active) ? $0.projectID == active : $0.updated > $1.updated
    }
    for t in threads {
      let device = model.deviceLabel(t)
      out.append(
        PaletteItem(
          id: "t-" + t.id.uuidString,
          category: "Threads",
          title: t.title,
          subtitle: subtitle(t),
          symbol: Theme.agentSymbol(t.agent),
          agent: t.agent,
          status: model.status(of: t),
          searchText: [t.linkedItem.map { "#\($0.number)" }, device].compactMap { $0 }.joined(separator: " "),
          // The thread already working on #N outranks the bare item for "#N".
          number: t.linkedItem?.number,
          action: { [model] in model.selection = t.id },
          split: splitAction(t.id)))
    }

    // Archived threads stay out of the empty list; a query finds them and Enter restores one.
    for t in model.archivedThreads {
      out.append(
        PaletteItem(
          id: "ta-" + t.id.uuidString, category: "Archived",
          title: t.title, subtitle: "Archived · \(subtitle(t))",
          symbol: "archivebox", agent: t.agent, searchText: "archived restore",
          needsQuery: true, bias: -2, dimmed: true,
          action: { [model] in model.unarchiveThread(t) }))
    }

    for (i, p) in model.projects.enumerated() where p.id != active {
      let activity = model.projectActivity[p.id] ?? ProjectActivity()
      var detail = [model.displayPlace(p)]
      if activity.needsInput > 0 { detail.append("\(activity.needsInput) waiting") }
      if activity.running > 0 { detail.append("\(activity.running) running") }
      out.append(
        PaletteItem(
          id: "p-" + p.id.uuidString, category: "Projects",
          title: "Switch to project \(p.name)", subtitle: detail.joined(separator: " · "),
          symbol: "circle.fill", tint: Theme.projectColor(p),
          shortcut: i < 9 ? "⌃\(i + 1)" : nil,
          action: { [model] in model.jumpToProject(p.id) }))
    }

    // Opening the panel needs the checkout's folder; hiding it always works.
    let terminalUsable = model.terminalPlace.map { model.terminalUnavailable($0) == nil } ?? false
    if model.showTerminal || terminalUsable {
      out.append(
        PaletteItem(
          id: "term", category: "Actions",
          title: model.showTerminal ? "Hide Terminal Panel" : "Show Terminal Panel",
          symbol: "terminal", tint: Theme.accent, shortcut: "⌘J", searchText: "bottom shell drawer",
          action: { [model] in model.showTerminal.toggle() }))
    }
    if terminalUsable, let place = model.terminalPlace {
      let folder = (place.cwd as NSString).lastPathComponent
      out.append(
        PaletteItem(
          id: "term-new", category: "Actions",
          title: "New Terminal Panel Tab", subtitle: folder, symbol: "plus.rectangle", tint: Theme.accent,
          action: { [model] in model.newTerminalTab() }))
      let kept = model.terminalProject?.terminalCommands ?? TerminalCommands()
      var listed = Set<String>()
      func run(_ line: String, name: String? = nil, source: String) {
        guard listed.insert(line).inserted else { return }
        out.append(
          PaletteItem(
            id: "run-" + line, category: "Run", title: "Run: \(line)",
            subtitle: [name, source, folder].compactMap { $0 }.joined(separator: " · "),
            symbol: "play", tint: Theme.green, searchText: "terminal command", needsQuery: true,
            action: { [model] in model.runInTerminal(line) }))
      }
      for saved in kept.saved { run(saved.line, name: saved.name, source: "Saved") }
      for command in model.projectCommands[place.cwd] ?? [] { run(command.line, source: command.source) }
      for command in ProjectCommands.git { run(command.line, source: command.source) }
      for line in kept.recent { run(line, source: "Recent") }
    }
    if model.offersInspector { out.append(
      PaletteItem(
        id: "diff", category: "Actions",
        title: model.changesShown ? "Hide Changes & Diff" : "Show Changes & Diff",
        symbol: "plusminus", tint: Theme.green, shortcut: "⇧⌘D",
        action: { [model] in model.toggleChanges() }))
    }
    if !model.projects.isEmpty {
      out.append(
        PaletteItem(
          id: "files", category: "Actions",
          title: model.filesShown ? "Hide Files" : "Show Files",
          symbol: SideTool.files.symbol, tint: Theme.blue, shortcut: SideTool.files.shortcut,
          action: { [model] in model.toggleFiles() }))
      if model.offersCode {
        out.append(
          PaletteItem(
            id: "source-control", category: "Actions",
            title: model.sourceControlShown ? "Hide Source Control" : "Show Source Control",
            symbol: SideTool.sourceControl.symbol, tint: Theme.green, shortcut: SideTool.sourceControl.shortcut,
            searchText: "git commit push pull branch merge",
            action: { [model] in model.toggleTool(.sourceControl) }))
      }
    }
    if let place = model.workPlace {
      if let p = model.newThreadTarget {
        for action in ChromeGitMonitor.shown?.branchActions(in: place.cwd) ?? [] {
          out.append(PaletteItem(
            id: action.id, category: "Actions", title: action.title,
            subtitle: "Shows what changes before anything runs", symbol: "arrow.triangle.merge", tint: Theme.green,
            searchText: "git branch",
            action: { [model] in model.reviewGitOperation(action.operation, project: p.id, cwd: place.cwd) }))
        }
        // A chat's own worktree keeps its branch.
        if place.thread.flatMap(model.threadInfo(for:))?.isWorktree != true {
          out.append(PaletteItem(
            id: "git-new-branch", category: "Actions", title: "New Branch…", symbol: "arrow.triangle.branch",
            tint: Theme.green, searchText: "git create checkout",
            action: { [model] in model.reviewNewBranch(worktree: false) }))
        }
        out.append(PaletteItem(
          id: "git-new-worktree", category: "Actions", title: "New Worktree…", symbol: "square.stack.3d.up",
          tint: Theme.green, searchText: "git create branch folder checkout",
          action: { [model] in model.reviewNewBranch(worktree: true) }))
      }
      out.append(PaletteItem(
        id: "checkouts", category: "Actions", title: "Switch Checkout or Branch…",
        symbol: "arrow.triangle.branch", tint: Theme.green, searchText: "git worktree",
        action: { [model] in model.showCheckouts = true }))
      if model.showingCode, model.markdownDock?.checkout != nil {
        out.append(PaletteItem(
          id: "follow-chat", category: "Actions", title: "Follow the Chat’s Checkout",
          symbol: "pin.slash", action: { [model] in model.chooseCheckout(nil) }))
      }
    }
    if let p = model.gitGraphTargetProject {
      out.append(
        PaletteItem(
          id: "git-graph", category: "Actions",
          title: model.branchGraphShown ? "Close Git Branch Graph" : "Git Branch Graph — \(p.name)",
          subtitle: "Visualize main, branches, HEAD & contextual git commands",
          symbol: "point.topleft.down.to.point.bottomright.curvepath", tint: Theme.accent, shortcut: "⇧⌘Y",
          searchText: "git graph branch history commits tree",
          action: { [model] in
            if model.branchGraphShown {
              model.closeGitGraph()
            } else {
              model.openGitGraph(p)
            }
          }))
      out.append(
        PaletteItem(
          id: "code-map", category: "Actions", title: model.codeMapShown ? "Close Code Map" : "Code Map — \(p.name)",
          subtitle: "See how files, functions and types connect", symbol: "map", tint: Theme.accent, shortcut: "⌥⌘Y",
          searchText: "graph calls dependencies", bias: 6,  // its name typed out is it, not "Show Code"
          action: { [model] in model.toggleCodeMap(p) }))
    }
    out += model.editorPaletteItems()
    if let source = model.chromeThread, model.canHandOff(source) {
      out.append(
        PaletteItem(
          id: "agent-handoff", category: "Actions", title: "Hand Off to Agent…",
          subtitle: source.title, symbol: "arrowshape.turn.up.right", tint: Theme.accent,
          action: { [model] in model.openHandoff(source) }))
    }
    if let source = model.selectedThread, model.canSwitchAgent(source) {
      out.append(
        PaletteItem(
          id: "agent-switch", category: "Actions", title: "Switch Agent…",
          subtitle: "Continue \(source.title) with another agent", symbol: "arrow.left.arrow.right", tint: Theme.accent,
          action: { [model] in model.openAgentSwitch(source) }))
    }
    out += model.transcriptPaletteItems()
    if let p = model.rambleTarget {
      out.append(
        PaletteItem(
          id: "ramble-new", category: "Actions",
          title: "New Ramble — \(p.name)",
          subtitle: "Talk it out; a planner turns it into agent sessions to approve",
          symbol: "waveform", tint: Theme.purple,
          action: { [model] in model.newRamble(in: p) }))
    }
    // The master switch hides Status everywhere but Settings.
    if model.statusFeatureOn, let p = model.newThreadTarget {
      let enabled = model.isStatusOn(for: p)
      out.append(
        PaletteItem(
          id: "status", category: "Actions",
          title: "\(StatusFeature.name) — \(p.name)",
          subtitle: enabled
            ? "What needs a decision, what work is outstanding and what is blocked"
            : "Turned off for this project",
          symbol: StatusFeature.symbol, tint: enabled ? Theme.amber : Theme.textMuted, shortcut: "⇧⌘U",
          action: { [model] in model.openStatus() }))
    }
    for d in model.rambles where !d.archived {
      let proj = projectNames[d.projectID] ?? ""
      out.append(
        PaletteItem(
          id: "ramble-" + d.id.uuidString, category: "Rambles",
          title: d.title, subtitle: "\(proj) · \(d.visibleTasks.count) tasks",
          symbol: "waveform", tint: Theme.purple,
          action: { [model] in model.openRamble(d.id) }))
    }
    out.append(
      PaletteItem(
        id: "setup-check", category: "Actions",
        title: "Set Up Walrus…",
        subtitle: model.setupReport?.headline ?? "Check the agents and tools Walrus uses on this Mac",
        symbol: "checklist", tint: Theme.accent,
        action: { [model] in model.showSetup = true }))
    out.append(
      PaletteItem(
        id: "subagent-setup", category: "Actions",
        title: "Set Up Cross-Agent Subagents…",
        subtitle: "Configure which agents can invoke and run as subagents",
        symbol: "point.3.connected.trianglepath.dotted", tint: Theme.purple,
        action: { [model] in model.showSubagentSetup = true }))

    if let t = model.selectedThread, !t.isHidden {
      if model.missingWorktrees.contains(t.id) {
        // Not while it is being recreated already.
        if !model.worktreeWork.contains(t.id) {
          out.append(
            PaletteItem(
              id: "worktree-recreate", category: "Actions",
              title: "Recreate Worktree", subtitle: t.title,
              symbol: "folder.badge.plus", tint: Theme.accent,
              action: { [model] in model.recreateWorktree(for: t) }))
        }
      } else if model.offersWorktreeRemoval(t) {
        out.append(
          PaletteItem(
            id: "worktree-remove", category: "Actions",
            title: "Remove Worktree…", subtitle: "Keeps the thread, transcript and branch · \(t.title)",
            symbol: "folder.badge.minus", tint: Theme.amber,
            action: { [model] in model.worktreeRemovalRequest = t.id }))
      }
    }
    if let t = model.selectedThread, !t.archived, !model.isRemote(t), model.unavailableAgentMessage(for: t) == nil {
      let inTUI = model.existingSession(t.id)?.handedOff == true
      let agent = model.resolvedSpec(t.agent).name
      out.append(
        PaletteItem(
          id: "tui", category: "Actions",
          title: inTUI ? "Switch to Chat" : "Switch to Terminal UI",
          subtitle: inTUI ? t.title : "\(agent)'s own TUI · \(t.title)",
          symbol: inTUI ? "bubble.left.and.text.bubble.right" : "terminal",
          tint: Theme.amber, shortcut: "⇧⌘T",
          action: { [model] in
            Task {
              if let session = await model.loadSession(for: t) {
                OpenInTerminal.setTerminalUI(!inTUI, session: session, model: model)
              }
            }
          }))
    }
    // From the chat or from one of its own terminals: the terminal in focus, else the open
    // panel's tab, else the one beside the chat (`terminalOutputSource`).
    if let t = model.terminalOutputTarget, !t.isHidden, !t.archived {
      out.append(
        PaletteItem(
          id: "term-send", category: "Actions",
          title: "Insert Terminal Output into Message",
          subtitle: "Last \(ComposerSnippet.terminalLines) lines of “\(model.terminalOutputSource(for: t).title)” · \(t.title)",
          symbol: "text.insert", tint: Theme.accent, searchText: "shell output paste send",
          action: { [model] in model.sendTerminalOutput(of: t) }))
    }
    for p in model.localProjects {
      let feed = model.githubFeeds[p.id]
      let counts = feed.map { "\($0.issues.count) issues · \($0.pullRequests.count) PRs" } ?? ""
      out.append(
        PaletteItem(
          id: "gh-" + p.id.uuidString, category: "GitHub",
          title: "GitHub Issues & PRs — \(p.name)", subtitle: counts,
          symbol: "tray.full", shortcut: "⇧⌘G",
          action: { [model] in model.openGitHub(p) }))
      if let feed, feed.fetchedAt != nil, !feed.hasNoGitHubRemote {
        out.append(
          PaletteItem(
            id: "gh-new-" + p.id.uuidString, category: "GitHub",
            title: "New GitHub Issue — \(p.name)", subtitle: "",
            symbol: "plus", searchText: "create open bug report",
            action: { [model] in
              model.openGitHub(p)
              model.newIssue(in: p)
            }))
      }
    }
    out += githubItems()

    if let owner = model.companionOwner, model.canOpenTerminal(in: owner) {
      out.append(
        PaletteItem(
          id: "scratch-term", category: "Actions",
          title: "New Terminal Beside Chat",
          subtitle: "\(owner.title) · \((owner.cwd as NSString).abbreviatingWithTildeInPath)",
          symbol: "terminal", shortcut: "⌘T", searchText: "shell split pane",
          action: { [model] in model.openTerminal(beside: owner) }))
    }
    // A project terminal stays on screen while chats change (a window when there's no project).
    out.append(
      PaletteItem(
        id: "scratch-term-project", category: "Actions",
        title: model.activeProjectID == nil ? "New Terminal" : "New Project Terminal",
        subtitle: "~",
        symbol: "terminal", shortcut: model.companionOwner == nil ? "⌘T" : nil, searchText: "shell split pane window",
        action: { [model] in model.newProjectTerminal() }))
    out.append(
      PaletteItem(
        id: "scratch-note", category: "Actions",
        title: "New Note",
        subtitle: "Markdown scratchpad",
        symbol: "square.and.pencil", shortcut: "⌥⌘N", searchText: "markdown editor text",
        action: { [model] in model.newNote() }))
    for note in notes {
      out.append(
        PaletteItem(
          id: "note-" + note.url.lastPathComponent, category: "Notes",
          title: note.title,
          subtitle: note.modified.formatted(.relative(presentation: .named)),
          symbol: "note.text", searchText: "note", needsQuery: true, bias: -2,
          action: { [model] in model.openInEditor(note.url) }))
    }
    out.append(
      PaletteItem(
        id: "scratch-open", category: "Actions",
        title: "Open File in Editor…",
        symbol: "doc.text", shortcut: "⌥⌘O",
        action: { [model] in model.openInEditor() }))
    out.append(
      PaletteItem(
        id: "csv-open", category: "Actions", title: "Open CSV File…",
        symbol: "tablecells", searchText: "spreadsheet table",
        action: { [model] in model.choosePanelDocuments(contentTypes: [.commaSeparatedText]) }))
    out.append(
      PaletteItem(
        id: "add", category: "Actions",
        title: "Add Project…",
        symbol: "folder.badge.plus", shortcut: "⌘O",
        action: { [model] in ProjectPicker.present(model) }))
    if let p = model.activeProject, model.offersCopies(of: p) {
      out.append(
        PaletteItem(
          id: "copies", category: "Actions", title: "Copies on Devices…", subtitle: "Run \(p.name)’s chats on another machine",
          symbol: DeviceBadge.symbol, searchText: "ssh server remote run on",
          action: { [model] in model.copiesEditor = p }))
    }
    if let thread = model.selectedThread, model.canBringBranchHere(thread) {
      out.append(
        PaletteItem(
          id: "bring-branch", category: "Actions", title: "Bring Branch to This Mac…",
          subtitle: "\(thread.branch ?? "") from \(model.deviceName(thread))",
          symbol: "arrow.down.to.line", searchText: "merge fetch device pull",
          action: { [model] in model.bringBranchHere(thread) }))
    }
    if model.config.remoteDevicesEnabled {
      out.append(
        PaletteItem(
          id: "add-remote", category: "Actions",
          title: "Add Remote Project…",
          symbol: "server.rack", searchText: "ssh device server remote",
          action: { [model] in model.showAddRemoteProject = true }))
    }
    out.append(
      PaletteItem(
        id: "settings", category: "Actions",
        title: "Open Settings",
        symbol: "gearshape", shortcut: "⌘,",
        action: { openSettings() }))

    out += NavigationPalette.items(model: model, sidebarVisible: model.columnShown) { [model] visible in
      withAnimation(Theme.snappy) { if visible != model.columnShown { model.toggleColumn() } }
    }

    for p in model.projects {
      // One entry per kind, the default first; icon and subtitle follow the kind.
      let unifiedFirst = model.config.unifiedByDefault
      for (unified, id) in [(unifiedFirst, "n-"), (!unifiedFirst, "n-alt-")] {
        out.append(
          PaletteItem(
            id: id + p.id.uuidString,
            category: "New Chat",
            title: unified ? "New chat in \(model.menuName(p))" : "New agent session in \(model.menuName(p))",
            subtitle: unified ? "Pick and switch the agent and model in the chat" : "Pick the agent first",
            symbol: unified ? "square.and.pencil" : "plus.bubble",
            tint: Theme.accent,
            action: { [model] in model.openNewSession(in: p, unified: unified) }))
      }
    }
    return out
  }

  /// One entry per open issue/PR across all projects' feeds. Hidden until the user types, and
  /// biased below threads/commands so a short query doesn't bury them under 100s of titles;
  /// an exact "#N" still jumps straight to the item.
  func githubItems() -> [PaletteItem] {
    var out: [PaletteItem] = []
    for p in model.localProjects {
      guard let feed = model.githubFeeds[p.id] else { continue }
      for item in feed.items where item.state.uppercased() == "OPEN" {
        let isPR = item.kind == .pullRequest
        var detail = [p.name, isPR ? (item.isDraft ? "Draft PR" : "PR") : "Issue"]
        if isPR, let head = item.headBranch, !head.isEmpty { detail.append(head) }
        if !item.labels.isEmpty { detail.append(item.labels.prefix(3).joined(separator: ", ")) }
        out.append(
          PaletteItem(
            id: "ghi-\(p.id.uuidString)-\(item.id)", category: "GitHub",
            title: "#\(item.number) \(item.title)", subtitle: detail.joined(separator: " · "),
            symbol: GitHubKindIcon.symbol(item), tint: GitHubKindIcon.tint(item),
            searchText: ([item.author] + item.labels).joined(separator: " "),
            number: item.number, needsQuery: true, bias: -6,
            action: { [model] in model.openGitHub(p, item: item) }))
      }
    }
    return out
  }
}
