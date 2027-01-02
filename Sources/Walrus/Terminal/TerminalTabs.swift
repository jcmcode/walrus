import Observation
import SwiftUI
import WalrusCore

typealias TerminalTabItem = TerminalDrawer.Tab

struct TerminalPlace: Hashable, Identifiable {
  let owner: TerminalOwner
  let cwd: String
  var id: TerminalOwner { owner }
  var thread: UUID? { if case .thread(let id) = owner { id } else { nil } }
}

extension TerminalPlace {
  init(_ thread: ThreadInfo) { self.init(owner: .thread(thread.id), cwd: thread.cwd) }
}

/// The panel can follow another chat while tmux answers: only the current lookup may mount panes.
@MainActor
@Observable
final class TerminalTabStore {
  static let shared = TerminalTabStore(directory: Snapshots.isIsolatedRun ? nil : Paths.supportDir.appendingPathComponent("terminal-tabs"))
  private let directory: URL?
  private let writes = DispatchQueue(label: "walrus.terminal-tabs", qos: .utility)
  private var drawers: [TerminalOwner: TerminalDrawer] = [:]
  private(set) var restores = TerminalDrawer.Restores()
  @ObservationIgnored private(set) var lookups: [TerminalOwner: Task<Bool, Never>] = [:]
  private(set) var mounted: [TerminalPlace] = []
  static let mountedLimit = 6

  init(directory: URL?) { self.directory = directory }

  func ready(_ owner: TerminalOwner) -> Bool { drawers[owner] != nil }

  /// Open, the panel following a chat, and Run all share one lookup.
  func prepare(_ place: TerminalPlace, model: AppModel, addingTab: Bool = false) {
    let owner = place.owner
    guard model.terminalUnavailable(place) == nil else { return }
    if ready(owner) {
      if addingTab { addTab(for: place) }
      return
    }
    guard addingTab || restores.pending[owner] == nil && !restores.failed.contains(owner) else { return }
    let request = begin(owner, addingTab: addingTab)
    guard TerminalCache.startsShells else {
      finish(request, drawer: request.restore(data: nil, sessions: []))
      return
    }
    let file = directory?.appendingPathComponent(owner.fileName)
    lookups[owner] = Task { [weak model, writes] in
      let result = await Task.detached {
        let data = writes.sync { file.flatMap { try? Data(contentsOf: $0) } }
        return request.restore(data: data, sessions: Tmux.checkedSessions())
      }.value
      guard !Task.isCancelled, restores.pending[owner] == request else { return false }
      guard let model, model.showTerminal, model.terminalPlace == place, model.terminalUnavailable(place) == nil,
        place.thread.map(model.isAvailable) ?? true else {
        cancelRestore(owner)
        return false
      }
      finish(request, drawer: result)
      guard ready(owner) else {
        // A failed lookup has no surface to take a pending focus request.
        TerminalCache.shared.forgetFocus(of: owner)
        if let window = model.mainWindow { model.returnKeyboardFromTerminal(to: window) }
        return false
      }
      TerminalCache.shared.restored(owner, active: activeTab(for: place).sessionName)
      return true
    }
  }

  func begin(_ owner: TerminalOwner, addingTab: Bool = false) -> TerminalDrawer.Restores.Request {
    lookups.removeValue(forKey: owner)?.cancel()
    return restores.begin(owner, addingTab: addingTab)
  }

  func finish(_ request: TerminalDrawer.Restores.Request, drawer: TerminalDrawer?) {
    guard restores.pending[request.owner] == request else { return }
    lookups[request.owner] = nil
    guard let drawer = restores.finish(request, drawer: drawer) else { return }
    drawers[request.owner] = drawer
    save(request.owner)
  }

  func cancelRestore(_ owner: TerminalOwner) {
    lookups.removeValue(forKey: owner)?.cancel()
    restores.cancel(owner)
  }

  func cancelRestores(in root: String, threads: Set<UUID>) {
    for owner in restores.pending.keys {
      switch owner {
      case .thread(let id) where threads.contains(id): cancelRestore(owner)
      case .folder(let path) where Git.path(path, isInside: root): cancelRestore(owner)
      default: break
      }
    }
  }

  private func save(_ owner: TerminalOwner) {
    guard let directory, let drawer = drawers[owner] else { return }
    writes.async {
      try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try? JSONEncoder().encode(drawer).write(to: directory.appendingPathComponent(owner.fileName), options: .atomic)
    }
  }

  func flush() { writes.sync {} }

  func tabs(for place: TerminalPlace) -> [TerminalTabItem] { drawers[place.owner]?.tabs ?? [] }

  /// Output requests can address the setup shell before the panel has ever opened.
  func activeTab(for place: TerminalPlace) -> TerminalTabItem {
    let drawer = drawers[place.owner] ?? TerminalDrawer(owner: place.owner)
    return drawer.tabs.first { $0.id == drawer.active } ?? drawer.tabs[0]
  }

  func select(_ tab: UUID, for place: TerminalPlace) {
    guard tabs(for: place).contains(where: { $0.id == tab }) else { return }
    drawers[place.owner]?.active = tab
    save(place.owner)
  }

  @discardableResult
  func addTab(for place: TerminalPlace, selecting: Bool = true) -> TerminalTabItem? {
    guard var drawer = drawers[place.owner] else { return nil }
    let previous = drawer.active
    let tab = drawer.add(owner: place.owner)
    if !selecting { drawer.active = previous }
    drawers[place.owner] = drawer
    save(place.owner)
    return tab
  }

  /// The last tab stays: closing it hides the panel instead.
  func closeTab(_ tab: TerminalTabItem, for place: TerminalPlace) {
    guard var drawer = drawers[place.owner], drawer.tabs.count > 1,
      let index = drawer.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
    let name = drawer.tabs.remove(at: index).sessionName
    if drawer.active == tab.id { drawer.active = drawer.tabs[min(index, drawer.tabs.count - 1)].id }
    drawers[place.owner] = drawer
    save(place.owner)
    guard TerminalCache.startsShells else { return }
    TerminalCache.shared.remove(name)
    Task.detached { Tmux.kill(name) }
  }

  func rename(_ tab: UUID, to title: String, for place: TerminalPlace) {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let i = tabs(for: place).firstIndex(where: { $0.id == tab }),
      tabs(for: place)[i].displayTitle != trimmed else { return }
    drawers[place.owner]?.tabs[i].title = trimmed
    save(place.owner)
  }

  func note(command: String, in tab: UUID, for place: TerminalPlace) {
    guard let i = tabs(for: place).firstIndex(where: { $0.id == tab }) else { return }
    drawers[place.owner]?.tabs[i].command = command
  }

  func mount(_ place: TerminalPlace) {
    guard mounted.first != place else { return }
    mounted.removeAll { $0.owner == place.owner }
    mounted.insert(place, at: 0)
    if mounted.count > Self.mountedLimit { mounted.removeLast(mounted.count - Self.mountedLimit) }
  }

  /// The tmux sessions of an owner's stored tabs, leaving them stored: a worktree's removal stops
  /// them first and forgets the tabs only once it has succeeded.
  func sessionNames(for owner: TerminalOwner) -> [String] {
    drawers[owner]?.tabs.map(\.sessionName) ?? []
  }

  /// Forgets an owner's tabs. Returns their sessions, which the caller ends.
  @discardableResult
  func removeAll(for owner: TerminalOwner) -> [String] {
    cancelRestore(owner)
    let names = drawers.removeValue(forKey: owner)?.tabs.map(\.sessionName) ?? []
    if let file = directory?.appendingPathComponent(owner.fileName) {
      writes.async { try? FileManager.default.removeItem(at: file) }
    }
    mounted.removeAll { $0.owner == owner }
    return names
  }

  /// `root` is a checkout that is gone; its sessions were ended before (`Tmux.folderSessions`).
  func forgetFolders(in root: String) {
    let owners = Set(drawers.keys).union(mounted.map(\.owner)).union(restores.pending.keys)
      .union(restores.failed).union([.folder(root)])
    for case .folder(let path) in owners where Git.path(path, isInside: root) {
      let owner = TerminalOwner.folder(path)
      for name in removeAll(for: owner) + [owner.sessionName] { TerminalCache.shared.remove(name) }
    }
  }
}

struct TerminalTabPanes: View {
  let place: TerminalPlace
  let visible: Bool
  private var store: TerminalTabStore { .shared }

  var body: some View {
    let active = store.activeTab(for: place).id
    ZStack {
      ForEach(store.tabs(for: place)) { tab in
        let shown = visible && tab.id == active
        TerminalPane(sessionName: tab.sessionName, cwd: place.cwd, visible: shown)
          .shown(shown)
      }
    }
  }
}

struct TerminalTabButton: View {
  let tab: TerminalTabItem
  let active: Bool
  let canClose: Bool
  let isRenaming: Bool
  @Binding var renameText: String
  let onSelect: () -> Void
  let onClose: () -> Void
  let onCloseOthers: () -> Void
  let onInsertOutput: (() -> Void)?
  let onStartRename: () -> Void
  let onCommitRename: () -> Void
  let onCancelRename: () -> Void
  @State private var hover = false
  @FocusState private var focused: Bool

  var body: some View {
    HStack(spacing: 5) {
      Image(systemName: "terminal")
        .font(.system(size: 9.5))
        .foregroundStyle(active ? Theme.accent : Theme.textMuted)
      if isRenaming {
        TextField("", text: $renameText)
          .textFieldStyle(.plain)
          .font(Theme.ui(11.5))
          .foregroundStyle(Theme.text)
          .frame(width: 90)
          .focused($focused)
          .onSubmit(onCommitRename)
          .onChange(of: focused) { wasFocused, nowFocused in
            if wasFocused && !nowFocused { onCommitRename() }
          }
          .onKeyPress(.escape) {
            onCancelRename()
            return .handled
          }
          .onAppear { focused = true }
      } else {
        Text(tab.displayTitle)
          .font(Theme.ui(11.5, active ? .medium : .regular))
          .foregroundStyle(active ? Theme.text : Theme.textDim)
          .lineLimit(1).truncationMode(.tail)
          .frame(maxWidth: 170)
          .fixedSize()
      }
      if canClose && (hover || active) {
        Button(action: onClose) {
          Image(systemName: "xmark")
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
        }
        .buttonStyle(.plain)
        .help("Close this terminal and end what runs in it")
        .accessibilityLabel("Close \(tab.displayTitle)")
      }
    }
    .padding(.horizontal, 8)
    .frame(height: 22)
    .outlined(
      active ? Theme.panel : (hover ? Theme.raised.opacity(0.6) : .clear), stroke: active ? Theme.border : .clear,
      radius: Theme.radius)
    .contentShape(Rectangle())
    .onHover { hover = $0 }
    .onTapGesture(perform: onSelect)
    // Simultaneous, so a single click doesn't wait out the double-click interval.
    .simultaneousGesture(TapGesture(count: 2).onEnded(onStartRename))
    .contextMenu {
      Button("Rename", action: onStartRename)
      Button("Insert Output into Message") { onInsertOutput?() }.disabled(onInsertOutput == nil)
      Divider()
      Button("Close", action: onClose).disabled(!canClose)
      Button("Close Other Tabs", action: onCloseOthers).disabled(!canClose)
    }
    .help(tab.displayTitle)
    .accessibilityElement(children: .contain)
    .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
    .accessibilityAction { onSelect() }
    .accessibilityAction(named: "Rename", onStartRename)
  }
}
