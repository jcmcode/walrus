import Foundation

// GitHub issues + pull requests for a project, fetched with the `gh` CLI.
// Contract shared by the core (fetch/parse/assign) and the UI (feed view, assign sheet).

/// One open issue or pull request.
public struct GitHubItem: Codable, Identifiable, Hashable, Sendable {
  public enum Kind: String, Codable, Sendable { case issue, pullRequest }

  /// Stable within a repo: "issue#12" / "pullRequest#34".
  public var id: String { "\(kind.rawValue)#\(number)" }
  public var kind: Kind
  public var number: Int
  public var title: String
  public var body: String  // markdown
  public var url: String
  public var state: String  // OPEN | CLOSED | MERGED
  public var author: String  // login
  public var labels: [String]
  /// Label name → color as gh reports it: 6 hex digits, no '#' (e.g. "d73a4a").
  /// Labels without a known color are absent. Optional in persisted JSON.
  public var labelColors: [String: String]
  public var assignees: [String]  // logins
  public var commentCount: Int
  public var createdAt: Date
  public var updatedAt: Date
  // Pull requests only (nil/false for issues).
  public var isDraft: Bool
  public var headBranch: String?
  public var baseBranch: String?
  public var ci: PullRequest.CI?
  public var reviewDecision: String?  // APPROVED | CHANGES_REQUESTED | REVIEW_REQUIRED
  /// PR from a fork: its head branch name belongs to another repo, so it's never used as a
  /// local branch name. Optional in persisted JSON (false).
  public var isCrossRepository: Bool
  /// False for an item cached by a build that didn't record `isCrossRepository` yet: its
  /// `false` there means "not known", and a pull request is then treated as a fork's until
  /// the next fetch says otherwise.
  public var crossRepositoryKnown = true

  public init(
    kind: Kind, number: Int, title: String, body: String = "", url: String = "",
    state: String = "OPEN", author: String = "", labels: [String] = [],
    assignees: [String] = [], commentCount: Int = 0, createdAt: Date = Date(),
    updatedAt: Date = Date(), isDraft: Bool = false, headBranch: String? = nil,
    baseBranch: String? = nil, ci: PullRequest.CI? = nil, reviewDecision: String? = nil,
    labelColors: [String: String] = [:], isCrossRepository: Bool = false
  ) {
    self.kind = kind
    self.number = number
    self.title = title
    self.body = body
    self.url = url
    self.state = state
    self.author = author
    self.labels = labels
    self.labelColors = labelColors
    self.assignees = assignees
    self.commentCount = commentCount
    self.createdAt = createdAt
    self.updatedAt = updatedAt
    self.isDraft = isDraft
    self.headBranch = headBranch
    self.baseBranch = baseBranch
    self.ci = ci
    self.reviewDecision = reviewDecision
    self.isCrossRepository = isCrossRepository
  }

  /// A pull request whose code may be a contributor's: from a fork, or of unknown origin.
  public var mayBeFromFork: Bool { kind == .pullRequest && (isCrossRepository || !crossRepositoryKnown) }

  public var ref: GitHubRef { GitHubRef(kind: kind, number: number, title: title, url: url) }

  private enum CodingKeys: String, CodingKey {
    case kind, number, title, body, url, state, author, labels, labelColors, assignees
    case commentCount, createdAt, updatedAt, isDraft, headBranch, baseBranch, ci, reviewDecision
    case isCrossRepository, crossRepositoryKnown
  }

  // Custom decode so fields added later (labelColors, isCrossRepository) don't invalidate older persisted JSON.
  // Encoding stays synthesized.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    kind = try c.decode(Kind.self, forKey: .kind)
    number = try c.decode(Int.self, forKey: .number)
    title = try c.decode(String.self, forKey: .title)
    body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
    url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
    state = try c.decodeIfPresent(String.self, forKey: .state) ?? "OPEN"
    author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
    labels = try c.decodeIfPresent([String].self, forKey: .labels) ?? []
    labelColors = (try? c.decodeIfPresent([String: String].self, forKey: .labelColors)) ?? [:]
    assignees = try c.decodeIfPresent([String].self, forKey: .assignees) ?? []
    commentCount = try c.decodeIfPresent(Int.self, forKey: .commentCount) ?? 0
    createdAt = try c.decode(Date.self, forKey: .createdAt)
    updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
    isDraft = try c.decodeIfPresent(Bool.self, forKey: .isDraft) ?? false
    headBranch = try c.decodeIfPresent(String.self, forKey: .headBranch)
    baseBranch = try c.decodeIfPresent(String.self, forKey: .baseBranch)
    ci = try? c.decodeIfPresent(PullRequest.CI.self, forKey: .ci)
    reviewDecision = try c.decodeIfPresent(String.self, forKey: .reviewDecision)
    isCrossRepository = (try? c.decodeIfPresent(Bool.self, forKey: .isCrossRepository)) ?? false
    let recorded = ((try? c.decodeIfPresent(Bool.self, forKey: .isCrossRepository)) ?? nil) != nil
    crossRepositoryKnown = ((try? c.decodeIfPresent(Bool.self, forKey: .crossRepositoryKnown)) ?? nil) ?? recorded
  }
}

/// GitHub-style label chip colors. Pure math so it's testable; the UI turns the RGB into Colors.
public enum GitHubLabelColor {
  public struct RGB: Equatable, Sendable {
    public var r, g, b: Double  // 0...1
    public init(r: Double, g: Double, b: Double) {
      self.r = r
      self.g = g
      self.b = b
    }
  }

  /// "d73a4a" / "#D73A4A" → RGB; nil for anything that isn't 6 hex digits.
  public static func parse(_ hex: String) -> RGB? {
    var s = hex.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
    return RGB(
      r: Double((v >> 16) & 0xff) / 255, g: Double((v >> 8) & 0xff) / 255, b: Double(v & 0xff) / 255)
  }

  /// Perceived lightness (0...1), Rec. 709 luma — same weights GitHub's label CSS uses.
  public static func perceivedLightness(_ c: RGB) -> Double {
    c.r * 0.2126 + c.g * 0.7152 + c.b * 0.0722
  }

  /// Foreground (text/border) color for a label on a dark background. Mirrors GitHub's dark
  /// theme: colors perceived darker than 0.6 get their HSL lightness raised by the shortfall,
  /// so near-black labels read as light grey and bright ones stay as they are.
  public static func darkForeground(_ c: RGB) -> RGB {
    let threshold = 0.6
    let p = perceivedLightness(c)
    guard p < threshold else { return c }
    let (h, s, l) = hsl(c)
    return rgb(h: h, s: s, l: min(1, l + (threshold - p)))
  }

  /// Foreground for a light background: colors perceived lighter than 0.45 are darkened by
  /// the excess so pale labels (e.g. "ededed", "fef2c0") stay legible on white.
  public static func lightForeground(_ c: RGB) -> RGB {
    let threshold = 0.45
    let p = perceivedLightness(c)
    guard p > threshold else { return c }
    let (h, s, l) = hsl(c)
    return rgb(h: h, s: s, l: max(0, l - (p - threshold)))
  }

  package static func hsl(_ c: RGB) -> (h: Double, s: Double, l: Double) {
    let mx = max(c.r, c.g, c.b)
    let mn = min(c.r, c.g, c.b)
    let l = (mx + mn) / 2
    guard mx != mn else { return (0, 0, l) }
    let d = mx - mn
    let s = l > 0.5 ? d / (2 - mx - mn) : d / (mx + mn)
    var h: Double
    if mx == c.r {
      h = (c.g - c.b) / d + (c.g < c.b ? 6 : 0)
    } else if mx == c.g {
      h = (c.b - c.r) / d + 2
    } else {
      h = (c.r - c.g) / d + 4
    }
    h /= 6
    return (h, s, l)
  }

  package static func rgb(h: Double, s: Double, l: Double) -> RGB {
    guard s > 0 else { return RGB(r: l, g: l, b: l) }
    func hue(_ p: Double, _ q: Double, _ t0: Double) -> Double {
      var t = t0
      if t < 0 { t += 1 }
      if t > 1 { t -= 1 }
      if t < 1 / 6 { return p + (q - p) * 6 * t }
      if t < 1 / 2 { return q }
      if t < 2 / 3 { return p + (q - p) * (2 / 3 - t) * 6 }
      return p
    }
    let q = l < 0.5 ? l * (1 + s) : l + s - l * s
    let p = 2 * l - q
    return RGB(r: hue(p, q, h + 1 / 3), g: hue(p, q, h), b: hue(p, q, h - 1 / 3))
  }
}

/// Lightweight pointer from a thread to the issue/PR it was assigned from (persisted).
public struct GitHubRef: Codable, Hashable, Sendable {
  public var kind: GitHubItem.Kind
  public var number: Int
  public var title: String
  public var url: String

  public init(kind: GitHubItem.Kind, number: Int, title: String, url: String) {
    self.kind = kind
    self.number = number
    self.title = title
    self.url = url
  }

  public var itemID: String { "\(kind.rawValue)#\(number)" }
}

/// Latest poll result for one project.
public struct GitHubFeed: Equatable, Sendable {
  public var items: [GitHubItem]  // issues and PRs, most recently updated first
  public var fetchedAt: Date?
  /// Human-readable reason the last poll failed (gh missing, not authed, not a GitHub repo, offline).
  /// Previous `items` are kept when a poll fails.
  public var error: String?
  /// Cause of `error`, when set.
  public var errorKind: GitHubError.Kind?

  public init(
    items: [GitHubItem] = [], fetchedAt: Date? = nil, error: String? = nil,
    errorKind: GitHubError.Kind? = nil
  ) {
    self.items = items
    self.fetchedAt = fetchedAt
    self.error = error
    self.errorKind = errorKind ?? (error == nil ? nil : .other)
  }

  public var issues: [GitHubItem] { items.filter { $0.kind == .issue } }
  public var pullRequests: [GitHubItem] { items.filter { $0.kind == .pullRequest } }
}

public struct GitHubError: Error, Equatable, Sendable {
  /// Machine-readable cause, so the UI can react (quiet empty state, `gh auth login` hint).
  public enum Kind: String, Sendable { case ghMissing, notAuthed, notGitHubRepo, offline, timedOut, other }
  public var message: String
  public var kind: Kind
  public init(_ message: String, kind: Kind = .other) {
    self.message = message
    self.kind = kind
  }
}

public enum GitHubFeedFetcher {
  /// Open issues and PRs for the repo at `repo` (a local path). Blocking; call off the main thread.
  public static func fetch(repo: String, limit: Int = 100) -> Result<[GitHubItem], GitHubError> {
    GitHubFetchImpl.fetch(repo: repo, limit: limit)
  }

  /// Parse `gh issue list --json <issueFields>` output.
  public static func parseIssues(_ json: String) -> [GitHubItem] {
    GitHubFetchImpl.parse(json, kind: .issue)
  }

  /// Parse `gh pr list --json <prFields>` output.
  public static func parsePullRequests(_ json: String) -> [GitHubItem] {
    GitHubFetchImpl.parse(json, kind: .pullRequest)
  }
}

/// Turning an item into agent work.
public enum GitHubAssign {
  /// Suggested branch for working on an item: a same-repo PR's head branch, "pr-<n>" for a fork
  /// PR (or one with no usable head name), or "issue-<n>-<slug>".
  public static func branchName(for item: GitHubItem) -> String {
    GitHubAssignImpl.branchName(for: item)
  }

  /// Default first message sent to the agent for this item.
  public static func prompt(for item: GitHubItem) -> String {
    GitHubAssignImpl.prompt(for: item)
  }

  /// Prepare a working directory for the item. With `worktree == false` returns the repo path.
  /// Issues: new worktree on `branch` (created from the default branch).
  /// PRs: worktree checked out on the PR's current head (works for fork PRs too). An existing
  /// local branch is only ever fast-forwarded; if it has diverged (local commits, or the PR was
  /// force-pushed) a suffixed branch ("<branch>-2") is created instead.
  /// Never returns the main checkout when `worktree` is true.
  /// Returns the cwd and the branch name in use. Blocking; call off the main thread.
  /// With `deferUpdate`, an existing worktree that is behind the PR is returned as it is,
  /// with the commit to fast-forward it to in `pendingUpdate`: the caller marks the threads
  /// that already work there first (a fork's code is about to arrive), then calls
  /// `fastForward`.
  public static func prepareWorkspace(
    repo: String, item: GitHubItem, branch: String, worktree: Bool, root: String, deferUpdate: Bool = false
  ) -> Result<(cwd: String, branch: String?, freshWorktree: FreshWorktrees.Token?, pendingUpdate: String?), GitHubError> {
    GitHubAssignImpl.prepareWorkspace(
      repo: repo, item: item, branch: branch, worktree: worktree, root: root, deferUpdate: deferUpdate)
  }

  /// The update `prepareWorkspace(deferUpdate: true)` left for the caller: a fast-forward
  /// only, refused rather than overwrite a local file, with no hooks run
  /// (`Git.fastForwardWithoutHooks`). Blocking; call off the main thread.
  public static func fastForward(_ worktree: String, to commit: String) -> Result<Void, GitHubError> {
    Git.fastForwardWithoutHooks(worktree, to: commit).mapError { GitHubError($0.message) }
  }
}
