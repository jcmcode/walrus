import Observation
import SwiftUI
import WalrusCore

/// Whose terminals these are. A chat has its own, so two chats in one checkout don't share a
/// shell; a checkout no chat works in has them by its path.
enum TerminalOwner: Hashable {
  case thread(UUID)
  case folder(String)

  /// The tmux session of the first tab. The others add `-1`, `-2`, …
  var sessionName: String {
    switch self {
    case .thread(let id): Tmux.threadSessionName(id)
    case .folder(let path): Tmux.folderSessionName(path)
    }
  }
}

/// What the terminal panel shows: an owner's tabs, and the folder their shells start in.
struct TerminalPlace: Hashable, Identifiable {
  let owner: TerminalOwner
  let cwd: String
  var id: TerminalOwner { owner }

  init(owner: TerminalOwner, cwd: String) {
    self.owner = owner
    self.cwd = cwd
  }

  init(_ thread: ThreadInfo) { self.init(owner: .thread(thread.id), cwd: thread.cwd) }

  var thread: UUID? { if case .thread(let id) = owner { id } else { nil } }
}

struct TerminalTabItem: Identifiable, Equatable {
  let sessionName: String
  let number: Int
  /// The user's own name for it.
  var name: String?
  /// The last command Walrus ran in it, so running it again comes back here.
  var command: String?
  var id: String { sessionName }
  var title: String { name ?? command ?? "Terminal \(number)" }
}

/// The terminal panel's tabs, per chat or checkout. The shells are tmux sessions and outlive
/// the app; `adopt` finds the ones left by an earlier launch.
@MainActor
@Observable
final class TerminalTabStore {
  static let shared = TerminalTabStore()
  private var tabsByOwner: [TerminalOwner: [TerminalTabItem]] = [:]
  private var activeByOwner: [TerminalOwner: String] = [:]
  /// The places whose terminals stay mounted, newest first, so going back and forth between
  /// chats doesn't attach to their shells again each time.
  private(set) var mounted: [TerminalPlace] = []
  /// Highest number given out. Never reused: a closed tab's session may still be on its way out.
  @ObservationIgnored private var counters: [TerminalOwner: Int] = [:]
  @ObservationIgnored private var adopted: Set<TerminalOwner> = []
  static let mountedLimit = 6

  /// Read-only, so safe to call from a view's body: the first tab is there before it is stored.
  func tabs(for place: TerminalPlace) -> [TerminalTabItem] {
    if let list = tabsByOwner[place.owner], !list.isEmpty { return list }
    return [TerminalTabItem(sessionName: place.owner.sessionName, number: 1)]
  }

  func activeTab(for place: TerminalPlace) -> TerminalTabItem {
    let list = tabs(for: place)
    return list.first { $0.id == activeByOwner[place.owner] } ?? list[0]
  }

  func select(_ tab: String, for place: TerminalPlace) { activeByOwner[place.owner] = tab }

  @discardableResult
  func addTab(for place: TerminalPlace) -> TerminalTabItem {
    var list = tabs(for: place)
    let number = max(counters[place.owner] ?? 0, list.map(\.number).max() ?? 0) + 1
    counters[place.owner] = number
    let tab = TerminalTabItem(sessionName: "\(place.owner.sessionName)-\(number - 1)", number: number)
    list.append(tab)
    tabsByOwner[place.owner] = list
    activeByOwner[place.owner] = tab.id
    return tab
  }

  /// End a tab's shell and forget it. The last one stays (closing it hides the panel instead).
  func closeTab(_ tab: TerminalTabItem, for place: TerminalPlace) {
    var list = tabs(for: place)
    guard list.count > 1, let index = list.firstIndex(where: { $0.id == tab.id }) else { return }
    list.remove(at: index)
    counters[place.owner] = max(counters[place.owner] ?? 0, tab.number, list.map(\.number).max() ?? 0)
    if activeTab(for: place).id == tab.id { activeByOwner[place.owner] = list[min(index, list.count - 1)].id }
    tabsByOwner[place.owner] = list
    let name = tab.sessionName
    TerminalCache.shared.remove(name)
    Task.detached { Tmux.kill(name) }
  }

  func rename(_ tab: String, to title: String, for place: TerminalPlace) {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    edit(tab, for: place) { if $0.title != trimmed { $0.name = trimmed } }
  }

  func note(command: String, in tab: String, for place: TerminalPlace) {
    edit(tab, for: place) { $0.command = command }
  }

  private func edit(_ tab: String, for place: TerminalPlace, _ change: (inout TerminalTabItem) -> Void) {
    var list = tabs(for: place)
    guard let i = list.firstIndex(where: { $0.id == tab }) else { return }
    change(&list[i])
    tabsByOwner[place.owner] = list
  }

  /// Bring back the tabs an earlier launch left running: without this a dev server would go on
  /// with no way to reach it, and a new tab could land in its session.
  func adopt(_ place: TerminalPlace) async {
    guard TerminalCache.startsShells, !adopted.contains(place.owner) else { return }
    let sessions = await Task.detached { Tmux.sessions() }.value
    guard adopted.insert(place.owner).inserted else { return }
    var list = tabs(for: place)
    let prefix = place.owner.sessionName + "-"
    let found = sessions.filter { $0.hasPrefix(prefix) }.compactMap { Int($0.dropFirst(prefix.count)) }
      .filter { n in n > 0 && !list.contains { $0.number == n + 1 } }
    guard !found.isEmpty else { return }
    list += found.map { TerminalTabItem(sessionName: prefix + String($0), number: $0 + 1) }
    list.sort { $0.number < $1.number }
    // The tab on show stays the one on show.
    let active = activeTab(for: place).id
    tabsByOwner[place.owner] = list
    activeByOwner[place.owner] = active
  }

  /// Keep `place` mounted (`mounted`).
  func mount(_ place: TerminalPlace) {
    guard mounted.first != place else { return }
    mounted.removeAll { $0.owner == place.owner }
    mounted.insert(place, at: 0)
    if mounted.count > Self.mountedLimit { mounted.removeLast(mounted.count - Self.mountedLimit) }
  }

  /// The tmux sessions of an owner's stored tabs, leaving them stored (a worktree's removal
  /// stops them first and forgets the tabs only once it has succeeded).
  func sessionNames(for owner: TerminalOwner) -> [String] {
    (tabsByOwner[owner] ?? []).map(\.sessionName)
  }

  /// Forget an owner's tabs. Returns their sessions, which the caller ends.
  @discardableResult
  func removeAll(for owner: TerminalOwner) -> [String] {
    let names = (tabsByOwner.removeValue(forKey: owner) ?? []).map(\.sessionName)
    activeByOwner[owner] = nil
    counters[owner] = nil
    adopted.remove(owner)
    mounted.removeAll { $0.owner == owner }
    return names
  }

  /// Forget the tabs of folders at or under `root`, a checkout that is gone. Their sessions
  /// were ended before it was removed (`Tmux.folderSessions`).
  func forgetFolders(in root: String) {
    let owners = Set(tabsByOwner.keys).union(mounted.map(\.owner))
    for case .folder(let path) in owners where Git.path(path, isInside: root) {
      let owner = TerminalOwner.folder(path)
      for name in removeAll(for: owner) + [owner.sessionName] { TerminalCache.shared.remove(name) }
    }
  }
}

/// The terminals of one place, one on top of the other, the active tab on show.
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
          .opacity(shown ? 1 : 0)
          .allowsHitTesting(shown)
          .accessibilityHidden(!shown)
      }
    }
    .task(id: place.owner) { await store.adopt(place) }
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
        Text(tab.title)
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
        .accessibilityLabel("Close \(tab.title)")
      }
    }
    .padding(.horizontal, 8)
    .frame(height: 22)
    .background(
      active ? Theme.panel : (hover ? Theme.raised.opacity(0.6) : .clear),
      in: RoundedRectangle(cornerRadius: Theme.radius)
    )
    .overlay(
      RoundedRectangle(cornerRadius: Theme.radius)
        .stroke(active ? Theme.border : .clear, lineWidth: 1)
    )
    .contentShape(Rectangle())
    .onHover { hover = $0 }
    .onTapGesture(count: 2, perform: onStartRename)
    .onTapGesture(perform: onSelect)
    .help(tab.title)
    .accessibilityElement(children: .contain)
    .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
    .accessibilityAction { onSelect() }
  }
}
