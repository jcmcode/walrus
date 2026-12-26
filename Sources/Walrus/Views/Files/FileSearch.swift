import SwiftUI
import WalrusCore

/// Runs only when the query or its index changes. Keeping the request with its results prevents a
/// late match from opening a path in a different checkout.
struct FileSearch: Equatable, Sendable {
  let cwd: String
  let paths: [String]
  let query: String
  let limit: Int
  /// Leave out files that merely have the query's letters somewhere (`PaletteFilter`).
  let named: Bool

  init?(cwd: String, paths: [String], query: String?, limit: Int, named: Bool = false) {
    guard let query, !query.isEmpty, !paths.isEmpty else { return nil }
    self.cwd = cwd
    self.paths = paths
    self.query = query
    self.limit = limit
    self.named = named
  }

  @concurrent func run() async -> [FileIndex.Match] {
    named ? PaletteFilter.files(in: paths, query: query, limit: limit) : FileIndex.matches(paths, query: query, limit: limit)
  }

  struct Results {
    var request: FileSearch?
    var matches: [FileIndex.Match] = []

    func matches(for current: FileSearch?) -> [FileIndex.Match] {
      answers(current) ? matches : []
    }

    /// The same search, though perhaps of an older list of the folder's files: those matches stay
    /// up until the new ones are in.
    func answers(_ current: FileSearch?) -> Bool {
      request?.cwd == current?.cwd && request?.query == current?.query && request?.limit == current?.limit
        && request?.named == current?.named
    }
  }
}

extension View {
  func fileSearch(_ request: FileSearch?, results: Binding<FileSearch.Results>) -> some View {
    task(id: request) {
      guard !Task.isCancelled else { return }
      guard let request else {
        if results.wrappedValue.request != nil { results.wrappedValue = .init() }
        return
      }
      let matches = await request.run()
      guard !Task.isCancelled else { return }
      results.wrappedValue = .init(request: request, matches: matches)
    }
  }
}
