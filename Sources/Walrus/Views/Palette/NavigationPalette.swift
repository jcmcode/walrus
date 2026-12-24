import AppKit
import SwiftUI
import WalrusCore

/// Command palette entries for things that otherwise need the mouse or a menu: the selected
/// thread's own actions, pane and thread navigation, and app-wide toggles. Each calls the
/// same model action as its menu item or button, so the palette can't drift from them.
/// (Opening a thread in a split is ⌘⏎ on its own palette row, see `PaletteItem.split`.)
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
    if !model.projects.isEmpty {
      add(
        "threads", model.threadsTabSelected ? "Project Chats" : "All Threads",
        subtitle: model.threadsTabSelected ? "" : "Every project's open threads in the sidebar, newest first",
        symbol: SidebarModeSwitch.threadsSymbol, tint: Theme.accent, shortcut: "⇧⌘K", search: "sessions threads recent all projects"
      ) { model.toggleThreadList() }
    }
    if let thread = model.browserThread {
      add(
        "browser", model.isBrowserShown(for: thread) ? "Hide Browser" : "Show Browser",
        subtitle: thread.title, symbol: "globe", tint: Theme.blue, shortcut: "⇧⌘O", search: "toggle web page"
      ) { model.toggleBrowser() }
    }
    if !model.projects.isEmpty, model.offersCode {
      add(
        "markdown", model.showingCode ? "Show Agents" : "Show Code",
        symbol: "curlybraces", shortcut: "⇧⌘M", search: "toggle editor view split code markdown md document plan file"
      ) { model.toggleMarkdownPanel() }
    }
    if model.showingCode {
      let maximized = model.editorMaximized
      add(
        "maximize-editor", maximized ? "Restore Editor" : "Maximize Editor",
        symbol: maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
        shortcut: "⇧⌘↩", search: "toggle expand code"
      ) { model.toggleMaximizedEditor() }
      if let panes = model.markdownDock?.panes {
        if panes.canSplit {
          add("editor-split", "Split Editor Right", symbol: "rectangle.split.2x1", shortcut: "⌘\\", search: "pane two files side by side") {
            model.splitEditor(.trailing)
          }
          add("editor-split-down", "Split Editor Down", symbol: "rectangle.split.1x2", search: "pane two files stacked") {
            model.splitEditor(.bottom)
          }
        }
        if panes.count > 1 {
          add("editor-pane-next", "Next Editor Pane", symbol: "arrow.right.square", shortcut: "⌃⌘→", search: "focus split") {
            model.stepEditorPane(by: 1)
          }
          add("editor-pane-close", "Close Editor Pane", subtitle: "Its files move to the pane beside it", symbol: "xmark.square",
              search: "split join merge") { model.markdownDock.map { $0.dissolvePane($0.panes.focused) } }
        }
      }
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
    // Panes, through the same commands as their keys (`cyclePane`, `performCloseCommand`).
    let panes = model.workspace.threadIDs.count
    if model.canStepPanes {
      add("pane-next", "Focus Next Pane", in: "Navigation", symbol: "arrow.right.square", shortcut: "⌥⌘→",
          search: "split move") { model.cyclePane(by: 1) }
      add("pane-prev", "Focus Previous Pane", in: "Navigation", symbol: "arrow.left.square", shortcut: "⌥⌘←",
          search: "split move") { model.cyclePane(by: -1) }
    }
    if model.showingCode, !model.codeHidesPanes, let active = model.workspace.active {
      add("chat-hide", "Hide Chat", in: "Navigation", symbol: "sidebar.right", search: "collapse beside code") {
        model.toggleChatBesideEditor()
      }
      add("chat-close", ChatSwitcher.closeTitle(active, in: model), in: "Navigation", symbol: "xmark.square",
          search: "end session pane beside code") { model.closeAnyPane(active) }
    }
    // Zoom and close only while the panes are what the window shows, not behind a
    // board, where ⌘W closes the window and the layout would change unseen.
    // Nor in Code view, which shows one pane already and where ⌘W may mean a file's tab.
    if model.showingWorkspace, !model.showingCode, let active = model.workspace.active, panes > 1 {
      add(
        "zoom", model.workspace.zoomed != nil ? "Restore Panes" : "Zoom Pane", in: "Navigation",
        symbol: model.workspace.zoomed != nil
          ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
        shortcut: "⇧⌘↩", search: "maximize split fullscreen"
      ) { model.toggleZoom(active) }
      // ⌘W's own rule decides what closing means for the pane (a terminal asks before ending
      // a running process, a browser is hidden, a chat leaves with its companions).
      add("pane-close", "Close Pane", in: "Navigation", symbol: "xmark.square", shortcut: "⌘W",
          search: "split hide") { model.performCloseCommand() }
    }

    // The selected thread.
    guard let thread = model.selectedThread, !thread.isHidden else { return out }
    let category = "Thread"
    if let session = model.existingSession(thread.id), session.isBusy {
      add("stop", "Stop", in: category, subtitle: thread.title, symbol: "stop.circle", tint: Theme.red, shortcut: "⌘.",
          search: "cancel interrupt") { session.cancel() }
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
    add("archive", model.archiveTitle(for: thread, verb: "Archive Thread"),
        in: category, subtitle: thread.title, symbol: "archivebox", search: "hide done") {
      model.archiveThread(thread)
    }
    add("delete", "Delete Thread…", in: category, subtitle: thread.title, symbol: "trash", tint: Theme.red,
        search: "remove") {
      askSidebar { model.threadDeleteRequest = thread.id }
    }
    return out
  }
}
