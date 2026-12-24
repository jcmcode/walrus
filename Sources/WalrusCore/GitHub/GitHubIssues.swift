import Foundation

// Creating and editing issues. Reads and writes go through `gh api` with a JSON body, not
// `gh issue create` / `edit`: their `--label` splits names on commas, and the REST reply is the
// saved issue, so the list can show it without another fetch.

/// A repository on one GitHub host.
public struct GitHubRepository: Equatable, Sendable {
  public var host: String
  public var owner: String
  public var name: String

  public init(host: String, owner: String, name: String) {
    self.host = host
    self.owner = owner
    self.name = name
  }

  /// From a repository's, issue's or pull request's web address.
  public init?(url: String) {
    guard let u = URL(string: url), let host = u.host, !host.isEmpty else { return nil }
    let parts = u.pathComponents.filter { $0 != "/" }
    guard parts.count >= 2 else { return nil }
    self.init(host: host, owner: parts[0], name: parts[1])
  }

  public var slug: String { "\(owner)/\(name)" }
}

/// The parts of an issue the editor writes.
public struct GitHubIssueDraft: Codable, Equatable, Sendable {
  public var title: String
  public var body: String
  public var labels: [String]
  public var assignees: [String]

  public init(title: String = "", body: String = "", labels: [String] = [], assignees: [String] = []) {
    self.title = title
    self.body = body
    self.labels = labels
    self.assignees = assignees
  }

  /// GitHub's web editor saves CRLF line endings. They are read as plain newlines, so an
  /// untouched description never counts as changed.
  public init(_ item: GitHubItem) {
    self.init(
      title: item.title, body: item.body.replacingOccurrences(of: "\r\n", with: "\n"), labels: item.labels,
      assignees: item.assignees)
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
    body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
    labels = try c.decodeIfPresent([String].self, forKey: .labels) ?? []
    assignees = try c.decodeIfPresent([String].self, forKey: .assignees) ?? []
  }

  public var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// An issue being written: what it was when editing began (empty for a new one) and what it
/// says now. Knowing both lets a save send only what was changed, and notice when someone else
/// changed the same text on GitHub meanwhile.
public struct GitHubIssueEdit: Codable, Equatable, Sendable {
  public var original: GitHubIssueDraft
  public var draft: GitHubIssueDraft

  public init(original: GitHubIssueDraft = GitHubIssueDraft(), draft: GitHubIssueDraft? = nil) {
    self.original = original
    self.draft = draft ?? original
  }

  public var titleChanged: Bool { draft.trimmedTitle != original.trimmedTitle }
  public var bodyChanged: Bool { draft.body != original.body }
  public var labelsChanged: Bool { Set(draft.labels) != Set(original.labels) }
  public var assigneesChanged: Bool { Set(draft.assignees) != Set(original.assignees) }
  public var isChanged: Bool { titleChanged || bodyChanged || labelsChanged || assigneesChanged }

  /// Take in the issue as GitHub has it now. Text not edited here follows GitHub, and labels
  /// and people added or removed here are applied to GitHub's current ones. Returns what was
  /// changed in both places: those keep the text typed here and the old `original`.
  @discardableResult
  public mutating func absorb(_ latest: GitHubIssueDraft) -> [Conflict] {
    var conflicts: [Conflict] = []
    // As typed, not trimmed: a space may be the start of the next word.
    if draft.title == original.title {
      original.title = latest.title
      draft.title = latest.title
    } else if latest.trimmedTitle == original.trimmedTitle || latest.trimmedTitle == draft.trimmedTitle {
      original.title = latest.title
    } else {
      conflicts.append(.title)
    }
    if !bodyChanged {
      original.body = latest.body
      draft.body = latest.body
    } else if latest.body == original.body || latest.body == draft.body {
      original.body = latest.body
    } else {
      conflicts.append(.description)
    }
    func merged(_ mine: [String], _ base: [String], _ theirs: [String]) -> [String] {
      theirs.filter { mine.contains($0) || !base.contains($0) }
        + mine.filter { !base.contains($0) && !theirs.contains($0) }
    }
    draft.labels = merged(draft.labels, original.labels, latest.labels)
    draft.assignees = merged(draft.assignees, original.assignees, latest.assignees)
    original.labels = latest.labels
    original.assignees = latest.assignees
    return conflicts
  }

  /// `absorb`, keeping the text typed here where both sides changed it, so the next save
  /// replaces GitHub's. Only for a save the user made after being told: until then a stored
  /// draft keeps its old `original`, so reopening it warns again.
  public mutating func keepMine(over latest: GitHubIssueDraft) {
    let conflicts = absorb(latest)
    if conflicts.contains(.title) { original.title = latest.title }
    if conflicts.contains(.description) { original.body = latest.body }
  }

  /// Drop the text typed here where both sides changed it.
  public mutating func useTheirs(_ latest: GitHubIssueDraft) {
    let conflicts = absorb(latest)
    keepMine(over: latest)
    if conflicts.contains(.title) { draft.title = original.title }
    if conflicts.contains(.description) { draft.body = original.body }
  }

  public enum Conflict: String, Sendable { case title, description }
}

/// What the editor offers: where the issue goes and the labels and people it can carry.
public struct GitHubIssueForm: Equatable, Sendable {
  public struct Label: Equatable, Hashable, Sendable {
    public var name: String
    public var color: String?
    public init(name: String, color: String? = nil) {
      self.name = name
      self.color = color
    }
  }

  public var repository: GitHubRepository
  /// GitHub silently drops labels and assignees from anyone without triage access, so they
  /// are only offered to those who have it.
  public var canTriage: Bool
  public var labels: [Label]
  public var people: [String]
  /// The issue as it is on GitHub now; nil for a new one.
  public var latest: GitHubItem?
  /// The labels or people couldn't be listed.
  public var incomplete: Bool

  public init(
    repository: GitHubRepository, canTriage: Bool = true, labels: [Label] = [], people: [String] = [],
    latest: GitHubItem? = nil, incomplete: Bool = false
  ) {
    self.repository = repository
    self.canTriage = canTriage
    self.labels = labels
    self.people = people
    self.latest = latest
    self.incomplete = incomplete
  }
}

public enum GitHubIssueSave: Equatable, Sendable {
  case saved(GitHubItem)
  /// Someone changed the same text since editing began. Nothing was written.
  case conflict([GitHubIssueEdit.Conflict], latest: GitHubItem)
  case failed(GitHubError)
}

/// Every function blocks; call off the main thread.
public enum GitHubIssues {
  /// Runs one `gh` command with optional standard input. Tests pass a stand-in.
  package typealias Runner = @Sendable (_ args: [String], _ input: String?) -> Shell.Result

  package static func gh(cwd: String) -> Runner {
    { args, input in
      guard let exe = Shell.which("gh") else {
        return Shell.Result(status: 127, stdout: "", stderr: "not found: gh")
      }
      let rest = Array(args.dropFirst())
      guard let input else { return Shell.run(args, cwd: cwd, timeout: 30) }
      return Shell.runWithInput(exe, rest, input: input, cwd: cwd, timeout: 30)
    }
  }

  // MARK: Loading

  /// The editor's choices for a new issue, or for `item` with its current text.
  public static func form(cwd: String, item: GitHubItem?) -> Result<GitHubIssueForm, GitHubError> {
    form(item: item, run: gh(cwd: cwd))
  }

  package static func form(item: GitHubItem?, run: @escaping Runner) -> Result<GitHubIssueForm, GitHubError> {
    // An existing issue names its own repository. For a new one `gh` picks the one it also
    // lists issues from.
    var view = ["gh", "repo", "view"]
    if let item {
      guard let repo = GitHubRepository(url: item.url) else { return .failure(GitHubError("This issue has no address.")) }
      view.append("\(repo.host)/\(repo.slug)")
    }
    let r = run(view + ["--json", "url,hasIssuesEnabled,viewerPermission"], nil)
    guard r.ok else { return .failure(GitHubErrors.classify(r)) }
    guard let o = object(r.stdout), let repo = GitHubRepository(url: o["url"] as? String ?? "") else {
      return .failure(GitHubError("Couldn't read GitHub's answer about the repository."))
    }
    guard o["hasIssuesEnabled"] as? Bool != false else {
      return .failure(GitHubError("Issues are turned off for \(repo.slug)."))
    }
    var form = GitHubIssueForm(
      repository: repo,
      canTriage: ["ADMIN", "MAINTAIN", "WRITE", "TRIAGE"].contains(o["viewerPermission"] as? String ?? ""))

    let lock = NSLock()
    var latest: Result<GitHubItem, GitHubError>?
    var labels: Shell.Result?
    var people: Shell.Result?
    let group = DispatchGroup()
    func start(_ work: @escaping () -> Void) {
      DispatchQueue.global(qos: .userInitiated).async(group: group, execute: work)
    }
    if let item {
      start {
        let answer = read(item.number, in: repo, run: run)
        lock.withLock { latest = answer }
      }
    }
    if form.canTriage {
      start {
        let answer = run(
          api(repo, "labels?per_page=100") + ["--paginate", "--jq", ".[] | [.name, .color] | @json"], nil)
        lock.withLock { labels = answer }
      }
      start {
        let answer = run(api(repo, "assignees?per_page=100") + ["--paginate", "--jq", ".[].login"], nil)
        lock.withLock { people = answer }
      }
    }
    group.wait()
    switch latest {
    case .failure(let e): return .failure(e)
    case .success(let item): form.latest = item
    case nil: break
    }
    if form.canTriage {
      form.incomplete = labels?.ok != true || people?.ok != true
      if let labels, labels.ok { form.labels = parseLabels(labels.stdout) }
      if let people, people.ok { form.people = people.stdout.split(whereSeparator: \.isNewline).map(String.init) }
    }
    return .success(form)
  }

  /// One `["name","color"]` per line.
  package static func parseLabels(_ out: String) -> [GitHubIssueForm.Label] {
    out.split(whereSeparator: \.isNewline).compactMap { line in
      guard let pair = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [Any],
        let name = pair.first as? String, !name.isEmpty
      else { return nil }
      return GitHubIssueForm.Label(name: name, color: pair.count > 1 ? pair[1] as? String : nil)
    }
  }

  private static func read(_ number: Int, in repo: GitHubRepository, run: Runner) -> Result<GitHubItem, GitHubError> {
    let r = run(api(repo, "issues/\(number)"), nil)
    guard r.ok else { return .failure(failure(r, writing: false)) }
    guard let item = parse(r.stdout) else { return .failure(GitHubError("Couldn't read issue #\(number) from GitHub.")) }
    // GitHub answers for a transferred issue with the one it became. Never write to the old address.
    let now = GitHubRepository(url: item.url)
    guard item.number == number,
      now?.host.lowercased() == repo.host.lowercased(),
      now?.slug.lowercased() == repo.slug.lowercased()
    else {
      let target =
        now.map { $0.host.lowercased() == repo.host.lowercased() ? $0.slug : "\($0.host)/\($0.slug)" }
        ?? "another repository"
      return .failure(GitHubError("This issue moved to \(target) #\(item.number). Edit it there."))
    }
    return .success(item)
  }

  // MARK: Writing

  public static func create(
    _ draft: GitHubIssueDraft, in repo: GitHubRepository, cwd: String
  ) -> Result<GitHubItem, GitHubError> {
    create(draft, in: repo, run: gh(cwd: cwd))
  }

  package static func create(
    _ draft: GitHubIssueDraft, in repo: GitHubRepository, run: Runner
  ) -> Result<GitHubItem, GitHubError> {
    guard !draft.trimmedTitle.isEmpty else { return .failure(GitHubError("An issue needs a title.")) }
    var fields: [String: Any] = ["title": draft.trimmedTitle, "body": draft.body]
    if !draft.labels.isEmpty { fields["labels"] = draft.labels }
    if !draft.assignees.isEmpty { fields["assignees"] = draft.assignees }
    return send("POST", "issues", fields, to: repo, run: run)
  }

  /// Reads the issue again, then sends only the fields `edit` changed. Refuses when someone
  /// else changed the same title or description since `edit.original`.
  public static func save(
    _ edit: GitHubIssueEdit, number: Int, in repo: GitHubRepository, cwd: String
  ) -> GitHubIssueSave {
    save(edit, number: number, in: repo, run: gh(cwd: cwd))
  }

  package static func save(
    _ edit: GitHubIssueEdit, number: Int, in repo: GitHubRepository, run: Runner
  ) -> GitHubIssueSave {
    guard !edit.draft.trimmedTitle.isEmpty else { return .failed(GitHubError("An issue needs a title.")) }
    let latest: GitHubItem
    switch read(number, in: repo, run: run) {
    case .failure(let e): return .failed(e)
    case .success(let item): latest = item
    }
    var edit = edit
    let conflicts = edit.absorb(GitHubIssueDraft(latest))
    guard conflicts.isEmpty else { return .conflict(conflicts, latest: latest) }
    var fields: [String: Any] = [:]
    if edit.titleChanged { fields["title"] = edit.draft.trimmedTitle }
    if edit.bodyChanged { fields["body"] = edit.draft.body }
    if edit.labelsChanged { fields["labels"] = edit.draft.labels }
    if edit.assigneesChanged { fields["assignees"] = edit.draft.assignees }
    guard !fields.isEmpty else { return .saved(latest) }
    switch send("PATCH", "issues/\(number)", fields, to: repo, run: run) {
    case .success(let item): return .saved(item)
    case .failure(let e): return .failed(e)
    }
  }

  private static func send(
    _ method: String, _ path: String, _ fields: [String: Any], to repo: GitHubRepository, run: Runner
  ) -> Result<GitHubItem, GitHubError> {
    guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else {
      return .failure(GitHubError("Couldn't encode the issue."))
    }
    let r = run(api(repo, path) + ["--method", method, "--input", "-"], String(decoding: data, as: UTF8.self))
    guard r.ok else { return .failure(failure(r, writing: true)) }
    guard let item = parse(r.stdout) else {
      return .failure(GitHubError("GitHub accepted the issue, but its answer couldn't be read. Check it on GitHub."))
    }
    return .success(item)
  }

  private static func api(_ repo: GitHubRepository, _ path: String) -> [String] {
    ["gh", "api", "--hostname", repo.host, "repos/\(repo.slug)/\(path)"]
  }

  /// `gh api` prints the reason on stderr as "gh: Not Found (HTTP 404)".
  package static func failure(_ r: Shell.Result, writing: Bool) -> GitHubError {
    // A write whose answer never came may still have happened, and trying again would post it twice.
    if r.status == 124, writing {
      return GitHubError(
        "GitHub took too long to answer, so this may already be saved. Check on GitHub before trying again.",
        kind: .timedOut)
    }
    let s = r.stderr
    if s.contains("HTTP 403") {
      // Rate limits and single sign-on are 403s too, and say what to do.
      let reason = s.lowercased()
      if reason.contains("must have") || reason.contains("not accessible") || reason.contains("forbidden") {
        return GitHubError("Your GitHub account isn't allowed to \(writing ? "change" : "see") this.")
      }
    }
    if s.contains("HTTP 404") {
      return GitHubError("GitHub can't find this issue or repository, or your account isn't allowed to change it.")
    }
    if s.contains("HTTP 410") { return GitHubError("This issue was deleted, or issues are turned off.") }
    return GitHubErrors.classify(r)
  }

  // MARK: Parsing

  /// One issue in the REST API's shape.
  package static func parse(_ json: String) -> GitHubItem? {
    guard var o = object(json), o["number"] != nil, let url = o["html_url"] as? String else { return nil }
    o["url"] = url
    o["author"] = o["user"]
    o["createdAt"] = o["created_at"]
    o["updatedAt"] = o["updated_at"]
    o["state"] = (o["state"] as? String)?.uppercased()
    return GitHubFeedFetcher.item(o, kind: .issue)
  }

  private static func object(_ json: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
  }

  // MARK: The list

  /// The result of a fetch that began at `started`, with the issues saved after that on top:
  /// the fetch may have read them before the save. `late` is what the next fetch still needs.
  public static func merging(
    _ writes: [(item: GitHubItem, at: Date)], into items: [GitHubItem], fetchStarted started: Date
  ) -> (items: [GitHubItem], late: [(item: GitHubItem, at: Date)]) {
    let late = writes.filter { $0.at > started }
    return (late.reduce(items) { applying($1.item, to: $0) }, late)
  }

  /// `items` with `written` put in place of its older copy, or added. One that isn't open
  /// leaves, because the list only holds open ones.
  public static func applying(_ written: GitHubItem, to items: [GitHubItem]) -> [GitHubItem] {
    var out = items.filter { $0.id != written.id }
    if written.state == "OPEN" { out.append(written) }
    return out.sorted { ($0.updatedAt, $0.number) > ($1.updatedAt, $1.number) }
  }
}

/// Unsent issue text, one per project and issue, kept on disk so closing the editor, an update
/// or a crash doesn't lose it.
public final class GitHubIssueDraftStore: @unchecked Sendable {
  private let url: URL?
  private let lock = NSLock()
  private let queue = DispatchQueue(label: "walrus.github-issue-drafts")
  private var edits: [String: GitHubIssueEdit]

  /// Nil keeps drafts in memory only.
  public init(url: URL?) {
    self.url = url
    // Entry by entry: one that can't be read must not take the others with it.
    let raw = url.flatMap { try? Data(contentsOf: $0) }
      .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
    edits = raw.compactMapValues {
      guard JSONSerialization.isValidJSONObject($0), let data = try? JSONSerialization.data(withJSONObject: $0)
      else { return nil }
      return try? JSONDecoder().decode(GitHubIssueEdit.self, from: data)
    }
  }

  private static func key(_ project: UUID, _ issue: Int?) -> String {
    "\(project.uuidString)/\(issue.map(String.init) ?? "new")"
  }

  public func edit(_ project: UUID, issue: Int?) -> GitHubIssueEdit? {
    lock.withLock { edits[Self.key(project, issue)] }
  }

  /// Nil, or an edit that changes nothing, forgets it.
  public func set(_ edit: GitHubIssueEdit?, _ project: UUID, issue: Int?) {
    let key = Self.key(project, issue)
    let kept = edit.flatMap { $0.isChanged ? $0 : nil }
    let changed = lock.withLock {
      guard edits[key] != kept else { return false }
      edits[key] = kept
      return true
    }
    if changed { save() }
  }

  public func removeAll(_ project: UUID) {
    let prefix = project.uuidString + "/"
    let changed = lock.withLock {
      let before = edits.count
      edits = edits.filter { !$0.key.hasPrefix(prefix) }
      return edits.count != before
    }
    if changed { save() }
  }

  private func save() {
    guard let url else { return }
    // Reads the drafts when it runs, so the last write always holds the newest text.
    queue.async { [self] in
      guard let data = try? JSONEncoder().encode(lock.withLock { edits }) else { return }
      try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? data.write(to: url, options: .atomic)
    }
  }

  /// Block until pending writes finish.
  public func flush() { queue.sync {} }
}
