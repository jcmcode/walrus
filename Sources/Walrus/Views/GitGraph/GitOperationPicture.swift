import SwiftUI
import WalrusCore

/// The history before and after an operation. Both pictures sit on the same baseline, so the
/// commits they share line up and what is new rises above them.
struct GitOperationPictures: View {
  let plan: GitOperationPlan
  /// One above the other, where side by side would leave no room for the commit messages.
  let stacked: Bool

  var body: some View {
    let pictures = GitPicture.pair(plan)
    let layout = stacked
      ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
    let rows = stacked ? 0 : pictures.map(\.graph.nodes.count).max() ?? 0
    layout {
      ForEach(pictures) { GitPictureView(picture: $0, rows: rows, hidden: plan.hiddenCommits) }
    }
  }
}

/// One of the two pictures, with everything about it worked out: colors, marks and words.
struct GitPicture: Identifiable {
  let title: String
  var graph: GitGraphData
  let plan: GitOperationPlan
  let isAfter: Bool
  /// The lane color of each branch by name, the same in both pictures.
  let colors: [String: Int]
  var id: String { title }

  static func pair(_ plan: GitOperationPlan) -> [GitPicture] {
    guard let before = plan.before, !before.nodes.isEmpty else { return [] }
    let colors = branchColors([before, plan.after].compactMap { $0 }, first: plan.operation.branchNames)
    // The same picture twice explains nothing (opening a branch in a folder moves no branch).
    guard let after = plan.after, !after.nodes.isEmpty, after != before else {
      return [GitPicture(title: "Now", graph: before, plan: plan, isAfter: false, colors: colors)]
    }
    return [
      GitPicture(title: "Before", graph: before, plan: plan, isAfter: false, colors: colors),
      GitPicture(
        title: "After", graph: recolored(after, like: before, colors: colors), plan: plan, isAfter: true,
        colors: colors),
    ]
  }

  /// Lanes are colored in the order they appear, which an operation changes. A branch keeps the
  /// color it has in the first picture, and one with no lane of its own gets a free color, so its
  /// label isn't mistaken for main's. The branches the operation is about choose before others
  /// at the same commit, and a remote branch shares its local one's.
  private static func branchColors(_ graphs: [GitGraphData], first: Set<String>) -> [String: Int] {
    var colors: [String: Int] = [:]
    for graph in graphs {
      let rank = { (b: GitBranchSummary) in first.contains(b.name) ? 0 : b.isRemote ? 2 : 1 }
      for branch in graph.branches.sorted(by: { rank($0) < rank($1) }) where colors[branch.name] == nil {
        if branch.isRemote, let local = colors[GitGraph.stripRemotePrefix(branch.name)] {
          colors[branch.name] = local
        } else if branch.isMain {
          colors[branch.name] = 0
        } else if branch.colorIndex != 0, !colors.values.contains(branch.colorIndex) {
          colors[branch.name] = branch.colorIndex
        } else {
          colors[branch.name] = (1...).first { !colors.values.contains($0) }
        }
      }
    }
    return colors
  }

  private static func recolored(_ after: GitGraphData, like before: GitGraphData, colors: [String: Int]) -> GitGraphData {
    var map: [Int: Int] = [0: 0]
    let known = Dictionary(uniqueKeysWithValues: before.nodes.map { ($0.commit.hash, $0.colorIndex) })
    for node in after.nodes where map[node.colorIndex] == nil {
      if let color = known[node.commit.hash], color != 0 { map[node.colorIndex] = color }
    }
    // A lane of nothing but copies is told by the label on it.
    for branch in after.branches where map[branch.colorIndex] == nil { map[branch.colorIndex] = colors[branch.name] }
    var graph = after
    for i in graph.nodes.indices { graph.nodes[i].colorIndex = map[graph.nodes[i].colorIndex] ?? graph.nodes[i].colorIndex }
    for i in graph.edges.indices { graph.edges[i].colorIndex = map[graph.edges[i].colorIndex] ?? graph.edges[i].colorIndex }
    return graph
  }

  func mark(_ node: GitGraphNode) -> GitOperationPlan.Mark? {
    let mark = plan.marks[node.commit.hash]
    // Before the rebase the commits it replaces are ordinary ones.
    return mark == .replaced && !isAfter ? nil : mark
  }

  func isGhost(_ node: GitGraphNode) -> Bool {
    isAfter && [.replaced, .skipped].contains(plan.marks[node.commit.hash])
  }

  @MainActor func color(of ref: GitRef, on node: GitGraphNode) -> Color {
    if ref.kind == .head { return Theme.amber }
    return GitGraphStyle.laneColor(colors[ref.name] ?? node.colorIndex)
  }

  /// Switching moves no branch and adds no commit: what changes is where this folder is.
  var showsPlace: Bool {
    switch plan.operation {
    case .switchBranch, .checkoutCommit, .newBranch: true
    default: false
    }
  }

  func tag(_ node: GitGraphNode) -> String? {
    switch mark(node) {
    case .new: "new"
    case .copy: "copy"
    case .replaced: "replaced"
    case .skipped:
      if case .rebase(_, let onto) = plan.operation { "already in \(onto.name.middleTruncated(to: 18))" } else { "already there" }
    case nil: showsPlace && node.commit.isHead ? "this folder" : nil
    }
  }

  /// Names in the order they matter: those that moved, then the one checked out, then the rest.
  func labels(_ node: GitGraphNode) -> [GitRef] {
    node.commit.refs.filter { $0.kind != .tag }.enumerated().sorted { a, b in
      (rank(a.element), a.offset) < (rank(b.element), b.offset)
    }.map(\.element)
  }

  private func rank(_ ref: GitRef) -> Int {
    moved(ref) ? 0 : ref.isCurrent || ref.kind == .head ? 1 : ref.kind == .local ? 2 : 3
  }

  /// The label the operation creates, which has nowhere to move from.
  func created(_ ref: GitRef) -> Bool {
    moved(ref) && plan.before?.branches.contains { $0.name == ref.name && !$0.isRemote } == false
  }

  func moved(_ ref: GitRef) -> Bool { isAfter && ref.kind == .local && plan.movedBranches.contains(ref.name) }

  /// A row read aloud: "Merge fix-login into main, new commit, main moves here".
  func spoken(_ node: GitGraphNode) -> String {
    var parts = [node.commit.subject]
    switch mark(node) {
    case .new: parts.append("new commit")
    case .copy: parts.append("copy with a new ID")
    case .replaced: parts.append("old commit, replaced by a copy")
    case .skipped: parts.append("already in the target, not copied")
    case nil: break
    }
    for ref in labels(node) {
      if ref.kind == .head {
        parts.append("checked out without a branch")
      } else {
        parts.append((ref.kind == .remote ? "remote branch " : "branch ") + ref.name
          + (created(ref) ? " is created here" : moved(ref) ? " moves here" : "") + (ref.isCurrent ? ", checked out" : ""))
      }
    }
    return parts.joined(separator: ", ")
  }
}

private struct GitPictureView: View {
  let picture: GitPicture
  /// Rows of the taller picture; a shorter one leaves the difference empty at the top.
  let rows: Int
  let hidden: Int

  var body: some View {
    let graph = picture.graph
    let rowH = GitGraphStyle.compactRowHeight
    let railW = GitGraphStyle.railWidth(for: graph.laneCount)
    let painter = GitGraphPainter(
      graph: graph, rowHeight: rowH, ghosts: Set(graph.nodes.filter(picture.isGhost).map(\.row)))
    let shape = RoundedRectangle(cornerRadius: Theme.radius)
    VStack(alignment: .leading, spacing: 6) {
      SectionLabel(picture.title)
      VStack(alignment: .leading, spacing: 0) {
        ZStack(alignment: .topLeading) {
          VStack(spacing: 0) {
            ForEach(graph.nodes) { GitPictureRow(picture: picture, node: $0, railWidth: railW) }
          }
          Canvas { ctx, _ in
            painter.drawEdges(graph.edges, ctx)
            for node in graph.nodes { painter.drawNode(node, selected: false, ctx) }
          }
          .frame(width: railW, height: painter.height)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
        }
        .padding(.top, CGFloat(max(0, rows - graph.nodes.count)) * rowH)
        if hidden > 0 {
          Text("\(hidden) more \(hidden == 1 ? "commit" : "commits") not shown")
            .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
            .padding(.leading, railW).padding(.top, 2)
        }
      }
      .padding(.vertical, 8)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Theme.bg, in: shape)
      .overlay { shape.strokeBorder(Theme.border, lineWidth: 1) }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("History \(picture.title.lowercased())")
  }
}

private struct GitPictureRow: View {
  let picture: GitPicture
  let node: GitGraphNode
  let railWidth: CGFloat

  var body: some View {
    let ghost = picture.isGhost(node)
    let labels = picture.labels(node)
    HStack(spacing: 6) {
      if !labels.isEmpty { names(labels, showing: Self.fitting(labels)) }
      Text(node.commit.subject)
        .font(Theme.ui(12))
        .foregroundStyle(ghost ? Theme.textMuted : Theme.text)
        .frame(maxWidth: .infinity, alignment: .leading)
      if let tag = picture.tag(node) { GitPictureTag(text: tag, strong: !ghost && picture.mark(node) != .skipped) }
    }
    .lineLimit(1)
    .padding(.leading, railWidth).padding(.trailing, 10)
    .frame(height: GitGraphStyle.compactRowHeight)
    .help(node.commit.subject)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(picture.spoken(node))
  }

  /// As many names as leave the message most of the row; the rest are counted.
  private static func fitting(_ labels: [GitRef]) -> Int {
    var room = 34, count = 0
    for ref in labels.prefix(3) {
      room -= min(22, ref.name.count) + 4
      if room < 0 { break }
      count += 1
    }
    return max(1, count)
  }

  private func names(_ labels: [GitRef], showing count: Int) -> some View {
    let hidden = labels.dropFirst(count).map(\.name)
    return HStack(spacing: 5) {
      ForEach(labels.prefix(count)) { ref in
        GitPictureLabel(
          ref: ref, moved: picture.moved(ref), created: picture.created(ref), tint: picture.color(of: ref, on: node))
      }
      if !hidden.isEmpty {
        Text("+\(hidden.count)").font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
          .help(hidden.joined(separator: "\n"))
      }
    }
    .fixedSize()
  }
}

/// A branch name: filled with an arrow where it moves to (a plus where it is made), outlined
/// where it stays.
private struct GitPictureLabel: View {
  let ref: GitRef
  let moved: Bool
  let created: Bool
  let tint: Color

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Theme.corner(4))
    HStack(spacing: 3) {
      if moved {
        Image(systemName: created ? "plus" : "arrow.up").font(.system(size: 8, weight: .bold))
      } else if ref.kind == .remote {
        Image(systemName: "cloud").font(.system(size: 8.5))
      } else if ref.isCurrent || ref.kind == .head {
        Image(systemName: "checkmark").font(.system(size: 8, weight: .bold))
      }
      Text(ref.name.middleTruncated(to: 22)).font(Theme.mono(10.5, moved ? .semibold : .medium))
    }
    .lineLimit(1).fixedSize()
    .foregroundStyle(moved ? tint.contrastingInk : tint)
    .padding(.horizontal, 5).frame(height: 17)
    .background(moved ? tint : .clear, in: shape)
    .overlay { if !moved { shape.strokeBorder(tint.opacity(0.6), lineWidth: 1) } }
  }
}

private struct GitPictureTag: View {
  let text: String
  let strong: Bool

  var body: some View {
    Text(text)
      .font(Theme.ui(10.5, .medium))
      .foregroundStyle(strong ? Theme.text : Theme.textMuted)
      .lineLimit(1).fixedSize()
      .padding(.horizontal, 5).frame(height: 16)
      .background(strong ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: Theme.corner(4)))
  }
}

extension GitOperation {
  /// The branches it is about, as the graph names them.
  fileprivate var branchNames: Set<String> {
    switch self {
    case .switchBranch(let branch): [branch.name]
    case .newBranch(let name, _), .newWorktree(let name, _): [name]
    case .merge(let source, let target, _): [source.name, target]
    case .rebase(let branch, let target): [branch, target.name]
    case .checkoutCommit, .removeWorktree: []
    }
  }
}
