import SwiftUI
import WalrusCore

/// Enter sends, Shift-Enter inserts a newline.
struct ComposerView: View {
  @Environment(AppModel.self) private var model
  @Environment(\.workspaceCovered) private var covered
  let session: ThreadSession
  @State private var text = ""
  @State private var focused = false
  @State private var editorHeight: CGFloat = 18
  /// `model.draftRestores` as of the last time `text` was loaded from the model. Behind it, the
  /// draft was rewritten from outside and the editor hasn't caught up.
  @State private var restoresSeen = 0
  @State private var editor = ComposerEditorSync()
  /// Bound to the thread's pane so its drop overlay also shows over the editor.
  var dropTargeted: Binding<Bool> = .constant(false)
  /// The unified chat's layout: one agent-and-model menu at the bottom right (which can hand the
  /// chat to another agent), an attach button, and quieter chrome.
  var unified = false

  /// Stop at the first non-whitespace character instead of trimming a copy of the draft.
  private var hasText: Bool {
    !text.unicodeScalars.allSatisfy(CharacterSet.whitespacesAndNewlines.contains)
  }
  /// The draft revision this composer should show: rewrites from outside (`model.draftRestores`)
  /// and edits made in another composer of the same thread (`ComposerPeers`).
  private var currentRevision: Int {
    model.composerRevision(session.thread.id)
  }
  /// The draft is changing under this composer: a queued prompt is on its way back, or a newer
  /// revision hasn't reached the editor. Keys that act on an empty composer wait for it.
  private var draftInFlight: Bool {
    session.returningEdit || restoresSeen != currentRevision || editor.installed != currentRevision
      || editor.awaitingDisplay
  }
  private var attachments: [Attachment] { model.draftAttachments[session.thread.id] ?? [] }
  private var canSend: Bool { hasText || !attachments.isEmpty }
  /// A turn is in progress (stop button visible). Messages can still be queued.
  private var turnRunning: Bool { session.status == .working || session.status == .needsInput }

  private var suggestions: ComposerSuggestions {
    ComposerSuggestions(model: model, cwd: session.thread.cwd, text: text, commands: session.commands,
      editor: editor, focused: focused, apply: replaceText, resumeKey: { handleKey($0, []) })
  }

  var body: some View {
    let shownTray = attachments
    let controls = ComposerControls(session: session, editor: editor, unified: unified, canSend: canSend,
      turnRunning: turnRunning)
    VStack(spacing: 0) {
      if !session.queued.isEmpty { queuedBar }
      suggestions

      VStack(spacing: 10) {
        if Theme.finish == .racing { controls }
        if let notice = session.submissionNotice {
          Text(notice)
            .font(Theme.ui(11)).foregroundStyle(Theme.amber)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        if session.approvesAll {
          HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 11))
            Text("Approving all requests in this session").lineLimit(1)
            Spacer(minLength: 8)
            Button("Ask me again") { session.setApprovesAll(false) }
              .buttonStyle(.plain)
              .foregroundStyle(Theme.blue)
              .fixedSize()
              .help("Go back to approving each request")
          }
          .font(Theme.ui(11, .medium)).foregroundStyle(Theme.amber)
        }
        EditorContextChip(thread: session.thread)
        if !shownTray.isEmpty {
          AttachmentTray(attachments: shownTray, onOpenImage: openAttachment) {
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
            revision: restoresSeen, sync: editor, acceptsInput: { acceptsInput },
            onKey: { handleKey($0, $1, shownTray: shownTray) },
            onAttach: { model.attach($0, to: session.thread.id) }, onEarlyTyping: forwardTyping
          )
          .frame(height: editorHeight)
        }

        if Theme.finish != .racing { controls }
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
      .animation(.spring(response: 0.28, dampingFraction: 0.85), value: shownTray.map(\.id))
    }
    .padding(.horizontal, 26).padding(.bottom, 14).padding(.top, 6)
    .frame(maxWidth: 832)
    .frame(maxWidth: .infinity)
    .themedSurface(.content)
    .task(id: unified) {
      // Also when unified chat is turned on mid-session.
      guard unified, model.statusOffers == nil, !Snapshots.isIsolatedRun else { return }
      model.refreshStatusOffers()
    }
    .onAppear {
      reloadDraft()
      editor.install(text, revision: restoresSeen)
      focused = !covered && model.selection == session.thread.id && model.quietPane != session.thread.id
      if model.quietPane == session.thread.id { model.quietPane = nil }
      // A send or a peer edit changes the starting point of the next native edit immediately.
      editor.adopt = { [self] in
        reloadDraft()
        editor.awaitingDisplay = true
        editor.install(text, revision: restoresSeen)
      }
      editor.submit = submit
      model.composerPeers.join(session.thread.id, editor)
      // A message being opened here: Return belongs to the find bar, not the draft.
      if TranscriptCommands.shared.claimsKeyboard(session.thread.id) { focused = false }
    }
    .onDisappear {
      model.composerPeers.leave(session.thread.id, editor)
      editor.adopt = nil
      editor.submit = nil
    }
    .onChange(of: focused) { _, isFocused in
      if isFocused { model.warmPromptRecall(in: session.thread.projectID) }
      // Only a chat that isn't in front yet: selecting the front one brings it out from behind the
      // editor, which a focus landing just after the user maximized it must not.
      if isFocused, !covered, editor.textView?.window?.sheetParent == nil,
        model.selection != session.thread.id, model.workspace.threadIDs.contains(session.thread.id) {
        model.selection = session.thread.id
      }
      if isFocused, covered { focused = false }
    }
    .onChange(of: covered) { _, covered in
      if covered { focused = false }
    }
    .onChange(of: model.selection) { _, id in
      if id != session.thread.id { focused = false }
      // A disabled neighbor can become selected without taking first responder.
      // Returning here won't trigger becomeFirstResponder again to resume suggestions.
      else if let view = editor.textView, view.window?.firstResponder === view, !covered { focused = true }
    }
    .onChange(of: model.composerFocus) { _, request in
      if request?.thread == session.thread.id, !covered {
        focused = true
        editor.requestFocus()
      }
    }
    .onChange(of: model.draftRestores[session.thread.id]) { _, _ in
      if restoresSeen != currentRevision { reloadDraft() }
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

  /// A file of this Mac wherever the agent runs; a remote chat only lacks the Files panel.
  private func openAttachment(_ path: String) {
    if session.thread.isRemote { FileActions.openAttachment(path) } else { model.openFile(path, in: session.thread.id) }
  }

  /// Shows the model's draft and counts its revision as seen.
  private func reloadDraft() {
    text = model.drafts[session.thread.id] ?? ""
    restoresSeen = currentRevision
  }

  /// Checked when focus lands, so a composer covered meanwhile never takes the keyboard.
  private var editorFocus: Binding<Bool> {
    Binding(get: { focused && !covered }, set: { focused = $0 })
  }

  /// Navigation changes the model before the old view resigns. A queued Return must never send
  /// to that old chat or answer its approval. A sheet has its own chat and first responder.
  private var acceptsInput: Bool {
    let id = session.thread.id
    guard !TranscriptCommands.shared.claimsKeyboard(id) else { return false }
    guard let window = editor.textView?.window, window.sheetParent == nil else { return true }
    guard !model.showPalette, model.peek == nil, !model.panelOwnsKeyboard(in: window) else { return false }
    if model.selection == id { return model.paneAcceptsInput(id) }
    return !model.workspace.threadIDs.contains(id) && window !== model.mainWindow
  }

  /// The first character after a pane shortcut can get here before the new composer gets focus.
  /// Only pass it to the requested, already visible pane. AppKit still interprets the event there.
  private func forwardTyping(_ event: NSEvent) {
    guard let source = editor.textView, let window = source.window, window.firstResponder === source,
      window.sheetParent == nil, source.isEditable, !source.isHiddenOrHasHiddenAncestor, !covered,
      model.workspace.threadIDs.contains(session.thread.id), let next = model.selection, next != session.thread.id,
      model.composerFocus?.thread == next, model.paneAcceptsInput(next),
      let target = model.composerPeers.editor(for: next, in: window), target.canReceiveInput, !target.hasMarkedText(),
      window.makeFirstResponder(target), window.firstResponder === target
    else { return }
    target.keyDown(with: event)
  }

  private func replaceText(_ value: String) {
    setText(value)
    editor.install(text, revision: restoresSeen)
  }

  /// Changes the model's draft in the same step as the text. Copied later (in an `onChange`), a
  /// returned prompt merged in between and the keystroke would overwrite each other.
  private var editorText: Binding<String> {
    Binding(get: { text }, set: { nativeEdit($0) })
  }

  /// Until the text view has installed the newest revision (an IME composition can delay it), every
  /// edit is made to the model's draft instead, from what the view held just before it.
  private func nativeEdit(_ value: String) {
    let id = session.thread.id
    let current = currentRevision
    if editor.installed == current {
      // A burst can contain Send, a whole new message and Return. Only a fresh, empty
      // editor starts with nothing unseen. A restored draft still has to be displayed.
      if editor.awaitingDisplay, editor.editedFrom.isEmpty, text.isEmpty, attachments.isEmpty {
        editor.awaitingDisplay = false
      }
      return setText(value)
    }
    let rewritten = model.drafts[id] ?? ""
    let placed = ReturnedPrompt.rebase(edit: value, of: editor.editedFrom, onto: rewritten) ?? rewritten
    restoresSeen = current
    setText(placed)
  }

  /// Every edit made here goes through this; text loaded from the model is assigned directly. A
  /// prompt recalled with ⌘↑ is not the draft: what was typed before stays saved, so leaving the
  /// thread or quitting mid-recall can't lose it.
  ///
  /// An edit that lands after the draft was rewritten from outside but before the editor loaded the
  /// result is made to the rewritten draft, so neither overwrites the other
  /// (`ReturnedPrompt.rebase`). If it can't be placed, the rewrite wins: a returned prompt may be
  /// the only copy of what the user wrote, and a keystroke is easy to redo.
  private func setText(_ value: String) {
    let id = session.thread.id
    var value = value
    let restores = currentRevision
    if restores != restoresSeen {
      restoresSeen = restores
      let rewritten = model.drafts[id] ?? ""
      value = ReturnedPrompt.rebase(edit: value, of: text, onto: rewritten) ?? rewritten
    }
    let shown = text
    if !ComposerText.matches(text, value) {
      session.cancelComposerFileCheck()
      text = value
    }
    let draft = model.promptRecall.edited(id, from: shown, to: value)
    let saved = draft.isEmpty ? nil : draft
    guard !ComposerText.matches(model.drafts[id], saved) else { return }
    model.drafts[id] = saved
    // Other composers of this thread take the edit; this one already shows it.
    if model.composerPeers.edited(id, by: editor) {
      restoresSeen = currentRevision
      if ComposerText.matches(editor.buffer, text) { editor.installed = restoresSeen }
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
          // A session host that predates queue editing sends no ids: the rows are display-only.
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
}

/// Building every layout of the controls also builds its menus. Keep them intact while
/// typing until the Send button changes state.
private struct ComposerControls: View {
  @Environment(AppModel.self) private var model
  let session: ThreadSession
  let editor: ComposerEditorSync
  let unified: Bool
  let canSend: Bool
  let turnRunning: Bool

  @ViewBuilder
  private var actionButtons: some View {
    HStack(spacing: 6) {
      // Also while the agent starts for a message already sent, in case it never does.
      if turnRunning || (session.status == .starting && session.hasPendingPrompts) {
        if canSend {
          Button { editor.submit?() } label: {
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
        .help(session.canForceStop ? "Force stop (⌘.)" : "Stop (⌘.)")
      } else {
        Button { editor.submit?() } label: {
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

  private func settings(_ d: Density) -> (inline: [SessionSetting], overflow: [SessionSetting]) {
    let items = session.settings
    switch d {
    case .full: return (items, [])
    case .minimal, .iconMode, .tiny: return ([], items)
    case .toggles, .compact:
      func inline(_ s: SessionSetting) -> Bool { s.category == "thought_level" || (d == .toggles && s.isToggle) }
      return (items.filter(inline), items.filter { !inline($0) })
    }
  }

  var body: some View {
    let unifiedGroups = unified ? model.unifiedModelGroups(live: session) : []
    ViewThatFits(in: .horizontal) {
      ForEach(Density.allCases, id: \.rawValue) { d in controls(d, unifiedGroups: unifiedGroups) }
    }
  }

  private func controls(_ d: Density, unifiedGroups: [UnifiedModelCatalog.Group]) -> some View {
    HStack(spacing: 6) {
      AttachButton { model.attach($0, to: session.thread.id) }
      if !unified, !session.models.isEmpty {
        options.pill("Model", "cpu", session.models, session.currentModel) {
          session.setModel($0)
        }
      }
      if !session.modes.isEmpty && d != .tiny {
        modePill(iconOnly: d == .iconMode)
      }
      let (inline, extra) = settings(d)
      ForEach(inline) { options.control($0) }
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

  /// Picking another agent's model continues this chat there (`AppModel.applyUnifiedPick`).
  private func unifiedPicker(groups: [UnifiedModelCatalog.Group], showsAgentName: Bool) -> some View {
    let thread = session.thread
    let blocker = model.agentSwitchBlocker(thread)
    // Off only when the menu offers nothing: no model of this agent (cached offers count, so a
    // session still connecting can be set up) and no other agent to switch to.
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
    options.pill(
      "Mode", ComposerView.modeIcon(session.currentMode ?? ""), session.modes, session.currentMode,
      detail: "⇧⇥ in the message box steps to the next mode",
      mode: true, iconOnly: iconOnly
    ) { session.setMode($0) }
  }

  private var options: ComposerOptions {
    ComposerOptions(style: unified ? .unified : .agent, set: session.setSetting)
  }

  private func overflowMenu(_ items: [SessionSetting], includeMode: Bool) -> some View {
    Menu {
      if includeMode {
        Menu {
          options.choices(session.modes, session.currentMode, mode: true) {
            session.setMode($0)
          }
        } label: {
          Label("Mode: " + (session.modes.first { $0.id == session.currentMode }?.name ?? "—"),
            systemImage: ComposerView.modeIcon(session.currentMode ?? ""))
        }
      }
      options.overflow(items)
    } label: {
      Image(systemName: "ellipsis")
        .font(.system(size: 10, weight: .bold))
        // Tinted while a toggle inside is on.
        .foregroundStyle(items.contains(where: \.isOn) ? Theme.accent : Theme.textMuted)
    }
    .composerPill(quiet: unified, indicator: .hidden)
    .help((["More settings"] + items.filter(\.isOn).map { "On: " + $0.name }).joined(separator: "\n"))
  }
}

extension ComposerView {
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

  /// True when the composer consumed the key. Modifiers are matched exactly: ⇧⌘↑ must stay "select
  /// to start" and not load history, and ⇧-/⌥-/⌃-Return insert a line break.
  private func handleKey(_ key: ComposerKey, _ modifiers: NSEvent.ModifierFlags, shownTray: [Attachment] = []) -> Bool {
    let plain = modifiers.isEmpty
    // ⇧Tab steps the permission mode, like the agents' CLIs, or else moves focus.
    if key == .backtab { return modifiers == .shift && cycleMode() }
    // Only this chord answers a permission with "always allow"; plain ⏎ picks the first allow
    // option. Not ⌘⏎, the diff panel's Commit: a slip must not grant a standing permission.
    if key == .enter, modifiers == [.command, .option] { return allowAlways() }
    if key != .up && key != .down && !plain { return false }
    if plain, key == .enter, draftInFlight {
      // Show the arriving text before completing, sending or answering a permission.
      if restoresSeen != currentRevision { reloadDraft() }
      return true
    }
    if plain, suggestions.handle(key) { return true }
    switch key {
    case .enter:
      if let p = session.permission, !canSend {
        if let o = p.options.first(where: { $0.kind.hasPrefix("allow") }) { answer(p, o) }
        return true
      }
      submit()
      return true
    case .tab:
      return false
    case .escape:
      if !canSend, session.permission != nil, draftInFlight { return true }
      if !canSend, let p = session.permission,
        let o = p.options.first(where: { $0.kind.hasPrefix("reject") })
      {
        answer(p, o)
        return true
      }
      return false
    case .up, .down:
      if modifiers == .command {
        stepHistory(older: key == .up)
        return true
      }
      return false
    case .backtab:
      return false
    case .deleteBackward:
      guard text.isEmpty, let last = attachments.last else { return false }
      // A returned prompt or a just-staged file can reach the tray before it appears.
      // Removing a staged image also deletes its only copy.
      guard !draftInFlight, shownTray.contains(last) else { return true }
      model.removeAttachments([last], from: session.thread.id)
      return true
    }
  }

  /// ⌘↑ / ⌘↓. What was typed is stashed and comes back after the newest prompt.
  private func stepHistory(older: Bool) {
    // A draft rewritten meanwhile is shown first: what is set aside must be the one that is saved.
    guard restoresSeen == currentRevision else { return reloadDraft() }
    let next = model.promptRecall.step(session.thread.id, older: older, shown: text) {
      model.recallablePrompts(for: session)
    }
    if let next { replaceText(next) }
  }

  /// False when there is no other mode (the key then moves focus).
  private func cycleMode() -> Bool {
    guard let next = ModeCycle.nextMode(after: session.currentMode, in: session.modes) else { return false }
    session.setMode(next)
    return true
  }

  /// Only with an empty box, like ⏎ and ⎋.
  private func allowAlways() -> Bool {
    if draftInFlight, session.permission != nil { return true }
    guard !canSend, let p = session.permission,
      let o = p.options.first(where: { $0.kind == "allow_always" })
    else { return false }
    answer(p, o)
    return true
  }

  /// Only for a card the user can see. One scrolled out of view is brought back instead, and the
  /// next press answers it.
  private func answer(_ prompt: PermissionPrompt, _ option: PermissionOption) {
    let transcript = TranscriptCommands.shared.controller(for: session.thread.id, in: editor.textView?.window)
    guard !covered, let scrolling = transcript?.scrolling else { return }
    switch scrolling.approvalGate(prompt) {
    case .answer: session.respond(promptID: prompt.id, optionID: option.id)
    case .reveal: scrolling.jumpToLatest()
    case .wait: break
    }
  }

  private func submit() {
    guard canSend else { return }
    // Text and tray are sent as one revision. Returned prompts reach the tray before the editor's
    // text: show them first, and leave sending to the next press.
    if draftInFlight {
      if restoresSeen != currentRevision { reloadDraft() }
      return
    }
    model.submitComposerDraft(model.addingEditorContext(to: text, for: session.thread), in: session, showing: text)
  }
}

struct ContextRing: View {
  let percent: Double
  let used: Int?
  let size: Int?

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

/// The composers mounted for each thread. A thread can show two at once (a subagent in a pane and
/// in its parent's sheet); an edit in one is adopted by the others, which would otherwise overwrite
/// it with their next keystroke. Not model state, so an edit invalidates only those composers.
@MainActor
final class ComposerPeers {
  private final class Weak {
    weak var sync: ComposerEditorSync?
    init(_ sync: ComposerEditorSync) { self.sync = sync }
  }
  private var editors: [UUID: [Weak]] = [:]
  private var newChats: [UUID: Weak] = [:]
  private var revisions: [UUID: Int] = [:]

  /// A file drop can finish after the new-chat page was closed and reopened.
  subscript(newChat project: UUID) -> ComposerEditorSync? {
    get { newChats[project]?.sync }
    set { newChats[project] = newValue.map(Weak.init) }
  }

  /// Bumped by every edit another composer must adopt.
  func revision(_ thread: UUID) -> Int { revisions[thread] ?? 0 }

  /// A message selection can give typing back only to the composer beside that transcript.
  /// A subagent's other composer may be in a different window.
  func editor(for thread: UUID, in window: NSWindow) -> ComposerNSTextView? {
    for entry in (editors[thread] ?? []).reversed() {
      guard let view = entry.sync?.textView, view.window === window,
        view.isEditable, !view.isHiddenOrHasHiddenAncestor, view.coordinator?.covered != true
      else { continue }
      return view
    }
    return nil
  }

  func join(_ thread: UUID, _ sync: ComposerEditorSync) {
    var list = (editors[thread] ?? []).filter { $0.sync != nil && $0.sync !== sync }
    list.append(Weak(sync))
    editors[thread] = list
  }

  func leave(_ thread: UUID, _ sync: ComposerEditorSync) {
    let list = (editors[thread] ?? []).filter { $0.sync != nil && $0.sync !== sync }
    editors[thread] = list.isEmpty ? nil : list
  }

  /// True when another composer was told (and the revision moved).
  func edited(_ thread: UUID, by sync: ComposerEditorSync) -> Bool {
    let others = (editors[thread] ?? []).compactMap(\.sync).filter { $0 !== sync }
    guard !others.isEmpty else { return false }
    revisions[thread, default: 0] &+= 1
    for other in others { other.adopt?() }
    return true
  }

  /// A send may finish from an attachment check long after the key was pressed. Every mounted
  /// editor must start fresh before another keystroke, even the one that submitted.
  func sent(_ thread: UUID) {
    for editor in editors[thread] ?? [] { editor.sync?.adopt?() }
  }
}

/// New chats store launch picks. Running chats apply the same choices to a live session,
/// whose menus also show the agent's descriptions and mode icons.
@MainActor
struct ComposerOptions {
  enum Style { case draft, unified, agent }
  let style: Style
  let set: (String, String) -> Void

  private func toggle(_ s: SessionSetting) {
    if let c = s.isOn ? s.offChoice : s.onChoice { set(s.id, c.id) }
  }

  private func title(_ s: SessionSetting) -> String {
    let value = s.choices.first { $0.id == s.current }?.name ?? (style == .draft ? "Default" : "—")
    return "\(settingPrefix(s)): \(value)"
  }

  @ViewBuilder func control(_ s: SessionSetting) -> some View {
    if s.isToggle {
      SettingToggleChip(setting: s) { toggle(s) }
    } else if style == .draft {
      UnifiedQuietMenu(symbol: Self.categoryIcon(s), title: title(s), help: s.detail ?? s.name) {
        choices(s.choices, s.current) { set(s.id, $0) }
      }
    } else {
      pill(s.name, Self.categoryIcon(s), s.choices, s.current, prefix: settingPrefix(s), detail: s.detail) {
        set(s.id, $0)
      }
    }
  }

  func overflow(_ items: [SessionSetting]) -> some View {
    ForEach(items) { s in
      if s.isToggle {
        let button = Button { toggle(s) } label: {
          Label(s.name, systemImage: s.isOn ? "checkmark.circle.fill" : "circle")
        }
        if style == .draft { button } else { button.help(s.detail ?? "") }
      } else {
        Menu {
          choices(s.choices, s.current) { set(s.id, $0) }
        } label: {
          Label(title(s), systemImage: Self.categoryIcon(s))
        }
      }
    }
  }

  func choices(
    _ choices: [SessionChoice], _ current: String?, mode: Bool = false, _ pick: @escaping (String) -> Void
  ) -> some View {
    ForEach(choices) { c in
      let button = Button { pick(c.id) } label: {
        CheckMenuLabel(
          c.name, checked: c.id == current, symbol: mode ? ComposerView.modeIcon(c.id) : nil,
          detail: style == .draft || c.detail?.isEmpty == true ? nil : c.detail)
      }
      if style == .draft { button } else { button.help(c.detail ?? "") }
    }
  }

  func pill(
    _ title: String, _ icon: String, _ choices: [SessionChoice], _ current: String?,
    prefix: String? = nil, detail: String? = nil,
    mode: Bool = false, iconOnly: Bool = false,
    _ set: @escaping (String) -> Void
  ) -> some View {
    let value = choices.first { $0.id == current }?.name ?? title
    return Menu {
      Section(title) {
        self.choices(choices, current, mode: mode, set)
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
    .composerPill(quiet: style == .unified, indicator: .visible)
    .help((detail.map { $0 + "\n" } ?? "") + (iconOnly ? "\(title): \(value)" : title))
  }

  /// The short effort label for thought-level options, and the setting name for the rest.
  private func settingPrefix(_ s: SessionSetting) -> String {
    if style == .draft { return s.name }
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
}

private extension View {
  /// Unified chat shows plain text in place of the usual pill outline.
  @MainActor @ViewBuilder func composerPill(quiet: Bool, indicator: Visibility) -> some View {
    let pill = menuStyle(.borderlessButton)
      .menuIndicator(indicator)
      .fixedSize()
      .padding(.horizontal, 8).padding(.vertical, 3.5)
    if quiet { pill } else { pill.outlined(Theme.raised, radius: Theme.radius) }
  }
}

/// An on/off agent setting (Claude's fast mode, ultracode) as a chip.
struct SettingToggleChip: View {
  let setting: SessionSetting
  let action: () -> Void
  @Environment(\.isEnabled) private var isEnabled

  var body: some View {
    let on = setting.isOn
    Button(action: action) {
      HStack(spacing: 4) {
        Image(systemName: ComposerOptions.categoryIcon(setting))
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
