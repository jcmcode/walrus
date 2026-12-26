import SwiftUI
import WalrusCore

/// Palette entries for thread actions, pane/thread navigation, and app toggles. Delegates to the
/// same model actions as menus/shortcuts to avoid drift.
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
      add(
        "filter-threads", "Filter Threads",
        symbol: "line.3.horizontal.decrease.circle", shortcut: "⇧⌘F", search: "search sidebar chats"
      ) {
        model.showMainWindow()
        model.sidebarFilterRequested = true
      }
      if model.offersCode {
        add(
          "markdown-new", "New Markdown File",
          subtitle: "Write a new document beside the chat", symbol: "doc.richtext",
          search: "document md create"
        ) { model.newMarkdown() }
      }
      add(
        "markdown-open", "Open Markdown File…",
        symbol: "doc.text", search: "document md browse"
      ) { model.choosePanelDocuments() }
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
          add("editor-pane-prev", "Previous Editor Pane", symbol: "arrow.left.square", shortcut: "⌃⌘←", search: "focus split") {
            model.stepEditorPane(by: -1)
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
    if model.notifications.unread > 0 || model.hasManualUnread {
      let subtitle = model.notifications.unread > 0 ? "\(model.notifications.unread) unread" : "Clear unread marks"
      add(
        "notif-read", "Mark All Notifications Read", subtitle: subtitle,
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
    if model.projects.count >= 2 {
      add("project-next", "Next Project", in: "Navigation", symbol: "arrow.right.circle", shortcut: "⇧⌘]",
          search: "switch workspace") { model.cycleProject(by: 1) }
      add("project-prev", "Previous Project", in: "Navigation", symbol: "arrow.left.circle", shortcut: "⇧⌘[",
          search: "switch workspace") { model.cycleProject(by: -1) }
    }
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
    // Only offer pane zoom/close when panes are visible (not behind a board or in Code view,
    // where ⌘W targets the window or a file tab).
    if model.showingWorkspace, !model.showingCode, let active = model.workspace.active, panes > 1 {
      add(
        "zoom", model.workspace.zoomed != nil ? "Restore Panes" : "Zoom Pane", in: "Navigation",
        symbol: model.workspace.zoomed != nil
          ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
        shortcut: "⇧⌘↩", search: "maximize split fullscreen"
      ) { model.toggleZoom(active) }
      add("pane-close", "Close Pane", in: "Navigation", symbol: "xmark.square", shortcut: "⌘W",
          search: "split hide") { model.performCloseCommand() }
    }

    // The active chat (including when a companion terminal or browser has focus).
    guard let thread = model.activeChat, !thread.isHidden else { return out }
    let category = "Thread"
    let visible = model.visibleChat?.id == thread.id
    if let branch = thread.branch {
      add("copy-branch", "Copy Branch Name", in: category, subtitle: branch, symbol: "doc.on.doc",
          search: "git clipboard") { NSPasteboard.copyText(branch) }
    }
    if !model.isRemote(thread), model.hasExternalEditor {
      add("open-folder-external", "Open Thread Folder in External Editor", in: category,
          subtitle: thread.title, symbol: "arrow.up.forward.app",
          search: "vscode cursor zed xcode directory") { model.openFolderInExternalEditor(thread.cwd) }
    }
    if let session = model.existingSession(thread.id), session.isBusy {
      add("stop", session.canForceStop ? "Force Stop" : "Stop", in: category, subtitle: thread.title, symbol: "stop.circle", tint: Theme.red, shortcut: "⌘.",
          search: "cancel interrupt") { session.cancel() }
    }
    guard visible else { return out }
    // Rename/Delete live in the sidebar; delay 0.15s so the palette finishes closing before
    // the sidebar steals focus.
    func askSidebar(_ request: @escaping @MainActor () -> Void) {
      setSidebarVisible(true)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { request() }
    }
    if thread.archived {
      add("restore", "Restore Thread", in: category, subtitle: thread.title, symbol: "arrow.uturn.backward",
          search: "unarchive") { model.unarchiveThread(thread) }
      add("delete", "Delete Thread…", in: category, subtitle: thread.title, symbol: "trash", tint: Theme.red,
          search: "remove") {
        askSidebar { model.threadDeleteRequest = thread.id }
      }
      return out
    }
    if !thread.isSubagent {
      let unread = model[unread: thread.id]
      add("unread", unread ? "Mark as Read" : "Mark as Unread", in: category, subtitle: thread.title,
          symbol: unread ? "envelope.open" : "envelope.badge",
          search: "review later queue dot attention") { model.setManualUnread(!unread, thread: thread.id) }
      let unified = model.isUnified(thread)
      add("unified", unified ? "Switch to Agent Session" : "Switch to Unified Chat", in: category,
          subtitle: thread.title, symbol: "bubble.left.and.bubble.right",
          search: "unified chat agent session toggle") { model.setUnified(thread, !unified) }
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
