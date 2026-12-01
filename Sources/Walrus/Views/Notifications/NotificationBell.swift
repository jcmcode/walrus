import SwiftUI
import WalrusCore

/// Bell button with an unread badge; click opens the notifications popover.
/// Self-contained: drop into any toolbar as `NotificationBell()`.
struct NotificationBell: View {
  @Environment(AppModel.self) private var model
  @State private var open = false
  @State private var hover = false

  var body: some View {
    Button {
      open.toggle()
    } label: {
      Image(systemName: model.notifications.unread > 0 ? "bell.fill" : "bell")
        .font(.system(size: 13, weight: .regular))
        .foregroundStyle(hover || open ? Theme.text : Theme.textDim)
        .frame(width: 26, height: 24)
        .background(hover || open ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(alignment: .topTrailing) {
          if model.notifications.unread > 0 {
            NotificationBadge(count: model.notifications.unread)
              .offset(x: 4, y: -3)
          }
        }
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help("Notifications")
    .popover(isPresented: $open, arrowEdge: .bottom) {
      NotificationList(onOpen: { open = false })
        .environment(model)
    }
  }
}

struct NotificationBadge: View {
  let count: Int
  var body: some View {
    Text(count > 99 ? "99+" : "\(count)")
      .font(.system(size: 8.5, weight: .bold)).monospacedDigit()
      .foregroundStyle(.white)
      .padding(.horizontal, count > 9 ? 4 : 0)
      .frame(minWidth: 13, minHeight: 13)
      .background(Theme.red, in: Capsule())
      .overlay(Capsule().strokeBorder(Theme.bg, lineWidth: 1.5))
  }
}

/// Popover content: grouped feed with mark-all-read and clear.
struct NotificationList: View {
  @Environment(AppModel.self) private var model
  var onOpen: () -> Void = {}
  /// Cap the number of rows (menu bar panel shows a few).
  var limit: Int? = nil
  var showHeader = true
  var width: CGFloat = 340

  var body: some View {
    let feed = model.notifications
    VStack(spacing: 0) {
      if showHeader { header(feed) }
      if feed.items.isEmpty {
        VStack(spacing: 6) {
          Image(systemName: "bell.slash").font(.system(size: 20)).foregroundStyle(Theme.textFaint)
          Text("You're all caught up").font(Theme.ui(12)).foregroundStyle(Theme.textMuted)
        }
        .frame(maxWidth: .infinity, minHeight: 110)
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 0) {
            let g = feed.grouped()
            let today = limit.map { Array(g.today.prefix($0)) } ?? g.today
            let earlier = limit.map { Array(g.earlier.prefix(max(0, $0 - today.count))) } ?? g.earlier
            section("Today", today)
            section("Earlier", earlier)
          }
          .padding(.vertical, 4)
        }
        .frame(maxHeight: limit == nil ? 420 : .infinity)
      }
    }
    .frame(width: width)
    .background(Theme.panel)
  }

  private func header(_ feed: NotificationFeed) -> some View {
    HStack(spacing: 10) {
      Text("Notifications").font(Theme.ui(12.5, .semibold)).foregroundStyle(Theme.text)
      Spacer()
      Button("Mark all read") { model.markAllNotificationsRead() }
        .disabled(feed.unread == 0)
      Button("Clear") { model.clearNotifications() }
        .disabled(feed.items.isEmpty)
    }
    .buttonStyle(NotificationLinkStyle())
    .padding(.horizontal, 12).padding(.vertical, 9)
    .overlay(alignment: .bottom) { Rectangle().fill(Theme.border).frame(height: 1) }
  }

  @ViewBuilder
  private func section(_ title: String, _ items: [AppNotification]) -> some View {
    if !items.isEmpty {
      Text(title.uppercased())
        .font(Theme.ui(9.5, .semibold)).tracking(0.6)
        .foregroundStyle(Theme.textFaint)
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 3)
      ForEach(items) { n in
        NotificationRow(n: n) {
          model.open(n)
          onOpen()
        }
      }
    }
  }
}

struct NotificationLinkStyle: ButtonStyle {
  @Environment(\.isEnabled) private var enabled
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(Theme.ui(11))
      .foregroundStyle(enabled ? Theme.blue : Theme.textFaint)
      .opacity(configuration.isPressed ? 0.6 : 1)
  }
}

struct NotificationRow: View {
  @Environment(AppModel.self) private var model
  let n: AppNotification
  var action: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      HStack(alignment: .top, spacing: 9) {
        icon
        VStack(alignment: .leading, spacing: 2) {
          Text(n.title)
            .font(Theme.ui(12, n.read ? .regular : .semibold))
            .foregroundStyle(n.read ? Theme.textDim : Theme.text)
            .lineLimit(1)
          if !n.body.isEmpty {
            Text(n.body).font(Theme.ui(11)).foregroundStyle(Theme.textMuted).lineLimit(2)
          }
        }
        Spacer(minLength: 6)
        VStack(alignment: .trailing, spacing: 5) {
          Text(Self.ago(n.date)).font(Theme.mono(9.5)).foregroundStyle(Theme.textFaint)
          Circle().fill(n.read ? .clear : Theme.blue).frame(width: 6, height: 6)
        }
      }
      .padding(.horizontal, 12).padding(.vertical, 7)
      .background(hover ? Theme.raised : .clear)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
  }

  @ViewBuilder private var icon: some View {
    ZStack {
      Circle().fill(tint.opacity(0.14)).frame(width: 24, height: 24)
      if let a = n.agent, n.kind == .finished || n.kind == .needsInput {
        AgentLogo(agent: a, size: 12)
      } else {
        Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(tint)
      }
    }
    .overlay(alignment: .bottomTrailing) {
      if n.kind == .needsInput {
        Image(systemName: "exclamationmark.circle.fill")
          .font(.system(size: 9)).foregroundStyle(Theme.amber)
          .background(Circle().fill(Theme.panel)).offset(x: 3, y: 3)
      } else if n.kind == .finished {
        Image(systemName: "checkmark.circle.fill")
          .font(.system(size: 9)).foregroundStyle(Theme.green)
          .background(Circle().fill(Theme.panel)).offset(x: 3, y: 3)
      }
    }
  }

  private var symbol: String {
    switch n.kind {
    case .finished: "checkmark"
    case .needsInput: "hand.raised.fill"
    case .error: "exclamationmark.triangle.fill"
    case .ci: n.body.contains("failing") ? "xmark.circle.fill" : "checkmark.circle.fill"
    case .review: "text.bubble.fill"
    case .github: "arrow.triangle.pull"
    case .usage: "gauge.with.dots.needle.67percent"
    }
  }

  private var tint: Color {
    switch n.kind {
    case .finished: Theme.green
    case .needsInput: Theme.amber
    case .error: Theme.red
    case .ci: n.body.contains("failing") ? Theme.red : Theme.green
    case .review: Theme.purple
    case .github: Theme.blue
    case .usage: Theme.amber
    }
  }

  static func ago(_ d: Date, now: Date = Date()) -> String {
    let s = Int(now.timeIntervalSince(d))
    if s < 60 { return "now" }
    if s < 3600 { return "\(s / 60)m" }
    if s < 86400 { return "\(s / 3600)h" }
    return "\(s / 86400)d"
  }
}
