import SwiftUI
import WalrusCore

/// Review sheet for all Git mutations; nothing executes until confirmed and state still matches.
struct GitOperationSheet: View {
  /// Static snapshot state (no git calls).
  struct Preview {
    var plan: GitOperationPlan?
    var name = ""
    var running = false
    var notice: String?
    var failure: String?
    var surroundings = Surroundings()
  }

  /// App-side state for the target folder, computed on plan arrival (not in `body`) to avoid disk I/O.
  struct Surroundings {
    var chats: [ThreadInfo] = []
    var unsaved: [String] = []
    var blocker: String?
    var resolvers: [ThreadInfo] = []
    /// App-side side effects (e.g. new worktree chat/setup).
    var note: String?
    /// Non-nil when opened from an idle worktree chat eligible for opt-in archive after merge.
    var archivableThread: ThreadInfo?
    /// Precomputed archive effect so `body` never touches the disk.
    var archiveEffect: AppModel.ArchiveWorktreeEffect = .none
  }

  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let request: GitOperationRequest
  private let isPreview: Bool
  @State private var operation: GitOperation
  @State private var plan: GitOperationPlan?
  /// Operation `plan` was computed for; mismatches mean `plan` is stale.
  @State private var planned: GitOperation?
  @State private var around: Surroundings
  @State private var name: String
  @State private var running: Bool
  @State private var notice: String?
  @State private var failure: String?
  @State private var copied = false
  @State private var archiveAfterMerge = false
  @State private var bodyHeight: CGFloat = 260
  @FocusState private var nameFocused: Bool

  init(request: GitOperationRequest, preview: Preview? = nil) {
    self.request = request
    isPreview = preview != nil
    _operation = State(initialValue: request.operation)
    _plan = State(initialValue: preview?.plan)
    _planned = State(initialValue: preview?.plan == nil ? nil : request.operation)
    _around = State(initialValue: preview?.surroundings ?? Surroundings())
    _name = State(initialValue: preview?.name ?? request.operation.newName ?? "")
    _running = State(initialValue: preview?.running ?? false)
    _notice = State(initialValue: preview?.notice)
    _failure = State(initialValue: preview?.failure)
  }

  private var needsName: Bool { operation.newName != nil && name.trimmingCharacters(in: .whitespaces).isEmpty }
  private var current: Bool { planned == operation }
  private var blocker: GitOperationPlan.Blocker? {
    // An empty name isn't a mistake yet.
    needsName ? nil : plan?.blocker
  }
  private var canRun: Bool {
    plan?.canRun == true && current && !running && !needsName && around.blocker == nil
  }

  var body: some View {
    let width = min(840, max(480, (model.windowWidth > 0 ? model.windowWidth : 900) - 40))
    VStack(alignment: .leading, spacing: 0) {
      heading
        .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 12)
      ScrollView {
        Group {
          if let plan {
            details(plan, stacked: width < 640)
          } else {
            HStack(spacing: 8) {
              ProgressView().controlSize(.small)
              Text("Working out what would change…").foregroundStyle(Theme.textMuted)
            }
            .frame(maxWidth: .infinity, minHeight: 220)
          }
        }
        .padding(.horizontal, 20).padding(.top, 2).padding(.bottom, 16)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 }
      }
      .scrollBounceBehavior(.basedOnSize)
      .frame(height: min(bodyHeight, maxBodyHeight))
      .disabled(running)
      Hairline()
      footer
        .padding(.horizontal, 20).padding(.vertical, 12)
    }
    .font(Theme.ui(12))
    .foregroundStyle(Theme.text)
    .frame(width: width)
    .background(Theme.sidebar)
    .interactiveDismissDisabled(running)
    .task(id: operation) { await load() }
    .onChange(of: name) { operation = operation.named(name.trimmingCharacters(in: .whitespaces)) }
    // Re-check blocker when agents in this folder become idle.
    .onChange(of: around.chats.map { model.existingSession($0.id)?.hasWorkForUpdate == true }) {
      refreshLiveGuards()
    }
    .onChange(of: request.sourceThreadID.map { model.existingSession($0)?.hasWorkForUpdate == true }) {
      refreshLiveGuards()
    }
    // Poll every 1s while blocked since external git/host changes don't notify.
    .task(id: around.blocker) {
      while around.blocker != nil, !isPreview, !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled, !running else { continue }
        refreshLiveGuards()
      }
    }
    .onChange(of: operation.newName != nil, initial: true) { _, named in if named { nameFocused = true } }
  }

  /// Caps scroll height so heading and footer stay visible.
  private var maxBodyHeight: CGFloat {
    max(240, (isPreview ? 900 : model.mainWindow?.frame.height ?? 800) - 230)
  }

  // MARK: Heading

  private var heading: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 8) {
        Text(plan.flatMap { $0.title.isEmpty ? nil : $0.title } ?? operation.placeholderTitle)
          .font(Theme.ui(15, .semibold)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 12)
        if plan != nil, !current { ProgressView().controlSize(.small) }
        if let plan {
          HStack(spacing: 5) {
            Image(systemName: "folder").font(.system(size: 10))
            Text((plan.checkout as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
          }
          .foregroundStyle(Theme.textMuted)
          .frame(maxWidth: 260, alignment: .trailing)
          .help("Runs in \(plan.checkout)")
          .accessibilityElement(children: .ignore)
          .accessibilityLabel("Runs in the folder \((plan.checkout as NSString).lastPathComponent)")
        }
      }
      if let headline = plan?.headline, !headline.isEmpty {
        words(headline, Theme.textDim, size: 13)
      }
      if operation.newName != nil {
        TextField("Branch name", text: $name, prompt: Text("Branch name, such as fix-login"))
          .textFieldStyle(.plain)
          .font(Theme.mono(12))
          .focused($nameFocused)
          .padding(.horizontal, 9).frame(height: 28)
          .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
          .overlay {
            RoundedRectangle(cornerRadius: Theme.radius)
              .stroke(nameFocused ? Theme.accent.opacity(0.7) : Theme.border)
          }
          .disabled(running)
          .padding(.top, 6)
      }
    }
  }

  // MARK: Details

  private func details(_ plan: GitOperationPlan, stacked: Bool) -> some View {
    VStack(alignment: .leading, spacing: 14) {
      if let notice {
        card("arrow.triangle.2.circlepath", Theme.amber) { words(notice, Theme.text) }
      }
      if let blocker {
        blocked(blocker)
      } else if let conflicts = plan.conflicts {
        conflicted(conflicts, plan)
      } else if let reason = around.blocker {
        card("hourglass", Theme.amber) { words(reason, Theme.text) }
      }
      if plan.canFastForward, case .merge(let source, let target, let fastForward) = operation {
        Picker("How to merge", selection: Binding(
          get: { fastForward }, set: { operation = .merge(source, into: target, fastForward: $0) }
        )) {
          Text("Add a merge commit").tag(false)
          Text("Just move \(target.middleTruncated(to: 24)) forward").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("\(target) has no commits of its own, so either gives the same files")
      }
      GitOperationPictures(plan: plan, stacked: stacked)
      if plan.canRun || needsName {
        GitConsequences(rows: rows(plan))
        ForEach(plan.warnings, id: \.self) { warning in
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(Theme.amber)
            words(warning, Theme.text)
          }
          .accessibilityElement(children: .combine)
          .accessibilityLabel("Warning: \(warning)")
        }
        if plan.canRun, around.archivableThread != nil {
          let label: String = switch around.archiveEffect {
          case .own: "Archive this chat and remove its worktree after merging"
          case .subagents: "Archive this chat and remove its subagent worktrees after merging"
          case .none: "Archive this chat after merging"
          }
          Toggle(label, isOn: $archiveAfterMerge)
            .toggleStyle(.checkbox)
            .font(Theme.ui(12))
            .foregroundStyle(Theme.text)
            .padding(.top, 2)
        }
      }
      // A conflict can still be worked through by hand; a blocker would stop the command too.
      if !plan.command.isEmpty, !needsName, plan.blocker == nil { command(plan) }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func rows(_ plan: GitOperationPlan) -> [GitConsequences.Row] {
    var rows = plan.consequences.map {
      GitConsequences.Row(id: $0.id, label: $0.label, text: $0.text, important: $0.important)
    }
    var extra: [GitConsequences.Row] = []
    if !around.chats.isEmpty {
      let names = around.chats.prefix(3).map { "“\($0.title)”" }
      let more = around.chats.count - names.count
      let list = (names + (more > 0 ? ["\(more) more"] : [])).formatted(.list(type: .and))
      extra.append(.init(
        id: "chats", label: "Chats", text: "\(list) \(around.chats.count == 1 ? "works" : "work") in this folder."))
    }
    if let note = around.note {
      extra.append(.init(id: "note", label: "Chat", text: note))
    }
    if !around.unsaved.isEmpty {
      extra.append(.init(id: "unsaved", label: "Saves first", text: around.unsaved.formatted(.list(type: .and))))
    }
    let index = plan.consequences.firstIndex { $0.topic == .files }.map { $0 + 1 } ?? rows.count
    rows.insert(contentsOf: extra, at: index)
    return rows
  }

  private func blocked(_ blocker: GitOperationPlan.Blocker) -> some View {
    // Having nothing to do is good news.
    card(
      blocker.fix == .close ? "checkmark.circle.fill" : "hand.raised.fill",
      blocker.fix == .close ? Theme.green : Theme.amber
    ) {
      words(blocker.message, Theme.text)
      switch blocker.fix {
      case .reviewChanges(let path):
        GitScreenButton(title: "Review Changes", symbol: "plusminus") {
          dismiss()
          model.closeGitGraph()
          // Switch checkout first so the Changes panel shows this folder.
          if model.workPlace?.cwd != path { model.chooseCheckout(path) }
          model.openChanges()
        }
      case .instead(let other, let title):
        GitScreenButton(title: title) {
          name = other.newName ?? ""
          notice = nil
          failure = nil
          operation = other
        }
      case .goTo(let path):
        GitScreenButton(title: "Go to Folder", symbol: "folder") {
          dismiss()
          if let project { model.openGitGraph(project, cwd: path) }
        }
      case .close, nil: EmptyView()
      }
    }
  }

  private func conflicted(_ conflicts: GitOperationPlan.Conflicts, _ plan: GitOperationPlan) -> some View {
    let count = conflicts.paths.count
    let files = count == 1 ? "1 file" : "\(count) files"
    return card("exclamationmark.triangle.fill", Theme.red) {
      VStack(alignment: .leading, spacing: 3) {
        Text(conflicts.commit.map { "Copying “\($0)” would conflict in \(files)" } ?? "This would conflict in \(files)")
          .font(Theme.ui(12.5, .semibold))
          .fixedSize(horizontal: false, vertical: true)
        words("Walrus tried it on the side, so nothing has changed. "
          + (around.resolvers.isEmpty
            ? "Resolve it in Terminal, or open a chat on the branch and ask its agent."
            : "An agent can resolve it in the branch's own folder first."), Theme.textDim)
      }
      VStack(alignment: .leading, spacing: 3) {
        ForEach(conflicts.paths.prefix(6), id: \.self) { path in
          Text(path).font(Theme.mono(11)).foregroundStyle(Theme.text)
            .lineLimit(1).truncationMode(.middle).help(path)
        }
        if count > 6 { Text("and \(count - 6) more").font(Theme.ui(11)).foregroundStyle(Theme.textMuted) }
      }
      GitAskAgentButton(title: "Ask Agent to Resolve", request: "Puts the request", chats: around.resolvers) {
        ask($0, plan)
      }
    }
  }

  private func ask(_ chat: ThreadInfo, _ plan: GitOperationPlan) {
    dismiss()
    // Reveal the composer behind the graph.
    model.closeGitGraph()
    model.askAgentToResolve(plan, thread: chat.id)
  }

  private func card(_ symbol: String, _ tint: Color, @ViewBuilder _ content: () -> some View) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 9) {
      Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(tint).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 9, content: content)
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: Theme.radius))
  }

  private func command(_ plan: GitOperationPlan) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      SectionLabel("The same in Terminal")
      HStack(alignment: .firstTextBaseline, spacing: 14) {
        Text(plan.command)
          .font(Theme.mono(11.5))
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
        GitTextButton(title: copied ? "Copied" : "Copy", symbol: copied ? "checkmark" : "doc.on.doc") {
          NSPasteboard.copyText(plan.command)
          copied = true
          Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
          }
        }
        GitTextButton(title: "Open in Terminal", symbol: "terminal") {
          dismiss()
          model.closeGitGraph()
          model.openTerminal(in: plan.checkout, typing: plan.command)
        }
        .help("Types the command in a new terminal. You run it.")
      }
      .padding(.horizontal, 10).padding(.vertical, 8)
      .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
    }
  }

  private func words(_ text: String, _ color: Color, size: CGFloat = 12) -> some View {
    InlineCodeText(
      raw: text, baseFont: Theme.ui(size), monoFont: Theme.mono(size - 0.5), baseColor: color, codeColor: color)
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
  }

  // MARK: Footer

  private var footer: some View {
    HStack(alignment: .center, spacing: 10) {
      if let failure {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
          Image(systemName: "xmark.octagon.fill").font(.system(size: 11)).foregroundStyle(Theme.red)
          // Cap verbose git errors to 6 lines; full text is in the tooltip.
          Text(failure).foregroundStyle(Theme.text).textSelection(.enabled).lineLimit(6).help(failure)
        }
        .accessibilityElement(children: .combine)
      }
      Spacer(minLength: 0)
      if running { ProgressView().controlSize(.small) }
      if blocker?.fix == .close {
        Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
      } else {
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(running)
        Button(plan.flatMap { $0.actionTitle.isEmpty ? nil : $0.actionTitle } ?? "Continue", action: run)
          .buttonStyle(.borderedProminent).tint(Theme.accent)
          .keyboardShortcut(.defaultAction)
          .disabled(!canRun)
      }
    }
  }

  // MARK: Work

  private var project: Project? { model.projects.first { $0.id == request.project } }

  private func load() async {
    guard !isPreview, planned != operation else { return }
    let wanted = operation
    // Debounce branch-name edits to avoid re-planning on every keystroke.
    if plan != nil, wanted.newName?.isEmpty == false {
      try? await Task.sleep(for: .milliseconds(250))
      guard !Task.isCancelled else { return }
    }
    let cwd = request.cwd, repo = project?.path, root = model.config.worktreeRoot
    let fresh = await Task.detached(priority: .userInitiated) {
      Git.planOperation(wanted, cwd: cwd, repo: repo, worktreeRoot: root)
    }.value
    guard !Task.isCancelled, operation == wanted else { return }
    show(fresh)
    failure = nil
    notice = nil
    if case .newWorktree(let branch, let start) = wanted, fresh.canRun {
      let withheld = await model.shouldWithholdDerivedSetup(branch: branch, source: request.cwd, startCommit: start)
      guard !Task.isCancelled, operation == wanted else { return }
      if withheld {
        around.note = "Walrus adds an idle chat for this folder. No agent starts. Project setup is skipped because this work comes from a fork."
      }
    }
  }

  private func refreshLiveGuards() {
    guard let plan, !isPreview else { return }
    around.blocker = model.gitOperationBlocker(plan)
    let archivable = model.archivableMergeThread(currentRequest(for: plan.operation), plan: plan)
    around.archivableThread = archivable
    around.archiveEffect = archivable.map(model.archiveWorktreeEffect(of:)) ?? .none
    if archivable == nil { archiveAfterMerge = false }
  }

  private func currentRequest(for op: GitOperation) -> GitOperationRequest {
    var sourceID: UUID? = nil
    if case .merge(let origSource, _, _) = request.operation,
      case .merge(let nextSource, _, _) = op,
      origSource.name == nextSource.name
    {
      sourceID = request.sourceThreadID
    }
    return GitOperationRequest(project: request.project, cwd: request.cwd, operation: op, sourceThreadID: sourceID)
  }

  private func show(_ fresh: GitOperationPlan) {
    plan = fresh
    planned = operation
    let req = currentRequest(for: operation)
    let archivable = model.archivableMergeThread(req, plan: fresh)
    if archivable == nil { archiveAfterMerge = false }
    around = Surroundings(
      chats: model.gitOperationChats(fresh), unsaved: model.gitOperationUnsaved(fresh),
      blocker: model.gitOperationBlocker(fresh),
      resolvers: fresh.conflicts == nil ? [] : model.conflictResolvers(fresh),
      note: model.gitOperationNote(req),
      archivableThread: archivable,
      archiveEffect: archivable.map(model.archiveWorktreeEffect(of:)) ?? .none)
  }

  private func run() {
    guard canRun, let plan else { return }
    running = true
    failure = nil
    notice = nil
    let shouldArchive = archiveAfterMerge
    // A blocker's suggestion may have replaced what was first asked for.
    let asked = operation == request.operation ? request : currentRequest(for: operation)
    Task {
      let result = await model.runGitOperation(plan, request: asked)
      running = false
      switch result {
      case .done:
        if shouldArchive {
          let outcome = model.gitOperationOutcome
          let warned = outcome?.plan == plan && outcome?.result.warning != nil
          if warned {
            // Leave the chat and worktree intact when the merge finished with a warning, and keep
            // the warning visible in the status bar.
          } else if let thread = model.archivableMergeThread(asked, plan: plan) {
            model.archiveThread(thread)
          } else {
            ChromeGitMonitor.shown?.show(
              "Merge succeeded, but the chat is busy or changed so it was not archived.", isError: false)
          }
        }
        dismiss()
      case .changed(let now):
        show(now)
        notice = "Something changed while this was open. Nothing was run. Review it again."
      case .failed(let message): failure = message
      }
    }
  }
}

private struct GitConsequences: View {
  struct Row: Identifiable {
    let id: String
    let label: String
    let text: String
    var important = false
  }
  let rows: [Row]

  var body: some View {
    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 7) {
      ForEach(rows) { row in
        GridRow {
          Text(row.label.middleTruncated(to: 22))
            .foregroundStyle(row.important ? Theme.text : Theme.textMuted)
            .frame(minWidth: 72, alignment: .leading)
          InlineCodeText(
            raw: row.text, baseFont: Theme.ui(12, row.important ? .semibold : .regular),
            monoFont: Theme.mono(11.5, row.important ? .semibold : .regular),
            baseColor: row.important ? Theme.text : Theme.textDim,
            codeColor: row.important ? Theme.text : Theme.textDim)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
      }
    }
  }
}

struct GitTextButton: View {
  let title: String
  var symbol: String?
  var tint: Color?
  let action: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 4) {
        if let symbol { Image(systemName: symbol).font(.system(size: 10)) }
        Text(title).font(Theme.ui(11, .medium))
      }
      .foregroundStyle(tint ?? (hover ? Theme.text : Theme.textDim))
      .lineLimit(1).fixedSize()
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
  }
}

extension GitOperation {
  var newName: String? {
    switch self {
    case .newBranch(let name, _): name
    case .newWorktree(let branch, let start) where start != nil: branch
    default: nil
    }
  }

  func named(_ name: String) -> GitOperation {
    switch self {
    case .newBranch(_, let start): .newBranch(name: name, start: start)
    case .newWorktree(_, let start) where start != nil: .newWorktree(branch: name, start: start)
    default: self
    }
  }

  /// Fallback title while the plan is loading.
  var placeholderTitle: String {
    switch self {
    case .switchBranch(let branch): "Switch to \(branch.name)"
    case .checkoutCommit(let commit): "Check out \(commit.prefix(7))"
    case .newBranch: "New branch"
    case .newWorktree: "New worktree"
    case .removeWorktree(let path): "Remove \((path as NSString).lastPathComponent)"
    case .merge(let source, let target, _): "Merge \(source.name) into \(target)"
    case .rebase(let branch, let target): "Rebase \(branch) onto \(target.name)"
    }
  }
}
