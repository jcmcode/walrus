import SwiftUI
import WalrusCore

/// Message box + agent pickers, `/` slash commands, `@file` fuzzy autocomplete,
/// follow-up queuing, and prompt history. Enter sends, Shift-Enter inserts a newline.
struct ComposerView: View {
  @Environment(AppModel.self) private var model
  @Environment(\.workspaceCovered) private var covered
  @Bindable var session: ThreadSession
  @State private var text = ""
  @State private var popupIndex = 0
  @State private var searchResults = FileSearch.Results()
  @State private var pendingMentionKey: (key: ComposerKey, text: String)?
  @State private var history = PromptHistory()
  @State private var focused = false
  @State private var editorHeight: CGFloat = 18
  /// `model.draftRestores` for this thread as of the last time `text` was loaded from the
  /// model. Behind it, the draft was rewritten from outside and the editor hasn't caught up.
  @State private var restoresSeen = 0
  /// What the text view itself holds, which can lag `text` (see `ComposerEditorSync`).
  @State private var editor = ComposerEditorSync()
  /// Bound to the thread's pane so its drop overlay also shows over the editor.
  var dropTargeted: Binding<Bool> = .constant(false)
  /// The unified chat's layout: one agent-and-model menu at the bottom right (which can
  /// also hand the chat to another agent), an attach button, and quieter chrome.
  var unified = false

  /// Anything but whitespace. Asked by every option-bar density in each pass (several
  /// times per keystroke), so it stops at the first such character instead of trimming
  /// a copy of the whole draft.
  private var hasText: Bool {
    !text.unicodeScalars.allSatisfy(CharacterSet.whitespacesAndNewlines.contains)
  }
  /// The draft revision this composer should show: rewrites from outside
  /// (`model.draftRestores`) and edits made in another composer of the same thread
  /// (`ComposerPeers`), such as a subagent open both in a pane and in its parent's sheet.
  private var currentRevision: Int {
    model.composerRevision(session.thread.id)
  }
  /// The draft is changing under this composer: a queued prompt's edit is on its way back,
  /// or a newer revision hasn't reached the editor. Keys that act on the empty composer
  /// (answering a permission prompt) wait for it.
  private var draftInFlight: Bool {
    session.returningEdit || restoresSeen != currentRevision || editor.installed != currentRevision
  }
  private var attachments: [Attachment] { model.draftAttachments[session.thread.id] ?? [] }
  /// Something to send: text, attachments, or both.
  private var canSend: Bool { hasText || !attachments.isEmpty }
  /// A turn is in progress (stop button visible). Messages can still be queued!
  private var turnRunning: Bool { session.status == .working || session.status == .needsInput }

  /// Commands matching the "/query" being typed.
  private var slashMatches: [SessionChoice] {
    guard text.hasPrefix("/"), !text.contains(" "), !text.contains("\n") else { return [] }
    let q = text.dropFirst().lowercased()
    return session.commands.filter {
      q.isEmpty || $0.name.lowercased().trimmingPrefix("/").contains(q)
    }
  }

  /// Active `@query` token at the end of `text` (preceded by start or whitespace).
  ///
  /// Read several times in every pass, so it walks back only over the last word: the
  /// token can't hold whitespace, and a search for the last "@" scanned the whole draft.
  ///
  /// None in a remote chat: the files are on the device, and none here are the project's.
  private var mentionQuery: (range: Range<String.Index>, query: String)? {
    guard !session.thread.isRemote else { return nil }
    var atIdx = text.endIndex
    while true {
      guard atIdx > text.startIndex else { return nil }
      atIdx = text.index(before: atIdx)
      let c = text[atIdx]
      if c == "@" { break }
      if c.isWhitespace { return nil }
    }
    if atIdx > text.startIndex {
      let prev = text[text.index(before: atIdx)]
      guard prev.isWhitespace else { return nil }
    }
    guard slashMatches.isEmpty else { return nil }
    return (atIdx..<text.endIndex, String(text[text.index(after: atIdx)...]))
  }

  private var fileSearch: FileSearch? {
    guard let query = mentionQuery?.query, !query.isEmpty else { return nil }
    let cwd = session.thread.cwd
    return FileSearch(cwd: cwd, paths: model.fileIndex[cwd] ?? [], query: query, limit: 8)
  }

  private var fileMatches: [String] {
    if mentionQuery?.query == "" { return Array((model.fileIndex[session.thread.cwd] ?? []).prefix(8)) }
    return searchResults.matches(for: fileSearch).map(\.path)
  }

  private var hasPopup: Bool { !slashMatches.isEmpty || !fileMatches.isEmpty }

  private var awaitingMention: Bool {
    guard mentionQuery != nil else { return false }
    // A failed listing leaves the index nil for good; waiting on it would swallow Enter and Tab.
    if mentionError != nil { return false }
    return model.fileIndex[session.thread.cwd] == nil || fileSearch != searchResults.request
  }

  /// Why `@` has nothing to offer: `git ls-files` failed, so the list is missing, not empty.
  private var mentionError: String? {
    guard mentionQuery != nil, model.fileIndex[session.thread.cwd] == nil else { return nil }
    return model.fileIndexErrors[session.thread.cwd]
  }
  private var popupCount: Int { !slashMatches.isEmpty ? min(slashMatches.count, 8) : fileMatches.count }

  var body: some View {
    let unifiedGroups = unified ? model.unifiedModelGroups(live: session) : []
    VStack(spacing: 0) {
      if !session.queued.isEmpty { queuedBar }
      if !slashMatches.isEmpty {
        slashPopup
      } else if !fileMatches.isEmpty {
        mentionPopup
      } else if let failure = mentionError {
        popup("Files") {
          Text(failure)
            .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }

      VStack(spacing: 10) {
        if Theme.finish == .racing { controlsRow(unifiedGroups: unifiedGroups) }
        if let notice = session.submissionNotice {
          Text(notice)
            .font(Theme.ui(11)).foregroundStyle(Theme.amber)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        EditorContextChip(thread: session.thread)
        if !attachments.isEmpty {
          AttachmentTray(attachments: attachments, onOpenImage: openAttachment) {
            model.removeAttachments([$0], from: session.thread.id)
          }
          let missingFiles = session.missingComposerFiles
          if missingFiles > 0 {
            Text(missingFiles == 1
              ? "Not sent: an attachment can't be found. Reconnect its volume, or remove it to send without it."
              : "Not sent: \(missingFiles) attachments can't be found. Reconnect their volume, or remove them to send without them.")
              .font(Theme.ui(11)).foregroundStyle(Theme.amber)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        ZStack(alignment: .topLeading) {
          if text.isEmpty {
            Text(placeholder)
            .font(Theme.ui(13))
            .foregroundStyle(Theme.textFaint)
            .lineLimit(1)
            .allowsHitTesting(false)
          }
          ComposerTextView(
            text: editorText, focused: editorFocus, height: $editorHeight, dropTargeted: dropTargeted,
            revision: restoresSeen, sync: editor,
            onKey: { handleKey($0, $1) },
            onAttach: { model.attach($0, to: session.thread.id) }
          )
          .frame(height: editorHeight)
        }

        if Theme.finish != .racing { controlsRow(unifiedGroups: unifiedGroups) }
      }
      .padding(.horizontal, 14).padding(.top, 11).padding(.bottom, unified ? 8 : 11)
      .finishedSurface(.composer, emphasized: focused, shadow: (Theme.floatShadow(0.24), 10, 3)) {
        if unified {
          let shape = RoundedRectangle(cornerRadius: Theme.corner(16), style: .continuous)
          Color.clear.themedSurface(.panel, in: shape)
            .overlay(shape.stroke(focused ? Theme.textFaint : Theme.borderStrong, lineWidth: 1))
        } else {
          let shape = RoundedRectangle(cornerRadius: Theme.corner(12))
          Color.clear.themedSurface(.panel, in: shape)
            .overlay(shape.stroke(focused ? Theme.accent : Theme.borderStrong, lineWidth: focused ? 1.5 : 1))
        }
      }
      .animation(.spring(response: 0.28, dampingFraction: 0.85), value: attachments.map(\.id))
    }
    .padding(.horizontal, 26).padding(.bottom, 14).padding(.top, 6)
    .frame(maxWidth: 832)
    .frame(maxWidth: .infinity)
    .themedSurface(.content)
    .fileSearch(fileSearch, results: $searchResults)
    .task(id: mentionQuery != nil) {
      guard mentionQuery != nil, model.fileIndex[session.thread.cwd] == nil else { return }
      _ = await model.loadFileIndex(for: session.thread.cwd)
    }
    .onChange(of: awaitingMention) { _, waiting in
      guard !waiting, let pending = pendingMentionKey, pending.text == text else { return }
      pendingMentionKey = nil
      if focused, !handleKey(pending.key, []), pending.key == .tab {
        NSApp.keyWindow?.selectNextKeyView(nil)
      }
    }
    .task(id: unified) {
      // The model menu lists every agent's models; fetch what they advertised when unified
      // chat is on, including if it is turned on mid-session.
      guard unified, model.statusOffers == nil, !Snapshots.isIsolatedRun else { return }
      model.refreshStatusOffers()
    }
    .onAppear {
      reloadDraft()
      focused = !covered && model.selection == session.thread.id && model.quietPane != session.thread.id
      if model.quietPane == session.thread.id { model.quietPane = nil }
      // Another composer of this thread edited the draft: show it. Not this one's own edits.
      editor.adopt = { [self] in reloadDraft() }
      model.composerPeers.join(session.thread.id, editor)
    }
    .onDisappear {
      model.composerPeers.leave(session.thread.id, editor)
    }
    .onChange(of: focused) { _, isFocused in
      if !isFocused { pendingMentionKey = nil }
      if isFocused { model.warmPromptRecall(for: session.thread) }
      // Only a chat that isn't in front yet: selecting the one that is brings it out from behind
      // the editor, and a focus landing just after the user maximized it must not.
      if isFocused, model.selection != session.thread.id, model.workspace.threadIDs.contains(session.thread.id) {
        model.selection = session.thread.id
      }
      if isFocused, covered { focused = false }
    }
    .onChange(of: covered) { _, covered in
      if covered { focused = false }
    }
    .onChange(of: model.selection) { _, id in
      if id != session.thread.id { focused = false }
    }
    .onChange(of: model.composerFocus) { _, request in
      if request?.thread == session.thread.id, !covered { focused = true }
    }
    .onChange(of: text) {
      if pendingMentionKey?.text != text { pendingMentionKey = nil }
      if popupIndex != 0 { popupIndex = 0 }
    }
    .onChange(of: model.draftRestores[session.thread.id]) { _, _ in
      // A send, return or insertion supersedes any recalled prompt this editor was showing.
      history.reset()
      reloadDraft()
    }
  }

  private var placeholder: String {
    if unified {
      if turnRunning { return "Queue a follow-up…" }
      return session.rows.isEmpty ? "Describe a task or ask a question" : "Ask for follow-up changes"
    }
    let hint = session.thread.isRemote ? "(/ commands)" : "(@ files, / commands)"
    return turnRunning
      ? "Queue a follow-up for \(session.spec.name)…  \(hint)"
      : "Message \(session.spec.name)…  \(hint)"
  }

  /// An attachment is a file of this Mac wherever the agent runs; only the Files panel that
  /// shows pictures isn't there for a remote chat.
  private func openAttachment(_ path: String) {
    if session.thread.isRemote { FileActions.openAttachment(path) } else { model.openFile(path, in: session.thread.id) }
  }

  /// Show the model's draft as it is now, and count its revision as seen.
  private func reloadDraft() {
    text = model.drafts[session.thread.id] ?? ""
    restoresSeen = currentRevision
  }

  /// A focus request made just before the pane was covered lands after it. Read when it does,
  /// so a composer that can't be seen never takes the keyboard.
  private var editorFocus: Binding<Bool> {
    Binding(get: { focused && !covered }, set: { focused = $0 })
  }

  /// The editor writes through here, so the model's draft changes in the same step as the
  /// text. Copied over later (in an `onChange`), a returned prompt merged in between would
  /// be overwritten by the older keystroke, or the keystroke by the merge.
  private var editorText: Binding<String> {
    Binding(get: { text }, set: { nativeEdit($0) })
  }

  /// An edit made in the text view. Until the view has installed the newest revision of
  /// the draft, it edits an older one: every such edit (not only the first, since an IME
  /// composition keeps the view from installing for a while) is made to the model's draft
  /// instead, from what the view held just before it.
  private func nativeEdit(_ value: String) {
    let id = session.thread.id
    let current = currentRevision
    guard editor.installed != current else { return setText(value) }
    let rewritten = model.drafts[id] ?? ""
    let placed = ReturnedPrompt.rebase(edit: value, of: editor.editedFrom, onto: rewritten) ?? rewritten
    restoresSeen = current
    setText(placed)
  }

  /// Every edit made here goes through this; text loaded from the model (`onAppear`, a
  /// restore) is assigned directly. A prompt recalled with ⌘↑ is not the draft: what was
  /// typed before stays saved, so leaving the thread or quitting mid-recall can't lose it.
  ///
  /// An edit that lands after the draft was rewritten from outside but before the editor
  /// loaded the result is made to the rewritten draft instead, so neither overwrites the
  /// other (`ReturnedPrompt.rebase`). If it can't be placed, the rewrite wins: a returned
  /// prompt may be the only copy of what the user wrote, and a keystroke is easy to redo.
  private func setText(_ value: String) {
    let id = session.thread.id
    var value = value
    let restores = currentRevision
    if restores != restoresSeen {
      restoresSeen = restores
      let rewritten = model.drafts[id] ?? ""
      value = ReturnedPrompt.rebase(edit: value, of: text, onto: rewritten) ?? rewritten
    }
    if text != value {
      session.cancelComposerFileCheck()
      text = value
    }
    let draft = history.draft(showing: value)
    let saved = draft.isEmpty ? nil : draft
    guard model.drafts[id] != saved else { return }
    model.drafts[id] = saved
    // Other composers of this thread take the edit; this one already shows it.
    if model.composerPeers.edited(id, by: editor) {
      restoresSeen = currentRevision
      if editor.buffer == text { editor.installed = restoresSeen }
    }
  }

  // MARK: Pieces

  private var queuedBar: some View {
    VStack(alignment: .leading, spacing: 4) {
      ForEach(Array(session.queued.enumerated()), id: \.offset) { idx, msg in
        HStack(spacing: 7) {
          Text("Queued")
            .font(Theme.ui(10, .semibold))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .background(Theme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: Theme.corner(3)))
          Text(msg.isEmpty ? "Attachments" : msg)
            .font(Theme.ui(11.5))
            .foregroundStyle(Theme.textDim)
            .lineLimit(1)
          Spacer()
          if idx == 0 {
            Text("\(session.queued.count) waiting")
              .font(Theme.mono(10))
              .foregroundStyle(Theme.textFaint)
          }
          // No ids from a session host that predates queue editing: the rows are display-only.
          if let ids = session.queuedIDs, ids.indices.contains(idx) {
            QueuedRowControls(
              steer: session.steerableIDs.contains(ids[idx]) ? { session.steerQueued(ids[idx]) } : nil,
              edit: {
                session.removeQueued(ids[idx], edit: true)
                focused = !covered
              },
              remove: { session.removeQueued(ids[idx], edit: false) })
          }
        }
      }
    }
    .padding(.horizontal, 12).padding(.vertical, 7)
    .outlined(Theme.sidebar, radius: Theme.radius + 2)
    .padding(.bottom, 6)
  }

  @ViewBuilder
  private var actionButtons: some View {
    HStack(spacing: 6) {
      if turnRunning {
        if canSend {
          Button { submit() } label: {
            Image(systemName: "text.badge.plus")
              .font(.system(size: 11.5, weight: .semibold))
              .frame(width: 26, height: 26)
              .background(Theme.accent.opacity(0.18), in: Circle())
              .overlay(Circle().stroke(Theme.accent.opacity(0.5), lineWidth: 1))
              .foregroundStyle(Theme.accent)
          }
          .buttonStyle(.plain)
          .help("Queue follow-up (⏎)")
        }
        Button {
          session.cancel()
        } label: {
          Image(systemName: "stop.fill")
            .font(.system(size: 10))
            .frame(width: 26, height: 26)
            .background(Theme.red.opacity(0.18), in: Circle())
            .overlay(Circle().stroke(Theme.red.opacity(0.5), lineWidth: 1))
            .foregroundStyle(Theme.red)
        }
        .buttonStyle(.plain)
        .help("Stop (⌘.)")
      } else {
        Button { submit() } label: {
          Image(systemName: "arrow.up")
            .font(.system(size: 11.5, weight: .bold))
            .frame(width: 26, height: 26)
            .background(canSend ? Theme.accent : Theme.raised, in: Circle())
            .foregroundStyle(canSend ? Theme.onAccent : Theme.textFaint)
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .help("Send (⏎)")
      }
    }
  }

  private var slashPopup: some View {
    popup("Commands") {
      ForEach(Array(slashMatches.prefix(8).enumerated()), id: \.element.id) { i, c in
        popupRow(i, onTap: { completeSlash(c) }) {
          HStack(spacing: 8) {
            Text("/" + c.name.trimmingPrefix("/"))
              .font(Theme.mono(12, .medium))
              .foregroundStyle(i == popupIndex ? Theme.accent : Theme.text)
            if let d = c.detail {
              Text(d).font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted).lineLimit(1)
            }
            Spacer()
          }
        }
      }
    }
  }

  private var mentionPopup: some View {
    popup("Files") {
      ForEach(Array(fileMatches.enumerated()), id: \.element) { i, path in
        let name = (path as NSString).lastPathComponent
        let dir = (path as NSString).deletingLastPathComponent
        popupRow(i, onTap: { completeMention(path) }) {
          HStack(spacing: 7) {
            Image(systemName: FileIcon.symbol(for: path))
              .font(.system(size: 11))
              .foregroundStyle(FileIcon.color(for: path))
              .frame(width: 14)
            Text(name)
              .font(Theme.ui(12, .medium))
              .foregroundStyle(Theme.text)
              .lineLimit(1)
            if !dir.isEmpty {
              Text(dir)
                .font(Theme.mono(10.5))
                .foregroundStyle(Theme.textMuted)
                .lineLimit(1).truncationMode(.head)
            }
            Spacer()
          }
        }
      }
    }
  }

  /// The floating completion list above the editor, shared by `/` commands and `@` files.
  private func popup(_ title: String, @ViewBuilder rows: () -> some View) -> some View {
    VStack(alignment: .leading, spacing: 1) {
      HStack {
        SectionLabel(title)
        Spacer()
        KeyHint("⇥")
      }
      .padding(.horizontal, 10).padding(.top, 5).padding(.bottom, 3)
      rows()
    }
    .padding(4)
    .themedSurface(.popover, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
    .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).stroke(Theme.borderStrong, lineWidth: 1))
    .shadow(color: Theme.floatShadow(0.35), radius: 12, y: 4)
    .padding(.bottom, 6)
  }

  private func popupRow(_ i: Int, onTap: @escaping () -> Void, @ViewBuilder content: () -> some View) -> some View {
    content()
      .padding(.horizontal, 10).padding(.vertical, 5)
      .background(
        i == popupIndex ? Theme.selected : .clear,
        in: RoundedRectangle(cornerRadius: Theme.corner(5))
      )
      .contentShape(Rectangle())
      .onTapGesture(perform: onTap)
  }

  // MARK: Option pills

  /// How much of the option bar is collapsed into the "more" menu.
  private enum Density: Int, CaseIterable {
    case full  // everything inline
    case toggles  // on/off chips stay (Fast mode, Ultracode); other secondary settings in overflow
    case compact  // secondary settings in overflow
    case minimal  // only model + mode inline; effort too moves to overflow
    case iconMode  // mode shrinks to its icon
    case tiny  // model inline; mode + the rest in overflow
  }

  private func isPrimary(_ s: SessionSetting) -> Bool { s.category == "thought_level" }

  private func inlineSettings(_ d: Density) -> [SessionSetting] {
    switch d {
    case .full: return session.settings
    case .toggles: return session.settings.filter { isPrimary($0) || $0.isToggle }
    case .compact: return session.settings.filter(isPrimary)
    case .minimal, .iconMode, .tiny: return []
    }
  }

  private func overflowSettings(_ d: Density) -> [SessionSetting] {
    switch d {
    case .full: return []
    case .toggles: return session.settings.filter { !isPrimary($0) && !$0.isToggle }
    case .compact: return session.settings.filter { !isPrimary($0) }
    case .minimal, .iconMode, .tiny: return session.settings
    }
  }

  private func controlsRow(unifiedGroups: [UnifiedModelCatalog.Group]) -> some View {
    ViewThatFits(in: .horizontal) {
      ForEach(Density.allCases, id: \.rawValue) { d in controls(d, unifiedGroups: unifiedGroups) }
    }
  }

  private func controls(_ d: Density, unifiedGroups: [UnifiedModelCatalog.Group]) -> some View {
    HStack(spacing: 6) {
      if unified {
        UnifiedAttachButton { model.attach($0, to: session.thread.id) }
      } else if !session.models.isEmpty {
        pill("Model", "cpu", session.models, session.currentModel) {
          session.setModel($0)
        }
      }
      if !session.modes.isEmpty && d != .tiny {
        modePill(iconOnly: d == .iconMode)
      }
      ForEach(inlineSettings(d)) { s in settingControl(s) }
      let extra = overflowSettings(d)
      let modeInOverflow = d == .tiny && !session.modes.isEmpty
      if !extra.isEmpty || modeInOverflow {
        overflowMenu(extra, includeMode: modeInOverflow)
      }
      if session.status == .starting {
        HStack(spacing: 5) {
          ProgressView().controlSize(.mini).scaleEffect(0.65)
          if d == .full {
            Text("Connecting…").font(Theme.mono(10.5)).foregroundStyle(Theme.textMuted)
          }
        }
        .padding(.leading, 4)
      }
      Spacer(minLength: 0)
      // The unified chat's narrowest row keeps the agent's logo and the model, and drops the ring.
      if let pct = session.contextPercent, !(unified && d == .tiny) {
        ContextRing(percent: pct, used: session.contextUsed, size: session.contextSize).fixedSize()
      }
      if unified { unifiedPicker(groups: unifiedGroups, showsAgentName: d == .full || d == .compact) }
      actionButtons
    }
  }

  /// The harness and model this chat runs on, and every other agent's models: picking one of
  /// those continues this chat on that agent (`AppModel.applyUnifiedPick`).
  private func unifiedPicker(groups: [UnifiedModelCatalog.Group], showsAgentName: Bool) -> some View {
    let thread = session.thread
    let blocker = model.agentSwitchBlocker(thread)
    // Off only when the menu offers nothing: no model of this agent to pick (cached offers
    // count, so a session still connecting can be set up) and no other agent to switch to.
    let ownModels = groups.first { $0.agent == thread.agent }?.entries.contains { $0.model != nil } ?? false
    let otherAgents = blocker == nil && groups.contains { $0.agent != thread.agent }
    return UnifiedModelPicker(
      groups: groups, agent: thread.agent, agentName: session.spec.name,
      model: session.currentModel, otherAgentsBlocked: blocker, showsAgentName: showsAgentName,
      device: model.deviceLabel(thread)
    ) { model.applyUnifiedPick($0, in: session) }
    .disabled(!ownModels && !otherAgents)
  }

  private func modePill(iconOnly: Bool) -> some View {
    pill(
      "Mode", Self.modeIcon(session.currentMode ?? ""), session.modes, session.currentMode,
      detail: "⇧⇥ in the message box steps to the next mode",
      choiceIcon: { Self.modeIcon($0.id) }, iconOnly: iconOnly
    ) { session.setMode($0) }
  }

  @ViewBuilder
  private func settingControl(_ s: SessionSetting) -> some View {
    if s.isToggle {
      SettingToggleChip(setting: s) { toggle(s) }
    } else {
      pill(
        s.name, Self.categoryIcon(s), s.choices, s.current,
        prefix: Self.settingPrefix(s), detail: s.detail
      ) { session.setSetting(s.id, value: $0) }
    }
  }

  private func toggle(_ s: SessionSetting) {
    if let c = s.isOn ? s.offChoice : s.onChoice { session.setSetting(s.id, value: c.id) }
  }

  private func overflowMenu(_ items: [SessionSetting], includeMode: Bool) -> some View {
    Menu {
      if includeMode {
        Menu {
          choiceButtons(session.modes, session.currentMode, icon: { Self.modeIcon($0.id) }) {
            session.setMode($0)
          }
        } label: {
          Label("Mode: " + (session.modes.first { $0.id == session.currentMode }?.name ?? "—"),
            systemImage: Self.modeIcon(session.currentMode ?? ""))
        }
      }
      ForEach(items) { s in
        if s.isToggle {
          Button { toggle(s) } label: {
            Label(s.name, systemImage: s.isOn ? "checkmark.circle.fill" : "circle")
          }
          .help(s.detail ?? "")
        } else {
          Menu {
            choiceButtons(s.choices, s.current) { session.setSetting(s.id, value: $0) }
          } label: {
            Label(
              "\(Self.settingPrefix(s) ?? s.name): \(s.choices.first { $0.id == s.current }?.name ?? "—")",
              systemImage: Self.categoryIcon(s))
          }
        }
      }
    } label: {
      Image(systemName: "ellipsis")
        .font(.system(size: 10, weight: .bold))
        // Tinted while a toggle inside is on, as in a new chat.
        .foregroundStyle(items.contains(where: \.isOn) ? Theme.accent : Theme.textMuted)
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .padding(.horizontal, 8).padding(.vertical, 3.5)
    .modifier(PillChrome(quiet: unified))
    .help((["More settings"] + items.filter(\.isOn).map { "On: " + $0.name }).joined(separator: "\n"))
  }

  @ViewBuilder
  private func choiceButtons(
    _ choices: [SessionChoice], _ current: String?, icon: ((SessionChoice) -> String)? = nil,
    _ set: @escaping (String) -> Void
  ) -> some View {
    ForEach(choices) { c in
      Button {
        set(c.id)
      } label: {
        let sel = c.id == current
        let sym = sel ? "checkmark" : (icon?(c) ?? "")
        if let d = c.detail, !d.isEmpty {
          if sym.isEmpty {
            Text(c.name)
            Text(d)
          } else {
            Label {
              Text(c.name)
              Text(d)
            } icon: {
              Image(systemName: sym)
            }
          }
        } else if sym.isEmpty {
          Text(c.name)
        } else {
          Label(c.name, systemImage: sym)
        }
      }
      .help(c.detail ?? "")
    }
  }

  private func pill(
    _ title: String, _ icon: String, _ choices: [SessionChoice], _ current: String?,
    prefix: String? = nil, detail: String? = nil,
    choiceIcon: ((SessionChoice) -> String)? = nil, iconOnly: Bool = false,
    _ set: @escaping (String) -> Void
  ) -> some View {
    let value = choices.first { $0.id == current }?.name ?? title
    return Menu {
      Section(title) {
        choiceButtons(choices, current, icon: choiceIcon, set)
      }
    } label: {
      HStack(spacing: 4) {
        Image(systemName: icon)
          .font(.system(size: 9.5))
          .foregroundStyle(Theme.textMuted)
        if !iconOnly {
          Text(prefix.map { "\($0): \(value)" } ?? value)
            .font(Theme.ui(11.5, .medium))
            .foregroundStyle(Theme.textDim)
            .lineLimit(1)
        }
      }
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.visible)
    .fixedSize()
    .padding(.horizontal, 8).padding(.vertical, 3.5)
    .modifier(PillChrome(quiet: unified))
    .help((detail.map { $0 + "\n" } ?? "") + (iconOnly ? "\(title): \(value)" : title))
  }

  /// "Effort" for thought-level options, else nil (the value alone is clear, e.g. model).
  static func settingPrefix(_ s: SessionSetting) -> String? {
    if s.category == "thought_level" {
      let n = s.name.lowercased()
      return n.contains("effort") ? "Effort" : (n.contains("thought") ? "Thinking" : s.name)
    }
    return s.name
  }

  static func categoryIcon(_ s: SessionSetting) -> String {
    let key = ((s.category ?? "") + " " + s.id + " " + s.name).lowercased()
    if key.contains("thought") || key.contains("effort") || key.contains("reasoning") {
      return "brain"
    }
    if key.contains("speed") || key.contains("fast") { return "bolt.fill" }
    if key.contains("model_config") || key.contains("ultra") { return "sparkles" }
    if key.contains("agent") { return "person.2" }
    if key.contains("plan") || key.contains("collab") { return "list.bullet.clipboard" }
    return "slider.horizontal.3"
  }

  static func modeIcon(_ id: String) -> String {
    let k = id.lowercased()
    if k.contains("plan") { return "list.bullet.clipboard" }
    if k.contains("bypass") || k.contains("yolo") || k.contains("full") || k.contains("dangerous") {
      return "exclamationmark.shield"
    }
    if k.contains("accept") || k.contains("edit") { return "pencil.line" }
    if k.contains("auto") || k == "agent" { return "wand.and.stars" }  // Codex calls its auto mode "agent"
    if k.contains("dont") || k.contains("deny") { return "hand.raised" }
    if k.contains("default") || k.contains("ask") || k.contains("manual") || k.contains("read") {
      return "hand.point.up.left"
    }
    return "slider.horizontal.3"
  }

  // MARK: Behaviour

  /// Returns true when the composer consumed the key; otherwise the editor handles it.
  /// Modifiers are matched exactly: ⇧⌘↑ must stay "select to start" rather than load
  /// history over the draft, and ⇧-/⌥-/⌃-Return insert a line break.
  private func handleKey(_ key: ComposerKey, _ modifiers: NSEvent.ModifierFlags) -> Bool {
    let slashes = slashMatches
    let files = fileMatches
    let plain = modifiers.isEmpty
    // ⇧Tab steps the permission mode, like the agents' own CLIs. With nowhere to step,
    // it moves focus as before.
    if key == .backtab { return modifiers == .shift && cycleMode() }
    // ⌥⌘⏎ answers a pending permission with "always allow". Only this explicit chord
    // does: plain ⏎ keeps answering with the agent's first allow option. Not ⌘⏎, which
    // the diff panel shows for Commit: a slip there must not grant a standing permission.
    if key == .enter, modifiers == [.command, .option] { return allowAlways() }
    if key != .up && key != .down && !plain { return false }
    // Enter may arrive before the last keystroke's search finishes. Resolve the
    // completion first so it can't send a half-typed mention as a prompt.
    if (key == .enter || key == .tab), awaitingMention {
      pendingMentionKey = (key, text)
      return true
    }
    /// Enter and Tab accept the highlighted completion when a popup is open.
    func completeHighlighted() -> Bool {
      if !slashes.isEmpty {
        completeSlash(slashes[min(popupIndex, slashes.count - 1)])
      } else if !files.isEmpty {
        completeMention(files[min(popupIndex, files.count - 1)])
      } else {
        return false
      }
      return true
    }
    switch key {
    case .enter:
      if completeHighlighted() { return true }
      if draftInFlight {
        // Show what is arriving; never answer a prompt (or send) on a draft not yet seen.
        if restoresSeen != currentRevision { reloadDraft() }
        return true
      }
      if let p = session.permission, !canSend {
        if let o = p.options.first(where: { $0.kind.hasPrefix("allow") }) {
          session.respond(promptID: p.id, optionID: o.id)
        }
        return true
      }
      submit()
      return true
    case .tab:
      return completeHighlighted()
    case .escape:
      pendingMentionKey = nil
      if !slashes.isEmpty {
        setText("")
        return true
      }
      if !files.isEmpty || awaitingMention, let mq = mentionQuery {
        var rest = text
        rest.removeSubrange(mq.range)
        setText(rest)
        return true
      }
      if !canSend, session.permission != nil, draftInFlight { return true }
      if !canSend, let p = session.permission,
        let o = p.options.first(where: { $0.kind.hasPrefix("reject") })
      {
        session.respond(promptID: p.id, optionID: o.id)
        return true
      }
      return false
    case .up:
      if modifiers == .command {
        stepHistory(older: true)
        return true
      }
      if plain, hasPopup {
        popupIndex = max(0, popupIndex - 1)
        return true
      }
      return false
    case .down:
      if modifiers == .command {
        stepHistory(older: false)
        return true
      }
      if plain, hasPopup {
        popupIndex = min(max(0, popupCount - 1), popupIndex + 1)
        return true
      }
      return false
    case .backtab:
      return false
    case .deleteBackward:
      // Backspace in an empty box takes back the last attachment, like a chip field.
      if text.isEmpty, let last = attachments.last {
        model.removeAttachments([last], from: session.thread.id)
        return true
      }
      return false
    }
  }

  /// ⌘↑ / ⌘↓. What was typed is stashed and comes back after the newest prompt.
  private func stepHistory(older: Bool) {
    let next = history.step(older: older, current: text) { model.recallablePrompts(for: session) }
    if let next { setText(next) }
  }

  /// False when there is no other mode to step to (the key then moves focus).
  private func cycleMode() -> Bool {
    guard let next = ModeCycle.nextMode(after: session.currentMode, in: session.modes) else { return false }
    session.setMode(next)
    return true
  }

  /// Only with an empty box, like ⏎ and ⎋: with something to send the chord is left alone.
  private func allowAlways() -> Bool {
    if draftInFlight, session.permission != nil { return true }
    guard !canSend, let p = session.permission,
      let o = p.options.first(where: { $0.kind == "allow_always" })
    else { return false }
    session.respond(promptID: p.id, optionID: o.id)
    return true
  }

  private func completeSlash(_ c: SessionChoice) {
    setText("/" + c.name.trimmingPrefix("/") + " ")
  }

  private func completeMention(_ path: String) {
    guard let mq = mentionQuery else { return }
    var completed = text
    completed.replaceSubrange(mq.range, with: "@\(path) ")
    setText(completed)
  }

  private func submit() {
    guard canSend else { return }
    // Text and tray are sent as one revision. Prompts that just came back put their files
    // in the tray at once but reach the editor's text only on its next update: show them
    // first, and leave sending to the next press.
    let current = currentRevision
    if restoresSeen != current || editor.installed != current {
      if restoresSeen != current { reloadDraft() }
      return
    }
    model.submitComposerDraft(model.addingEditorContext(to: text, for: session.thread), in: session)
  }
}

/// The option pills' outline; the unified chat draws them as plain text.
private struct PillChrome: ViewModifier {
  let quiet: Bool
  func body(content: Content) -> some View {
    if quiet { content } else { content.outlined(Theme.raised, radius: Theme.radius) }
  }
}

extension String {
  fileprivate func trimmingPrefix(_ p: String) -> String {
    hasPrefix(p) ? String(dropFirst(p.count)) : self
  }
}

struct ContextRing: View {
  let percent: Double
  var used: Int? = nil
  var size: Int? = nil

  private var ringColor: Color {
    if percent >= 90 { return Theme.red }
    if percent >= 75 { return Theme.amber }
    return Theme.accent
  }

  private var helpText: String {
    if let used, let size {
      return "Context: \(Self.formatTokens(used)) / \(Self.formatTokens(size)) tokens (\(Int(percent))%)"
    }
    return "Context \(Int(percent))% used"
  }

  var body: some View {
    HStack(spacing: 5) {
      ZStack {
        Circle().stroke(Theme.borderStrong, lineWidth: 2.2)
        Circle().trim(from: 0, to: min(max(percent / 100, 0), 1))
          .stroke(ringColor, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
          .rotationEffect(.degrees(-90))
      }
      .frame(width: 13, height: 13)
      Text("\(Int(percent))%")
        .font(Theme.mono(10.5))
        .foregroundStyle(percent >= 75 ? ringColor : Theme.textMuted)
    }
    .padding(.horizontal, 6).padding(.vertical, 3)
    .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
    .help(helpText)
  }

  private static func formatTokens(_ n: Int) -> String {
    if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
    if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
    return "\(n)"
  }
}

/// The composers mounted for each thread. A thread can show two at once (a subagent in a
/// pane and in its parent's detail sheet); an edit in one is adopted by the others, which
/// would otherwise overwrite it with their next keystroke. Not model state: an edit
/// invalidates only the other composers of that thread, and only when there are any.
@MainActor
final class ComposerPeers {
  private final class Weak {
    weak var sync: ComposerEditorSync?
    init(_ sync: ComposerEditorSync) { self.sync = sync }
  }
  private var editors: [UUID: [Weak]] = [:]
  private var revisions: [UUID: Int] = [:]

  /// Bumped by every edit another composer of the thread must adopt.
  func revision(_ thread: UUID) -> Int { revisions[thread] ?? 0 }

  func join(_ thread: UUID, _ sync: ComposerEditorSync) {
    var list = (editors[thread] ?? []).filter { $0.sync != nil && $0.sync !== sync }
    list.append(Weak(sync))
    editors[thread] = list
  }

  func leave(_ thread: UUID, _ sync: ComposerEditorSync) {
    let list = (editors[thread] ?? []).filter { $0.sync != nil && $0.sync !== sync }
    editors[thread] = list.isEmpty ? nil : list
  }

  /// `sync`'s composer changed the draft. True when another composer was told (and the
  /// revision moved); false, at no cost, when it is the only one.
  func edited(_ thread: UUID, by sync: ComposerEditorSync) -> Bool {
    let others = (editors[thread] ?? []).compactMap(\.sync).filter { $0 !== sync }
    guard !others.isEmpty else { return false }
    revisions[thread, default: 0] &+= 1
    for other in others { other.adopt?() }
    return true
  }
}

/// An on/off agent setting (Claude's fast mode, ultracode) as a chip, in a running chat's
/// composer and in a new chat's.
struct SettingToggleChip: View {
  let setting: SessionSetting
  let action: () -> Void
  @Environment(\.isEnabled) private var isEnabled

  var body: some View {
    let on = setting.isOn
    Button(action: action) {
      HStack(spacing: 4) {
        Image(systemName: ComposerView.categoryIcon(setting))
          .font(.system(size: 9.5))
        Text(setting.name).font(Theme.ui(11.5, .medium)).lineLimit(1)
      }
      .foregroundStyle(on ? Theme.accent : Theme.textMuted)
      .padding(.horizontal, 8).padding(.vertical, 3.5)
      .background(on ? Theme.accent.opacity(0.16) : Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
      .overlay(
        RoundedRectangle(cornerRadius: Theme.radius)
          .stroke(on ? Theme.accent.opacity(0.55) : Theme.border, lineWidth: 1))
      .fixedSize()
    }
    .buttonStyle(.plain)
    .opacity(isEnabled ? 1 : 0.55)
    .help((setting.detail.map { $0 + "\n" } ?? "")
      + "\(setting.name): \(on ? "on" : "off") (click to turn \(on ? "off" : "on"))")
    .accessibilityValue(on ? "On" : "Off")
  }
}
