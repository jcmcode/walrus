# Testing, snapshots and debug runs

```sh
swift build                                   # debug build of all products
swift run walrus-tests                        # full test suite (needs tmux on PATH)
swift run walrus-tests acp.reducer            # run suites whose name *contains* the filter
WALRUS_LIVE=1 swift run walrus-tests usage.live   # live suites (real agents / gh), skipped by default
swift run acp-smoke claude "Reply with just OK" --cwd /some/repo [--allow] [--trace] [--browser]
scripts/bundle.sh [--debug] [--install]       # build/Walrus.app (embeds walrus-mcp + Sparkle); --install copies to /Applications
```

The tests are **not** XCTest. `walrus-tests` is a plain executable (`Tests/WalrusTests`) with a small harness in `Harness.swift` (`T.expect`, `T.eq`). A new suite is a `func fooTests(_ t: T) throws` that you register with one line in `Tests/WalrusTests/main.swift`. The only project module the tests import is `WalrusCore`. Use a normal `import WalrusCore` and `package` access for the internals they exercise so the test executable also builds in release.

UI is checked with offscreen PNG snapshots rather than UI tests. `WALRUS_SNAPSHOT=/tmp/snaps swift run Walrus` renders every area in `Sources/Walrus/Debug/*Snapshots.swift` and exits; `WALRUS_SNAPSHOT_ONLY=Chat,Diff` narrows which areas render (prefix match on the enum name). A watchdog ends any snapshot or soak run after 15 minutes (`WALRUS_SNAPSHOT_TIMEOUT`, seconds), so a run hung in layout never lingers. Snapshot runs use a throwaway store. `WALRUS_SNAPSHOT_ONLY=LayoutSoak` (opt-in, never part of a full run) instead soaks a long transcript in an on-screen window at alpha 0 (`LayoutSoakSnapshots.soakWindow`: macOS still counts it visible and drives its display link, but nothing shows over the user's apps) and fails if the idle main thread stays busy; see `Debug/LayoutSoak.swift`. Other debug env vars: `WALRUS_DEMO=1` (sample transcript), `WALRUS_NO_USAGE_PROBE`, `WALRUS_NO_GITHUB_POLL`, `WALRUS_MCP_BIN` (override the walrus-mcp binary path).

## Launching without stealing focus

The user keeps working in other apps and Spaces while agents build and check Walrus. A test launch that comes to the front pulls them out of what they're doing and can switch them to another Space.

- To see UI, render snapshots. Isolated runs (`WALRUS_SNAPSHOT`, the soaks and `WALRUS_STATUS_E2E`) run as background accessory apps: they have no Dock icon or main window and never activate. `WindowGuard` makes every window of an isolated run transparent and click-through, whatever the check asks for, including the ones AppKit makes itself: a sheet, alert or popover doesn't inherit its parent's `alphaValue`, and opening a sheet moves an off-screen parent back onto the display. It also asks WindowServer throughout the run what can be seen, and any sighting fails the run (`FAIL window on screen`). `WindowGuardSnapshots` checks it with a real sheet and popover. Keep it that way. A new debug harness must be an isolated run and must not call `NSApp.activate`, `makeKeyAndOrderFront` or `NSRunningApplication.activate`. If it needs a window on screen, use `orderFrontRegardless()` or `orderBack(nil)` and keep it at `alphaValue = 0` and click-through, like the soaks (`soakWindow`). A faintly visible window is not invisible: a floating one on every Space shows over the user's apps and desktop.
- A bare `swift run Walrus` decides for itself (`LaunchActivation`). It stays in the background when a coding agent is among its parent processes: claude, codex, cursor-agent, agy, grok, gemini, an ACP adapter, or Walrus's session host. It also stays back when `WALRUS_AGENT=1`, which Walrus sets on Terminal UI agents' tmux sessions (session-scoped, never global). Otherwise it comes forward as usual, for example from a person's terminal or VS Code's debugger. `WALRUS_BACKGROUND=0` forces it forward, and any other non-empty value keeps it back. A non-snapshot launch uses the user's real state and config, so prefer snapshots.
- Bundled builds don't activate themselves at launch (user actions like reopen still do), so `open -g` holds. macOS activates a bundle before any of its code runs, so the app can't refuse a plain `open`. Instead, every agent Walrus starts, in chat or Terminal UI, gets an `open` shim that adds `-g` (`AgentShims`, in the per-user temp folder). It goes first on PATH, and for Codex, whose login shell rebuilds PATH for every command, it is also pinned through `shell_environment_policy.set.PATH`. Cursor's shell puts `/usr/bin` ahead of it, so Cursor (and any agent outside Walrus) must still write `open -g` (or `open -g -j`, hidden) itself. Everyone should: call `/usr/bin/open` only when the user wants something in front. Don't launch a second bundle while the user's Walrus is running unless they ask: it shares the bundle ID, state and session host. `scripts/bundle.sh --install` copies the app and doesn't launch it.
- Quit anything you launched when you're done.

## Soaks and headless checks

Set `WALRUS_SNAPSHOT_ONLY=NavigationSoak` with `WALRUS_SNAPSHOT` to exercise thread and project switching in a mounted workspace with 512 saved threads. It reports selection and synchronous layout times, main-thread work until the pane settles, and idle main-thread CPU. `WALRUS_NAV_KIND`, `WALRUS_NAV_ID` and `WALRUS_NAV_COPIES` narrow its transcript to find which rows are expensive to mount. In that soak, `.textSelection(.enabled)` on many small `Text`s was the largest single cost (see `DiffView.block`).

Half of that index has a worktree on disk, and the soak also reports the main-thread work for one background thread update, which is what running agents cause all day.

Two more soaks run by name: `IslandSoak` fails if the island (with several sessions running) or a busy browser's globe keeps the main thread awake, counting time it is blocked as well as time on the CPU, and `TypingSoak` reports main-thread work per keystroke in the composer and per streamed update. Compare release builds (`swift build -c release`), and interleave the old and new binaries: on a busy machine the same binary varies by 20%.

`TypingSoak` also types while 31 other sessions stream into a library of 512 threads. It checks the draft, caret, first responder and thread index, and compares eight individual thread edits with the same edits in one delivery. It then switches between two mounted composers 96 times, sending each key before layout can catch up. `Subagent` checks a delivery that adds a child and grandchild while renaming threads, including the saved index.

Logic that lives in the app target can't be reached by `walrus-tests`, so some snapshot areas also run headless checks against a real `AppModel` and print a result line. Read the output, not only the PNGs.

- `ThreadNav`: unread markers, plus keyboard navigation and the read rules (`PASS` / `FAIL` lines).
- `Composer`: runs `ComposerKeyChecks` with real key events (drafts, ⌘↑ / ⌘↓ history, ⇧Tab, inserts) and prints `composer keys: ok`. `ApprovalKeyChecks` answers approvals from a stand-in agent and prints `approval keys: ok`. `FileDropChecks` drops files and a folder on a chat and a new chat, and prints `file drop: ok`.
- `Chrome`: `FullScreenExitChecks` stages a full-screen exit that never finishes (the main window hidden, AppKit's screen-sized picture of it left behind) and prints `ok full-screen exit` once `FullScreenExitGuard` has cleaned it up. It never enters full screen.
- `Diff` with `WALRUS_DIFF_LIVE=1`: drives a real `DiffModel` (refresh, branch review, per-hunk actions) in a throwaway repo and prints `ok diff live`.
- `TerminalMode` with `WALRUS_TERMINAL_FOCUS_CHECK=1`: checks a fresh store against surviving numbered and UUID shells, clicks and types between a chat, its terminal panel and a terminal beside it, and prints `terminal focus: ok`. Hit-test with `visibleBounds`, never `visibleRect` (unclipped since macOS 14).
- `GitGraph`: `GitGraphChecks` clicks lines and presses ⌥ arrows in the branch graph, loads one branch of a throwaway repository, and prints `git graph: ok`. `WALRUS_GRAPH_LIVE=/path/to/repo` also renders that repository (read-only); look at one with many branches, because the tidy fixtures hide crowding. Those PNGs hold real commit messages, so don't share them.
- `GitHub`: `GitScreenKeyChecks` presses real keys in the issue list and the branch graph (arrows, ⌘↩, Esc) and prints `git screen keys: ok`. `GitHubIssueChecks` closes and reopens the issue editor with unsent text and prints `github issues: ok`.
- `Settings`: search offers exactly the rows each page shows, docs entries can be found, results scroll to their row, ⌘F stays in the window, and saved page names still open (`PASS` / `FAIL` lines).
- `ThreadList`: the sidebar's Threads tab, its order against ⌃Tab's, and switching project from it (`PASS` / `FAIL` lines).
- `Landing`: the branch menu, Create Pull Request sheet and checks list with sample data. It never runs git or `gh`.
- `LayoutSoak` also checks prompt jumps and find on its long transcript (`TranscriptToolsSoak`). `WALRUS_SOAK_WORKING=1` soaks it mid-turn with the "Working…" indicator and its elapsed time (`untimed` leaves the timer out).

## ACP fixtures

`Tests/Fixtures/acp/<agent>/<scenario>.jsonl` are sanitized protocol captures. Tests replay them through the reducer, and through a Python "fixture player" stand-in agent for end-to-end `ThreadSession` tests. `ACPFakeAgent.swift` is a scriptable fake agent for robustness cases (crashes, closed stdout, permissions). `scripts/acp-capture/capture.py <agent> <scenario>` records raw `{"t","dir":"in|out|err","msg"}` lines under the ignored `scripts/acp-capture/raw/` directory. Review the whole capture and copy only sanitized test data into the fixture tree.

## Targets

The package has five targets (see `Package.swift`):

- **WalrusCore**: all UI-free logic, and the only target the tests cover. Put new logic here when you can.
- **Walrus**: the SwiftUI/AppKit app. `AppModel` (`@Observable`, main actor) is the root state. It owns the `Store`, the config and the live `ThreadSession`s.
- **WalrusBrowser**: the built-in browser's WebKit engine, shared by the app and `acp-smoke`.
- **WalrusMCP** (`walrus-mcp`): a stdio MCP shim injected into agent sessions.
- **ACPSmoke** (`acp-smoke`): a headless CLI that drives one agent through `ThreadSession`, for debugging and fixture capture.

## Releases

Every push to `main` runs `.github/workflows/release.yml`: it tests, builds, signs and publishes a GitHub release, and installed copies auto-update through Sparkle. Put `[skip release]` in the commit message to push without releasing. Pushes that only touch `*.md`, `docs/**` or `.gitignore` don't release. The version is `<VERSION file>.<commits since VERSION last changed>`, and the build number is a UTC timestamp (`scripts/bundle.sh`). `scripts/release.sh [X.Y.Z] [--dry-run]` does a release by hand.
