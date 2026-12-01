import SwiftUI
import WalrusCore

/// Menu bar icon: reflects idle / working / needs input (with count).
struct MenuBarLabel: View {
  @Environment(AppModel.self) private var model
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    HStack(spacing: 3) {
      if model.attention > 0 {
        Image(systemName: "bell.badge.fill")
        Text("\(model.attention)")
      } else if model.running > 0 {
        Image(systemName: "waveform")
      } else {
        Image(systemName: model.notifications.unread > 0 ? "terminal.fill" : "terminal")
      }
    }
    .onAppear { model.openMainWindow = { openWindow(id: "main") } }
  }
}

/// The `.window`-style menu bar panel.
struct MenuBarContent: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    MenuBarPanelView(
      onJump: { model.select($0) },
      onNewThread: {
        model.showMainWindow()
        model.newThreadProject = model.newThreadTarget
      },
      onOpen: { model.showMainWindow() },
      onQuit: { NSApp.terminate(nil) })
  }
}

struct MenuBarPanelView: View {
  @Environment(AppModel.self) private var model
  var onJump: (UUID) -> Void
  var onNewThread: () -> Void
  var onOpen: () -> Void
  var onQuit: () -> Void

  private var live: [ThreadInfo] {
    model.threads.filter {
      guard !$0.archived, !$0.isHidden else { return false }
      switch model.status(of: $0) {
      case .working, .starting, .needsInput: return true
      default: return false
      }
    }
    .sorted { a, b in
      let an = model.status(of: a) == .needsInput, bn = model.status(of: b) == .needsInput
      return an != bn ? an : a.updated > b.updated
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      sectionTitle("Threads")
      let rows = live
      if rows.isEmpty {
        Text("Nothing running").font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted)
          .padding(.horizontal, 12).padding(.bottom, 8)
      } else {
        ForEach(rows.prefix(6)) { t in MenuThreadRow(thread: t) { onJump(t.id) } }
        if rows.count > 6 {
          Text("+\(rows.count - 6) more").font(Theme.ui(10.5)).foregroundStyle(Theme.textFaint)
            .padding(.horizontal, 12).padding(.bottom, 6)
        }
      }
      divider
      HStack {
        sectionTitle("Notifications")
        Spacer()
        if model.notifications.unread > 0 {
          Button("Mark all read") { model.markAllNotificationsRead() }
            .buttonStyle(NotificationLinkStyle()).padding(.trailing, 12)
        }
      }
      NotificationList(onOpen: {}, limit: 4, showHeader: false, width: 320)
      divider
      sectionTitle("Usage")
      UsagePanel()
      divider
      VStack(spacing: 0) {
        PanelButton(title: "New Thread", symbol: "plus", shortcut: "⌘N", action: onNewThread)
          .disabled(model.projects.isEmpty)
        PanelButton(title: "Open Walrus", symbol: "macwindow", shortcut: nil, action: onOpen)
        PanelButton(title: "Quit Walrus", symbol: "power", shortcut: "⌘Q", action: onQuit)
      }
      .padding(.vertical, 4)
    }
    .frame(width: 320)
    .background(Theme.panel)
  }

  private var divider: some View {
    Rectangle().fill(Theme.border).frame(height: 1).padding(.vertical, 4)
  }

  private func sectionTitle(_ s: String) -> some View {
    Text(s.uppercased())
      .font(Theme.ui(9.5, .semibold)).tracking(0.6).foregroundStyle(Theme.textFaint)
      .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 4)
  }
}

private struct MenuThreadRow: View {
  @Environment(AppModel.self) private var model
  let thread: ThreadInfo
  var action: () -> Void
  @State private var hover = false

  var body: some View {
    let st = model.status(of: thread)
    let needs = st == .needsInput
    Button(action: action) {
      HStack(spacing: 9) {
        AgentLogo(agent: thread.agent, size: 13)
          .frame(width: 18)
        VStack(alignment: .leading, spacing: 1) {
          Text(thread.title).font(Theme.ui(12, .medium)).foregroundStyle(Theme.text).lineLimit(1)
          Text(model.config.agent(thread.agent)?.name ?? thread.agent)
            .font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted)
        }
        Spacer(minLength: 6)
        Text(needs ? "Needs input" : st == .starting ? "Starting" : "Working")
          .font(Theme.ui(10, .medium))
          .foregroundStyle(needs ? Theme.amber : Theme.blue)
          .padding(.horizontal, 6).padding(.vertical, 2)
          .background((needs ? Theme.amber : Theme.blue).opacity(0.14), in: Capsule())
      }
      .padding(.horizontal, 12).padding(.vertical, 5)
      .background(hover ? Theme.raised : .clear)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
  }
}

private struct PanelButton: View {
  let title: String
  let symbol: String
  let shortcut: String?
  let action: () -> Void
  @Environment(\.isEnabled) private var enabled
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 9) {
        Image(systemName: symbol).font(.system(size: 11)).frame(width: 18)
        Text(title).font(Theme.ui(12))
        Spacer()
        if let shortcut { Text(shortcut).font(Theme.mono(10)).foregroundStyle(Theme.textFaint) }
      }
      .foregroundStyle(enabled ? Theme.text : Theme.textFaint)
      .padding(.horizontal, 12).padding(.vertical, 5)
      .background(hover && enabled ? Theme.raised : .clear)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
  }
}
