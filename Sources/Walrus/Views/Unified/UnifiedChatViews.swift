import AppKit
import SwiftUI
import WalrusCore

/// The app icon as the user has it set (Settings › App icon: glyph, palette,
/// colors, glow, or the theme accent), drawn like the Dock icon. The unified chat's identity:
/// one chat can run on any agent, so it shows Walrus where agent-specific chats show their
/// agent's logo, and changes with the icon setting.
struct AppIconMark: View {
  @Environment(AppModel.self) private var model
  var size: CGFloat = 40

  /// Rendered icons by settings and size. Cleared whenever the setting changes, so it holds
  /// only the current icon at the few sizes on screen.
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

/// The app icon setting as a unified chat draws it: the accent counts only for the palette
/// that follows it, so changing the accent redraws nothing else.
struct ChatIconLook: Equatable {
  let settings: AppIconSettings
  let accent: String

  init(_ config: WalrusConfig) {
    settings = config.appIcon
    accent = config.appIcon.palette == AppIconSettings.accentPalette ? config.accentHex : ""
  }
}

/// A chat's logo where the chat itself is named (sidebar row, session rail, pane header):
/// the app icon in the unified chat, where a chat can change agents mid-conversation, and the
/// agent's logo otherwise. Subagents and helper sessions are agent-specific either way.
struct ChatLogo: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo
  var size: CGFloat = 12

  var body: some View {
    if model.isUnified(thread) {
      // The icon's rounded square sits inside 896/1024 of its canvas; scale it up a touch so
      // it reads as large as the agent marks beside it.
      AppIconMark(size: size * 1.15).frame(width: size, height: size)
    } else {
      AgentLogo(agent: thread.agent, size: size)
    }
  }
}

/// One menu for the harness and the model together. Each agent is a section, so every model
/// reads with the agent that runs it; the label shows both, agent logo first.
struct UnifiedModelPicker: View {
  let groups: [UnifiedModelCatalog.Group]
  let agent: String
  let agentName: String
  let model: String?
  /// In a running thread, picking another agent's model continues this chat on that agent.
  /// Non-nil while that can't happen right now: those models are disabled and this says why.
  var otherAgentsBlocked: String? = nil
  /// Narrow rows keep the logo and the model; the agent's name is in the help and the menu.
  var showsAgentName = true
  /// Before a thread starts, offer a "Default model" (nil) item so the user can return to
  /// the agent default after picking a model. Ignored for an agent that already advertises
  /// a model whose id is "default" (or has no models).
  var showsDefaultChoice = false
  /// The model "Default model" stands for, when known: effort and settings shown beside the
  /// menu are that model's.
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
              if UnifiedModelCatalog.isSelected(entry, agent: agent, model: model) {
                Label { Text(entry.name); Text(entry.agentName) } icon: { Image(systemName: "checkmark") }
              } else {
                Text(entry.name)
                Text(entry.agentName)
              }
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

/// The round "+" that adds files and images to a unified composer.
struct UnifiedAttachButton: View {
  let onAttach: ([Attachment]) -> Void
  @Environment(\.isEnabled) private var isEnabled
  @State private var hover = false

  var body: some View {
    Button {
      let panel = NSOpenPanel()
      panel.allowsMultipleSelection = true
      panel.canChooseDirectories = false
      panel.prompt = "Attach"
      let finish: (NSApplication.ModalResponse) -> Void = { response in
        guard response == .OK else { return }
        let urls = panel.urls
        Task.detached(priority: .userInitiated) {
          let made = AttachmentStaging.attachments(for: urls)
          guard !made.isEmpty else { return }
          await MainActor.run { onAttach(made) }
        }
      }
      // Present non-modally so the main thread stays responsive (e.g. animations and background updates).
      if let window = NSApp.keyWindow {
        panel.beginSheetModal(for: window, completionHandler: finish)
      } else {
        panel.begin(completionHandler: finish)
      }
    } label: {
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
}

/// The round send button of a unified composer.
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

/// The unified chat's new chat: a centered composer under the Walrus mark, with the agent and
/// model picked in the chat itself and the project and checkout underneath. No thread exists
/// until the first message is sent (`AppModel.startNewChat`).
struct NewChatView: View {
  @Environment(AppModel.self) private var model
  @Environment(\.workspaceCovered) private var covered
  @Environment(\.openSettings) private var openSettings
  let project: Project
  /// Snapshots pass offers and a starting draft directly.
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
  /// Picks are kept per agent, so trying another agent doesn't lose this one's choices.
  @State private var launches: [String: ThreadLaunchOptions] = [:]
  /// The checkout picked in this chat; nil follows Settings (`unifiedWorktreeByDefault`).
  @State private var newWorktree: Bool?
  /// Whether the project is a git repository (nil until checked). A worktree needs one.
  @State private var isRepository: Bool?
  /// Snapshots say whether the project is a repository instead of asking git.
  var previewIsRepository: Bool?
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
  /// Folders just dropped here that a device chat can't take, until a send or another drop.
  @State private var refusedFolders: [String] = []
  /// Snapshots start on a copy.
  var previewCopy: UUID?
  /// The checkout this chat will start in.
  private var inWorktree: Bool {
    wantsWorktree && (previewIsRepository ?? isRepository) != false
  }
  /// This view's own send, until the model has recorded it as in flight.
  @State private var sending = false
  /// A send for this project is in flight. The model's set survives this view being
  /// remounted (the user looked elsewhere and came back), so the controls stay disabled.
  private var working: Bool { sending || model.newChatStarting.contains(project.id) }
  /// The last failed send's message, kept on the model so a new chat that was remounted
  /// while the send ran (the user looked elsewhere and came back) still shows it.
  private var error: String? { model.newChatErrors[project.id] }

  /// It will run on a device, whose agents have models and settings of their own. Until it has
  /// started nothing is known about them, so nothing of this Mac's is offered or sent.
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
  /// A worktree is wanted but whether the project is a git repository isn't known yet; Send
  /// waits (briefly) rather than try a worktree in a folder that can't have one.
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
        if noAgentAvailable {
          HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.system(size: 10.5))
              .foregroundStyle(Theme.amber)
            Text(project.isRemote || target != nil ? model.noAgentMessage(in: project, on: target?.device) : "No agent is enabled or installed.")
              .font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted)
              .fixedSize(horizontal: false, vertical: true)
            if elsewhere {
              DevicesSettingsButton()
            } else {
              SettingsLink {
                Text("Settings…")
                  .font(Theme.ui(11.5, .medium))
                  .foregroundStyle(Theme.accent)
              }
              .buttonStyle(.plain)
            }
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
    // The whole page, like a chat: a drop needn't land on the text box.
    .attachmentDropZone(enabled: !working, composerTargeted: dropTargeted) { drop($0) }
    .task(id: project.path) {
      guard previewIsRepository == nil, !project.isRemote else { return }
      let path = project.path
      isRepository = await Task.detached(priority: .utility) { Git.isRepo(path) }.value
    }
    .task(id: target?.id) {
      guard target != nil, !Snapshots.isIsolatedRun else { return }
      let path = project.path
      hasEdits = await Task.detached(priority: .utility) { Git.isDirty(path) }.value
    }
    .onAppear {
      if let previewCopy { (copyID, hasEdits) = (previewCopy, true) }
      text = previewText ?? model.newChatDrafts[project.id] ?? ""
      attachments = model.newChatAttachments[project.id] ?? []
      // Beside the code, not when a file was just asked for: ⌘N lets go of the editor first.
      focused = !covered && !model.markdownPanelFocused
      if previewOffers == nil { model.refreshStatusOffers() }
    }
    .onChange(of: agent, initial: true) { _, agent in
      if previewOffers == nil, !elsewhere { model.lookUpAgentOptions(agent) }
    }
    // Agents edited in Settings meanwhile: this one may have to be asked again.
    .onChange(of: model.agentOffersRevision) {
      if previewOffers == nil, !elsewhere { model.lookUpAgentOptions(agent) }
    }
    // ⌘N or the sidebar's + while this new chat is already up asks for its editor.
    .onChange(of: model.composerFocus) { _, request in
      if request?.thread == project.id, !covered { focused = true }
    }
    // Set again only when asked: coming back into view is not a reason to take the keyboard.
    .onChange(of: covered) { _, covered in if covered { focused = false } }
    // A send that failed while this view was remounted put its text and attachments back
    // in the model; show them rather than let the next keystroke overwrite them.
    .onChange(of: model.newChatStarting.contains(project.id)) { _, inFlight in
      guard !inFlight, !sending, text.isEmpty, attachments.isEmpty else { return }
      text = model.newChatDrafts[project.id] ?? ""
      attachments = model.newChatAttachments[project.id] ?? []
    }
    .onChange(of: text) { _, value in model.newChatDrafts[project.id] = value.isEmpty ? nil : value }
    .onChange(of: attachments) { _, value in model.newChatAttachments[project.id] = value.isEmpty ? nil : value }
  }

  private var composer: some View {
    let currentGroups = groups
    // What the chosen agent offers besides model, mode and effort (Claude's fast mode and
    // ultracode, …), with this chat's picks. Applied before the first message is sent.
    let settings = offer?.settings(for: launch) ?? []
    return VStack(alignment: .leading, spacing: 10) {
      if !attachments.isEmpty {
        AttachmentTray(
          attachments: attachments,
          onOpenImage: { NSWorkspace.shared.open(URL(fileURLWithPath: $0)) }
        ) { removed in
          // The model's didSet discards the staged copy once nothing references it.
          attachments.removeAll { $0.id == removed.id }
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
          text: $text, focused: $focused, height: $editorHeight, dropTargeted: $dropTargeted,
          sync: editor, onKey: { handleKey($0, $1) },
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
      UnifiedAttachButton { add($0) }
        .disabled(working)
      if density == .minimal {
        overflowMenu(settings, settingsOnly: false)
          .disabled(working)
      } else {
        modeMenu
          .disabled(working)
        let inline = density == .overflow ? [] : density == .toggles ? settings.filter(\.isToggle) : settings
        let collapsed = density == .overflow ? settings : density == .toggles ? settings.filter { !$0.isToggle } : []
        ForEach(inline) { s in settingControl(s) }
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
        // An advertised "default" already has a name of its own to show.
        defaultModel: offer?.startModel.flatMap { id in
          id == "default" ? nil : offer?.models.first { $0.id == id }?.name
        },
        showsDefaultModel: density == .full || density == .compact,
        device: target?.device.displayName ?? (project.isRemote ? model.deviceName(project) : nil)
      ) { entry in
        // Start from the target agent's own picks rather than carrying over the previous agent's mode/effort.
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

  private func pick(_ s: SessionSetting, _ value: String) {
    updateLaunch { $0.setSetting(s.id, value) }
  }

  private func toggle(_ s: SessionSetting) {
    if let c = s.isOn ? s.offChoice : s.onChoice { pick(s, c.id) }
  }

  @ViewBuilder private func settingChoices(_ s: SessionSetting) -> some View {
    ForEach(s.choices) { c in
      Button { pick(s, c.id) } label: {
        if c.id == s.current { Label(c.name, systemImage: "checkmark") } else { Text(c.name) }
      }
    }
  }

  private func settingTitle(_ s: SessionSetting) -> String {
    "\(s.name): \(s.choices.first { $0.id == s.current }?.name ?? "Default")"
  }

  @ViewBuilder private func settingControl(_ s: SessionSetting) -> some View {
    if s.isToggle {
      SettingToggleChip(setting: s) { toggle(s) }
    } else {
      UnifiedQuietMenu(symbol: ComposerView.categoryIcon(s), title: settingTitle(s), help: s.detail ?? s.name) {
        settingChoices(s)
      }
    }
  }

  @ViewBuilder private func overflowMenu(_ settings: [SessionSetting], settingsOnly: Bool) -> some View {
    let modes = settingsOnly ? [] : offer?.modes ?? []
    let efforts = settingsOnly ? [] : offer?.efforts(for: launch.model) ?? []
    if !modes.isEmpty || !efforts.isEmpty || !settings.isEmpty {
      let help = settingsOnly ? "More settings" : "Mode, effort and settings"
      let anyOn = settings.contains(where: \.isOn)
      let auto = ThreadSession.preferredAutoModeID(in: modes)
      let currentMode = launch.mode ?? auto
      let modeName = modes.first { $0.id == currentMode }?.name ?? "Default mode"
      Menu {
        if !modes.isEmpty {
          Menu {
            modeChoices(modes, auto: auto, current: currentMode)
          } label: {
            Label("Mode: \(modeName)", systemImage: ComposerView.modeIcon(currentMode ?? ""))
          }
        }
        if !efforts.isEmpty {
          Menu {
            effortChoices(efforts)
          } label: {
            Label("Effort: \(launch.effort?.capitalized ?? "Default")", systemImage: "brain")
          }
        }
        ForEach(settings) { s in
          if s.isToggle {
            Button { toggle(s) } label: {
              Label(s.name, systemImage: s.isOn ? "checkmark.circle.fill" : "circle")
            }
          } else {
            Menu { settingChoices(s) } label: {
              Label(settingTitle(s), systemImage: ComposerView.categoryIcon(s))
            }
          }
        }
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

  @ViewBuilder private var modeMenu: some View {
    if let offer, !offer.modes.isEmpty {
      let auto = ThreadSession.preferredAutoModeID(in: offer.modes)
      let current = launch.mode ?? auto
      let name = offer.modes.first { $0.id == current }?.name ?? "Default mode"
      UnifiedQuietMenu(symbol: ComposerView.modeIcon(current ?? ""), title: name, help: "Permission mode") {
        modeChoices(offer.modes, auto: auto, current: current)
      }
    }
  }

  @ViewBuilder private func modeChoices(_ modes: [SessionChoice], auto: String?, current: String?) -> some View {
    ForEach(modes) { mode in
      Button {
        updateLaunch { $0.mode = mode.id == auto ? nil : mode.id }
      } label: {
        if mode.id == current { Label(mode.name, systemImage: "checkmark") } else { Text(mode.name) }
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
      if launch.effort == nil { Label("Default", systemImage: "checkmark") } else { Text("Default") }
    }
    Divider()
    ForEach(efforts, id: \.self) { e in
      Button { updateLaunch { $0.effort = e } } label: {
        if launch.effort == e { Label(e.capitalized, systemImage: "checkmark") } else { Text(e.capitalized) }
      }
    }
  }

  private var projectMenu: some View {
    UnifiedQuietMenu(symbol: "folder", title: project.name, help: model.displayPlace(project)) {
      ForEach(model.projects) { p in
        Button {
          guard p.id != project.id else { return }
          // Move only what was entered here; merge into any draft waiting in the target project
          // instead of silently overwriting it.
          if !text.isEmpty {
            let existing = model.newChatDrafts[p.id] ?? ""
            model.newChatDrafts[p.id] = existing.isEmpty ? text : existing + "\n\n" + text
            model.newChatDrafts[project.id] = nil
          }
          if !attachments.isEmpty {
            let existing = model.newChatAttachments[p.id] ?? []
            model.newChatAttachments[p.id] = AttachmentStaging.merge(existing, attachments)
            model.newChatAttachments[project.id] = nil
          }
          model.openNewChat(in: p)
        } label: {
          if p.id == project.id { Label(model.menuName(p), systemImage: "checkmark") } else { Text(model.menuName(p)) }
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
      // One place, so no menu.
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
        if !inWorktree, target == nil { Label(here, systemImage: "checkmark") } else { Text(here) }
        Text("Work in the project's checkout")
      }
      Button { (newWorktree, copyID) = (true, nil) } label: {
        if inWorktree { Label("New worktree", systemImage: "checkmark") } else { Text("New worktree") }
        Text(repository ? "Isolate on a new branch named from your message" : "Not a git repository")
      }
      .disabled(!repository)
      if !copies.isEmpty {
        Divider()
        ForEach(copies) { c in
          Button { copyID = c.id } label: {
            if c.id == target?.id { Label(c.device.displayName, systemImage: "checkmark") } else { Text(c.device.displayName) }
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

  /// The next thing that is missing: a device, else this project's copy on one.
  private func setUpDevice() {
    if model.config.devices.isEmpty {
      UserDefaults.standard.set(SettingsTab.devices.rawValue, forKey: SettingsTab.selectionKey)
      openSettings()
    } else {
      model.copiesEditor = project
    }
  }

  /// The other kind of session, one click away: the New Thread sheet, where the agent is
  /// picked first and a branch name of your own or Terminal UI can be chosen.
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

  /// Commands are session-specific. Only borrow a list already advertised by
  /// this agent in the same project folder, without connecting a session. A chat here says
  /// nothing about a device: its commands can be skills only this Mac has.
  private var knownCommands: [SessionChoice] {
    guard target == nil, text.hasPrefix("/") else { return [] }
    for thread in model.threads(in: project) where thread.agent == agent && thread.cwd == project.path {
      if let commands = model.existingSession(thread.id)?.commands, !commands.isEmpty { return commands }
    }
    return []
  }

  private var suggestions: ComposerSuggestions {
    ComposerSuggestions(model: model, cwd: project.path, text: text, commands: knownCommands,
      elsewhere: elsewhere, editor: editor, focused: focused, apply: { text = $0 }, resumeKey: { handleKey($0, []) })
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
      attachments.removeAll { $0.id == last.id }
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

  /// A paste or drop: files to the tray, folders to the text as paths, or refused for a device
  /// (see `AppModel.attach`).
  private func drop(_ dropped: DroppedContent) {
    guard !dropped.isEmpty else {
      if !Snapshots.isIsolatedRun { NSSound.beep() }
      return
    }
    add(dropped.attachments)
    guard !dropped.folders.isEmpty, !working else { return }
    if elsewhere {
      refusedFolders = dropped.folders.map(\.lastPathComponent)
      return
    }
    refusedFolders = []
    text = ComposerInsertion.merged(
      draft: text, inserting: AttachmentStaging.folderMentions(dropped.folders, cwd: project.path))
    focused = !covered
  }

  private func add(_ new: [Attachment]) {
    guard !new.isEmpty else { return }
    // A paste or pick that finished staging after Send was pressed isn't in that send, and
    // the tray it would join was already handed over: discard its staged copies.
    guard !working else {
      Task.detached(priority: .utility) { for a in new { AttachmentStaging.discard(a) } }
      return
    }
    attachments = AttachmentStaging.merge(attachments, new)
    focused = !covered
  }

  private func send() {
    guard canSend else { return }
    let message = text
    let tray = attachments
    let picks = launch
    let chosen = agent
    let place = self.target
    let edits = hasEdits && includesEdits
    let target = project
    let worktree = inWorktree
    // Only remember picks the user could see (the agent advertised something).
    let remember = offer.map { !$0.models.isEmpty || !$0.modes.isEmpty || $0.knowsSettings } ?? false
    sending = true
    refusedFolders = []
    model.newChatErrors[target.id] = nil
    Task {
      let failure = await model.startNewChat(
        in: target, agent: chosen, launch: picks, text: message, attachments: tray,
        newWorktree: worktree, target: place, includingEdits: edits, rememberLaunch: remember)
      sending = false
      if let failure {
        model.newChatErrors[target.id] = failure
        focused = !covered  // the editor gave up the keyboard while it was disabled
      }
    }
  }
}

/// Under a new device chat: what is uncommitted here stays here unless the user sends it along.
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
