import SwiftUI
import WalrusCore

/// The single full-width window bar (the system title bar/toolbar is hidden).
///
///   [traffic lights · sidebar toggle · Agents|Code] [● title  agent  branch] [ search ⌘K ] [terminal browser tools | bell]
///
/// It holds what opens beside the chat; the chat's code and git are in the `ActivityRail`, and
/// everything else is named in `ToolsButton`.
///
/// The leading segment matches the sidebar's width so the title lines up with the content
/// column. The search field is centered over the content column and shrinks/collapses
/// (TopBarLayout) before the title or agent badge would be squeezed. Empty space drags.
struct TopBar: View {
  @Environment(AppModel.self) private var model
  let git: ChromeGitMonitor
  /// The left column stands beside the content, under this bar's leading segment.
  let sidebarVisible: Bool
  let sidebarWidth: CGFloat
  var fullScreen = false

  private static let button: CGFloat = 28
  private static let spacing: CGFloat = 2
  /// Between the sidebar button and the view switch.
  private static let switchGap: CGFloat = 6
  /// Room the title needs before the project is named beside it.
  private static let projectRoom: CGFloat = 420
  /// Glass themes wrap the trailing actions in a glass capsule with this side padding.
  private static let glassPad: CGFloat = 4

  private var namesProject: Bool { !sidebarVisible || model.showsThreadList || model.columnTool != .chats }
  private var leadingInset: CGFloat { fullScreen ? 8 : Theme.trafficLightsWidth }
  /// The leading segment: the sidebar's width, or just its controls when there is no sidebar.
  private func segmentWidth(labels: Bool) -> CGFloat {
    let controls = leadingInset + Self.button
      + (model.projects.isEmpty ? 0 : Self.switchGap + ViewSwitch.width(labels: labels)) + 8
    return sidebarVisible ? max(sidebarWidth, controls) : controls
  }

  var body: some View {
    GeometryReader { geo in
      // A thread title needs room; plain crumbs ("walrus", New chat, GitHub, Git Graph) need much less.
      let showsThread = model.chromeThread != nil && model.githubProject == nil
        && model.gitGraphProject == nil && !model.showingNewChat
      // When the project switcher is hidden, the search field
      // gives way until the project fits too.
      let minLeading: CGFloat = !showsThread ? 170 : namesProject ? Self.projectRoom : 300
      // The view switch keeps its names while they fit: over the sidebar, in its width; without
      // one, while the title keeps its room.
      let labels = sidebarVisible
        ? segmentWidth(labels: true) <= sidebarWidth
        : layout(geo.size.width, labels: true, minLeading).leadingMaxWidth >= (showsThread ? 300 : 170)
      let layout = layout(geo.size.width, labels: labels, minLeading)
      let collapsedSearch = layout.searchWidth == nil
      ZStack(alignment: .topLeading) {
        HStack(spacing: 0) {
          sidebarSegment(labels: labels)
            .frame(width: segmentWidth(labels: labels), alignment: .leading)
          Color.clear.frame(width: 1)
          leadingCluster(room: layout.leadingMaxWidth)
            .frame(maxWidth: layout.leadingMaxWidth, alignment: .leading)
            .padding(.leading, 12)
          Spacer(minLength: 0)
          trailing(searchCollapsed: collapsedSearch)
            .padding(.horizontal, Theme.isGlass ? Self.glassPad : 0)
            .frame(height: Theme.isGlass ? Theme.topBarHeight - 6 : nil)
            .themedSurface(.controls, in: Capsule())
            .padding(.trailing, Theme.isGlass ? 5 : 8)
        }
        .frame(height: Theme.topBarHeight)

        if let w = layout.searchWidth {
          SearchField()
            .frame(width: w)
            .position(x: layout.searchCenterX, y: Theme.topBarHeight / 2)
        }
      }
    }
    .frame(height: Theme.topBarHeight)
    .background { ChromeDragArea() }
    .themedSurface(.bar)
  }

  /// Lays out the bar with the search field, or with its icon among the actions when it doesn't fit.
  private func layout(_ width: CGFloat, labels: Bool, _ minLeading: CGFloat) -> TopBarLayout {
    func compute(searchCollapsed: Bool) -> TopBarLayout {
      TopBarLayout.compute(
        width: width, contentStart: segmentWidth(labels: labels) + 1 + 12,  // + divider + leading padding
        trailingWidth: trailingWidth(search: searchCollapsed), preferredSearch: 300, minSearch: 170,
        minLeading: minLeading)
    }
    let open = compute(searchCollapsed: false)
    guard open.searchWidth == nil else { return open }
    var collapsed = compute(searchCollapsed: true)
    collapsed.searchWidth = nil
    return collapsed
  }

  /// Trailing cluster width for TopBarLayout (keep in sync with `trailing`).
  private func trailingWidth(search collapsed: Bool) -> CGFloat {
    // terminal, browser, status (when shown), tools (+ search when collapsed).
    // Chat ⇄ Terminal UI lives in each chat pane (ThreadModeSwitch).
    let count: CGFloat = (collapsed ? 4 : 3) + (showsStatusButton ? 1 : 0)
    // + hairline separator and the notifications bell.
    let glassExtra: CGFloat = Theme.isGlass ? 2 * Self.glassPad - 3 : 0
    return count * Self.button + (count - 1) * Self.spacing + 8 + 8 + Self.button + 9 + glassExtra
  }

  // MARK: Leading segment (over the sidebar)

  /// Puts the view switch on the sidebar's centre line, over its tabs. Where the traffic lights
  /// and sidebar button reach that far, or there is no sidebar, it stays just after the button.
  private func switchLead(labels: Bool) -> CGFloat {
    guard sidebarVisible else { return Self.switchGap }
    // The glass sidebar is inset unevenly, which moves its centre.
    let center = sidebarWidth / 2 + (Theme.isGlass ? (Theme.floatingInset - 2) / 2 : 0)
    let start = (center - ViewSwitch.width(labels: labels) / 2).rounded()
    return max(Self.switchGap, start - leadingInset - Self.button)
  }

  private func sidebarSegment(labels: Bool) -> some View {
    HStack(spacing: 0) {
      Color.clear.frame(width: leadingInset)
      ChromeIconButton(
        symbol: "sidebar.left", help: model.columnShown ? "Collapse sidebar (⌃⌘S)" : "Expand sidebar (⌃⌘S)",
        size: Self.button, iconSize: 13.5
      ) {
        withAnimation(Theme.snappy) { model.toggleColumn() }
      }
      .accessibilityLabel(model.columnShown ? "Collapse sidebar" : "Expand sidebar")
      .keyboardShortcut("s", modifiers: [.command, .control])
      if !model.projects.isEmpty { ViewSwitch(labels: labels).padding(.leading, switchLead(labels: labels)) }
    }
  }

  // MARK: Leading cluster (what you're looking at)

  @ViewBuilder private func leadingCluster(room: CGFloat) -> some View {
    if let pid = model.githubProject, let p = model.projects.first(where: { $0.id == pid }) {
      crumb(p.name, detail: "GitHub issues & pull requests", symbol: "tray.full")
    } else if let pid = model.gitGraphProject, let p = model.projects.first(where: { $0.id == pid }) {
      crumb(
        p.name, detail: model.graphShowsCode ? "Code map" : "Git branch graph",
        symbol: model.graphShowsCode ? "map" : "point.topleft.down.to.point.bottomright.curvepath")
    } else if let p = model.newChatProject.flatMap({ id in model.projects.first { $0.id == id } })
      ?? (model.config.unifiedByDefault && model.workspace.root == nil && !model.codeHidesPanes ? model.newThreadTarget : nil)
    {
      crumb(p.name, detail: p.isRemote ? "New chat on \(model.deviceName(p))" : "New chat", symbol: "square.and.pencil")
    } else if let t = model.chromeThread {
      // Only the sidebar's Project tab names the active project. A dragged sidebar has a
      // fractional width, which can leave the room a rounding error short.
      let project = room >= Self.projectRoom - 1 && namesProject ? model.activeProject : nil
      HStack(spacing: 8) {
        if let p = project {
          ProjectCrumb(project: p)
          Text("/").font(Theme.ui(12)).foregroundStyle(Theme.textFaint)
        }
        ThreadTitleCluster(
          thread: t, session: model.existingSession(t.id), branch: git.summary(in: model.workPlace?.cwd)?.branch,
          room: room - (project != nil ? 120 : 0))
      }
    } else if let p = model.activeProject {
      HStack(spacing: 8) {
        ProjectCrumb(project: p)
        Text(model.displayPlace(p))
          .font(Theme.mono(11)).foregroundStyle(Theme.textMuted).lineLimit(1).truncationMode(.head)
      }
    } else {
      crumb("walrus", detail: model.projects.isEmpty ? nil : "\(model.projects.count) projects", symbol: nil)
    }
  }

  private func crumb(_ title: String, detail: String?, symbol: String?) -> some View {
    HStack(spacing: 7) {
      if let symbol {
        Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(Theme.textMuted)
      }
      Text(title).font(Theme.ui(12.5, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
      if let detail {
        Text(detail).font(Theme.ui(12)).foregroundStyle(Theme.textMuted).lineLimit(1)
      }
    }
  }

  // MARK: Trailing actions

  /// Settings › Status can hide the button (master switch off, or just the button).
  private var showsStatusButton: Bool { model.config.status.enabled && model.config.status.showButton }

  /// Status: opens the popover; shows a spinner while a run is going and, unless turned off, a
  /// count of threads with something open. Stays enabled for a project that turned Status off
  /// so its popover can say so and turn it back on.
  @ViewBuilder private var statusButton: some View {
    let project = model.newThreadTarget
    let on = project.map { model.isStatusOn(for: $0) } ?? false
    let open = on && model.config.status.showBadge ? (project.map(model.statusOpenCount) ?? 0) : 0
    ChromeIconButton(
      symbol: StatusFeature.symbol,
      help: on || project == nil
        ? "\(StatusFeature.name): what's left to do in this project (⇧⌘U)"
        : "\(StatusFeature.name): turned off for this project",
      active: model.showStatus, badge: open > 0 ? "\(min(open, 99))" : "", badgeColor: Theme.amber,
      size: Self.button, iconSize: 13.5,
      busy: project.map { model.isStatusRunning($0.id) } ?? false
    ) {
      if model.showStatus {
        model.showStatus = false
      } else {
        model.openStatus()
      }
    }
    .disabled(project == nil)
    .modifier(StatusPopover(model: model))
  }

  private func trailing(searchCollapsed: Bool) -> some View {
    HStack(spacing: Self.spacing) {
      if searchCollapsed {
        ChromeIconButton(symbol: "magnifyingglass", help: "Search (⌘K)", size: Self.button, iconSize: 13.5) { model.togglePalette(.all) }
      }
      // ⌘T (`newTerminal`): a terminal of the chat's own, split beside it, that stays with that
      // chat. One of its terminals on screen but not focused gets focus first; once focused,
      // each press adds another. Without a chat, a project terminal beside the active pane.
      let owner = model.companionOwner
      let hasTerminal = owner.map(model.hasVisibleTerminal) ?? false
      let focusesTerminal = owner.flatMap(model.unfocusedTerminal) != nil
      ChromeIconButton(
        symbol: "terminal",
        help: owner == nil
          ? "New project terminal beside this pane (⌘T)"
          : focusesTerminal
            ? "Focus this chat's terminal (⌘T)"
            : hasTerminal
              ? "Open another terminal beside this chat (⌘T)"
              : "Open a terminal beside this chat (⌘T)",
        active: hasTerminal, size: Self.button, iconSize: 13.5
      ) { model.newTerminal() }
      // No new terminal in a chat's folder that is missing or on its way out.
      .disabled(model.activeProjectID == nil || (!focusesTerminal && owner.map(model.canOpenTerminal) == false))
      let browserThread = model.browserThread
      ChromeIconButton(
        symbol: "globe", help: "Browser (⇧⌘O): a page you and this thread's agent share",
        active: browserThread.map(model.isBrowserShown) ?? false, size: Self.button, iconSize: 13.5
      ) { model.toggleBrowser() }
      .disabled(browserThread == nil)
      if showsStatusButton { statusButton }
      ToolsButton()

      Rectangle().fill(Theme.border).frame(width: 1, height: 16).padding(.horizontal, 4)
        // With the button hidden, ⌘K still opens Status: anchor its popover here instead.
        .background {
          if model.statusFeatureOn && !showsStatusButton { Color.clear.modifier(StatusPopover(model: model)) }
        }
      NotificationBell()
    }
  }
}

/// Agents or Code: the two things the window can be, always named and in one place. Code keeps
/// one chat beside it; Agents is the split as it was left.
struct ViewSwitch: View {
  @Environment(AppModel.self) private var model
  let labels: Bool

  /// Fixed, because the top bar's layout is worked out from it. Names stand without their
  /// symbols so they fit over a sidebar of the default width.
  static func width(labels: Bool) -> CGFloat { labels ? 130 : 66 }

  var body: some View {
    let code = model.showingCode
    let offered = model.offersCode
    let unsaved = !code && model.markdownDock?.hasUnsaved == true
    HStack(spacing: 0) {
      side("Agents", symbol: "bubble.left.and.bubble.right", on: model.showingWorkspace && !code, help: "Your agents (⇧⌘M)") {
        model.leaveBoards()
        model.hideMarkdownPanel()
      }
      side("Code", symbol: "curlybraces", on: code, dot: unsaved,
           help: !offered ? "Code works in projects on this Mac" : unsaved ? "Code: unsaved changes (⇧⌘M)" : "Code, with one chat beside it (⇧⌘M)") { model.showCode() }
        .disabled(!offered)
        .opacity(offered ? 1 : 0.5)
    }
    .padding(2)
    .frame(width: Self.width(labels: labels), height: 26)
    .outlined(Theme.raised, radius: Theme.radius)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("View")
  }

  private func side(
    _ title: String, symbol: String, on: Bool, dot: Bool = false, help: String, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 5) {
        if labels {
          Text(title).font(Theme.ui(11.5, on ? .semibold : .medium)).fixedSize()
        } else {
          Image(systemName: symbol).font(.system(size: 10.5, weight: .medium))
        }
        if dot { Circle().fill(Theme.amber).frame(width: 5, height: 5) }
      }
      .foregroundStyle(on ? Theme.text : Theme.textMuted)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(on ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help)
    .accessibilityLabel(dot ? "\(title), unsaved changes" : title)
    .accessibilityAddTraits(on ? .isSelected : [])
  }
}

/// The Status popover for the current project, attached to whatever anchors it in the top bar.
private struct StatusPopover: ViewModifier {
  let model: AppModel

  func body(content: Content) -> some View {
    content.popover(
      isPresented: Binding(get: { model.showStatus }, set: { model.showStatus = $0 }), arrowEdge: .bottom
    ) {
      if let project = model.newThreadTarget {
        StatusView(project: project, onOpenThread: { model.showStatus = false })
          .environment(model)
      }
    }
  }
}

/// Status dot + thread title + agent badge + branch. The title always keeps at least
/// ~100pt and truncates; the agent badge never shrinks. Lower-value details drop out as
/// `room` shrinks: first the model name, then the branch chip (also in the status bar).
struct ThreadTitleCluster: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo
  let session: ThreadSession?
  var branch: String?
  @State private var switching = false
  let room: CGFloat

  var body: some View {
    let showModel = room >= 470
    let place = model.workPlace
    let branchName = room >= 430 ? (branch ?? (place?.cwd == thread.cwd ? thread.branch : nil)) : nil
    HStack(spacing: 8) {
      StatusDot(status: session?.status ?? .idle)
      Text(thread.title)
        .font(Theme.ui(12.5, .semibold))
        .foregroundStyle(Theme.text)
        .lineLimit(1).truncationMode(.tail)
        .frame(minWidth: 60, alignment: .leading)
        .layoutPriority(1)
        .help(thread.title)
      if let page = model.browsers.page(thread: thread.id) {
        ShowBrowserButton(page: page)
      }
      agentBadge(showModel: showModel)
        .fixedSize()
        .layoutPriority(3)
      // Kept in a narrow bar, shortened: nothing else by the title says the chat isn't on this Mac.
      if thread.isRemote { DeviceBadge(thread: thread, limit: room >= 430 ? 22 : 12).layoutPriority(2) }
      if thread.isRemote {
        // Its branch is on the device, where nothing here can switch it.
        if room >= 430, let b = thread.branch {
          ChromeChip(text: Self.middleTruncate(b, 22), symbol: "arrow.triangle.branch", mono: true, color: Theme.textDim)
            .fixedSize()
            .help("Branch \(b) · \(model.displayPlace(thread))")
        }
      } else if let b = branchName, let place {
        Button { switching = true } label: {
          ChromeChip(
            text: Self.middleTruncate(b, 22),
            symbol: place.cwd == model.activeProject?.path ? "arrow.triangle.branch" : "square.stack.3d.up",
            mono: true, color: Theme.textDim)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .layoutPriority(2)
        .help("Switch checkout or branch · \(place.cwd)")
        .popover(isPresented: $switching) { CheckoutSwitcher(cwd: place.cwd) }
      }
    }
  }

  static func middleTruncate(_ s: String, _ max: Int) -> String {
    guard s.count > max, max > 3 else { return s }
    let head = (max - 1) / 2, tail = max - 1 - head
    return String(s.prefix(head)) + "…" + String(s.suffix(tail))
  }

  private func agentBadge(showModel: Bool) -> some View {
    let name = model.agentName(thread.agent)
    let modelName = session.flatMap { s in
      s.currentModel.map { m in s.models.first { $0.id == m }?.name ?? m }
    }
    return HStack(spacing: 5) {
      AgentLogo(agent: thread.agent, size: 10)
      Text(name).font(Theme.ui(11.5, .medium)).foregroundStyle(Theme.text)
      if showModel, let modelName {
        Text(modelName).font(Theme.mono(10.5)).foregroundStyle(Theme.textMuted).lineLimit(1)
      }
    }
    .padding(.horizontal, 6).frame(height: 20)
    .outlined(Theme.raised)
  }
}

/// Active project name with its accent dot (top bar breadcrumb).
struct ProjectCrumb: View {
  @Environment(AppModel.self) private var model
  let project: Project

  var body: some View {
    HStack(spacing: 6) {
      Circle().fill(Theme.projectColor(project)).frame(width: 7, height: 7)
      Text(project.name)
        .font(Theme.ui(12.5, .medium))
        .foregroundStyle(Theme.textDim)
        .lineLimit(1).truncationMode(.middle)
        .frame(maxWidth: 110, alignment: .leading)
        .fixedSize()  // a short name takes only its own width
    }
    .help("\(project.name) · \(model.displayPlace(project)) — ⇧⌘] next project")
  }
}

/// Faux search field: opens the command palette (threads, messages, files, commands).
struct SearchField: View {
  @Environment(AppModel.self) private var model
  @State private var hover = false

  var body: some View {
    Button { model.showPalette = true } label: {
      HStack(spacing: 7) {
        Image(systemName: "magnifyingglass")
          .font(.system(size: 11))
          .foregroundStyle(Theme.textMuted)
        ViewThatFits(in: .horizontal) {
          Text("Search chats, messages, files").fixedSize()
          Text("Search chats, messages").fixedSize()
          Text("Search")
        }
        .font(Theme.ui(11.5))
        .foregroundStyle(hover ? Theme.textDim : Theme.textMuted)
        .lineLimit(1)
        Spacer(minLength: 4)
        KeyHint("⌘K")
      }
      .padding(.leading, 8).padding(.trailing, 4)
      .frame(height: 26)
      .themedSurface(
        Theme.isGlass ? .controls : .field, in: RoundedRectangle(cornerRadius: Theme.radius), interactive: true
      )
      .overlay(
        RoundedRectangle(cornerRadius: Theme.radius)
          .stroke(hover ? Theme.borderStrong : (Theme.isGlass ? .clear : Theme.border), lineWidth: 1)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help("Command palette (⌘K)")
  }
}
