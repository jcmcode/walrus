import CoreGraphics
import Foundation

/// How Code view shares the workspace between the editor and one chat.
///
/// The window shows either the agents, in whatever split the user made, or the editor with
/// one of those chats beside it. The editor never lies over a split: that hid agents without
/// a word. The split tree isn't touched, so going back finds it as it was.
public enum MarkdownDockGeometry {
  public enum Mode: Equatable, Sendable {
    /// The editor alone, no chat beside it.
    case cover
    /// Beside one chat.
    case push
  }

  public struct Placement: Equatable, Sendable {
    public let mode: Mode
    public let width: CGFloat
    public init(mode: Mode, width: CGFloat) {
      self.mode = mode
      self.width = width
    }
    /// Width left for the chat (the full viewport, unseen, when the editor is alone).
    public func workspaceWidth(in viewport: CGFloat) -> CGFloat {
      mode == .cover ? viewport : max(0, viewport - width)
    }
  }

  public static let minimumWidth: CGFloat = 300
  /// The narrowest the chat gets.
  public static let minimumWorkspace: CGFloat = 320
  /// What the chat takes by default beside code. Its lines wrap and code's don't, so the
  /// rest of the window goes to the code.
  public static let chatWidth: CGFloat = 400

  /// - Parameters:
  ///   - alone: the user hid the chat.
  ///   - widthFraction: the user's own width (editor width / viewport width), from dragging
  ///     the edge; nil follows the content.
  ///   - prose: only documents are open. They read best at half the window at most.
  public static func placement(viewport: CGFloat, alone: Bool, widthFraction: Double?, prose: Bool) -> Placement {
    let full = max(0, viewport)
    guard !alone, full >= minimumWidth + minimumWorkspace else { return Placement(mode: .cover, width: full) }
    let wanted: CGFloat = if let widthFraction, widthFraction.isFinite, widthFraction > 0 {
      full * CGFloat(widthFraction)
    } else {
      prose ? full * 0.5 : max(full - chatWidth, full * 0.5)
    }
    return Placement(mode: .push, width: min(full - minimumWorkspace, max(minimumWidth, wanted.rounded())))
  }

  /// The width fraction for an editor dragged to `width` points.
  public static func fraction(width: CGFloat, viewport: CGFloat) -> Double {
    guard viewport > 0 else { return 0.5 }
    return Double(min(viewport, max(minimumWidth, width)) / viewport)
  }
}

/// File naming for markdown documents made in the app.
public enum MarkdownNaming {
  public static let untitled = "Untitled"

  /// "Untitled", "Untitled 2", … skipping titles already open.
  public static func untitledTitle(taken: some Collection<String>) -> String {
    let used = Set(taken)
    if !used.contains(untitled) { return untitled }
    var n = 2
    while used.contains("\(untitled) \(n)") { n += 1 }
    return "\(untitled) \(n)"
  }

  /// A file name for a document: its title with path separators removed and `.md` added
  /// unless it already has a markdown extension.
  public static func fileName(for title: String) -> String {
    var base = title
      .replacingOccurrences(of: "/", with: "-")
      .replacingOccurrences(of: ":", with: "-")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if base.isEmpty || base.hasPrefix(".") { base = untitled + base }
    return FileReference.isMarkdown(base) ? base : base + ".md"
  }

  /// A title from the first heading of a new document, for its suggested file name.
  /// Nil when the text has no heading line before other content.
  public static func headingTitle(_ text: String) -> String? {
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty else { continue }
      guard trimmed.hasPrefix("#") else { return nil }
      let title = trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
      return title.isEmpty ? nil : String(title.prefix(80))
    }
    return nil
  }
}

/// Locate a 1-based line in UTF-16 code units (for `NSTextView` / `NSString`).
public enum MarkdownLineLocation {
  /// UTF-16 offset and length of the 1-based `line` (excluding its trailing newline).
  /// Clamps out-of-range lines to the first or last line; returns nil for empty text.
  public static func utf16Range(ofLine line: Int, in text: String) -> (location: Int, length: Int)? {
    let units = text.utf16
    guard !units.isEmpty else { return nil }
    let target = max(1, line)
    var current = 1
    var start = units.startIndex
    var index = units.startIndex
    while index < units.endIndex {
      let unit = units[index]
      if unit == 0x0D || unit == 0x0A {
        if current == target {
          return (units.distance(from: units.startIndex, to: start), units.distance(from: start, to: index))
        }
        current += 1
        index = units.index(after: index)
        if unit == 0x0D, index < units.endIndex, units[index] == 0x0A {
          index = units.index(after: index)
        }
        start = index
      } else {
        index = units.index(after: index)
      }
    }
    return (units.distance(from: units.startIndex, to: start), units.distance(from: start, to: units.endIndex))
  }
}

/// Markdown link destinations that name a local file.
public enum MarkdownLinkDestination {
  /// Whether `raw`, a link destination that parsed with a URL scheme, is really a local
  /// `name:line` reference: `notes.md:120` parses as the scheme `notes.md`. Only a file
  /// candidate (`FileReference.isCandidate`: no `://`, no `mailto:`, a bare name needs an
  /// extension) with a line qualifies, and callers still link it only once the file was
  /// found to exist.
  public static func isLocalLineReference(_ raw: String) -> Bool {
    let s = raw.trimmingCharacters(in: .whitespaces)
    guard !s.lowercased().hasPrefix("file:"), FileReference.isCandidate(s) else { return false }
    return FileReference.line(of: s) != nil
  }
}

/// The range of the marked line in an editor, kept until its text changes: drawing the
/// mark on every pass would otherwise walk the text from its start each time.
public struct MarkdownLineCache {
  private var key: (line: Int, revision: Int)?
  private var range: (location: Int, length: Int)?

  public init() {}

  /// The 1-based `line`'s UTF-16 range (`MarkdownLineLocation`). `revision` changes whenever
  /// the text's characters do; `text` is only read when the cached range doesn't apply.
  public mutating func range(
    ofLine line: Int, revision: Int, in text: () -> String
  ) -> (location: Int, length: Int)? {
    if let key, key.line == line, key.revision == revision { return range }
    let found = MarkdownLineLocation.utf16Range(ofLine: line, in: text())
    key = (line, revision)
    range = found
    return found
  }
}
