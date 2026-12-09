import AppKit
import SwiftUI
import WalrusCore

/// Command palette entries for things that otherwise need the mouse or a menu: the selected
/// thread's own actions, pane and thread navigation, and app-wide toggles. Each calls the
/// same model action as its menu item or button, so the palette can't drift from them.
@MainActor
enum NavigationPalette {
  static func items(
    model: AppModel, sidebarVisible: Bool, setSidebarVisible: @escaping @MainActor (Bool) -> Void
  ) -> [PaletteItem] {
    var out: [PaletteItem] = []
    func add(
      _ id: String, _ title: String, in category: String = "Actions", subtitle: String = "", symbol: String,
      tint: Color = Theme.textMuted, shortcut: String? = nil, search: String = "",
      action: @escaping @MainActor () -> Void
    ) {
      out.append(
        PaletteItem(
          id: "nav-" + id, category: category, title: title, subtitle: subtitle, symbol: symbol,
          tint: tint, shortcut: shortcut, searchText: search, action: action))
    }

    // App-wide.
    if let project = model.newThreadTarget {
      add(
        "board", model.kanbanProject != nil ? "Close Session Board" : "Session Board — \(project.name)",
        symbol: "rectangle.split.3x1", tint: Theme.accent, search: "kanban board sessions columns"
      ) { model.toggleSessionBoard() }
    }
    if let thread = model.browserThread {
      add(
        "browser", model.isBrowserShown(for: thread) ? "Hide Browser" : "Show Browser",
        subtitle: thread.title, symbol: "globe", tint: Theme.blue, shortcut: "⇧⌘O", search: "toggle web page"
      ) { model.toggleBrowser() }
    }
    add(
      "sidebar", sidebarVisible ? "Collapse Sidebar" : "Expand Sidebar", symbol: "sidebar.left",
      shortcut: "⌃⌘S", search: "toggle hide show"
    ) { setSidebarVisible(!sidebarVisible) }
    add("theme-next", "Next Theme", symbol: "paintpalette", shortcut: "⌃⌘T", search: "appearance color") {
      model.cycleTheme(by: 1)
    }
    add("theme-prev", "Previous Theme", symbol: "paintpalette", shortcut: "⌃⇧⌘T", search: "appearance color") {
      model.cycleTheme(by: -1)
    }
    add("note-open", "Open Note…", symbol: "note.text", search: "markdown scratchpad") { model.openNote() }
    add("term-reload", "Reload Terminal Config", symbol: "arrow.clockwise", search: "ghostty terminal.conf") {
      TerminalCache.shared.reloadConfig()
    }
    if model.notifications.unread > 0 {
      add(
        "notif-read", "Mark All Notifications Read", subtitle: "\(model.notifications.unread) unread",
        symbol: "bell.badge", search: "clear unread"
      ) { model.markAllNotificationsRead() }
    }
    let updater = AppUpdater.shared
    if updater.isAvailable && updater.canCheckForUpdates {
      add("update", "Check for Updates…", symbol: "arrow.down.circle", search: "upgrade version sparkle") {
        updater.checkForUpdates()
      }
    }

    // Moving around.
    // Listed by the same rule that enables the menu items and the keys (`canNavigate`).
    if model.canNavigate(.cycle(1), from: .palette) {
      add("thread-next", "Next Thread", in: "Navigation", symbol: "chevron.down", shortcut: "⌃⇥") {
        model.cycleThread(by: 1)
      }
    }
    if model.canNavigate(.cycle(-1), from: .palette) {
      add("thread-prev", "Previous Thread", in: "Navigation", symbol: "chevron.up", shortcut: "⌃⇧⇥") {
        model.cycleThread(by: -1)
      }
    }
    if model.canNavigate(.attention, from: .palette), let next = model.nextAttentionThread,
      let thread = model.threadInfo(for: next)
    {
      add("attention", "Next Thread Needing Attention", in: "Navigation", subtitle: thread.title,
        symbol: "exclamationmark.bubble", tint: Theme.amber, shortcut: "⇧⌘J",
        search: "waiting permission error unread"
      ) { model.jumpToNextAttention() }
    }
    let directions: [(PaneEdge, String, String, String)] = [
      (.leading, "Left", "arrow.left", "⌥⌘←"), (.trailing, "Right", "arrow.right", "⌥⌘→"),
      (.top, "Up", "arrow.up", "⌥⌘↑"), (.bottom, "Down", "arrow.down", "⌥⌘↓"),
    ]
    for (edge, name, symbol, shortcut) in directions where model.canNavigate(.focus(edge), from: .palette) {
      add("focus-\(name)", "Focus Pane \(name)", in: "Navigation", symbol: symbol, shortcut: shortcut, search: "split move") {
        model.focusPane(toward: edge)
      }
    }

    // Panes: only while they are what the window shows, not behind the Session Board.
    if model.showingWorkspace, let active = model.selection, model.workspace.threadIDs.count > 1 {
      add(
        "zoom", model.workspace.zoomed != nil ? "Restore Panes" : "Zoom Pane", in: "Navigation",
        symbol: model.workspace.zoomed != nil
          ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
        shortcut: "⇧⌘↩", search: "maximize split fullscreen"
      ) { model.toggleZoom(active) }
    }
    if model.canNavigate(.closePane, from: .palette) {
      add("pane-close", "Close Pane", in: "Navigation", subtitle: "Keeps the thread", symbol: "xmark.square",
        shortcut: "⇧⌘W", search: "split hide"
      ) { model.closeActivePane() }
    }

    // The selected thread.
    guard let thread = model.selectedThread, !thread.isHidden else { return out }
    let category = "Thread"
    if let session = model.existingSession(thread.id), session.isBusy {
      add("stop", "Stop", in: category, subtitle: thread.title, symbol: "stop.circle", tint: Theme.red, shortcut: "⌘.",
          search: "cancel interrupt") { session.cancel() }
    }
    // Opens another thread beside this one, as the sidebar's "Open in Split" does: the
    // project's most recent thread that isn't already on screen. Not behind the Session
    // Board or another view covering the panes, where the split would change unseen.
    let shown = Set(model.workspace.threadIDs)
    if model.showingWorkspace, let project = model.project(for: thread),
      let other = model.threads(in: project).filter({ !shown.contains($0.id) && model.canPlace($0.id) })
        .max(by: { $0.updated < $1.updated })
    {
      add("split-right", "Split Right", in: category, subtitle: "Opens “\(other.title)” beside this thread",
          symbol: "rectangle.split.2x1", search: "pane side by side") {
        _ = model.placeThread(other.id, beside: thread.id, edge: .trailing)
      }
      add("split-below", "Split Below", in: category, subtitle: "Opens “\(other.title)” below this thread",
          symbol: "rectangle.split.1x2", search: "pane stack") {
        _ = model.placeThread(other.id, beside: thread.id, edge: .bottom)
      }
    }
    guard !thread.archived else { return out }
    // Rename and Delete belong to the sidebar (its inline editor, its confirmation dialog),
    // so it has to be showing. Wait for the palette to finish closing, or the title field
    // would fight the palette's search field for focus.
    func askSidebar(_ request: @escaping @MainActor () -> Void) {
      setSidebarVisible(true)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { request() }
    }
    add("rename", "Rename Thread…", in: category, subtitle: thread.title, symbol: "pencil", search: "title") {
      askSidebar { model.threadRenameRequest = thread.id }
    }
    add("archive", "Archive Thread", in: category, subtitle: thread.title, symbol: "archivebox", search: "hide done") {
      model.archiveThread(thread)
    }
    add("delete", "Delete Thread…", in: category, subtitle: thread.title, symbol: "trash", tint: Theme.red,
        search: "remove") {
      askSidebar { model.threadDeleteRequest = thread.id }
    }
    return out
  }
}
