import CoreGraphics
import Foundation

/// Pure layout math for the unified top bar: a leading cluster (title, agent, branch),
/// a search field centered over the content column, and trailing action icons.
/// The search field shrinks, and finally collapses to an icon, before the title gets
/// less than `minLeading` points — so the title/agent badge are never overlapped by search.
public struct TopBarLayout: Equatable, Sendable {
  /// Search field width; nil → collapsed to an icon button in the trailing cluster.
  public var searchWidth: CGFloat?
  /// Search field center x, in bar coordinates.
  public var searchCenterX: CGFloat
  /// Max width available to the leading cluster (measured from `contentStart`).
  public var leadingMaxWidth: CGFloat

  public init(searchWidth: CGFloat?, searchCenterX: CGFloat, leadingMaxWidth: CGFloat) {
    self.searchWidth = searchWidth
    self.searchCenterX = searchCenterX
    self.leadingMaxWidth = leadingMaxWidth
  }

  /// - Parameters:
  ///   - width: full bar width.
  ///   - contentStart: x where the content column begins (end of the sidebar segment).
  ///   - trailingWidth: width of the trailing action cluster incl. its padding.
  ///   - gap: minimum spacing between clusters.
  public static func compute(
    width: CGFloat, contentStart: CGFloat, trailingWidth: CGFloat,
    preferredSearch: CGFloat = 340, minSearch: CGFloat = 180, minLeading: CGFloat = 220,
    gap: CGFloat = 12
  ) -> TopBarLayout {
    let contentEnd = max(contentStart, width - trailingWidth)
    let available = contentEnd - contentStart
    let center = contentStart + available / 2
    // The field lives between [title's minimum room] and [trailing icons]; it prefers the
    // center of the content column but slides right (then shrinks) to keep the title readable.
    let leftLimit = contentStart + minLeading + gap
    let rightLimit = contentEnd - gap
    let room = rightLimit - leftLimit
    if room >= minSearch {
      let search = min(preferredSearch, room)
      let start = max(leftLimit, min(center - search / 2, rightLimit - search))
      let leading = start - gap - contentStart
      return TopBarLayout(
        searchWidth: search, searchCenterX: start + search / 2, leadingMaxWidth: max(0, leading))
    }
    // Too narrow: drop the field (an icon button stands in) and give the title everything.
    return TopBarLayout(searchWidth: nil, searchCenterX: center, leadingMaxWidth: max(0, available - gap))
  }
}

/// Compact git summary for the activity rail and status bar.
public struct GitSyncSummary: Equatable, Sendable {
  public var branch: String
  public var changed: Int
  public var staged: Int
  public var unstaged: Int
  public var untracked: Int
  public var ahead: Int
  public var behind: Int
  public var hasUpstream: Bool
  public var detached: Bool

  public init(_ s: GitStatus) {
    branch = s.displayBranch
    changed = s.dirtyCount
    staged = Set(s.files.filter { $0.area == .staged }.map(\.path)).count
    unstaged = Set(s.files.filter { $0.area == .unstaged }.map(\.path)).count
    untracked = Set(s.files.filter { $0.area == .untracked }.map(\.path)).count
    ahead = s.ahead
    behind = s.behind
    hasUpstream = s.upstream != nil
    detached = s.branch == nil
  }

  /// Push is meaningful with local commits, or on a branch that has never been pushed.
  public var canPush: Bool { !detached && (ahead > 0 || !hasUpstream) }
  public var canPull: Bool { !detached && hasUpstream && behind > 0 }
  public var canCommit: Bool { changed > 0 }

  /// "↑2 ↓1", "↑2", "" (in sync), "unpublished" (no upstream) or "detached".
  public var syncLabel: String {
    if detached { return "detached" }
    if !hasUpstream { return "unpublished" }
    var parts: [String] = []
    if ahead > 0 { parts.append("↑\(ahead)") }
    if behind > 0 { parts.append("↓\(behind)") }
    return parts.joined(separator: " ")
  }

  /// Badge text for a count: "", "7", "99+".
  public static func badge(_ n: Int) -> String {
    n <= 0 ? "" : (n > 99 ? "99+" : "\(n)")
  }
}

/// Stepping for the status bar's chat font size control.
public enum FontSizeStep {
  public static let range: ClosedRange<Double> = 10...20  // matches the Settings slider

  public static func next(_ size: Double, up: Bool) -> Double {
    let rounded = size.rounded()
    let n = up ? rounded + 1 : rounded - 1
    return min(range.upperBound, max(range.lowerBound, n))
  }
}
