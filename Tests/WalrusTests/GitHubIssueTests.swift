import Foundation
import WalrusCore

/// Stands in for `gh`: answers from `reply` and records what was asked. Calls run concurrently.
private final class FakeGH: @unchecked Sendable {
  private let lock = NSLock()
  private var log: [(args: [String], input: String?)] = []
  private let reply: ([String]) -> Shell.Result
  init(_ reply: @escaping ([String]) -> Shell.Result) { self.reply = reply }

  var calls: [(args: [String], input: String?)] { lock.withLock { log } }
  var writes: [(args: [String], input: String?)] { calls.filter { $0.input != nil } }
  func body(_ i: Int = 0) -> [String: Any] {
    guard writes.indices.contains(i), let s = writes[i].input else { return [:] }
    return ((try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]) ?? [:]
  }
  var run: GitHubIssues.Runner {
    { args, input in
      self.lock.withLock { self.log.append((args, input)) }
      return self.reply(args)
    }
  }
}

private func ok(_ s: String) -> Shell.Result { Shell.Result(status: 0, stdout: s, stderr: "") }
private func bad(_ s: String, _ status: Int32 = 1) -> Shell.Result { Shell.Result(status: status, stdout: "", stderr: s) }

private func issueJSON(
  title: String = "Crash", body: String? = "Steps", labels: [String] = ["bug"], state: String = "open"
) -> String {
  let o: [String: Any] = [
    "number": 12, "title": title, "body": body as Any? ?? NSNull(), "state": state,
    "url": "https://api.github.com/repos/acme/app/issues/12", "html_url": "https://github.com/acme/app/issues/12",
    "user": ["login": "alice"], "labels": labels.map { ["name": $0, "color": "D73A4A"] },
    "assignees": [["login": "bob"]], "comments": 3,
    "created_at": "2026-11-20T15:04:05Z", "updated_at": "2026-11-21T09:00:00Z",
  ]
  return String(decoding: try! JSONSerialization.data(withJSONObject: o), as: UTF8.self)
}

func githubIssueTests(_ t: T) throws {
  let repo = GitHubRepository(host: "github.com", owner: "acme", name: "app")
  t.eq(GitHubRepository(url: "https://github.com/acme/app/issues/12"), repo)
  t.eq(GitHubRepository(url: "https://ghe.example.com/o/r")?.host, "ghe.example.com")
  t.expect(GitHubRepository(url: "") == nil)
  t.expect(GitHubRepository(url: "https://github.com/acme") == nil)

  // MARK: parsing the REST shape
  let item = GitHubIssues.parse(issueJSON())
  t.eq(item?.id, "issue#12")
  t.eq(item?.url, "https://github.com/acme/app/issues/12")
  t.eq(item?.state, "OPEN")
  t.eq(item?.author, "alice")
  t.eq(item?.labelColors, ["bug": "d73a4a"])
  t.eq(item?.assignees, ["bob"])
  t.eq(item?.commentCount, 3)
  t.eq(item?.updatedAt, GitHubFeedFetcher.parseIssues(#"[{"number":1,"updatedAt":"2026-11-21T09:00:00Z"}]"#)[0].updatedAt)
  t.eq(GitHubIssues.parse(issueJSON(body: nil))?.body, "")
  t.expect(GitHubIssues.parse("{}") == nil)

  // MARK: the form
  func answering(permission: String = "WRITE", enabled: Bool = true, labels: Shell.Result) -> FakeGH {
    FakeGH { args in
      if args.contains("view") {
        return ok(#"{"url":"https://github.com/acme/app","hasIssuesEnabled":\#(enabled),"viewerPermission":"\#(permission)"}"#)
      }
      if args.contains(where: { $0.contains("/labels?") }) { return labels }
      if args.contains(where: { $0.contains("/assignees?") }) { return ok("alice\nbob\n") }
      return ok(issueJSON())
    }
  }
  let labelLines = ok("[\"bug\",\"d73a4a\"]\n[\"needs, thought\",\"ededed\"]\n")
  var gh = answering(labels: labelLines)
  let new = try GitHubIssues.form(item: nil, run: gh.run).get()
  t.eq(new.repository, repo)
  t.eq(new.labels.map(\.name), ["bug", "needs, thought"])
  t.eq(new.people, ["alice", "bob"])
  t.expect(new.latest == nil && new.canTriage && !new.incomplete)
  t.eq(gh.calls[0].args.prefix(4), ["gh", "repo", "view", "--json"])
  gh = answering(permission: "READ", labels: labelLines)
  let reader = try GitHubIssues.form(item: item, run: gh.run).get()
  t.expect(!reader.canTriage && reader.labels.isEmpty)
  t.eq(reader.latest?.number, 12)
  t.expect(gh.calls[0].args.contains("github.com/acme/app"), "an issue names its own repository")
  t.eq(gh.calls.count, 2)
  t.eq(try GitHubIssues.form(item: nil, run: answering(labels: bad("boom")).run).get().incomplete, true)
  if case .failure(let e) = GitHubIssues.form(item: nil, run: answering(enabled: false, labels: labelLines).run) {
    t.expect(e.message.contains("turned off"))
  } else { t.fail("issues turned off") }

  // MARK: creating
  gh = FakeGH { _ in ok(issueJSON()) }
  let draft = GitHubIssueDraft(title: "  Crash \n", body: "@file\n\"x\"", labels: ["needs, thought"])
  t.eq(try GitHubIssues.create(draft, in: repo, run: gh.run).get().number, 12)
  t.eq(gh.writes[0].args, [
    "gh", "api", "--hostname", "github.com", "repos/acme/app/issues", "--method", "POST", "--input", "-",
  ])
  t.eq(gh.body()["title"] as? String, "Crash")
  t.eq(gh.body()["body"] as? String, "@file\n\"x\"")
  t.eq(gh.body()["labels"] as? [String], ["needs, thought"])
  t.expect(gh.body()["assignees"] == nil)
  gh = FakeGH { _ in ok(issueJSON()) }
  if case .success = GitHubIssues.create(GitHubIssueDraft(title: "  "), in: repo, run: gh.run) { t.fail("no title") }
  t.eq(gh.calls.count, 0)

  // MARK: absorbing GitHub's version
  let base = GitHubIssueDraft(title: "A", body: "one", labels: ["bug", "ui"], assignees: ["bob"])
  var edit = GitHubIssueEdit(original: base)
  t.expect(!edit.isChanged)
  edit.draft.body = "mine"
  edit.draft.labels = ["ui", "p1"]  // -bug +p1
  var theirs = GitHubIssueDraft(title: "B", body: "one", labels: ["bug", "ui", "docs"], assignees: [])
  t.eq(edit.absorb(theirs), [])
  t.eq(edit.draft, GitHubIssueDraft(title: "B", body: "mine", labels: ["ui", "docs", "p1"], assignees: []))
  t.eq(edit.original, theirs)
  theirs.body = "theirs"
  t.eq(edit.absorb(theirs), [.description])
  t.eq(edit.draft.body, "mine")
  t.eq(edit.absorb(theirs), [.description])  // a conflict stays until it is settled
  var settled = edit
  settled.keepMine(over: theirs)
  t.eq(settled.draft.body, "mine")
  t.eq(settled.absorb(theirs), [])  // the next save goes through
  t.expect(settled.bodyChanged)
  settled = edit
  settled.useTheirs(theirs)
  t.eq(settled.draft.body, "theirs")
  t.eq(settled.draft.labels, edit.draft.labels)
  t.expect(!settled.bodyChanged)
  theirs.body = "mine"
  t.eq(edit.absorb(theirs), [])  // the same edit on both sides agrees
  t.expect(!edit.bodyChanged)
  // A space typed while the issue loads is the start of a word, and a stray one is no change.
  var typing = GitHubIssueEdit(original: base)
  typing.draft.title = "A "
  t.expect(!typing.isChanged)
  t.eq(typing.absorb(GitHubIssueDraft(title: "Z", body: "one")), [.title])
  t.eq(typing.draft.title, "A ")
  t.expect(!GitHubIssueEdit(original: GitHubIssueDraft(title: " padded ")).isChanged)
  typing.draft.title = "My A"
  t.eq(typing.absorb(GitHubIssueDraft(title: "A ", body: "one")), [])  // only whitespace changed there
  // CRLF from GitHub's own editor is no change.
  t.eq(GitHubIssueDraft(GitHubItem(kind: .issue, number: 1, title: "t", body: "a\r\nb")).body, "a\nb")

  // MARK: saving
  func saver(_ current: String) -> FakeGH { FakeGH { _ in ok(current) } }
  let started = GitHubIssueDraft(title: "Crash", body: "Steps", labels: ["bug"], assignees: ["bob"])
  var change = GitHubIssueEdit(original: started)
  change.draft.title = "Crash on launch"
  gh = saver(issueJSON(body: "Steps, edited by someone else"))
  if case .saved = GitHubIssues.save(change, number: 12, in: repo, run: gh.run) {} else { t.fail("save") }
  t.eq(gh.body().keys.sorted(), ["title"])  // only what was changed is sent
  t.expect(gh.writes[0].args.contains("PATCH") && gh.writes[0].args.contains("repos/acme/app/issues/12"))
  gh = saver(issueJSON(title: "Their title"))
  if case .conflict(let c, let latest) = GitHubIssues.save(change, number: 12, in: repo, run: gh.run) {
    t.eq(c, [.title])
    t.eq(latest.title, "Their title")
  } else { t.fail("conflicting title was saved") }
  t.eq(gh.writes.count, 0)
  change = GitHubIssueEdit(original: started)
  change.draft.labels = []
  gh = saver(issueJSON(labels: ["bug", "docs"]))
  _ = GitHubIssues.save(change, number: 12, in: repo, run: gh.run)
  t.eq(gh.body()["labels"] as? [String], ["docs"])  // a label added on GitHub meanwhile stays
  change = GitHubIssueEdit(original: started)
  change.draft.body = ""
  gh = saver(issueJSON())
  _ = GitHubIssues.save(change, number: 12, in: repo, run: gh.run)
  t.eq(gh.body()["body"] as? String, "")  // a description can be emptied
  // Told of a clash, the next save replaces it, unless the text changed yet again.
  change = GitHubIssueEdit(original: started)
  change.draft.title = "Mine"
  change.keepMine(over: GitHubIssueDraft(title: "Theirs", body: "Steps", labels: ["bug"], assignees: ["bob"]))
  gh = saver(issueJSON(title: "Theirs"))
  _ = GitHubIssues.save(change, number: 12, in: repo, run: gh.run)
  t.eq(gh.body()["title"] as? String, "Mine")
  gh = saver(issueJSON(title: "Theirs again"))
  if case .conflict = GitHubIssues.save(change, number: 12, in: repo, run: gh.run) {} else { t.fail("third edit lost") }
  t.eq(gh.writes.count, 0)
  // Already as wanted: nothing to send.
  gh = saver(issueJSON(title: "Mine"))
  if case .saved = GitHubIssues.save(change, number: 12, in: repo, run: gh.run) {} else { t.fail("nothing to save") }
  t.eq(gh.writes.count, 0)
  change = GitHubIssueEdit(original: started)
  change.draft.assignees = ["alice"]
  gh = saver(issueJSON())
  _ = GitHubIssues.save(change, number: 12, in: repo, run: gh.run)
  t.eq(gh.body()["assignees"] as? [String], ["alice"])
  // A transferred issue is never written at its old address.
  let movedCases = [
    (7, repo, "moved to acme/app #12"),
    (12, GitHubRepository(host: "github.com", owner: "old", name: "app"), "moved to acme/app #12"),
    (12, GitHubRepository(host: "ghe.example.com", owner: "acme", name: "app"), "moved to github.com/acme/app #12"),
  ]
  for (asked, at, expected) in movedCases {
    gh = saver(issueJSON())
    if case .failed(let e) = GitHubIssues.save(change, number: asked, in: at, run: gh.run) {
      t.expect(e.message.contains(expected), e.message)
    } else { t.fail("saved a transferred issue") }
    t.eq(gh.writes.count, 0)
  }
  gh = saver(issueJSON())
  let upperHost = GitHubRepository(host: "GITHUB.COM", owner: "acme", name: "app")
  if case .saved = GitHubIssues.save(change, number: 12, in: upperHost, run: gh.run) {} else {
    t.fail("host comparison wasn't case-insensitive")
  }
  // The write itself fails, or its answer can't be read.
  for (answer, says) in [(bad("", 124), "may already"), (ok("not json"), "accepted")] {
    gh = FakeGH { $0.contains("PATCH") ? answer : ok(issueJSON()) }
    if case .failed(let e) = GitHubIssues.save(change, number: 12, in: repo, run: gh.run) {
      t.expect(e.message.contains(says), e.message)
    } else { t.fail("failed write reported as saved") }
    t.eq(gh.writes.count, 1)
  }
  gh = FakeGH { _ in bad("gh: Not Found (HTTP 404)") }
  if case .failed = GitHubIssues.save(change, number: 12, in: repo, run: gh.run) {} else { t.fail("unreadable issue") }
  t.eq(gh.writes.count, 0)

  // MARK: errors
  t.expect(GitHubIssues.failure(bad("", 124), writing: true).message.contains("may already"))
  t.expect(!GitHubIssues.failure(bad("", 124), writing: false).message.contains("may already"))
  t.expect(
    GitHubIssues.failure(bad("gh: Must have admin rights to Repository. (HTTP 403)"), writing: true).message
      .contains("isn't allowed"))
  t.expect(
    GitHubIssues.failure(bad("gh: API rate limit exceeded (HTTP 403)"), writing: true).message.contains("rate limit"))
  t.eq(GitHubIssues.failure(bad("gh: Bad credentials (HTTP 401)"), writing: true).kind, .notAuthed)

  // MARK: the list
  let older = GitHubItem(kind: .issue, number: 12, title: "Old", updatedAt: Date(timeIntervalSince1970: 0))
  let pr = GitHubItem(kind: .pullRequest, number: 9, title: "PR", updatedAt: Date(timeIntervalSince1970: 5))
  let saved = item!
  t.eq(GitHubIssues.applying(saved, to: [pr, older]).map(\.title), ["Crash", "PR"])
  t.eq(GitHubIssues.applying(saved, to: []).map(\.number), [12])
  t.eq(GitHubIssues.applying(GitHubIssues.parse(issueJSON(state: "closed"))!, to: [pr, older]).map(\.number), [9])

  // A save during a fetch outlives that fetch's result, and not the next one's.
  let began = Date()
  let writes = [(item: saved, at: began.addingTimeInterval(1))]
  let during = GitHubIssues.merging(writes, into: [older], fetchStarted: began)
  t.eq(during.items.map(\.title), ["Crash"])
  t.eq(during.late.count, 1)
  let after = GitHubIssues.merging(during.late, into: [older], fetchStarted: began.addingTimeInterval(2))
  t.eq(after.items.map(\.title), ["Old"])
  t.eq(after.late.count, 0)

  // MARK: drafts on disk
  let dir = scratchDir("issue-drafts")
  defer { try? FileManager.default.removeItem(atPath: dir) }
  let url = URL(fileURLWithPath: dir).appendingPathComponent("drafts.json")
  let p = UUID(), q = UUID()
  let store = GitHubIssueDraftStore(url: url)
  // Removing a project that has no drafts doesn't create the file.
  store.removeAll(p)
  store.flush()
  t.expect(!FileManager.default.fileExists(atPath: url.path), "removeAll created drafts.json for an empty store")
  let unsent = GitHubIssueEdit(draft: GitHubIssueDraft(title: "Unsent"))
  store.set(unsent, p, issue: nil)
  store.set(change, p, issue: 12)
  store.set(unsent, q, issue: nil)
  store.set(GitHubIssueEdit(original: base), q, issue: 3)
  store.flush()
  t.expectPrivateFile(url)
  var again = GitHubIssueDraftStore(url: url)
  t.eq(again.edit(p, issue: nil), unsent)
  t.eq(again.edit(p, issue: 12), change)
  t.expect(again.edit(q, issue: 3) == nil, "an unchanged edit isn't kept")
  again.removeAll(p)
  again.set(nil, q, issue: 3)
  again.flush()
  again = GitHubIssueDraftStore(url: url)
  t.expect(again.edit(p, issue: 12) == nil)
  t.eq(again.edit(q, issue: nil), unsent)
  // One unreadable entry leaves the rest, and removing an absent project leaves the bytes untouched.
  let rawBytes = Data(#"{"\#(p.uuidString)/new": 5, "\#(q.uuidString)/new": {"original": {}, "draft": {"title": "Kept"}}}"#.utf8)
  try rawBytes.write(to: url)
  let reloaded = GitHubIssueDraftStore(url: url)
  reloaded.removeAll(UUID())
  reloaded.flush()
  t.eq(try Data(contentsOf: url), rawBytes)
  t.eq(reloaded.edit(q, issue: nil)?.draft.title, "Kept")
}
