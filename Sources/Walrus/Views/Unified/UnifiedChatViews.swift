import AppKit
import SwiftUI
import WalrusCore

/// The app icon as set in Settings › App icon, drawn like the Dock icon. It is the unified chat's
/// identity: one chat can run on any agent, so no agent's logo fits.
struct AppIconMark: View {
  @Environment(AppModel.self) private var model
  var size: CGFloat = 40

  /// By size. Cleared whenever the setting changes, so it holds only the current icon.
  @MainActor private static var cache: [CGFloat: NSImage] = [:]
  @MainActor private static var cachedLook: ChatIconLook?

  var body: some View {
    Image(nsImage: Self.image(model.chatIconLook, size: size))
      .interpolation(.high)
      .resizable()
      .frame(width: size, height: size)
      .accessibilityLabel("Walrus")
  }

  @MainActor private static func image(_ look: ChatIconLook, size: CGFloat) -> NSImage {
    if cachedLook != look {
      cachedLook = look
      cache = [:]
    }
    if let hit = cache[size] { return hit }
    let made = AppIconLook(look.settings, accentHex: look.accent).image(AppIconGlyph.resolve(look.settings.glyph), size: size)
    cache[size] = made
    return made
  }
}

/// The accent counts only for the palette that follows it, so changing it redraws nothing else.
struct ChatIconLook: Equatable {
  let settings: AppIconSettings
  let accent: String

  init(_ config: WalrusConfig) {
    settings = config.appIcon
    accent = config.appIcon.palette == AppIconSettings.accentPalette ? config.accentHex : ""
  }
}

/// The app icon for a unified chat, else the agent's logo (always for subagents and helpers).
struct ChatLogo: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo
  var size: CGFloat = 12

  var body: some View {
    if model.isUnified(thread) {
      // The icon fills only 896/1024 of its canvas: scale it up to match the agent marks.
      AppIconMark(size: size * 1.15).frame(width: size, height: size)
    } else {
      AgentLogo(agent: thread.agent, size: size)
    }
  }
}

/// One menu for the agent and the model together, a section per agent; the label shows both.
struct UnifiedModelPicker: View {
  let groups: [UnifiedModelCatalog.Group]
  let agent: String
  let agentName: String
  let model: String?
  /// Non-nil disables other agents' models in a running thread, and says why.
  var otherAgentsBlocked: String? = nil
  /// Narrow rows leave the agent's name to the help and the menu.
  var showsAgentName = true
  /// Before a thread starts, offer a "Default model" (nil) item to return to after picking a model.
  /// Ignored for an agent that advertises a model whose id is "default" (or has no models).
  var showsDefaultChoice = false
  /// The model "Default model" stands for, when known: effort and settings shown are that model's.
  var defaultModel: String? = nil
  /// Room for it in the label; otherwise it is only in the help.
  var showsDefaultModel = false
  /// The machine these agents are on, when it isn't this Mac.
  var device: String? = nil
  let onPick: (UnifiedModelCatalog.Entry) -> Void
  @Environment(\.isEnabled) private var isEnabled
  @State private var hover = false

  private var unavailable: Bool { groups.isEmpty || agent.isEmpty }
  private var active: Bool { isEnabled && !unavailable }

  var body: some View {
    let standsFor = model == nil ? defaultModel : nil
    let modelName = UnifiedModelCatalog.modelName(model, agent: agent, in: groups)
    let fullName = standsFor.map { "\(modelName) (\($0))" } ?? modelName
    Menu {
      ForEach(groups) { group in
        let other = group.agent != agent
        Section(device.map { "\(group.name) on \($0)" } ?? group.name) {
          ForEach(Array(group.entries.enumerated()), id: \.element.id) { idx, entry in
            Button { onPick(entry) } label: {
              // An advertised "default" model serves as the default choice too.
              CheckMenuLabel(
                entry.name, checked: UnifiedModelCatalog.isSelected(entry, agent: agent, model: model),
                detail: entry.agentName)
            }
            .disabled(other && otherAgentsBlocked != nil)
            if showsDefaultChoice && idx == 0 && entry.model == nil && group.entries.count > 1 {
              Divider()
            }
          }
        }
      }
      if let otherAgentsBlocked {
        Divider()
        Text(otherAgentsBlocked)
      }
    } label: {
      HStack(spacing: 6) {
        if unavailable {
          Image(systemName: "exclamationmark.triangle")
            .font(.system(size: 10.5))
            .foregroundStyle(Theme.amber)
          Text("No agent")
            .font(Theme.ui(12, .medium))
            .foregroundStyle(Theme.textMuted)
            .lineLimit(1)
        } else {
          AgentLogo(agent: agent, size: 12)
          Text(modelName)
            .font(Theme.ui(12, .medium))
            .foregroundStyle(active ? Theme.text : Theme.textMuted)
            .lineLimit(1)
          if let standsFor, showsDefaultModel {
            Text(standsFor)
              .font(Theme.ui(12))
              .foregroundStyle(Theme.textMuted)
              .lineLimit(1)
          }
          if showsAgentName {
            Text(agentName)
              .font(Theme.ui(12))
              .foregroundStyle(Theme.textMuted)
              .lineLimit(1)
          }
          Image(systemName: "chevron.down")
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
        }
      }
      .padding(.horizontal, 8).padding(.vertical, 4)
      .background(hover && active ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.corner(7)))
      .contentShape(Rectangle())
      .fixedSize()
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .disabled(unavailable)
    .opacity(active ? 1 : 0.55)
    .onHover { hover = $0 && active }
    .help(unavailable ? "No agent is enabled or installed" : "Agent and model: \(agentName) · \(fullName)")
    .accessibilityLabel("Agent and model")
    .accessibilityValue(unavailable ? "No agent available" : "\(agentName), \(fullName)")
  }
}

/// A quiet text menu for the unified chat's secondary pickers (project, checkout, effort).
struct UnifiedQuietMenu<Content: View>: View {
  let symbol: String?
  let title: String
  let help: String
  @ViewBuilder let content: () -> Content
  @Environment(\.isEnabled) private var isEnabled
  @State private var hover = false

  var body: some View {
    Menu(content: content) {
      HStack(spacing: 5) {
        if let symbol {
          Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(Theme.textMuted)
        }
        Text(title).font(Theme.ui(12, .medium)).foregroundStyle(isEnabled ? Theme.textDim : Theme.textMuted).lineLimit(1)
        Image(systemName: "chevron.down")
          .font(.system(size: 8.5, weight: .semibold))
          .foregroundStyle(Theme.textMuted)
      }
      .padding(.horizontal, 8).padding(.vertical, 4)
      .background(hover && isEnabled ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.corner(7)))
      .contentShape(Rectangle())
      .fixedSize()
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .opacity(isEnabled ? 1 : 0.55)
    .onHover { hover = $0 && isEnabled }
    .help(help.isEmpty ? title : help)
  }
}

struct AttachButton: View {
  let onAttach: ([Attachment]) -> Void
  @Environment(\.isEnabled) private var isEnabled
  @State private var hover = false

  var body: some View {
    Button { Self.pick(in: NSApp.keyWindow, onAttach) } label: {
      Image(systemName: "plus")
        .font(.system(size: 13, weight: .regular))
        .foregroundStyle(hover && isEnabled ? Theme.text : (isEnabled ? Theme.textDim : Theme.textFaint))
        .frame(width: 26, height: 26)
        .background(hover && isEnabled ? Theme.raised : .clear, in: Circle())
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .opacity(isEnabled ? 1 : 0.55)
    .onHover { hover = $0 && isEnabled }
    .help("Attach files or images")
    .accessibilityLabel("Attach files")
  }

  /// Asks for files in a sheet of `window`. Beeps when none of them can be attached.
  @MainActor static func pick(in window: NSWindow?, _ onAttach: @escaping @MainActor ([Attachment]) -> Void) {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.prompt = "Attach"
    let finish: (NSApplication.ModalResponse) -> Void = { response in
      guard response == .OK else { return }
      let urls = panel.urls
      Task {
        let made = await Task.detached(priority: .userInitiated) { AttachmentStaging.attachments(for: urls) }.value
        guard made.isEmpty else { return onAttach(made) }
        if !Snapshots.isIsolatedRun { NSSound.beep() }
      }
    }
    // Non-modal, so the main thread stays responsive.
    if let window {
      panel.beginSheetModal(for: window, completionHandler: finish)
    } else {
      panel.begin(completionHandler: finish)
    }
  }
}

struct UnifiedSendButton: View {
  let enabled: Bool
  let working: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      ZStack {
        if working {
          ProgressView().controlSize(.mini)
        } else {
          Image(systemName: "arrow.up").font(.system(size: 12, weight: .bold))
        }
      }
      .frame(width: 28, height: 28)
      .background(enabled ? Theme.text : Theme.raised, in: Circle())
      .foregroundStyle(enabled ? Theme.bg : Theme.textFaint)
    }
    .buttonStyle(.plain)
    .disabled(!enabled || working)
    .help("Send (⏎)")
    .accessibilityLabel("Send")
  }
}

/// No thread exists until the first message is sent (`AppModel.startNewChat`).
struct NewChatView: View {
  @Environment(AppModel.self) private var model
  @Environment(\.workspaceCovered) private var covered
  @Environment(\.openSettings) private var openSettings
  let project: Project
  /// For snapshots.
  var previewOffers: [AgentOffer]?
  var previewText: String?
  var previewAgent: String?

  @State private var text = ""
  @State private var attachments: [Attachment] = []
  @State private var focused = false
  @State private var editor = ComposerEditorSync()
  @State private var editorHeight: CGFloat = 18
  @State private var dropTargeted = false
  @State private var selectedAgent: String?
  /// Kept per agent, so trying another agent doesn't lose this one's choices.
  @State private var launches: [String: ThreadLaunchOptions] = [:]
  /// Nil follows Settings (`unifiedWorktreeByDefault`).
  @State private var newWorktree: Bool?
  /// Nil keeps the default behavior (branch from the main checkout's current HEAD).
  @State private var startBranch: String?
  @State private var baseBranches: [String] = []
  @State private var currentHeadBranch: String?
  /// Nil until checked. A worktree needs a git repository.
  @State private var isRepository: Bool?
  /// For snapshots, instead of asking git.
  var previewIsRepository: Bool?
  var previewBaseBranches: [String]?
  var previewCurrentBranch: String?
  /// Never for a project on a device: its Git is there.
  private var wantsWorktree: Bool { !project.isRemote && target == nil && (newWorktree ?? model.config.unifiedWorktreeByDefault) }
  /// The copy this chat will run on, when it isn't on this Mac.
  @State private var copyID: UUID?
  private var target: DeviceCopy? {
    guard let copyID else { return nil }
    return model.copies(of: project).first { $0.id == copyID }
  }
  /// This checkout has work a device chat wouldn't see, and whether to send it along.
  @State private var hasEdits = false
  @State private var includesEdits = false
  /// Folders just dropped that a device chat can't take, until a send or another drop.
  @State private var refusedFolders: [String] = []
  /// For snapshots.
  var previewCopy: UUID?
  private var inWorktree: Bool {
    wantsWorktree && (previewIsRepository ?? isRepository) != false
  }
  /// This view's own send, until the model has recorded it as in flight.
  @State private var sending = false
  /// The model's set survives this view being remounted, so the controls stay disabled.
  private var working: Bool { sending || model.newChatStarting.contains(project.id) }
  /// Kept on the model, so a new chat remounted while the send ran still shows it.
  private var error: String? { model.newChatErrors[project.id] }

  /// It will run on a device, whose agents have their own models and settings. Nothing is known of
  /// them until it has started, so nothing of this Mac's is offered or sent.
  private var elsewhere: Bool { project.isRemote || target != nil }
  private var offers: [AgentOffer] { elsewhere ? [] : previewOffers ?? model.cachedAgentOffers }
  private var agents: [AgentSpec] {
    target.map { model.availableAgents(on: $0.device) } ?? model.availableAgents(in: project)
  }
  private var groups: [UnifiedModelCatalog.Group] {
    UnifiedModelCatalog.groups(
      agents: agents.map { (id: $0.id, name: $0.name) },
      offers: offers,
      includeDefault: true)
  }
  private var agent: String {
    if let picked = selectedAgent ?? previewAgent, agents.contains(where: { $0.id == picked }) { return picked }
    return model.preferredAgent(for: project, on: target?.device)
  }
  private var noAgentAvailable: Bool { agents.isEmpty || agent.isEmpty }
  private var agentName: String {
    let id = agent
    return agents.first { $0.id == id }?.name ?? model.agentName(id)
  }
  private var offer: AgentOffer? {
    let id = agent
    return offers.first { $0.id == id }
  }
  private var launch: ThreadLaunchOptions {
    if elsewhere { return .init() }
    return (launches[agent] ?? model.rememberedLaunch(agent: agent, in: project.id) ?? .init()).normalized(for: offer)
  }
  private var hasText: Bool { !text.unicodeScalars.allSatisfy(CharacterSet.whitespacesAndNewlines.contains) }
  /// Not yet known to be a git repository: Send waits rather than try a worktree that can't be.
  private var awaitingRepositoryCheck: Bool {
    wantsWorktree && (previewIsRepository ?? isRepository) == nil
  }
  private var canSend: Bool {
    (hasText || !attachments.isEmpty) && !noAgentAvailable && !working && !awaitingRepositoryCheck
  }

  private enum ControlsDensity: Int, CaseIterable {
    case full      // attach, mode, agent settings, model + agent name, effort, send
    case compact   // drop agent name
    case toggles   // on/off chips stay (Fast mode, Ultracode); other settings collapse
    case overflow  // the agent's settings collapse into the overflow menu
    case minimal   // mode + effort collapse too
  }

  var body: some View {
    VStack(spacing: 0) {
      Spacer(minLength: 24)
      VStack(spacing: 14) {
        AppIconMark(size: 56)
        Text("What should we build?")
          .font(.system(size: 27, weight: .regular, design: .serif))
          .foregroundStyle(Theme.text)
          .lineLimit(1).minimumScaleFactor(0.7)
      }
      .padding(.bottom, 26)

      VStack(spacing: 8) {
        VStack(spacing: 0) {
          suggestions
          composer
        }
        HStack(spacing: 4) {
          projectMenu
          checkoutMenu
          if inWorktree && !baseBranches.isEmpty { baseBranchMenu }
          Spacer(minLength: 0)
          if inWorktree || target != nil {
            ViewThatFits(in: .horizontal) {
              Text("New branch named from your message")
                .font(Theme.ui(11)).foregroundStyle(Theme.textFaint).fixedSize()
              Color.clear.frame(width: 0, height: 0)
            }
            .layoutPriority(-1)
          }
          agentSessionLink
        }
        .padding(.horizontal, 6)
        if elsewhere, !noAgentAvailable {
          Text("Uses the agent’s defaults on \(target?.device.displayName ?? model.deviceName(project)). You can change them in the chat once it has started.")
            .font(Theme.ui(11)).foregroundStyle(Theme.textFaint)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
        }
        if elsewhere, !refusedFolders.isEmpty {
          Text(ThreadSession.unsendable(refusedFolders, to: target?.device.displayName ?? model.deviceName(project)))
            .font(Theme.ui(11)).foregroundStyle(Theme.amber)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
        }
        if let target, hasEdits {
          DeviceEditsToggle(device: target.device.displayName, includes: $includesEdits)
            .disabled(working)
            .padding(.horizontal, 14)
        }
        if let stopped = model.sessionHostError {
          AgentUnavailableBanner(message: stopped).padding(.horizontal, -26)  // as wide as the box
        }
        if noAgentAvailable {
          HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.system(size: 10.5))
              .foregroundStyle(Theme.amber)
            Text(project.isRemote || target != nil ? model.noAgentMessage(in: project, on: target?.device) : "No agent is enabled or installed.")
              .font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted)
              .fixedSize(horizontal: false, vertical: true)
            AgentSettingsButton(devices: elsewhere)
            Spacer(minLength: 0)
          }
          .padding(.horizontal, 10)
        }
        if let error {
          HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.system(size: 10.5))
              .foregroundStyle(Theme.red)
              .padding(.top, 1.5)
            Text(error)
              .font(Theme.ui(11.5)).foregroundStyle(Theme.red)
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .padding(.horizontal, 10)
        }
      }
      .frame(maxWidth: 720)
      .padding(.horizontal, 32)
      Spacer(minLength: 24)
      Spacer(minLength: 0)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .themedSurface(.content)
    // The whole page: a drop needn't land on the text box.
    .attachmentDropZone(enabled: !working, composerTargeted: dropTargeted) { drop($0) }
    .task(id: project.path) {
      startBranch = nil
      await refreshRepositoryInfo()
    }
    .onChange(of: model.gitRevision) { Task { await refreshRepositoryInfo() } }
    .onChange(of: model.switchedCheckout?.revision) { Task { await refreshRepositoryInfo() } }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      Task { await refreshRepositoryInfo() }
    }
    .task(id: target?.id) {
      guard target != nil, !Snapshots.isIsolatedRun else { return }
      let path = project.path
      hasEdits = await Task.detached(priority: .utility) { Git.isDirty(path) }.value
    }
    .onAppear {
      if let previewCopy { (copyID, hasEdits) = (previewCopy, true) }
      text = previewText ?? model.newChatDrafts[project.id] ?? ""
      editor.install(text)
      attachments = model.newChatAttachments[project.id] ?? []
      editor.receiveNewChatDrop = receiveDrop
      model.composerPeers[newChat: project.id] = editor
      // Not when a file was just asked for beside it: ⌘N lets go of the editor first.
      focused = !covered && !model.markdownPanelFocused
      if previewOffers == nil { model.refreshStatusOffers() }
    }
    .onDisappear {
      if model.composerPeers[newChat: project.id] === editor { model.composerPeers[newChat: project.id] = nil }
      editor.receiveNewChatDrop = nil
    }
    .onChange(of: focused) { _, isFocused in
      if isFocused { model.warmPromptRecall(in: project.id) }
    }
    .onChange(of: model.newChatTrayRevision) {
      guard !working, model.composerPeers[newChat: project.id] === editor else { return }
      let tray = model.newChatAttachments[project.id] ?? []
      guard attachments != tray else { return }
      editor.awaitingDisplay = true
      attachments = tray
      focusAfterAttach()
    }
    .onChange(of: agent, initial: true) { _, agent in
      if previewOffers == nil, !elsewhere { model.lookUpAgentOptions(agent) }
    }
    // Agents edited in Settings meanwhile: this one may have to be asked again.
    .onChange(of: model.agentOffersRevision) {
      if previewOffers == nil, !elsewhere { model.lookUpAgentOptions(agent) }
    }
    // ⌘N or the sidebar's + while this new chat is already up.
    .onChange(of: model.composerFocus) { _, request in
      if request?.thread == project.id, !covered {
        focused = true
        editor.requestFocus()
      }
    }
    // Set again only when asked: coming back into view is no reason to take the keyboard.
    .onChange(of: covered) { _, covered in if covered { focused = false } }
    // A send that failed while this view was remounted put its text and attachments back in the
    // model; show them rather than let the next keystroke overwrite them.
    .onChange(of: model.newChatStarting.contains(project.id)) { _, inFlight in
      // Nothing was typed here meanwhile: the box is disabled during a send.
      guard !inFlight, !sending else { return }
      text = model.newChatDrafts[project.id] ?? ""
      attachments = model.newChatAttachments[project.id] ?? []
    }
  }

  /// Navigation can unmount this entire page before the next SwiftUI update. Save each edit
  /// at its source so a final keystroke or a tray change survives that switch.
  private func setText(_ value: String) {
    let draft = model.promptRecall.edited(project.id, from: text, to: value)
    text = value
    let saved = draft.isEmpty ? nil : draft
    if !ComposerText.matches(model.newChatDrafts[project.id], saved) { model.newChatDrafts[project.id] = saved }
  }

  private func replaceText(_ value: String) {
    setText(value)
    editor.install(value)
  }

  /// A folder mention can arrive while an input method is still editing the previous text.
  private func nativeEdit(_ value: String) {
    if ComposerText.matches(editor.editedFrom, text) { return setText(value) }
    setText(ReturnedPrompt.rebase(edit: value, of: editor.editedFrom, onto: text) ?? text)
  }

  private func setAttachments(_ tray: [Attachment]) {
    attachments = tray
    model.newChatAttachments[project.id] = tray.isEmpty ? nil : tray
  }

  /// The menu may already have changed the tray before SwiftUI presents those files.
  private var savedTray: [Attachment] { model.newChatAttachments[project.id] ?? [] }

  private var acceptsInput: Bool {
    guard !working, !model.showPalette, model.peek == nil, model.newThreadProject == nil,
      !model.codeHidesPanes, !model.panelOwnsKeyboard(in: editor.textView?.window) else { return false }
    // The window may still be mounting when the first focus request lands.
    if model.newChatProject == project.id { return true }
    if model.config.unifiedByDefault, model.showingWorkspace, model.workspace.root == nil,
      model.newThreadTarget?.id == project.id { return true }
    return editor.textView?.window !== model.mainWindow
  }

  private var composer: some View {
    let currentGroups = groups
    // Settings besides model, mode and effort, applied before the first message is sent.
    let settings = offer?.settings(for: launch) ?? []
    return VStack(alignment: .leading, spacing: 10) {
      if !attachments.isEmpty {
        AttachmentTray(
          attachments: attachments,
          onOpenImage: { NSWorkspace.shared.open(URL(fileURLWithPath: $0)) }
        ) { removed in
          // The model's didSet discards the staged copy once nothing references it.
          setAttachments(savedTray.filter { $0.id != removed.id })
        }
        .disabled(working)
      }
      ZStack(alignment: .topLeading) {
        if text.isEmpty {
          Text("Describe a task or ask a question")
            .font(Theme.ui(ComposerTextView.fontSize))
            .foregroundStyle(Theme.textFaint)
            .lineLimit(1)
            .allowsHitTesting(false)
        }
        ComposerTextView(
          text: Binding(get: { text }, set: nativeEdit), focused: $focused, height: $editorHeight, dropTargeted: $dropTargeted,
          sync: editor, acceptsInput: { acceptsInput }, onKey: { handleKey($0, $1) },
          onAttach: { drop($0) }
        )
        .frame(height: max(editorHeight, 36), alignment: .top)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
      .onTapGesture { if !working { focused = true } }
      .disabled(working)
      ViewThatFits(in: .horizontal) {
        ForEach(ControlsDensity.allCases, id: \.rawValue) { d in
          controls(d, groups: currentGroups, settings: settings)
        }
      }
    }
    .padding(.horizontal, 14).padding(.top, 13).padding(.bottom, 9)
    .finishedSurface(.composer, emphasized: false, shadow: (Theme.floatShadow(0.22), 14, 4)) {
      let shape = RoundedRectangle(cornerRadius: Theme.corner(16), style: .continuous)
      Color.clear.themedSurface(.panel, in: shape)
        .overlay(shape.stroke(dropTargeted ? Theme.accent : Theme.borderStrong, lineWidth: 1))
    }
  }

  private func controls(_ density: ControlsDensity, groups: [UnifiedModelCatalog.Group], settings: [SessionSetting]) -> some View {
    HStack(spacing: 6) {
      AttachButton { drop(DroppedContent(attachments: $0)) }
        .disabled(working)
      if density == .minimal {
        overflowMenu(settings, settingsOnly: false)
          .disabled(working)
      } else {
        modeMenu(offer?.modes ?? [], inOverflow: false)
          .disabled(working)
        let inline = density == .overflow ? [] : density == .toggles ? settings.filter(\.isToggle) : settings
        let collapsed = density == .overflow ? settings : density == .toggles ? settings.filter { !$0.isToggle } : []
        ForEach(inline) { options.control($0) }
          .disabled(working)
        if !collapsed.isEmpty { overflowMenu(collapsed, settingsOnly: true).disabled(working) }
      }
      if model.agentOptionLookups.contains(agent) {
        HStack(spacing: 5) {
          ProgressView().controlSize(.mini).scaleEffect(0.65)
          if density == .full {
            Text("Loading settings…").font(Theme.ui(11)).foregroundStyle(Theme.textMuted).lineLimit(1)
          }
        }
        .help("Asking \(agentName) which settings it has")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading \(agentName)’s settings")
      }
      Spacer(minLength: 8)
      UnifiedModelPicker(
        groups: groups, agent: agent, agentName: agentName, model: launch.model,
        showsAgentName: density == .full,
        showsDefaultChoice: true,
        // An advertised "default" already has a name to show.
        defaultModel: offer?.startModel.flatMap { id in
          id == "default" ? nil : offer?.models.first { $0.id == id }?.name
        },
        showsDefaultModel: density == .full || density == .compact,
        device: target?.device.displayName ?? (project.isRemote ? model.deviceName(project) : nil)
      ) { entry in
        // The target agent's own picks, not the previous agent's mode/effort.
        let base = launches[entry.agent] ?? model.rememberedLaunch(agent: entry.agent, in: project.id) ?? .init()
        let next = UnifiedModelCatalog.launch(
          choosing: entry, from: base, fromAgent: entry.agent, offer: offers.first { $0.id == entry.agent })
        selectedAgent = entry.agent
        launches[entry.agent] = next
      }
      .disabled(working || noAgentAvailable)
      if density != .minimal {
        effortMenu
          .disabled(working)
      }
      UnifiedSendButton(enabled: canSend, working: working) { send() }
    }
  }

  private var options: ComposerOptions {
    ComposerOptions(style: .draft) { id, value in
      updateLaunch { $0.setSetting(id, value) }
    }
  }

  @ViewBuilder private func overflowMenu(_ settings: [SessionSetting], settingsOnly: Bool) -> some View {
    let modes = settingsOnly ? [] : offer?.modes ?? []
    let efforts = settingsOnly ? [] : offer?.efforts(for: launch.model) ?? []
    if !modes.isEmpty || !efforts.isEmpty || !settings.isEmpty {
      let help = settingsOnly ? "More settings" : "Mode, effort and settings"
      let anyOn = settings.contains(where: \.isOn)
      Menu {
        modeMenu(modes, inOverflow: true)
        if !efforts.isEmpty {
          Menu {
            effortChoices(efforts)
          } label: {
            Label("Effort: \(launch.effort?.capitalized ?? "Default")", systemImage: "brain")
          }
        }
        options.overflow(settings)
      } label: {
        Image(systemName: "ellipsis")
          .font(.system(size: 11, weight: .semibold))
          // Tinted while a toggle inside is on, so remembered ultracode is never out of sight.
          .foregroundStyle(working ? Theme.textFaint : anyOn ? Theme.accent : Theme.textDim)
          .frame(width: 26, height: 26)
          .background(anyOn ? Theme.accent.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: Theme.radius))
          .contentShape(Rectangle())
      }
      .menuStyle(.button)
      .buttonStyle(.plain)
      .menuIndicator(.hidden)
      .fixedSize()
      .opacity(working ? 0.55 : 1)
      .help(anyOn ? help + "\nOn: " + settings.filter(\.isOn).map(\.name).joined(separator: ", ") : help)
      .accessibilityLabel(help)
    }
  }

  @ViewBuilder private func modeMenu(_ modes: [SessionChoice], inOverflow: Bool) -> some View {
    if !modes.isEmpty {
      let auto = ThreadSession.preferredAutoModeID(in: modes)
      let current = launch.mode ?? auto
      let name = modes.first { $0.id == current }?.name ?? "Default mode"
      let icon = ComposerView.modeIcon(current ?? "")
      let choices = options.choices(modes, current) { id in
        updateLaunch { $0.mode = id == auto ? nil : id }
      }
      if inOverflow {
        Menu { choices } label: { Label("Mode: \(name)", systemImage: icon) }
      } else {
        UnifiedQuietMenu(symbol: icon, title: name, help: "Permission mode") { choices }
      }
    }
  }

  @ViewBuilder private var effortMenu: some View {
    let efforts = offer?.efforts(for: launch.model) ?? []
    if !efforts.isEmpty {
      UnifiedQuietMenu(symbol: nil, title: launch.effort?.capitalized ?? "Effort", help: "Effort (the model's default until you pick one)") {
        effortChoices(efforts)
      }
    }
  }

  @ViewBuilder private func effortChoices(_ efforts: [String]) -> some View {
    Button { updateLaunch { $0.effort = nil } } label: {
      CheckMenuLabel("Default", checked: launch.effort == nil)
    }
    Divider()
    ForEach(efforts, id: \.self) { e in
      Button { updateLaunch { $0.effort = e } } label: {
        CheckMenuLabel(e.capitalized, checked: launch.effort == e)
      }
    }
  }

  private var projectMenu: some View {
    UnifiedQuietMenu(symbol: "folder", title: project.name, help: model.displayPlace(project)) {
      ForEach(model.projects) { p in
        Button {
          guard model.moveNewChatDraft(from: project.id, showing: text, to: p.id) else { return }
          model.openNewChat(in: p)
        } label: {
          CheckMenuLabel(model.menuName(p), checked: p.id == project.id)
        }
        // Its first message is still starting; a failure there restores that draft.
        .disabled(p.id != project.id && model.newChatStarting.contains(p.id))
      }
      Divider()
      Button("Add Project…") { ProjectPicker.present(model) }
      if model.config.remoteDevicesEnabled {
        Button("Add Remote Project…") { model.showAddRemoteProject = true }
      }
    }
    .disabled(working)
  }

  @ViewBuilder private var checkoutMenu: some View {
    if project.isRemote {
      HStack(spacing: 5) {
        Image(systemName: DeviceBadge.symbol).font(.system(size: 11))
        Text(model.deviceName(project)).font(Theme.ui(11.5)).lineLimit(1)
      }
      .foregroundStyle(Theme.textMuted)
      .padding(.horizontal, 6).padding(.vertical, 3)
      .help("Works in \(model.displayPlace(project))")
    } else {
      placeMenu
    }
  }

  private var placeMenu: some View {
    let repository = (previewIsRepository ?? isRepository) != false
    let copies = model.copies(of: project)
    let target = target
    let here = copies.isEmpty ? "Local" : "This Mac"
    return UnifiedQuietMenu(
      symbol: inWorktree ? "arrow.triangle.branch" : target != nil ? DeviceBadge.symbol : "laptopcomputer",
      title: target?.device.displayName ?? (inWorktree ? "New worktree" : here),
      help: target.map { "Work in a new worktree on \($0.device.displayName)" }
        ?? (inWorktree ? "Work in a new git worktree" : "Work in \(model.displayPlace(project))")
    ) {
      Button { (newWorktree, copyID) = (false, nil) } label: {
        CheckMenuLabel(here, checked: !inWorktree && target == nil)
        Text("Work in the project's checkout")
      }
      Button { (newWorktree, copyID) = (true, nil) } label: {
        CheckMenuLabel("New worktree", checked: inWorktree)
        Text(repository ? "Isolate on a new branch named from your message" : "Not a git repository")
      }
      .disabled(!repository)
      if !copies.isEmpty {
        Divider()
        ForEach(copies) { c in
          Button { copyID = c.id } label: {
            CheckMenuLabel(c.device.displayName, checked: c.id == target?.id)
            Text("New branch and worktree in \(c.copy.location.path)")
          }
        }
        Divider()
        Button("Copies on Devices…") { model.copiesEditor = project }
      } else if model.offersCopies(of: project) {
        Divider()
        Button { setUpDevice() } label: {
          Text("Set Up a Device…")
          Text("Run this project’s chats on another machine")
        }
      }
    }
    .disabled(working)
  }

  private func refreshRepositoryInfo() async {
    if let previewBaseBranches {
      baseBranches = previewBaseBranches
      currentHeadBranch = previewCurrentBranch
      return
    }
    guard previewIsRepository == nil, !project.isRemote else {
      if previewIsRepository == nil {
        baseBranches = []
        currentHeadBranch = nil
      }
      return
    }
    let path = project.path
    let (repo, bases, head) = await Task.detached(priority: .utility) {
      let isRepo = Git.isRepo(path)
      return (isRepo, isRepo ? Git.baseBranchChoices(path) : [], isRepo ? Git.currentBranch(path) : nil)
    }.value
    guard !Task.isCancelled, project.path == path else { return }
    isRepository = repo
    baseBranches = bases
    currentHeadBranch = head
  }

  private var baseBranchMenu: some View {
    let label = startBranch ?? (currentHeadBranch.map { "from \($0)" } ?? "from HEAD")
    return UnifiedQuietMenu(
      symbol: "point.topleft.down.to.point.bottomright.curvepath",
      title: startBranch.map { "from \($0)" } ?? label,
      help: "Branch or commit to start the new worktree from"
    ) {
      Button { startBranch = nil } label: {
        CheckMenuLabel(currentHeadBranch.map { "Current HEAD (\($0))" } ?? "Current HEAD", checked: startBranch == nil)
      }
      Divider()
      ForEach(baseBranches, id: \.self) { branch in
        Button { startBranch = branch } label: {
          CheckMenuLabel(branch, checked: startBranch == branch)
        }
      }
    }
    .disabled(working)
  }

  /// The next thing missing: a device, else this project's copy on one.
  private func setUpDevice() {
    if model.config.devices.isEmpty {
      UserDefaults.standard.set(SettingsTab.devices.rawValue, forKey: SettingsTab.selectionKey)
      openSettings()
    } else {
      model.copiesEditor = project
    }
  }

  /// The New Thread sheet, where a branch name of your own or Terminal UI can be chosen.
  private var agentSessionLink: some View {
    Button {
      model.openNewThreadSheet(project)
    } label: {
      Text("Agent session…")
        .font(Theme.ui(11.5))
        .foregroundStyle(Theme.textMuted)
        .padding(.horizontal, 6).padding(.vertical, 3)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("Start an agent session instead: pick the agent first, with a branch name of your own or Terminal UI")
    .disabled(working)
  }

  /// Commands are session-specific. Only borrow a list this agent already advertised in the same
  /// project folder, without connecting. A device's can differ: some are skills only this Mac has.
  private var knownCommands: [SessionChoice] {
    guard target == nil, text.hasPrefix("/") else { return [] }
    for thread in model.threads(in: project) where thread.agent == agent && thread.cwd == project.path {
      if let commands = model.existingSession(thread.id)?.commands, !commands.isEmpty { return commands }
    }
    return []
  }

  private var suggestions: ComposerSuggestions {
    ComposerSuggestions(model: model, cwd: project.path, text: text, commands: knownCommands,
      elsewhere: elsewhere, editor: editor, focused: focused, apply: replaceText, resumeKey: { handleKey($0, []) })
  }

  private func handleKey(_ key: ComposerKey, _ modifiers: NSEvent.ModifierFlags) -> Bool {
    guard !working else { return false }
    if modifiers.isEmpty, suggestions.handle(key) { return true }
    switch key {
    case .enter:
      guard modifiers.isEmpty else { return false }
      send()
      return true
    case .backtab:
      guard modifiers == .shift, let offer, !offer.modes.isEmpty else { return false }
      let auto = ThreadSession.preferredAutoModeID(in: offer.modes)
      let current = launch.mode ?? auto
      guard let next = ModeCycle.nextMode(after: current, in: offer.modes) else { return false }
      updateLaunch { $0.mode = next == auto ? nil : next }
      return true
    case .deleteBackward:
      guard modifiers.isEmpty, text.isEmpty, let last = attachments.last else { return false }
      guard !editor.awaitingDisplay, attachments == savedTray else { return true }
      setAttachments(savedTray.filter { $0.id != last.id })
      return true
    case .up, .down:
      guard modifiers == .command else { return false }
      if let next = model.promptRecall.step(
        project.id, older: key == .up, shown: text, source: { model.recallablePrompts(in: project.id) })
      {
        replaceText(next)
      }
      return true
    default:
      return false
    }
  }

  private func updateLaunch(_ change: (inout ThreadLaunchOptions) -> Void) {
    var next = launch
    change(&next)
    launches[agent] = next.normalized(for: offer)
  }

  /// A picker can finish well after a click in a different field.
  private func focusAfterAttach() {
    guard let view = editor.textView, view.canReceiveInput, let window = view.window,
      window.firstResponder === window else { return }
    focused = true
  }

  /// Staging may finish after a project switch. A page that has gone away must never
  /// write its own old text over the user's current draft or ask for the keyboard back.
  private func drop(_ dropped: DroppedContent) {
    guard !dropped.isEmpty else {
      if !Snapshots.isIsolatedRun { NSSound.beep() }
      return
    }
    guard !working, let savedProject = model.project(project.id) else {
      Task.detached(priority: .utility) { for a in dropped.attachments { AttachmentStaging.discard(a) } }
      return
    }
    let current = model.composerPeers[newChat: project.id]
    if current === editor, editor.textView?.window != nil {
      receiveDrop(dropped)
      focusAfterAttach()
      return
    }
    // Neither an old nor a new device destination should receive this Mac's folder paths.
    let allowed = elsewhere ? DroppedContent(attachments: dropped.attachments) : dropped
    if current?.textView?.window != nil, let receive = current?.receiveNewChatDrop {
      receive(allowed)
    } else {
      model.addToSavedNewChat(allowed, in: savedProject)
    }
  }

  /// Only the current page has the prompt actually being edited, which may be a recall.
  private func receiveDrop(_ dropped: DroppedContent) {
    if !dropped.attachments.isEmpty {
      let tray = AttachmentStaging.merge(savedTray, dropped.attachments)
      if tray != attachments {
        editor.awaitingDisplay = true
        setAttachments(tray)
      }
    }
    guard !dropped.folders.isEmpty else { return }
    if elsewhere {
      refusedFolders = dropped.folders.map(\.lastPathComponent)
      return
    }
    refusedFolders = []
    editor.awaitingDisplay = true
    replaceText(ComposerInsertion.merged(
      draft: text, inserting: AttachmentStaging.folderMentions(dropped.folders, cwd: project.path)))
  }

  private func send() {
    guard canSend, !editor.awaitingDisplay, editor.textView?.hasMarkedText() != true,
      ComposerText.matches(editor.buffer, text) else { return }
    guard savedTray == attachments else { attachments = savedTray; return }
    let message = text
    let tray = attachments
    let picks = launch
    let chosen = agent
    let place = self.target
    let edits = hasEdits && includesEdits
    let target = project
    let worktree = inWorktree
    let chosenStart = worktree ? startBranch : nil
    // Only remember picks the user could see (the agent advertised something).
    let remember = offer.map { !$0.models.isEmpty || !$0.modes.isEmpty || $0.knowsSettings } ?? false
    sending = true
    refusedFolders = []
    model.newChatErrors[target.id] = nil
    Task {
      // A file picker can still finish between Return and the start of this task.
      guard savedTray == tray else {
        attachments = savedTray
        sending = false
        return
      }
      let failure = await model.startNewChat(
        in: target, agent: chosen, launch: picks, text: message, attachments: tray,
        newWorktree: worktree, startBranch: chosenStart, target: place, includingEdits: edits, rememberLaunch: remember)
      sending = false
      if let failure {
        // While the agent service is stopped its banner says so, and goes once it is back.
        if model.sessionHostError == nil { model.newChatErrors[target.id] = failure }
        focused = !covered  // the editor gave up the keyboard while it was disabled
      }
    }
  }
}

/// What is uncommitted here stays here unless the user sends it along.
struct DeviceEditsToggle: View {
  let device: String
  @Binding var includes: Bool

  var body: some View {
    Toggle(isOn: $includes) {
      Text("Include this Mac’s uncommitted changes. Without them, \(device) starts from the last commit.")
        .font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted)
        .fixedSize(horizontal: false, vertical: true)
    }
    .toggleStyle(.checkbox)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
