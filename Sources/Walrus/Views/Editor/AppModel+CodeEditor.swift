import AppKit
import SwiftUI
import WalrusCore

/// Where a file in the editor lives: its folder from the checkout down, and that checkout.
struct EditorFilePlace {
  var path: String
  /// Set when the checkout is a worktree.
  var branch: String?
  var root: String

  /// By checkout rather than folder: a chat may run in a subfolder of the file's checkout.
  func isOutside(_ chat: ThreadInfo) -> Bool {
    if chat.isRemote { return true }  // on another machine altogether
    // A chat can work in a worktree that isn't recorded as its own (`editorSource`).
    guard chat.isWorktree else { return !Git.path(chat.cwd, isInside: root) }
    let theirs = chat.effectiveWorktreePath
    // /tmp and /private/tmp are one place.
    return theirs != root && Git.canonicalPath(theirs) != Git.canonicalPath(root)
  }
}

extension AppModel {
  /// `url` as an agent working in `cwd` would name it, or nil when it is outside that folder.
  func editorPath(_ url: URL, in cwd: String) -> String? {
    // Not `FileReference.resolve`: that reads links, where "#" and ":12" are not the name.
    let folder = URL(fileURLWithPath: cwd).standardizedFileURL, file = url.standardizedFileURL
    return FileReference.relativePath(of: file, inside: folder)
      ?? FileReference.relativePath(of: file.resolvingSymlinksInPath(), inside: folder.resolvingSymlinksInPath())
  }

  /// For the editor's header. Nil outside the project.
  func editorPlace(_ url: URL) -> EditorFilePlace? {
    guard let project = activeProject else { return nil }
    let trees = threads.filter { $0.projectID == project.id && $0.isWorktree }
    func folder(_ root: String) -> String? {
      editorPath(url, in: root).map { ($0 as NSString).deletingLastPathComponent }
    }
    let name = (project.path as NSString).lastPathComponent
    for tree in trees {
      if let path = folder(tree.effectiveWorktreePath) {
        return EditorFilePlace(path: path.isEmpty ? name : path, branch: tree.branch ?? "worktree", root: tree.effectiveWorktreePath)
      }
    }
    // A worktree looked at from the switcher needn't have a chat.
    for root in markdownDock?.visitedCheckouts ?? [] where root != project.path && !trees.contains(where: { $0.effectiveWorktreePath == root }) {
      if let path = folder(root) {
        let name = (root as NSString).lastPathComponent
        return EditorFilePlace(path: path.isEmpty ? name : path, branch: name, root: root)
      }
    }
    return folder(project.path).map { EditorFilePlace(path: $0.isEmpty ? name : $0, branch: nil, root: project.path) }
  }

  /// Paths are relative to `cwd`, or absolute if outside. `host` defaults to the pane in use.
  func editorSelection(_ doc: MarkdownDocument, for cwd: String, in host: CodeEditorHost? = nil) -> EditorSelection? {
    guard let url = doc.url, doc.loaded, doc.loadError == nil else { return nil }
    let path = editorPath(url, in: cwd) ?? url.path
    guard doc.showsCodeEditor else {
      return EditorSelection(path: path, lines: nil, text: nil, language: doc.language, unsaved: doc.isDirty)
    }
    let host = host ?? doc.editor, caret = host.shown.caret
    return EditorSelection(
      path: path, lines: caret.lines, text: caret.selected ? host.selectedLines(caret.lines) : nil,
      exact: caret.selected && caret.lines.count == 1 ? host.selectedText : nil,
      language: doc.language, unsaved: doc.isDirty)
  }

  /// The file on screen in the editor, when it belongs to `thread`'s checkout.
  func editorDocument(for thread: ThreadInfo) -> MarkdownDocument? {
    guard showingWorkspace, let dock = markdownDocks[thread.projectID], dock.isShown, changesThread(in: dock) == nil,
      let doc = dock.selected, let url = doc.url, doc.loaded, doc.loadError == nil, editorPath(url, in: thread.cwd) != nil,
      let project = project(for: thread), sharesCheckout(url, thread.cwd, checkoutFinder(project, around: thread.cwd))
    else { return nil }
    return doc
  }

  /// When the composer's switch is on. Part of the message, so the chat shows it.
  func addingEditorContext(to text: String, for thread: ThreadInfo) -> String {
    guard sendsEditorContext, let doc = editorDocument(for: thread),
      let selection = editorSelection(doc, for: thread.cwd)
    else { return text }
    return EditorHandoff.adding(selection, to: text)
  }

  private func editorProject(_ doc: MarkdownDocument) -> Project? {
    projects.first { markdownDocks[$0.id]?.docs.contains { $0 === doc } == true }
  }

  /// `thread` has a message box that can take something now.
  func takesMessage(_ thread: ThreadInfo) -> Bool {
    !thread.archived && thread.terminalHandoff != true && !worktreeUnavailable(thread.id)
      && unavailableAgentMessage(for: thread) == nil
  }

  /// Tells which checkout of `project` a path is in, as Git has it or as a chat's own worktree.
  /// Resolves every worktree once, so keep it for a pass over many chats. For one chat `folder` is
  /// enough: only worktrees in or around it matter, and a view asks this with every caret move.
  private func checkoutFinder(_ project: Project, around folder: String? = nil) -> (String) -> String? {
    let recorded = Set(threads.filter { $0.projectID == project.id && $0.isWorktree }.map(\.effectiveWorktreePath))
    let trees = recorded.filter { tree in
      folder.map { tree == $0 || tree.hasPrefix($0 + "/") || $0.hasPrefix(tree + "/") } ?? true
    }.map(Git.canonicalPath)
    return { path in
      let path = Git.canonicalPath(path)
      let holding = trees.filter { path == $0 || path.hasPrefix($0 + "/") }
      // The innermost: a worktree can lie inside another checkout.
      return ([Git.checkoutRoot(of: path, in: project.path)] + holding).compactMap { $0 }.max { $0.count < $1.count }
    }
  }

  /// Not merely a folder containing it: an outer checkout would be on another branch.
  private func sharesCheckout(_ url: URL, _ cwd: String, _ root: (String) -> String?) -> Bool {
    editorPath(url, in: cwd) != nil && root(url.path) == root(cwd)
  }

  /// The checkout to start a new chat about `url` in, as a chat working there: a real one if any,
  /// archived too, because it knows who takes the checkout away. Otherwise a made-up one, not
  /// marked as a worktree, so the checkout is never removed along with the new chat.
  func editorSource(_ doc: MarkdownDocument, _ url: URL, in project: Project) -> ThreadInfo {
    if let chat = editorTargets(doc).first { return chat }
    let mine = threads.filter { $0.projectID == project.id }, root = checkoutFinder(project)
    if let chat = mine.first(where: { !$0.isHidden && $0.isWorktree && sharesCheckout(url, $0.effectiveWorktreePath, root) }) {
      return chat
    }
    func new(_ cwd: String) -> ThreadInfo { ThreadInfo(projectID: project.id, agent: "", title: "", cwd: cwd) }
    guard let root = Git.checkoutRoot(of: url.path, in: project.path),
      let home = Git.checkoutRoot(of: project.path, in: project.path), root != home
    else { return new(project.path) }
    // A project on a subfolder of its repository is that subfolder here too, when it has the file.
    let folder = String(Git.canonicalPath(project.path).dropFirst(home.count))
    if !folder.isEmpty, editorPath(url, in: root + folder) != nil { return new(root + folder) }
    // Spelled as the switcher has it, so it is one place everywhere.
    return new(markdownDocks[project.id]?.visitedCheckouts.first { Git.canonicalPath($0) == root } ?? root)
  }

  /// The one in front first, then the one it was opened from, then the most recent.
  func editorTargets(_ doc: MarkdownDocument) -> [ThreadInfo] {
    guard let url = doc.url else { return [] }
    let finders = Dictionary(projects.map { ($0.id, checkoutFinder($0)) }, uniquingKeysWith: { a, _ in a })
    let front = companionOwner?.id
    func rank(_ t: ThreadInfo) -> Int { t.id == front ? 0 : t.id == doc.discussionThread ? 1 : 2 }
    var holds: [String: Bool] = [:]  // many chats share a folder; look at each once
    return threads.filter { t in
      guard !t.isHidden, !t.isSubagent, takesMessage(t) else { return false }
      if let known = holds[t.cwd] { return known }
      let inside = finders[t.projectID].map { sharesCheckout(url, t.cwd, $0) } ?? false
      holds[t.cwd] = inside
      return inside
    }.sorted { (rank($0), $1.updated) < (rank($1), $0.updated) }
  }

  /// Who a question about a CSV's cells goes to: the chat it was opened from or last asked, a
  /// subagent's too, while that chat works in the file's checkout. Else as for code.
  func discussionTarget(_ doc: MarkdownDocument, in project: Project?) -> ThreadInfo? {
    guard let url = doc.url, let project else { return nil }
    if let chat = doc.discussionThread.flatMap(threadInfo(for:)), chat.projectID == project.id, !chat.isHidden,
      takesMessage(chat), sharesCheckout(url, chat.cwd, checkoutFinder(project, around: chat.cwd))
    {
      return chat
    }
    return editorTargets(doc).first { $0.projectID == project.id }
  }

  enum EditorAskOutcome: Equatable {
    case sent(UUID)
    /// In that chat's message box, unsent.
    case added(UUID)
    case failed(String)
  }

  enum EditorAskTarget: Equatable {
    case chat(UUID)
    case newChat(agent: String)
  }

  /// The user's pick, else a chat in its checkout, the one in front first, else a new one. A pick
  /// that can't take it any more is not replaced: nil, and they pick again (`noAskTarget`).
  func askTarget(_ doc: MarkdownDocument, chats: [ThreadInfo]? = nil) -> EditorAskTarget? {
    let chats = chats ?? editorTargets(doc)
    switch doc.askTarget {
    case .chat(let id)?: return chats.contains { $0.id == id } ? .chat(id) : nil
    case .newChat(let agent)?: return availableAgents.contains { $0.id == agent } ? .newChat(agent: agent) : nil
    case nil: break
    }
    if let chat = chats.first { return .chat(chat.id) }
    return newAskTarget(doc)
  }

  /// With the project's usual agent.
  func newAskTarget(_ doc: MarkdownDocument) -> EditorAskTarget? {
    let agents = availableAgents.map(\.id)
    let preferred = editorProject(doc).map { preferredAgent(for: $0) }.flatMap { agents.contains($0) ? $0 : nil }
    return (preferred ?? agents.first).map { .newChat(agent: $0) }
  }

  /// Why `askTarget` has nobody.
  func noAskTarget(_ doc: MarkdownDocument) -> String {
    switch doc.askTarget {
    case .chat(let id)?: "“\(threadInfo(for: id)?.title ?? "The chat you picked")” can't take this now. Pick another in Ask Agent."
    case .newChat(let agent)?: "\(agentName(agent)) isn't available now. Pick another in Ask Agent."
    case nil: "No agent is available. Turn one on in Settings."
    }
  }

  /// Sent at once, without the card.
  func quickAsk(_ doc: MarkdownDocument, _ instruction: String, in host: CodeEditorHost? = nil) {
    guard !doc.askWorking else { return }
    guard let target = askTarget(doc) else { return askFailed(noAskTarget(doc)) }
    doc.askWorking = true
    askAgent(doc, instruction: instruction, target: target, send: true, in: host) { [weak self, doc] outcome in
      doc.askWorking = false
      if case .failed(let why) = outcome { self?.askFailed(why) }
    }
  }

  func askFailed(_ why: String) {
    if Snapshots.isIsolatedRun { return print("ask failed: \(why)") }
    NSAlert("Nothing was sent", why).run(on: mainWindow)
  }

  /// Even from a maximized editor: the answer arrives there. The keyboard stays in the code.
  private func showAnswer(in id: UUID) {
    let visible = showingCode
      ? workspace.active == id && !codeHidesPanes
      : showingWorkspace && workspace.threadIDs.contains(id) && (workspace.zoomed ?? id) == id
    guard !visible else { return }
    // The chat it replaces may have the keyboard, which can't stay in one that is out of sight.
    bringForward(id, focus: MarkdownPanelHitArea.paneHoldsKeyboard)
  }

  /// Sends `text` to a chat as typed there, or adds it to what is half written there.
  func sendToChat(_ text: String, _ id: UUID) {
    Task { if case .failed(let why) = await deliver(text, to: id, send: true) { askFailed(why) } }
  }

  func explainChanges(_ changes: DiffModel, in id: UUID) {
    let files = changes.listed
    guard !files.isEmpty else { return }
    sendToChat(EditorHandoff.explain(changes: files, base: changes.mode == .branch ? changes.branchBase : nil), id)
  }

  /// In Code view, switches a Markdown, CSV or SVG preview to its source editor to show Find.
  func findInEditor() -> Bool {
    guard showingCode, !editorCovered, let window = mainWindow, window.attachedSheet == nil,
      MarkdownPanelHitArea.holdsKeyboard(in: window),
      let dock = markdownDock, changesThread(in: dock) == nil, let doc = dock.selected
    else { return false }
    guard !doc.isMedia, doc.loaded, doc.loadError == nil else {
      NSSound.beep()
      return true
    }
    let pane = dock.panes.focused
    if doc.mode == .preview { doc.mode = .edit }
    findInSource(doc.editor(in: pane), in: window) {
      self.showingCode && self.markdownDock === dock && dock.focused && !dock.showsChanges
        && dock.panes.focused == pane && dock.selected === doc && doc.showsSource
    }
    return true
  }

  /// A preview may need a moment to mount its source. The user can switch files,
  /// return to a chat or start typing in another field while it mounts.
  func findInSource(_ host: CodeEditorHost, in window: NSWindow, stillHere: @escaping @MainActor () -> Bool) {
    let previous = window.firstResponder, request = composerFocus
    let field = (previous as? NSTextView)?.delegate
    Task { @MainActor in
      for _ in 0..<25 where host.text.window == nil {
        guard stillHere(), composerFocus == request else { return }
        try? await Task.sleep(for: .milliseconds(20))
      }
      let current = window.firstResponder
      let stayed = current === previous && (current as? NSTextView)?.delegate === field
      guard stillHere(), composerFocus == request, !editorCovered, mainWindow === window,
        window.attachedSheet == nil, host.text.window === window, !host.text.isHiddenOrHasHiddenAncestor,
        !TerminalPanelMarker.covers(host.text), (current as? NSTextInputClient)?.hasMarkedText() != true,
        stayed || current === host.text || current === window || current == nil
      else { return }
      host.takeKeyboard()
      guard window.firstResponder === host.text else { return }
      let item = NSMenuItem()
      item.tag = NSTextFinder.Action.showFindInterface.rawValue
      host.text.performTextFinderAction(item)
    }
  }

  /// Not a picture or PDF, which is mentioned in a message instead.
  var askableDocument: MarkdownDocument? {
    guard showingCode, let dock = markdownDock, changesThread(in: dock) == nil, let doc = dock.selected,
      doc.url != nil, !doc.isMedia, doc.loaded, doc.loadError == nil
    else { return nil }
    return doc
  }

  func editorPaletteItems() -> [PaletteItem] {
    var out: [PaletteItem] = []
    if let doc = askableDocument {
      let selected = doc.showsCodeEditor && doc.caret.selected
      let what = selected ? EditorSelection.reference(doc.title, doc.caret.lines) : doc.title
      for ask in EditorQuickAsk.allCases {
        out.append(PaletteItem(
          id: "ask-" + ask.rawValue, category: "Actions", title: "\(ask.title): \(what)", subtitle: "Ask an agent about the code on screen",
          symbol: "sparkles", tint: Theme.accent, searchText: "ask agent code file selection", needsQuery: true,
          action: { [self] in quickAsk(doc, ask.instruction(selection: selected)) }))
      }
      out.append(PaletteItem(
        id: "ask-task", category: "Actions", title: "Hand Off as New Task…", subtitle: what,
        symbol: "arrowshape.turn.up.right", tint: Theme.accent, searchText: "new chat agent worktree code file selection",
        action: { [self] in openEditorTask(doc) }))
      if doc.showsCodeEditor {
        let host = doc.editor
        out.append(PaletteItem(
          id: "editor-go-to-line", category: "Editor", title: "Go to Line…", subtitle: "Jump to a line in \(doc.title)",
          symbol: "arrow.down.to.line", tint: Theme.textDim, shortcut: "⌃G", searchText: "jump line number",
          action: { host.onGoToLine?() }))
        out.append(PaletteItem(
          id: "editor-find-replace", category: "Editor", title: "Find and Replace…", subtitle: "Search and replace in \(doc.title)",
          symbol: "magnifyingglass", tint: Theme.textDim, shortcut: "⌥⌘F", searchText: "search replace text",
          action: { host.findAndReplace() }))
        if doc.server?.can("documentFormattingProvider") == true {
          out.append(PaletteItem(
            id: "editor-format-file", category: "Editor", title: "Format File", subtitle: doc.title,
            symbol: "text.alignleft", tint: Theme.textDim, shortcut: "⌥⇧F", searchText: "format code prettify",
            action: { host.format() }))
        }
        if doc.server != nil {
          out.append(PaletteItem(
            id: "editor-go-to-definition", category: "Editor", title: "Go to Definition", subtitle: doc.title,
            symbol: "arrow.turn.down.right", tint: Theme.textDim, shortcut: "F12", searchText: "jump symbol definition",
            action: { host.goToDefinition() }))
        }
        if !editorTrail.isEmpty {
          out.append(PaletteItem(
            id: "editor-go-back", category: "Editor", title: "Go Back", subtitle: "Previous location in the editor",
            symbol: "chevron.left", tint: Theme.textDim, shortcut: "⌃-", searchText: "navigate back definition",
            action: { host.goBack() }))
        }
      }
    }
    if changesShown, let thread = chromeThread, !changes(in: thread.cwd).listed.isEmpty {
      out.append(PaletteItem(
        id: "ask-changes", category: "Actions", title: "Explain These Changes", subtitle: thread.title,
        symbol: "sparkles", tint: Theme.accent, searchText: "ask agent diff review",
        action: { [self] in explainChanges(changes(in: thread.cwd), in: thread.id) }))
    }
    return out
  }

  /// Hands `doc`'s selection and `instruction` to an agent. The file is saved first: agents read
  /// the disk.
  ///
  /// `send` goes through the composer's own path, and only from an empty one: a message the user
  /// left half written there is added to, never sent for them.
  func askAgent(
    _ doc: MarkdownDocument, instruction: String, target: EditorAskTarget, send: Bool, in host: CodeEditorHost? = nil,
    done: @escaping (EditorAskOutcome) -> Void
  ) {
    guard let url = doc.url else { return done(.failed("Save this file first.")) }
    let project = editorProject(doc)?.id
    let cwd: String
    // Kept with `cwd`: the new chat has to be made in the checkout the path is written for.
    let source: ThreadInfo?
    switch target {
    case .chat(let id):
      guard let thread = threadInfo(for: id) else { return done(.failed("That chat is gone.")) }
      // Meanwhile the chat may have been archived, or the file moved to another checkout.
      guard editorTargets(doc).contains(where: { $0.id == id }) else { return done(.failed("“\(thread.title)” can't take this now. Pick another chat.")) }
      cwd = thread.cwd
      source = nil
    case .newChat:
      guard let home = projects.first(where: { $0.id == project }) else { return done(.failed("That project is gone.")) }
      if let blocked = writeBlocker(for: url) { return done(.failed(blocked)) }
      let found = editorSource(doc, url, in: home)
      cwd = found.cwd
      source = found
    }
    // Taken now: the save may ask a question, and the caret can move meanwhile.
    guard var selection = editorSelection(doc, for: cwd, in: host) else { return done(.failed("This file isn't open.")) }
    selection.unsaved = false
    let block = EditorHandoff.block(selection, instruction: instruction)
    let question = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
    MarkdownPanelActions.save(doc, in: mainWindow) { [weak self] saved in
      guard let self else { return }
      guard saved, doc.url == url else { return done(.failed(doc.saveError ?? "Not handed over: the file wasn't saved.")) }
      switch target {
      case .chat(let id):
        guard self.editorTargets(doc).contains(where: { $0.id == id }) else {
          return done(.failed("That chat can't take this any more. Pick another."))
        }
        Task { done(await self.deliver(block, to: id, send: send)) }
      case .newChat(let agent):
        guard let home = self.projects.first(where: { $0.id == project }) else { return done(.failed("That project is gone.")) }
        guard let source, self.editorSource(doc, url, in: home).cwd == source.cwd else {
          return done(.failed("The checkout this file belongs to changed. Try again."))
        }
        Task {
          do {
            // Shares the file's checkout, with that checkout's setup and cleanup rules.
            let chat = try await self.startCSVChat(block, path: url.path, in: home, agent: agent, source: source,
              title: question.isEmpty ? nil : ThreadSession.title(from: question), focus: !send)
            doc.discussionThread = chat.id
            done(send ? self.submitHandoff(in: chat, self.session(for: chat)) : .added(chat.id))
          } catch { done(.failed((error as? GitError)?.message ?? error.localizedDescription)) }
        }
      }
    }
  }

  private func deliver(_ block: String, to id: UUID, send: Bool) async -> EditorAskOutcome {
    // Off the main thread: a long chat not opened since launch takes a while to read.
    let session = if let thread = threadInfo(for: id) { await loadSession(for: thread) } else { nil as ThreadSession? }
    guard let thread = threadInfo(for: id) else { return .failed("That chat is gone.") }
    guard takesMessage(thread) else { return .failed("“\(thread.title)” can't take a message now. Pick another chat.") }
    let empty = (drafts[id] ?? "").isEmpty && (draftAttachments[id] ?? []).isEmpty
    guard send, empty, let session else {
      insertCSVSelection(block, in: id)
      return .added(id)
    }
    insertIntoComposer(block, thread: id, focus: false)
    let outcome = submitHandoff(in: thread, session)
    // The answer is what the user wants to see next, so its chat is put beside the code. What
    // couldn't be sent is in its message box, to be finished there.
    if case .sent = outcome { showAnswer(in: id) } else { selection = id }
    return outcome
  }

  /// Anything that keeps it from going leaves it in the message box.
  private func submitHandoff(in thread: ThreadInfo, _ session: ThreadSession) -> EditorAskOutcome {
    let id = thread.id
    if let draft = drafts[id], unavailableAgentMessage(for: thread) == nil {
      submitComposerDraft(draft.trimmingCharacters(in: .whitespacesAndNewlines), in: session)
    }
    guard drafts[id] != nil else { return .sent(id) }
    revealPanes()
    focusComposer(id)
    return .added(id)
  }

  /// Why `url` can't be written: its worktree is missing or on its way out.
  func writeBlocker(for url: URL) -> String? {
    if checkoutsBeingDeleted.contains(where: { editorPath(url, in: $0) != nil }) {
      return "This file's worktree is being removed. Use Save As to keep your edits."
    }
    guard let thread = threads.first(where: { worktreeUnavailable($0.id) && editorPath(url, in: $0.effectiveWorktreePath) != nil })
    else { return nil }
    return missingWorktrees.contains(thread.id)
      ? "This file's worktree is not on disk. Recreate it to save here, or use Save As."
      : "This file's worktree is being removed. Use Save As to keep your edits."
  }

  // MARK: Files panel actions

  /// For a link, the link's own name: renaming or trashing it leaves its target's tab alone.
  private func openDocuments(at url: URL) -> [(MarkdownDock, MarkdownDocument)] {
    // By name, but wherever its folder really is: /tmp and /private/tmp are one place.
    func name(_ url: URL) -> String {
      url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
    }
    let isLink = (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    return markdownDocks.values.flatMap { dock in
      dock.docs.filter { doc in
        doc.url.map { isLink ? name($0) == name(url) : Self.sameFile($0, url) } ?? false
      }.map { (dock, $0) }
    }
  }

  /// Nil once done, else what to tell the user.
  func createFile(_ name: String, in folder: String, cwd: String, thread: UUID?) -> String? {
    switch CheckoutFiles.destination(name, in: folder, root: cwd) {
    case .failure(let refusal): return refusal.message
    case .success(let url):
      if let blocked = writeBlocker(for: url) { return blocked }
      do { try CheckoutFiles.create(url) } catch { return error.message }
      openPanelDocument(url.path, project: thread.flatMap(threadInfo(for:))?.projectID, from: thread)
      if let doc = markdownDock?.selected { doc.mode = .edit }
      return nil
    }
  }

  func renameFile(_ path: String, to name: String, cwd: String, thread: UUID?) -> String? {
    let folder = (path as NSString).deletingLastPathComponent
    let from = URL(fileURLWithPath: cwd).appendingPathComponent(path)
    switch CheckoutFiles.destination(name, in: folder, root: cwd) {
    case .failure(let refusal): return refusal.message
    case .success(let url):
      if let blocked = writeBlocker(for: url) { return blocked }
      if name == (path as NSString).lastPathComponent { return nil }
      let open = openDocuments(at: from)
      // Its tab would go on pointing at the old name with edits that belong to the new one.
      guard !open.contains(where: \.1.isDirty) else { return "Save your changes to \(from.lastPathComponent) first." }
      if let moved = Self.movedAway(from, cwd: cwd) { return moved }
      do { try CheckoutFiles.rename(from, to: url) } catch { return error.message }
      for (dock, old) in open {
        if let path = old.url?.path { unsentAsks[path] = nil }
        let doc = makeDocument(url, mode: old.mode)
        doc.discussionThread = old.discussionThread
        doc.askPane = old.askPane
        doc.asking = old.asking
        doc.askTarget = old.askTarget
        // An empty one says nothing: another project's tab on this file may hold the question.
        if !old.askText.isEmpty { doc.askText = old.askText }
        doc.load()
        if old.isCode, old.mode == .edit { doc.jumpTo(line: old.restoredLine ?? old.caret.lines.lowerBound) }
        dock.replace(old, with: doc)
        old.close()
      }
      moveReaders(from: from, to: url)
      return nil
    }
  }

  /// The tree can be older than the disk: a folder on the way may be a link out of the checkout, or
  /// the name may be a folder. Checked again right before acting.
  private static func movedAway(_ url: URL, cwd: String) -> String? {
    let path = FileReference.relativePath(of: url.standardizedFileURL, inside: URL(fileURLWithPath: cwd).standardizedFileURL)
    guard let path, case .success = CheckoutFiles.destination(path, in: "", root: cwd) else {
      return "\(url.lastPathComponent) now leads outside this checkout."
    }
    let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
    return type == .typeRegular || type == .typeSymbolicLink ? nil : "\(url.lastPathComponent) is no longer a file here. Refresh the list."
  }

  func trashFile(_ path: String, cwd: String) -> String? {
    let url = URL(fileURLWithPath: cwd).appendingPathComponent(path)
    if let blocked = writeBlocker(for: url) { return blocked }
    if let moved = Self.movedAway(url, cwd: cwd) { return moved }
    let open = openDocuments(at: url)
    guard !open.contains(where: \.1.isDirty) else { return "\(url.lastPathComponent) has unsaved changes. Save or close it first." }
    do { try FileManager.default.trashItem(at: url, resultingItemURL: nil) } catch { return error.localizedDescription }
    for (dock, doc) in open { removeMarkdown(doc, from: dock) }
    moveReaders(from: url, to: nil)
    return nil
  }
}
