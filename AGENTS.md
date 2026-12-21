# AGENTS.md

Guidance for coding agents working in this repository.

Walrus is a native macOS (14+, Apple silicon) SwiftUI app that runs coding agents (Claude, Codex, Antigravity/agy, Grok, Cursor, any ACP agent) side by side through the [Agent Client Protocol](https://agentclientprotocol.com). SwiftPM only: no Xcode project, and the toolchain needs only the Command Line Tools.
Each subsystem section below keeps the rules to know before touching its code and links the file under `agent-docs/` with the full mechanism; read that file before changing the subsystem.

## Git authorship and pushes

- The repository owner must be the sole author and committer on every commit you create. Before committing, check that both `git var GIT_AUTHOR_IDENT` and `git var GIT_COMMITTER_IDENT` match the owner's Git identity. If either is uncertain, leave the changes uncommitted.
- Never add `Co-authored-by` trailers or credit an agent, bot, or collaborator in a commit.
- Never push as a collaborator, agent, or bot. For a requested push, verify that the credentials used by the push remote belong to the owner. If you cannot verify them, leave the push to the owner.

## Conventions

- Every target compiles in Swift 5 language mode (`.swiftLanguageMode(.v5)`) with tools-version 6.2.
- Code style is 2-space indentation with `///` doc comments that explain *why*. Keep that style.
- Never commit personal data, credentials, private paths or real account and session IDs. Review new files and the staged diff, use synthetic examples in fixtures, demos, docs and snapshots, and keep raw captures and runtime state in ignored locations.
- Keep local agent instructions, session artifacts and dotfiles ignored. For a new public guide, asset or sanitized fixture, add its exact path to `.gitignore` after reviewing its contents. Never force-add an ignored file.
- Chat prose is selectable across paragraphs, headings, lists and quotes because each run of them renders in one read-only `NSTextView` (`Views/Chat/SelectableProse.swift`, opted into with `MarkdownView(selectableProse: true)`); SwiftUI's `.textSelection` stops every drag at the edge of a `Text`. Its height comes only from `sizeThatFits` (cached per width), it rebuilds only when its blocks, theme, size or file links change, and a streamed token replaces just the last paragraph. `WALRUS_SNAPSHOT_ONLY=Chat` checks copy output, idle passes (no rebuilds or measuring), streaming (selections kept) and focus going back to the composer.
- Don't put variable-height rows (markdown, expandable cards, anything that changes size after it appears) in a `LazyVStack`/`LazyVGrid` unless there are too many for an eager stack. That shape caused every "100% CPU" hang so far (sidebar, subagent drawer, transcript): the lazy stack flips a row's phase at the viewport edge on every pass and never settles, even with its window hidden. Use a `VStack` (or `AdaptiveGrid` for cards). The transcript, which can hold hundreds of rows, loads fixed groups lazily and lays out the messages within each group eagerly, keeping each message in place as output arrives (`TranscriptLayout`). Fixed-height rows (file lists, diff lines, the palette) are fine lazy. `MainThreadWatchdog` logs `walrus: main thread busy` and rebuilds the transcript history if one slips through.
- Don't drive an indicator that stays up for a whole turn with a SwiftUI `repeatForever` animation. It re-evaluates the hosting view on every display frame: the "Working…" shimmer cost 12 to 19% of the main thread for every turn, even scrolled out of sight. Use a Core Animation layer, which runs in the render server (`Shimmer`), and for a ticking label an AppKit view that sets a text layer on a timer (`TurnElapsedLabel`; a `TimelineView` would re-lay out the transcript every tick). Check with `WALRUS_SOAK_WORKING=1` in the layout soak.

## Commands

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

### Don't steal the user's focus

The user keeps working in other apps and Spaces while agents build and check Walrus. A test launch that comes to the front pulls them out of what they're doing and can switch them to another Space.

- To see UI, render snapshots (above). Isolated runs (`WALRUS_SNAPSHOT`, the soaks and `WALRUS_STATUS_E2E`) run as background accessory apps: they have no Dock icon or main window and never activate. Keep it that way. A new debug harness must be an isolated run and must not call `NSApp.activate`, `makeKeyAndOrderFront` or `NSRunningApplication.activate`. If it needs a window on screen, use `orderFrontRegardless()` or `orderBack(nil)` and keep it at `alphaValue = 0` and click-through, like the soaks (`soakWindow`). A faintly visible window is not invisible: a floating one on every Space shows over the user's apps and desktop.
- A bare `swift run Walrus` decides for itself (`LaunchActivation`). It stays in the background when a coding agent is among its parent processes: claude, codex, cursor-agent, agy, grok, gemini, an ACP adapter, or Walrus's session host. It also stays back when `WALRUS_AGENT=1`, which Walrus sets on Terminal UI agents' tmux sessions (session-scoped, never global). Otherwise it comes forward as usual, for example from a person's terminal or VS Code's debugger. `WALRUS_BACKGROUND=0` forces it forward, and any other non-empty value keeps it back. A non-snapshot launch uses the user's real state and config, so prefer snapshots.
- Bundled builds don't activate themselves at launch (user actions like reopen still do), so `open -g` holds. macOS activates a bundle before any of its code runs, so the app can't refuse a plain `open`. Instead, every agent Walrus starts, in chat or Terminal UI, gets an `open` shim that adds `-g` (`AgentShims`, in the per-user temp folder). It goes first on PATH, and for Codex, whose login shell rebuilds PATH for every command, it is also pinned through `shell_environment_policy.set.PATH`. Cursor's shell puts `/usr/bin` ahead of it, so Cursor (and any agent outside Walrus) must still write `open -g` (or `open -g -j`, hidden) itself. Everyone should: call `/usr/bin/open` only when the user wants something in front. Don't launch a second bundle while the user's Walrus is running unless they ask: it shares the bundle ID, state and session host. `scripts/bundle.sh --install` copies the app and doesn't launch it.
- Quit anything you launched when you're done.

Set `WALRUS_SNAPSHOT_ONLY=NavigationSoak` with `WALRUS_SNAPSHOT` to exercise thread and project switching in a mounted workspace with 512 saved threads. It reports selection and synchronous layout times, main-thread work until the pane settles, and idle main-thread CPU. `WALRUS_NAV_KIND`, `WALRUS_NAV_ID` and `WALRUS_NAV_COPIES` narrow its transcript to find which rows are expensive to mount. In that soak, `.textSelection(.enabled)` on many small `Text`s was the largest single cost (see `DiffView.block`).

Logic that lives in the app target can't be reached by `walrus-tests`, so some snapshot areas also run headless checks against a real `AppModel` and print a result line. Read the output, not only the PNGs.

- `ThreadNav`: unread markers, plus keyboard navigation and the read rules (`PASS` / `FAIL` lines).
- `Composer`: runs `ComposerKeyChecks` with real key events (drafts, ⌘↑ / ⌘↓ history, ⇧Tab, inserts) and prints `composer keys: ok`.
- `Chrome`: `FullScreenExitChecks` stages a full-screen exit that never finishes (the main window hidden, AppKit's screen-sized picture of it left behind) and prints `ok full-screen exit` once `FullScreenExitGuard` has cleaned it up. It never enters full screen.
- `Diff` with `WALRUS_DIFF_LIVE=1`: drives a real `DiffModel` (refresh, branch review, per-hunk actions) in a throwaway repo and prints `ok diff live`.
- `TerminalMode` with `WALRUS_TERMINAL_FOCUS_CHECK=1`: clicks and types between a chat, its drawer and a terminal beside it, and prints `terminal focus: ok`. Hit-test with `visibleBounds`, never `visibleRect` (unclipped since macOS 14).
- `Landing`: the branch menu, Create Pull Request sheet and checks list with sample data. It never runs git or `gh`.
- `LayoutSoak` also checks prompt jumps and find on its long transcript (`TranscriptToolsSoak`). `WALRUS_SOAK_WORKING=1` soaks it mid-turn with the "Working…" indicator and its elapsed time (`untimed` leaves the timer out).

## Release pipeline (be careful with `main`)

Every push to `main` runs `.github/workflows/release.yml`: it tests, builds, signs and publishes a GitHub release, and installed copies auto-update through Sparkle. Put `[skip release]` in the commit message to push without releasing. Pushes that only touch `*.md`, `docs/**` or `.gitignore` don't release. The version is `<VERSION file>.<commits since VERSION last changed>`, and the build number is a UTC timestamp (`scripts/bundle.sh`). `scripts/release.sh [X.Y.Z] [--dry-run]` does a release by hand.

## Architecture

The package has five targets (see `Package.swift`):

- **WalrusCore**: all UI-free logic, and the only target the tests cover. Put new logic here when you can.
- **Walrus**: the SwiftUI/AppKit app. `AppModel` (`@Observable`, main actor) is the root state. It owns the `Store`, the config and the live `ThreadSession`s.
- **WalrusBrowser**: the built-in browser's WebKit engine (see Built-in browser below), shared by the app and `acp-smoke`.
- **WalrusMCP** (`walrus-mcp`): a stdio MCP shim injected into agent sessions (see Subagents below).
- **ACPSmoke** (`acp-smoke`): a headless CLI that drives one agent through `ThreadSession`, for debugging and fixture capture.

### Chat pipeline

`AgentSpec` (config) → `ACPAgent` (spawns the adapter process, JSON-RPC over stdio via `RPCConnection`, serves the client side of `fs/*` through `ClientFS`) → `ThreadSession` (one per thread: connect/load/resume, prompt queue, permission prompts, mode/model/settings, cancel, crash handling) → `TranscriptReducer` (a value type that folds `session/update` notifications into `[ChatItem]`, with streaming merge and subagent folding) → `TranscriptRow`s, which are identity-stable so a streaming edit invalidates only its own row.

- Claude and Codex run through npm ACP adapters (`claude-agent-acp`, `codex-acp`). `AdapterInstaller` installs them on demand into `~/Library/Application Support/walrus/adapters`, which agent commands reference as `$ADAPTERS`. agy, Grok and Cursor speak ACP natively (`agy acp`, `grok agent --no-leader stdio`, `cursor-agent acp`).
- Agents differ in how they shape modes, models and config options, so those are kept as raw JSON (`ACPSessionSetup`) and normalized in `SessionOptions`.

Bundled builds run the live `ThreadSession`s and subagent bridge in `walrus-mcp --session-host`, and the GUI mirrors rows and sends controls over a private socket. An update, a plain Quit or the window dying hands the host to the next launch, which reattaches through the recovery record in `session-updates/`; while a turn, queued prompt or subagent call is in flight the host keeps its agents running for `SessionHost.defaultGrace`. Unbundled builds, snapshots and ACP smoke tests use direct sessions.

The host and the window can be different builds for a while, so every field added to a host message is optional, and a new `SessionAction` case is only sent to a host that lists the matching `SessionHostFeature` (`Session/PromptReturn.swift`): an older host can't decode an unknown case and fails the action. Without the feature, hide the control or keep the old behaviour. `swift run walrus-tests sessions.` covers both directions.

Prompts the agent never received go back to the composer instead of being lost: every path (Stop or a crash with follow-ups queued, editing a queued row, a switch to Terminal UI, shutdown, quit) ends in `ThreadSession.onPromptsReturned` → `AppModel.restoreDraft`. Across the host socket each return needs a receipt (`SessionHostFeature.returnReceipts`, `DraftStore.takeReturns`, `DraftStore.confirmReturns`), and a receipt is confirmed only after the transcript without their bubbles was written (`Store.transcriptSaved`), so a crash at any point leaves a repeat that is skipped, never a lost or doubled prompt. A hosted send the host never got also comes back and is never resent automatically. Lifecycle checks ask `hasPendingPrompts`, not the queue alone. Read [agent-docs/session-host.md](agent-docs/session-host.md) before changing the host protocol, quit and grace handling, or prompt returns.

### Composer

- Drafts are `AppModel.drafts`, saved by `DraftStore` to `drafts.json` beside `state.json`, its own file because a draft changes on every keystroke. It also holds each thread's attachment tray and outstanding return receipts. A draft or tray holding returned prompts is the only copy of them: it is kept whole while its receipt is outstanding, and every write fits the loader's limits (`DraftStore.maxFileBytes`). Submit sends text and tray from one draft revision (`ComposerEditorSync`).
- Anything that adds text from outside the composer (file mentions, Reuse, diff comments, terminal output, console errors, CI failures) calls `AppModel.insertIntoComposer`, which writes `drafts` rather than a mounted view so it reaches an off-screen composer; `ComposerInsertion.merged` is the only place that picks the separator. Don't append to a draft or a text view directly. These actions insert and never send. A browser screenshot goes to the attachment tray (`AppModel.attach`).
- `ComposerView.handleKey` matches modifiers exactly. ⇧Tab steps the permission mode through `ModeCycle`, which never lands on a full-access mode. ⌥⌘⏎ is the only key that answers with `allow_always`; ⌘⏎ is left alone because the diff panel uses it for Commit.
- `TranscriptCommands` is a registry of mounted transcripts, not model state, so opening find or jumping to a prompt invalidates nothing that observes `AppModel`.

Read [agent-docs/composer.md](agent-docs/composer.md) before changing drafts, insertion, composer keys or find.

### Navigation, unread state and notifications

- A focused libghostty terminal claims every chord its config binds before the menu sees it. Add a new shortcut's chord to `TerminalThemeConfig.appShortcutUnbinds` if Ghostty binds it by default. `WALRUS_SNAPSHOT_ONLY=ThreadNav` fails if an app chord is still bound or two menu items share a key.
- Panes have exactly two commands, both on `AppModel`: `cyclePane` (⌥⌘→ / ⌥⌘←) and `performCloseCommand` (⌘W). There is no directional focus and no second close command.
- `AppModel.canNavigate` (`NavigationGate` in `ThreadNavigation.swift`) is the one eligibility rule for ⌃Tab, ⌃⇧Tab and ⇧⌘J: menu items, key monitor and palette, so a key can't act where its menu item is disabled. Don't add a second check beside it.
- `AppModel.watchedSessions` is the single answer to "is the user looking at this". `threadBecameVisible` is the only place a session is marked read and its banners cleared: call it from a new way of showing a thread; don't call `markThreadRead` yourself.
- A banner button never approves more than the banner shows. Allow Once / Deny appear only for an execute whose full command fits on one line, with exactly one allow-once and one reject-once option whose ids are non-empty and unique, on a session with unique prompt ids (`AppModel.sessionSupportsBannerAnswers`), and they answer through `BannerTickets`, never the prompt id alone.
- Mutes and raised usage alerts are in `notification-state.json` (`NotificationState`), not on `ThreadInfo`, because threads round-trip through the session host and an older host would drop the field. Change it only through `NotificationStateStore` (a locked read-modify-write), since another Walrus process may write it too.

Read [agent-docs/navigation-notifications.md](agent-docs/navigation-notifications.md) before changing shortcuts, pane focus, read state or banners.

### Diff panel and landing

These paths write to the user's repository, so each one reads the state again and refuses rather than guesses.

- Per-hunk stage / unstage / discard (`Git.applyHunk`) treats the diff on screen only as a pointer: it reads the file's diff again with its shape pinned (`Git.patchShapeFlags`) and applies only when exactly one hunk matches byte for byte. Discard then splices only that hunk's lines in the working file in place (`Git.reversedHunk`), never `git apply`. New, deleted, renamed, binary and non-UTF-8 diffs get no per-hunk actions. Patch-shaped git calls use `Shell.gitEnvironment`, which drops `GIT_DIFF_OPTS`, `GIT_EXTERNAL_DIFF` and the like.
- The Branch view starts from `Git.branchBase`. New threads record their start commit (`Git.addWorktreeRecordingStart`) so a commit landing in between can't show up as the thread's own work.
- "Merge Branch into Base…" (`Git.mergeIntoBase`) never switches a branch and never pushes. It is bound to the two commits the user confirmed, works the result out with `git merge-tree --write-tree` before the main checkout is touched, publishes it only by moving the base from the confirmed commit (`git update-ref` with the old value), and holds a `flock` on `walrus-merge.lock`.
- Create Pull Request (`GitHub.createPullRequest`) asks again which repository it targets and what the remote branch holds (`Git.remoteBranchTip`), returning `.changed` if either differs from what the sheet showed. It checks everything that can fail without writing, then pushes one commit to one branch at the validated URL with an explicit refspec (`Git.pushForPullRequest`; a bare `git push` can publish other branches) and runs `gh pr create` with `--repo`, `--base` and `--head` all given (a fork's goes through `gh api` with the head repository named, after checking it is in the base's fork network). Its network calls never prompt (`Git.remote`).
- PR checks are fetched only when the popover opens, never by the poll. The commit message button uses only the thread's own built-in agent (`CommitMessageAI.generator`): the diff is never handed to another provider.

Read [agent-docs/diff-landing.md](agent-docs/diff-landing.md) before changing any of these.

### Agent handoffs

Thread → Hand Off to Agent, a sidebar thread's context menu and the command palette open the same sheet. `HandoffBrief` builds the summarizer input; the disposable read-only summarizer `ThreadSession` lives in the GUI process, outside the thread index, and the edited brief starts an ordinary thread through `AppModel.startThread`. Threads sharing a Walrus-managed worktree keep its root alive until the last one is deleted or it is removed; a shared external checkout stays under its owner's control. Switch Agent (unified chats only, [agent-docs/unified-chat.md](agent-docs/unified-chat.md)) keeps the thread; the next prompt carries an `AgentHandoff`. Run `swift run walrus-tests agent-switch` and `handoff`, and read [agent-docs/handoffs.md](agent-docs/handoffs.md).

### ACP fixtures

`Tests/Fixtures/acp/<agent>/<scenario>.jsonl` are sanitized protocol captures. Tests replay them through the reducer, and through a Python "fixture player" stand-in agent for end-to-end `ThreadSession` tests. `ACPFakeAgent.swift` is a scriptable fake agent for robustness cases (crashes, closed stdout, permissions). `scripts/acp-capture/capture.py <agent> <scenario>` records raw `{"t","dir":"in|out|err","msg"}` lines under the ignored `scripts/acp-capture/raw/` directory. Review the whole capture and copy only sanitized test data into the fixture tree.

### Terminals and Terminal UI mode

- All tmux use goes through `Tmux` on a private socket named `walrus`, never the user's own server. Another tool may start that server with its own globals, so options are pinned per session rather than relying on `-f`.
- Embedded terminals use libghostty (the `GhosttyTerminal` module, hosted by `TerminalPane`) attached to tmux sessions, so they survive app restarts.
- A chat has two kinds of terminal: the drawer under it (⌘J, tabs in `TerminalTabStore`, sessions named by `AppModel.terminalSessionName`) and terminals beside it (⌘T, companion panes in `ScratchStore`, sessions named by `ScratchWindows.sessionName`). "Insert terminal output" (the drawer's tab bar, a chat terminal's bar, the palette) picks between them in `AppModel.terminalOutputSource`: the terminal in focus, then the open drawer, then a terminal on screen beside the chat. Deleting a thread stops its setup run and then all of these before its worktree is removed (`deleteThreads`).
- "Terminal UI" mode (`Sources/Walrus/Terminal/AgentTUI.swift`) runs the agent's own TUI (`claude --resume <id>`, `codex resume <id>`, …) in tmux, on the same conversation. Its state is `ThreadSession.handedOff`, persisted as `ThreadInfo.terminalHandoff`. While it is on, the ACP agent stays stopped. Switching back to Chat stops the TUI and reloads the session over ACP.

### New-worktree setup

A project can copy files from its main checkout and run a command in each worktree Walrus creates (`Project.worktreeSetup`). It is kept only in the user's state, never read from the repository, so a clone can't run code or pull files out of the main checkout. Only a checkout Walrus just made and the thread claimed with its creation's single-use token (`FreshWorktrees.claim`, `AppModel.runWorktreeSetup`, `SubagentCoordinator` for subagents) gets setup; reused checkouts are skipped. `WorktreeSetup.apply` never overwrites and never reads or writes outside the two trees. The command runs in a tmux window of its own behind the thread's ⌘J drawer, and nothing is typed into a shell the user opened; `WorktreeSetupRuns` stops it before a deleted thread's terminal is cleaned up. A pull request that may come from a fork (`GitHubItem.mayBeFromFork`) gets no setup, nor does anything cut from its thread (`WorktreeSetup.withheld`). Run `swift run walrus-tests worktree-setup`, and read [agent-docs/worktree-setup.md](agent-docs/worktree-setup.md) before changing setup.

### Removing and recreating worktrees

A thread owns its transcript and branch; its worktree can be removed and recreated ("Remove Worktree…", archiving, `finish_agent_worktree remove`; `Git.removeWorktreeKeepingThreads`, `Git.recreateWorktree`). `AppModel.missingWorktrees` is read from disk, never stored. Read [agent-docs/worktrees.md](agent-docs/worktrees.md) before changing archive, delete or removal.

### Cross-agent subagents

Agents spawn other agents through `walrus-mcp`, which connects to `SubagentBridgeServer` (a Unix socket). The bridge authenticates each caller with a per-thread HMAC token (`WALRUS_BRIDGE_TOKEN`) and hands the call to `SubagentCoordinator`. Each subagent is a full persistent `ThreadSession` and can nest up to `config.subagentMaxDepth`. Every session starts in the agent's own auto mode; user sessions offer every mode, subagents only auto or full access (`ThreadSession.offeredModes`). `SubagentSkill` stages the skill and MCP instructions per thread and never modifies the user's global `~/.claude`, `~/.codex` or `~/.gemini` configs. Read [agent-docs/subagents.md](agent-docs/subagents.md) for tokens, the agent catalog and modes.

### Built-in browser

Every agent session, subagents included, gets `browser_*` tools on the same `walrus` MCP server, backed by a native WKWebView rather than Playwright (rationale at the top of `WalrusCore/Browser/BrowserProtocol.swift`). Argument parsing, `BrowserURLPolicy` and the reply format are in `WalrusCore/Browser/` and tested; `WalrusBrowser` has one `BrowserPage` per thread and `BrowserManager` is the driver.

- By default only local addresses open, and every navigation, frames included, is checked, not just the URLs agents pass. `browserAllowExternal` lifts the rule. The bundle's ATS keys let web content load plain http, so this policy is what restricts it.
- Browser-only tokens exist, so the coordinator refuses subagent tools at dispatch, not only in `tools/list`. Ramble planners are refused.
- In bundled builds the bridge is in the session host but the pages must be in the GUI; `BrowserRelay` carries requests between them.
- A user who takes over a pane refuses the agent's actions until they hand it back. Action highlights are pane overlays so WebKit screenshots stay clean.

Read [agent-docs/browser.md](agent-docs/browser.md) before changing the tools, panes, URL policy or pointer events.

### Rambles

A Ramble (⇧⌘B) is free-form input that a hidden planner session turns into agent sessions for the user to approve (`Ramble`, `RambleTask`, `RamblePlanner`, `RambleScheduler` in `WalrusCore/Ramble/`; the app side in `Sources/Walrus/Ramble/`). The planner is a hidden (`isRamblePlanner`, `ThreadInfo.isHidden`) read-only thread in `Paths.rambleDir`, not the project; it gets no walrus MCP and the bridge refuses it. It ends every reply with a fenced `walrus-plan` JSON block. Tasks never wait on each other: ordered work is one task with a **Steps** section. Approved tasks start at once in new worktrees in auto mode, and the ramble deletes itself once every task has started. Read [agent-docs/rambles.md](agent-docs/rambles.md) before changing the planner or launch; debug it with `acp-smoke --ramble` against a throwaway copy of a repo.

### Status

Status (`StatusFeature.name` is the one place to rename it) is an exploratory per-project report of what is left to do. It reuses the Ramble planner's hidden read-only session pattern (`ThreadInfo.isStatusAgent`, `answerPlannerPermission`, no walrus MCP, refused by the bridge), runs in `Paths.statusDir` and deletes its own session when it finishes. It is always a direct in-process `ThreadSession`, never created through the session host, whose older versions would ignore `isStatusAgent` and run it without the read-only rules.

- It only reads. `StatusDigest` builds a bounded digest from cached transcripts and the state of sessions that already exist; it never creates, resumes, prompts or cancels another thread's session.
- `StatusParser` never fails, and a list with nothing readable is shown as plain text, never as "Nothing outstanding". Only a valid `{"items": []}` is an all-clear.
- Settings › Status is the whole control surface and every field decodes tolerantly. Pickers read `AppModel.statusOffers`, never the synchronous host RPC.
- Nothing starts while `statusUpdatePending`, so a run never outlasts the installer's wait. If the configured model or effort can't be applied exactly, the run fails naming the setting rather than running on the provider default. Not the `haiku` alias, which Claude Code runs as Sonnet in plan mode (`StatusAgentCheck.readOnlySubstitutes`); agy can't run Status.
- Quit and the orphan sweep only ever remove genuine Status helpers.
- Isolated runs (`Snapshots.isIsolatedRun`: snapshots, soaks, `WALRUS_STATUS_E2E`) skip all startup maintenance, use an ephemeral bridge key, never save config and never install adapters. Use that one predicate for any new startup side effect.

Read [agent-docs/status.md](agent-docs/status.md) before changing Status; it also covers the headless `acp-smoke --status` and `WALRUS_STATUS_E2E` runs.

### State and layout

- `Store`: `~/Library/Application Support/walrus/state.json` holds projects, the thread index and layouts; `threads/<id>.json` caches each transcript for instant display on reopen. `drafts.json`, `notification-state.json` and the host's `session-returns.json` sit beside it.
- User config is `~/.config/walrus/config.json` (`WalrusConfig` / `AgentSpec`, with `Paths` for locations). Pickers, subagents and usage only offer agents that are on *and* installed (`WalrusConfig.availableAgents`).
- `ProjectSpaces` keeps one `WorkspaceLayout` (a split tree of panes) per project. Invariant: a project's layout only holds that project's threads, plus its non-thread panes such as terminals and notes. Background projects keep running.
- Companion panes (a ⌘T terminal, an agent's browser) belong to a chat (`WorkspaceLayout.owners`) and go with it into `stash` when it leaves the screen. Run `swift run walrus-tests workspace`.
- New `Project` fields decode tolerantly. Removing a project forgets its records and never touches a checkout (`ProjectRemovalSummary`).
- Old state formats must keep loading. The legacy single `workspace` layout is still written for older builds and is migrated from when `workspaces` is missing (see `Tests/Fixtures/state/legacy-workspace.json`).

Read [agent-docs/state-layout.md](agent-docs/state-layout.md) before changing persisted state, workspace layouts or pane ownership.

### Other subsystems in WalrusCore

`Git/` (status/diff parsing and stage/unstage/discard, driven by the diff panel), `GitHub/` (feed and PR/CI badges via the `gh` CLI), `Usage/` (Claude, agy and Cursor limits probed from each CLI's own `/usage` screen in hidden tmux, Codex limits read from its local session logs), `Notifications/`, `Files/` (file index, tree, syntax, content search, external editor).

- `FileContentSearch` runs `git grep`. It falls back to plain `grep` only when the folder is known not to be in a repository: plain grep knows no `.gitignore` and would list matches from `.env`, so any `.git` entry in the folder or above it rules the fallback out (`isRepository`). Each search is `posix_spawn`ed in its own process group (`POSIX_SPAWN_SETPGROUP`) and its leader is reaped only after the last signal to the group, so cancelling it or hitting the deadline ends the whole tree; the repository probe shares that cancellation and deadline.
- `ExternalEditor` (`config.externalEditor`) splits a command template into arguments before the path is filled in and runs it without a shell, so a file name can't add an argument. A template it can't read is `.invalid` and runs nothing. With no editor, `defaultOpen` decides: runnable text opens in the plain-text editor, and anything that would start by being opened is refused. The file is judged as what it resolves to (a link named `Guide.txt` that points at an app is an app), so open `resolved(path)`, not the link.
