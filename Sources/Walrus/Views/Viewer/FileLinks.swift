import AppKit
import SwiftUI
import WalrusCore

/// Where file references in a piece of markdown resolve from, and what clicking one does.
struct FileLinkContext {
  /// Relative paths resolve against this directory (thread cwd, or the document's folder).
  var baseDir: String
  /// Called with an absolute path of an existing file.
  var open: (String) -> Void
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

  static func url(forAbsolute path: String) -> URL? {
    var c = URLComponents()
    c.scheme = scheme
    c.host = "open"
    c.queryItems = [URLQueryItem(name: "path", value: path)]
    return c.url
  }

  static func absolutePath(from url: URL) -> String? {
    guard url.scheme == scheme,
      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
    else { return nil }
    return items.first { $0.name == "path" }?.value
  }

  /// Turn inline-code spans and markdown links that resolve to real files into clickable links.
  static func apply(_ a: AttributedString, map: [String: String]) -> AttributedString {
    guard !map.isEmpty else { return a }
    var out = a
    for run in a.runs {
      if let link = run.link {
        let raw = link.relativeString
        if link.scheme == nil || link.scheme == "file", let abs = map[raw] ?? map[raw.removingPercentEncoding ?? raw],
          let u = url(forAbsolute: abs)
        {
          out[run.range].link = u
        }
      } else if run.inlinePresentationIntent?.contains(.code) == true {
        let raw = String(a[run.range].characters)
        if let abs = map[raw], let u = url(forAbsolute: abs) {
          out[run.range].link = u
          out[run.range].underlineStyle = .single
          out[run.range].foregroundColor = Theme.blue
        }
      }
    }
    return out
  }
}

/// Opens file references: ⌘-click goes to the default app, plain click to the in-app viewer.
enum FileActions {
  static func open(_ abs: String, viewer: (String) -> Void) {
    if NSEvent.modifierFlags.contains(.command) {
      NSWorkspace.shared.open(URL(fileURLWithPath: abs))
    } else {
      viewer(abs)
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
      Button("Copy Path") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(absolutePath(), forType: .string)
      }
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
  @State private var map: [String: String] = [:]

  func body(content: Content) -> some View {
    content
      .environment(\.fileLinkMap, map)
      .environment(
        \.openURL,
        OpenURLAction { url in
          if let abs = FileLinkRewriter.absolutePath(from: url), let ctx {
            FileActions.open(abs, viewer: ctx.open)
            return .handled
          }
          // Unresolved relative links would otherwise be handed to the system.
          return url.scheme == nil ? .discarded : .systemAction
        }
      )
      .task(id: Key(text: text, base: ctx?.baseDir)) {
        guard let base = ctx?.baseDir else { return }
        let found = await FileLinkCache.resolve(in: text, base: base)
        if !Task.isCancelled, found != map { map = found }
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

  @concurrent static func resolve(in text: String, base: String) async -> [String: String] {
    guard !Task.isCancelled, text.contains("`") || text.contains("](") else { return [:] }
    var out: [String: String] = [:]
    for raw in FileReference.candidates(inMarkdown: text) {
      guard !Task.isCancelled else { break }
      let key = "\(base)\u{0}\(raw)" as NSString
      if let e = cache.object(forKey: key), Date().timeIntervalSince(e.at) < (e.abs == nil ? 3 : 30) {
        if let abs = e.abs { out[raw] = abs }
        continue
      }
      let abs = FileReference.existing(raw, cwd: base)?.absolutePath
      cache.setObject(Entry(abs), forKey: key)
      if let abs { out[raw] = abs }
    }
    return out
  }
}
