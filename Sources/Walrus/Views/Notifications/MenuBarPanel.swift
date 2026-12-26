import SwiftUI
import WalrusCore

struct MenuBarLabel: View {
  @Environment(AppModel.self) private var model
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    HStack(spacing: 3) {
      Image(nsImage: AppIconGlyph.resolve(model.config.appIcon.glyph).menuBarIcon)
        .renderingMode(.template)
        .accessibilityLabel("Walrus")
      if model.attention > 0 {
        Text("\(model.attention)")
      }
    }
    .onAppear { model.openMainWindow = { openWindow(id: "main") } }
  }
}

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
      !$0.archived && !$0.isHidden && model.existingSession($0.id)?.isBusy == true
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
      NotificationList(limit: 4, showHeader: false, width: 320)
      divider
      sectionTitle("Usage")
      UsagePanel()
      divider
      VStack(spacing: 0) {
        PanelButton(title: "New Chat", symbol: "square.and.pencil", shortcut: "⌘N", action: onNewThread)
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
    Hairline().padding(.vertical, 4)
  }

  private func sectionTitle(_ s: String) -> some View {
    SectionLabel(s)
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
        ChatLogo(thread: thread, size: 13)
          .frame(width: 18)
        VStack(alignment: .leading, spacing: 1) {
          Text(thread.title).font(Theme.ui(12, .medium)).foregroundStyle(Theme.text).lineLimit(1)
          HStack(spacing: 6) {
            // The list spans every project.
            Text([model.agentName(thread.agent), model.projects.count > 1 ? model.project(for: thread).map(model.menuName) : nil]
              .compactMap { $0 }.joined(separator: " · "))
              .font(Theme.ui(10.5)).foregroundStyle(Theme.textMuted).lineLimit(1)
            DeviceMark(thread: thread)
          }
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
