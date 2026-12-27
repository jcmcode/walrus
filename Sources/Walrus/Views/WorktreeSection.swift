import SwiftUI
import WalrusCore

/// Counts have a separate lane so they never wait behind merge-tree or size walks.
private actor WorktreeList {
  static let shared = WorktreeList()

  func list(_ repo: String) -> (String?, [GitWorktree]) {
    guard !Task.isCancelled else { return (nil, []) }
    let trees = Git.worktrees(repo)
    return (trees.first.map { Git.checkoutKey($0.path) }, Git.linkedWorktrees(repo, registrations: trees))
  }
}

/// Keep each project's cache on one of two readers, bounding concurrent Git calls
/// even when many projects are visible.
private actor WorktreeReader {
  private static let readers = [WorktreeReader(), WorktreeReader()]
  static func reader(for repo: String) -> WorktreeReader { readers[repo.hashValue.isMultiple(of: 2) ? 0 : 1] }
  private var scans: [String: WorktreeScan] = [:]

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

/// Only the row reading this result redraws as its size arrives.
@MainActor @Observable final class WorktreeMeasurement {
  var bytes: Int64?
}

struct WorktreeSection: View {
  @Environment(AppModel.self) private var model
  let project: Project
  @State private var open = false
  @State private var count = 0
  @State private var rows: [WorktreeSummary] = []
  @State private var changed = Set<String>()
  @State private var turns = 0
  @State private var measurements: [String: WorktreeMeasurement] = [:]
  @State private var checking = false
  @State private var resolutionMessage: String?
  private let panelOnly: Bool

  /// `panelOnly` is for snapshots, which can't capture a popover.
  init(project: Project, preview: [WorktreeSummary]? = nil, panelOnly: Bool = false) {
    self.project = project
    self.panelOnly = panelOnly
    if let preview {
      _rows = State(initialValue: preview)
      _count = State(initialValue: preview.count)
      _open = State(initialValue: panelOnly)
    }
  }

  private struct Refresh: Equatable {
    var open: Bool
    var checking: Bool
    var epoch: Int
    var root: String
    var membership: Int
    var turns: Int
  }

  private var refresh: Refresh {
    Refresh(open: open, checking: checking, epoch: model.worktreeChanges[project: project.id],
            root: open ? model.config.worktreeRoot : "", membership: open ? model.worktreeChanges.membership : 0,
            turns: turns)
  }

  private var busy: Set<UUID> {
    guard open else { return [] }
    return Set(rows.flatMap(\.users).filter { model.existingSession($0)?.isBusy == true })
  }

  private var pending: [Git.RemovalNotice] {
    model.worktreeChanges.pending.filter { notice in
      guard let owner = notice.project else { return true }
      let key = model.resolvedForWording(owner)
      return key == model.resolvedForWording(project.path) || !model.projects.contains { model.resolvedForWording($0.path) == key }
    }
  }

  var body: some View {
    let pending = pending
    let working = busy
    let key = refresh
    let listed = count > 0 || !pending.isEmpty
    // A stack rather than a Group: an empty Group never runs the task that counts the worktrees.
    HStack(spacing: 0) {
      if listed {
        if panelOnly {
          panel
        } else {
          ProjectToolButton(title: "Worktrees", symbol: "arrow.triangle.branch", count: count,
                            warning: !pending.isEmpty, open: $open)
            .popover(isPresented: $open, arrowEdge: .trailing) { panel.environment(model) }
        }
      }
    }
    // The button can leave while its popover is up, which must not reopen it later.
    .onChange(of: listed) { _, listed in if !listed && !panelOnly { open = false } }
    // On the button, not the popover: the answer can arrive after the popover closes.
    .alert("Ask Agent to Resolve", isPresented: Binding(
      get: { resolutionMessage != nil }, set: { if !$0 { resolutionMessage = nil } }
    )) { Button("OK") {} } message: { Text(resolutionMessage ?? "") }
    .onChange(of: working) { before, after in
      let ended = before.subtracting(after)
      if open && !ended.isEmpty {
        turns += 1
        changed.formUnion(rows.filter { !ended.isDisjoint(with: $0.users) }.map(\.id))
      }
    }
    .task(id: key, priority: .background) {
      guard !Snapshots.isIsolatedRun, !DemoData.isEnabled, !key.checking else { return }
      let (repo, list) = await WorktreeList.shared.list(project.path)
      guard !Task.isCancelled else { return }
      model.worktreeChanges.repositories[project.id] = repo
      count = list.count
      guard open, count > 0 else {
        if list != rows.map(\.checkout) { rows = [] }
        return
      }
      let reader = WorktreeReader.reader(for: project.path)
      var result = await reader.inspect(project.path, root: key.root, list: list, threads: model.threads)
      guard !Task.isCancelled else { return }
      rows = result
      measurements = Dictionary(result.map { ($0.id, WorktreeMeasurement()) }, uniquingKeysWith: { first, _ in first })
      for index in result.indices {
        let row = result[index]
        guard !Task.isCancelled else { return }
        let size = await WorktreeSizes.shared.size(row.checkout, refresh: changed.contains(row.id))
        guard !Task.isCancelled else { return }
        result[index].bytes = size
        measurements[row.id]?.bytes = size
      }
      changed.removeAll()
      rows = result
      measurements = [:]
    }
  }

  private var panel: some View {
    let working = busy
    return ProjectToolPanel(title: "Worktrees", detail: totalSize) {
      ChromeIconButton(symbol: "trash", help: "Remove All Merged…", size: 20, iconSize: 10, action: clean)
        .accessibilityLabel("Remove All Merged…").disabled(!canClean)
    } content: {
      ForEach(pending) { notice in
        VStack(alignment: .leading, spacing: 3) {
          Label("Removal paused · " + (notice.path as NSString).lastPathComponent, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.orange).lineLimit(1).truncationMode(.middle)
          HStack(spacing: 10) {
            Button("Try Again") { model.retryWorktreeRecovery() }.disabled(model.worktreeChanges.recovering)
            if notice.diskMissing {
              Button("Disk Gone?") { open = false; model.giveUpOnDisk(notice) }.disabled(model.worktreeChanges.recovering)
            } else if notice.canDismiss {
              // The checkout is gone, so there is no folder to show.
              Button("Dismiss") { model.dismissWorktreeRecovery(notice) }.disabled(model.worktreeChanges.recovering)
            } else if let item = notice.reveal {
              Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item)]) }
            }
          }.buttonStyle(.link)
        }
        .font(Theme.ui(10)).padding(.leading, 7).frame(height: 37).help(notice.message)
        .accessibilityHint(notice.message)
      }
      if rows.isEmpty && count > 0 {
        Text("Checking worktrees…").font(Theme.ui(10)).foregroundStyle(Theme.textMuted)
          .padding(.leading, 7).frame(height: 37)
      }
      ForEach(rows.sorted { $0.precedes($1, working: working) }) { row in
        WorktreeRow(project: project, row: row, busy: !working.isDisjoint(with: row.users),
                    measurement: measurements[row.id], close: { open = false }, resolutionMessage: $resolutionMessage)
      }
    }
    .help("Worktrees in \(project.name). Approximate disk use includes build files. APFS clones may share space.")
  }

  private var totalSize: String? {
    guard count > 0, rows.count == count, measurements.isEmpty else { return nil }
    return WorktreeSummary.totalBytes(rows).map(WorktreeSummary.space) ?? "Unknown"
  }

  private var canClean: Bool { !checking && rows.contains(where: \.merged) }

  private func clean() {
    guard canClean else { return }
    let candidates = rows.filter(\.merged).map { row in
      var copy = row
      copy.bytes = measurements[row.id]?.bytes ?? row.bytes
      return copy
    }
    checking = true
    open = false
    Task {
      await model.removeMergedWorktrees(candidates, project: project)
      checking = false
    }
  }
}

private struct WorktreeRow: View {
  @Environment(AppModel.self) private var model
  let project: Project
  let row: WorktreeSummary
  let busy: Bool
  let measurement: WorktreeMeasurement?
  let close: () -> Void
  @Binding var resolutionMessage: String?
  @State private var hovered = false

  var body: some View {
    HStack(spacing: 3) {
      Button {
        if let chat = row.chat {
          close()
          model.openWorktreeChat(chat)
        }
      } label: {
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 4) {
            Text(row.name).font(Theme.ui(11.5)).truncationMode(.middle)
              .foregroundStyle(hovered ? Theme.text : Theme.textDim)
            Spacer(minLength: 0)
            Text((measurement?.bytes ?? row.bytes).map(WorktreeSummary.space) ?? (measurement == nil ? "—" : "…"))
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
    .contextMenu { WorktreeRowMenu(project: project, row: row, remove: remove, close: close, resolutionMessage: $resolutionMessage) }
  }

  private func remove() {
    close()
    if let owner = row.owner { model.worktreeRemovalRequest = owner }
    else { model.removeChatlessWorktree(row, project: project) }
  }
}

private struct WorktreeRowMenu: View {
  @Environment(AppModel.self) private var model
  let project: Project
  let row: WorktreeSummary
  let remove: () -> Void
  let close: () -> Void
  @Binding var resolutionMessage: String?

  var body: some View {
    let chat = row.chat.flatMap(model.threadInfo(for:))
    if let chat { Button("Open Chat") { close(); model.openWorktreeChat(chat.id) } }
    if let chat, !row.conflicts.isEmpty {
      Button("Ask Agent to Resolve…") {
        guard !Snapshots.isIsolatedRun else { return }
        Task {
          let plan = await Task.detached { Git.mergePlan(worktree: row.id) }.value
          let refusal = model.resolveWorktreeConflict(plan, chat: chat.id)
          close()
          resolutionMessage = refusal
          model.worktreeChanges.refresh(project.id)
        }
      }
    }
    if let chat, model.canMergeBranch(chat) {
      Button("Merge Branch into Base…") { close(); model.reviewMerge(of: chat) }
    } else if chat == nil, row.checkout.branch != nil, row.problem == nil {
      Button("Merge Branch into Base…") { close(); model.reviewMerge(at: row.id, project: project.id) }
    }
    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: row.id)]) }
    Divider()
    Button("Remove Worktree…", role: .destructive, action: remove)
      .disabled(row.checkout.isLocked || row.checkout.isPrunable)
  }
}
