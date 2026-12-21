import AppKit
import SwiftUI
import WalrusCore

/// Window layout (no NavigationSplitView / system toolbar):
///
///   ┌ TopBar ─────────────────────────────────────────────────────────┐
///   │ Sidebar │ detail (workspace ⟷ inspector | GitHub | empty)  │ Rail │
///   └ StatusBar ──────────────────────────────────────────────────────┘
struct RootView: View {
  @Environment(AppModel.self) private var model
  @Environment(\.openWindow) private var openWindow
  @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
  @Environment(\.surfacePreview) private var preview
  @State private var git: ChromeGitMonitor
  @State private var fullScreen = false
  @AppStorage("sidebarVisible") private var sidebarVisible = true
  @AppStorage("sidebarWidth") private var sidebarWidthStored: Double = Theme.sidebarDefaultWidth

  @MainActor init(git: ChromeGitMonitor? = nil) {
    _git = State(initialValue: git ?? ChromeGitMonitor())
  }

  private var sidebarWidth: CGFloat {
    min(max(CGFloat(sidebarWidthStored), Theme.sidebarWidthRange.lowerBound), Theme.sidebarWidthRange.upperBound)
  }

  var body: some View {
    @Bindable var model = model
    let glass = Theme.isGlass
    let reduceTransparency = systemReduceTransparency || preview == .reducedTransparency
    // Glass: the sidebar floats as an inset glass card that also runs under the top bar's
    // leading segment (traffic lights + sidebar buttons), like macOS 26 apps. Hairlines that
    // would cut across the card start after it.
    let cardLead: CGFloat = glass && sidebarVisible ? sidebarWidth + 1 : 0
    VStack(spacing: 0) {
      TopBar(git: git, sidebarVisible: $sidebarVisible, sidebarWidth: sidebarWidth, fullScreen: fullScreen)
      Hairline().padding(.leading, cardLead)
      HStack(spacing: 0) {
        if sidebarVisible {
          SidebarView()
            .padding(.leading, glass ? Theme.floatingInset : 0)
            .padding(.trailing, glass ? 2 : 0)
            .frame(width: sidebarWidth)
            .transition(.move(edge: .leading))
          SidebarResizer(width: $sidebarWidthStored)
        } else {
          SessionRail()
            .modifier(SessionRailHoverOverlay())
            .zIndex(1)
          if !glass { Hairline(vertical: true) }
        }
        detail
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        SelectedActivityRail(git: git, glass: glass)
      }
      .coordinateSpace(name: SessionRailHoverOverlay.workspace)
      Hairline().padding(.leading, cardLead)
      StatusBar(git: git)
    }
    .ignoresSafeArea(.container, edges: .top)
    .background(alignment: .topLeading) {
      if glass && sidebarVisible {
        Color.clear
          .themedSurface(.floating, in: RoundedRectangle(cornerRadius: Theme.floatingRadius, style: .continuous))
          .frame(width: sidebarWidth - Theme.floatingInset - 2)
          .padding(.leading, Theme.floatingInset)
          .padding(.top, Theme.floatingInset)
          .padding(.bottom, Theme.statusBarHeight + Theme.hairline)
          .ignoresSafeArea(.container, edges: .top)
          .transition(.move(edge: .leading).combined(with: .opacity))
      }
    }
    .background { WindowSurface().ignoresSafeArea() }
    .background {
      WindowChrome(fullScreen: $fullScreen, glass: glass && !reduceTransparency,
                   background: Theme.bg)
    }
    .background { ChromeGitWatch(git: git) }
    .onChange(of: model.sidebarFilterRequested, initial: true) { _, requested in
      if requested { sidebarVisible = true }
    }
    .onAppear {
      ScratchWindows.openWindowAction = openWindow
      if Snapshots.requested == nil && !model.config.subagentsSetupComplete {
        DispatchQueue.main.async {
          if !model.config.subagentsSetupComplete { model.showSubagentSetup = true }
        }
      }
    }
    // "Remove Worktree…" is confirmed in `ProjectDialogs`, not the sidebar: the request also
    // comes from a subagent's menu and the palette, and the sidebar may be hidden.
    .sheet(item: $model.newThreadProject) { project in
      NewThreadSheet(project: project)
    }
    .modifier(ProjectDialogs())
    .sheet(item: Binding(get: { model.handoffDraft }, set: { if $0 == nil { model.dismissHandoff() } })) { draft in
      HandoffSheet(draft: draft)
    }
    .sheet(item: Binding(get: { model.agentSwitchRequest }, set: { if $0 == nil { model.dismissAgentSwitch() } })) { request in
      AgentSwitchSheet(request: request)
    }
    .sheet(item: $model.threadGroupEditor) { request in
      ThreadGroupEditor(request: request)
    }
    .sheet(item: $model.worktreeSetupEditor) { project in
      WorktreeSetupSheet(project: project)
    }
    .sheet(item: $model.githubAssign) { req in
      AssignGitHubItemSheet(request: req)
    }
    .sheet(isPresented: $model.showSubagentSetup) {
      SubagentSetupSheet(isFirstRun: !model.config.subagentsSetupComplete)
        .environment(model)
    }
    .overlay {
      if model.showPalette {
        CommandPalette()
          .transition(.opacity)
      }
    }
    .animation(.easeOut(duration: 0.1), value: model.showPalette)
  }

  @ViewBuilder private var detail: some View {
    if let id = model.kanbanProject, let project = model.projects.first(where: { $0.id == id }) {
      SessionKanbanView(project: project)
        .id(id)
    } else if let ramble = model.openRamble {
      RambleView(ramble: ramble)
        .id(ramble.id)
    } else if let pid = model.githubProject,
      let project = model.projects.first(where: { $0.id == pid })
    {
      GitHubView(project: project)
        .id(pid)
    } else if let pid = model.gitGraphProject,
      let project = model.projects.first(where: { $0.id == pid })
    {
      let cwd = model.gitGraphCWD ?? project.path
      GitGraphView(project: project, cwd: cwd)
        .id("\(pid.uuidString)-\(cwd)")
    } else {
      WorkspaceDetail()
    }
  }
}

// The children below are the only parts of the window that read the selection or the
// workspace layout, so switching threads doesn't re-evaluate RootView's whole body.

/// The workspace with its inspector, the unified new chat, or the empty state.
private struct WorkspaceDetail: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    if let root = model.workspace.root {
      if let id = model.newChatProject,
        let project = model.projects.first(where: { $0.id == id })
      {
        NewChatView(project: project)
          .id(id)
      } else {
        HSplitView {
          MarkdownDockHost(root: root) { WorkspaceView(root: root) }
          if model.showDiff, let thread = model.chromeThread {
            InspectorPanel(cwd: thread.cwd, threadID: thread.id)
              .id(thread.cwd)
              .frame(minWidth: model.inspectorWide ? 680 : 340, idealWidth: model.inspectorWide ? 760 : 470)
          }
        }
      }
    } else if let project = model.newChatProject.flatMap({ id in model.projects.first { $0.id == id } })
      ?? (model.config.unifiedByDefault ? model.newThreadTarget : nil)
    {
      // When new sessions are unified chats, a project with nothing open is a new chat.
      // Keeping explicit `newChatProject` in this same branch avoids remounting NewChatView
      // (and losing its picks) when ⌘N is pressed on an already-empty workspace.
      MarkdownDockHost(root: nil) { NewChatView(project: project).id(project.id) }
    } else {
      MarkdownDockHost(root: nil) { EmptyStateView() }
    }
  }
}

/// The activity rail of the thread the chrome is about (`chromeThread`), with its divider.
private struct SelectedActivityRail: View {
  @Environment(AppModel.self) private var model
  let git: ChromeGitMonitor
  let glass: Bool

  var body: some View {
    if let thread = model.chromeThread {
      if !glass { Hairline(vertical: true) }
      ActivityRail(git: git, thread: thread)
    }
  }
}

/// Keeps the chrome's git poll on the selected thread's directory.
private struct ChromeGitWatch: View {
  @Environment(AppModel.self) private var model
  let git: ChromeGitMonitor

  var body: some View {
    let cwd = model.chromeThread?.cwd
    Color.clear
      .frame(width: 0, height: 0)
      .accessibilityHidden(true)
      .task(id: cwd) { await git.watch(cwd) }
  }
}

/// 1px sidebar divider with a wider invisible drag handle; double-click resets the width.
private struct SidebarResizer: View {
  @Binding var width: Double
  @State private var start: Double?
  @State private var hover = false

  var body: some View {
    Rectangle()
      .fill(hover || start != nil ? Theme.borderStrong : (Theme.isGlass ? .clear : Theme.border))
      .frame(width: 1)
      .overlay {
        Color.clear
          .frame(width: 7)
          .contentShape(Rectangle())
          .onHover { inside in
            hover = inside
            // `set()` rather than push/pop: a repeated or skipped hover callback can't unbalance a stack.
            if inside { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
          }
          // Hiding the sidebar under the pointer sends no hover exit: restore the arrow.
          .onDisappear { if hover { NSCursor.arrow.set() } }
          .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
              .onChanged { v in
                let s = start ?? width
                start = s
                let r = Theme.sidebarWidthRange
                width = Double(min(max(CGFloat(s) + v.translation.width, r.lowerBound), r.upperBound))
              }
              .onEnded { _ in start = nil }
          )
          .onTapGesture(count: 2) { width = Theme.sidebarDefaultWidth }
      }
      .zIndex(1)
  }
}

struct EmptyStateView: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    VStack(spacing: 18) {
      ZStack {
        RoundedRectangle(cornerRadius: Theme.radiusLarge)
          .fill(Theme.panel)
          .frame(width: 48, height: 48)
          .overlay(RoundedRectangle(cornerRadius: Theme.radiusLarge).stroke(Theme.border, lineWidth: 1))
        Image(systemName: "terminal")
          .font(.system(size: 20, weight: .regular))
          .foregroundStyle(Theme.accent)
      }

      if model.projects.isEmpty {
        VStack(spacing: 6) {
          Text("Welcome to Walrus")
            .font(Theme.ui(17, .semibold))
            .foregroundStyle(Theme.text)
          Text("Add a repository to chat with Claude, Codex, or Antigravity in one workspace.")
            .font(Theme.ui(12.5))
            .foregroundStyle(Theme.textMuted)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 340)
        }
        primaryButton("Add Project…", icon: Image(systemName: "folder.badge.plus").font(.system(size: 12))) {
          ProjectPicker.present(model)
        }
        secondaryButton("Set Up Cross-Agent Subagents…", symbol: "point.3.connected.trianglepath.dotted") {
          model.showSubagentSetup = true
        }
      } else {
        let project = model.newThreadTarget
        VStack(spacing: 6) {
          if let project {
            HStack(spacing: 7) {
              Circle().fill(Theme.projectColor(project)).frame(width: 8, height: 8)
              Text(project.name).font(Theme.ui(16, .semibold)).foregroundStyle(Theme.text)
            }
            Text((project.path as NSString).abbreviatingWithTildeInPath)
              .font(Theme.mono(11)).foregroundStyle(Theme.textMuted)
            Text("No threads in this project yet. Start one with any agent.")
              .font(Theme.ui(12.5))
              .foregroundStyle(Theme.textMuted)
              .padding(.top, 4)
          }
        }

        primaryButton(
          project.map { "New Agent Session in \($0.name)" } ?? "New Agent Session",
          icon: Image(systemName: "plus").font(.system(size: 11.5, weight: .bold))
        ) { model.newThreadProject = project }

        if let project {
          // The empty state shows only when agent sessions are the default; the other kind
          // is right here too.
          secondaryButton("Or a unified chat: pick and switch agents in the chat", symbol: "square.and.pencil", spacing: 6) {
            model.openNewChat(in: project)
          }
          secondaryButton("Or Ramble: talk it out, get agent sessions", symbol: "megaphone", spacing: 6) {
            model.newRamble(in: project)
          }
        }

        HStack(spacing: 14) {
          shortcutPill("⌘N", "Agent session")
          shortcutPill("⇧⌘N", "Unified chat")
          shortcutPill("⇧⌘B", "Ramble")
          if model.projects.count > 1 { shortcutPill("⇧⌘]", "Next project") }
          shortcutPill("⌘K", "Palette")
          shortcutPill("⌘T", "Terminal")
          shortcutPill("⇧⌘D", "Changes")
        }
        .padding(.top, 4)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .themedSurface(.content)
  }

  /// The empty state's default action (Return).
  private func primaryButton(_ title: String, icon: some View, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 6) {
        icon
        Text(title).font(Theme.ui(12.5, .semibold))
      }
      .foregroundStyle(Theme.onAccent)
      .padding(.horizontal, 14).padding(.vertical, 7)
      .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.radius))
    }
    .buttonStyle(.plain)
    .keyboardShortcut(.defaultAction)
  }

  private func secondaryButton(
    _ title: String, symbol: String, spacing: CGFloat = 5, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: spacing) {
        Image(systemName: symbol).font(.system(size: 11))
        Text(title).font(Theme.ui(11.5, .medium))
      }
      .foregroundStyle(Theme.textDim)
      .padding(.horizontal, 11).padding(.vertical, 5)
      .outlined(Theme.panel, radius: Theme.radius)
    }
    .buttonStyle(.plain)
  }

  private func shortcutPill(_ key: String, _ label: String) -> some View {
    HStack(spacing: 5) {
      KeyHint(key)
      Text(label).font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
    }
  }
}
