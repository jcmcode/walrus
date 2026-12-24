import AppKit
import GhosttyTerminal
import SwiftUI
import WalrusCore

// Terminals and editors that aren't threads. They open as panes ("tabs") in the active
// project's workspace, are listed in the sidebar, and can pop out into their own window
// and dock back.

/// What a scratch pane shows. Also the value of its window when popped out.
enum ScratchItem: Codable, Hashable {
  case terminal(id: UUID, cwd: String)
  /// `path == nil` is a note kept in Walrus's notes folder.
  case editor(id: UUID, path: String?)

  static let windowID = "scratch"

  var id: UUID {
    switch self {
    case .terminal(let id, _), .editor(let id, _): id
    }
  }

  var isTerminal: Bool { if case .terminal = self { true } else { false } }
}

struct ScratchEntry: Codable, Identifiable, Equatable {
  var item: ScratchItem
  /// The project whose workspace shows it (nil only when there were no projects).
  var projectID: UUID?
  var title: String
  /// Popped out into its own window instead of a workspace pane.
  var windowed: Bool
  /// The chat this terminal was opened beside (⌘T). The layout's `owners` decides where it is
  /// shown; this copy travels with the entry so the sidebar can leave it out and so a terminal
  /// whose chat is gone (deleted, or archived across a relaunch) can be found and ended.
  /// Cleared when it pops out into a window. Absent in older files.
  var ownerThread: UUID? = nil
  var id: UUID { item.id }
}

/// Open terminals and editors, persisted so panes and windows come back after relaunch.
@MainActor
@Observable
final class ScratchStore {
  static let shared = ScratchStore(
    fileURL: Snapshots.isIsolatedRun ? nil : Paths.supportDir.appendingPathComponent("scratch.json"))

  private(set) var entries: [ScratchEntry] = []
  /// Live terminal titles from tmux ("npm · walrus"); not persisted.
  private var liveTitles: [UUID: String] = [:]

  /// Isolated runs keep scratch entries in memory, including during workspace restoration.
  private let fileURL: URL?
  private let writeQueue = DispatchQueue(label: "walrus.scratch-store", qos: .utility)

  private init(fileURL: URL?) {
    self.fileURL = fileURL
    if let fileURL, let data = try? Data(contentsOf: fileURL),
      let saved = try? JSONDecoder().decode([ScratchEntry].self, from: data)
    {
      entries = saved
    }
  }

  func entry(_ id: UUID) -> ScratchEntry? { entries.first { $0.id == id } }
  func isDocked(_ id: UUID) -> Bool { entry(id).map { !$0.windowed && $0.projectID != nil } ?? false }
  func dockedProject(_ id: UUID) -> UUID? { entry(id).flatMap { $0.windowed ? nil : $0.projectID } }

  var dockedIDsByProject: [UUID: Set<UUID>] {
    var out: [UUID: Set<UUID>] = [:]
    for e in entries where !e.windowed { if let p = e.projectID { out[p, default: []].insert(e.id) } }
    return out
  }

  func title(_ id: UUID) -> String {
    if let live = liveTitles[id], !live.isEmpty { return live }
    return entry(id)?.title ?? ""
  }

  func setLiveTitle(_ id: UUID, _ title: String) {
    if liveTitles[id] != title { liveTitles[id] = title }
  }

  func add(_ entry: ScratchEntry) {
    entries.removeAll { $0.id == entry.id }
    entries.append(entry)
    save()
  }

  func update(_ id: UUID, _ change: (inout ScratchEntry) -> Void) {
    guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
    var e = entries[i]
    change(&e)
    guard e != entries[i] else { return }
    entries[i] = e
    save()
  }

  func remove(_ id: UUID) {
    entries.removeAll { $0.id == id }
    liveTitles[id] = nil
    save()
  }

  private func save() {
    guard let fileURL else { return }
    let snapshot = entries
    writeQueue.async {
      try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: fileURL, options: .atomic) }
    }
  }

  /// Drain queued scratch index writes before the app exits.
  func flush() { writeQueue.sync {} }
}

@MainActor
enum ScratchWindows {
  /// Set while the app quits, so closing windows doesn't end their shells or notes.
  static var terminating = false

  nonisolated static let sessionPrefix = "s-"

  nonisolated static func sessionName(_ id: UUID) -> String {
    Tmux.sessionName(sessionPrefix + id.uuidString.lowercased())
  }

  nonisolated static var notesDir: URL { Paths.supportDir.appendingPathComponent("notes") }

  /// Captured from the main window so model code can open windows.
  static var openWindowAction: OpenWindowAction?

  /// Popped-out windows by entry id.
  private static var windows: [UUID: WeakWindow] = [:]
  private struct WeakWindow { weak var window: NSWindow? }
  /// The window the next terminal window joins as a tab (⌘T from a terminal window).
  private static weak var tabParent: NSWindow?

  static func window(for id: UUID) -> NSWindow? { windows[id]?.window }

  /// The popped-out terminal that's key, if any (⌘T then opens a tab in its window).
  static var keyTerminal: ScratchEntry? {
    guard let key = NSApp.keyWindow else { return nil }
    return ScratchStore.shared.entries.first { $0.item.isTerminal && $0.windowed && window(for: $0.id) === key }
  }

  static func openWindow(for item: ScratchItem, tabbingInto parent: NSWindow? = nil) {
    tabParent = parent
    if let w = window(for: item.id) {
      w.makeKeyAndOrderFront(nil)
    } else {
      openWindowAction?(id: ScratchItem.windowID, value: item)
    }
  }

  fileprivate static func attach(_ window: NSWindow, id: UUID, terminal: Bool) {
    window.titlebarAppearsTransparent = true
    window.backgroundColor = windowBackground(terminal: terminal)
    window.tabbingIdentifier = terminal ? "walrus.terminal" : "walrus.editor"
    windows = windows.filter { $0.value.window != nil }
    windows[id] = WeakWindow(window: window)
    if let parent = tabParent, parent !== window, parent.isVisible {
      parent.addTabbedWindow(window, ordered: .above)
      window.makeKeyAndOrderFront(nil)
    }
    tabParent = nil
  }

  /// Opaque window fill for the current theme (glass palettes have translucent colors,
  /// and these windows stay opaque).
  fileprivate static func windowBackground(terminal: Bool) -> NSColor {
    let c = NSColor(terminal ? Theme.bg : Theme.sidebar)
    return (c.usingColorSpace(.sRGB) ?? c).withAlphaComponent(1)
  }

  /// The user closed a popped-out window: that ends the terminal or closes the note.
  fileprivate static func windowClosed(_ id: UUID) {
    guard !terminating, let entry = ScratchStore.shared.entry(id), entry.windowed else { return }
    AppModel.shared.discardScratch(entry)
  }

  /// Drop tabs of deleted projects, end chat terminals whose chat is gone, and kill scratch
  /// shells nothing refers to any more.
  static func reapOrphans() {
    let model = AppModel.shared
    let projects = Set(model.projects.map(\.id))
    for entry in ScratchStore.shared.entries where entry.projectID.map({ !projects.contains($0) }) ?? false {
      model.discardScratch(entry)
    }
    reapCompanions(model)
    let keep = Set(ScratchStore.shared.entries.filter(\.item.isTerminal).map { sessionName($0.id) })
      .union(TerminalCache.shared.states.keys)
    Task.detached(priority: .utility) {
      let r = Shell.run(["tmux", "-L", Tmux.socket, "list-sessions", "-F", "#{session_name}"])
      guard r.ok else { return }
      for name in r.stdout.split(separator: "\n").map(String.init)
      where name.hasPrefix(sessionPrefix) && !keep.contains(name) {
        Tmux.kill(name)
      }
    }
  }

  /// A chat's terminal lives on screen beside the chat or stashed with it, and only ends when the
  /// chat is deleted. Saved layouts drop what they hold for a chat that isn't offered on
  /// relaunch (an archived one), so an archived chat's terminals stay in the scratch store with
  /// `ownerThread` set and `unarchiveThread` puts them back. One whose chat is still around but
  /// which no layout knows (an older build's state) is queued with that chat, never docked on
  /// screen. One left on screen without its (unarchived) chat becomes a project terminal, listed
  /// in the sidebar again. Only a terminal whose chat no longer exists is ended.
  static func reapCompanions(_ model: AppModel) {
    let reachable = model.spaces.allPaneIDs
    var requeued = false
    for entry in ScratchStore.shared.entries where !entry.windowed {
      guard let ownerID = entry.ownerThread else { continue }
      guard let owner = model.threadInfo(for: ownerID) else {
        model.discardScratch(entry)
        continue
      }
      if owner.archived { continue }
      if reachable.contains(entry.id) {
        if model.spaces.owner(of: entry.id) == nil {
          ScratchStore.shared.update(entry.id) { $0.ownerThread = nil }
        }
      } else if owner.projectID == entry.projectID {
        if model.reattachCompanion(entry.id, to: owner) { requeued = true }
      } else {
        // Its chat moved out of the project: keep the shell as a project terminal.
        ScratchStore.shared.update(entry.id) { $0.ownerThread = nil }
      }
    }
    if requeued { model.persist() }
    model.refreshStashedTerminals()  // store-only changes (an archived chat's terminals)
  }

  static func chooseFiles(in directory: URL? = nil) -> [URL] {
    let panel = NSOpenPanel()
    panel.directoryURL = directory
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = true
    panel.prompt = "Open"
    return panel.runModal() == .OK ? panel.urls : []
  }
}

// MARK: - Model actions

extension AppModel {
  /// ⌘T and the top bar's terminal button. With a chat in focus (or one of its companion panes)
  /// the new shell opens beside that chat, in its directory, and belongs to it: it leaves and
  /// comes back with the chat, in Chat and Terminal UI mode alike. Each press adds another.
  /// Without a chat it is a project terminal split beside the active pane, and from a
  /// popped-out terminal window it is a tab of that window.
  func newTerminal() {
    if let key = ScratchWindows.keyTerminal, let window = ScratchWindows.window(for: key.id) {
      let item = ScratchItem.terminal(id: UUID(), cwd: Paths.home)
      ScratchStore.shared.add(ScratchEntry(item: item, projectID: key.projectID, title: "Terminal", windowed: true))
      ScratchWindows.openWindow(for: item, tabbingInto: window)
      return
    }
    // Settings or a note window in front: ⌘T still means a terminal in the workspace, so bring
    // the main window forward (not past a sheet, which is waiting on the user).
    if !isMainWindowKey {
      guard mainWindow?.attachedSheet == nil else { return }
      showMainWindow()
    }
    if let thread = companionOwner {
      // A terminal of this chat already on screen but not in focus: go to it rather than add.
      if let terminal = unfocusedTerminal(of: thread) {
        focusPane(terminal)
      } else {
        openTerminal(beside: thread)
      }
    } else {
      newProjectTerminal()
    }
  }

  /// A terminal that belongs to `thread`, split beside its chat (opening the chat if needed).
  func openTerminal(beside thread: ThreadInfo) {
    // No shell in a folder that isn't there (tmux would start it in the home folder), or in
    // one on its way out: like the terminal panel (`openTerminalPanel`).
    // Nor in a remote thread's: `companionOwner` offers none, this holds for any caller.
    if refusesRemote(isRemote(thread)) { return }
    guard !worktreeUnavailable(thread.id) else { return NSSound.beep() }
    openTerminal(beside: thread, cwd: thread.cwd)
  }

  @discardableResult
  private func openTerminal(beside thread: ThreadInfo, cwd: String) -> UUID {
    let item = ScratchItem.terminal(id: UUID(), cwd: cwd)
    ScratchStore.shared.add(ScratchEntry(
      item: item, projectID: thread.projectID, title: (cwd as NSString).lastPathComponent,
      windowed: false, ownerThread: thread.id))
    attachCompanion(item.id, to: thread)
    return item.id
  }

  /// A new terminal in `cwd`: beside the chat in front when it works in that folder, else a
  /// terminal of the project (a window when there is none).
  func openTerminal(in cwd: String) -> UUID {
    if let thread = companionOwner, !worktreeUnavailable(thread.id), Git.path(thread.cwd, isInside: cwd) {
      return openTerminal(beside: thread, cwd: cwd)
    }
    revealPanes()
    let item = ScratchItem.terminal(id: UUID(), cwd: cwd)
    openScratch(item, title: (cwd as NSString).lastPathComponent)
    return item.id
  }

  /// A terminal of the project rather than of a chat (sidebar's Terminals & Notes section): it
  /// stays on screen when the chat beside it changes. A general-purpose shell, so it starts in
  /// the home directory rather than following whichever chat or terminal happens to be focused.
  func newProjectTerminal() {
    openScratch(.terminal(id: UUID(), cwd: Paths.home), title: "Terminal")
  }

  func newNote() {
    openScratch(.editor(id: UUID(), path: nil), title: "Untitled Note")
  }

  func openInEditor() {
    for url in ScratchWindows.chooseFiles() { openInEditor(url) }
  }

  func openNote() {
    for url in ScratchWindows.chooseFiles(in: ScratchWindows.notesDir) { openInEditor(url) }
  }

  /// Open a file (or a saved note) in an editor tab, or show the one already editing it.
  func openInEditor(_ url: URL) {
    let target = url.standardizedFileURL
    let store = ScratchStore.shared
    if target.deletingLastPathComponent() == ScratchWindows.notesDir.standardizedFileURL,
      let id = UUID(uuidString: target.deletingPathExtension().lastPathComponent)
    {
      if store.entry(id) != nil { showScratch(id); return }
      let title = (try? String(contentsOf: target, encoding: .utf8)).map(ScratchDocument.noteTitle) ?? "Note"
      openScratch(.editor(id: id, path: nil), title: title)
      return
    }
    if let existing = store.entries.first(where: {
      if case .editor(_, let p?) = $0.item { return URL(fileURLWithPath: p).standardizedFileURL == target }
      return false
    }) {
      showScratch(existing.id)
      return
    }
    openScratch(.editor(id: UUID(), path: target.path), title: target.lastPathComponent)
  }

  /// Add a scratch pane to the active project's workspace (a window when there's no project).
  /// A terminal splits beside the active pane so the chat you were in stays on screen; a note or
  /// file takes the active pane's place like opening a thread.
  func openScratch(_ item: ScratchItem, title: String) {
    let project = activeProjectID
    ScratchStore.shared.add(ScratchEntry(item: item, projectID: project, title: title, windowed: project == nil))
    if let project {
      if item.isTerminal {
        dockBesideActive(item.id, in: project)
      } else {
        showMainWindow()
        selection = item.id
      }
    } else {
      ScratchWindows.openWindow(for: item)
    }
  }

  /// Bring a terminal or note forward: its window, else its pane (switching project, and
  /// bringing a chat's own terminal back together with that chat).
  func showScratch(_ id: UUID) {
    guard let entry = ScratchStore.shared.entry(id) else { return }
    if entry.windowed {
      ScratchWindows.openWindow(for: entry.item)
    } else {
      showMainWindow()
      showPane(id)
    }
  }

  /// Close for good: end the shell, or close the editor (its text is already saved).
  func closeScratch(_ id: UUID) {
    guard let entry = ScratchStore.shared.entry(id) else { return }
    if entry.windowed, let window = ScratchWindows.window(for: id) {
      window.close()  // → windowClosed → discardScratch
    } else {
      discardScratch(entry)
    }
  }

  /// The ✕ on a terminal pane (and ⌘W): ask before ending a terminal that is running
  /// something other than its shell (a dev server, an editor, an agent). The tmux query runs off
  /// the main thread with a short timeout; when tmux can't say, the terminal just closes.
  /// A repeat while one is in flight (a double click, ⌘W held) is ignored, and a terminal that
  /// went away during the query gets no alert.
  func requestCloseScratch(_ id: UUID) {
    guard let entry = ScratchStore.shared.entry(id), entry.item.isTerminal else { return closeScratch(id) }
    guard pendingScratchCloses.insert(id).inserted else { return }
    let name = ScratchWindows.sessionName(id)
    Task {
      defer { pendingScratchCloses.remove(id) }
      let command = await Task.detached(priority: .userInitiated) { Tmux.foregroundCommand(name, timeout: 0.5) }.value
      guard ScratchStore.shared.entry(id) != nil else { return }
      guard let command, !Tmux.isShell(command) else { return closeScratch(id) }
      let alert = NSAlert()
      alert.alertStyle = .warning
      alert.messageText = "End the running process “\(command)”?"
      alert.informativeText = "Closing this terminal ends its shell and everything running in it."
      alert.addButton(withTitle: "End Terminal")
      alert.addButton(withTitle: "Cancel")
      if alert.runModal() == .alertFirstButtonReturn { closeScratch(id) }
    }
  }

  func discardScratch(_ entry: ScratchEntry) {
    ScratchStore.shared.remove(entry.id)
    if !entry.windowed { removeFromWorkspace(entry.id) }
    if entry.item.isTerminal {
      let name = ScratchWindows.sessionName(entry.id)
      TerminalCache.shared.remove(name)
      Task.detached { Tmux.kill(name) }
    }
  }

  /// Move a pane into its own window. A chat's terminal stops belonging to the chat: it is a
  /// window of its own now, and docks back as a project terminal.
  func popOutScratch(_ id: UUID) {
    guard let entry = ScratchStore.shared.entry(id), !entry.windowed else { return }
    ScratchStore.shared.update(id) {
      $0.windowed = true
      $0.ownerThread = nil
    }
    removeFromWorkspace(id)  // also forgets its owner in the layout
    // Let the pane unmount before the window mounts the same terminal surface.
    DispatchQueue.main.async { ScratchWindows.openWindow(for: entry.item) }
  }

  /// Move a popped-out window back into the workspace as a pane.
  func dockScratch(_ id: UUID) {
    // A window outlives its project: one whose project was removed docks into the active one.
    let known = Set(projects.map(\.id))
    guard let entry = ScratchStore.shared.entry(id), entry.windowed,
      let project = entry.projectID.flatMap({ known.contains($0) ? $0 : nil }) ?? activeProjectID
    else { return }
    ScratchStore.shared.update(id) {
      $0.windowed = false
      $0.projectID = project
    }
    ScratchWindows.window(for: id)?.close()  // no longer windowed: closing keeps it
    DispatchQueue.main.async {
      // Discarded meanwhile (its project was removed and reaped, say): nothing to show.
      guard ScratchStore.shared.entry(id) != nil else { return }
      // The window is already gone, so a project removed in the meantime mustn't leave the
      // terminal nowhere: it docks into the active project instead, or, with none, gets its
      // window back.
      let known = Set(self.projects.map(\.id))
      guard let project = known.contains(project) ? project : self.activeProjectID.flatMap({ known.contains($0) ? $0 : nil })
      else {
        ScratchStore.shared.update(id) { $0.windowed = true }
        ScratchWindows.openWindow(for: entry.item)
        return
      }
      ScratchStore.shared.update(id) { $0.projectID = project }
      // A terminal splits beside what's on screen, like a new one; a note takes the pane.
      if entry.item.isTerminal {
        self.dockBesideActive(id, in: project)
      } else {
        self.showMainWindow()
        self.selection = id
      }
    }
  }
}

/// Opening the palette loads titles off the main thread. Only its 50 newest notes need a read.
enum ScratchNotes {
  struct Note: Sendable {
    let url: URL
    let title: String
    let modified: Date
  }

  @concurrent static func recent() async -> [Note] {
    let urls = (try? FileManager.default.contentsOfDirectory(
      at: ScratchWindows.notesDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    var files: [(url: URL, modified: Date)] = []
    for url in urls where url.pathExtension == "md" {
      guard !Task.isCancelled else { return [] }
      let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
      files.append((url, values?.contentModificationDate ?? .distantPast))
    }
    return files.sorted { $0.modified > $1.modified }.prefix(50).compactMap { url, modified in
      guard !Task.isCancelled else { return nil }
      let head = (try? FileHandle(forReadingFrom: url)).flatMap { h in
        defer { try? h.close() }
        return try? h.read(upToCount: 512)
      }
      let text = head.map { String(decoding: $0, as: UTF8.self) } ?? ""
      return Note(url: url, title: ScratchDocument.noteTitle(text), modified: modified)
    }
  }
}

// MARK: - Hosts

/// Where a scratch view is shown, which decides its chrome.
enum ScratchContext: Equatable {
  case pane(active: Bool, multiple: Bool, zoomed: Bool)
  case window

  var isWindow: Bool { self == .window }
  /// Keyboard shortcuts and focus belong to the active pane only.
  var takesShortcuts: Bool {
    if case .pane(let active, _, _) = self { return active }
    return true
  }
}

/// A terminal or editor inside a workspace pane.
struct ScratchPaneView: View {
  let id: UUID
  let context: ScratchContext

  var body: some View {
    if let entry = ScratchStore.shared.entry(id) {
      ScratchContent(entry: entry, context: context)
    }
  }
}

/// Root of a popped-out window.
struct ScratchWindowView: View {
  @Binding var item: ScratchItem?
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    Group {
      if let item, let entry = ScratchStore.shared.entry(item.id), entry.windowed {
        ScratchContent(entry: entry, context: .window)
          // The window's restored value follows Save As.
          .onChange(of: entry.item) { _, new in self.item = new }
      } else {
        Theme.bg
      }
    }
    .onAppear {
      guard let item else { return }
      let store = ScratchStore.shared
      if let entry = store.entry(item.id) {
        // Restored after it was docked or closed elsewhere: this window is stale.
        if !entry.windowed { dismiss() }
      } else {
        // A window from before scratch panes existed: adopt it.
        store.add(ScratchEntry(item: item, projectID: model.activeProjectID, title: "", windowed: true))
      }
    }
  }
}

private struct ScratchContent: View {
  let entry: ScratchEntry
  let context: ScratchContext

  var body: some View {
    switch entry.item {
    case .terminal(let id, let cwd):
      ScratchTerminalView(id: id, cwd: cwd, context: context)
    case .editor(let id, let path):
      ScratchEditorView(id: id, path: path, context: context)
        .id(path ?? id.uuidString)  // Save As remounts on the new file
    }
  }
}

// MARK: - Chrome

/// One of a pane bar's own trailing buttons.
struct PaneBarAction {
  let symbol: String
  let help: String
  let run: () -> Void
}

/// The bar on top of a scratch or browser pane (or editor window): icon, title, status, actions.
/// In a pane it doubles as the drag handle for splitting, like a thread's pane header.
struct ScratchBar<Status: View, Controls: View>: View {
  @Environment(AppModel.self) private var model
  let id: UUID
  let symbol: String
  let title: String
  var detail: String? = nil
  let context: ScratchContext
  /// The buttons after zoom. Nil means a scratch pane's own: pop out and close, or dock back.
  var actions: [PaneBarAction]? = nil
  @ViewBuilder var status: Status
  @ViewBuilder var controls: Controls
  @State private var hovered = false

  /// The active pane, or a window (always active).
  private var active: Bool { context.takesShortcuts }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        HStack(spacing: 7) {
          Image(systemName: symbol)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(active ? Theme.accent : Theme.textMuted)
            .frame(width: 14)
          Text(title)
            .font(Theme.ui(12, active ? .semibold : .medium))
            .foregroundStyle(active ? Theme.text : Theme.textDim)
            .lineLimit(1).truncationMode(.tail)
            .layoutPriority(1)
          if let detail {
            Text(detail)
              .font(Theme.mono(10))
              .foregroundStyle(Theme.textFaint)
              .lineLimit(1).truncationMode(.head)
              .help(detail)
          }
          status
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .modifier(PaneDragAndZoom(id: id, title: title, context: context))
        .layoutPriority(1)
        PaneBarDragFill(id: id, title: title, context: context)

        controls
        if case .pane(_, let multiple, let zoomed) = context, multiple || zoomed {
          barButton(zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    help: zoomed ? "Restore split (⇧⌘↩)" : "Zoom pane (⇧⌘↩)") { model.toggleZoom(id) }
        }
        ForEach(actions ?? scratchActions, id: \.symbol) { barButton($0.symbol, help: $0.help, action: $0.run) }
      }
      .padding(.leading, 10).padding(.trailing, 5)
      .frame(height: 29)
      .background(active && !context.isWindow ? Theme.panel : Theme.sidebar)
      .background(PaneBarMarker())
      .overlay(alignment: .top) {
        if !context.isWindow && active { Rectangle().fill(Theme.accent).frame(height: 2) }
      }
      Hairline()
    }
    .onHover { hovered = $0 }
    .contextMenu {
      if case .pane(_, let multiple, let zoomed) = context {
        PaneBarMenu(id: id, multiple: multiple, zoomed: zoomed)
      }
    }
  }

  private var scratchActions: [PaneBarAction] {
    if context.isWindow {
      return [
        PaneBarAction(symbol: "dock.arrow.down.rectangle", help: "Move back into the main window") {
          model.dockScratch(id)
        }
      ]
    }
    return [
      PaneBarAction(symbol: "macwindow.badge.plus", help: "Open in a separate window") { model.popOutScratch(id) },
      PaneBarAction(symbol: "xmark", help: "Close") { model.requestCloseScratch(id) },
    ]
  }

  private func barButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(Theme.textMuted)
        .frame(width: 22, height: 20)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .opacity(hovered || active ? 1 : 0.45)
    .help(help)
    .accessibilityLabel(help)
  }
}

/// "🔗 Chat title" in a chat terminal's bar: which chat it leaves and returns with. Clicking it
/// focuses that chat.
private struct CompanionOwnerChip: View {
  @Environment(AppModel.self) private var model
  let owner: ThreadInfo

  var body: some View {
    Button {
      // Never reopen a chat that was archived or deleted since this bar was drawn.
      guard let current = model.threadInfo(for: owner.id), !current.archived else { return NSSound.beep() }
      model.showPane(owner.id)
    } label: {
      HStack(spacing: 3) {
        Image(systemName: "link").font(.system(size: 8.5, weight: .semibold))
        Text(owner.title).font(Theme.ui(11)).lineLimit(1).truncationMode(.tail)
      }
      .foregroundStyle(Theme.textFaint)
      .padding(.horizontal, 5).padding(.vertical, 2)
      .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.corner(4)))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("Belongs to “\(owner.title)”: it leaves and comes back with that chat. Click to focus the chat.")
  }
}

/// The blank rest of a terminal, note or browser bar. In a split (or zoomed) it drags the pane
/// like the title, and double-click zooms. Alone in the main window, or in a window of its own,
/// there is nowhere to drop it, so it moves the window instead.
struct PaneBarDragFill: View {
  let id: UUID
  let title: String
  let context: ScratchContext

  var body: some View {
    Group {
      if case .pane(_, let multiple, let zoomed) = context, multiple || zoomed {
        Color.clear.contentShape(Rectangle())
          .modifier(PaneDragAndZoom(id: id, title: title, context: context))
      } else {
        WindowDragArea()
      }
    }
    .frame(minWidth: 6, maxWidth: .infinity, maxHeight: .infinity)
  }
}

/// Moves the window when dragged (a pane bar with no pane drag to start).
private struct WindowDragArea: NSViewRepresentable {
  final class DragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
  }

  func makeNSView(context: Context) -> DragView { DragView() }
  func updateNSView(_ view: DragView, context: Context) {}
}

/// Drag a pane by its bar's title to move or swap it, double-click to zoom, like thread pane
/// headers. Shared with the browser pane. The blank rest of the bar is `PaneBarDragFill`.
struct PaneDragAndZoom: ViewModifier {
  @Environment(AppModel.self) private var model
  let id: UUID
  let title: String
  let context: ScratchContext

  func body(content: Content) -> some View {
    if case .pane(_, let multiple, let zoomed) = context {
      content
        .onTapGesture(count: 2) { if multiple || zoomed { model.toggleZoom(id) } }
        .sessionDraggable(id: id, title: title)
    } else {
      content
    }
  }
}

// MARK: - Terminal

private struct ScratchTerminalView: View {
  let id: UUID
  let cwd: String
  let context: ScratchContext
  @Environment(AppModel.self) private var model

  private var name: String { ScratchWindows.sessionName(id) }
  private var title: String {
    let t = ScratchStore.shared.title(id)
    return t.isEmpty ? (cwd as NSString).lastPathComponent : t
  }

  /// The chat this terminal belongs to. Read from the entry, not the layout, so the pane
  /// doesn't re-render on every navigation (the two agree: see `ScratchEntry.ownerThread`).
  private var owner: ThreadInfo? {
    ScratchStore.shared.entry(id)?.ownerThread.flatMap { model.threadInfo(for: $0) }
  }

  var body: some View {
    let owner = owner
    VStack(spacing: 0) {
      if !context.isWindow {
        ScratchBar(
          id: id, symbol: "terminal", title: title,
          // A chat's terminal starts in the chat's directory: name the chat instead.
          detail: owner == nil ? (cwd as NSString).abbreviatingWithTildeInPath : nil, context: context
        ) {
          if let owner { CompanionOwnerChip(owner: owner) }
        } controls: {
          // Like the terminal panel's bar: hand what the shell printed to the chat it belongs to.
          if owner != nil {
            Button { model.sendTerminalOutput(ofPane: id) } label: {
              Image(systemName: "text.insert")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.textMuted)
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Insert this terminal's recent output into the chat's message")
            .accessibilityLabel("Insert terminal output into the chat's message")
          }
        }
      }
      if Snapshots.requested != nil && !TerminalModeSnapshots.liveTerminals {
        Theme.bg  // a snapshot must not start a real shell
      } else {
        TerminalPane(sessionName: name, cwd: cwd, visible: true, focusOnShow: context.takesShortcuts)
          .frame(minWidth: 300, minHeight: 160)
      }
    }
    .background(Theme.bg)
    .modifier(ShellTitleFeed(id: id, state: TerminalCache.shared.states[name]))
    .modifier(ScratchWindowChrome(id: id, terminal: true, context: context, title: title, documentURL: URL(fileURLWithPath: cwd)))
    // `exit` in the shell ends the tmux session: close the tab or window.
    .onChange(of: TerminalCache.shared.ended.contains(name)) { _, ended in
      if ended { model.closeScratch(id) }
    }
  }
}

/// Feeds tmux's title (running command and directory, see `Tmux.conf`) to the store.
private struct ShellTitleFeed: ViewModifier {
  let id: UUID
  let state: TerminalViewState?

  func body(content: Content) -> some View {
    if let state {
      content.modifier(Observed(id: id, state: state))
    } else {
      content
    }
  }

  private struct Observed: ViewModifier {
    let id: UUID
    @ObservedObject var state: TerminalViewState
    func body(content: Content) -> some View {
      content
        .onAppear { ScratchStore.shared.setLiveTitle(id, state.title) }
        .onChange(of: state.title) { _, t in ScratchStore.shared.setLiveTitle(id, t) }
    }
  }
}

/// Window-only setup: title, proxy icon, a dock button for terminals, close handling.
private struct ScratchWindowChrome: ViewModifier {
  @Environment(AppModel.self) private var model
  let id: UUID
  let terminal: Bool
  let context: ScratchContext
  let title: String
  let documentURL: URL?

  func body(content: Content) -> some View {
    if context.isWindow {
      content
        .navigationTitle(title)
        .modifier(DocumentProxy(url: documentURL))
        .toolbar {
          if terminal {
            ToolbarItem(placement: .primaryAction) {
              Button { model.dockScratch(id) } label: {
                Image(systemName: "dock.arrow.down.rectangle")
              }
              .help("Move back into the main window")
            }
          }
        }
        .background(WindowHook(id: id, terminal: terminal))
    } else {
      content
    }
  }
}

/// Title-bar proxy icon (⌘-click for the path, drag the file) for real files and folders.
private struct DocumentProxy: ViewModifier {
  let url: URL?
  func body(content: Content) -> some View {
    if let url { content.navigationDocument(url) } else { content }
  }
}

/// Registers the hosting window and reports when the user closes it (not on quit).
private struct WindowHook: NSViewRepresentable {
  let id: UUID
  let terminal: Bool

  func makeNSView(context: Context) -> HookView { HookView(id: id, terminal: terminal) }
  /// Runs under Observation tracking, so a theme switch re-colors the window.
  func updateNSView(_ view: HookView, context: Context) {
    view.window?.backgroundColor = ScratchWindows.windowBackground(terminal: terminal)
    view.installCloseGuard()  // SwiftUI may have set its own delegate again
  }

  final class HookView: NSView {
    let id: UUID
    let terminal: Bool
    private var token: NSObjectProtocol?
    private var closeGuard: CloseGuard?
    private weak var guardedWindow: NSWindow?
    /// Set when the window posts willClose; cleared if this view lands in another window.
    private var windowClosing = false

    init(id: UUID, terminal: Bool) {
      self.id = id
      self.terminal = terminal
      super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let token { NotificationCenter.default.removeObserver(token) }
      token = nil
      removeCloseGuard()
      guard let window else { return }
      windowClosing = false
      ScratchWindows.attach(window, id: id, terminal: terminal)
      installCloseGuard()
      let id = id
      token = NotificationCenter.default.addObserver(
        forName: NSWindow.willCloseNotification, object: window, queue: .main
      ) { [weak self] _ in
        self?.windowClosing = true
        MainActor.assumeIsolated { ScratchWindows.windowClosed(id) }
        // After the notification: SwiftUI's delegate hears this one through ours.
        DispatchQueue.main.async { self?.removeCloseGuard() }
      }
    }

    /// A terminal window's close button, its tab's ✕ and File › Close (all `performClose`, which
    /// asks the delegate) go through the same "end the running process?" question as ⌘W and the
    /// pane's ✕. SwiftUI owns the window's delegate, so ours stands in front of it and forwards
    /// everything else. Quitting, docking and `closeScratch` call `close()`, which doesn't ask,
    /// so they stay unprompted.
    func installCloseGuard() {
      // Never onto a window that is closing or closed: the guard holds SwiftUI's delegate, which
      // holds the window, so a guard left on it would keep it alive.
      guard terminal, !windowClosing, let window else { return }
      if let closeGuard, window.delegate === closeGuard { return }
      let guardian = CloseGuard(id: id, original: window.delegate)
      closeGuard = guardian  // the window holds its delegate weakly
      guardedWindow = window
      window.delegate = guardian
    }

    /// Hand the window back to SwiftUI's delegate (it is closing, or this view left it), which
    /// also lets go of that delegate so neither outlives the window.
    private func removeCloseGuard() {
      if let closeGuard, let window = guardedWindow, window.delegate === closeGuard {
        window.delegate = closeGuard.original
      }
      closeGuard = nil
      guardedWindow = nil
    }

    deinit {
      if let token { NotificationCenter.default.removeObserver(token) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  /// A forwarding window delegate that turns a user's close into `requestCloseScratch`.
  final class CloseGuard: NSObject, NSWindowDelegate {
    let id: UUID
    /// SwiftUI's own delegate. Strong: with ours installed nothing else may be holding it.
    let original: NSWindowDelegate?

    init(id: UUID, original: NSWindowDelegate?) {
      self.id = id
      self.original = original
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
      // Ours first: SwiftUI's delegate is only asked about a close that will really happen now,
      // so it never does close bookkeeping for one we then veto.
      if ScratchStore.shared.entry(id)?.item.isTerminal == true {
        // It closes itself (`close()`, no second ask) if the user agrees or nothing is running.
        AppModel.shared.requestCloseScratch(id)
        return false
      }
      // A window whose terminal is already gone (or not one) closes as SwiftUI decides.
      return original?.windowShouldClose?(sender) ?? true
    }

    override func responds(to aSelector: Selector!) -> Bool {
      super.responds(to: aSelector) || (original?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
      if let original, original.responds(to: aSelector) { return original }
      return super.forwardingTarget(for: aSelector)
    }
  }
}

// MARK: - Sidebar

/// Sidebar section listing the active project's terminals and notes. A chat's own terminals
/// (⌘T beside a chat) aren't listed: they belong to that chat and come and go with it, so
/// listing every chat's shells here would only be clutter. The section's own "New terminal"
/// makes a project terminal that stays put while chats change.
struct ScratchSidebarSection: View {
  @Environment(AppModel.self) private var model
  @State private var hover = SidebarHighlight()
  @State private var press = SidebarHighlight()
  @Namespace private var selectionNS

  private var entries: [ScratchEntry] {
    let active = model.activeProjectID
    return ScratchStore.shared.entries.filter {
      ($0.projectID == nil || $0.projectID == active) && ($0.windowed || $0.ownerThread == nil)
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 4) {
        SectionLabel("Terminals and notes")
        Spacer()
        Menu {
          Button("New Project Terminal") { model.newProjectTerminal() }
          Button("New Note") { model.newNote() }
          Divider()
          Button("Open File in Editor…") { model.openInEditor() }
          Button("Open Note…") { model.openNote() }
        } label: {
          Image(systemName: "plus")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(Theme.textMuted)
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("New project terminal, note (⌥⌘N) or file (⌥⌘O). ⌘T opens a terminal beside the chat.")
      }
      .padding(.leading, 6)
      .frame(height: 24)

      if entries.isEmpty {
        Button { model.newProjectTerminal() } label: {
          HStack(spacing: 6) {
            Image(systemName: "terminal").font(.system(size: 9.5))
            Text("New project terminal").font(Theme.ui(11.5))
            Spacer()
          }
          .foregroundStyle(Theme.textFaint)
          .padding(.horizontal, 8).padding(.vertical, 4)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      } else {
        ForEach(entries) { entry in
          ScratchRow(entry: entry, hover: hover, press: press, selectionNS: selectionNS)
        }
      }
    }
    .background(
      SidebarPointerObserver(
        onPressStart: { press.set(hover.id) },
        onPressEnd: { press.set(nil) }
      )
    )
  }
}

private struct ScratchRow: View {
  @Environment(AppModel.self) private var model
  let entry: ScratchEntry
  let hover: SidebarHighlight
  let press: SidebarHighlight
  let selectionNS: Namespace.ID

  private var title: String {
    let t = ScratchStore.shared.title(entry.id)
    if !t.isEmpty { return t }
    switch entry.item {
    case .terminal(_, let cwd): return (cwd as NSString).lastPathComponent
    case .editor(_, let path): return path.map { ($0 as NSString).lastPathComponent } ?? "Untitled Note"
    }
  }

  private var symbol: String {
    switch entry.item {
    case .terminal: "terminal"
    case .editor(_, nil): "note.text"
    case .editor(_, let p?):
      ["md", "markdown", "txt", "text"].contains((p as NSString).pathExtension.lowercased())
        ? "doc.text" : "chevron.left.forwardslash.chevron.right"
    }
  }

  var body: some View {
    let selected = !entry.windowed && model[selected: entry.id]
    let hovered = hover[entry.id], pressed = press[entry.id]
    let emphasized = selected || hovered || pressed
    Button { model.showScratch(entry.id) } label: {
      HStack(spacing: 7) {
        Image(systemName: symbol)
          .font(.system(size: 10))
          .foregroundStyle(selected || pressed ? Theme.accent : (hovered ? Theme.textDim : Theme.textMuted))
          .frame(width: 14)
        Text(title)
          .font(Theme.ui(12, selected ? .semibold : .regular))
          .foregroundStyle(emphasized ? Theme.text : Theme.textDim)
          .lineLimit(1).truncationMode(.middle)
        Spacer(minLength: hovered || entry.windowed ? 20 : 4)
      }
      .padding(.horizontal, 8)
      .frame(height: 24)
      .background {
        SidebarRowBackground(
          selected: selected, hovered: hovered, pressed: pressed,
          selectionNS: selectionNS, matchID: "scratch-selection", indicatorHeight: 14
        )
      }
      .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
    }
    .buttonStyle(.plain)
    .overlay(alignment: .trailing) {
      if hovered {
        Button { model.closeScratch(entry.id) } label: {
          Image(systemName: "xmark").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Theme.textDim)
            .frame(width: 16, height: 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.trailing, 6)
        .help(entry.item.isTerminal ? "Close terminal" : "Close")
      } else if entry.windowed {
        Image(systemName: "macwindow").font(.system(size: 9.5)).foregroundStyle(Theme.textFaint)
          .padding(.trailing, 8)
          .help("In its own window")
      }
    }
    .onHover { hover.enter(entry.id, inside: $0) }
    .zIndex(selected ? 0 : 1)
    .modifier(RowDrag(entry: entry, title: title))
    .contextMenu { ScratchRowMenu(entry: entry) }
  }
}

/// The split actions track the active pane without invalidating every scratch row.
private struct ScratchRowMenu: View {
  @Environment(AppModel.self) private var model
  let entry: ScratchEntry

  var body: some View {
    if entry.windowed {
      Button("Move to Main Window") { model.dockScratch(entry.id) }
    } else {
      Button("Open in Window") { model.popOutScratch(entry.id) }
      if let sel = model.selection, sel != entry.id, model.canPlace(entry.id) {
        Button("Open in Split Right") { _ = model.placeThread(entry.id, beside: sel, edge: .trailing) }
        Button("Open in Split Below") { _ = model.placeThread(entry.id, beside: sel, edge: .bottom) }
      }
    }
    if case .editor(_, let path) = entry.item {
      Button("Reveal in Finder") {
        let url = path.map { URL(fileURLWithPath: $0) }
          ?? ScratchWindows.notesDir.appendingPathComponent(entry.id.uuidString.lowercased() + ".md")
        NSWorkspace.shared.activateFileViewerSelecting([url])
      }
    }
    Divider()
    Button(entry.item.isTerminal ? "Close Terminal" : "Close") { model.closeScratch(entry.id) }
  }
}

/// Docked rows drag into the workspace to split, like thread rows.
private struct RowDrag: ViewModifier {
  let entry: ScratchEntry
  let title: String
  func body(content: Content) -> some View {
    if entry.windowed {
      content
    } else {
      content.sessionDraggable(id: entry.id, title: title)
    }
  }
}

extension View {
  /// Drags a pane or row into the workspace to split, previewed as its title.
  fileprivate func sessionDraggable(id: UUID, title: String) -> some View {
    draggable({
      SessionDrag.source = id
      return SessionDrag(id: id)
    }()) {
      Text(title).font(Theme.ui(12)).padding(8)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.corner(6)))
    }
  }
}

// MARK: - Editor

@MainActor
@Observable
final class ScratchDocument {
  let url: URL
  let isNote: Bool
  var text: String {
    get { buffer.text }
    set { if buffer.edit(newValue, csv: isCSV) { scheduleSave() } }
  }
  private var buffer = FileTextBuffer()
  var textRevision: Int { buffer.revision }
  var isCSV: Bool { CSVTable.isCSV(url.path) }
  @ObservationIgnored private var savedTarget: URL?
  /// The file couldn't be read; the editor isn't shown.
  private(set) var loadError: String?
  /// The last save failed.
  private(set) var error: String?
  private(set) var loaded = false
  /// Bumped when the text is replaced from disk (the editor drops its undo history).
  private(set) var reloads = 0
  /// Moved elsewhere by Save As, or closed: this instance no longer writes anything.
  @ObservationIgnored private var retired = false
  @ObservationIgnored private var loadStarted = false
  /// Drops a disk read that a newer read or an edit has overtaken.
  @ObservationIgnored private var readGeneration = 0
  /// Orders write completions: a slow autosave mustn't mark older text as saved.
  @ObservationIgnored private var writeSequence = 0
  @ObservationIgnored private var finishedWrite = 0
  /// The text of the newest write still queued or running, nil once it has finished.
  /// `savedText` only moves when a write completes, so an edit undone back to it before
  /// then isn't dirty, yet the queued write is about to replace it on disk.
  @ObservationIgnored private var queuedText: String?
  /// Disk reads and writes run off the main thread; one serial queue keeps writes in order,
  /// so a synchronous save at quit or close lands after any autosave still queued.
  private static let writes = DispatchQueue(label: "walrus.scratch-writes", qos: .userInitiated)
  /// Larger files aren't opened in the editor (like the Files panel's inline preview cap).
  nonisolated static let maxBytes = ScratchFile.maxDocumentBytes
  @ObservationIgnored private var saveTask: Task<Void, Never>?
  @ObservationIgnored private var watcher: FileWatcher?
  @ObservationIgnored private var quitToken: NSObjectProtocol?

  init(id: UUID, path: String?) {
    if let path {
      url = URL(fileURLWithPath: path)
      isNote = false
    } else {
      url = ScratchWindows.notesDir.appendingPathComponent(id.uuidString.lowercased() + ".md")
      isNote = true
    }
  }

  deinit {
    // Switching projects or moving the editor can release its view while the
    // scratch entry remains open. Block observers stay registered until removed.
    if let quitToken { NotificationCenter.default.removeObserver(quitToken) }
  }

  var isDirty: Bool { buffer.isDirty }
  /// The text differs from what disk will hold once queued writes finish.
  private var needsWrite: Bool {
    queuedText.map { !FileTextBuffer.matches(text, $0, csv: isCSV) } ?? isDirty
  }
  private var canSave: Bool { loaded && loadError == nil && !retired }
  var isMarkdown: Bool { isNote || ["md", "markdown", "mdown", "mkd"].contains(url.pathExtension.lowercased()) }
  var title: String { isNote ? Self.noteTitle(text) : url.lastPathComponent }

  /// A note's first non-empty line, without heading marks.
  /// Walks line by line and stops at the title: the editor's bar, window title and store all
  /// read it on every keystroke, and `split` would copy out every line of the note each time.
  nonisolated static func noteTitle(_ text: String) -> String {
    let marks = CharacterSet(charactersIn: "#>-*").union(.whitespaces)
    var rest = Substring(text)
    while !rest.isEmpty {
      let end = rest.firstIndex(of: "\n") ?? rest.endIndex
      let t = rest[..<end].trimmingCharacters(in: marks)
      if !t.isEmpty { return String(t.prefix(60)) }
      rest = end == rest.endIndex ? "" : rest[rest.index(after: end)...]
    }
    return "Untitled Note"
  }

  /// Reads the file off the main thread; the editor appears once `loaded` is set. Snapshot
  /// runs read inline so the first rendered frame already shows the text.
  func load() {
    guard !loadStarted else { return }
    loadStarted = true
    if Snapshots.requested != nil {
      loaded = true
      acceptRead(Self.read(url))
    } else {
      let url = url
      Task { [weak self] in
        let result = await Task.detached(priority: .userInitiated) { Self.read(url) }.value
        guard let self, !self.retired else { return }
        self.loaded = true
        self.acceptRead(result)
      }
    }
    if !isNote { watch() }
    // Autosave waits a moment after typing; don't lose that moment on quit.
    quitToken = NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.save(wait: true) }
    }
  }

  enum DiskRead: Sendable, Equatable {
    case text(String, target: URL)
    case missing
    case tooLarge
    case unreadable
  }

  /// Bounded and FIFO-safe, like `FilesPanel.readTextFile`: checks the opened descriptor
  /// and never reads past the cap even if another process is still appending.
  nonisolated static func read(_ url: URL) -> DiskRead {
    let target = url.resolvingSymlinksInPath()
    let fd = open(target.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return errno == ENOENT ? .missing : .unreadable }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return .unreadable }
    if info.st_size > maxBytes { return .tooLarge }
    guard let data = try? handle.read(upToCount: maxBytes + 1) ?? Data() else { return .unreadable }
    if data.count > maxBytes { return .tooLarge }
    let source = CSVTable.isCSV(url.path) ? CSVTable.source(from: data) : String(data: data, encoding: .utf8)
    guard let source else { return .unreadable }
    return .text(source, target: target)
  }

  private func acceptRead(_ result: DiskRead) {
    let name = url.lastPathComponent
    switch result {
    case .text(let disk, let target):
      savedTarget = target
      acceptDiskText(disk)
    case .missing: if !isNote { loadError = "\(name) no longer exists" }
    case .tooLarge: loadError = "\(name) is too large to edit here (over \(Self.maxBytes / 1_000_000) MB)"
    case .unreadable: loadError = "\(name) isn't a UTF-8 text file"
    }
  }

  private func acceptDiskText(_ disk: String) {
    readGeneration += 1
    saveTask?.cancel()
    if buffer.load(disk, csv: isCSV) { reloads += 1 }
    loadError = nil
  }

  private func watch() {
    watcher?.cancel()
    watcher = FileWatcher(path: url.path) { [weak self] in self?.externalChange() }
  }

  /// Another program changed the file: take its version unless there are unsaved edits.
  /// The read runs off the main thread, so the checks are repeated once it returns.
  private func externalChange() {
    // Our own queued writes fire the watcher too; never take their text over the editor's.
    guard !retired, !isDirty, queuedText == nil, !needsWrite else { return }
    readGeneration += 1
    let generation = readGeneration
    let url = url
    Task { [weak self] in
      let result = await Task.detached(priority: .utility) { Self.read(url) }.value
      guard let self, !self.retired, !self.isDirty, self.queuedText == nil, !self.needsWrite,
        self.readGeneration == generation
      else { return }
      if case .text(let disk, let target) = result, target == self.savedTarget,
        FileTextBuffer.matches(disk, self.buffer.savedText, csv: self.isCSV),
        self.loadError == nil { return }
      self.acceptRead(result)
    }
  }

  /// Autosave shortly after typing stops.
  private func scheduleSave() {
    saveTask?.cancel()
    guard canSave, needsWrite else { return }
    saveTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(600))
      guard !Task.isCancelled else { return }
      self?.save()
    }
  }

  /// Writes the text off the main thread. `wait` blocks until it is on disk (quit, close,
  /// Save As), behind any autosave still queued.
  func save(wait: Bool = false) {
    saveTask?.cancel()
    guard needsWrite, canSave else { return }
    // Don't litter the notes folder with empty notes (unless a queued write will create it).
    if isNote && text.isEmpty && queuedText == nil && !FileManager.default.fileExists(atPath: url.path) {
      buffer.saved(text, csv: isCSV)
      return
    }
    // An edit supersedes any external-change read still in flight.
    readGeneration += 1
    writeSequence += 1
    let sequence = writeSequence
    let snapshot = text
    let expectedTarget = savedTarget
    queuedText = snapshot
    let url = url
    let write: @Sendable () -> String? = {
      do {
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ScratchFile.write(snapshot, to: url, expectedTarget: expectedTarget)
        return nil
      } catch {
        return "Couldn't save: \(error.localizedDescription)"
      }
    }
    if wait {
      finishWrite(sequence, snapshot, Self.writes.sync(execute: write))
    } else {
      Self.writes.async {
        let failure = write()
        DispatchQueue.main.async { [weak self] in
          MainActor.assumeIsolated { self?.finishWrite(sequence, snapshot, failure) }
        }
      }
    }
  }

  private func finishWrite(_ sequence: Int, _ snapshot: String, _ failure: String?) {
    if sequence == writeSequence { queuedText = nil }
    guard sequence > finishedWrite else { return }
    finishedWrite = sequence
    if let failure {
      error = failure
    } else {
      buffer.saved(snapshot, csv: isCSV)
      error = nil
    }
  }

  /// Write to a new location. A note moves there (leaving the notes folder); a file keeps
  /// its old copy as last saved. This instance stops writing either way.
  func saveAs(_ dest: URL) -> Bool {
    guard canSave else { return false }
    // A note moves from `url`: no queued autosave may recreate it afterwards.
    Self.writes.sync {}
    do {
      try ScratchFile.saveAs(text, to: dest, movingNoteFrom: isNote ? url : nil)
    } catch {
      self.error = "Couldn't save: \(error.localizedDescription)"
      return false
    }
    retire()
    return true
  }

  /// Closed for good. Notes left empty are deleted.
  func closed() {
    save(wait: true)
    if isNote && canSave && !isDirty && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      try? FileManager.default.removeItem(at: url)
    }
    retire()
  }

  private func retire() {
    retired = true
    saveTask?.cancel()
    watcher?.cancel()
    watcher = nil
    if let quitToken { NotificationCenter.default.removeObserver(quitToken) }
    quitToken = nil
  }
}

enum EditorMode: String, CaseIterable {
  case edit, split, preview
  var symbol: String {
    switch self {
    case .edit: "text.alignleft"
    case .split: "rectangle.split.2x1"
    case .preview: "eye"
    }
  }
  var help: String {
    switch self {
    case .edit: "Source only"
    case .split: "Source and preview"
    case .preview: "Preview only"
    }
  }
}

struct ScratchEditorView: View {
  let id: UUID
  let context: ScratchContext
  @Environment(AppModel.self) private var model
  @State private var doc: ScratchDocument
  /// Per pane/window; the last choice is the default for the next one.
  @State private var mode: EditorMode
  @AppStorage("scratchEditorMode") private var lastMode = EditorMode.edit.rawValue
  /// The preview trails typing slightly so large documents stay responsive.
  @State private var previewText = ""

  init(id: UUID, path: String?, context: ScratchContext) {
    self.id = id
    self.context = context
    _doc = State(initialValue: ScratchDocument(id: id, path: path))
    let stored = UserDefaults.standard.string(forKey: "scratchEditorMode")
    let defaultMode = stored.flatMap(EditorMode.init(rawValue:)) ?? .edit
    _mode = State(initialValue: path.map(CSVTable.isCSV) == true ? .preview : defaultMode)
  }

  private var isCSV: Bool { CSVTable.isCSV(doc.url.path) }
  private var fileSymbol: String {
    if isCSV { return "tablecells" }
    if doc.isNote { return "note.text" }
    return doc.isMarkdown ? "doc.text" : "chevron.left.forwardslash.chevron.right"
  }
  private var effectiveMode: EditorMode { doc.isMarkdown || isCSV ? mode : .edit }

  var body: some View {
    VStack(spacing: 0) {
      ScratchBar(
        id: id,
        symbol: fileSymbol,
        title: doc.title,
        detail: doc.isNote ? nil : (doc.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath,
        context: context
      ) {
        statusText
      } controls: {
        controls
      }
      content
    }
    .frame(minWidth: 320, minHeight: 200)
    .background(Theme.bg)
    .modifier(ScratchWindowChrome(id: id, terminal: false, context: context, title: doc.title, documentURL: doc.isNote ? nil : doc.url))
    .onAppear {
      doc.load()
      previewText = doc.text
      ScratchStore.shared.update(id) { $0.title = doc.title }
    }
    .onDisappear {
      // Closed, not just hidden or moved: `closed` saves synchronously before tidying up.
      if ScratchStore.shared.entry(id) == nil { doc.closed() } else { doc.save() }
    }
    .task(id: isCSV ? nil : doc.text) {
      guard !isCSV, previewText != doc.text else { return }
      if effectiveMode != .edit { try? await Task.sleep(for: .milliseconds(150)) }
      if !Task.isCancelled { previewText = doc.text }
    }
    .onChange(of: doc.title) { _, t in ScratchStore.shared.update(id) { $0.title = t } }
    .onChange(of: mode) { _, m in if !isCSV { lastMode = m.rawValue } }
    .background {
      if context.takesShortcuts && (context.isWindow || !AppModel.shared.markdownPanelFocused) {
        Group {
          Button("Save") { doc.save() }.keyboardShortcut("s", modifiers: .command)
          Button("Save As") { saveAs() }.keyboardShortcut("s", modifiers: [.command, .shift])
          if doc.isMarkdown || isCSV {
            Button("Toggle Preview") { mode = mode == .edit ? .split : (mode == .split ? .preview : .edit) }
              .keyboardShortcut("p", modifiers: [.command, .shift])
          }
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
      }
    }
  }

  @ViewBuilder private var statusText: some View {
    if let error = doc.error {
      Text(error).font(Theme.ui(11)).foregroundStyle(Theme.red).lineLimit(1)
    } else if doc.loaded, doc.loadError == nil {
      Text(doc.isDirty ? "Saving…" : "Saved")
        .font(Theme.ui(10.5))
        .foregroundStyle(Theme.textFaint)
        .fixedSize()
    }
  }

  @ViewBuilder private var controls: some View {
    if (doc.isMarkdown || isCSV) && doc.loadError == nil {
      HStack(spacing: 2) {
        ForEach(EditorMode.allCases, id: \.self) { m in
          Button { mode = m } label: {
            Image(systemName: m.symbol)
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(mode == m ? Theme.text : Theme.textMuted)
              .frame(width: 22, height: 18)
              .background(mode == m ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.corner(4)))
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help(m.help + " (⇧⌘P)")
        }
      }
      .padding(2)
      .outlined(Theme.bg, radius: Theme.corner(5))
    }
    Menu {
      Button("Save As…") { saveAs() }
      Divider()
      Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([doc.url]) }
        .disabled(!FileManager.default.fileExists(atPath: doc.url.path))
      if !doc.isNote {
        Button("Open in Default App") { NSWorkspace.shared.open(doc.url) }
      }
    } label: {
      Image(systemName: "ellipsis")
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(Theme.textMuted)
        .frame(width: 22, height: 20)
        .contentShape(Rectangle())
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("More")
  }

  @ViewBuilder private var content: some View {
    if let error = doc.loadError {
      VStack(spacing: 6) {
        Image(systemName: "exclamationmark.triangle").font(.system(size: 18)).foregroundStyle(Theme.textMuted)
        Text(error).font(Theme.ui(12.5)).foregroundStyle(Theme.textMuted)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if !doc.loaded {
      // The file is read off the main thread; typing before it arrives would be overwritten.
      Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      // The editor keeps its identity across Source ⟷ Split, so the caret and undo survive.
      HSplitView {
        if effectiveMode != .preview {
          PlainTextEditor(paneID: id, text: $doc.text, reloads: doc.reloads, focus: context.takesShortcuts,
                          csvRevision: isCSV ? doc.textRevision : nil)
            .frame(minWidth: 180, maxWidth: .infinity, maxHeight: .infinity)
        }
        if effectiveMode != .edit {
          Group {
            if isCSV {
              let projectID = ScratchStore.shared.entry(id)?.projectID
              CSVDocumentPreview(text: doc.text, revision: doc.textRevision, path: doc.url.path,
                                 project: model.projects.first { $0.id == projectID }, threadID: model.selection,
                                 hasUnsavedEdits: doc.isDirty,
                                 onDiscuss: { _ in if context.isWindow { model.showMainWindow() } })
            } else {
              // `open` depends only on the pane `id` and whether this is a window, so that is the owner.
              MarkdownDocumentView(
                text: previewText, directory: doc.url.deletingLastPathComponent().path,
                linkOwner: "scratch-\(id)-\(context.isWindow)"
              ) { path in
                openFromPreview(path)
              }
            }
          }
          .frame(minWidth: 180, maxWidth: .infinity, maxHeight: .infinity)
        }
      }
    }
  }

  /// A local link clicked in the preview: text files open in an editor tab.
  private func openFromPreview(_ path: String) {
    let url = URL(fileURLWithPath: path)
    if CSVTable.isCSV(path) {
      model.openPanelDocument(path, project: ScratchStore.shared.entry(id)?.projectID)
      if context.isWindow, model.markdownDock?.isShown == true { model.showMainWindow() }
    } else if ["md", "markdown", "txt", "text"].contains(url.pathExtension.lowercased()) {
      AppModel.shared.openInEditor(url)
    } else {
      NSWorkspace.shared.open(url)
    }
  }

  private func saveAs() {
    doc.save(wait: true)
    let panel = NSSavePanel()
    let base = doc.title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    panel.nameFieldStringValue = doc.isNote ? base + ".md" : doc.url.lastPathComponent
    panel.directoryURL = doc.isNote
      ? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
      : doc.url.deletingLastPathComponent()
    panel.canCreateDirectories = true
    guard panel.runModal() == .OK, let dest = panel.url, doc.saveAs(dest) else { return }
    // Remounts the editor on the new file.
    ScratchStore.shared.update(id) {
      $0.item = .editor(id: id, path: dest.path)
      $0.title = dest.lastPathComponent
    }
  }
}

/// Marks the scratch editor's text view (⌘F goes to its find bar). `CodeTextView` adds the
/// code editor's keys and gutter.
class ScratchTextView: NSTextView {
  /// The note or file pane it edits, so pane navigation can hand it the keyboard.
  var paneID: UUID?
  /// 1-based line marked by a `file.md:line` jump. Drawn in the background so it never
  /// touches text storage, undo history or markdown styling.
  var highlightedLine: Int? {
    didSet {
      guard oldValue != highlightedLine else { return }
      if highlightedLine != nil { observeTextEdits() }
      needsDisplay = true
    }
  }
  /// ⌘+, ⌘- and ⌘0 (nil), where the text's size is the editor's (not a note's).
  var onZoom: ((Double?) -> Void)?

  // MARK: Drop

  /// In the editor, where a file dropped on the text is opened. Left to itself the text view
  /// types the file's path into the code.
  weak var fileDrop: EditorDropTarget?
  /// The drag over the text goes to `fileDrop`. Decided on entry, so AppKit's calls stay paired.
  private var passesDrag = false

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    passesDrag = fileDrop?.takes(sender) == true
    return passesDrag ? fileDrop?.update(sender) ?? [] : super.draggingEntered(sender)
  }

  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    passesDrag ? fileDrop?.update(sender) ?? [] : super.draggingUpdated(sender)
  }

  override func draggingExited(_ sender: NSDraggingInfo?) {
    if passesDrag { fileDrop?.exit(from: .text) } else { super.draggingExited(sender) }
  }

  override func draggingEnded(_ sender: NSDraggingInfo) {
    if passesDrag { passesDrag = false } else { super.draggingEnded(sender) }
  }

  override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
    passesDrag || super.prepareForDragOperation(sender)
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    passesDrag ? fileDrop?.perform(sender) ?? false : super.performDragOperation(sender)
  }

  override func concludeDragOperation(_ sender: NSDraggingInfo?) {
    if !passesDrag { super.concludeDragOperation(sender) }
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if let onZoom, window?.firstResponder === self, event.type == .keyDown {
      let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
      switch event.charactersIgnoringModifiers {
      // "+" is typed with Shift on some keyboards and without on others.
      case "+" where flags.subtracting(.shift) == .command, "=" where flags.subtracting(.shift) == .command:
        onZoom(1)
        return true
      case "-" where flags == .command:
        onZoom(-1)
        return true
      case "0" where flags == .command:
        onZoom(nil)
        return true
      default: break
      }
    }
    return super.performKeyEquivalent(with: event)
  }

  /// The marked line's range, kept until the characters change (`textRevision`), so a
  /// redraw doesn't walk the text from its start.
  private var lineCache = MarkdownLineCache()
  /// Bumped on every change to the characters (typing, undo, a replacement from disk);
  /// restyling only changes attributes and keeps it.
  private var textRevision = 0
  nonisolated(unsafe) private var editObserver: NSObjectProtocol?

  deinit {
    if let editObserver { NotificationCenter.default.removeObserver(editObserver) }
  }

  private func observeTextEdits() {
    guard editObserver == nil, let storage = textStorage else { return }
    editObserver = NotificationCenter.default.addObserver(
      forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil
    ) { [weak self] note in
      guard (note.object as? NSTextStorage)?.editedMask.contains(.editedCharacters) == true else { return }
      MainActor.assumeIsolated { self?.textRevision += 1 }
    }
  }

  private func lineRange(_ line: Int) -> (location: Int, length: Int)? {
    observeTextEdits()
    return lineCache.range(ofLine: line, revision: textRevision) { string }
  }

  override func drawBackground(in rect: NSRect) {
    super.drawBackground(in: rect)
    guard let line = highlightedLine, let lineRect = rectForLine(line) else { return }
    let band = NSRect(x: 0, y: lineRect.minY, width: bounds.width, height: lineRect.height)
    guard band.intersects(rect) else { return }
    NSColor(Theme.accent).withAlphaComponent(0.16).setFill()
    band.fill()
    NSColor(Theme.accent).setFill()
    NSRect(x: 0, y: lineRect.minY, width: 3, height: lineRect.height).fill()
  }

  /// Bounding rect of 1-based `line` in view coordinates (covers wrapped visual lines too).
  func rectForLine(_ line: Int) -> NSRect? {
    guard let layoutManager, let textContainer, let found = lineRange(line) else { return nil }
    let totalLength = (string as NSString).length
    let origin = textContainerOrigin
    if found.location >= totalLength {
      layoutManager.ensureLayout(for: textContainer)
      let extra = layoutManager.extraLineFragmentRect
      guard !extra.isEmpty else { return nil }
      return extra.offsetBy(dx: origin.x, dy: origin.y)
    }
    // Include at least one character (the newline on an empty line) so glyphRange is non-empty.
    let charRange = NSRange(location: found.location, length: max(1, found.length))
    let glyphRange = layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
    guard glyphRange.length > 0 else { return nil }
    layoutManager.ensureLayout(forGlyphRange: glyphRange)
    var rect = NSRect.null
    layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { fragment, _, _, _, _ in
      rect = rect.union(fragment)
    }
    guard !rect.isNull else { return nil }
    return rect.offsetBy(dx: origin.x, dy: origin.y)
  }

  /// Put the caret on 1-based `line` and scroll it to roughly 40% from the top of the viewport.
  @discardableResult
  func scrollToLine(_ line: Int) -> Bool {
    guard let found = lineRange(line) else { return false }
    setSelectedRange(NSRange(location: found.location, length: 0))
    guard let clip = enclosingScrollView?.contentView else { return false }
    let visible = clip.bounds.height
    guard visible > 0 else { return false }
    if let layoutManager, let textContainer {
      layoutManager.ensureLayout(for: textContainer)
      let needed = layoutManager.usedRect(for: textContainer).height + textContainerInset.height * 2
      if needed > frame.height {
        setFrameSize(NSSize(width: frame.width, height: max(needed, visible)))
      }
    }
    guard let lineRect = rectForLine(line) else { return false }
    let maxY = max(0, frame.height - visible)
    let targetY = min(maxY, max(0, lineRect.minY - visible * 0.4))
    clip.scroll(to: NSPoint(x: 0, y: targetY))
    enclosingScrollView?.reflectScrolledClipView(clip)
    needsDisplay = true
    return true
  }

  /// Make the editor of pane `id` in `window` first responder (⌥⌘←/→, a click on its bar).
  /// A one-off walk of the window's views, so no registry has to track editors coming and going.
  @MainActor static func focus(_ id: UUID, in window: NSWindow?) {
    guard let window, let root = window.contentView else { return }
    var stack = [root]
    while let view = stack.popLast() {
      if let tv = view as? ScratchTextView, tv.paneID == id, !tv.isHiddenOrHasHiddenAncestor {
        if window.firstResponder !== tv { window.makeFirstResponder(tv) }
        return
      }
      stack += view.subviews
    }
  }
}

/// Plain-text editor: monospaced, undo, find bar, no smart quotes/dashes or autocorrect.
/// Shared with the markdown panel's Code view, which turns on markdown styling.
struct PlainTextEditor: NSViewRepresentable {
  /// The scratch pane it edits, so pane navigation can focus it (nil outside a pane).
  var paneID: UUID? = nil
  @Binding var text: String
  /// Changes when the document was replaced from disk.
  let reloads: Int
  /// Take keyboard focus when shown.
  let focus: Bool
  /// A normalization-only CSV edit changes bytes even when AppKit's string compares equal.
  var csvRevision: Int? = nil
  /// Color headings, code, links and list markers (`MarkdownSourceStyler`).
  var markdownStyling = false
  /// Line to scroll to and mark (a new `id` for the same line scrolls again).
  var lineJump: MarkdownLineJump? = nil
  /// False in a pane that shows the file beside the one the line was asked for in.
  var followsJumps = true
  /// Take the keyboard again, while `focus` is on, whenever this changes.
  var focusRequests = 0
  /// Settings > Editor's font and spacing, for a file in the editor. A note keeps its own.
  var settings: EditorSettings? = nil
  var onZoom: ((Double?) -> Void)? = nil
  @Environment(\.editorDropTarget) private var dropTarget

  func makeCoordinator() -> Coordinator { Coordinator(text: $text, styling: markdownStyling) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.drawsBackground = true
    scroll.scrollerStyle = .overlay
    scroll.autohidesScrollers = true
    let tv = ScratchTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
    tv.paneID = paneID
    tv.minSize = .zero
    tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    tv.isVerticallyResizable = true
    tv.isHorizontallyResizable = false
    tv.autoresizingMask = [.width]
    tv.textContainer?.widthTracksTextView = true
    scroll.documentView = tv
    tv.isRichText = false
    tv.importsGraphics = false
    tv.allowsUndo = true
    tv.usesFindBar = true
    tv.isIncrementalSearchingEnabled = true
    tv.isAutomaticQuoteSubstitutionEnabled = false
    tv.isAutomaticDashSubstitutionEnabled = false
    tv.isAutomaticTextReplacementEnabled = false
    tv.isAutomaticSpellingCorrectionEnabled = false
    tv.isContinuousSpellCheckingEnabled = false
    tv.isAutomaticLinkDetectionEnabled = false
    tv.onZoom = onZoom
    tv.fileDrop = dropTarget
    context.coordinator.settings = settings
    context.coordinator.fontName = fontName
    let look = look
    tv.font = look.font
    tv.defaultParagraphStyle = look.paragraph
    tv.typingAttributes = [.font: look.font, .paragraphStyle: look.paragraph]
    context.coordinator.baseFont = look.font
    Self.applyTheme(scroll, tv, context.coordinator)
    context.coordinator.themeKey = Self.themeKey
    tv.textContainerInset = NSSize(width: 16, height: 14)
    setText(tv, text)
    tv.delegate = context.coordinator
    context.coordinator.reloads = reloads
    context.coordinator.focus = focus
    context.coordinator.focusRequests = focusRequests
    context.coordinator.csvRevision = csvRevision
    context.coordinator.restyle(tv)
    context.coordinator.apply(jump: lineJump, to: tv, follows: followsJumps)
    if focus {
      DispatchQueue.main.async { if !TerminalPanelMarker.covers(tv) { tv.window?.makeFirstResponder(tv) } }
    }
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    context.coordinator.text = $text
    guard let tv = scroll.documentView as? ScratchTextView else { return }
    tv.fileDrop = dropTarget
    // Runs under Observation tracking, so reading Theme here re-runs this on a theme switch.
    Self.applyTheme(scroll, tv, context.coordinator)
    // Styled text keeps colors from the theme it was styled in.
    if context.coordinator.themeKey != Self.themeKey {
      context.coordinator.themeKey = Self.themeKey
      context.coordinator.restyle(tv)
    }
    if context.coordinator.settings != settings || context.coordinator.fontName != fontName {
      context.coordinator.settings = settings
      context.coordinator.fontName = fontName
      relook(scroll, tv, context.coordinator)
    }
    context.coordinator.focus = focus
    if context.coordinator.focusRequests != focusRequests {
      context.coordinator.focusRequests = focusRequests
      let coordinator = context.coordinator
      if focus {
        DispatchQueue.main.async {
          // Still so: another pane may have been picked since.
          guard coordinator.focus, let window = tv.window, window.firstResponder !== tv, !TerminalPanelMarker.covers(tv) else { return }
          window.makeFirstResponder(tv)
        }
      }
    }
    let reloaded = context.coordinator.reloads != reloads
    context.coordinator.reloads = reloads
    let changed: Bool
    if let csvRevision {
      changed = context.coordinator.csvRevision != csvRevision
        && !FileTextBuffer.matches(tv.string, text, csv: true)
    } else {
      changed = tv.string != text
    }
    context.coordinator.csvRevision = csvRevision
    if changed {
      // Replaced from disk: keep the caret roughly in place; old undo steps no longer apply.
      let selection = tv.selectedRange()
      setText(tv, text)
      context.coordinator.restyle(tv)
      let len = (text as NSString).length
      tv.setSelectedRange(NSRange(location: min(selection.location, len), length: 0))
      if reloaded, let storage = tv.textStorage { tv.undoManager?.removeAllActions(withTarget: storage) }
      tv.undoManager?.removeAllActions(withTarget: tv)
    }
    context.coordinator.apply(jump: lineJump, to: tv, follows: followsJumps)
  }

  private var fontName: String? { settings.map(CodeEditorHost.fontName) ?? ThemeState.shared.resolvedMonoFontName }

  private var look: (font: NSFont, paragraph: NSParagraphStyle) {
    let paragraph = NSMutableParagraphStyle()
    guard let settings else {
      paragraph.lineHeightMultiple = 1.15
      return (fontName.flatMap { NSFont(name: $0, size: 13) } ?? .monospacedSystemFont(ofSize: 13, weight: .regular), paragraph)
    }
    paragraph.lineHeightMultiple = settings.lineHeight
    return (CodeEditorHost.font(settings), paragraph)
  }

  /// A new size or font on the text that is there, staying on the lines on screen.
  private func relook(_ scroll: NSScrollView, _ tv: ScratchTextView, _ coordinator: Coordinator) {
    guard let storage = tv.textStorage, let layout = tv.layoutManager, let container = tv.textContainer else { return }
    let clip = scroll.contentView, look = look
    let top = clip.bounds.minY > 1 && storage.length > 0
      ? layout.characterIndexForGlyph(at: layout.glyphIndex(
        for: NSPoint(x: 0, y: clip.bounds.minY - tv.textContainerOrigin.y), in: container)) : nil
    coordinator.baseFont = look.font
    tv.defaultParagraphStyle = look.paragraph
    tv.typingAttributes[.font] = look.font
    tv.typingAttributes[.paragraphStyle] = look.paragraph
    storage.addAttributes([.font: look.font, .paragraphStyle: look.paragraph], range: NSRange(location: 0, length: storage.length))
    coordinator.restyle(tv)
    guard let top, top < storage.length else { return }
    layout.ensureLayout(for: container)
    let row = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: top), effectiveRange: nil)
    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: row.minY + tv.textContainerOrigin.y))
    scroll.reflectScrolledClipView(clip)
  }

  static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
    guard let tv = scroll.documentView as? NSTextView else { return }
    if let storage = tv.textStorage { tv.undoManager?.removeAllActions(withTarget: storage) }
    tv.undoManager?.removeAllActions(withTarget: tv)
  }

  /// Changes whenever the colors styled text uses change.
  private static var themeKey: String { "\(Theme.palette.id)|\(NSColor(Theme.accent))|\(NSColor(Theme.text))" }

  /// (Re)apply theme colors; AppKit copies them, so a theme switch needs another pass.
  /// Compares against the color last applied, not `tv.textColor` (the first character's,
  /// which in styled markdown is a heading's accent).
  private static func applyTheme(_ scroll: NSScrollView, _ tv: NSTextView, _ coordinator: Coordinator) {
    let text = NSColor(Theme.text), bg = NSColor(Theme.bg), accent = NSColor(Theme.accent)
    scroll.backgroundColor = bg
    tv.backgroundColor = bg
    tv.insertionPointColor = accent
    tv.selectedTextAttributes = [.backgroundColor: accent.withAlphaComponent(0.28)]
    guard coordinator.appliedText != text else { return }
    coordinator.appliedText = text
    tv.typingAttributes[.foregroundColor] = text
    tv.textColor = text  // recolors existing text too (styled text is restyled after)
  }

  /// Replace all text with the editor's attributes (`string =` would keep stale ones).
  private func setText(_ tv: NSTextView, _ s: String) {
    tv.textStorage?.setAttributedString(NSAttributedString(string: s, attributes: tv.typingAttributes))
  }

  final class Coordinator: NSObject, NSTextViewDelegate {
    var text: Binding<String>
    var reloads = 0
    var csvRevision: Int?
    let styling: Bool
    /// The editor's own font. Not `tv.font`, which is the first character's (bold after a
    /// leading heading is styled).
    var baseFont: NSFont?
    var themeKey = ""
    var settings: EditorSettings?
    var fontName: String?
    var focus = false
    var focusRequests = 0
    var appliedText: NSColor?
    /// The last line jump scrolled to (a new `id` for the same line scrolls again).
    var lastJumpID: UUID?
    init(text: Binding<String>, styling: Bool) {
      self.text = text
      self.styling = styling
    }

    func textDidChange(_ notification: Notification) {
      guard let tv = notification.object as? ScratchTextView else { return }
      tv.highlightedLine = nil
      text.wrappedValue = tv.string
      restyle(tv)
    }

    @MainActor func restyle(_ tv: NSTextView) {
      guard styling, let storage = tv.textStorage, let font = baseFont else { return }
      // Leave text being composed (an input method's marked text) alone until it's committed.
      guard !tv.hasMarkedText() else { return }
      MarkdownSourceStyler.apply(to: storage, font: font)
    }

    @MainActor func apply(jump: MarkdownLineJump?, to tv: ScratchTextView, follows: Bool = true) {
      guard let jump else {
        lastJumpID = nil
        tv.highlightedLine = nil
        return
      }
      guard jump.id != lastJumpID else { return }
      lastJumpID = jump.id
      guard follows else { return }
      tv.highlightedLine = jump.line
      // Wait for layout when the editor just mounted and has no viewport height yet.
      DispatchQueue.main.async { [weak tv, weak self] in
        guard let tv, self?.lastJumpID == jump.id else { return }
        if !tv.scrollToLine(jump.line) {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak tv, weak self] in
            guard let tv, self?.lastJumpID == jump.id else { return }
            _ = tv.scrollToLine(jump.line)
          }
        }
      }
    }
  }
}
