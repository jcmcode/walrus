import SwiftUI
import WalrusCore

/// Full-width 24pt bar at the bottom of the window.
///   left:  project · branch ↑↓ · changes   (or the last git action result)
///   mid:   agent connection status
///   right: what is waiting or running, the terminal panel's switch, a View menu (notifications, text size, default
///          agent, density, accent) and the Settings gear.
/// The View menu writes straight to `model.config` and save, like the Settings window.
struct StatusBar: View {
  @Environment(AppModel.self) private var model
  @State private var confirmHostRestart = false
  let git: ChromeGitMonitor

  var body: some View {
    @Bindable var model = model
    let thread = model.chromeThread
    HStack(spacing: 0) {
      HStack(spacing: 10) {
        if let root = model.switchingCheckout {
          ProgressView().controlSize(.mini)
          Text("Changing checkout…").help(root)
        } else if let msg = git.message, git.cwd == model.workPlace?.cwd {
          item(
            msg.text, symbol: msg.isError ? "exclamationmark.triangle.fill" : "checkmark",
            color: msg.isError ? Theme.red : Theme.green
          )
          .help(msg.detail ?? msg.text)
        } else if let t = thread, model.isRemote(t), let p = model.newThreadTarget {
          // Where the chat works, not the project's checkout here.
          projectItem(p)
          if !p.isRemote { item(model.deviceName(t), symbol: DeviceBadge.symbol, color: Theme.textDim).help(model.displayPlace(t)) }
          if let branch = t.branch { item(branch, symbol: "arrow.triangle.branch", color: Theme.textDim) }
        } else if let p = model.newThreadTarget, p.isRemote {
          projectItem(p)
        } else if let p = model.newThreadTarget, let place = model.workPlace {
          projectItem(p)
          location(place.cwd, project: p)
        } else {
          item("No projects", symbol: "folder", color: Theme.textMuted)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .clipped()
      .popover(isPresented: $model.showCheckouts, arrowEdge: .top) {
        if let cwd = model.workPlace?.cwd { CheckoutSwitcher(cwd: cwd) }
      }

      if let t = thread {
        agentStatus(t)
          .fixedSize()
          .padding(.horizontal, 12)
      }

      HStack(spacing: 2) {
        if model.sessionHostUpdatePending {
          restartHost
          separator
        }
        activity
        separator
        toggles
      }
      .fixedSize()
      .frame(maxWidth: .infinity, alignment: .trailing)
    }
    .font(Theme.ui(11))
    .padding(.leading, 14).padding(.trailing, 4)
    .frame(height: Theme.statusBarHeight)
    .themedSurface(.bar)
  }

  /// Active project name in its accent.
  private func projectItem(_ p: Project) -> some View {
    HStack(spacing: 5) {
      Circle().fill(Theme.projectColor(p)).frame(width: 6, height: 6)
      Text(p.name).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
      if p.isRemote { item(model.deviceName(p), symbol: DeviceBadge.symbol, color: Theme.textDim) }
    }
    .help("Project \(p.isRemote ? "\(p.name) · \(model.displayPlace(p))" : p.name) · ⌃1–9 / ⇧⌘] to switch")
  }

  // MARK: Left

  @ViewBuilder
  private func location(_ cwd: String, project: Project) -> some View {
    let summary = git.summary(in: cwd)
    let branch = summary?.branch ?? model.workPlace?.thread.flatMap(model.threadInfo(for:))?.branch
    if let branch {
      Button { model.showCheckouts = true } label: {
        HStack(spacing: 5) {
          item(branch, symbol: cwd == project.path ? "arrow.triangle.branch" : "square.stack.3d.up", color: Theme.textDim)
          if let s = summary, !s.syncLabel.isEmpty {
            Text(s.syncLabel).foregroundStyle(s.behind > 0 ? Theme.blue : Theme.textMuted)
          }
        }
      }
      .buttonStyle(.plain)
      .help("Switch checkout or branch · \(cwd)")
    }
    if let s = summary {
      if s.changed > 0 {
        Button { model.toggleInspector(.diff) } label: {
          HStack(spacing: 4) {
            Circle().fill(Theme.amber).frame(width: 5, height: 5)
            Text("\(s.changed) changed").foregroundStyle(Theme.textMuted)
          }
        }
        .buttonStyle(.plain)
        .help("\(s.staged) staged · \(s.unstaged) modified · \(s.untracked) untracked")
      }
    }
  }

  // MARK: Middle

  private func agentStatus(_ t: ThreadInfo) -> some View {
    let session = model.existingSession(t.id)
    let name = model.agentName(t.agent)
    let unavailable = model.unavailableAgentMessage(for: t)
    let (label, color) = connection(session, thread: t, unavailable: unavailable != nil)
    return HStack(spacing: 5) {
      Circle().fill(color).frame(width: 6, height: 6)
      Text(name).foregroundStyle(Theme.textDim)
      Text(label).foregroundStyle(Theme.textMuted)
    }
    .help(session?.lastError ?? unavailable ?? "Agent connection")
  }

  private func connection(_ s: ThreadSession?, thread: ThreadInfo, unavailable: Bool) -> (String, Color) {
    // Work on the checkout first: a recreation runs while the worktree is still missing.
    if model.worktreeWork.contains(thread.id) {
      return (model.missingWorktrees.contains(thread.id) ? "recreating" : "removing", Theme.textMuted)
    }
    if model.missingWorktrees.contains(thread.id) { return ("no worktree", Theme.textMuted) }
    if unavailable { return ("unavailable", Theme.red) }
    guard let s else { return ("offline", Theme.textFaint) }
    if s.handedOff { return ("in terminal", Theme.accent) }
    switch s.status {
    case .starting: return ("connecting", Theme.textDim)
    case .working: return ("working", Theme.blue)
    case .needsInput: return ("needs input", Theme.amber)
    case .error: return ("error", Theme.red)
    case .idle: return s.isConnected ? ("connected", Theme.green) : ("offline", Theme.textFaint)
    }
  }

  // MARK: Right

  private var restartHost: some View {
    Button("Restart to finish update") {
      if model.hostUpdateBusyCount == 0 { model.finishHostUpdate() }
      confirmHostRestart = model.sessionHostUpdatePending
    }
    .buttonStyle(.plain)
    .foregroundStyle(Theme.amber)
    .alert("Restart to finish update?", isPresented: $confirmHostRestart) {
      Button("Cancel", role: .cancel) {}
      Button("Restart", role: .destructive) { model.finishHostUpdate(force: true) }
    } message: {
      let n = model.hostUpdateBusyCount
      if n > 0 {
        Text(n == 1 ? "1 agent is working; restarting interrupts it." : "\(n) agents are working; restarting interrupts them.")
      } else {
        Text("The session host is still in use. Restarting interrupts its active sessions.")
      }
    }
  }

  @ViewBuilder private var activity: some View {
    if model.attention > 0 {
      Button { model.jumpToNextAttention() } label: {
        item("\(model.attention) waiting", symbol: "exclamationmark.bubble", color: Theme.amber)
          .frame(maxHeight: .infinity)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("Go to the chat that needs you (⇧⌘J)")
      .accessibilityLabel("\(model.attention) waiting. Go to the chat that needs you")
      .padding(.trailing, 8)
    }
    if model.running > 0 {
      item("\(model.running) running", symbol: nil, color: Theme.textDim)
        .padding(.trailing, 6)
    }
  }

  private var separator: some View {
    Rectangle().fill(Theme.border).frame(width: 1, height: 12).padding(.horizontal, 4)
  }

  private var toggles: some View {
    let cfg = model.config
    return HStack(spacing: 1) {
      Button { model.showTerminal.toggle() } label: {
        Image(systemName: "rectangle.bottomthird.inset.filled")
          .font(.system(size: 11))
          .foregroundStyle(model.showTerminal ? Theme.accent : Theme.textDim)
          .frame(width: 24, height: 20)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(model.terminalPlace == nil)
      .help(model.showTerminal ? "Hide the terminal panel (⌘J)" : "Show the terminal panel (⌘J)")
      .accessibilityLabel("Terminal panel")
      .accessibilityValue(model.showTerminal ? "Open" : "Hidden")

      Menu {
        Toggle("Notifications", isOn: Binding(get: { cfg.notifications }, set: { on in update { $0.notifications = on } }))
        Toggle("Compact Sidebar", isOn: Binding(get: { cfg.compact }, set: { on in update { $0.compact = on } }))
        Section("Chat Text: \(Int(cfg.chatFontSize.rounded())) pt") {
          Button("Larger") { update { $0.chatFontSize = FontSizeStep.next($0.chatFontSize, up: true) } }
            .disabled(cfg.chatFontSize >= FontSizeStep.range.upperBound)
          Button("Smaller") { update { $0.chatFontSize = FontSizeStep.next($0.chatFontSize, up: false) } }
            .disabled(cfg.chatFontSize <= FontSizeStep.range.lowerBound)
        }
        Divider()
        Menu("Default Agent") {
          Button { update { $0.configuredDefaultAgent = nil } } label: {
            checkLabel("Automatic", checked: cfg.configuredDefaultAgent == nil)
          }
          ForEach(model.agentChoices(keeping: cfg.configuredDefaultAgent)) { a in
            Button { update { $0.defaultAgent = a.id } } label: {
              checkLabel(a.name, checked: a.id == cfg.configuredDefaultAgent)
            }
          }
        }
        Menu("Accent Color") {
          ForEach(Theme.accentPresets, id: \.hex) { preset in
            Button { update { $0.accentHex = preset.hex } } label: {
              checkLabel(preset.name, checked: preset.hex.caseInsensitiveCompare(cfg.accentHex) == .orderedSame)
            }
          }
        }
      } label: {
        Image(systemName: "slider.horizontal.3").font(.system(size: 11)).foregroundStyle(Theme.textDim)
          .frame(width: 24, height: 20).contentShape(Rectangle())
      }
      .menuStyle(.button).buttonStyle(.plain)
      .menuIndicator(.hidden)
      .fixedSize()
      .help("Quick settings: notifications, text size, default agent, accent")
      .accessibilityLabel("Quick settings")

      SettingsLink {
        Image(systemName: "gearshape")
          .font(.system(size: 11))
          .foregroundStyle(Theme.textDim)
          .frame(width: 24, height: 20)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Settings")
      .help("Settings (⌘,)")
    }
  }

  @ViewBuilder private func checkLabel(_ title: String, checked: Bool) -> some View {
    if checked { Label(title, systemImage: "checkmark") } else { Text(title) }
  }

  private func update(_ change: (inout WalrusConfig) -> Void) {
    change(&model.config)
    model.saveConfig()
  }

  private func item(_ text: String, symbol: String?, color: Color) -> some View {
    HStack(spacing: 4) {
      if let symbol {
        Image(systemName: symbol).font(.system(size: 9.5)).foregroundStyle(Theme.textMuted)
      }
      Text(text).foregroundStyle(color).lineLimit(1).truncationMode(.middle)
    }
  }
}
