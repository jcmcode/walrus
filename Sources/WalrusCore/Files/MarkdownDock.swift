import CoreGraphics
import Foundation

/// Where the markdown panel sits over the workspace.
///
/// The panel is a slide-over, not a pane: it never edits the split tree, so closing it
/// leaves every session exactly where it was. When the workspace is split left/right it
/// covers the right-hand column exactly (lined up with the root divider), so a pair or a
/// quartet keeps its left sessions in view. A single session (or a top/bottom split,
/// or a zoomed pane) has no right-hand column to cover, so the panel pushes the sessions
/// over and sits beside them instead.
public enum MarkdownDockGeometry {
  public enum Mode: Equatable, Sendable {
    /// Laid over the workspace's right side; the panes underneath keep their size.
    case cover
    /// Beside the workspace, which narrows to make room.
    case push
  }

  public struct Placement: Equatable, Sendable {
    public let mode: Mode
    public let width: CGFloat
    public init(mode: Mode, width: CGFloat) {
      self.mode = mode
      self.width = width
    }
    /// Width left for the workspace's own layout (the full viewport when covering).
    public func workspaceWidth(in viewport: CGFloat) -> CGFloat {
      mode == .cover ? viewport : max(0, viewport - width)
    }
  }

  public static let minimumWidth: CGFloat = 300
  /// Room the sessions keep beside a pushed panel.
  public static let minimumWorkspace: CGFloat = 320
  /// The panel's default share of the workspace, in either mode. Small enough to read beside
  /// the chat; the edge drags wider.
  public static let defaultFraction: Double = 0.38

  /// - Parameters:
  ///   - widthFraction: the user's own width (panel width / viewport width), from dragging
  ///     the panel's edge; nil follows the layout.
  ///   - expanded: the panel fills the whole workspace.
  public static func placement(
    root: WorkspaceNode?, viewport: CGSize, zoomed: Bool, expanded: Bool, widthFraction: Double?,
    minimum: (UUID) -> CGSize = { _ in WorkspaceGeometry.minimumPane }
  ) -> Placement {
    let full = max(0, viewport.width)
    if expanded || full < minimumWidth + minimumWorkspace {
      return Placement(mode: .cover, width: full)
    }
    let column = zoomed ? nil : rightColumn(root: root, viewport: viewport, minimum: minimum)
    let mode: Mode = column == nil ? .push : .cover
    let upper = mode == .cover ? full : full - minimumWorkspace
    func clamp(_ w: CGFloat) -> CGFloat { min(upper, max(minimumWidth, w.rounded())) }
    if let widthFraction, widthFraction.isFinite, widthFraction > 0 {
      return Placement(mode: mode, width: clamp(full * CGFloat(widthFraction)))
    }
    let preferred = full * CGFloat(defaultFraction)
    // Over a split, never wider than the column it lies on.
    return Placement(mode: mode, width: clamp(min(preferred, column ?? preferred)))
  }

  /// Whether a pane spanning `frame` is mostly under a panel whose edge is at `edge`. The
  /// default panel is narrower than a half-width column, and a chat showing only a strip
  /// beside it can't be read.
  public static func hides(_ frame: CGRect, edge: CGFloat) -> Bool {
    frame.midX > edge
  }

  /// The panes a panel placed as `placement` hides (`hides`). None when it
  /// sits beside the workspace (`push`); all of them when it is expanded. The same test that
  /// hides the panel when the user picks a session beneath it.
  public static func coveredPanes(
    root: WorkspaceNode?, viewport: CGSize, placement: Placement,
    minimum: (UUID) -> CGSize = { _ in WorkspaceGeometry.minimumPane }
  ) -> Set<UUID> {
    guard let root, placement.mode == .cover else { return [] }
    let edge = viewport.width - placement.width
    let geometry = WorkspaceGeometry(root: root, viewport: viewport, minimum: minimum)
    return Set(geometry.panes.filter { hides($0.frame, edge: edge) }.map(\.id))
  }

  /// Width of the right-hand column of a left/right split, when the layout fits the
  /// viewport (a scrolled layout has no fixed right column to line up with).
  static func rightColumn(root: WorkspaceNode?, viewport: CGSize, minimum: (UUID) -> CGSize) -> CGFloat? {
    guard let root, case .split(_, .horizontal, _, _, _) = root else { return nil }
    let geometry = WorkspaceGeometry(root: root, viewport: viewport, minimum: minimum)
    guard geometry.size.width <= viewport.width + 0.5,
      let divider = geometry.dividers.first  // the root's divider is laid out first
    else { return nil }
    return viewport.width - divider.frame.maxX
  }

  /// The width fraction for a panel dragged to `width` points.
  public static func fraction(width: CGFloat, viewport: CGFloat) -> Double {
    guard viewport > 0 else { return defaultFraction }
    let w = min(viewport, max(minimumWidth, width))
    return Double(w / viewport)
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
