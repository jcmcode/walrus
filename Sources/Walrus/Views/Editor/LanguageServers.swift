import AppKit
import SwiftUI
import WalrusCore

/// A problem as the editor shows it. Kept in the server's coordinates and placed on the text
/// when drawn, so one that is a keystroke old lands near its code and never out of range.
typealias EditorProblem = LSPDiagnostic

enum EditorLanguageStatus: Equatable {
  /// No server exists for this kind of file, or it is in no project.
  case none
  case missing(name: String, install: String)
  /// Installed, but the user hasn't turned it on for this project.
  case off(String)
  case starting(String)
  case ready(String)
  case failed(String, String)
}

/// The language servers running for files in the editor: one per project folder and language,
/// started when such a file is on screen. A worktree is its own project, and a server can hold
/// a gigabyte, so few run at once and ones out of sight stop.
@MainActor
final class LanguageServers {
  private struct Key: Hashable {
    let root: String
    let id: String
  }
  private final class Entry {
    let client: LanguageServerClient
    let name: String
    /// Files open in it, by the client's key.
    var docs: [String: Weak] = [:]
    var visible: Set<ObjectIdentifier> = []
    var lastSeen = Date()
    var idle: Task<Void, Never>?
    init(_ client: LanguageServerClient, name: String) {
      self.client = client
      self.name = name
    }
  }
  private struct Weak { weak var doc: MarkdownDocument? }

  static let limit = 4
  static let idleTime: Duration = .seconds(600)
  /// With nothing open in it any more, a server only waits for a tab to come back.
  static let emptyTime: Duration = .seconds(30)
  private var entries: [Key: Entry] = [:]
  /// The latest `attach` of each document. One that was overtaken, or whose document has been
  /// hidden or closed since, does nothing when it gets its answer.
  private var attempts: [ObjectIdentifier: (id: UUID, file: String)] = [:]
  private var stopping: [(root: String, task: Task<Void, Never>)] = []

  /// Replaced by the editor's own checks, which must not start a real server.
  var launcher: (LanguageServerSpec, URL) -> [String]? = { spec, _ in spec.launch() }

  /// Have the right server follow `doc`, starting it if needed. `allowed` is asked again after
  /// each wait: the setting can be turned off, or the worktree start to go, in the meantime.
  func attach(_ doc: MarkdownDocument, trusted: Bool, allowed: @MainActor () -> Bool) async {
    let attempt = UUID()
    attempts[ObjectIdentifier(doc)] = (attempt, doc.url.map(LanguageServerClient.key) ?? "")
    guard let url = doc.url, doc.isCode, let spec = LanguageServerSpec.spec(for: doc.language) else {
      doc.languageStatus = .none
      return
    }
    let launcher = self.launcher
    // Both look at the disk, and the first use of PATH starts a login shell.
    let found = await Task.detached(priority: .userInitiated) { () -> (root: URL, command: [String]?)? in
      guard let root = spec.root(for: url) else { return nil }
      return (root, launcher(spec, root))
    }.value
    // The text it has to be opened with.
    while !doc.loaded, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
    guard !Task.isCancelled, attempts[ObjectIdentifier(doc)]?.id == attempt, allowed(), doc.url == url, doc.loadError == nil
    else { return }
    // The whole text goes to the server after each pause in typing.
    guard let found, (doc.text as NSString).length <= CodeEditorHost.maxHighlighted else {
      doc.languageStatus = .none
      return
    }
    guard let command = found.command else {
      doc.languageStatus = .missing(name: spec.name, install: spec.install)
      return
    }
    guard trusted else {
      doc.languageStatus = .off(spec.name)
      return
    }
    let key = Key(root: LanguageServerClient.key(found.root), id: spec.id)
    let entry = entries[key] ?? start(key, spec, root: found.root, command: command)
    entry.idle?.cancel()
    entry.idle = nil
    entry.lastSeen = Date()
    entry.visible.insert(ObjectIdentifier(doc))
    entry.docs[LanguageServerClient.key(url)] = Weak(doc: doc)
    doc.server = entry.client
    entry.client.open(url, language: doc.language.languageServerID(path: url.path), text: doc.text)
    show(entry)
  }

  private func start(_ key: Key, _ spec: LanguageServerSpec, root: URL, command: [String]) -> Entry {
    // Make room: the one unseen the longest goes. Any on screen stay, even past the limit.
    while entries.count >= Self.limit,
      let oldest = entries.filter({ $0.value.visible.isEmpty }).min(by: { $0.value.lastSeen < $1.value.lastSeen })
    { stop(oldest.key) }
    let client = LanguageServerClient(command: command, root: root, cwd: spec.runsInRoot ? root.path : "/")
    let entry = Entry(client, name: spec.name)
    entries[key] = entry
    client.onState = { [weak self, weak entry] _ in if let entry { self?.show(entry) } }
    client.onDiagnostics = { [weak entry] path, problems in
      entry?.docs[path]?.doc?.problems = problems.sorted { $0.range.start < $1.range.start }
    }
    client.start()
    return entry
  }

  private func show(_ entry: Entry) {
    let status: EditorLanguageStatus = switch entry.client.state {
    case .starting: .starting(entry.name)
    case .ready: .ready(entry.name)
    case .failed(let why): .failed(entry.name, why)
    case .stopped: .none
    }
    for doc in entry.docs.values.compactMap(\.doc) {
      doc.languageStatus = status
      // What it last said may no longer be true, and nothing will correct it.
      if entry.client.state != .ready { doc.problems = [] }
    }
  }

  /// `doc` went off screen. It stays open in the server for a while: switching back is common.
  func hidden(_ doc: MarkdownDocument) {
    attempts[ObjectIdentifier(doc)] = nil
    for (key, entry) in entries where entry.visible.remove(ObjectIdentifier(doc)) != nil && entry.visible.isEmpty {
      entry.lastSeen = Date()
      stopLater(key, entry)
    }
  }

  private func stopLater(_ key: Key, _ entry: Entry) {
    entry.idle?.cancel()
    let wait = entry.docs.isEmpty ? Self.emptyTime : Self.idleTime
    entry.idle = Task { [weak self] in
      try? await Task.sleep(for: wait)
      if !Task.isCancelled { self?.stop(key) }
    }
  }

  /// The tab closed, or the document moved to another file.
  func closed(_ doc: MarkdownDocument) {
    hidden(doc)
    for (key, entry) in entries {
      for (path, weak) in entry.docs where weak.doc === doc || weak.doc == nil {
        entry.docs[path] = nil
        entry.client.close(URL(fileURLWithPath: path))
      }
      if entry.docs.isEmpty, entry.visible.isEmpty { stopLater(key, entry) }
    }
    if !doc.problems.isEmpty { doc.problems = [] }
    doc.server = nil
  }

  /// End the server `doc` uses, so that attaching starts a fresh one.
  func stop(for doc: MarkdownDocument) {
    for (key, entry) in entries where entry.docs.values.contains(where: { $0.doc === doc }) { stop(key) }
  }

  private func stop(_ key: Key, now: Bool = false) {
    guard let entry = entries.removeValue(forKey: key) else { return }
    entry.idle?.cancel()
    let gone = entry.client.stop(now: now)
    show(entry)
    guard !now else { return }
    stopping.append((key.root, gone))
    Task { [weak self] in
      await gone.value
      self?.stopping.removeAll { $0.task == gone }
    }
  }

  /// A worktree is being removed: nothing may go on reading or writing there.
  func stop(in folder: String) {
    let root = LanguageServerClient.key(URL(fileURLWithPath: folder))
    // One still on its way would start a server there right after this.
    attempts = attempts.filter { !Self.holds(root, $0.value.file) }
    for key in entries.keys where Self.holds(root, key.root) { stop(key) }
  }

  private static func holds(_ folder: String, _ root: String) -> Bool { root == folder || root.hasPrefix(folder + "/") }

  /// Until those stopped in `folder` are really gone. They run from "/", so the check for
  /// processes working in a worktree doesn't see them.
  func waitUntilStopped(in folder: String) async {
    let root = LanguageServerClient.key(URL(fileURLWithPath: folder))
    for one in stopping where Self.holds(root, one.root) { await one.task.value }
  }

  func stopAll(now: Bool = false) {
    attempts = [:]
    for key in entries.keys { stop(key, now: now) }
  }

  var running: Int { entries.count }
}

/// Somewhere to go back to after "Go to Definition".
struct EditorPlace: Equatable {
  var path: String
  var line: Int
  var project: UUID?
}

extension AppModel {
  func wireLanguageServer(_ doc: MarkdownDocument) {
    doc.onSaved = { doc in if let url = doc.url { doc.server?.saved(url) } }
    doc.onClose = { [weak self] in self?.languageServers.closed($0) }
    doc.onMoved = { [weak self] in self?.languageServers.closed($0) }
    doc.editorActions = EditorActions(
      open: { [weak self, weak doc] location in
        guard let self, let doc else { return }
        self.goTo(location, from: doc)
      },
      back: { [weak self] in self?.goBackInEditor() },
      zoom: { [weak self] in self?.zoomEditor($0) },
      settings: { [weak self] in self?.config.editor ?? EditorSettings() },
      ask: { [weak self, weak doc] in if let self, let doc { self.quickAsk(doc, $0, in: $1) } },
      handOff: { [weak self, weak doc] in if let self, let doc { self.openEditorTask(doc, in: $0) } })
  }

  func attachLanguageServer(_ doc: MarkdownDocument) async {
    guard let url = doc.url else { return }
    let allowed = { [weak self] in self.map { $0.usesLanguageServers && $0.writeBlocker(for: url) == nil } ?? false }
    guard allowed(), isInProject(doc) else {
      languageServers.closed(doc)
      doc.languageStatus = .none
      return
    }
    await languageServers.attach(doc, trusted: allowsIntelligence(doc), allowed: allowed)
  }

  /// The project whose tab `doc` is. Its worktrees are the same project, so one answer covers them.
  private func project(of doc: MarkdownDocument) -> UUID? {
    markdownDocks.first { $0.value.docs.contains { $0 === doc } }?.key
  }

  func allowsIntelligence(_ doc: MarkdownDocument) -> Bool { project(of: doc).map(intelligentProjects.contains) ?? false }

  /// Whether `doc` is in its tab's project or one of its worktrees. A file from anywhere else
  /// can be opened beside a trusted project, and that says nothing about the code around it.
  private func isInProject(_ doc: MarkdownDocument) -> Bool {
    guard let url = doc.url, let id = project(of: doc), let project = projects.first(where: { $0.id == id }) else { return false }
    let folders = Set([project.path] + threads.filter { $0.projectID == id && $0.isWorktree }.map(\.effectiveWorktreePath))
    return folders.contains { editorPath(url, in: $0) != nil }
  }

  /// The panes on screen attach by themselves when this changes.
  func allowIntelligence(_ doc: MarkdownDocument) {
    if let id = project(of: doc) { intelligentProjects.insert(id) }
  }

  /// "Restart" and "Check Again".
  func restartLanguageServer(_ doc: MarkdownDocument) {
    languageServers.stop(for: doc)
    Task { await attachLanguageServer(doc) }
  }

  func waitForLanguageServers(in folder: String) async { await languageServers.waitUntilStopped(in: folder) }

  private func goTo(_ location: LSPLocation, from doc: MarkdownDocument) {
    let project = project(of: doc)
    if let from = doc.url {
      editorTrail.append(EditorPlace(path: from.path, line: doc.caret.lines.lowerBound, project: project))
      if editorTrail.count > 50 { editorTrail.removeFirst() }
    }
    openPanelDocument(location.file.path, project: project, line: location.position.line + 1, from: doc.discussionThread)
  }

  func goBackInEditor() {
    guard let place = editorTrail.popLast() else { return NSSound.beep() }
    openPanelDocument(place.path, project: place.project, line: place.line)
  }

  // MARK: Tabs between launches

  private static let editorTabsKey = "editorTabs"

  /// What a change of which should be saved: everything but where carets are, which moves
  /// with every line and is picked up along with the next change or on quitting, and the picked
  /// checkout, which is saved where it is picked.
  var editorTabsShape: [UUID: EditorTabs] {
    markdownDocks.mapValues { dock in
      EditorTabs(
        tabs: dock.panes.tabs.compactMap(dock.doc).compactMap { doc in
          doc.url.map { EditorTabs.Tab(path: $0.path, thread: doc.discussionThread) }
        },
        selected: dock.selected?.url?.path, visible: dock.visible, expanded: dock.expanded, width: dock.widthFraction,
        split: dock.panes.saved { dock.doc($0)?.url?.path },
        closed: dock.emptied ? EditorTabs.Closed(chat: dock.closedChat) : nil)
    }
  }

  var editorTabs: [UUID: EditorTabs] {
    var all = editorTabsShape.filter { !$0.value.tabs.isEmpty || $0.value.visible }
    for (id, dock) in markdownDocks {
      let lines = Dictionary(dock.docs.compactMap { doc in
        doc.url.map { ($0.path, doc.restoredLine ?? (doc.showsCodeEditor ? doc.caret.lines.lowerBound : nil)) }
      }, uniquingKeysWith: { a, _ in a })
      guard var tabs = all[id] else { continue }
      tabs.checkout = dock.pickedCheckout
      tabs.closed?.checkout = dock.currentCheckout
      for i in tabs.tabs.indices { tabs.tabs[i].line = lines[tabs.tabs[i].path] ?? nil }
      all[id] = tabs
    }
    return all
  }

  func saveEditorTabs() {
    guard !Snapshots.isIsolatedRun, let data = EditorTabs.encode(editorTabs.merging(unrestoredTabs) { now, _ in now }) else { return }
    UserDefaults.standard.set(data, forKey: Self.editorTabsKey)
  }

  static func loadEditorTabs() -> [UUID: EditorTabs] {
    guard !Snapshots.isIsolatedRun, let data = UserDefaults.standard.data(forKey: editorTabsKey) else { return [:] }
    let saved = EditorTabs.decode(data)
    // Not something this build reads: the next save replaces it, so keep a copy.
    if saved.isEmpty, data.count > 2 { UserDefaults.standard.set(data, forKey: editorTabsKey + ".unreadable") }
    return saved
  }

  /// Puts tabs back without reading a file: each is read when it is first shown.
  func restoreEditorTabs(_ saved: [UUID: EditorTabs]) {
    // A project missing from a state file that couldn't be read in full may be back next time.
    unrestoredTabs = saved.filter { id, _ in !projects.contains { $0.id == id } }
    for (id, tabs) in saved where markdownDocks[id] == nil && localProjects.contains(where: { $0.id == id }) {
      let dock = MarkdownDock()
      let docs = tabs.tabs.map { tab in
        let doc = makeDocument(URL(fileURLWithPath: tab.path), mode: .preview)
        doc.discussionThread = tab.thread
        doc.restored = true
        doc.restoredLine = tab.line
        return doc
      }
      dock.restore(docs, tabs)
      dock.visible = tabs.visible
      dock.expanded = tabs.expanded
      dock.widthFraction = tabs.width
      var folder: ObjCBool = false
      if let checkout = tabs.checkout, FileManager.default.fileExists(atPath: checkout, isDirectory: &folder), folder.boolValue {
        dock.checkout = checkout
        dock.visitedCheckouts.insert(checkout)
      }
      if let closed = tabs.closed {
        if tabs.visible, spaces.layout(for: id).root == nil {
          let chat = closed.chat.flatMap(threadInfo(for:)).flatMap { $0.projectID == id && !$0.archived ? $0 : nil }
          var isFolder: ObjCBool = false
          let checkout = closed.checkout.flatMap {
            FileManager.default.fileExists(atPath: $0, isDirectory: &isFolder) && isFolder.boolValue ? $0 : nil
          }
          dock.restoreClosed(chat: chat, checkout: checkout)
        } else {
          dock.expanded = false  // a chat opened after all: it is no longer closed, nor hidden
        }
      }
      markdownDocks[id] = dock
    }
  }
}

/// What the text view asks of the app.
struct EditorActions {
  var open: (LSPLocation) -> Void
  var back: () -> Void
  var zoom: (Double?) -> Void
  /// As they are now: a tab that isn't on screen has yet to take up a change.
  var settings: () -> EditorSettings
  /// Send this to the agent Ask Agent would, about what is selected in that pane.
  var ask: (String, CodeEditorHost) -> Void
  var handOff: (CodeEditorHost) -> Void
}

struct TightLabel: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 3) {
      configuration.icon.font(.system(size: 9))
      configuration.title
    }
  }
}

/// The language's name, with how its server is doing. A missing server is one click from the
/// command that installs it; Walrus never installs one by itself.
struct EditorLanguageLabel: View {
  @Environment(AppModel.self) private var model
  let doc: MarkdownDocument
  @State private var explained = false

  var body: some View {
    let title = doc.language.title
    switch doc.languageStatus {
    case .none: Text(title)
    case .ready(let name): Text(title).help("\(name) is helping: errors, autocomplete (⌃Space), definitions (⌘-click)")
    case .off(let name):
      Button { explained.toggle() } label: {
        HStack(spacing: 4) {
          Text(title)
          Image(systemName: "lightbulb").font(.system(size: 9.5)).foregroundStyle(Theme.accent)
        }
      }
      .help("Turn on errors, autocomplete and go to definition")
      .popover(isPresented: $explained, arrowEdge: .top) {
        card("Turn on code intelligence?", """
          \(name) can show errors, autocomplete and definitions here. To understand a project it may run \
          the project's own build scripts and plugins, so turn it on only for code you trust. This covers \
          the whole project and its worktrees.
          """) {
          Button("Turn On for This Project") {
            explained = false
            model.allowIntelligence(doc)
          }
        }
      }
    case .starting(let name):
      HStack(spacing: 4) {
        Text(title)
        Image(systemName: "ellipsis").font(.system(size: 9)).foregroundStyle(Theme.textFaint)
      }
      .help("Starting \(name)")
    case .missing(let name, let install):
      note(title, symbol: "plus.circle", color: Theme.textMuted, heading: "No code intelligence for \(title)",
        text: "Install \(name) to get errors, autocomplete and go to definition:", code: install, retry: "Check Again")
    case .failed(let name, let why):
      note(title, symbol: "exclamationmark.circle", color: Theme.amber, heading: "\(name) stopped", text: why, code: nil,
        retry: "Restart")
    }
  }

  private func note(
    _ title: String, symbol: String, color: Color, heading: String, text: String, code: String?, retry: String
  ) -> some View {
    Button { explained.toggle() } label: {
      HStack(spacing: 4) {
        Text(title)
        Image(systemName: symbol).font(.system(size: 9.5)).foregroundStyle(color)
      }
    }
    .help(heading)
    .popover(isPresented: $explained, arrowEdge: .top) {
      card(heading, text, code: code) {
        if let code { Button("Copy Command") { NSPasteboard.copyText(code) } }
        Button(retry) {
          explained = false
          model.restartLanguageServer(doc)
        }
      }
    }
  }

  private func card(_ heading: String, _ text: String, code: String? = nil, @ViewBuilder buttons: () -> some View) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(heading).font(Theme.ui(12.5, .semibold)).foregroundStyle(Theme.text)
      Text(text).font(Theme.ui(11.5)).foregroundStyle(Theme.textDim).fixedSize(horizontal: false, vertical: true)
      if let code {
        Text(verbatim: code).font(Theme.mono(11)).foregroundStyle(Theme.text).textSelection(.enabled)
          .padding(.horizontal, 8).padding(.vertical, 6)
          .frame(maxWidth: .infinity, alignment: .leading)
          .outlined(Theme.raised, radius: Theme.radius)
      }
      HStack(spacing: 8) { buttons() }.controlSize(.small)
    }
    .padding(12)
    .frame(width: 330)
    .background(Theme.panel)
  }
}
