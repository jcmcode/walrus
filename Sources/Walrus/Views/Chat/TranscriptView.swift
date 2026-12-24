import AppKit
import SwiftUI
import WalrusCore

/// Scrolling transcript: readable column, grouped tool rows, sticky-bottom autoscroll.
struct TranscriptView: View {
  @Environment(AppModel.self) private var model
  let session: ThreadSession
  var overrideItems: [ChatItem]? = nil
  var overridePermission: PermissionPrompt? = nil

  @StateObject private var scrolling = TranscriptScrolling()
  @State private var demoRows = DemoData.isEnabled ? TranscriptRow.rows(for: DemoData.items) : []
  @State private var demoPermission: PermissionPrompt? =
    DemoData.isEnabled ? DemoData.permission : nil

  /// The rows on screen. Follow-ups waiting behind the running turn are left out (they show
  /// in the composer's queued bar until sent), so paging, the live row, the activity
  /// indicator, find and prompt jumps all see only what is drawn.
  private var rows: [TranscriptRow] {
    if let overrideItems { return TranscriptRow.rows(for: overrideItems) }
    if DemoData.isEnabled { return demoRows }
    let hidden = session.hiddenQueuedIDs
    return hidden.isEmpty ? session.rows : session.rows.filter { !hidden.contains($0.id) }
  }
  private var permission: PermissionPrompt? {
    if let overridePermission { return overridePermission }
    return DemoData.isEnabled ? demoPermission : session.permission
  }
  private var busy: Bool { DemoData.isEnabled || session.isBusy }
  private var working: Bool { !DemoData.isEnabled && session.status == .working }

  var body: some View {
    let rows = rows
    let cwd = session.thread.cwd
    let threadID = session.thread.id
    let pages = TranscriptLayout.pages(rowCount: rows.count)
    let lastID = rows.last?.id
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        ForEach(pages, id: \.lowerBound) { page in
          let isLastPage = page.upperBound == rows.count
          TranscriptPage(rowCount: page.count, isLast: isLastPage) { disclosures in
            VStack(alignment: .leading, spacing: 0) {
              ForEach(rows[page]) { row in
                TranscriptMessageRow(
                  row: row, agentID: session.spec.id, cwd: cwd,
                  live: busy && row.id == lastID, threadID: threadID, disclosures: disclosures)
                  .equatable()
                  .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(TranscriptSpace.page(page.lowerBound))) } action: { frame in
                    scrolling.updateRow(row.id, in: page.lowerBound, frame: frame)
                  }
                  .onDisappear { scrolling.removeRow(row.id, in: page.lowerBound) }
              }
              if isLastPage { footer(rows: rows) }
            }
            .environment(\.isLazyTranscriptHistory, !isLastPage)
            .id(model.layoutRecoveries)
          }
          .coordinateSpace(name: TranscriptSpace.page(page.lowerBound))
          .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(TranscriptSpace.content)) } action: { frame in
            scrolling.updatePage(page.lowerBound, frame: frame)
          }
          .onDisappear { scrolling.removePage(page.lowerBound) }
        }
      }
      .font(.system(size: model.config.chatFontSize))
      .environment(\.chatFontSize, model.config.chatFontSize)
      .environment(\.fileLinks, FileLinkContext(baseDir: cwd, owner: threadID.uuidString, acceptsLine: true) { [model] in
        model.openFile($0, in: threadID)
      })
      .padding(.horizontal, 26)
      .padding(.top, 20)
      .frame(maxWidth: 780)
      .frame(maxWidth: .infinity)
      .coordinateSpace(name: TranscriptSpace.content)
      .background {
        TranscriptScrollInput(scrolling: scrolling).frame(width: 0, height: 0).accessibilityHidden(true)
      }
    }
    .modifier(BottomInitialAnchor())
    .modifier(TranscriptTools(thread: threadID, scrolling: scrolling, rows: rows))
    .overlay {
      // Laid out against the visible height (not inside the scroll content) so it
      // can shrink to fit a short split pane instead of running under the composer.
      if rows.isEmpty && permission == nil && !working && !Self.showsError(session) {
        EmptyTranscript(
          agentID: session.spec.id,
          name: session.spec.name,
          unified: model.isUnified(session.thread),
          folder: model.displayPlace(session.thread),
          setupNote: session.installingAdapter ? "Setting up \(session.spec.name)…" : nil,
          onSuggest: { prompt in
            model.insertIntoComposer(prompt, thread: session.thread.id)
          }
        )
      }
    }
    .overlay(alignment: .bottom) {
      if !scrolling.following && !rows.isEmpty {
        Button(action: scrolling.jumpToLatest) {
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
  }

  private enum TranscriptSpace: Hashable { case content, page(Int) }

  @ViewBuilder private func footer(rows: [TranscriptRow]) -> some View {
    if let p = permission {
      PermissionCard(prompt: p, device: model.deviceLabel(session.thread)) { id in
        if DemoData.isEnabled { demoPermission = nil } else { session.respond(promptID: p.id, optionID: id) }
      }
      .padding(.top, 16)
    }
    if working { TranscriptActivity(last: rows.last, agentID: session.spec.id, started: session.turnStarted) }
    // Only under the error that is still the last row, never on one further up the history.
    if !DemoData.isEnabled, let id = session.retryItemID, rows.last?.id == id,
      !session.modeRestoreFailed, !session.handedOff, !session.thread.archived,
      // As the composer: not while its agent is switched off or missing.
      model.unavailableAgentMessage(for: session.thread) == nil
    {
      // The row this bar was drawn under, not whichever error is current when it is clicked.
      RetryPromptBar { session.retry(errorID: id) }.padding(.top, 8)
    }
    if let err = session.lastError, session.status == .error,
      !rows.contains(where: { $0.item.kind == .error && $0.item.text == err })
    {
      ErrorItemCard(text: err).padding(.top, 14)
    }
    Color.clear.frame(height: 72)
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

/// A page keeps the reader's explicit choices when it releases its offscreen views.
final class TranscriptDisclosures {
  private var rows: [String: RowDisclosure] = [:]

  subscript(id: String) -> RowDisclosure {
    if let disclosure = rows[id] { return disclosure }
    let disclosure = RowDisclosure()
    rows[id] = disclosure
    return disclosure
  }
}

@Observable
final class RowDisclosure {
  var expanded: Bool?
  var inputShown = false
  /// A nil index identifies the raw input, which follows the tool's content blocks.
  var fullOutputs: Set<Int?> = []
}

/// Reserve each offscreen group's own height. A LazyVStack extrapolates from the rows
/// it just measured, which can shrink the entire document in the middle of a wheel step.
private struct TranscriptPage<Content: View>: View {
  let rowCount: Int
  let isLast: Bool
  @ViewBuilder let content: (TranscriptDisclosures) -> Content
  @State private var disclosures = TranscriptDisclosures()
  @State private var nearViewport = false
  @State private var measuredHeight: CGFloat?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if isLast || nearViewport {
        content(disclosures)
          .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredHeight = $0 }
      } else {
        Color.clear.frame(height: measuredHeight ?? CGFloat(rowCount) * 80)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .onGeometryChange(for: Bool.self) { geometry in
      guard let visible = geometry.bounds(of: .scrollView) else { return false }
      // Prepare one viewport ahead, in either direction.
      return visible.maxY >= -visible.height && visible.minY <= geometry.size.height + visible.height
    } action: { nearViewport = $0 }
  }
}

/// Start at the latest page before mounting older rows. On macOS 14 the default
/// anchor also handles size changes, so TranscriptScrolling places the viewport there.
private struct BottomInitialAnchor: ViewModifier {
  func body(content: Content) -> some View {
    if #available(macOS 15, *) {
      content.defaultScrollAnchor(.bottom, for: .initialOffset)
    } else {
      content
    }
  }
}

/// One transcript row. Equatable so a transcript pass (a new row, the busy flag, a scroll)
/// skips the body of every row that didn't change. It used to take an `onOpenFile`
/// closure, which never compares equal, so every eager row re-ran its body on every
/// pass; the action now comes from the model with the thread id.
private struct TranscriptMessageRow: View, Equatable {
  @Environment(AppModel.self) private var model
  @Environment(\.transcriptFind) private var find
  let row: TranscriptRow
  /// `row` is a reference whose item is updated in place, so the item is copied here to
  /// tell an edited row from an unchanged one.
  let item: ChatItem
  let agentID: String
  let cwd: String
  let live: Bool
  let threadID: UUID
  let disclosures: TranscriptDisclosures

  init(row: TranscriptRow, agentID: String, cwd: String, live: Bool, threadID: UUID, disclosures: TranscriptDisclosures) {
    self.row = row
    item = row.item
    self.agentID = agentID
    self.cwd = cwd
    self.live = live
    self.threadID = threadID
    self.disclosures = disclosures
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.row === rhs.row && lhs.item == rhs.item && lhs.live == rhs.live && lhs.cwd == rhs.cwd
      && lhs.agentID == rhs.agentID && lhs.threadID == rhs.threadID && lhs.disclosures === rhs.disclosures
  }

  var body: some View {
    // Built here from the model and the thread id, as for `openFile`: a stored closure
    // would make every row compare unequal.
    ChatItemView(item: item, agentID: agentID, cwd: cwd, live: live, disclosures: disclosures,
      onReuse: { [model, threadID] in model.insertIntoComposer($0, thread: threadID) }
    ) { [model, threadID] path in
      model.openFile(path, in: threadID)
    }
    .transcriptFindMark(find, row: row.id, disclosures: disclosures)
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
  var started: Date? = nil

  var body: some View {
    if showsIndicator(last?.item) {
      WorkingIndicator(agentColor: Theme.agentColor(agentID), started: started).padding(.top, 14)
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
  /// The unified chat shows Walrus, not the agent, as the chat's identity.
  var unified = false
  /// Where the agent works, as shown.
  let folder: String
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

  @ViewBuilder private var badge: some View {
    if unified {
      AppIconMark(size: 48)
    } else {
      agentBadge
    }
  }

  private var agentBadge: some View {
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
    Text(unified ? "What should we build?" : "Start working with \(name)")
      .font(unified ? .system(size: 20, weight: .regular, design: .serif) : Theme.ui(15, .semibold))
      .foregroundStyle(Theme.text)
      .lineLimit(1).minimumScaleFactor(0.85)
  }

  private var path: some View {
    Text(folder)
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
    let color = unified ? Theme.textMuted : Theme.agentColor(agentID)
    return HStack(spacing: 8) {
      ForEach(items, id: \.label) { s in
        Button { onSuggest(s.prompt) } label: {
          HStack(spacing: 5) {
            Image(systemName: s.icon).font(.system(size: 10.5)).foregroundStyle(color)
            Text(s.label).font(Theme.ui(11.5, .medium)).foregroundStyle(Theme.textDim)
          }
          .padding(.horizontal, 10).padding(.vertical, 6)
          .outlined(Theme.panel, radius: Theme.radius)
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
  /// The agent is on another device: its files can't be mentioned, and ⌘T isn't its shell.
  var remote = false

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
      if !remote { hint("@", "mention file") }
      hint("/", "commands")
      if !remote { hint("⌘T", "terminal") }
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
  /// When the turn started. Nil (no elapsed time) from a session host that doesn't report it.
  var started: Date? = nil
  var body: some View {
    HStack(spacing: 8) {
      ProgressView().controlSize(.small).scaleEffect(0.75)
        .tint(agentColor)
      Shimmer(text: "Working…")
      if let started { TurnElapsedLabel(started: started) }
    }
    .font(Theme.ui(12))
  }
}

/// Text with a subtle pulsing opacity ("shimmer"), shown for as long as a turn runs.
///
/// The pulse is a Core Animation on a text layer, so it runs in the render server and the
/// main thread does nothing between frames. It used to be a SwiftUI `repeatForever`
/// animation, which re-evaluates the hosting view on every display frame: 12 to 19% of
/// the main thread for the whole of every turn, more with history mounted above it, even
/// with the indicator scrolled out of sight (`WALRUS_SOAK_WORKING=1` in the layout soak).
/// The size is fixed by the string, so the pulse can't move anything either.
struct Shimmer: View {
  let text: String
  /// Both callers sit in a `Theme.ui(12)` row.
  var size: CGFloat = 12

  var body: some View {
    PulsingText(text: text, font: Self.font(size), color: NSColor(Theme.textMuted))
      .accessibilityLabel(text)
  }

  /// `Theme.ui` as an `NSFont`.
  private static func font(_ size: CGFloat) -> NSFont {
    let base = NSFont.systemFont(ofSize: size)
    let design: NSFontDescriptor.SystemDesign
    switch Theme.palette.uiDesign {
    case .rounded: design = .rounded
    case .serif: design = .serif
    case .monospaced: design = .monospaced
    default: return base
    }
    return base.fontDescriptor.withDesign(design).flatMap { NSFont(descriptor: $0, size: size) } ?? base
  }

  private struct PulsingText: NSViewRepresentable {
    let text: String
    let font: NSFont
    let color: NSColor

    func makeNSView(context: Context) -> PulseView { PulseView() }
    func updateNSView(_ view: PulseView, context: Context) { view.show(text, font: font, color: color) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PulseView, context: Context) -> CGSize? {
      nsView.textSize
    }
  }

  final class PulseView: NSView {
    private let label = CATextLayer()
    private var shown: (text: String, font: NSFont, color: NSColor)?
    private(set) var textSize = CGSize.zero
    /// For the layout soak.
    var isPulsing: Bool { label.animation(forKey: "pulse") != nil }

    init() {
      super.init(frame: .zero)
      wantsLayer = true
      layerContentsRedrawPolicy = .never
      label.actions = ["contents": NSNull(), "string": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(label)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { textSize }

    func show(_ text: String, font: NSFont, color: NSColor) {
      if let shown, shown.text == text, shown.font == font, shown.color == color { return }
      shown = (text, font, color)
      let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
      let size = string.size()
      textSize = CGSize(width: ceil(size.width), height: ceil(size.height))
      label.string = string
      label.frame = CGRect(origin: .zero, size: textSize)
      invalidateIntrinsicContentSize()
    }

    /// A layer drops its animations when it leaves the window, so each arrival starts one.
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      label.removeAnimation(forKey: "pulse")
      guard let window else { return }
      label.contentsScale = window.backingScaleFactor
      let pulse = CABasicAnimation(keyPath: "opacity")
      pulse.fromValue = 1
      pulse.toValue = 0.45
      pulse.duration = 0.9
      pulse.autoreverses = true
      pulse.repeatCount = .infinity
      pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      label.add(pulse, forKey: "pulse")
    }
  }
}

struct ChatItemView: View {
  let item: ChatItem
  var agentID: String = "claude"
  var cwd: String? = nil
  var live = false
  var disclosures: TranscriptDisclosures?
  /// Puts a user prompt back into the composer. Nil (subagent drawers, previews) hides the action.
  var onReuse: ((String) -> Void)? = nil
  var onOpenFile: ((String) -> Void)? = nil

  var body: some View {
    // Paths in a remote chat are its device's, so none opens. Attachments were picked here.
    let remote = cwd.map(RemoteAnchor.isAnchor) ?? false
    switch item.kind {
    case .user:
      UserBubble(text: item.text, date: item.date, attachments: item.attachments ?? [],
                 onOpenImage: remote ? FileActions.openAttachment : onOpenFile, onReuse: onReuse)
    case .assistant:
      AssistantMessage(id: item.id, text: item.text, date: item.date, worked: item.worked)
    case .thought:
      ThoughtView(text: item.text, live: live, disclosure: disclosures?[item.id] ?? RowDisclosure())
    case .tool:
      if let t = item.tool {
        ToolRow(tool: t, cwd: cwd, onOpenFile: remote ? nil : onOpenFile, disclosure: disclosures?[item.id] ?? RowDisclosure())
      }
    case .plan:
      PlanCard(entries: item.plan ?? [])
    case .error:
      ErrorItemCard(text: item.text)
    case .info:
      if let note = item.agentSwitch {
        AgentSwitchRow(note: note)
      } else {
        infoLine
      }
    }
  }

  private var infoLine: some View {
    HStack(spacing: 8) {
      Hairline()
      Text(item.text)
        .font(Theme.mono(10.5))
        .foregroundStyle(Theme.textMuted)
        .multilineTextAlignment(.center)
        // Notices can quote an agent's error of any length. They must wrap: text at its ideal
        // width would widen the whole transcript and push every message out of view.
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
      Hairline()
    }
    .padding(.vertical, 2)
  }
}

/// Where the thread changed agents. The history above stays as it was; this says what the
/// new agent was handed (or will be, with the next message) and what it wasn't.
private struct AgentSwitchRow: View {
  let note: AgentSwitchNote

  var body: some View {
    VStack(spacing: 6) {
      HStack(spacing: 8) {
        Hairline()
        AgentLogo(agent: note.from, size: 11)
        Image(systemName: "arrow.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.textMuted)
        AgentLogo(agent: note.to, size: 11)
        Text("Switched from \(note.fromName) to \(note.toName)")
          .font(Theme.ui(11.5, .medium))
          .foregroundStyle(Theme.textDim)
          .fixedSize()
        Hairline()
      }
      VStack(spacing: 2) {
        Text(AgentHandoff.deliverySummary(note))
        if note.superseded != true {
          Text("Attachments, tool state and \(note.fromName)’s private reasoning weren’t transferred.")
        }
      }
      .font(Theme.ui(10.5))
      .foregroundStyle(Theme.textMuted)
      .multilineTextAlignment(.center)
      .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.vertical, 4)
    .frame(maxWidth: .infinity)
  }
}

enum MessageActions {
  /// A message's Copy row stays faintly visible (and clickable) when the pointer is
  /// elsewhere. At zero opacity SwiftUI also stops hit-testing it, so it could vanish
  /// right as the pointer reached it.
  static let restingOpacity = 0.6
}

private struct UserBubble: View {
  let text: String
  let date: Date
  var attachments: [Attachment] = []
  var onOpenImage: ((String) -> Void)? = nil
  var onReuse: ((String) -> Void)? = nil
  @State private var hover = false
  @State private var copied = false

  var body: some View {
    HStack(spacing: 0) {
      Spacer(minLength: 72)
      VStack(alignment: .trailing, spacing: 4) {
        if !attachments.isEmpty { MessageAttachments(attachments: attachments, onOpenImage: onOpenImage) }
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
              NSPasteboard.copyText(text)
              copied = true
              DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
            } label: {
              Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 9.5))
                .foregroundStyle(copied ? Theme.green : Theme.textMuted)
            }
            .buttonStyle(.plain)
            .help("Copy prompt")
            if let onReuse {
              Button { onReuse(text) } label: {
                Image(systemName: "arrow.uturn.down")
                  .font(.system(size: 9.5))
                  .foregroundStyle(Theme.textMuted)
              }
              .buttonStyle(.plain)
              .help("Reuse: put this prompt in the message box")
            }
          }
        }
        .opacity(hover || copied ? 1 : MessageActions.restingOpacity)
        .padding(.trailing, 4)
      }
    }
    // The whole row, gaps included, counts as hovering; otherwise moving from the text
    // down to the Copy button crossed empty space, the row hid, and the button with it.
    .contentShape(Rectangle())
    .onHover { hover = $0 }
  }
}

private struct AssistantMessage: View {
  let id: String
  let text: String
  let date: Date
  /// Seconds the turn took, on its last reply.
  var worked: TimeInterval? = nil
  @State private var hover = false
  @State private var copied = false

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      MarkdownView(text: text, messageID: id, selectableProse: true).equatable().textSelection(.enabled)
      HStack(spacing: 8) {
        Button {
          NSPasteboard.copyText(text)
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
        .help("Copy entire message")
        Text(date, format: .dateTime.hour().minute())
          .font(Theme.mono(9.5))
          .foregroundStyle(Theme.textFaint)
        if let worked, let label = TurnDuration.label(worked) {
          Text("Worked \(label)")
            .font(Theme.mono(9.5))
            .foregroundStyle(Theme.textFaint)
        }
      }
      .opacity(hover || copied ? 1 : MessageActions.restingOpacity)
    }
    .contentShape(Rectangle())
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
    .outlined(Theme.red.opacity(0.08), stroke: Theme.red.opacity(0.28), radius: Theme.corner(7))
  }
}

struct ThoughtView: View {
  let text: String
  let live: Bool
  @State var disclosure: RowDisclosure
  private var open: Bool { disclosure.expanded ?? false }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Button {
        withAnimation(.easeOut(duration: 0.14)) { disclosure.expanded = !open }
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
