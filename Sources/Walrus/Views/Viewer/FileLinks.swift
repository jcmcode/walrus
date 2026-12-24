import AppKit
import SwiftUI
import WalrusCore

/// Where file references in a piece of markdown resolve from, and what clicking one does.
///
/// Equatable by `baseDir` and `owner`, not by the closure: a transcript rebuilds the
/// context on every pass, and a value that never compares equal invalidated every
/// markdown row's resolver each time. Two contexts with the same owner must open files
/// the same way.
struct FileLinkContext: Equatable {
  /// Relative paths resolve against this directory (thread cwd, or the document's folder).
  var baseDir: String
  /// Identifies what `open` does (a thread id, or the document path).
  var owner: String
  /// Called with an absolute path of an existing file.
  var open: (String) -> Void
  /// `open` also takes `path:line` and shows that line. Off by default: an opener that
  /// reads the path's extension must not be handed a suffix.
  var acceptsLine = false

  /// The text is about files on another device. A path in it may also exist here, as some
  /// other file, so nothing in it is looked up or opened.
  var isRemote: Bool { RemoteAnchor.isAnchor(baseDir) }

  /// Whether `url` names a file here, directly or through an editor (`vscode://file/…`).
  static func opensLocalFile(_ url: URL) -> Bool {
    url.isFileURL || url.scheme == FileLinkRewriter.scheme || url.host == "file"
  }

  /// Without an `owner`, every context is distinct, as any closure would be.
  init(
    baseDir: String, owner: String = UUID().uuidString, acceptsLine: Bool = false,
    open: @escaping (String) -> Void
  ) {
    self.baseDir = baseDir
    self.owner = owner
    self.acceptsLine = acceptsLine
    self.open = open
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.baseDir == rhs.baseDir && lhs.owner == rhs.owner && lhs.acceptsLine == rhs.acceptsLine
  }
}

private struct FileLinkContextKey: EnvironmentKey {
  static let defaultValue: FileLinkContext? = nil
}

private struct FileLinkMapKey: EnvironmentKey {
  static let defaultValue: [String: String] = [:]
}

extension EnvironmentValues {
  var fileLinks: FileLinkContext? {
    get { self[FileLinkContextKey.self] }
    set { self[FileLinkContextKey.self] = newValue }
  }
  /// raw reference text -> absolute path, for references verified to exist.
  var fileLinkMap: [String: String] {
    get { self[FileLinkMapKey.self] }
    set { self[FileLinkMapKey.self] = newValue }
  }
}

enum FileLinkRewriter {
  static let scheme = "walrus-file"

  static func url(forAbsolute path: String, line: Int? = nil) -> URL? {
    var c = URLComponents()
    c.scheme = scheme
    c.host = "open"
    c.queryItems = [URLQueryItem(name: "path", value: path)]
    if let line { c.queryItems?.append(URLQueryItem(name: "line", value: String(line))) }
    return c.url
  }

  /// The line the reference named (`Foo.swift:120`), carried beside the resolved path.
  static func line(from url: URL) -> Int? {
    guard url.scheme == scheme else { return nil }
    return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
      .first { $0.name == "line" }?.value.flatMap(Int.init)
  }

  static func absolutePath(from url: URL) -> String? {
    guard url.scheme == scheme,
      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
    else { return nil }
    return items.first { $0.name == "path" }?.value
  }

  /// The map of a remote chat (`FileLinkContext.isRemote`): file links lose their link, since a
  /// click could only do nothing. Sent as the map because every place that draws a link, and
  /// the cache of built prose, already depends on it.
  static let plain = ["\u{0}plain": ""]

  /// `a` with the links that name files as text; web links stay.
  private static func withoutFileLinks(_ a: AttributedString) -> AttributedString {
    var out = a
    for run in a.runs {
      guard let link = run.link, link.scheme == nil || FileLinkContext.opensLocalFile(link) else { continue }
      out[run.range].link = nil
      out[run.range].foregroundColor = nil
      out[run.range].underlineStyle = nil
    }
    return out
  }

  /// Link verified paths while preserving any explicit markdown link around an image name.
  static func apply(_ a: AttributedString, map: [String: String]) -> AttributedString {
    guard !map.isEmpty else { return a }
    if map == plain { return withoutFileLinks(a) }
    var out = a
    if map.values.contains(where: { FileViewer.of($0) != nil }) {
      let text = String(a.characters)
      for match in FileReference.imageReferences(in: text) {
        guard let abs = map[String(text[match])], let url = url(forAbsolute: abs),
          let range = Range<AttributedString.Index>(match, in: a),
          a[range].runs.allSatisfy({ run in
            run.link == nil && run.imageURL == nil && run.inlinePresentationIntent?.contains(.code) != true
          })
        else { continue }
        out[range].link = url
        out[range].foregroundColor = Theme.blue
        out[range].underlineStyle = .single
      }
    }
    // A markdown image with no alt text gets its filename in place of Foundation's
    // object-replacement character. Work backwards so earlier run ranges stay valid.
    for run in a.runs.reversed() {
      if let link = run.link ?? run.imageURL {
        if let path = FileReference.localMarkdownPath(link), let abs = map[path],
          let u = url(forAbsolute: abs, line: FileReference.line(of: path))
        {
          out[run.range].link = u
          if run.link == nil, run.imageURL != nil {
            out[run.range].imageURL = nil
            out[run.range].foregroundColor = Theme.blue
            if a[run.range].characters.elementsEqual("\u{fffc}"), let attributes = out[run.range].runs.first?.attributes {
              let label = AttributedString((abs as NSString).lastPathComponent, attributes: attributes)
              out.replaceSubrange(run.range, with: label)
            }
          }
        }
      } else if run.inlinePresentationIntent?.contains(.code) == true {
        let raw = String(a[run.range].characters)
        if let abs = map[raw], let u = url(forAbsolute: abs, line: FileReference.line(of: raw)) {
          out[run.range].link = u
          out[run.range].underlineStyle = .single
          out[run.range].foregroundColor = Theme.blue
        }
      }
    }
    return out
  }
}

/// Opens file references: ⌘-click goes to the editor (the default app unless one is set in
/// Settings), plain click to the in-app viewer.
enum FileActions {
  /// A file the user attached, in its default app.
  @MainActor
  static func openAttachment(_ path: String) {
    guard !Snapshots.isIsolatedRun else { return }
    NSWorkspace.shared.open(URL(fileURLWithPath: path))
  }

  @MainActor
  static func open(_ abs: String, line: Int? = nil, acceptsLine: Bool = true, viewer: (String) -> Void) {
    if NSEvent.modifierFlags.contains(.command) {
      AppModel.shared.openInExternalEditor(URL(fileURLWithPath: abs), line: line)
    } else {
      viewer(acceptsLine ? (line.map { "\(abs):\($0)" } ?? abs) : abs)
    }
  }
}

extension View {
  /// Context menu for a file path: open in default app, reveal in Finder, copy path.
  func fileContextMenu(path: String, cwd: String?) -> some View {
    func absolutePath() -> String {
      FileReference.resolve(path, cwd: cwd ?? "/")?.absolutePath ?? path
    }
    return contextMenu {
      Button("Open in Default App") { NSWorkspace.shared.open(URL(fileURLWithPath: absolutePath())) }
      Button("Reveal in Finder") {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: absolutePath())])
      }
      Divider()
      Button("Copy Path") { NSPasteboard.copyText(absolutePath()) }
    }
  }

  /// Underline + pointing-hand cursor while hovered (for path chips).
  func fileHoverStyle(_ hover: Binding<Bool>) -> some View {
    self
      .underline(hover.wrappedValue, color: Theme.textDim)
      .onHover { inside in
        hover.wrappedValue = inside
        if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
      }
  }

  /// Verifies (off the main thread) which file references in `text` exist and publishes the
  /// result as `fileLinkMap` plus an `openURL` handler. No-op without a `fileLinks` context.
  func resolvingFileLinks(in text: String) -> some View {
    modifier(FileLinkResolverModifier(text: text))
  }
}

private struct FileLinkResolverModifier: ViewModifier {
  let text: String
  @Environment(\.fileLinks) private var ctx
  /// Nil until this view resolves anything itself; until then a remount shows the last
  /// result for the same text, so its links are there on the first layout pass. Kept with
  /// the base it was resolved against, so a changed base never shows the old base's links.
  @State private var resolved: Resolved?
  @State private var history = History()

  private struct Resolved: Equatable {
    let base: String
    let map: [String: String]
  }

  /// Not state: only the resolve task reads it, and changing it shouldn't redraw.
  private final class History {
    /// The base of the last resolve, so only a changed text (not a changed base) debounces.
    var base: String?
    /// The last result, kept for a streaming message whose new text isn't cached yet.
    var last: [String: String]?
  }

  /// Streaming restarts the task on every token; wait this long for the text to settle
  /// before rescanning it.
  private static let debounce: Duration = .milliseconds(250)

  /// Where to look paths up; nil without a context, or for text from another device.
  private var base: String? { ctx.flatMap { $0.isRemote ? nil : $0.baseDir } }

  private var shown: [String: String] {
    guard let base else { return [:] }
    if let resolved, resolved.base == base { return resolved.map }
    if let cached = FileLinkCache.cachedResult(in: text, base: base) { return cached }
    return history.base == base ? history.last ?? [:] : [:]
  }

  func body(content: Content) -> some View {
    content
      .environment(\.fileLinkMap, ctx?.isRemote == true ? FileLinkRewriter.plain : shown)
      .environment(
        \.openURL,
        OpenURLAction { url in
          if ctx?.isRemote == true, FileLinkContext.opensLocalFile(url) { return .discarded }
          if let abs = FileLinkRewriter.absolutePath(from: url), let ctx {
            FileActions.open(
              abs, line: FileLinkRewriter.line(from: url), acceptsLine: ctx.acceptsLine, viewer: ctx.open)
            return .handled
          }
          // A file:// link is clickable even before the background existence check finishes.
          if url.isFileURL, let ctx, FileViewer.of(url.path) != nil {
            FileActions.open(url.path, viewer: ctx.open)
            return .handled
          }
          // Unresolved relative links would otherwise be handed to the system.
          return url.scheme == nil ? .discarded : .systemAction
        }
      )
      .task(id: Key(text: text, base: base)) {
        guard let base else {
          if resolved != nil { resolved = nil }
          return
        }
        // A first resolve (or one for a new base) runs at once; a changed text (a streaming
        // message) waits a beat so a fast stream doesn't rescan the whole message per token.
        if history.base == base {
          do { try await Task.sleep(for: Self.debounce) } catch { return }
        }
        // Captured before the await: `resolve` caches its result, so `shown` read afterwards
        // would already equal `found` and the first resolve would never redraw.
        let displayed = shown
        let found = await FileLinkCache.resolve(in: text, base: base)
        guard !Task.isCancelled else { return }
        if found != displayed || (resolved != nil && resolved?.base != base) {
          resolved = Resolved(base: base, map: found)
        }
        history.base = base
        history.last = found
      }
  }

  private struct Key: Hashable {
    let text: String
    let base: String?
  }
}

/// Existence checks are cheap `stat`s, but still run off the main thread and are cached briefly
/// so streaming messages don't re-stat the same names on every token.
enum FileLinkCache {
  private final class Entry {
    let abs: String?
    let at: Date
    init(_ abs: String?) {
      self.abs = abs
      at = Date()
    }
  }
  nonisolated(unsafe) private static let cache = NSCache<NSString, Entry>()

  /// The last map resolved for a whole text, so a remounted message can show its links on
  /// the first layout pass. The resolve that follows the mount still checks it.
  private final class Result {
    let text: String
    let map: [String: String]
    init(_ text: String, _ map: [String: String]) {
      self.text = text
      self.map = map
    }
  }
  nonisolated(unsafe) private static let results: NSCache<NSString, Result> = {
    let c = NSCache<NSString, Result>()
    c.countLimit = 1000
    c.totalCostLimit = 8 * 1024 * 1024
    return c
  }()

  private static func resultKey(_ text: String, _ base: String) -> NSString {
    "\(base)\u{0}\(text.hashValue)\u{0}\(text.utf8.count)" as NSString
  }

  /// The last resolved map for `text`, if any. Cheap enough for a view body.
  static func cachedResult(in text: String, base: String) -> [String: String]? {
    guard let hit = results.object(forKey: resultKey(text, base)), hit.text == text else { return nil }
    return hit.map
  }

  @concurrent static func resolve(in text: String, base: String) async -> [String: String] {
    let out = await scan(text, base: base)
    if !Task.isCancelled {
      results.setObject(Result(text, out), forKey: resultKey(text, base), cost: text.utf8.count)
    }
    return out
  }

  @concurrent private static func scan(_ text: String, base: String) async -> [String: String] {
    guard !Task.isCancelled, text.contains("`") || text.contains("](") || text.contains(".") else { return [:] }
    var out: [String: String] = [:]
    for raw in FileReference.candidates(inMarkdown: text) {
      guard !Task.isCancelled else { break }
      let key = "\(base)\u{0}\(raw)" as NSString
      if let e = cache.object(forKey: key), Date().timeIntervalSince(e.at) < (e.abs == nil ? 3 : 30) {
        if let abs = e.abs { out[raw] = abs }
        continue
      }
      let abs = FileReference.existingPath(raw, cwd: base)?.absolutePath
      cache.setObject(Entry(abs), forKey: key)
      if let abs { out[raw] = abs }
    }
    return out
  }
}
