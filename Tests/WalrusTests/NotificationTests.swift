import Foundation
import WalrusCore

func notificationTests(_ t: T) throws {
  var gone = NotificationFeed()
  let deleted = UUID()
  gone.add(AppNotification(kind: .finished, title: "a", body: "", threadID: deleted))
  gone.add(AppNotification(kind: .usage, title: "b", body: ""))
  t.expect(gone.remove(threads: [deleted]) && gone.items.map(\.title) == ["b"], "a deleted thread's entries go")
  t.expect(!gone.remove(threads: [deleted]))
  let child = UUID()
  gone.add(AppNotification(kind: .needsInput, title: "c", body: "", threadID: UUID(), sessionID: child))
  t.expect(gone.remove(threads: [child]) && gone.items.map(\.title) == ["b"], "and a deleted subagent's")

  var f = NotificationFeed()
  let th = UUID()
  f.add(AppNotification(kind: .finished, title: "a", threadID: th))
  f.add(AppNotification(kind: .finished, title: "a", threadID: th))
  t.eq(f.items.count, 1)
  t.eq(f.unread, 1)
  for i in 0..<150 { f.add(AppNotification(kind: .error, title: "e\(i)")) }
  t.eq(f.items.count, NotificationFeed.cap)
  f.markRead(thread: th)
  f.markAllRead()
  t.eq(f.unread, 0)
  f.clear()
  t.expect(f.items.isEmpty)

  f.add(AppNotification(kind: .usage, title: "now"))
  f.add(AppNotification(kind: .usage, title: "old", date: Date().addingTimeInterval(-3 * 86400)))
  let g = f.grouped()
  t.eq(g.today.count, 1)
  t.eq(g.earlier.count, 1)
  let url = FileManager.default.temporaryDirectory.appendingPathComponent("nf-\(UUID()).json")
  defer { try? FileManager.default.removeItem(at: url) }
  f.save(to: url)
  t.expectPrivateFile(url)
  t.eq(NotificationFeed.load(from: url).items.count, 2)

  let a = GitHubItem(kind: .pullRequest, number: 1, title: "x", ci: .pending)
  var b = a
  b.ci = .failing
  b.reviewDecision = "APPROVED"
  let c = GitHubChanges.diff(old: [a], new: [b])
  t.eq(c.count, 2)
  t.expect(c.first?.kind == .ci && c.last?.kind == .review)
  t.expect(GitHubChanges.diff(old: [], new: [b]).isEmpty)
}
