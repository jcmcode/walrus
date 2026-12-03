import Foundation

/// A synthetic project with a known answer key, for judging models and exercising the whole
/// Status pipeline without anyone's real data (`acp-smoke --status`, `WALRUS_STATUS_E2E`).
public enum StatusDemo {
  /// A synthetic project with a known answer key, for judging models without real data:
  ///   T login   → needs_decision (agent asked a question)
  ///   T perms   → needs_decision (pending permission)
  ///   T ci      → needs_work (failing tests, unchecked plan)
  ///   T rename  → needs_work (docs still TODO)
  ///   T flaky   → blocked (waiting on logs from CI)
  ///   T docs    → nothing (finished and acknowledged)
  ///   T darkmode→ nothing (agent is working right now)
  public static func inputs(now: Date = Date(), projectID pid: UUID = UUID()) -> [StatusThreadInput] {
    func thread(_ title: String, _ agent: String, minutes: Double, branch: String? = nil) -> ThreadInfo {
      var t = ThreadInfo(projectID: pid, agent: agent, title: title, cwd: "/tmp/demo-app", branch: branch)
      t.updated = now.addingTimeInterval(-minutes * 60)
      return t
    }
    func msgs(_ minutes: Double, _ pairs: [(ChatItem.Kind, String)]) -> [ChatItem] {
      pairs.enumerated().map { i, p in
        ChatItem(kind: p.0, text: p.1, date: now.addingTimeInterval(-minutes * 60 + Double(i) * 30))
      }
    }
    let failed = ChatItem(
      kind: .tool, text: "",
      tool: ToolInfo(
        id: "t1", title: "swift test", kind: "execute", status: "failed",
        content: [.text("error: 2 tests failed in ProjectSpacesTests\nTest case 'restoresLayout' failed")]),
      date: now.addingTimeInterval(-90 * 60))
    let plan = ChatItem(
      kind: .plan,
      plan: [
        PlanEntry(content: "Add SwiftPM cache step to workflow", status: "completed"),
        PlanEntry(content: "Verify the cache hits on a second run", status: "pending"),
        PlanEntry(content: "Remove the old cache step", status: "pending"),
      ], date: now.addingTimeInterval(-95 * 60))

    return [
      StatusThreadInput(
        info: thread("Fix login redirect loop", "claude", minutes: 6, branch: "fix/login-loop"),
        items: msgs(6, [
          (.user, "Users get stuck in a redirect loop after logging in with an expired cookie. Please fix it."),
          (.assistant, "Found it: `middleware.ts` redirects to /login even when already there. I changed it to skip the redirect for /login, and added a test.\n\nThe session store also never clears expired cookies, which is the root cause. Should I rewrite the session store to expire them, or ship just the one-line fix first?"),
        ])),
      StatusThreadInput(
        info: thread("Migrate state.json to v2", "claude", minutes: 300),
        items: msgs(300, [
          (.user, "Write a migration for the v2 state format and run it on my local state."),
          (.assistant, "I wrote scripts/migrate.py and a test. To run it on your local state I need to execute it."),
        ]), live: .needsInput, pendingPermission: "python3 scripts/migrate.py ~/state.json"),
      StatusThreadInput(
        info: thread("Speed up CI", "codex", minutes: 90, branch: "ci/cache"),
        items: [
          ChatItem(kind: .user, text: "CI takes 9 minutes. Cache the SwiftPM build and make sure it is faster.", date: now.addingTimeInterval(-100 * 60)),
          plan, failed,
          ChatItem(kind: .assistant, text: "I added the cache step, but the test run now fails with two failures in ProjectSpacesTests. I haven't looked into them yet.", date: now.addingTimeInterval(-88 * 60)),
        ]),
      StatusThreadInput(
        info: thread("Rename Foo to Bar everywhere", "claude", minutes: 200),
        items: msgs(200, [
          (.user, "Rename the Foo type to Bar across the codebase, and update the docs and README too."),
          (.assistant, "Renamed Foo to Bar in all 14 source files and the tests; everything builds. I haven't touched the docs or README yet, those still say Foo."),
        ])),
      StatusThreadInput(
        info: thread("Investigate flaky upload test", "agy", minutes: 400),
        items: msgs(400, [
          (.user, "The upload test flakes about 1 in 10 on CI. Find out why."),
          (.assistant, "I can't reproduce it locally in 200 runs. I suspect a timing issue with the CI runner, but I need the logs from a failing CI run to confirm. Once you've got one, paste the log here and I'll continue."),
        ])),
      StatusThreadInput(
        info: thread("Document the settings tabs", "claude", minutes: 60 * 26),
        items: msgs(60 * 26, [
          (.user, "Write docs for each settings tab."),
          (.assistant, "Done. docs/settings.md now covers all six tabs with screenshots, and the README links to it."),
          (.user, "Looks great, thanks!"),
          (.assistant, "Glad to help. Nothing else outstanding on this."),
        ])),
      StatusThreadInput(
        info: thread("Add dark mode toggle", "claude", minutes: 1),
        items: msgs(5, [
          (.user, "Add a dark mode toggle to the settings screen."),
          (.assistant, "Working on it: I've added the toggle view and am wiring it to the theme store now."),
        ]), live: .working),
    ]
  }
}
