import SwiftUI
import WalrusCore

/// Even in All Projects, only one background scan runs Git at a time. Size walks use
/// a separate actor so a big build folder doesn't hold up other projects' counts.
private actor WorktreeReader {
  static let shared = WorktreeReader()
  private var scans: [String: WorktreeScan] = [:]

  func list(_ repo: String) -> [GitWorktree] {
    Task.isCancelled ? [] : Git.linkedWorktrees(repo)
  }

  func inspect(_ repo: String, root: String, list: [GitWorktree], threads: [ThreadInfo]) -> [WorktreeSummary] {
    guard !Task.isCancelled else { return [] }
    return scans[repo, default: WorktreeScan()].rows(repo: repo, root: root, checkouts: list, threads: threads)
  }
}

extension WorktreeSummary {
  static func space(_ bytes: Int64) -> String {
    "≈" + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }
}

struct WorktreeSection: View {
  @Environment(AppModel.self) private var model
  let project: Project
  @State private var open = false
  @State private var count = 0
  @State private var rows: [WorktreeSummary] = []
  @State private var changed = Set<String>()
  @State private var turns = 0
  @State private var measuring = false
  @State private var checking = false

  init(project: Project, preview: (rows: [WorktreeSummary], open: Bool)? = nil) {
    self.project = project
    if let preview {
      _rows = State(initialValue: preview.rows)
      _count = State(initialValue: preview.rows.count)
      _open = State(initialValue: preview.open)
    }
  }

  private struct Refresh: Equatable {
    var open: Bool
    var checking: Bool
    var epoch: Int
    var root: String
    var paths: [UUID: String]
    var turns: Int
  }

  private var refresh: Refresh {
    var paths: [UUID: String] = [:]
    for thread in model.threads where thread.projectID == project.id && (thread.isWorktree || open) {
      paths[thread.id] = thread.effectiveWorktreePath
    }
    return Refresh(open: open, checking: checking, epoch: model.worktreeEpoch, root: model.config.worktreeRoot,
                   paths: paths, turns: turns)
  }

  private var busy: Set<UUID> {
    guard open else { return [] }
    return Set(rows.flatMap(\.users).filter { model.existingSession($0)?.isBusy == true })
  }

  var body: some View {
    let working = busy
    let key = refresh
    VStack(alignment: .leading, spacing: 2) {
      if count > 0 {
        header
        if open {
          if rows.isEmpty {
            Text("Checking worktrees…").font(Theme.ui(10)).foregroundStyle(Theme.textMuted)
              .padding(.leading, 7).frame(height: 37)
          }
          ForEach(rows.sorted { $0.precedes($1, working: working) }) { row in
            WorktreeRow(project: project, row: row, busy: !working.isDisjoint(with: row.users), measuring: measuring)
          }
        }
      }
    }
    .padding(.top, count > 0 ? 10 : 0)
    .onChange(of: working) { before, after in
      let ended = before.subtracting(after)
      if open && !ended.isEmpty {
        turns += 1
        changed.formUnion(rows.filter { !ended.isDisjoint(with: $0.users) }.map(\.id))
      }
    }
    .task(id: key, priority: .background) {
      guard !Snapshots.isIsolatedRun, !DemoData.isEnabled, !key.checking else { return }
      let list = await WorktreeReader.shared.list(project.path)
      guard !Task.isCancelled else { return }
      count = list.count
      guard open, count > 0 else {
        if list != rows.map(\.checkout) { rows = [] }
        return
      }
      measuring = true
      let result = await WorktreeReader.shared.inspect(project.path, root: key.root, list: list, threads: model.threads)
      guard !Task.isCancelled else { return }
      rows = result
      for (index, row) in result.enumerated() {
        guard !Task.isCancelled else { return }
        let size = await WorktreeSizes.shared.size(row.checkout, refresh: changed.contains(row.id))
        guard !Task.isCancelled else { return }
        rows[index].bytes = size
      }
      changed.removeAll()
      measuring = false
    }
  }

  private var header: some View {
    HStack(spacing: 2) {
      Button {
        withAnimation(Theme.snappy) { open.toggle() }
      } label: {
        ViewThatFits(in: .horizontal) {
          heading(compact: false)
          heading(compact: true)
        }
        .lineLimit(1).foregroundStyle(Theme.textMuted)
        .padding(.leading, 6).padding(.vertical, 4).contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("Worktrees in \(project.name). Approximate disk use includes build files. APFS clones may share space.")
      if open {
        ChromeIconButton(symbol: "trash", help: "Remove All Merged…", size: 20, iconSize: 10, action: clean)
          .accessibilityLabel("Remove All Merged…").disabled(!canClean)
      }
    }
    .contextMenu {
      if open { Button("Remove All Merged…", role: .destructive, action: clean).disabled(!canClean) }
    }
  }

  private func heading(compact: Bool) -> some View {
    HStack(spacing: compact ? 3 : 5) {
      Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold))
        .foregroundStyle(Theme.textFaint).rotationEffect(.degrees(open ? 90 : 0)).frame(width: 10)
      if !compact { Image(systemName: "arrow.triangle.branch").font(.system(size: 10)) }
      Text("Worktrees").font(Theme.ui(11, .medium)).fixedSize()
      Text("\(count)").font(Theme.mono(10)).foregroundStyle(Theme.textFaint).fixedSize()
      Spacer(minLength: 0)
      if rows.count == count, rows.allSatisfy({ $0.bytes != nil }) {
        Text(WorktreeSummary.space(rows.reduce(0) { $0 + ($1.bytes ?? 0) }))
          .font(Theme.ui(10)).foregroundStyle(Theme.textFaint).minimumScaleFactor(0.8)
      }
    }
  }

  private var canClean: Bool { !checking && !measuring && rows.contains(where: \.merged) }

  private func clean() {
    guard canClean else { return }
    checking = true
    Task {
      await model.removeMergedWorktrees(rows.filter(\.merged), project: project)
      checking = false
    }
  }
}

private struct WorktreeRow: View {
  @Environment(AppModel.self) private var model
  let project: Project
  let row: WorktreeSummary
  let busy: Bool
  let measuring: Bool
  @State private var hovered = false

  var body: some View {
    HStack(spacing: 3) {
      Button {
        if let chat = row.chat { model.openWorktreeChat(chat) }
      } label: {
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 4) {
            Text(row.name).font(Theme.ui(11.5)).truncationMode(.middle)
              .foregroundStyle(hovered ? Theme.text : Theme.textDim)
            Spacer(minLength: 0)
            Text(row.bytes.map(WorktreeSummary.space) ?? (measuring ? "…" : "—"))
              .font(Theme.ui(10)).foregroundStyle(Theme.textFaint).fixedSize()
          }
          HStack(spacing: 4) {
            Text(row.state(busy: busy)).foregroundStyle(Theme.textMuted)
            if row.checkout.isLocked { Image(systemName: "lock").foregroundStyle(Theme.textFaint) }
            if row.chat == nil {
              Spacer(minLength: 0)
              Text("No chat").foregroundStyle(Theme.textFaint).fixedSize()
            }
          }.font(Theme.ui(10))
        }
        .lineLimit(1).contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(row.help)
      if hovered && !row.checkout.isLocked && !row.checkout.isPrunable {
        ChromeIconButton(symbol: "trash", help: "Remove Worktree…", size: 20, iconSize: 10, action: remove)
      }
    }
    .padding(.horizontal, 7).frame(height: 37)
    .background(hovered ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.radius))
    .contentShape(Rectangle()).onHover { hovered = $0 }
    .contextMenu { WorktreeRowMenu(row: row, remove: remove) }
  }

  private func remove() {
    if let owner = row.owner { model.worktreeRemovalRequest = owner }
    else { model.removeChatlessWorktree(row, project: project) }
  }
}

private struct WorktreeRowMenu: View {
  @Environment(AppModel.self) private var model
  let row: WorktreeSummary
  let remove: () -> Void

  var body: some View {
    let chat = row.chat.flatMap(model.threadInfo(for:))
    if let chat { Button("Open Chat") { model.openWorktreeChat(chat.id) } }
    if let chat, !row.conflicts.isEmpty {
      Button("Ask Agent to Resolve…") {
        guard !Snapshots.isIsolatedRun else { return }
        Task {
          let plan = await Task.detached { Git.mergePlan(worktree: row.id) }.value
          if let prompt = plan.resolutionRequest { model.openWorktreeChat(chat.id, inserting: prompt) }
          model.worktreeEpoch += 1
        }
      }
    }
    if let chat, model.canMergeBranch(chat) {
      Button("Merge Branch into Base…") { model.mergeThreadBranch(chat) }
    } else if chat == nil, row.checkout.branch != nil, row.problem == nil {
      Button("Merge Branch into Base…") { model.mergeWorktree(at: row.id) }
    }
    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: row.id)]) }
    Divider()
    Button("Remove Worktree…", role: .destructive, action: remove)
      .disabled(row.checkout.isLocked || row.checkout.isPrunable)
  }
}
