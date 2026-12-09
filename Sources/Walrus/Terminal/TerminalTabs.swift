import Observation
import SwiftUI
import WalrusCore

struct TerminalTabItem: Identifiable, Equatable {
  let id: UUID
  var title: String
  var sessionName: String
}

/// Persists terminal tabs per thread across thread switches during an app session.
@MainActor
@Observable
final class TerminalTabStore {
  static let shared = TerminalTabStore()
  private var tabsByThread: [UUID: [TerminalTabItem]] = [:]
  private var activeByThread: [UUID: UUID] = [:]
  private var counters: [UUID: Int] = [:]

  /// Initialize the default tab for `thread` if not yet registered. Call from lifecycle hooks,
  /// never during `View.body`.
  func ensureInitialized(for thread: ThreadInfo, model: AppModel) {
    guard tabsByThread[thread.id]?.isEmpty != false else { return }
    let first = Self.firstTab(thread, model: model)
    tabsByThread[thread.id] = [first]
    activeByThread[thread.id] = first.id
    counters[thread.id] = 1
  }

  /// Pure read-only accessor safe to call inside `View.body`.
  func tabs(for thread: ThreadInfo, model: AppModel) -> [TerminalTabItem] {
    if let existing = tabsByThread[thread.id], !existing.isEmpty { return existing }
    return [Self.firstTab(thread, model: model)]
  }

  /// The default tab shares the thread's id, so it is the same tab before and after registration.
  private static func firstTab(_ thread: ThreadInfo, model: AppModel) -> TerminalTabItem {
    TerminalTabItem(id: thread.id, title: "Terminal 1", sessionName: model.terminalSessionName(thread))
  }

  /// Pure read-only accessor safe to call inside `View.body`.
  func activeID(for thread: ThreadInfo, model: AppModel) -> UUID {
    let list = tabs(for: thread, model: model)
    if let id = activeByThread[thread.id], list.contains(where: { $0.id == id }) {
      return id
    }
    return list[0].id
  }

  func select(_ tabID: UUID, for thread: ThreadInfo, model: AppModel) {
    ensureInitialized(for: thread, model: model)
    activeByThread[thread.id] = tabID
  }

  @discardableResult
  func addTab(for thread: ThreadInfo, model: AppModel) -> TerminalTabItem {
    ensureInitialized(for: thread, model: model)
    var list = tabsByThread[thread.id] ?? []
    let next = (counters[thread.id] ?? list.count) + 1
    counters[thread.id] = next
    let item = TerminalTabItem(
      id: UUID(), title: "Terminal \(next)",
      sessionName: model.terminalSessionName(thread, tabIndex: next - 1))
    list.append(item)
    tabsByThread[thread.id] = list
    activeByThread[thread.id] = item.id
    return item
  }

  func closeTab(_ tab: TerminalTabItem, for thread: ThreadInfo, model: AppModel) {
    ensureInitialized(for: thread, model: model)
    var list = tabsByThread[thread.id] ?? []
    guard list.count > 1 else {
      model.showTerminal = false
      return
    }
    list.removeAll { $0.id == tab.id }
    tabsByThread[thread.id] = list
    if activeByThread[thread.id] == tab.id {
      activeByThread[thread.id] = list.last?.id
    }
    let name = tab.sessionName
    TerminalCache.shared.remove(name)
    Task.detached { Tmux.kill(name) }
  }

  func rename(_ tabID: UUID, to title: String, for thread: ThreadInfo, model: AppModel) {
    ensureInitialized(for: thread, model: model)
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, var list = tabsByThread[thread.id],
      let i = list.firstIndex(where: { $0.id == tabID })
    else { return }
    list[i].title = trimmed
    tabsByThread[thread.id] = list
  }

  func removeAll(for threadID: UUID) -> [String] {
    let names = (tabsByThread.removeValue(forKey: threadID) ?? []).map(\.sessionName)
    activeByThread[threadID] = nil
    counters[threadID] = nil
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
    let tabs = store.tabs(for: thread, model: model)
    let activeID = store.activeID(for: thread, model: model)
    VStack(spacing: 0) {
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

        Button {
          store.addTab(for: thread, model: model)
        } label: {
          Image(systemName: "plus")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("New terminal tab")

        Spacer(minLength: 4)

        Button {
          model.sendTerminalOutput(of: thread)
        } label: {
          Image(systemName: "text.insert")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Insert this terminal's recent output into the thread's message")
        .accessibilityLabel("Insert terminal output into the thread's message")

        Text((thread.cwd as NSString).abbreviatingWithTildeInPath)
          .font(Theme.mono(10))
          .foregroundStyle(Theme.textFaint)
          .lineLimit(1).truncationMode(.head)
          .padding(.trailing, 8)

        Button {
          model.showTerminal = false
        } label: {
          Image(systemName: "chevron.down")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Hide terminal (⌘J)")
        .padding(.trailing, 4)
      }
      .frame(height: 28)
      .background(Theme.sidebar)

      Hairline()

      ZStack {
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
    }
    .task(id: thread.id) {
      store.ensureInitialized(for: thread, model: model)
    }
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
