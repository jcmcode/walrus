import SwiftUI
import WalrusCore

/// What the Files panel's search field looks through.
enum FileSearchMode: String, CaseIterable {
  case names = "Names"
  case contents = "Contents"
}

/// A request to show one line of a file: scroll to it and mark it. A new value (new `id`)
/// for the same line scrolls again, which is what re-clicking a link should do.
struct LineJump: Equatable {
  let id = UUID()
  let path: String
  let line: Int
}

/// A search inside the files of one checkout. As with `FileSearch`, the request travels
/// with its results so a late answer for another checkout or query is never shown.
struct ContentSearch: Equatable, Sendable {
  let cwd: String
  let query: String

  init?(cwd: String, query: String) {
    guard let query = FileContentSearch.normalized(query) else { return nil }
    self.cwd = cwd
    self.query = query
  }

  struct Results {
    var request: ContentSearch?
    var results = FileContentSearch.Results()

    func results(for current: ContentSearch?) -> FileContentSearch.Results? {
      request == current ? results : nil
    }
  }

  /// Typing restarts the search; wait for a pause before starting a process per keystroke.
  static let debounce: Duration = .milliseconds(250)
}

extension View {
  /// Runs `request` off the main thread. A changed request cancels the task, which stops
  /// the search process of the previous one.
  func contentSearch(_ request: ContentSearch?, results: Binding<ContentSearch.Results>, live: Bool = true)
    -> some View
  {
    task(id: request) {
      guard live, !Task.isCancelled else { return }
      guard let request else {
        if results.wrappedValue.request != nil { results.wrappedValue = .init() }
        return
      }
      do { try await Task.sleep(for: ContentSearch.debounce) } catch { return }
      let found = await FileContentSearch.search(request.query, cwd: request.cwd)
      guard !Task.isCancelled else { return }
      results.wrappedValue = .init(request: request, results: found)
    }
  }
}

/// A narrow column leaves no room for the match beside its path. Keep both lines at a fixed height.
struct ContentHitRow: View {
  let hit: FileContentSearch.Hit
  let selected: Bool
  let onSelect: () -> Void
  @State private var hover = false

  static let height: CGFloat = 39

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 0) {
        Text(hit.path)
          .foregroundStyle(selected ? Theme.text : Theme.textDim)
          .lineLimit(1).truncationMode(.head)
        Text(verbatim: ":\(hit.line)")
          .foregroundStyle(Theme.textMuted)
          .lineLimit(1)
          .layoutPriority(1)
      }
      .font(Theme.mono(10.5))
      Text(hit.text)
        .font(Theme.mono(11))
        .foregroundStyle(Theme.text)
        .lineLimit(1).truncationMode(.tail)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 10)
    .frame(height: Self.height)
    .background(
      selected ? Theme.selected : (hover ? Theme.raised.opacity(0.7) : .clear),
      in: RoundedRectangle(cornerRadius: Theme.radiusSmall)
    )
    .padding(.horizontal, 4)
    .contentShape(Rectangle())
    .onHover { hover = $0 }
    .onTapGesture(perform: onSelect)
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isButton)
    .accessibilityAction { onSelect() }
    .help("\(hit.path):\(hit.line)\n\(hit.text)")
  }
}

/// The Contents-mode list: hits, then a note when the list isn't everything.
struct ContentHitList: View {
  /// Nil while the search for the current query is still running.
  let results: FileContentSearch.Results?
  let isSelected: (FileContentSearch.Hit) -> Bool
  let onSelect: (FileContentSearch.Hit) -> Void
  /// The file behind a row that is dragged, and what the editor opens for it.
  let url: (FileContentSearch.Hit) -> URL?
  let opens: (FileContentSearch.Hit) -> EditorFileDrag

  var body: some View {
    if let results {
      ForEach(results.hits, id: \.self) { hit in
        ContentHitRow(hit: hit, selected: isSelected(hit)) { onSelect(hit) }
          .fileDragSource(
            name: "\((hit.path as NSString).lastPathComponent):\(hit.line)", symbol: FileIcon.symbol(for: hit.path),
            opens: opens(hit)) { url(hit) }
      }
      if let note = Self.note(results) {
        Text(note)
          .font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted)
          .lineLimit(1)
          .padding(.horizontal, 14)
          .frame(height: results.hits.isEmpty ? 40 : ContentHitRow.height + 4)
      }
    } else {
      Text("Searching…")
        .font(Theme.ui(11.5)).foregroundStyle(Theme.textMuted)
        .padding(.horizontal, 14)
        .frame(height: 40)
    }
  }

  static func note(_ r: FileContentSearch.Results) -> String? {
    if let error = r.error { return error }
    if r.timedOut {
      return r.hits.isEmpty ? "Search timed out" : "Search timed out: more results not shown"
    }
    if r.truncated { return "First \(r.hits.count) matches: more results not shown" }
    return r.hits.isEmpty ? "No matches in files" : nil
  }
}
