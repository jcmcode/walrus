import AppKit
import SwiftUI
import WalrusCore

enum GitGraphInspectorTab: CaseIterable {
  case commit, commands
  var title: String { self == .commit ? "Commit" : "Git commands" }
}

// MARK: - Commit

struct GitCommitInspector: View {
  let node: GitGraphNode
  let graph: GitGraphData
  let detail: GitCommitDetail?
  let loadingDetail: Bool
  let copiedHash: Bool
  let onCopyHash: () -> Void
  let onJumpToCommit: (String) -> Void
  /// Commit-only actions; branch tip actions live in `GitBranchSection`.
  let actions: [GitGraphAction]
  let perform: (GitGraphAction) -> Void
  var onOpenFile: ((GitCommitFileStat) -> Void)? = nil
  var onRevealFile: ((GitCommitFileStat) -> Void)? = nil
  var onShowPatchInTerminal: ((GitCommitFileStat) -> Void)? = nil
  /// Reset per commit via `.id(node.commit.hash)` in the parent.
  @State private var showsAllFiles = false
  @State private var showsAllBranches = false
  private static let filePreview = 12
  private static let branchPreview = 6
  private static let childPreview = 5

  var body: some View {
    let c = node.commit
    VStack(alignment: .leading, spacing: 18) {
      VStack(alignment: .leading, spacing: 7) {
        Text(c.subject)
          .font(Theme.ui(15, .semibold))
          .foregroundStyle(Theme.text)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
        if !c.body.isEmpty {
          Text(c.body)
            .font(Theme.ui(12))
            .foregroundStyle(Theme.textDim)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        }
        Text((c.author.isEmpty ? "" : "\(c.author) · ") + c.date.formatted(date: .abbreviated, time: .shortened))
          .font(Theme.ui(12))
          .foregroundStyle(Theme.textMuted)
          .fixedSize(horizontal: false, vertical: true)
        copyHashButton(c)
        if !actions.isEmpty {
          ChipFlowLayout(spacing: 6, lineSpacing: 6) {
            ForEach(actions) { action in
              GitScreenButton(title: action.title, symbol: action.symbol) { perform(action) }
            }
          }
          .padding(.top, 5)
        }
      }

      if graph.isDetachedHead && c.isHead { detachedWarning }
      connections
      if detail != nil || loadingDetail { files }
      branches
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func copyHashButton(_ c: GitGraphCommit) -> some View {
    Button(action: onCopyHash) {
      HStack(spacing: 5) {
        Text(c.shortHash).font(Theme.mono(11)).foregroundStyle(Theme.textDim)
        Image(systemName: copiedHash ? "checkmark" : "doc.on.doc")
          .font(.system(size: 10))
          .foregroundStyle(copiedHash ? Theme.green : Theme.textMuted)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("Copy commit hash \(c.hash)")
    .accessibilityLabel(copiedHash ? "Copied" : "Copy commit hash \(c.shortHash)")
  }

  private var connections: some View {
    let c = node.commit
    let links = graph.connections(of: node)
    let color = GitGraphStyle.laneColor(node.colorIndex)
    return VStack(alignment: .leading, spacing: 2) {
      SectionLabel("Connections").padding(.bottom, 3)
      connection("Branch") {
        HStack(spacing: 6) {
          Circle().fill(color).frame(width: 7, height: 7)
          Text(links.branchName ?? "Unnamed").font(Theme.mono(11, .medium)).foregroundStyle(Theme.text)
            .lineLimit(1).truncationMode(.middle)
          if !node.isOnMainSpine {
            Text(links.commitCount == 1 ? "1 commit" : "\(links.commitCount) commits")
              .font(Theme.ui(11)).foregroundStyle(Theme.textMuted).fixedSize()
          }
        }
        .help(links.branchName ?? "No branch or merge message names this line")
      }
      if let from = links.startedFrom { commitLink("Started from", from, showsBranch: true) }
      if let merge = links.mergedBy { commitLink("Merged by", merge, showsBranch: true) }
      ForEach(Array(c.parents.enumerated()), id: \.offset) { index, parent in
        let label = index == 0 ? (c.isMerge ? "Merged onto" : "Parent") : "Merged in"
        if let found = graph.node(parent) {
          // Avoid duplicating the parent already shown as "Started from".
          if index > 0 || found.id != links.startedFrom?.id { commitLink(label, found, showsBranch: c.isMerge) }
        } else {
          connection(label) {
            Text("\(parent.prefix(7)), not loaded").font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
              .help("Older than the commits loaded here")
          }
        }
      }
      let others = links.children.filter { $0.id != links.mergedBy?.id }
      let next = others.filter { $0.colorIndex == node.colorIndex }
        + others.filter { $0.colorIndex != node.colorIndex }
      ForEach(next.prefix(Self.childPreview)) { child in
        let merges = child.commit.parents.dropFirst().contains(c.hash)
        let same = child.colorIndex == node.colorIndex
        commitLink(merges ? "Merged by" : same ? "Next" : "Branched off", child, showsBranch: !same)
      }
      if next.count > Self.childPreview {
        connection("") {
          Text("and \(next.count - Self.childPreview) more").font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
        }
      }
    }
  }

  private func connection(_ label: String, @ViewBuilder _ value: () -> some View) -> some View {
    HStack(spacing: 8) {
      Text(label).font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
        .frame(width: 78, alignment: .leading)
      value()
      Spacer(minLength: 0)
    }
    .frame(height: 22)
  }

  private func commitLink(_ label: String, _ target: GitGraphNode, showsBranch: Bool) -> some View {
    Button { onJumpToCommit(target.commit.hash) } label: {
      connection(label) {
        Circle().fill(GitGraphStyle.laneColor(target.colorIndex)).frame(width: 7, height: 7)
        if showsBranch, let name = target.lineName {
          // Unfixed so a long branch name shares width with the subject.
          Text(name.middleTruncated(to: 24)).font(Theme.mono(11)).foregroundStyle(Theme.textDim)
            .lineLimit(1).truncationMode(.middle)
        }
        Text(target.commit.subject).font(Theme.ui(12)).foregroundStyle(Theme.accent)
          .lineLimit(1)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("Go to \(target.commit.shortHash): \(target.commit.subject)")
  }

  private var detachedWarning: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(Theme.amber)
      Text("You're on this commit, not on a branch (detached HEAD). Create a branch before you commit, or the new work is easy to lose.")
        .font(Theme.ui(12)).foregroundStyle(Theme.textDim)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Theme.amber.opacity(0.1), in: RoundedRectangle(cornerRadius: Theme.radius))
  }

  private var files: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 6) {
        if let d = detail {
          SectionLabel(d.files.count == 1 ? "1 file changed" : "\(d.files.count) files changed")
            .help(node.commit.isMerge ? "What this merge brought in, compared with its first parent" : "")
          Spacer()
          HStack(spacing: 6) {
            if d.totalAdded > 0 { Text("+\(d.totalAdded)").foregroundStyle(Theme.green) }
            if d.totalRemoved > 0 { Text("−\(d.totalRemoved)").foregroundStyle(Theme.red) }
          }
          .font(Theme.mono(11))
        } else {
          SectionLabel("Files changed")
          ProgressView().controlSize(.mini)
          Spacer()
        }
      }
      .padding(.bottom, 2)
      if let d = detail {
        if showsAllFiles {
          // Lazy is safe here: every row has the same fixed height.
          LazyVStack(spacing: 0) {
            ForEach(d.files) {
              CommitFileRow(
                file: $0, onOpen: onOpenFile, onReveal: onRevealFile, onShowPatch: onShowPatchInTerminal)
            }
          }
        } else {
          VStack(spacing: 0) {
            ForEach(d.files.prefix(Self.filePreview)) {
              CommitFileRow(
                file: $0, onOpen: onOpenFile, onReveal: onRevealFile, onShowPatch: onShowPatchInTerminal)
            }
          }
          if d.files.count > Self.filePreview {
            Button("Show all \(d.files.count) files") { showsAllFiles = true }
              .buttonStyle(.plain)
              .font(Theme.ui(12, .medium)).foregroundStyle(Theme.accent)
              .padding(.top, 4)
          }
        }
      }
    }
  }

  @ViewBuilder private var branches: some View {
    let names = GitGraphWording.containingBranches(node, detail: detail)
    if !names.isEmpty {
      VStack(alignment: .leading, spacing: 7) {
        HStack(spacing: 6) {
          SectionLabel(names.count == 1 ? "In 1 branch" : "In \(names.count) branches")
          Spacer()
          if let main = GitGraphWording.unmergedInto(node, graph: graph, detail: detail) {
            Text("Not in \(main) yet").font(Theme.ui(11)).foregroundStyle(Theme.textMuted).lineLimit(1)
          }
        }
        ChipFlowLayout(spacing: 12, lineSpacing: 6) {
          ForEach(showsAllBranches ? names[...] : names.prefix(Self.branchPreview), id: \.self) { name in
            let branch = graph.branches.first { $0.name == name }
            Button { if let branch { onJumpToCommit(branch.tipHash) } } label: {
              HStack(spacing: 5) {
                Circle().fill(branch.map { GitGraphStyle.laneColor($0.colorIndex) } ?? Theme.textMuted)
                  .frame(width: 6, height: 6)
                Text(name).font(Theme.mono(11)).foregroundStyle(Theme.textDim)
                  .lineLimit(1).truncationMode(.middle)
              }
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(branch == nil)
            .help(branch == nil ? name : "Go to the latest commit of \(name)")
          }
          if !showsAllBranches, names.count > Self.branchPreview {
            Button("Show all \(names.count)") { showsAllBranches = true }
              .buttonStyle(.plain)
              .font(Theme.ui(12, .medium)).foregroundStyle(Theme.accent)
          }
        }
      }
    }
  }
}

private struct CommitFileRow: View {
  let file: GitCommitFileStat
  var onOpen: ((GitCommitFileStat) -> Void)? = nil
  var onReveal: ((GitCommitFileStat) -> Void)? = nil
  var onShowPatch: ((GitCommitFileStat) -> Void)? = nil
  @State private var hover = false

  private var isDeleted: Bool { file.status.hasPrefix("D") }

  var body: some View {
    let dir = (file.path as NSString).deletingLastPathComponent
    HStack(spacing: 7) {
      Text(file.status)
        .font(Theme.mono(11, .medium))
        .foregroundStyle(gitStatusColor(file.status.first ?? "M"))
        .frame(width: 12, alignment: .leading)
      Text((file.path as NSString).lastPathComponent)
        .font(Theme.ui(12))
        .foregroundStyle(Theme.text)
        .lineLimit(1).truncationMode(.middle)
        .layoutPriority(1)
      if !dir.isEmpty {
        Text(dir)
          .font(Theme.ui(11))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1).truncationMode(.head)
      }
      Spacer(minLength: 4)
      HStack(spacing: 5) {
        if file.isBinary {
          Text("binary").foregroundStyle(Theme.textMuted)
        } else {
          if let a = file.added, a > 0 { Text("+\(a)").foregroundStyle(Theme.green) }
          if let r = file.removed, r > 0 { Text("−\(r)").foregroundStyle(Theme.red) }
        }
      }
      .font(Theme.mono(11))
      .fixedSize()
      .layoutPriority(2)
    }
    .padding(.horizontal, 4)
    .frame(height: 24)
    .background(hover ? Theme.raised.opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
    .padding(.horizontal, -4)
    .contentShape(Rectangle())
    .onHover { hover = $0 }
    .onTapGesture {
      if !isDeleted { onOpen?(file) }
    }
    .contextMenu {
      if let onOpen, !isDeleted {
        Button("Open File") { onOpen(file) }
      }
      Button("Copy Relative Path") { NSPasteboard.copyText(file.path) }
      if let onReveal {
        Button("Reveal in Finder") { onReveal(file) }
      }
      if let onShowPatch {
        Divider()
        Button("Show Commit Patch in Terminal") { onShowPatch(file) }
      }
    }
    .help(file.origPath.map { "\($0) → \(file.path)" } ?? file.path)
    .accessibilityElement(children: .combine)
  }
}

// MARK: - Commands

/// Copy/terminal suggestions for the selected commit; Walrus never runs them directly.
struct GitCommandsInspector: View {
  let node: GitGraphNode
  let graph: GitGraphData
  let detail: GitCommitDetail?
  let copiedCommandID: String?
  @Binding var category: GitCommandSuggestion.Category?
  let onCopy: (GitCommandSuggestion) -> Void
  let onOpenTerminal: (GitCommandSuggestion) -> Void

  var body: some View {
    let suggestions = GitGraphCommands.suggestions(
      for: node, in: graph, containingBranches: GitGraphWording.containingBranches(node, detail: detail))
    let shown = category.map { [$0] } ?? GitCommandSuggestion.Category.allCases
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 3) {
        Text(node.commit.subject)
          .font(Theme.ui(12, .medium)).foregroundStyle(Theme.text)
          .lineLimit(1)
        Text("Open in Terminal types the command for you. It runs when you press Return there.")
          .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
          .fixedSize(horizontal: false, vertical: true)
      }
      ChipFlowLayout(spacing: 2, lineSpacing: 2) {
        filter(nil, "All")
        filter(.inspect, "Diff and log")
        filter(.navigate, "Switch and branch")
        filter(.integrate, "Merge and rebase")
      }
      .padding(.horizontal, -8)  // the first name lines up with the text around it
      ForEach(shown, id: \.self) { group in
        let items = suggestions.filter { $0.category == group }
        if !items.isEmpty {
          VStack(alignment: .leading, spacing: 12) {
            if category == nil { SectionLabel(GitGraphWording.title(group)) }
            ForEach(items) { s in
              GitCommandRow(suggestion: s, copied: copiedCommandID == s.id, onOpenTerminal: { onOpenTerminal(s) }) {
                onCopy(s)
              }
            }
          }
        } else if category != nil {
          Text("Nothing in this group applies to this commit.")
            .font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
        }
      }
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func filter(_ value: GitCommandSuggestion.Category?, _ label: String) -> some View {
    let active = category == value
    return Button { category = value } label: {
      Text(label)
        .font(Theme.ui(11, .medium))
        .foregroundStyle(active ? Theme.text : Theme.textMuted)
        .padding(.horizontal, 8).frame(height: 22)
        .background(active ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(active ? .isSelected : [])
  }
}

struct GitCommandRow: View {
  let suggestion: GitCommandSuggestion
  let copied: Bool
  let onOpenTerminal: () -> Void
  let onCopy: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        InlineCodeText(
          raw: suggestion.title, baseFont: Theme.ui(12, .medium), monoFont: Theme.mono(11.5, .medium),
          baseColor: Theme.text, codeColor: Theme.text
        )
        .lineLimit(2)
        Spacer(minLength: 0)
        if !suggestion.isReadOnly {
          Text("Changes the repository").font(Theme.ui(11)).foregroundStyle(Theme.amber).fixedSize()
        }
      }
      VStack(alignment: .leading, spacing: 7) {
        // Never cut short: a command has to be readable in full before it is used.
        Text(suggestion.command)
          .font(Theme.mono(11.5))
          .foregroundStyle(Theme.text)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
        HStack(spacing: 14) {
          GitTextButton(
            title: copied ? "Copied" : "Copy", symbol: copied ? "checkmark" : "doc.on.doc",
            tint: copied ? Theme.green : nil, action: onCopy)
            .accessibilityLabel(copied ? "Copied" : "Copy \(suggestion.command)")
          GitTextButton(title: "Open in Terminal", symbol: "terminal", action: onOpenTerminal)
            .help("Types the command in a new terminal. You run it.")
            .accessibilityLabel("Open in Terminal: \(suggestion.command)")
        }
      }
      .padding(.horizontal, 9).padding(.vertical, 7)
      .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      InlineCodeText(raw: suggestion.explanation, baseFont: Theme.ui(11), monoFont: Theme.mono(10.5))
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

// MARK: - Key

struct GitGraphKey: View {
  let graph: GitGraphData

  var body: some View {
    let main = graph.mainBranch ?? "main"
    let here = graph.isDetachedHead ? Theme.amber : Theme.accent
    VStack(alignment: .leading, spacing: 9) {
      SectionLabel("Reading the graph")
      line("Commit on \(main)") { Circle().fill(Theme.accent).frame(width: 10, height: 10) }
      line("Commit on another branch, one color each") {
        HStack(spacing: 2) {
          ForEach(1..<4) { Circle().fill(GitGraphStyle.laneColor($0)).frame(width: 6, height: 6) }
        }
      }
      line("Where you are (HEAD)") { ring(here, 15, 9) }
      line("Merge of two branches") { ring(Theme.textDim, 10, 4) }
      line("Older commits not loaded") {
        Path { p in
          p.move(to: CGPoint(x: 1, y: 1))
          p.addLine(to: CGPoint(x: 1, y: 15))
        }
        .stroke(Theme.textMuted, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [3, 3]))
        .frame(width: 2, height: 16)
      }
      line("Branch you have checked out") { symbol("checkmark") }
      line("Also on the remote") { symbol("cloud") }
      Hairline().padding(.vertical, 1)
      HStack(spacing: 5) {
        KeyHint("↑")
        KeyHint("↓")
        Text("Step through commits, newest first").font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
      }
      HStack(spacing: 5) {
        KeyHint("⌥↑")
        KeyHint("⌥↓")
        Text("Stay on the same branch").font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
      }
      Text("Point at a line to see its branch. Click it to go to its latest commit.")
        .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
        .frame(width: 250, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    }
    .padding(14)
    .fixedSize()
  }

  private func line(_ text: String, @ViewBuilder _ mark: () -> some View) -> some View {
    HStack(spacing: 9) {
      mark().frame(width: 24, height: 16)
      Text(text).font(Theme.ui(12)).foregroundStyle(Theme.textDim)
    }
    .accessibilityElement(children: .combine)
  }

  private func ring(_ tint: Color, _ size: CGFloat, _ pip: CGFloat) -> some View {
    ZStack {
      Circle().strokeBorder(tint, lineWidth: 2).frame(width: size, height: size)
      Circle().fill(tint).frame(width: pip, height: pip)
    }
  }

  private func symbol(_ name: String) -> some View {
    Image(systemName: name).font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.textDim)
  }
}

// MARK: - Wording

@MainActor
enum GitGraphWording {
  static func title(_ category: GitCommandSuggestion.Category) -> String {
    switch category {
    case .inspect: "Diff and log"
    case .navigate: "Switch and branch"
    case .integrate: "Merge, rebase and cherry-pick"
    }
  }

  /// Filters out `git branch --contains`'s "(HEAD detached at …)" entry so it never enters a command.
  static func containingBranches(_ node: GitGraphNode, detail: GitCommitDetail?) -> [String] {
    let loaded = (detail?.containingBranches ?? []).filter { !$0.hasPrefix("(") }
    return loaded.isEmpty ? node.reachableFromBranches : loaded
  }

  /// Returns `main` only after local `git branch --contains` confirms the commit is absent from it.
  static func unmergedInto(_ node: GitGraphNode, graph: GitGraphData, detail: GitCommitDetail?) -> String? {
    guard let detail, let main = graph.mainBranch, !node.isOnMainSpine,
      graph.branches.contains(where: { $0.name == main && !$0.isRemote }),
      !detail.containingBranches.isEmpty, !detail.containingBranches.contains(main),
      !node.reachableFromBranches.contains(main)
    else { return nil }
    return main
  }

  static func distance(_ branch: GitBranchSummary, main: String?) -> String? {
    guard let main, !branch.isMain, let ahead = branch.aheadOfMain, let behind = branch.behindMain else { return nil }
    let count = { (n: Int) in n == 1 ? "1 commit" : "\(n) commits" }
    switch (ahead, behind) {
    case (0, 0): return "Same as `\(main)`"
    case (0, _): return "`\(main)` has everything here and \(count(behind)) more"
    case (_, 0): return "\(count(ahead)) ahead of `\(main)`"
    default: return "\(count(ahead)) ahead of `\(main)`, \(behind) behind"
    }
  }

  /// Staged in the composer for the user to send.
  static func finishRequest(_ operation: GitUnfinishedOperation) -> String {
    var text = "A \(operation.name) is unfinished in this folder"
    if let branch = operation.branch { text += " on `\(branch)`" }
    text += "."
    if !operation.conflicts.isEmpty {
      text += " These files conflict:\n" + operation.conflicts.map { "- `\($0)`" }.joined(separator: "\n") + "\n"
    }
    return text + " Resolve what is left, keeping the intent of both sides, then finish the \(operation.name). "
      + "Ask me if a choice isn't clear. Don't push."
  }

  static func branchHelp(_ b: GitBranchSummary, main: String?) -> String {
    var parts = [b.isRemote ? "Remote branch \(b.name)" : "Branch \(b.name)"]
    if b.isCurrent { parts.append("checked out") }
    if let main, !b.isMain, let ahead = b.aheadOfMain, let behind = b.behindMain {
      parts.append("\(ahead) ahead, \(behind) behind \(main)")
    }
    parts.append("click to go to its latest commit")
    return parts.joined(separator: " · ")
  }
}
