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
    selectedID: String? = nil
  ) {
    self.project = project
    self.feedOverride = feedOverride
    _kind = State(initialValue: kind)
    _selectedID = State(initialValue: selectedID)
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
      Divider()
      if let error = feed?.error, feed?.hasNoGitHubRemote != true {
        GitHubErrorBanner(message: error) { model.refreshGitHub(project) }
        Divider()
      }
      content
    }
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
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 1) {
        Text(project.name).font(.headline)
        Text("Issues & pull requests").font(.caption).foregroundStyle(Theme.textDim)
      }
      Picker("", selection: $kind) {
        Text("Issues  \(feed?.issues.count ?? 0)").tag(GitHubItem.Kind.issue)
        Text("Pull Requests  \(feed?.pullRequests.count ?? 0)").tag(GitHubItem.Kind.pullRequest)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()
      Spacer(minLength: 8)
      HStack(spacing: 6) {
        Image(systemName: "magnifyingglass").foregroundStyle(Theme.textMuted).imageScale(.small)
        TextField("Filter by title, #, label, author", text: $query)
          .textFieldStyle(.plain)
          .onSubmit { listFocused = true }
        if !query.isEmpty {
          Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
            .buttonStyle(.plain).foregroundStyle(Theme.textMuted)
        }
      }
      .padding(.horizontal, 8).padding(.vertical, 5)
      .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusLarge))
      .frame(minWidth: 160, maxWidth: 260)
      UpdatedLabel(date: feed?.fetchedAt, loading: loading)
      Button { model.refreshGitHub(project) } label: { Image(systemName: "arrow.clockwise") }
        .buttonStyle(.borderless)
        .disabled(loading)
        .help("Refresh now")
      Button { model.closeGitHub() } label: { Image(systemName: "xmark") }
        .buttonStyle(.borderless)
        .help("Close (Esc)")
    }
    .padding(.horizontal, 14).padding(.vertical, 10)
  }

  // MARK: Content

  @ViewBuilder
  private var content: some View {
    if feed?.hasNoGitHubRemote == true {
      GitHubEmptyState(
        symbol: "point.3.connected.trianglepath.dotted", title: "Not a GitHub repository",
        message: feed?.error ?? "")
    } else if feed?.fetchedAt == nil && (feed?.items.isEmpty ?? true) {
      if loading {
        GitHubEmptyState(
          symbol: nil, title: "Loading issues & pull requests…",
          message: "Asking GitHub via the gh CLI.")
      } else if feed?.error != nil {
        GitHubEmptyState(
          symbol: "exclamationmark.triangle", title: "Couldn't load from GitHub",
          message: "See the message above, then refresh.")
      } else if !model.githubPollingEnabled {
        GitHubEmptyState(
          symbol: "pause.circle", title: "GitHub polling is off",
          message: "Turn it on in Settings, or fetch once now."
        ) {
          HStack {
            Button("Fetch Now") { model.refreshGitHub(project) }
            Button("Turn On Polling") { model.config.githubPolling = true; model.saveConfig() }
          }
        }
      } else {
        GitHubEmptyState(symbol: nil, title: "Waiting for the first poll…", message: "")
      }
    } else {
      HSplitView {
        list
          .frame(minWidth: 300, idealWidth: 380, maxWidth: 520)
        Group {
          if let item = selectedItem {
            ScrollView { GitHubItemDetailContent(project: project, item: item) }
              .id(item.id)
          } else {
            GitHubEmptyState(symbol: "tray", title: "Nothing selected", message: "")
          }
        }
        .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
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
        VStack(spacing: 0) {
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
            .contextMenu { itemMenu(item) }
            Divider().opacity(0.4)
          }
        }
      }
      .overlay {
        if items.isEmpty {
          Text(
            query.isEmpty
              ? (kind == .issue ? "No open issues" : "No open pull requests") : "No matches"
          )
          .foregroundStyle(Theme.textDim)
        }
      }
      .focusable()
      .focusEffectDisabled()
      .focused($listFocused)
      .onAppear { if let sel { proxy.scrollTo(sel) } }
      .onChange(of: selectedID) { _, id in if let id { proxy.scrollTo(id) } }
      .onKeyPress(.downArrow) { move(1, items, proxy) }
      .onKeyPress(.upArrow) { move(-1, items, proxy) }
      .onKeyPress(.return) {
        if let item = selectedItem { model.assign(item, in: project) }
        return .handled
      }
    }
  }

  private func move(_ d: Int, _ items: [GitHubItem], _ proxy: ScrollViewProxy) -> KeyPress.Result {
    guard !items.isEmpty else { return .ignored }
    let cur = items.firstIndex { $0.id == selectedItem?.id } ?? 0
    let next = min(max(cur + d, 0), items.count - 1)
    selectedID = items[next].id
    proxy.scrollTo(items[next].id)
    return .handled
  }

  @ViewBuilder
  private func itemMenu(_ item: GitHubItem) -> some View {
    Button("Assign to Agent…") { model.assign(item, in: project) }
    ForEach(model.availableAgents) { a in
      Button("Assign to \(a.name)") { model.assign(item, in: project, agent: a.id) }
    }
    if let t = model.thread(linkedTo: item, in: project) {
      Divider()
      Button("Open Thread “\(t.title)”") { model.select(t.id) }
    }
    Divider()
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

  var body: some View {
    HStack(alignment: .top, spacing: 9) {
      GitHubKindIcon(item: item).padding(.top, 1)
      VStack(alignment: .leading, spacing: 4) {
        Text(item.title)
          .font(.system(size: 13, weight: .medium))
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 5) {
          Text("#\(item.number)").font(Theme.mono(11))
          if !item.author.isEmpty {
            Text("·")
            Text(item.author).lineLimit(1)
          }
          Text("·")
          Text(item.updatedAt, format: .relative(presentation: .named, unitsStyle: .narrow))
            .lineLimit(1)
          if item.isDraft { GitHubChip(text: "Draft", tint: Theme.textMuted) }
        }
        .font(.caption).foregroundStyle(Theme.textDim)
        if !item.labels.isEmpty {
          HStack(spacing: 4) {
            ForEach(item.labels.prefix(4), id: \.self) { GitHubLabelChip(name: $0, hex: item.labelColors[$0]) }
            if item.labels.count > 4 {
              Text("+\(item.labels.count - 4)").font(.caption2).foregroundStyle(Theme.textMuted)
            }
          }
        }
      }
      Spacer(minLength: 4)
      VStack(alignment: .trailing, spacing: 6) {
        HStack(spacing: 6) {
          if item.kind == .pullRequest {
            GitHubReviewGlyph(decision: item.reviewDecision)
            if let ci = item.ci, ci != .none { GitHubCIDot(ci: ci) }
          }
          if item.commentCount > 0 {
            HStack(spacing: 2) {
              Image(systemName: "bubble.left").imageScale(.small)
              Text("\(item.commentCount)")
            }
            .font(.caption2).foregroundStyle(Theme.textMuted)
          }
        }
        if let t = linked {
          Button { model.select(t.id) } label: {
            HStack(spacing: 3) {
              AgentLogo(agent: t.agent, size: 10)
              Text(model.config.agent(t.agent)?.name ?? t.agent)
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(AgentStyle.color(t.agent))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(AgentStyle.color(t.agent).opacity(0.14), in: Capsule())
          }
          .buttonStyle(.plain)
          .help("A thread is working on this — open it")
        }
      }
    }
    .padding(.horizontal, 12).padding(.vertical, 9)
    .background(selected ? Theme.accent.opacity(0.18) : .clear)
    .overlay(alignment: .leading) {
      if selected { Rectangle().fill(Theme.accent).frame(width: 2) }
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
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 8) {
        GitHubStateBadge(item: item)
        Text("#\(item.number)").font(Theme.mono(12)).foregroundStyle(Theme.textDim)
        Spacer()
      }
      Text(item.title)
        .font(.system(size: 19, weight: .semibold))
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
      meta
      if !item.labels.isEmpty || !item.assignees.isEmpty {
        HStack(spacing: 5) {
          ForEach(item.labels, id: \.self) { GitHubLabelChip(name: $0, hex: item.labelColors[$0]) }
          if !item.assignees.isEmpty {
            Image(systemName: "person.2").imageScale(.small).foregroundStyle(Theme.textMuted)
              .padding(.leading, item.labels.isEmpty ? 0 : 6)
            Text(item.assignees.joined(separator: ", "))
              .font(.caption).foregroundStyle(Theme.textDim)
          }
        }
      }
      if item.kind == .pullRequest { prStatus }
      if let t = linked { linkedBanner(t) }
      actions(linked: linked)
      Divider()
      let body = item.body.trimmingCharacters(in: .whitespacesAndNewlines)
      if body.isEmpty {
        Text("No description provided.").italic().foregroundStyle(Theme.textMuted)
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

  private var meta: some View {
    HStack(spacing: 5) {
      if !item.author.isEmpty {
        Text(item.author).fontWeight(.medium).foregroundStyle(Theme.text)
        Text("opened")
      } else {
        Text("Opened")
      }
      Text(item.createdAt, format: .relative(presentation: .named))
      Text("·")
      Text("updated")
      Text(item.updatedAt, format: .relative(presentation: .named))
      if item.commentCount > 0 {
        Text("·")
        Text("\(item.commentCount) comment\(item.commentCount == 1 ? "" : "s")")
      }
    }
    .font(.callout).foregroundStyle(Theme.textDim)
    .lineLimit(1)
  }

  private var prStatus: some View {
    HStack(spacing: 14) {
      if let head = item.headBranch {
        HStack(spacing: 4) {
          Image(systemName: "arrow.triangle.branch").imageScale(.small)
          Text(head).font(Theme.mono(11.5)).lineLimit(1)
          if let base = item.baseBranch {
            Image(systemName: "arrow.right").imageScale(.small).foregroundStyle(Theme.textMuted)
            Text(base).font(Theme.mono(11.5)).lineLimit(1)
          }
        }
        .foregroundStyle(Theme.textDim)
      }
      if let ci = item.ci, ci != .none {
        // The list of checks is fetched when this is clicked, not with the feed.
        Button {
          checksShown.toggle()
        } label: {
          HStack(spacing: 5) {
            GitHubCIDot(ci: ci)
            Text(GitHubCIDot.label(ci))
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
          }
          .font(.callout).foregroundStyle(Theme.textDim)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show this pull request's checks")
        .popover(isPresented: $checksShown, arrowEdge: .bottom) {
          PRChecksPopover(
            repo: project.path, number: item.number, title: item.title,
            thread: model.thread(linkedTo: item, in: project)?.id
          )
          .id(item.number)
        }
      }
      if let d = item.reviewDecision, !d.isEmpty {
        HStack(spacing: 5) {
          GitHubReviewGlyph(decision: d)
          Text(GitHubReviewGlyph.label(d))
        }
        .font(.callout).foregroundStyle(Theme.textDim)
      }
    }
  }

  private func linkedBanner(_ t: ThreadInfo) -> some View {
    HStack(spacing: 8) {
      AgentLogo(agent: t.agent, size: 13)
      Text("\(model.config.agent(t.agent)?.name ?? t.agent) is on this in “\(t.title)”")
        .lineLimit(1)
      StatusDot(status: model.status(of: t))
      Spacer()
      Button("Open Thread") { model.select(t.id) }
    }
    .font(.callout)
    .padding(.horizontal, 10).padding(.vertical, 7)
    .background(AgentStyle.color(t.agent).opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.corner(8)))
    .overlay(
      RoundedRectangle(cornerRadius: Theme.corner(8)).strokeBorder(AgentStyle.color(t.agent).opacity(0.25)))
  }

  private func actions(linked: ThreadInfo?) -> some View {
    HStack(spacing: 8) {
      Button {
        model.assign(item, in: project)
      } label: {
        Label(linked == nil ? "Assign to Agent…" : "Assign Again…", systemImage: "sparkles")
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .keyboardShortcut(.return, modifiers: .command)
      Menu {
        ForEach(model.availableAgents) { a in
          Button("Assign to \(a.name)") { model.assign(item, in: project, agent: a.id) }
        }
      } label: {
        Image(systemName: "chevron.down")
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      .help("Assign to a specific agent")
      Spacer()
      Button {
        GitHubLinks.open(item.url)
      } label: {
        Label("Open on GitHub", systemImage: "arrow.up.right.square")
      }
      .controlSize(.large)
      .disabled(URL(string: item.url) == nil || item.url.isEmpty)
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
      .font(.system(size: 13, weight: .semibold))
      .foregroundStyle(Self.tint(item))
      .frame(width: 16)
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

struct GitHubStateBadge: View {
  let item: GitHubItem

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: GitHubKindIcon.symbol(item)).imageScale(.small)
      Text(label)
    }
    .font(.caption.weight(.semibold))
    .foregroundStyle(GitHubKindIcon.tint(item))
    .padding(.horizontal, 8).padding(.vertical, 3)
    .background(GitHubKindIcon.tint(item).opacity(0.14), in: Capsule())
  }

  private var label: String {
    let state = item.state.capitalized
    if item.kind == .issue { return "Issue · \(state)" }
    return item.isDraft ? "Draft PR" : "Pull Request · \(state)"
  }
}

struct GitHubChip: View {
  let text: String
  var tint: Color?

  var body: some View {
    Text(text)
      .font(.system(size: 10.5, weight: .medium))
      .lineLimit(1)
      .foregroundStyle(tint ?? Theme.textDim)
      .padding(.horizontal, 6).padding(.vertical, 1.5)
      .background((tint ?? Theme.text).opacity(0.08), in: Capsule())
      .overlay(Capsule().strokeBorder((tint ?? Theme.text).opacity(0.12)))
  }
}

/// A repo label, tinted GitHub-style from its color (translucent fill, legibility-adjusted
/// text + border). Grey chip when the color is unknown.
struct GitHubLabelChip: View {
  let name: String
  let hex: String?
  var body: some View {
    if let hex, let rgb = GitHubLabelColor.parse(hex) {
      let dark = !Theme.isLight
      let fg = Self.color(dark ? GitHubLabelColor.darkForeground(rgb) : GitHubLabelColor.lightForeground(rgb))
      Text(name)
        .font(.system(size: 10.5, weight: .medium))
        .lineLimit(1)
        .foregroundStyle(fg)
        .padding(.horizontal, 6).padding(.vertical, 1.5)
        .background(Self.color(rgb).opacity(dark ? 0.18 : 0.22), in: Capsule())
        .overlay(Capsule().strokeBorder(fg.opacity(dark ? 0.3 : 0.35)))
    } else {
      GitHubChip(text: name)
    }
  }

  static func color(_ c: GitHubLabelColor.RGB) -> Color {
    Color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: 1)
  }
}

struct GitHubCIDot: View {
  let ci: PullRequest.CI

  var body: some View {
    Circle().fill(Self.color(ci)).frame(width: 7, height: 7)
      .help("Checks: \(Self.label(ci))")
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
}

struct GitHubReviewGlyph: View {
  let decision: String?

  var body: some View {
    if let d = decision, let symbol = Self.symbol(d) {
      Image(systemName: symbol)
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(Self.color(d))
        .help(Self.label(d))
    }
  }

  static func symbol(_ d: String) -> String? {
    switch d {
    case "APPROVED": "checkmark.circle.fill"
    case "CHANGES_REQUESTED": "exclamationmark.circle.fill"
    case "REVIEW_REQUIRED": "eye"
    default: nil
    }
  }

  static func color(_ d: String) -> Color {
    switch d {
    case "APPROVED": Theme.green
    case "CHANGES_REQUESTED": Theme.red
    default: Theme.textDim
    }
  }

  static func label(_ d: String) -> String {
    switch d {
    case "APPROVED": "Approved"
    case "CHANGES_REQUESTED": "Changes requested"
    case "REVIEW_REQUIRED": "Review required"
    default: d.capitalized
    }
  }
}

/// "Updated 2m ago" (ticks every 30s) or a spinner while a fetch is in flight.
struct UpdatedLabel: View {
  let date: Date?
  let loading: Bool

  var body: some View {
    HStack(spacing: 5) {
      if loading {
        ProgressView().controlSize(.small)
        Text("Refreshing…")
      } else if let date {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
          Text("Updated \(Self.ago(date, now: ctx.date))")
        }
      }
    }
    .font(.caption).foregroundStyle(Theme.textDim)
    .lineLimit(1)
    .fixedSize()
  }

  static func ago(_ date: Date, now: Date) -> String {
    let s = Int(now.timeIntervalSince(date))
    if s < 45 { return "just now" }
    if s < 3600 { return "\(max(1, s / 60))m ago" }
    if s < 86400 { return "\(s / 3600)h ago" }
    return "\(s / 86400)d ago"
  }
}

struct GitHubErrorBanner: View {
  let message: String
  var retry: () -> Void

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber)
      Text(message)
        .font(.callout)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
      Spacer()
      Button("Retry", action: retry).controlSize(.small)
    }
    .padding(.horizontal, 14).padding(.vertical, 8)
    .background(Theme.amber.opacity(0.10))
  }
}

struct GitHubEmptyState<Actions: View>: View {
  let symbol: String?
  let title: String
  let message: String
  @ViewBuilder var actions: () -> Actions

  var body: some View {
    VStack(spacing: 10) {
      if let symbol {
        Image(systemName: symbol)
          .font(.system(size: 30, weight: .light))
          .foregroundStyle(Theme.textMuted)
      } else {
        ProgressView()
      }
      Text(title).font(.title3)
      if !message.isEmpty {
        Text(message).font(.callout).foregroundStyle(Theme.textDim)
      }
      actions()
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

extension GitHubEmptyState where Actions == EmptyView {
  init(symbol: String?, title: String, message: String) {
    self.init(symbol: symbol, title: title, message: message) { EmptyView() }
  }
}
