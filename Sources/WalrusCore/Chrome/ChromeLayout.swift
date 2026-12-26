import CoreGraphics
import Foundation

/// Shrink search to an icon before encroaching on the title's minLeading points.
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

  /// contentStart marks the sidebar edge. trailingWidth includes padding. A leading cluster wider
  /// than the centred field leaves it (`idealLeading`) slides the field right instead of being cut.
  public static func compute(
    width: CGFloat, contentStart: CGFloat, trailingWidth: CGFloat,
    preferredSearch: CGFloat = 340, minSearch: CGFloat = 180, minLeading: CGFloat = 220,
    gap: CGFloat = 12, idealLeading: CGFloat = 0
  ) -> TopBarLayout {
    let contentEnd = max(contentStart, width - trailingWidth)
    let available = contentEnd - contentStart
    let center = contentStart + available / 2
    // Prefer the content center, sliding right before shrinking.
    let leftLimit = contentStart + minLeading + gap
    let rightLimit = contentEnd - gap
    let room = rightLimit - leftLimit
    if room >= minSearch {
      let search = min(preferredSearch, room)
      let wanted = max(center - search / 2, contentStart + idealLeading + gap)
      let start = max(leftLimit, min(wanted, rightLimit - search))
      let leading = start - gap - contentStart
      return TopBarLayout(
        searchWidth: search, searchCenterX: start + search / 2, leadingMaxWidth: max(0, leading))
    }
    // Too narrow: drop the field (an icon button stands in) and give the title everything.
    return TopBarLayout(searchWidth: nil, searchCenterX: center, leadingMaxWidth: max(0, available - gap))
  }
}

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
    func paths(in area: GitFileChange.Area) -> Int { Set(s.files.filter { $0.area == area }.map(\.path)).count }
    staged = paths(in: .staged)
    unstaged = paths(in: .unstaged)
    untracked = paths(in: .untracked)
    ahead = s.ahead
    behind = s.behind
    hasUpstream = s.upstream != nil
    detached = s.branch == nil
  }

  /// Push is meaningful with local commits, or on a branch that has never been pushed.
  public var canPush: Bool { !detached && (ahead > 0 || !hasUpstream) }
  public var canPull: Bool { !detached && hasUpstream && behind > 0 }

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

public enum FontSizeStep {
  public static let range: ClosedRange<Double> = 10...20  // matches the Settings slider

  public static func next(_ size: Double, up: Bool) -> Double {
    let rounded = size.rounded()
    let n = up ? rounded + 1 : rounded - 1
    return min(range.upperBound, max(range.lowerBound, n))
  }
}
