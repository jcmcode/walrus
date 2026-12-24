import AppKit
import SwiftUI
import WalrusCore

/// Where a file in the editor lives: its folder from the checkout down, and that checkout.
struct EditorFilePlace {
  var path: String
  /// Set when the checkout is a worktree.
  var branch: String?
  var root: String

  /// `chat` works in another checkout, so it doesn't see this file. By checkout rather than
  /// folder: a chat may run in a subfolder of the one the file is in.
  func isOutside(_ chat: ThreadInfo) -> Bool {
    guard chat.isWorktree else { return branch != nil }
    let theirs = chat.effectiveWorktreePath
    // /tmp and /private/tmp are one place.
    func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
    return theirs != root && real(theirs) != real(root)
  }
}

/// Handing what is open in the editor to an agent.
extension AppModel {
  /// `url` as an agent working in `cwd` would name it, or nil when it is outside that folder.
  func editorPath(_ url: URL, in cwd: String) -> String? {
    // Not `FileReference.resolve`: that reads links, where "#" and ":12" are not the name.
    let folder = URL(fileURLWithPath: cwd).standardizedFileURL, file = url.standardizedFileURL
    return FileReference.relativePath(of: file, inside: folder)
      ?? FileReference.relativePath(of: file.resolvingSymlinksInPath(), inside: folder.resolvingSymlinksInPath())
  }

  /// `url`'s folder as the editor's header shows it. Nil outside the project (the active one
  /// unless given).
  func editorPlace(_ url: URL, in project: Project? = nil) -> EditorFilePlace? {
    guard let project = project ?? activeProject else { return nil }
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
    return folder(project.path).map { EditorFilePlace(path: $0.isEmpty ? name : $0, branch: nil, root: project.path) }
  }

  /// What is selected in `doc`, named for a chat in `cwd` (absolute from another checkout).
  func editorSelection(_ doc: MarkdownDocument, for cwd: String) -> EditorSelection? {
    guard let url = doc.url, doc.loaded, doc.loadError == nil else { return nil }
    let path = editorPath(url, in: cwd) ?? url.path
    guard doc.showsCodeEditor else {
      return EditorSelection(path: path, lines: nil, text: nil, language: doc.language, unsaved: doc.isDirty)
    }
    let caret = doc.caret
    return EditorSelection(
      path: path, lines: caret.lines, text: caret.selected ? doc.editor.selectedLines(caret.lines) : nil,
      exact: caret.selected && caret.lines.count == 1 ? doc.editor.selectedText : nil,
      language: doc.language, unsaved: doc.isDirty)
  }

  /// The file on screen in the editor, when it belongs to `thread`'s checkout.
  func editorDocument(for thread: ThreadInfo) -> MarkdownDocument? {
    guard showingWorkspace, let dock = markdownDocks[thread.projectID], dock.isShown, changesThread(in: dock) == nil,
      let doc = dock.selected, let url = doc.url, doc.loaded, doc.loadError == nil, editorPath(url, in: thread.cwd) != nil
    else { return nil }
    return doc
  }

  /// `text` with the open file and lines appended when the composer's switch is on. Added to
  /// the message itself, so the chat shows what the agent was told.
  func addingEditorContext(to text: String, for thread: ThreadInfo) -> String {
    guard sendsEditorContext, let doc = editorDocument(for: thread),
      let selection = editorSelection(doc, for: thread.cwd)
    else { return text }
    return EditorHandoff.adding(selection, to: text)
  }

  /// The project whose editor has `doc` open.
  private func editorProject(_ doc: MarkdownDocument) -> Project? {
    let id = markdownDocks.first { $0.value.docs.contains { $0 === doc } }?.key
    return projects.first { $0.id == id }
  }

  /// `thread` is a chat with a message box that can take something now.
  private func takesHandoff(_ thread: ThreadInfo) -> Bool {
    !thread.archived && !thread.isHidden && !thread.isSubagent && thread.terminalHandoff != true
      && !worktreeUnavailable(thread.id) && unavailableAgentMessage(for: thread) == nil
  }

  /// Chats that can work on `doc`: those whose checkout holds it, the one in front first,
  /// then the one it was opened from, then the most recent.
  func editorTargets(_ doc: MarkdownDocument) -> [ThreadInfo] {
    guard let url = doc.url else { return [] }
    let front = companionOwner?.id
    func rank(_ t: ThreadInfo) -> Int { t.id == front ? 0 : t.id == doc.discussionThread ? 1 : 2 }
    // Worktrees can be kept inside the project's folder, whose own chats don't work on them.
    let place = editorPlace(url, in: editorProject(doc))
    var holds: [String: Bool] = [:]  // many chats share a folder; look at each once
    return threads.filter { t in
      guard takesHandoff(t) else { return false }
      let inside = holds[t.cwd] ?? (editorPath(url, in: t.cwd) != nil)
      holds[t.cwd] = inside
      return inside && place?.isOutside(t) != true
    }.sorted { (rank($0), $1.updated) < (rank($1), $0.updated) }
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

  /// Hand `doc`'s selection and `instruction` to an agent. The file is saved first: agents read
  /// the disk, and one asked about text it can't see would work on the wrong version.
  ///
  /// `send` goes through the composer's own path, and only from an empty one: a message the
  /// user left half written there is added to, never sent for them.
  func askAgent(
    _ doc: MarkdownDocument, instruction: String, target: EditorAskTarget, send: Bool,
    done: @escaping (EditorAskOutcome) -> Void
  ) {
    guard let url = doc.url else { return done(.failed("Save this file first.")) }
    let project = editorProject(doc)?.id
    let cwd: String
    // Kept with `cwd`: the new chat has to be made in the checkout the path is written for.
    // A worktree whose chats are all archived is still the place to work on its files.
    let targets = editorTargets(doc)
    let source = targets.first { $0.projectID == project } ?? threads.first {
      $0.projectID == project && $0.isWorktree && editorPath(url, in: $0.effectiveWorktreePath) != nil
    }
    switch target {
    case .chat(let id):
      guard let thread = threadInfo(for: id) else { return done(.failed("That chat is gone.")) }
      // Since it was picked, the chat can have been archived, or Save As moved the file to
      // another checkout.
      guard targets.contains(where: { $0.id == id }) else {
        return done(.failed("“\(thread.title)” can't take this file now. Pick another chat."))
      }
      cwd = thread.cwd
    case .newChat:
      cwd = source?.cwd ?? projects.first { $0.id == project }?.path ?? ""
    }
    // Taken now: the save may ask a question, and the caret can move meanwhile.
    guard var selection = editorSelection(doc, for: cwd) else { return done(.failed("This file isn't open.")) }
    selection.unsaved = false
    let block = EditorHandoff.block(selection, instruction: instruction)
    let question = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
    MarkdownPanelActions.save(doc, in: mainWindow) { [weak self] saved in
      guard let self else { return }
      guard saved, doc.url == url else { return done(.failed(doc.saveError ?? "Not handed over: the file wasn't saved.")) }
      switch target {
      case .chat(let id):
        Task { done(await self.deliver(block, to: id, send: send)) }
      case .newChat(let agent):
        guard let home = self.projects.first(where: { $0.id == project }) else { return done(.failed("That project is gone.")) }
        guard source.map({ self.threadInfo(for: $0.id)?.cwd == $0.cwd }) ?? true else {
          return done(.failed("The chat this file belongs to changed. Try again."))
        }
        Task {
          do {
            // Shares the checkout the file is in, with that checkout's setup and cleanup rules.
            let chat = try await self.startCSVChat(block, path: url.path, in: home, agent: agent, from: source?.id ?? doc.discussionThread,
              title: question.isEmpty ? nil : ThreadSession.title(from: question), focus: !send)
            doc.discussionThread = chat.id
            done(send ? self.submitHandoff(in: chat, self.session(for: chat)) : .added(chat.id))
          } catch { done(.failed((error as? GitError)?.message ?? error.localizedDescription)) }
        }
      }
    }
  }

  private func deliver(_ block: String, to id: UUID, send: Bool) async -> EditorAskOutcome {
    // Loaded off the main thread: a long chat not opened since launch takes a while to read.
    let session = if let thread = threadInfo(for: id) { await loadSession(for: thread) } else { nil as ThreadSession? }
    guard let thread = threadInfo(for: id) else { return .failed("That chat is gone.") }
    guard takesHandoff(thread) else { return .failed("“\(thread.title)” can't take a message now. Pick another chat.") }
    let empty = (drafts[id] ?? "").isEmpty && (draftAttachments[id] ?? []).isEmpty
    guard send, empty, let session else {
      insertCSVSelection(block, in: id)
      return .added(id)
    }
    insertIntoComposer(block, thread: id, focus: false)
    let outcome = submitHandoff(in: thread, session)
    // The answer is what the user wants to see next, so its chat is put beside the code. What
    // couldn't be sent is in its message box, to be finished there.
    if case .sent = outcome { showQuietly(id) } else { selection = id }
    return outcome
  }

  /// Send the draft that was just written for `thread`. Anything that keeps it from going
  /// leaves it in the message box.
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

  /// Why `url` can't be written now: it is in a worktree that is missing or on its way out.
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

  /// Tabs on `url` itself. For a link that is the link's own name: renaming or trashing it
  /// leaves the file it points at, and that file's tab, alone.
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
      // Each tab stays where it was, on the new name.
      for (dock, old) in open {
        guard let at = dock.docs.firstIndex(where: { $0 === old }) else { continue }
        if let path = old.url?.path { unsentAsks[path] = nil }
        let doc = makeDocument(url, mode: old.mode)
        doc.discussionThread = old.discussionThread
        doc.asking = old.asking
        // An empty one says nothing: another project's tab on this file may hold the question.
        if !old.askText.isEmpty { doc.askText = old.askText }
        doc.load()
        if old.isCode, old.mode == .edit { doc.jumpTo(line: old.restoredLine ?? old.caret.lines.lowerBound) }
        dock.docs[at] = doc
        if dock.selectedID == old.id { dock.selectedID = doc.id }
        old.close()
      }
      return nil
    }
  }

  /// The tree can be older than the disk: a folder on the way may now be a link out of the
  /// checkout, or the name may be a folder. Looked at again right before acting.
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
    return nil
  }
}
