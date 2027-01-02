import AppKit
import SwiftUI
import WalrusCore

/// Window layout (no NavigationSplitView / system toolbar):
///
///   ┌ TopBar ─────────────────────────────────────────────────────────┐
///   │ Sidebar │ detail (workspace ⟷ inspector | GitHub | empty)  │ Rail │
///   │         │ terminal panel (⌘J)                                 │      │
///   └ StatusBar ──────────────────────────────────────────────────────┘
struct RootView: View {
  @Environment(AppModel.self) private var model
  @Environment(\.openWindow) private var openWindow
  @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
  @Environment(\.surfacePreview) private var preview
  @State private var git: ChromeGitMonitor
  @State private var fullScreen = false
  @State private var firstRunSheetOffered = false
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
    // Glass: inset floating sidebar card extends under the top bar's leading segment; hairlines start after it.
    let maximized = model.editorMaximized
    let column = LeftColumnGeometry.place(wanted: model.sidebarVisible, fits: model.columnFits, maximized: maximized)
    let docked = column == .docked
    let peek = model.peek
    let cardLead: CGFloat = glass && docked ? sidebarWidth + 1 : 0
    VStack(spacing: 0) {
      TopBar(git: git, sidebarVisible: docked, sidebarWidth: sidebarWidth, fullScreen: fullScreen)
      if glass { Hairline().padding(.leading, cardLead) }
      HStack(spacing: 0) {
        if docked {
          SidebarView()
            .padding(.leading, glass ? Theme.floatingInset : 0)
            .padding(.trailing, glass ? 2 : 0)
            .frame(width: sidebarWidth)
            .transition(.move(edge: .leading))
          SideResizer(width: $sidebarWidthStored, widest: model.widestColumn)
        } else if column == .strip {
          if model.showingCode {
            SideToolRail()
          } else {
            SessionRail()
              .modifier(SessionRailHoverOverlay())
              .zIndex(1)
          }
        }
        TerminalPanelHost { detail }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .modifier(ContentSheet(enabled: !glass))
        if !maximized { SelectedActivityRail(git: git) }
      }
      .accessibilityHidden(peek != nil)
      .overlay {
        if peek == .column { SidePeek(width: sidebarWidth) { SidebarView() } }
      }
      .environment(git)  // the Files header, the tool strip and the Changes tab read the same poll
      .coordinateSpace(name: SessionRailHoverOverlay.workspace)
      if glass { Hairline().padding(.leading, cardLead) }
      StatusBar(git: git)
    }
    .ignoresSafeArea(.container, edges: .top)
    .background(alignment: .topLeading) {
      if glass && docked {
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
    .background { (glass ? Color.clear : Theme.chrome).ignoresSafeArea() }
    .background { WindowSurface().ignoresSafeArea() }
    .background {
      WindowChrome(fullScreen: $fullScreen, glass: glass && !reduceTransparency,
                   background: Theme.bg)
    }
    .background { ChromeGitWatch(git: git) }
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { model.windowWidth = $0 }
    .onChange(of: sidebarWidth, initial: true) { _, width in model.columnWidth = width }
    // Close peek overlay once the column docks.
    .onChange(of: docked) { _, docked in if docked, model.peek == .column { model.peek = nil } }
    // Reveal the chat list so it mounts and consumes these requests.
    .onChange(of: model.sidebarFilterRequested || model.threadRenameRequest != nil, initial: true) { _, requested in
      guard requested else { return }
      model.showChats()
    }
    .onChange(of: model.threadDeleteRequest, initial: true) { _, id in
      if id != nil { model.showChats() }
    }
    .onAppear {
      ScratchWindows.openWindowAction = openWindow
      // These runs never probe the Mac, so there is no setup report to wait for.
      if Snapshots.requested == nil, DemoData.isEnabled || Snapshots.isIsolatedRun,
        !model.config.subagentsSetupComplete
      {
        DispatchQueue.main.async {
          if !model.config.subagentsSetupComplete { model.showSubagentSetup = true }
        }
      }
    }
    // Once per launch after the first setup check: show setup if blocked, else subagent setup (which needs agents).
    .onChange(of: model.setupReport == nil, initial: true) { _, pending in
      guard !pending, !firstRunSheetOffered, Snapshots.requested == nil else { return }
      firstRunSheetOffered = true
      // Remote-only users don't need local agents.
      if model.setupReport?.isBlocked == true, !model.worksOnlyOnDevices {
        model.showSetup = true
      } else if !model.config.subagentsSetupComplete {
        model.showSubagentSetup = true
      }
    }
    // Confirmed at window root because requests also come from subagent menus/palette when the sidebar is hidden.
    .sheet(item: $model.newThreadProject) { project in
      NewThreadSheet(project: project)
    }
    .modifier(ProjectDialogs())
    .sheet(item: $model.savedTranscript, onDismiss: { TranscriptCommands.shared.userActed() }) { thread in
      SavedTranscriptView(thread: thread)
    }
    .sheet(item: Binding(get: { model.handoffDraft }, set: { if $0 == nil { model.dismissHandoff() } })) { draft in
      HandoffSheet(draft: draft)
    }
    .sheet(item: Binding(get: { model.agentSwitchRequest }, set: { if $0 == nil { model.dismissAgentSwitch() } })) { request in
      AgentSwitchSheet(request: request)
    }
    .sheet(item: $model.threadGroupEditor) { request in
      ThreadGroupEditor(request: request)
    }
    .sheet(item: $model.copiesEditor) { project in
      CopiesSheet(project: project)
    }
    .sheet(item: $model.worktreeSetupEditor) { project in
      WorktreeSetupSheet(project: project)
    }
    .sheet(item: $model.savedCommandsEditor) { request in
      SavedCommandsSheet(request: request)
    }
    .sheet(item: $model.githubAssign) { req in
      AssignGitHubItemSheet(request: req)
    }
    .sheet(item: $model.gitOperationRequest) { request in
      GitOperationSheet(request: request)
    }
    .sheet(item: $model.githubIssueEditor) { req in
      GitHubIssueSheet(request: req)
    }
    .sheet(isPresented: $model.showSubagentSetup) {
      SubagentSetupSheet(isFirstRun: !model.config.subagentsSetupComplete)
        .environment(model)
    }
    .sheet(isPresented: $model.showSetup) {
      SetupSheet().environment(model)
    }
    .sheet(isPresented: $model.showAddRemoteProject) {
      AddRemoteProjectSheet().environment(model)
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
    if let ramble = model.openRamble {
      RambleView(ramble: ramble)
        .id(ramble.id)
    } else if let project = model.project(model.githubProject) {
      GitHubView(project: project)
        .id(project.id)
    } else if let project = model.project(model.gitGraphProject) {
      let cwd = model.gitGraphCWD ?? project.path
      if model.graphShowsCode, let map = model.codeMap {
        CodeMapView(project: project, model: map)
          .id("code-\(project.id.uuidString)-\(cwd)")
      } else {
        GitGraphView(project: project, cwd: cwd)
          .id("\(project.id.uuidString)-\(cwd)")
      }
    } else {
      WorkspaceDetail()
    }
  }
}

// The children below are the only parts of the window that read the selection or the
// workspace layout, so switching threads doesn't re-evaluate RootView's whole body.

private struct WorkspaceDetail: View {
  @Environment(AppModel.self) private var model
  /// User-dragged inspector width; 0 means default.
  @AppStorage("inspectorWidth") private var inspectorWidth: Double = 0
  /// Held here until the drag ends, so the defaults aren't written on every frame.
  @State private var liveInspectorWidth: CGFloat?

  var body: some View { FileReaderHost { content } }

  @ViewBuilder private var content: some View {
    if let root = model.workspace.root {
      if let project = model.project(model.newChatProject) {
        NewChatView(project: project)
          .id(project.id)
      } else {
        GeometryReader { proxy in
          let width = InspectorGeometry.width(
            stored: liveInspectorWidth ?? CGFloat(inspectorWidth),
            wide: liveInspectorWidth == nil && model.inspectorWide, viewport: proxy.size.width)
          HStack(spacing: 0) {
            MarkdownDockHost(root: root) { WorkspaceView(root: root) }
              .frame(maxWidth: .infinity)
            // In Code view the changes are a tab of the editor instead.
            if !model.showingCode, let place = model.inspectorPlace {
              PanelResizeHandle(label: "Resize inspector", panelWidth: width) { asked in
                liveInspectorWidth = InspectorGeometry.clamp(asked, viewport: proxy.size.width)
              } end: {
                guard let live = liveInspectorWidth else { return }
                inspectorWidth = Double(live)
                model.inspectorWide = false
                liveInspectorWidth = nil
              } reset: {
                inspectorWidth = 0
                model.inspectorWide = false
              }
              InspectorPanel(cwd: place.cwd, threadID: place.thread)
                .id(place.cwd)
                .frame(width: width)
                .clipped()
            }
          }
        }
      }
    } else if let project = model.project(model.newChatProject)
      ?? (model.config.unifiedByDefault ? model.newThreadTarget : nil)
    {
      // Keep explicit `newChatProject` in this branch so ⌘N on an empty workspace doesn't remount NewChatView.
      MarkdownDockHost(root: nil) { NewChatView(project: project).id(project.id) }
    } else {
      MarkdownDockHost(root: nil) { EmptyStateView() }
    }
  }
}

/// Overlay presentation of the left column when too narrow to dock or over a maximized editor.
private struct SidePeek<Content: View>: View {
  @Environment(AppModel.self) private var model
  let width: CGFloat
  @ViewBuilder let content: Content

  var body: some View {
    ZStack(alignment: .leading) {
      Color.black.opacity(0.18)
        .contentShape(Rectangle())
        .onTapGesture { model.peek = nil }
        .accessibilityHidden(true)
      content
        .frame(width: width)
        .background(Theme.sidebar)
        .background { PeekKeyboard(model: model, tool: model.columnTool) { model.peek = nil } }
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.borderStrong).frame(width: 1) }
        .compositingGroup()
        .shadow(color: .black.opacity(0.35), radius: 14, x: 4)
    }
    .onExitCommand { model.peek = nil }
    .transition(.opacity)
  }
}

/// Captures first responder while the peek overlay is open (so keys don't leak behind it) and restores it on close.
private struct PeekKeyboard: NSViewRepresentable {
  let model: AppModel
  let tool: SideTool
  let close: () -> Void

  func makeNSView(context: Context) -> HolderView { HolderView() }
  func updateNSView(_ view: HolderView, context: Context) {
    view.model = model
    view.close = close
    guard view.tool != tool else { return }
    view.tool = tool
    // Reclaim first responder after switching tools so Esc still closes the peek.
    DispatchQueue.main.async { [weak view] in
      if let view, view.model?.peek == .column, let window = view.window,
        window.attachedSheet == nil, window.firstResponder === window { window.makeFirstResponder(view) }
    }
  }

  final class HolderView: NSView {
    weak var model: AppModel?
    var close: (() -> Void)?
    var tool: SideTool?
    private weak var previous: NSResponder?
    private var previousRequest: AppModel.ComposerFocusRequest?

    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func cancelOperation(_ sender: Any?) { close?() }
    override func keyDown(with event: NSEvent) {
      if event.keyCode == 53 { close?() } else { super.keyDown(with: event) }
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard let window, window.attachedSheet == nil, model?.peek == .column else { return }
      previousRequest = model?.composerFocus
      let first = window.firstResponder
      // A field types through the window's shared editor; the field is what to go back to.
      if let editor = first as? NSTextView, editor.isFieldEditor {
        previous = editor.delegate as? NSView
      } else {
        previous = first
      }
      window.makeFirstResponder(self)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
      super.viewWillMove(toWindow: newWindow)
      guard newWindow == nil, let window else { return }
      // Only restore focus if nothing opened by the column already claimed it.
      guard window.firstResponder === window || window.firstResponder === self
        || FocusedRect.of(window).map({ FocusedRect.contains(self, $0) }) == true
      else { return }
      // A pane shortcut can arrive before SwiftUI removes the column. Restoring the
      // editor here would look like a newer click and cancel the requested chat.
      guard window.attachedSheet == nil, previousRequest == model?.composerFocus,
        let back = previous as? NSView, back.window === window, !back.isHiddenOrHasHiddenAncestor,
        (back as? ComposerNSTextView)?.canReceiveInput != false
      else { window.makeFirstResponder(nil); return }
      window.makeFirstResponder(back)
    }
  }
}

private struct SelectedActivityRail: View {
  @Environment(AppModel.self) private var model
  let git: ChromeGitMonitor

  var body: some View {
    // Rail items apply to local repos; device copies of local projects still keep the rail.
    if let thread = model.chromeThread, model.project(for: thread)?.isRemote != true {
      ActivityRail(git: git, thread: thread)
    } else if model.showingCode {
      // No chat to say anything about, but still the way back to one.
      VStack(spacing: 2) {
        if model.codeHidesPanes { ChatRailButton() }
      }
        .padding(.vertical, 7)
        .frame(width: Theme.railWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .modifier(RailSurface())
    } else if !Theme.isGlass {
      Color.clear.frame(width: 8)  // the sheet's margin, where the rail would be
    }
  }
}

private struct ChromeGitWatch: View {
  @Environment(AppModel.self) private var model
  let git: ChromeGitMonitor

  var body: some View {
    let cwd = model.offersInspector ? model.workPlace?.cwd : nil
    Color.clear
      .frame(width: 0, height: 0)
      .accessibilityHidden(true)
      .task(id: cwd) { await git.watch(cwd) }
      .onChange(of: model.switchedCheckout?.revision) {
        if let cwd, model.switchedCheckout?.cwd == cwd { Task { await git.refresh(cwd, force: true) } }
      }
  }
}

private struct SideResizer: View {
  @Binding var width: Double
  /// Max width that keeps the column docked in Code view; exceeding it would collapse this handle mid-drag.
  let widest: CGFloat
  @State private var start: Double?
  @State private var hover = false

  private func clamped(_ asked: CGFloat) -> Double {
    let range = Theme.sidebarWidthRange
    return Double(max(range.lowerBound, min(asked, range.upperBound, widest.rounded(.down))))
  }

  var body: some View {
    Rectangle()
      .fill(hover || start != nil ? Theme.borderStrong : Color.clear)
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
                width = clamped(CGFloat(s) + v.translation.width)
              }
              .onEnded { _ in start = nil }
          )
          .onTapGesture(count: 2) { width = clamped(Theme.sidebarDefaultWidth) }
      }
      .zIndex(1)
  }
}

struct EmptyStateView: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    VStack(spacing: 18) {
      AppIconMark(size: 56)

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
        SetupNotice()
        primaryButton("Add Project…", icon: Image(systemName: "folder.badge.plus").font(.system(size: 12))) {
          ProjectPicker.present(model)
        }
        if model.config.remoteDevicesEnabled {
          secondaryButton("Add Remote Project…", symbol: "server.rack") {
            model.showAddRemoteProject = true
          }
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
            Text(model.displayPlace(project))
              .font(Theme.mono(11)).foregroundStyle(Theme.textMuted)
            Text("No threads in this project yet. Start one with any agent.")
              .font(Theme.ui(12.5))
              .foregroundStyle(Theme.textMuted)
              .padding(.top, 4)
          }
        }

        SetupNotice()
        primaryButton(
          project.map { "New Agent Session in \($0.name)" } ?? "New Agent Session",
          icon: Image(systemName: "plus").font(.system(size: 11.5, weight: .bold))
        ) { model.newThreadProject = project }

        if let project {
          secondaryButton("New chat: pick and switch agents as you go", symbol: "square.and.pencil", spacing: 6) {
            model.openNewChat(in: project)
          }
          if !project.isRemote {
            secondaryButton("Ramble: think out loud, get tasks to approve", symbol: "waveform", spacing: 6) {
              model.newRamble(in: project)
            }
          }
        }

        HStack(spacing: 14) {
          shortcutPill("⌘N", "Agent session")
          shortcutPill("⇧⌘N", "New chat")
          shortcutPill("⌘K", "Search everything")
        }
        .padding(.top, 4)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .themedSurface(.content)
  }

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
