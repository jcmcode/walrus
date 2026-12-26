import SwiftUI

struct DocsSettings: View {
  @Environment(SettingsNavigator.self) private var navigator: SettingsNavigator?
  /// Starts closed so the page opens as a table of contents.
  @State var expanded: Set<String> = []

  var body: some View {
    ScrollViewReader { proxy in
      Form {
        SettingsSection(note: "Search on the left (⌘F) looks through these too.") {
          ForEach(DocTopic.all) { topic in
            let open = expanded.contains(topic.id)
            DocTopicRow(topic: topic, expanded: open) {
              withAnimation(Theme.snappy) { expanded.formSymmetricDifference([topic.id]) }
            }
            .id(topic.id)
            if open {
              ForEach(topic.entries) { entry in
                DocEntryRow(entry: entry, marked: entry == navigator?.doc).id(entry.id)
              }
            }
          }
        }
      }
      .settingsForm()
      .onChange(of: navigator?.doc, initial: true) { _, entry in
        guard let entry, let topic = DocTopic.all.first(where: { $0.entries.contains(entry) }) else { return }
        expanded.insert(topic.id)
        // The rows just added have no layout to scroll to until the next pass.
        DispatchQueue.main.async { withAnimation(Theme.snappy) { proxy.scrollTo(entry.id, anchor: .center) } }
      }
      .onChange(of: navigator?.docTopic, initial: true) { _, topicTitle in
        guard let topicTitle, let topic = DocTopic.all.first(where: { $0.title == topicTitle }) else { return }
        expanded.insert(topic.id)
        navigator?.doc = nil
        navigator?.docTopic = nil
        DispatchQueue.main.async { withAnimation(Theme.snappy) { proxy.scrollTo(topic.id, anchor: .top) } }
      }
    }
  }
}

private struct DocTopicRow: View {
  let topic: DocTopic
  let expanded: Bool
  let toggle: () -> Void

  var body: some View {
    Button(action: toggle) {
      HStack(spacing: 8) {
        Image(systemName: topic.symbol).font(.system(size: 12)).foregroundStyle(Theme.accent).frame(width: 20)
        Text(topic.title).font(Theme.ui(13, .medium)).foregroundStyle(Theme.text)
        Spacer(minLength: 0)
        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.textMuted)
          .rotationEffect(.degrees(expanded ? 90 : 0))
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
  }
}

private struct DocEntryRow: View {
  let entry: DocEntry
  let marked: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(entry.title).font(Theme.ui(13, .medium)).foregroundStyle(marked ? Theme.accent : Theme.text)
      Text(LocalizedStringKey(entry.text)).font(Theme.ui(12)).foregroundStyle(Theme.textDim)
        .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }
    .padding(.leading, 28).padding(.vertical, 2)
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}
