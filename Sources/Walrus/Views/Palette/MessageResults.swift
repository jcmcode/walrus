import SwiftUI
import WalrusCore

/// The command palette's message matches, kept with the query they are for.
struct MessageResults {
  var query = ""
  var hits: [MessageSearch.Hit] = []

  /// While the next search runs, the rows that still match stay, so typing on doesn't make
  /// the list blink.
  func shown(for current: String?) -> [MessageSearch.Hit] {
    guard let current else { return [] }
    return query == current ? hits : hits.filter { MessageSearch.range(of: current, in: $0.snippet) != nil }
  }
}

/// What a message row shows besides its chat's title.
struct MessageMatch {
  let snippet: AttributedString
  let detail: String

  init(_ hit: MessageSearch.Hit, query: String, project: String?) {
    var text = AttributedString(hit.snippet)
    text.foregroundColor = Theme.textMuted
    if let found = MessageSearch.range(of: query, in: hit.snippet), let range = Range(found, in: text) {
      text[range].foregroundColor = Theme.text
      text[range].font = Theme.ui(11.5, .semibold)
    }
    snippet = text
    var parts: [String] = []
    if hit.count > 1 { parts.append("\(hit.count) matches") }
    if let project { parts.append(project) }
    if hit.chat.id != hit.chat.root { parts.append("Subagent") }
    if hit.chat.archived { parts.append("Archived") }
    parts.append(CompactAge.text(since: hit.date))
    detail = parts.joined(separator: " · ")
  }
}

/// Two lines at one fixed height, which the palette's lazy list needs.
struct MessageMatchLabel: View {
  static let height: CGFloat = 46
  let title: String
  let match: MessageMatch
  let selected: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 10) {
        Text(title)
          .font(Theme.ui(12.5, selected ? .medium : .regular))
          .foregroundStyle(selected ? Theme.text : Theme.textDim)
          .lineLimit(1)
        Spacer(minLength: 4)
        Text(match.detail)
          .font(Theme.mono(11))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1)
          .layoutPriority(1)
      }
      Text(match.snippet)
        .font(Theme.ui(11.5))
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

extension AppModel {
  func paletteItem(for hit: MessageSearch.Hit, query: String) -> PaletteItem? {
    guard let thread = threadInfo(for: hit.chat.id) else { return nil }
    return PaletteItem(
      id: "m-" + thread.id.uuidString, category: "Messages", title: thread.title,
      symbol: AgentStyle.symbol(thread.agent), agent: thread.agent, tint: AgentStyle.color(thread.agent),
      dimmed: hit.chat.archived,
      message: MessageMatch(hit, query: query, project: project(for: thread)?.name),
      action: { [self] in openMessage(hit, query: query) })
  }
}

extension View {
  /// Searches messages for `query` once typing pauses, and again when the index has caught
  /// up. Changing the query cancels the search.
  func messageSearch(_ query: String?, results: Binding<MessageResults>) -> some View {
    modifier(MessageSearching(query: query, results: results))
  }
}

private struct MessageSearching: ViewModifier {
  @Environment(AppModel.self) private var model
  let query: String?
  @Binding var results: MessageResults

  private struct Request: Equatable {
    let query: String?
    let revision: Int
  }

  func body(content: Content) -> some View {
    content
      .onAppear { model.refreshMessageIndex() }
      .task(id: Request(query: query, revision: model.messageSearch.revision)) {
        guard let query else {
          if !results.hits.isEmpty || !results.query.isEmpty { results = MessageResults() }
          return
        }
        if results.query != query {
          do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
        }
        let hits = await model.searchMessages(query)
        guard !Task.isCancelled else { return }
        results = MessageResults(query: query, hits: hits)
      }
  }
}
