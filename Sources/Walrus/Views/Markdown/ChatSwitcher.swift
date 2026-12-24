import AppKit
import SwiftUI
import WalrusCore

/// Above the chat in Code view: the split's panes, one click away, with their status, so an
/// agent that finishes or needs an answer still shows while you are in the code; then the two
/// ways to have the room back, hiding the chat (the rail keeps it) and closing it.
struct ChatSwitcher: View {
  @Environment(AppModel.self) private var model
  let panes: [UUID]
  static let height: CGFloat = 29

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 2) {
        ScrollViewReader { scroller in
          ScrollView(.horizontal) {
            HStack(spacing: 2) {
              ForEach(panes, id: \.self) { id in
                ChatSwitcherTab(id: id, active: model[selected: id], showsTitle: panes.count <= 2 || model[selected: id]).id(id)
              }
              if panes.isEmpty { newChat }
            }
            .padding(.leading, 6)
          }
          .scrollIndicators(.never)
          .onChange(of: model.workspace.active, initial: true) { _, id in if let id { scroller.scrollTo(id) } }
        }
        Menu {
          ChatPaneMenu(id: model.workspace.active)
        } label: {
          icon("ellipsis")
        }
        .menuStyle(.button).buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Hand off, stop, close or archive this chat")
        .accessibilityLabel("Chat actions")
        Button { model.toggleChatBesideEditor() } label: { icon("sidebar.right") }
          .buttonStyle(.plain)
          .help("Hide the chat. Its button on the right brings it back.")
          .accessibilityLabel("Hide Chat")
          .padding(.trailing, 5)
      }
      .frame(height: Self.height - 1)
      .background(Theme.sidebar)
      Hairline()
    }
  }

  private var newChat: some View {
    HStack(spacing: 5) {
      Image(systemName: "square.and.pencil").font(.system(size: 10.5)).foregroundStyle(Theme.textMuted)
      Text("New Chat").font(Theme.ui(11.5, .semibold)).foregroundStyle(Theme.text)
      TabCloseButton(label: "Close New Chat") { model.closeNewChatBesideCode() }
    }
    .padding(.leading, 7).padding(.trailing, 4)
    .frame(height: 22)
    .background(Theme.bg, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))
  }

  private func icon(_ symbol: String) -> some View {
    Image(systemName: symbol)
      .font(.system(size: 10.5, weight: .semibold))
      .foregroundStyle(Theme.textMuted)
      .frame(width: 22, height: 20)
      .contentShape(Rectangle())
  }

  /// What closing does to a pane, in one or two words.
  @MainActor static func closeTitle(_ id: UUID, in model: AppModel) -> String {
    if let entry = ScratchStore.shared.entry(id) { return entry.item.isTerminal ? "Close Terminal" : "Close Note" }
    return model.browsers.page(pane: id) != nil ? "Hide Browser" : "Close Chat"
  }

  @MainActor static func title(_ id: UUID, in model: AppModel) -> String {
    model.threadInfo(for: id)?.title ?? ScratchStore.shared.entry(id)?.title
      ?? model.browsers.page(pane: id).map { "Browser · \($0.thread.title)" } ?? "Pane"
  }
}

private struct ChatSwitcherTab: View {
  @Environment(AppModel.self) private var model
  let id: UUID
  let active: Bool
  let showsTitle: Bool
  @State private var hovered = false

  var body: some View {
    let thread = model.threadInfo(for: id)
    let title = ChatSwitcher.title(id, in: model)
    let status = model.existingSession(id)?.status ?? .idle
    let unread = !active && model[unread: id]
    let device = thread.flatMap(model.deviceLabel)
    let place = device.map { " on \($0)" } ?? ""
    HStack(spacing: 3) {
      Button { model.focusPane(id) } label: {
        HStack(spacing: 5) {
          if let thread {
            ChatLogo(thread: thread, size: 11).frame(width: 13, height: 13)
            StatusDot(status: status)
          } else {
            Image(systemName: ScratchStore.shared.entry(id)?.item.isTerminal == true ? "terminal" : "globe")
              .font(.system(size: 10)).foregroundStyle(Theme.textMuted).frame(width: 13)
          }
          if showsTitle {
            Text(title)
              .font(Theme.ui(11.5, active ? .semibold : .medium))
              .foregroundStyle(active ? Theme.text : Theme.textDim)
              .lineLimit(1).truncationMode(.tail)
              .frame(maxWidth: 210, alignment: .leading)
              .fixedSize()
          }
          if let device, showsTitle {
            DeviceMarkLabel(name: device, size: 10, color: active ? Theme.textDim : Theme.textMuted, limit: 12)
          } else if device != nil {
            Image(systemName: DeviceBadge.symbol).font(.system(size: 8.5)).foregroundStyle(Theme.textMuted)
              .accessibilityHidden(true)
          }
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(active ? title + place : "Show “\(title)”\(place) beside the code (⌥⌘→ steps through them)")
      .accessibilityLabel(unread ? "\(title)\(place), unread" : title + place)
      .accessibilityValue(status == .needsInput ? "Waiting for you" : status == .working ? "Working" : status == .error ? "Error" : "")
      .accessibilityAddTraits(active ? .isSelected : [])
      if showsTitle {
        ZStack {
          if unread, !hovered { unreadDot } else { close.opacity(hovered || active ? 1 : 0) }
        }
        .frame(width: 15, height: 15)
      } else if unread, !hovered {
        unreadDot.padding(.trailing, 3)
      }
    }
    // A tab without its title has no room to spare: the ✕ comes over the status, and the logo
    // still picks the chat.
    .overlay(alignment: .trailing) { if !showsTitle, hovered { close.background(Theme.raised) } }
    .padding(.leading, 7).padding(.trailing, 4)
    .frame(height: 22)
    .background(active ? Theme.bg : hovered ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(active ? Theme.border : .clear, lineWidth: 1))
    .layoutPriority(active ? 1 : 0)
    .onHover { hovered = $0 }
    .contextMenu { ChatPaneMenu(id: id) }
  }

  private var unreadDot: some View { Circle().fill(Theme.accent).frame(width: 5, height: 5) }

  private var close: some View {
    TabCloseButton(label: "\(ChatSwitcher.closeTitle(id, in: model)): \(ChatSwitcher.title(id, in: model))", help: closeHelp) {
      model.closeAnyPane(id)
    }
  }

  private var closeHelp: String {
    guard model.threadInfo(for: id) != nil else { return ChatSwitcher.closeTitle(id, in: model) }
    return "Close this chat. It stays in the list, and an agent at work keeps going."
  }
}

private struct TabCloseButton: View {
  let label: String
  var help = "Close"
  let action: () -> Void
  @State private var hovered = false

  var body: some View {
    Button(action: action) {
      Image(systemName: "xmark")
        .font(.system(size: 8, weight: .bold))
        .foregroundStyle(hovered ? Theme.text : Theme.textMuted)
        .frame(width: 15, height: 15)
        .background(hovered ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: Theme.corner(3)))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .help(help)
    .accessibilityLabel(label)
  }
}

/// The ⋯ menu above the chat, and a tab's context menu. A view of its own, so nothing here is
/// worked out until it opens.
private struct ChatPaneMenu: View {
  @Environment(AppModel.self) private var model
  /// Nil for a new chat, which has no thread yet.
  let id: UUID?

  var body: some View {
    if let id {
      let thread = model.threadInfo(for: id)
      if let thread, model.canHandOff(thread) {
        Button("Hand Off to Agent…") { model.openHandoff(thread) }
      }
      if let session = model.existingSession(id), session.isBusy {
        Button("Stop Agent") { session.cancel() }
      }
      Divider()
      Button(ChatSwitcher.closeTitle(id, in: model)) { model.closeAnyPane(id) }
      if let thread, !thread.archived, !thread.isSubagent {
        Button(model.archiveTitle(for: thread)) { model.archiveThread(thread) }
      }
    } else {
      Button("Close New Chat") { model.closeNewChatBesideCode() }
    }
    Divider()
    Button("Show in Agents") {
      if let id { model.focusPane(id) }
      model.hideMarkdownPanel()
    }
  }
}

/// The rail's way back to a chat that was hidden or closed beside the code. It speaks for every
/// pane out of sight: one that waits for an answer mustn't go unnoticed.
struct ChatRailButton: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    let id = model.hiddenChat
    let panes = model.workspace.threadIDs.isEmpty ? [id].compactMap { $0 } : model.workspace.threadIDs
    let statuses = panes.compactMap { model.existingSession($0)?.status }
    let status = [ThreadStatus.needsInput, .error, .working].first(where: statuses.contains) ?? .idle
    let unread = panes.filter { model[unread: $0] }.count
    if let id {
      let title = ChatSwitcher.title(id, in: model)
      RailButton(
        "Chat", symbol: "bubble.left", help: "Show “\(title)” beside the code" + (status == .needsInput ? ". An agent is waiting for you" : ""),
        badge: GitSyncSummary.badge(unread), chat: model.threadInfo(for: id).map { ($0, status) }
      ) { model.bringBackChat() }
    } else {
      RailButton("New Chat", symbol: "square.and.pencil", help: "Start a chat beside the code") { model.bringBackChat() }
    }
  }
}
