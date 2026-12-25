import SwiftUI
import WalrusCore

/// Code view's icon strip, at the sidebar's left edge, one icon for each `SideTool`. It stays
/// when the sidebar is put away or has no room, so the tools are a click away.
struct SideToolStrip: View {
  @Environment(AppModel.self) private var model
  static let width: CGFloat = 42

  var body: some View {
    VStack(spacing: 4) {
      ForEach(SideTool.allCases, id: \.self) { SideToolButton(tool: $0) }
      Spacer(minLength: 0)
    }
    .padding(.top, 6)
    .frame(width: Self.width)
    .frame(maxHeight: .infinity)
  }
}

/// The strip on its own, with the sidebar away.
struct SideToolRail: View {
  var body: some View {
    SideToolStrip()
      .themedSurface(Theme.isGlass ? .floating : .sidebar,
        in: RoundedRectangle(cornerRadius: Theme.isGlass ? Theme.floatingRadius : 0, style: .continuous))
      .padding(Theme.isGlass ? Theme.floatingInset : 0)
  }
}

/// Its own view, so a count that changes redraws one icon and not the tool beside it.
private struct SideToolButton: View {
  @Environment(AppModel.self) private var model
  /// Optional: snapshots draw the sidebar without the window's poll.
  @Environment(ChromeGitMonitor.self) private var git: ChromeGitMonitor?
  let tool: SideTool
  @State private var hover = false

  var body: some View {
    let active = model.columnShown && model.columnTool == tool
    let count = badge
    Button {
      withAnimation(Theme.snappy) { model.toggleTool(tool) }
    } label: {
      Image(systemName: tool.symbol)
        .font(.system(size: 15))
        .foregroundStyle(active ? Theme.accent : hover ? Theme.text : Theme.textMuted)
        .frame(width: 32, height: 32)
        .background(active ? Theme.selected : (hover ? Theme.raised : .clear), in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(alignment: .topTrailing) {
          if count > 0 {
            ChromeBadge(text: "\(min(count, 99))", color: Theme.amber).offset(x: 4, y: -3)
          }
        }
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help("\(tool.title) (\(tool.shortcut))")
    .accessibilityLabel(count > 0 ? "\(tool.title), \(count) \(tool == .chats ? "waiting for you" : "changed")" : tool.title)
    .accessibilityAddTraits(active ? .isSelected : [])
  }

  /// Files waiting to be committed, and threads waiting for the user.
  private var badge: Int {
    switch tool {
    case .files: 0
    case .sourceControl: git?.summary(in: model.workPlace?.cwd)?.changed ?? 0
    case .chats: model.threadsNeedingYou
    }
  }
}
