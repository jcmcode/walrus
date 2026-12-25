import AppKit
import SwiftUI
import WalrusCore

/// The commit rows with their lanes drawn over them. Every row is the same height, so the
/// stack can be lazy and the drawing lines up without measuring anything.
struct CommitGraphList: View {
  let snapshot: CommitGraphSnapshot
  let open: () -> Void
  let perform: (GitGraphAction) -> Void

  static let rowHeight: CGFloat = 24
  private static let leftPadding: CGFloat = 11
  private static let rightPadding: CGFloat = 10
  /// Many lanes are squeezed together, so the subjects keep most of a narrow side bar.
  private static let widestSpread: CGFloat = 60

  var body: some View {
    let graph = snapshot.graph
    let lanes = max(1, graph.laneCount)
    let spacing = lanes == 1 ? 12 : max(4, min(12, Self.widestSpread / CGFloat(lanes - 1)))
    let rail = Self.leftPadding + CGFloat(lanes - 1) * spacing + Self.rightPadding
    let painter = GitGraphPainter(
      graph: graph, rowHeight: Self.rowHeight, laneSpacing: spacing, leftPadding: Self.leftPadding,
      background: Theme.sidebar)

    ScrollView {
      VStack(spacing: 0) {
        ZStack(alignment: .topLeading) {
          LazyVStack(spacing: 0) {
            ForEach(graph.nodes) { node in
              CommitGraphRow(node: node, snapshot: snapshot, rail: rail, open: open, perform: perform)
            }
          }
          Canvas { ctx, _ in
            painter.drawEdges(graph.edges, ctx)
            for node in graph.nodes { painter.drawNode(node, selected: false, ctx) }
          }
          .frame(width: rail, height: painter.height)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
        }
        if graph.wasTruncated {
          Button(action: open) {
            Text("Older commits are in the full graph")
              .font(Theme.ui(11)).foregroundStyle(Theme.textMuted).lineLimit(1)
              .frame(maxWidth: .infinity).frame(height: Self.rowHeight)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      }
    }
  }
}

private struct CommitGraphRow: View {
  let node: GitGraphNode
  let snapshot: CommitGraphSnapshot
  let rail: CGFloat
  let open: () -> Void
  let perform: (GitGraphAction) -> Void
  @State private var hover = false

  var body: some View {
    let c = node.commit
    let labels = GitRefLabel.labels(c.refs, showRemotes: true)
    HStack(spacing: 6) {
      Text(c.subject)
        .font(Theme.ui(12, c.isHead ? .semibold : .regular))
        .foregroundStyle(c.isMerge ? Theme.textDim : Theme.text)
        .lineLimit(1).truncationMode(.tail)
        .frame(maxWidth: .infinity, alignment: .leading)
      if let first = labels.first {
        CommitGraphPill(label: first, color: GitGraphStyle.laneColor(node.colorIndex))
          .contextMenu {
            GitRefMenu(
              ref: first.ref, commit: c, graph: snapshot.graph, worktrees: snapshot.worktrees, showRemotes: true,
              perform: perform)
          }
        if labels.count > 1 {
          // The rest are in the row's menu, under their names.
          Text("+\(labels.count - 1)")
            .font(Theme.ui(10)).foregroundStyle(Theme.textMuted).fixedSize()
            .help(labels.dropFirst().map(\.ref.name).joined(separator: "\n"))
        }
      }
    }
    .padding(.leading, rail).padding(.trailing, 8)
    .frame(height: CommitGraphList.rowHeight)
    .background(hover ? Theme.raised.opacity(0.6) : .clear)
    .contentShape(Rectangle())
    .onTapGesture(perform: open)
    .onHover { hover = $0 }
    .help(help)
    .contextMenu {
      GitCommitMenu(
        commit: c, graph: snapshot.graph, worktrees: snapshot.worktrees, showRemotes: true, perform: perform)
    }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isButton)
    .accessibilityAction(.default, open)
  }

  private var help: String {
    let c = node.commit
    let who = [c.shortHash, c.author, c.date.formatted(date: .abbreviated, time: .shortened)]
    return c.subject + "\n" + who.filter { !$0.isEmpty }.joined(separator: " · ")
  }
}

/// A branch or tag name. The checked-out one is filled in.
private struct CommitGraphPill: View {
  let label: GitRefLabel
  let color: Color

  var body: some View {
    let ref = label.ref
    let here = ref.isCurrent || ref.kind == .head
    let tint = ref.kind == .head ? Theme.amber : ref.kind == .tag ? Theme.textMuted : color
    HStack(spacing: 3) {
      if here { icon("checkmark").fontWeight(.bold) }
      if ref.kind == .remote { icon("cloud") }
      if ref.kind == .tag { icon("tag") }
      Text(ref.name.middleTruncated(to: 14)).font(Theme.mono(10, here ? .semibold : .medium))
      if !label.remotes.isEmpty { icon("cloud").opacity(0.75) }
    }
    .foregroundStyle(here ? tint.contrastingInk : tint)
    .lineLimit(1).fixedSize()
    .padding(.horizontal, 5).frame(height: 15)
    .background(here ? tint : tint.opacity(0.14), in: RoundedRectangle(cornerRadius: Theme.corner(4)))
    .help(label.help)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(label.help)
  }

  private func icon(_ name: String) -> some View {
    Image(systemName: name).font(.system(size: 8))
  }
}
