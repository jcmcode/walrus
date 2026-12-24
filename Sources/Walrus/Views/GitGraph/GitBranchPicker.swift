import SwiftUI
import WalrusCore

/// The button over the graph that says which branches it shows, and opens the full list.
struct GitBranchPickerButton: View {
  let graph: GitGraphData
  let showRemotes: Bool
  let onGo: (GitBranchEntry) -> Void
  let onScope: (GitGraphScope) -> Void
  @State private var open = false
  @State private var hover = false

  var body: some View {
    let branches = graph.allBranches.filter { showRemotes || !$0.isRemote }
    Button { open.toggle() } label: {
      HStack(spacing: 5) {
        Image(systemName: "arrow.triangle.branch").font(.system(size: 10, weight: .medium))
        Text(title(count: branches.count)).font(Theme.ui(11, .medium)).truncationMode(.middle)
        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textMuted)
      }
      .foregroundStyle(Theme.text)
      .lineLimit(1)
      .padding(.horizontal, 8).frame(height: 24)
      .background(open || hover ? Theme.selected : Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help("Find a branch, or show only one beside \(graph.mainBranch ?? "main")")
    .popover(isPresented: $open, arrowEdge: .bottom) {
      GitBranchList(
        branches: branches, graph: graph,
        onGo: { open = false; onGo($0) },
        onScope: { open = false; onScope($0) })
    }
  }

  private func title(count: Int) -> String {
    switch graph.scope {
    case .all: return count == 1 ? "1 branch" : "All \(count) branches"
    case .branch(let name, _):
      let short = name.middleTruncated(to: 28)
      return name == graph.mainBranch ? "Only \(short)" : "\(short) and \(graph.mainBranch ?? "main")"
    }
  }
}

/// Every branch, searchable. A click goes to its latest commit; the button beside it narrows
/// the graph to that branch and the main one.
struct GitBranchList: View {
  let branches: [GitBranchEntry]
  let graph: GitGraphData
  let onGo: (GitBranchEntry) -> Void
  let onScope: (GitGraphScope) -> Void
  @State var query = ""
  @State private var highlighted: String?

  private var matches: [GitBranchEntry] {
    let q = query.trimmingCharacters(in: .whitespaces)
    return q.isEmpty ? branches : branches.filter { $0.name.localizedCaseInsensitiveContains(q) }
  }

  var body: some View {
    let matches = matches
    let active = matches.first { $0.id == highlighted } ?? matches.first
    VStack(alignment: .leading, spacing: 8) {
      GitFilterField(
        placeholder: "Find a branch", text: $query,
        onMove: { move($0, in: matches, from: active) },
        onSubmit: { if let active { onGo(active) } },
        maxWidth: .infinity)
        .frame(width: 356)
      if graph.scope != .all {
        GitScreenButton(title: "Show All Branches", symbol: "arrow.triangle.branch") { onScope(.all) }
      }
      ScrollViewReader { proxy in
        ScrollView {
          // Lazy is safe here: every row has the same fixed height.
          LazyVStack(spacing: 0) {
            ForEach(matches) { b in
              GitBranchListRow(
                branch: b, graph: graph, active: b.id == active?.id,
                onGo: { onGo(b) }, onOnly: { onScope(.branch(name: b.name, isRemote: b.isRemote)) })
            }
          }
        }
        .frame(width: 356, height: min(380, max(1, CGFloat(matches.count)) * GitBranchListRow.height))
        .onChange(of: query) { highlighted = nil }
        .onChange(of: highlighted) { _, id in if let id { proxy.scrollTo(id) } }
        .overlay {
          if matches.isEmpty {
            Text("No branch matches").font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
          }
        }
      }
    }
    .padding(10)
  }

  private func move(_ delta: Int, in matches: [GitBranchEntry], from active: GitBranchEntry?) {
    guard let i = matches.firstIndex(where: { $0.id == active?.id }) else { return }
    highlighted = matches[min(max(i + delta, 0), matches.count - 1)].id
  }
}

private struct GitBranchListRow: View {
  static let height: CGFloat = 30
  let branch: GitBranchEntry
  let graph: GitGraphData
  let active: Bool
  let onGo: () -> Void
  let onOnly: () -> Void
  @State private var hover = false

  var body: some View {
    let loaded = graph.node(branch.tipHash)
    let color = loaded.map { GitGraphStyle.laneColor($0.colorIndex) } ?? Theme.textMuted
    HStack(spacing: 7) {
      Group {
        if branch.isCurrent {
          Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(color)
        } else if branch.isRemote {
          Image(systemName: "cloud").font(.system(size: 9)).foregroundStyle(color)
        } else if loaded == nil {
          Circle().strokeBorder(color, lineWidth: 1).frame(width: 7, height: 7)
        } else {
          Circle().fill(color).frame(width: 7, height: 7)
        }
      }
      .frame(width: 12)
      Text(branch.name)
        .font(Theme.mono(11, branch.isCurrent ? .semibold : .regular)).foregroundStyle(Theme.text)
        .lineLimit(1).truncationMode(.middle)
      if branch.worktreePath != nil, !branch.isCurrent {
        Image(systemName: "folder").font(.system(size: 9)).foregroundStyle(Theme.textMuted)
      }
      Spacer(minLength: 4)
      if hover || active {
        Button("Show only", action: onOnly)
          .buttonStyle(.plain)
          .font(Theme.ui(11, .medium)).foregroundStyle(Theme.accent)
          .fixedSize()
          .help(branch.isMain ? "Show only \(branch.name)" : "Show only \(branch.name) and \(graph.mainBranch ?? "main")")
      }
      if let date = branch.date {
        Text(CompactAge.text(since: date))
          .font(Theme.ui(11)).monospacedDigit().foregroundStyle(Theme.textMuted).fixedSize()
          .frame(minWidth: 26, alignment: .trailing)
      }
    }
    .padding(.horizontal, 8).frame(height: Self.height)
    .background(
      active ? Theme.selected : hover ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
    .contentShape(Rectangle())
    .onTapGesture(perform: onGo)
    .onHover { hover = $0 }
    .help(help(loaded: loaded != nil))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      (branch.isRemote ? "Remote branch " : "Branch ") + branch.name + (branch.isCurrent ? ", checked out" : ""))
    .accessibilityAddTraits(.isButton)
    .accessibilityAction(.default, onGo)
    .accessibilityAction(named: "Show only this branch", onOnly)
  }

  private func help(loaded: Bool) -> String {
    var lines = [branch.name]
    if let path = branch.worktreePath { lines.append("Checked out in \(path)") }
    lines.append(loaded ? "Click to go to its latest commit" : "Not among the commits shown. Click to show only this branch.")
    return lines.joined(separator: "\n")
  }
}
