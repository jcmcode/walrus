import AppKit
import SwiftUI
import WalrusCore

/// Scrolling transcript: readable column, grouped tool rows, sticky-bottom autoscroll.
struct TranscriptView: View {
  @Environment(AppModel.self) private var model
  let session: ThreadSession
  var paneHeight: CGFloat = .infinity
  var overrideItems: [ChatItem]? = nil
  var overridePermission: PermissionPrompt? = nil

  @State private var nearBottom = true
  @State private var scrollHistory = ScrollHistory()
  @State private var demoRows = DemoData.isEnabled ? TranscriptRow.rows(for: DemoData.items) : []
  @State private var demoPermission: PermissionPrompt? =
    DemoData.isEnabled ? DemoData.permission : nil

  private var rows: [TranscriptRow] {
    if let overrideItems { return TranscriptRow.rows(for: overrideItems) }
    return DemoData.isEnabled ? demoRows : session.rows
  }
  private var permission: PermissionPrompt? {
    if let overridePermission { return overridePermission }
    return DemoData.isEnabled ? demoPermission : session.permission
  }
  private var busy: Bool { DemoData.isEnabled ? true : session.isBusy }
  private var working: Bool { DemoData.isEnabled ? false : session.status == .working }

  // Keep pixel-by-pixel scroll positions out of SwiftUI state.
  private struct ScrollMetrics: Equatable {
    var height: CGFloat
    var visible: CGRect
    var atBottom: Bool { height - visible.maxY <= 2 }
  }

  private final class ScrollHistory {
    var last: ScrollMetrics?
    var loops = FollowLoopDetector()
    /// Set when `loops` tripped: following stays off, even when the content passes the
    /// bottom, until the user presses "Jump to latest".
    var followSuspended = false
  }

  var body: some View {
    let rows = rows
    let cwd = session.thread.cwd
    let threadID = session.thread.id
    // Older history is lazy, the newest rows eager: see TranscriptLayout for why.
    let split = TranscriptLayout.historySplit(rowCount: rows.count, paneHeight: paneHeight)
    let lastID = rows.last?.id
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          if split > 0 {
            LazyVStack(alignment: .leading, spacing: 0) {
              ForEach(rows[..<split]) { row in messageRow(row, lastID: lastID, cwd: cwd) }
            }
            // A remounted history row lays out at its final height on its first pass.
            .environment(\.isLazyTranscriptHistory, true)
            // Rebuilt from scratch if the main thread has been pinned for a while anyway.
            .id(model.layoutRecoveries)
          }
          ForEach(rows[split...]) { row in messageRow(row, lastID: lastID, cwd: cwd) }
          if let p = permission {
            PermissionCard(prompt: p) { id in
              if DemoData.isEnabled { demoPermission = nil } else { session.respond(promptID: p.id, optionID: id) }
            }
            .padding(.top, 16).id("permission")
          }
          if working {
            TranscriptActivity(last: rows.last, agentID: session.spec.id)
          }
          if let err = session.lastError, session.status == .error,
            !rows.contains(where: { $0.item.kind == .error && $0.item.text == err })
          {
            ErrorItemCard(text: err).padding(.top, 14)
          }
          Color.clear.frame(height: 72).id("bottom")
        }
        .font(.system(size: model.config.chatFontSize))
        .environment(\.chatFontSize, model.config.chatFontSize)
        .environment(\.fileLinks, FileLinkContext(baseDir: cwd, owner: threadID.uuidString) { [model] in
          model.openFile($0, in: threadID)
        })
        .padding(.horizontal, 26)
        .padding(.top, 20)
        .frame(maxWidth: 780)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: ScrollMetrics?.self) { geometry in
          geometry.bounds(of: .scrollView).map { ScrollMetrics(height: geometry.size.height, visible: $0) }
        } action: { metrics in
          guard let metrics else { return }
          let last = scrollHistory.last
          scrollHistory.last = metrics
          if metrics.atBottom {
            if !nearBottom && !scrollHistory.followSuspended { nearBottom = true }
          } else if let last, metrics.visible.minY < last.visible.minY - 0.5,
            metrics.height >= last.height, metrics.visible.height == last.visible.height
          {
            if nearBottom { nearBottom = false }
          } else if nearBottom, last?.height != metrics.height || last?.visible.height != metrics.visible.height {
            let resized = metrics.visible.height != last?.visible.height
            if scrollHistory.loops.record(
              height: metrics.height, resized: resized, at: ProcessInfo.processInfo.systemUptime)
            {
              // Scrolling again is what keeps an oscillating height going. Stop following
              // and offer "Jump to latest" instead (which follows again).
              NSLog("walrus: transcript stopped following; its height kept returning to the same values")
              scrollHistory.followSuspended = true
              nearBottom = false
            } else {
              proxy.scrollTo("bottom", anchor: .bottom)
            }
          }
        }
      }
      .modifier(BottomInitialAnchor(likelyOverflows: paneHeight / 16 < Double(rows.count)))
      .overlay {
        // Laid out against the visible height (not inside the scroll content) so it
        // can shrink to fit a short split pane instead of running under the composer.
        if rows.isEmpty && permission == nil && !working && !Self.showsError(session) {
          EmptyTranscript(
            agentID: session.spec.id,
            name: session.spec.name,
            cwd: cwd,
            setupNote: session.installingAdapter ? "Setting up \(session.spec.name)…" : nil,
            onSuggest: { prompt in
              model.insertIntoComposer(prompt, thread: session.thread.id)
            }
          )
        }
      }
      .overlay(alignment: .bottom) {
        if !nearBottom && !rows.isEmpty {
          Button {
            nearBottom = true
            scrollHistory.followSuspended = false
            scrollHistory.loops.reset()
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
          } label: {
            HStack(spacing: 5) {
              Image(systemName: "arrow.down").font(.system(size: 10, weight: .semibold))
              Text("Jump to latest").font(Theme.ui(11.5, .medium))
            }
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Theme.panel, in: Capsule())
            .overlay(Capsule().stroke(Theme.borderStrong, lineWidth: 1))
            .shadow(color: Theme.shadow(0.35), radius: 8, y: 3)
          }
          .buttonStyle(.plain)
          .padding(.bottom, 10)
          .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
      }
      .onDisappear { scrollHistory.last = nil }
    }
  }

  private func messageRow(_ row: TranscriptRow, lastID: String?, cwd: String) -> some View {
    TranscriptMessageRow(
      row: row, agentID: session.spec.id, cwd: cwd,
      live: busy && row.id == lastID, threadID: session.thread.id
    )
    .equatable()
  }

  private static func showsError(_ session: ThreadSession) -> Bool {
    session.status == .error && session.lastError != nil
  }

  /// The thread has nothing to show yet, so the transcript renders `EmptyTranscript` and
  /// the thread view centers the composer under it (see `EmptyComposerFooter`).
  static func showsEmptyState(_ session: ThreadSession) -> Bool {
    !DemoData.isEnabled && session.rows.isEmpty && session.permission == nil
      && session.status != .working && !showsError(session)
  }
}

/// Opens the transcript at its newest rows.
///
/// Without an anchor the scroll view first lays out at the top: it mounts the oldest
/// (lazy) history, parses any markdown there that isn't cached, and only then does the
/// follow logic jump to "bottom" on the next pass. Starting at the bottom skips that
/// first pass and the jump. macOS 15 can limit the anchor to the initial offset. On 14
/// the anchor also aligns content shorter than the pane, which would push a short
/// transcript to the bottom, so it only applies when the rows likely fill the pane
/// (the same rows-per-height estimate `TranscriptLayout` uses).
private struct BottomInitialAnchor: ViewModifier {
  let likelyOverflows: Bool

  func body(content: Content) -> some View {
    if #available(macOS 15, *) {
      content.defaultScrollAnchor(.bottom, for: .initialOffset)
    } else {
      content.defaultScrollAnchor(likelyOverflows ? .bottom : nil)
    }
  }
}

/// One transcript row. Equatable so a transcript pass (a new row, the busy flag, a scroll)
/// skips the body of every row that didn't change. It used to take an `onOpenFile`
/// closure, which never compares equal, so every eager row re-ran its body on every
/// pass; the action now comes from the model with the thread id.
private struct TranscriptMessageRow: View, Equatable {
  @Environment(AppModel.self) private var model
  let row: TranscriptRow
  /// `row` is a reference whose item is updated in place, so the item is copied here to
  /// tell an edited row from an unchanged one.
  let item: ChatItem
  let agentID: String
  let cwd: String
  let live: Bool
  let threadID: UUID

  init(row: TranscriptRow, agentID: String, cwd: String, live: Bool, threadID: UUID) {
    self.row = row
    item = row.item
    self.agentID = agentID
    self.cwd = cwd
    self.live = live
    self.threadID = threadID
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.row === rhs.row && lhs.item == rhs.item && lhs.live == rhs.live && lhs.cwd == rhs.cwd
      && lhs.agentID == rhs.agentID && lhs.threadID == rhs.threadID
  }

  var body: some View {
    ChatItemView(item: item, agentID: agentID, cwd: cwd, live: live) { [model, threadID] path in
      model.openFile(path, in: threadID)
    }
    .padding(.top, gap)
  }

  private var gap: CGFloat {
    guard let previous = row.previousKind else { return 0 }
    let kind = item.kind
    if kind == .tool && previous == .tool { return 3 }
    if kind == .tool && previous == .thought { return 6 }
    if kind == .thought { return 12 }
    if kind == .tool { return 10 }
    return 18
  }
}

private struct TranscriptActivity: View {
  let last: TranscriptRow?
  let agentID: String

  var body: some View {
    if showsIndicator(last?.item) {
      WorkingIndicator(agentColor: Theme.agentColor(agentID)).padding(.top, 14)
    }
  }

  private func showsIndicator(_ last: ChatItem?) -> Bool {
    guard let last else { return true }
    switch last.kind {
    case .assistant, .thought: return false
    case .tool: return last.tool?.status != "in_progress" && last.tool?.status != "pending"
    default: return true
    }
  }
}

struct EmptyTranscript: View {
  let agentID: String
  let name: String
  let cwd: String
  /// One-time setup in progress (e.g. installing the agent's adapter).
  var setupNote: String? = nil
  var onSuggest: (String) -> Void = { _ in }

  private let suggestions: [(icon: String, label: String, prompt: String)] = [
    ("map", "Explain codebase", "Give me a concise overview of the architecture and entry points in this repository."),
    ("checkmark.shield", "Review changes", "Review my current uncommitted git changes and flag any bugs or edge cases."),
    ("hammer", "Run tests", "Run the test suite and summarize any failures."),
  ]

  /// Sits above a vertically centered composer: the badge and title float in the middle
  /// of the space, the suggestion chips sit right on top of the composer. Progressively
  /// drops to a compact header, then loses the chips, so it always fits a short pane.
  var body: some View {
    ViewThatFits(in: .vertical) {
      regular
      compact(chips: true)
      compact(chips: false)
    }
    .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 10)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .clipped()
  }

  private var badge: some View {
    let color = Theme.agentColor(agentID)
    return ZStack {
      Circle()
        .fill(color.opacity(0.12))
        .frame(width: 48, height: 48)
      Circle()
        .stroke(color.opacity(0.28), lineWidth: 1)
        .frame(width: 48, height: 48)
      AgentLogo(agent: agentID, size: 24)
    }
  }

  private var title: some View {
    Text("Start working with \(name)")
      .font(Theme.ui(15, .semibold))
      .foregroundStyle(Theme.text)
      .lineLimit(1).minimumScaleFactor(0.85)
  }

  private var path: some View {
    Text((cwd as NSString).abbreviatingWithTildeInPath)
      .font(Theme.mono(11))
      .foregroundStyle(Theme.textMuted)
      .lineLimit(1).truncationMode(.middle)
  }

  @ViewBuilder private var setup: some View {
    if let setupNote {
      HStack(spacing: 6) {
        ProgressView().controlSize(.mini)
        Text(setupNote).font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
      }
      .padding(.top, 2)
    }
  }

  private var regular: some View {
    VStack(spacing: 0) {
      Spacer(minLength: 0)
      VStack(spacing: 16) {
        badge
        VStack(spacing: 4) {
          title
          path
          setup
        }
      }
      Spacer(minLength: 20)
      chips
    }
  }

  private func compact(chips showChips: Bool) -> some View {
    VStack(spacing: 0) {
      Spacer(minLength: 0)
      HStack(spacing: 8) {
        badge.scaleEffect(0.6).frame(width: 29, height: 29)
        VStack(alignment: .leading, spacing: 1) {
          title
          path
          setup
        }
      }
      Spacer(minLength: 10)
      if showChips { chips }
    }
  }

  /// All chips when they fit the width, otherwise as many as do.
  private var chips: some View {
    ViewThatFits(in: .horizontal) {
      chipRow(suggestions)
      chipRow(Array(suggestions.prefix(2)))
      chipRow(Array(suggestions.prefix(1)))
    }
  }

  private func chipRow(_ items: [(icon: String, label: String, prompt: String)]) -> some View {
    let color = Theme.agentColor(agentID)
    return HStack(spacing: 8) {
      ForEach(items, id: \.label) { s in
        Button { onSuggest(s.prompt) } label: {
          HStack(spacing: 5) {
            Image(systemName: s.icon).font(.system(size: 10.5)).foregroundStyle(color)
            Text(s.label).font(Theme.ui(11.5, .medium)).foregroundStyle(Theme.textDim)
          }
          .padding(.horizontal, 10).padding(.vertical, 6)
          .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
          .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))
          .fixedSize()
        }
        .buttonStyle(.plain)
      }
    }
  }

}

/// Goes under the composer while a thread is empty. It takes as much height as the
/// transcript above, so the composer sits in the middle of the pane; once the first
/// prompt lands it collapses and the composer settles at the bottom.
struct EmptyComposerFooter: View {
  let empty: Bool

  var body: some View {
    Color.clear
      .frame(maxWidth: .infinity, maxHeight: empty ? .infinity : 0)
      .overlay(alignment: .top) {
        if empty {
          // Hidden rather than clipped when the pane is too short for it.
          ViewThatFits(in: .vertical) {
            hints.padding(.top, 10)
            Color.clear.frame(height: 0)
          }
        }
      }
      .clipped()
      .allowsHitTesting(false)
  }

  private var hints: some View {
    HStack(spacing: 14) {
      hint("@", "mention file")
      hint("/", "commands")
      hint("⌘J", "terminal")
    }
  }

  private func hint(_ key: String, _ label: String) -> some View {
    HStack(spacing: 4) {
      KeyHint(key)
      Text(label).font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
    }
  }
}

struct WorkingIndicator: View {
  var agentColor: Color = Theme.accent
  var body: some View {
    HStack(spacing: 8) {
      ProgressView().controlSize(.small).scaleEffect(0.75)
        .tint(agentColor)
      Shimmer(text: "Working…")
    }
    .font(Theme.ui(12))
  }
}

/// Text with a subtle pulsing opacity (cheap "shimmer").
///
/// The repeating animation is scoped to the opacity alone. A plain `.animation(_:value:)`
/// also animates any geometry change in the same transaction, so when the indicator
/// appears mid-layout (lazy stack rows settling, the transcript scrolling to the bottom)
/// its position can animate forever between where it first appeared and where it
/// belongs, bouncing up and down the transcript.
struct Shimmer: View {
  let text: String
  @State private var on = false
  var body: some View {
    Text(text).foregroundStyle(Theme.textMuted)
      .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
        $0.opacity(on ? 0.45 : 1)
      }
      .onAppear { on = true }
  }
}

struct ChatItemView: View {
  let item: ChatItem
  var agentID: String = "claude"
  var cwd: String? = nil
  var live = false
  var onOpenFile: ((String) -> Void)? = nil

  var body: some View {
    switch item.kind {
    case .user:
      UserBubble(text: item.text, date: item.date, attachments: item.attachments ?? [])
    case .assistant:
      AssistantMessage(id: item.id, text: item.text, date: item.date)
    case .thought:
      ThoughtView(text: item.text, live: live)
    case .tool:
      if let t = item.tool { ToolRow(tool: t, cwd: cwd, onOpenFile: onOpenFile) }
    case .plan:
      PlanCard(entries: item.plan ?? [])
    case .error:
      ErrorItemCard(text: item.text)
    case .info:
      HStack(spacing: 8) {
        Hairline()
        Text(item.text)
          .font(Theme.mono(10.5))
          .foregroundStyle(Theme.textMuted)
          .fixedSize()
        Hairline()
      }
      .padding(.vertical, 2)
    }
  }
}

private struct UserBubble: View {
  let text: String
  let date: Date
  var attachments: [Attachment] = []
  @State private var hover = false
  @State private var copied = false

  var body: some View {
    HStack(spacing: 0) {
      Spacer(minLength: 72)
      VStack(alignment: .trailing, spacing: 4) {
        if !attachments.isEmpty { MessageAttachments(attachments: attachments) }
        if !text.isEmpty {
          Text(text)
            .foregroundStyle(Theme.text)
            .textSelection(.enabled)
            .lineSpacing(2.5)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .finishedSurface(.message) {
              let shape = RoundedRectangle(cornerRadius: Theme.corner(12))
              shape.fill(Theme.panel).overlay(shape.stroke(Theme.borderStrong.opacity(0.8), lineWidth: 1))
            }
        }

        HStack(spacing: 8) {
          Text(date, format: .dateTime.hour().minute())
            .font(Theme.mono(9.5))
            .foregroundStyle(Theme.textFaint)
          if !text.isEmpty {
            Button {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(text, forType: .string)
              copied = true
              DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
            } label: {
              Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 9.5))
                .foregroundStyle(copied ? Theme.green : Theme.textMuted)
            }
            .buttonStyle(.plain)
            .help("Copy prompt")
          }
        }
        .opacity(hover || copied ? 1 : 0)
        .padding(.trailing, 4)
      }
    }
    .onHover { hover = $0 }
  }
}

private struct AssistantMessage: View {
  let id: String
  let text: String
  let date: Date
  @State private var hover = false
  @State private var copied = false

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      MarkdownView(text: text, messageID: id).equatable().textSelection(.enabled)
      HStack(spacing: 8) {
        Button {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(text, forType: .string)
          copied = true
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
        } label: {
          HStack(spacing: 4) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 9.5))
            Text(copied ? "Copied" : "Copy").font(Theme.ui(10.5))
          }
          .foregroundStyle(copied ? Theme.green : Theme.textMuted)
        }
        .buttonStyle(.plain)
        Text(date, format: .dateTime.hour().minute())
          .font(Theme.mono(9.5))
          .foregroundStyle(Theme.textFaint)
      }
      .opacity(hover || copied ? 1 : 0)
    }
    .onHover { hover = $0 }
  }
}

private struct ErrorItemCard: View {
  let text: String
  var body: some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .font(.system(size: 12))
        .foregroundStyle(Theme.red)
        .padding(.top, 1)
      Text(text)
        .font(Theme.ui(12))
        .foregroundStyle(Theme.red.opacity(0.95))
        .textSelection(.enabled)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Theme.red.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.corner(7)))
    .overlay(RoundedRectangle(cornerRadius: Theme.corner(7)).stroke(Theme.red.opacity(0.28), lineWidth: 1))
  }
}

struct ThoughtView: View {
  let text: String
  let live: Bool
  @State private var open = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Button {
        withAnimation(.easeOut(duration: 0.14)) { open.toggle() }
      } label: {
        HStack(spacing: 6) {
          Image(systemName: "chevron.right")
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundStyle(Theme.textFaint)
            .rotationEffect(.degrees(open ? 90 : 0))
          if live {
            Shimmer(text: "Thinking…")
          } else {
            Text("Thought").foregroundStyle(Theme.textMuted)
          }
        }
        .font(Theme.ui(12))
        .padding(.horizontal, 6).padding(.vertical, 3)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if open && !text.isEmpty {
        Text(text)
          .font(Theme.ui(12))
          .foregroundStyle(Theme.textMuted)
          .lineSpacing(2.5)
          .textSelection(.enabled)
          .padding(.leading, 12)
          .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: Theme.corner(1)).fill(Theme.borderStrong).frame(width: 2)
          }
          .padding(.leading, 8)
      }
    }
  }
}
