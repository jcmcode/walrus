import AppKit
import SwiftUI
import WalrusCore

/// A project's open issues and pull requests (from the poller), with an item detail pane and
/// "Assign to Agent…". Shown in the detail area while `model.githubProject` is set.
struct GitHubView: View {
  @Environment(AppModel.self) private var model
  let project: Project
  /// Snapshot/preview overrides (the real view reads the model's feed).
  var feedOverride: GitHubFeed?
  @State private var kind: GitHubItem.Kind = .issue
  @State private var query = ""
  @State private var selectedID: String?
  @FocusState private var listFocused: Bool

  init(
    project: Project, feedOverride: GitHubFeed? = nil, kind: GitHubItem.Kind = .issue,
    selectedID: String? = nil, query: String = ""
  ) {
    self.project = project
    self.feedOverride = feedOverride
    _kind = State(initialValue: kind)
    _selectedID = State(initialValue: selectedID)
    _query = State(initialValue: query)
  }

  private var feed: GitHubFeed? { feedOverride ?? model.githubFeeds[project.id] }
  private var loading: Bool { model.githubLoading.contains(project.id) }

  private var kindItems: [GitHubItem] {
    guard let feed else { return [] }
    return kind == .issue ? feed.issues : feed.pullRequests
  }

  private var visibleItems: [GitHubItem] {
    let q = query.trimmingCharacters(in: .whitespaces).lowercased()
    guard !q.isEmpty else { return kindItems }
    let num = q.hasPrefix("#") ? String(q.dropFirst()) : q
    return kindItems.filter { item in
      item.title.lowercased().contains(q) || "\(item.number)" == num
        || "\(item.number)".hasPrefix(num) && Int(num) != nil
        || item.author.lowercased().contains(q)
        || item.labels.contains { $0.lowercased().contains(q) }
        || (item.headBranch ?? "").lowercased().contains(q)
    }
  }

  private var selectedItem: GitHubItem? {
    let items = visibleItems
    return items.first { $0.id == selectedID } ?? items.first
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      Hairline()
      // With nothing loaded the message takes the whole screen instead (see `content`).
      if let error = feed?.error, hasLoaded, feed?.hasNoGitHubRemote != true {
        GitHubErrorBanner(message: error) { model.refreshGitHub(project) }
        Hairline()
      }
      content
    }
    .background { assignShortcut }
    .themedSurface(.content)
    .navigationTitle("\(project.name) — GitHub")
    // Palette "jump to #N": appearing fresh (other project) or already showing this one.
    .onAppear { consumeFocusItem() }
    .onChange(of: model.githubFocusItem) { _, _ in consumeFocusItem() }
    .onKeyPress(.escape) {
      if !query.isEmpty {
        query = ""
      } else {
        model.closeGitHub()
      }
      return .handled
    }
  }

  /// ⌘↩ for the detail's Assign button. It can't sit on that button: the detail is rebuilt for
  /// each item, and SwiftUI kept firing the first one's shortcut, assigning the wrong item.
  private var assignShortcut: some View {
    Button("") { if let item = selectedItem { model.assign(item, in: project) } }
      .keyboardShortcut(.return, modifiers: .command)
      // Not under the palette, whose ⌘↩ opens a split, nor for a list that isn't on screen.
      .disabled(selectedItem == nil || !showsList || model.showPalette)
      .buttonStyle(.plain)
      .opacity(0)
      .accessibilityHidden(true)
  }

  /// There is a list to show, if only the one from before a failed refresh.
  private var hasLoaded: Bool { feed?.fetchedAt != nil || !(feed?.items.isEmpty ?? true) }
  /// `content` shows the list, not a message in its place (which can still hold old items).
  private var showsList: Bool { hasLoaded && feed?.hasNoGitHubRemote != true }

  /// Select the item the model asked to focus (switching tab, clearing the filter), then clear it.
  private func consumeFocusItem() {
    guard feedOverride == nil, model.githubProject == project.id,
      let id = model.githubFocusItem
    else { return }
    model.githubFocusItem = nil
    kind = id.hasPrefix(GitHubItem.Kind.pullRequest.rawValue + "#") ? .pullRequest : .issue
    query = ""
    selectedID = id
    listFocused = true
  }

  // MARK: Header

  private var header: some View {
    HStack(spacing: 8) {
      Text(project.name)
        .font(Theme.ui(13, .semibold)).foregroundStyle(Theme.text)
        .lineLimit(1).truncationMode(.middle)
        .padding(.trailing, 4)
        .layoutPriority(1)
      HStack(spacing: 0) {
        GitScreenTab(title: "Issues", count: showsList ? feed?.issues.count : nil, active: kind == .issue) {
          kind = .issue
        }
        GitScreenTab(
          title: "Pull requests", count: showsList ? feed?.pullRequests.count : nil, active: kind == .pullRequest
        ) { kind = .pullRequest }
      }
      .layoutPriority(2)
      Spacer(minLength: 4).layoutPriority(-1)
      if showsList {
        // The time is the first thing to go when the window is narrow; Refresh repeats it.
        ViewThatFits(in: .horizontal) {
          UpdatedLabel(date: feed?.fetchedAt)
          Color.clear.frame(width: 0, height: 0)
        }
        .layoutPriority(-1)
        GitFilterField(
          placeholder: "Filter", text: $query, onMove: { move($0, visibleItems) },
          onSubmit: { listFocused = true })
          .help("Filter by title, number, label, author or branch")
      }
      if showsList, kind == .issue {
        // The words go before the filter does when the window is narrow.
        ViewThatFits(in: .horizontal) {
          GitScreenButton(title: "New Issue", symbol: "plus") { model.newIssue(in: project) }
          ChromeIconButton(symbol: "plus", help: "New Issue") { model.newIssue(in: project) }
            .accessibilityLabel("New Issue")
        }
      }
      HStack(spacing: 2) {
        ChromeIconButton(symbol: "arrow.clockwise", help: refreshHelp, busy: loading) {
          model.refreshGitHub(project)
        }
        .disabled(loading)
        .accessibilityLabel(loading ? "Refreshing" : "Refresh")
        ChromeIconButton(symbol: "xmark", help: "Close (Esc)", iconSize: 11.5) { model.closeGitHub() }
          .accessibilityLabel("Close GitHub")
      }
    }
    .padding(.leading, 16).padding(.trailing, 8)
    .frame(height: 42)
  }

  private var refreshHelp: String {
    if loading { return "Refreshing…" }
    return feed?.fetchedAt.map { "Refresh (updated \(UpdatedLabel.ago($0, now: .now)))" } ?? "Refresh"
  }

  // MARK: Content

  @ViewBuilder
  private var content: some View {
    if feed?.hasNoGitHubRemote == true {
      GitScreenMessage(
        symbol: "point.3.connected.trianglepath.dotted", title: "Not on GitHub",
        message: feed?.error ?? "")
    } else if !hasLoaded {
      if loading {
        GitScreenMessage(symbol: nil, title: "Loading issues and pull requests…")
      } else if let feed, let error = feed.error {
        failure(error, kind: feed.errorKind)
      } else if !model.githubPollingEnabled {
        GitScreenMessage(
          symbol: "pause.circle", title: "GitHub updates are off",
          message: "Load the list once, or keep it up to date in the background."
        ) {
          HStack(spacing: 8) {
            GitScreenButton(title: "Load Now", prominent: true) { model.refreshGitHub(project) }
            GitScreenButton(title: "Turn On Updates") {
              model.config.githubPolling = true
              model.saveConfig()
            }
          }
        }
      } else {
        GitScreenMessage(symbol: nil, title: "Waiting for GitHub…")
      }
    } else if kindItems.isEmpty {
      GitScreenMessage(
        symbol: kind == .issue ? "smallcircle.filled.circle" : "arrow.triangle.pull",
        title: kind == .issue ? "No open issues" : "No open pull requests"
      ) {
        if kind == .issue { GitScreenButton(title: "New Issue", symbol: "plus") { model.newIssue(in: project) } }
      }
        // It replaces the list, so it takes over the keyboard too: Esc has to keep working.
        .focusable().focusEffectDisabled().focused($listFocused)
        // A turn later: the list still holds this focus value while it is being replaced.
        .onAppear { DispatchQueue.main.async { listFocused = true } }
    } else {
      HSplitView {
        list
          .frame(minWidth: 230, idealWidth: 360, maxWidth: 480)
        Group {
          if let item = selectedItem {
            ScrollView { GitHubItemDetailContent(project: project, item: item) }
              .id(item.id)
          } else {
            Color.clear
          }
        }
        .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
      }
    }
  }

  /// The first load failed: say what is wrong and give the command that fixes it.
  private func failure(_ error: String, kind: GitHubError.Kind?) -> some View {
    let title =
      switch kind {
      case .notAuthed: "Sign in to GitHub"
      case .ghMissing: "GitHub CLI isn't installed"
      case .offline: "Can't reach GitHub"
      case .timedOut: "GitHub took too long to answer"
      default: "Couldn't load from GitHub"
      }
    let command: String? =
      switch kind {
      case .notAuthed: "gh auth login"
      case .ghMissing: "brew install gh"
      default: nil
      }
    return GitScreenMessage(symbol: "exclamationmark.triangle", title: title, message: error) {
      HStack(spacing: 8) {
        GitScreenButton(title: "Try Again", symbol: "arrow.clockwise") { model.refreshGitHub(project) }
        if let command {
          GitScreenButton(title: "Copy Command", symbol: "doc.on.doc") { NSPasteboard.copyText(command) }
            .help("Copy “\(command)”")
        }
      }
    }
  }

  private var list: some View {
    let items = visibleItems
    let sel = selectedItem?.id
    return ScrollViewReader { proxy in
      ScrollView {
        // Eager: rows vary in height (one- or two-line titles, labels), the shape that keeps a
        // lazy stack re-laying out at the viewport edge, and a feed holds at most 100 per kind.
        VStack(spacing: 2) {
          ForEach(items) { item in
            GitHubItemRow(
              project: project, item: item, selected: item.id == sel,
              linked: model.thread(linkedTo: item, in: project)
            )
            .id(item.id)
            .contentShape(Rectangle())
            .onTapGesture {
              selectedID = item.id
              listFocused = true
            }
            .accessibilityAction { selectedID = item.id }
            .contextMenu { itemMenu(item) }
          }
        }
        .padding(8)
        if items.isEmpty {
          VStack(spacing: 12) {
            Text("Nothing matches “\(query)”")
              .font(Theme.ui(13, .medium)).foregroundStyle(Theme.textDim)
              .multilineTextAlignment(.center)
            GitScreenButton(title: "Clear Filter") {
              query = ""
              listFocused = true
            }
          }
          .frame(maxWidth: .infinity)
          .padding(.horizontal, 20).padding(.top, 56)
        }
      }
      .focusable()
      .focusEffectDisabled()
      .focused($listFocused)
      .onAppear { if let sel { proxy.scrollTo(sel) } }
      .onChange(of: selectedID) { _, id in if let id { proxy.scrollTo(id) } }
      .onKeyPress(.downArrow) { move(1, items) ? .handled : .ignored }
      .onKeyPress(.upArrow) { move(-1, items) ? .handled : .ignored }
      .onKeyPress(.return) {
        if let item = selectedItem { model.assign(item, in: project) }
        return .handled
      }
    }
  }

  /// The list scrolls to the new selection by itself (`onChange` of `selectedID`).
  @discardableResult
  private func move(_ d: Int, _ items: [GitHubItem]) -> Bool {
    guard !items.isEmpty else { return false }
    let cur = items.firstIndex { $0.id == selectedItem?.id } ?? 0
    selectedID = items[min(max(cur + d, 0), items.count - 1)].id
    return true
  }

  @ViewBuilder
  private func itemMenu(_ item: GitHubItem) -> some View {
    Button("Assign to Agent…") { model.assign(item, in: project) }
    ForEach(model.availableAgents) { a in
      Button("Assign to \(a.name)") { model.assign(item, in: project, agent: a.id) }
    }
    if let t = model.thread(linkedTo: item, in: project) {
      Divider()
      Button("Open Chat “\(t.title)”") { model.select(t.id) }
    }
    Divider()
    if item.kind == .issue { Button("Edit Issue…") { model.edit(item, in: project) } }
    Button("Open on GitHub") { GitHubLinks.open(item.url) }
    Button("Copy Link") { NSPasteboard.copyText(item.url) }
    if let b = item.headBranch { Button("Copy Branch Name") { NSPasteboard.copyText(b) } }
  }
}

// MARK: - Row

struct GitHubItemRow: View {
  @Environment(AppModel.self) private var model
  let project: Project
  let item: GitHubItem
  var selected = false
  var linked: ThreadInfo?
  @State private var hover = false

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Theme.radius)
    HStack(alignment: .top, spacing: 8) {
      GitHubKindIcon(item: item).frame(height: 17)
      VStack(alignment: .leading, spacing: 4) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(item.title)
            .font(Theme.ui(13, .medium))
            .foregroundStyle(Theme.text)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 0)
          Text(CompactAge.text(since: item.updatedAt))
            .font(Theme.ui(11)).monospacedDigit().foregroundStyle(Theme.textMuted)
            .lineLimit(1).fixedSize()
            .accessibilityLabel("updated \(item.updatedAt.formatted(.relative(presentation: .named)))")
        }
        HStack(spacing: 8) {
          Text(verbatim: "#\(item.number)" + (item.author.isEmpty ? "" : " · \(item.author)") + (item.isDraft ? " · draft" : ""))
            .lineLimit(1)
          if item.commentCount > 0 {
            HStack(spacing: 3) {
              Image(systemName: "bubble.left").font(.system(size: 10))
              Text("\(item.commentCount)").monospacedDigit()
            }
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(GitHubItemDetailContent.comments(item.commentCount))
          }
          Spacer(minLength: 0)
          if let t = linked { linkedChat(t) }
        }
        .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
        if item.kind == .pullRequest { GitHubPRStatus(item: item) }
        if !item.labels.isEmpty {
          HStack(spacing: 10) {
            ForEach(item.labels.prefix(3), id: \.self) { GitHubLabelChip(name: $0, hex: item.labelColors[$0]) }
            if item.labels.count > 3 {
              Text("+\(item.labels.count - 3)")
                .font(Theme.ui(11)).foregroundStyle(Theme.textMuted).fixedSize()
                .help(item.labels.dropFirst(3).joined(separator: ", "))
            }
          }
        }
      }
    }
    .padding(.leading, 8).padding(.trailing, 10).padding(.vertical, 8)
    .background(selected ? Theme.selected : hover ? Theme.raised.opacity(0.6) : .clear, in: shape)
    .onHover { hover = $0 }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    .accessibilityActions { if let t = linked { Button("Open Chat") { model.select(t.id) } } }
  }

  private func linkedChat(_ t: ThreadInfo) -> some View {
    let name = model.config.agent(t.agent)?.name ?? t.agent
    return Button { model.select(t.id) } label: {
      HStack(spacing: 4) {
        AgentLogo(agent: t.agent, size: 11)
        Text(name).font(Theme.ui(11, .medium)).foregroundStyle(Theme.textDim)
      }
      .lineLimit(1).fixedSize()
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("\(name) is working on this. Open the chat.")
    .accessibilityLabel("Open \(name)'s chat about this")
  }
}

/// Checks and review in words: two bare glyphs side by side needed a key to read.
struct GitHubPRStatus: View {
  let item: GitHubItem

  var body: some View {
    let ci = item.ci.flatMap { $0 == .none ? nil : $0 }
    let review = item.reviewDecision.flatMap { $0.isEmpty ? nil : $0 }
    if ci != nil || review != nil {
      ChipFlowLayout(spacing: 10, lineSpacing: 3) {
        if let ci {
          HStack(spacing: 5) {
            GitHubCIDot(ci: ci)
            Text(GitHubCIDot.label(ci)).foregroundStyle(ci == .failing ? Theme.red : Theme.textDim)
          }
        }
        if let review {
          HStack(spacing: 4) {
            GitHubReviewGlyph(decision: review)
            Text(GitHubReviewGlyph.label(review))
              .foregroundStyle(review == "CHANGES_REQUESTED" ? Theme.red : Theme.textDim)
          }
        }
      }
      .font(Theme.ui(11))
      .lineLimit(1)
    }
  }
}

// MARK: - Detail

/// Detail body; the view wraps it in a scroll view, the snapshot harness renders it bare.
struct GitHubItemDetailContent: View {
  @Environment(AppModel.self) private var model
  let project: Project
  let item: GitHubItem
  @State private var checksShown = false

  var body: some View {
    let linked = model.thread(linkedTo: item, in: project)
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 6) {
        GitHubStateLine(item: item)
        Text(item.title)
          .font(Theme.ui(18, .semibold))
          .foregroundStyle(Theme.text)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
        Text(meta)
          .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
          .fixedSize(horizontal: false, vertical: true)
      }
      actions(linked: linked)
      facts(linked: linked)
      Hairline()
      let body = item.body.trimmingCharacters(in: .whitespacesAndNewlines)
      if body.isEmpty {
        Text("No description").font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
      } else {
        MarkdownView(text: body)
          .environment(\.chatFontSize, CGFloat(model.config.chatFontSize))
          .textSelection(.enabled)
      }
    }
    .padding(.horizontal, 22).padding(.vertical, 18)
    .frame(maxWidth: 820, alignment: .leading)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var meta: String {
    func ago(_ d: Date) -> String { d.formatted(.relative(presentation: .named)) }
    var parts = [
      (item.author.isEmpty ? "Opened " : "\(item.author) opened ") + ago(item.createdAt),
      "updated \(ago(item.updatedAt))",
    ]
    if item.commentCount > 0 { parts.append(Self.comments(item.commentCount)) }
    return parts.joined(separator: " · ")
  }

  static func comments(_ n: Int) -> String { "\(n) comment\(n == 1 ? "" : "s")" }

  // MARK: Actions

  /// Putting an agent on it is what the screen is for. Once one is, its chat comes first.
  private func actions(linked: ThreadInfo?) -> some View {
    ChipFlowLayout(spacing: 8, lineSpacing: 8) {
      if let t = linked {
        GitScreenButton(title: "Open Chat", symbol: "bubble.left", prominent: true) { model.select(t.id) }
      }
      HStack(spacing: 1) {
        assignButton(again: linked != nil)
        agentMenu(prominent: linked == nil)
      }
      if item.kind == .issue {
        GitScreenButton(title: "Edit…", symbol: "pencil") { model.edit(item, in: project) }
          .help("Edit the title, description, labels and assignees")
      }
      GitScreenButton(title: "Open on GitHub") { GitHubLinks.open(item.url) }
        .disabled(URL(string: item.url) == nil || item.url.isEmpty)
    }
  }

  private func assignButton(again: Bool) -> some View {
    GitScreenButton(
      title: again ? "Assign Again…" : "Assign to Agent…", symbol: again ? nil : "sparkles", prominent: !again,
      key: again ? nil : "⌘↩", corners: .leading
    ) { model.assign(item, in: project) }
    .help("Pick an agent and edit its first message (⌘↩)")
  }

  private func agentMenu(prominent: Bool) -> some View {
    Menu {
      ForEach(model.availableAgents) { a in
        Button("Assign to \(a.name)") { model.assign(item, in: project, agent: a.id) }
      }
    } label: {
      GitScreenButton.face(prominent: prominent, corners: .trailing) {
        Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
      }
    }
    .menuStyle(.button).buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("Assign to a specific agent")
    .accessibilityLabel("Assign to a specific agent")
  }

  // MARK: Facts

  @ViewBuilder
  private func facts(linked: ThreadInfo?) -> some View {
    let ci = item.ci.flatMap { $0 == .none ? nil : $0 }
    let review = item.reviewDecision.flatMap { $0.isEmpty ? nil : $0 }
    if linked != nil || item.headBranch != nil || ci != nil || review != nil || !item.labels.isEmpty
      || !item.assignees.isEmpty
    {
      VStack(alignment: .leading, spacing: 9) {
        if let t = linked {
          fact("Agent") {
            HStack(spacing: 6) {
              AgentLogo(agent: t.agent, size: 12)
              Text("\(model.config.agent(t.agent)?.name ?? t.agent) in “\(t.title)”")
                .lineLimit(1)
              StatusDot(status: model.status(of: t))
            }
          }
        }
        if let head = item.headBranch {
          fact("Branch") {
            ChipFlowLayout(spacing: 6, lineSpacing: 3) {
              Text(head)
              if let base = item.baseBranch {
                HStack(spacing: 6) {
                  Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(Theme.textMuted)
                    .accessibilityLabel("into")
                  Text(base)
                }
              }
            }
            .font(Theme.mono(11.5))
            .lineLimit(1).truncationMode(.middle)
            .help(item.baseBranch.map { "\(head) into \($0)" } ?? head)
          }
        }
        if let ci { fact("Checks") { checks(ci) } }
        if let review {
          fact("Review") {
            HStack(spacing: 5) {
              GitHubReviewGlyph(decision: review)
              Text(GitHubReviewGlyph.label(review))
            }
          }
        }
        if !item.labels.isEmpty {
          fact("Labels") {
            ChipFlowLayout(spacing: 12) {
              ForEach(item.labels, id: \.self) { GitHubLabelChip(name: $0, hex: item.labelColors[$0]) }
            }
          }
        }
        if !item.assignees.isEmpty {
          fact("Assigned") {
            Text(item.assignees.joined(separator: ", ")).fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .font(Theme.ui(12)).foregroundStyle(Theme.textDim)
    }
  }

  private func fact(_ name: String, @ViewBuilder _ value: () -> some View) -> some View {
    // Same first-line height on both sides: a baseline would shift with each value's icon.
    HStack(alignment: .top, spacing: 0) {
      Text(name).foregroundStyle(Theme.textMuted).frame(width: 72, height: 16, alignment: .leading)
      value().frame(minHeight: 16)
      Spacer(minLength: 0)
    }
  }

  private func checks(_ ci: PullRequest.CI) -> some View {
    // The list of checks is fetched when this is clicked, not with the feed.
    Button {
      checksShown.toggle()
    } label: {
      HStack(spacing: 5) {
        GitHubCIDot(ci: ci)
        Text(GitHubCIDot.short(ci)).foregroundStyle(ci == .failing ? Theme.red : Theme.textDim)
        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.textMuted)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("Show this pull request's checks")
    .accessibilityLabel("\(GitHubCIDot.label(ci)), show checks")
    .popover(isPresented: $checksShown, arrowEdge: .bottom) {
      PRChecksPopover(
        repo: project.path, number: item.number, title: item.title,
        thread: model.thread(linkedTo: item, in: project)?.id
      )
      .id(item.number)
    }
  }
}

// MARK: - Small pieces

extension GitHubFeed {
  /// The project has no GitHub remote: shown as a quiet empty state, not an error.
  var hasNoGitHubRemote: Bool { errorKind == .notGitHubRepo }
}

enum GitHubLinks {
  @MainActor static func open(_ url: String) {
    if let u = URL(string: url), !url.isEmpty { NSWorkspace.shared.open(u) }
  }
}

struct GitHubKindIcon: View {
  let item: GitHubItem

  var body: some View {
    Image(systemName: Self.symbol(item))
      .font(.system(size: 12, weight: .medium))
      .foregroundStyle(Self.tint(item))
      .frame(width: 16)
      .accessibilityLabel(GitHubStateLine.label(item))
  }

  static func symbol(_ item: GitHubItem) -> String {
    item.kind == .issue ? "smallcircle.filled.circle" : "arrow.triangle.pull"
  }

  static func tint(_ item: GitHubItem) -> Color {
    switch item.state.uppercased() {
    case "MERGED": return Theme.purple
    case "CLOSED": return Theme.red
    default: return item.isDraft ? Theme.textMuted : Theme.green
    }
  }
}

/// "Open issue #42" over a detail title.
struct GitHubStateLine: View {
  let item: GitHubItem

  var body: some View {
    HStack(spacing: 6) {
      Image(systemName: GitHubKindIcon.symbol(item)).font(.system(size: 11, weight: .medium))
      Text(Self.label(item))
      Text(verbatim: "#\(item.number)").foregroundStyle(Theme.textMuted).textSelection(.enabled)
    }
    .font(Theme.ui(12, .medium))
    .foregroundStyle(GitHubKindIcon.tint(item))
  }

  static func label(_ item: GitHubItem) -> String {
    let state = item.isDraft && item.state.uppercased() == "OPEN" ? "Draft" : item.state.capitalized
    return "\(state) \(item.kind == .issue ? "issue" : "pull request")"
  }
}

/// A repo label: its color as a dot beside its name. The dot uses the legibility-adjusted
/// color, so a black label still shows on a dark theme. Grey when the color is unknown.
struct GitHubLabelChip: View {
  let name: String
  let hex: String?

  var body: some View {
    HStack(spacing: 5) {
      Circle().fill(color).frame(width: 7, height: 7)
      Text(name).font(Theme.ui(11)).foregroundStyle(Theme.textDim).lineLimit(1)
    }
    .help(name)
  }

  private var color: Color {
    guard let hex, let rgb = GitHubLabelColor.parse(hex) else { return Theme.textMuted }
    let c = Theme.isLight ? GitHubLabelColor.lightForeground(rgb) : GitHubLabelColor.darkForeground(rgb)
    return Color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: 1)
  }
}

struct GitHubCIDot: View {
  let ci: PullRequest.CI

  var body: some View {
    Circle().fill(Self.color(ci)).frame(width: 7, height: 7)
  }

  static func color(_ ci: PullRequest.CI) -> Color {
    switch ci {
    case .passing: Theme.green
    case .failing: Theme.red
    case .pending: Theme.amber
    case .none: Theme.textMuted
    }
  }

  static func label(_ ci: PullRequest.CI) -> String {
    switch ci {
    case .passing: "Checks passing"
    case .failing: "Checks failing"
    case .pending: "Checks running"
    case .none: "No checks"
    }
  }

  /// Beside a "Checks" heading.
  static func short(_ ci: PullRequest.CI) -> String {
    switch ci {
    case .passing: "Passing"
    case .failing: "Failing"
    case .pending: "Running"
    case .none: "None"
    }
  }
}

struct GitHubReviewGlyph: View {
  let decision: String?

  var body: some View {
    if let d = decision, let symbol = Self.symbol(d) {
      Image(systemName: symbol)
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(Self.color(d))
        .accessibilityHidden(true)
    }
  }

  static func symbol(_ d: String) -> String? {
    switch d {
    case "APPROVED": "checkmark"
    case "CHANGES_REQUESTED": "exclamationmark.circle"
    case "REVIEW_REQUIRED": "eye"
    default: nil
    }
  }

  static func color(_ d: String) -> Color {
    switch d {
    case "APPROVED": Theme.green
    case "CHANGES_REQUESTED": Theme.red
    default: Theme.textMuted
    }
  }

  static func label(_ d: String) -> String {
    switch d {
    case "APPROVED": "Approved"
    case "CHANGES_REQUESTED": "Changes requested"
    case "REVIEW_REQUIRED": "Needs review"
    default: d.replacingOccurrences(of: "_", with: " ").capitalized
    }
  }
}

/// "Updated 2m ago" (ticks every 30s). A fetch in flight shows on the refresh button.
struct UpdatedLabel: View {
  let date: Date?

  var body: some View {
    if let date {
      TimelineView(.periodic(from: .now, by: 30)) { ctx in
        Text("Updated \(Self.ago(date, now: ctx.date))")
      }
      .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
      .lineLimit(1)
      .fixedSize()
    }
  }

  static func ago(_ date: Date, now: Date) -> String {
    let s = Int(now.timeIntervalSince(date))
    if s < 45 { return "just now" }
    if s < 3600 { return "\(max(1, s / 60))m ago" }
    if s < 86400 { return "\(s / 3600)h ago" }
    return "\(s / 86400)d ago"
  }
}

/// Over a list that is still showing what loaded before.
struct GitHubErrorBanner: View {
  let message: String
  var retry: () -> Void

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(Theme.amber)
      InlineCodeText(
        message, baseFont: Theme.ui(12), monoFont: Theme.mono(11.5), baseColor: Theme.textDim, codeColor: Theme.text
      )
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 8)
      Button("Try Again", action: retry)
        .buttonStyle(.plain)
        .font(Theme.ui(12, .medium)).foregroundStyle(Theme.accent)
        .fixedSize()
    }
    .padding(.horizontal, 16).padding(.vertical, 8)
    .background(Theme.amber.opacity(0.08))
  }
}
