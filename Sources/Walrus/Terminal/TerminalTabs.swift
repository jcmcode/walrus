import Observation
import SwiftUI
import WalrusCore

typealias TerminalTabItem = TerminalDrawer.Tab

@MainActor
@Observable
final class TerminalTabStore {
  static let shared = TerminalTabStore()
  private var drawers: [UUID: TerminalDrawer] = [:]
  private let directory = Snapshots.isIsolatedRun ? nil : Paths.supportDir.appendingPathComponent("terminal-tabs")
  private let writes = DispatchQueue(label: "walrus.terminal-tabs", qos: .utility)

  /// Wait for the private socket before mounting any panes. Otherwise a default
  /// pane could recreate a first tab that the user closed before quitting.
  func prepare(_ thread: ThreadInfo, model: AppModel) async {
    let id = thread.id
    guard drawers[id] == nil else { return }
    guard let file = directory?.appendingPathComponent(id.uuidString + ".json") else {
      drawers[id] = TerminalDrawer(thread: id)
      return
    }
    let drawer = await Task.detached {
      TerminalDrawer.restore(thread: id, data: try? Data(contentsOf: file), sessions: Tmux.sessions())
    }.value
    guard !Task.isCancelled, drawers[id] == nil, model.isAvailable(id) else { return }
    drawers[id] = drawer
    save(id)
  }

  private func save(_ id: UUID) {
    guard let directory else { return }
    let drawer = drawers[id]
    writes.async {
      let file = directory.appendingPathComponent(id.uuidString + ".json")
      guard let drawer else { try? FileManager.default.removeItem(at: file); return }
      try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try? JSONEncoder().encode(drawer).write(to: file, options: .atomic)
    }
  }

  func flush() { writes.sync {} }

  func ready(_ id: UUID) -> Bool { drawers[id] != nil }

  func tabs(for thread: ThreadInfo, model: AppModel) -> [TerminalTabItem] {
    drawers[thread.id]?.tabs ?? TerminalDrawer(thread: thread.id).tabs
  }

  func activeID(for thread: ThreadInfo, model: AppModel) -> UUID {
    drawers[thread.id]?.active ?? thread.id
  }

  func select(_ tabID: UUID, for thread: ThreadInfo, model: AppModel) {
    drawers[thread.id]?.active = tabID
    save(thread.id)
  }

  @discardableResult
  func addTab(for thread: ThreadInfo, model: AppModel) -> TerminalTabItem {
    let id = thread.id
    let item = drawers[id, default: TerminalDrawer(thread: id)].add(thread: id)
    save(id)
    return item
  }

  func closeTab(_ tab: TerminalTabItem, for thread: ThreadInfo, model: AppModel) {
    guard var drawer = drawers[thread.id], drawer.tabs.count > 1 else {
      model.showTerminal = false
      return
    }
    drawer.tabs.removeAll { $0.id == tab.id }
    if drawer.active == tab.id { drawer.active = drawer.tabs.last!.id }
    drawers[thread.id] = drawer
    save(thread.id)
    guard !Snapshots.isIsolatedRun else { return }
    TerminalCache.shared.remove(tab.sessionName)
    Task.detached { Tmux.kill(tab.sessionName) }
  }

  func rename(_ tabID: UUID, to title: String, for thread: ThreadInfo, model: AppModel) {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let i = drawers[thread.id]?.tabs.firstIndex(where: { $0.id == tabID }) else { return }
    drawers[thread.id]?.tabs[i].title = trimmed
    save(thread.id)
  }

  func sessionNames(for threadID: UUID) -> [String] {
    drawers[threadID]?.tabs.map(\.sessionName) ?? []
  }

  func removeAll(for threadID: UUID) -> [String] {
    let names = drawers.removeValue(forKey: threadID)?.tabs.map(\.sessionName) ?? []
    save(threadID)
    return names
  }
}

/// Multiple tmux-backed Ghostty terminals for a thread, rendered as a compact tab bar.
struct TerminalTabs: View {
  let thread: ThreadInfo
  var visible: Bool = true
  @Environment(AppModel.self) private var model
  @State private var renamingID: UUID?
  @State private var renameText = ""

  private var store: TerminalTabStore { .shared }

  var body: some View {
    Group {
      if store.ready(thread.id) { drawer } else { Color.clear }
    }
    .task(id: thread.id) { await store.prepare(thread, model: model) }
  }

  private var drawer: some View {
    let tabs = store.tabs(for: thread, model: model)
    let activeID = store.activeID(for: thread, model: model)
    return VStack(spacing: 0) {
      HStack(spacing: 0) {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 2) {
            ForEach(tabs) { tab in
              TerminalTabButton(
                tab: tab,
                active: tab.id == activeID,
                canClose: tabs.count > 1,
                isRenaming: renamingID == tab.id,
                renameText: $renameText,
                onSelect: { store.select(tab.id, for: thread, model: model) },
                onClose: { store.closeTab(tab, for: thread, model: model) },
                onStartRename: {
                  renameText = tab.title
                  renamingID = tab.id
                },
                onCommitRename: {
                  store.rename(tab.id, to: renameText, for: thread, model: model)
                  renamingID = nil
                },
                onCancelRename: { renamingID = nil }
              )
            }
          }
          .padding(.horizontal, 6)
        }

        barButton("plus", help: "New terminal tab") { store.addTab(for: thread, model: model) }

        Spacer(minLength: 4)

        barButton("text.insert", help: "Insert this terminal's recent output into the thread's message") {
          model.sendTerminalOutput(of: thread)
        }
        .accessibilityLabel("Insert terminal output into the thread's message")

        Text((thread.cwd as NSString).abbreviatingWithTildeInPath)
          .font(Theme.mono(10))
          .foregroundStyle(Theme.textFaint)
          .lineLimit(1).truncationMode(.head)
          .padding(.trailing, 8)

        barButton("chevron.down", size: 10, help: "Hide terminal (⌘J)") { model.showTerminal = false }
          .padding(.trailing, 4)
      }
      .frame(height: 28)
      .background(Theme.sidebar)

      Hairline()

      ZStack {
        if Snapshots.isIsolatedRun && !TerminalModeSnapshots.liveTerminals {
          Color.clear
        } else {
          surfaces(tabs, activeID: activeID)
        }
      }
    }
  }

  private func surfaces(_ tabs: [TerminalTabItem], activeID: UUID) -> some View {
    ForEach(tabs) { tab in
      let isActive = tab.id == activeID
      TerminalPane(
        sessionName: tab.sessionName,
        cwd: thread.cwd,
        visible: visible && isActive,
        focusOnShow: true
      )
      .opacity(isActive ? 1 : 0)
      .allowsHitTesting(isActive)
      .accessibilityHidden(!isActive)
    }
  }

  /// One of the tab bar's icon buttons.
  private func barButton(
    _ symbol: String, size: CGFloat = 10.5, help: String, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: size, weight: .semibold))
        .foregroundStyle(Theme.textMuted)
        .frame(width: 24, height: 24)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help)
  }
}

private struct TerminalTabButton: View {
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
          .lineLimit(1)
      }
      if canClose && (hover || active) {
        Button(action: onClose) {
          Image(systemName: "xmark")
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
        }
        .buttonStyle(.plain)
        .help("Close terminal tab")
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
  }
}
