import SwiftUI
import WalrusCore

/// Snapshots for the notification bell, its popover, and the menu bar panel.
@MainActor
enum NotificationSnapshots {
  static func render(_ r: Snapshots.Renderer) {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("walrus-nsnap-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let m = AppModel(
      store: Store(
        stateURL: tmp.appendingPathComponent("state.json"),
        threadsDir: tmp.appendingPathComponent("threads")))
    let p = Project(name: "walrus", path: "/Users/dev/Projects/walrus")
    let t1 = ThreadInfo(projectID: p.id, agent: "claude", title: "Redesign sidebar & Files panel", cwd: p.path)
    let t2 = ThreadInfo(projectID: p.id, agent: "codex", title: "Fix ACP reconnect race on wake", cwd: p.path)
    let t3 = ThreadInfo(projectID: p.id, agent: "agy", title: "Add streaming diff benchmarks", cwd: p.path)
    m.projects = [p]
    m.threads = [t1, t2, t3]
    m.session(for: t1).status = .working
    m.session(for: t2).status = .needsInput
    m.session(for: t3).status = .idle
    let now = Date()
    var feed = NotificationFeed()
    feed.add(AppNotification(kind: .usage, title: "Claude usage at 92%", body: "5h window is nearly used up", agent: "claude", date: now.addingTimeInterval(-86400 * 2)))
    feed.add(AppNotification(kind: .review, title: "#142 Add notifications bell", body: "walrus: Approved", date: now.addingTimeInterval(-3 * 3600), read: true))
    feed.add(AppNotification(kind: .ci, title: "#142 Add notifications bell", body: "walrus: CI failing", date: now.addingTimeInterval(-40 * 60)))
    feed.add(AppNotification(kind: .error, title: t3.title, body: "Antigravity error: connection closed", threadID: t3.id, agent: "agy", date: now.addingTimeInterval(-12 * 60)))
    feed.add(AppNotification(kind: .finished, title: t1.title, body: "Claude finished", threadID: t1.id, agent: "claude", date: now.addingTimeInterval(-5 * 60)))
    feed.add(AppNotification(kind: .needsInput, title: t2.title, body: "Codex needs your input", threadID: t2.id, agent: "codex", date: now.addingTimeInterval(-40)))
    m.notifications = feed

    let s = Snapshots.Renderer(dir: r.dir, model: m)
    s.shot("notif-bell", CGSize(width: 120, height: 48)) {
      HStack(spacing: 14) {
        NotificationBell()
        Image(systemName: "bell").foregroundStyle(Theme.textDim)
      }
    }
    s.shot("notif-popover", CGSize(width: 340, height: 420)) { NotificationList() }
    s.shot("notif-empty", CGSize(width: 340, height: 180)) {
      NotificationList().environment(AppModel(store: m.store))
    }
    s.shot("menubar-panel", CGSize(width: 320, height: 640), settle: 0.4) {
      MenuBarPanelView(onJump: { _ in }, onNewThread: {}, onOpen: {}, onQuit: {})
    }
    let idleModel = AppModel(store: m.store)
    s.shot("menubar-label", CGSize(width: 240, height: 110)) {
      VStack(spacing: 10) {
        HStack(spacing: 16) {
          MenuBarLabel().environment(idleModel)
          MenuBarLabel().environment(m)
          Image(systemName: "terminal")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14).frame(height: 28)
        .background(Color(hex: 0x1E1F24), in: RoundedRectangle(cornerRadius: 6))

        HStack(spacing: 16) {
          MenuBarLabel().environment(idleModel)
          MenuBarLabel().environment(m)
          Image(systemName: "terminal")
        }
        .foregroundStyle(.black)
        .padding(.horizontal, 14).frame(height: 28)
        .background(Color(hex: 0xEAECEF), in: RoundedRectangle(cornerRadius: 6))
      }
      .padding(12)
    }
  }
}
