# AGENTS.md

Guidance for coding agents working in this repository.

Walrus is a native macOS (14+, Apple silicon) SwiftUI app that runs coding agents (Claude, Codex, Antigravity/agy, Grok, Cursor, any ACP agent) side by side through the [Agent Client Protocol](https://agentclientprotocol.com). SwiftPM only: no Xcode project, and the toolchain needs only the Command Line Tools.

## Git authorship and pushes

- The repository owner must be the sole author and committer on every commit you create. Before committing, check that both `git var GIT_AUTHOR_IDENT` and `git var GIT_COMMITTER_IDENT` match the owner's Git identity. If either is uncertain, leave the changes uncommitted.
- Never add `Co-authored-by` trailers or credit an agent, bot, or collaborator in a commit.
- Never push as a collaborator, agent, or bot. For a requested push, verify that the credentials used by the push remote belong to the owner. If you cannot verify them, leave the push to the owner.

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

UI is checked with offscreen PNG snapshots rather than UI tests. `WALRUS_SNAPSHOT=/tmp/snaps swift run Walrus` renders every area in `Sources/Walrus/Debug/*Snapshots.swift` and exits; `WALRUS_SNAPSHOT_ONLY=Chat,Diff` narrows which areas render (prefix match on the enum name). Snapshot runs use a throwaway store. `WALRUS_SNAPSHOT_ONLY=LayoutSoak` (opt-in, never part of a full run) instead soaks a long transcript in a nearly invisible on-screen window and fails if the idle main thread stays busy; see `Debug/LayoutSoak.swift`. Other debug env vars: `WALRUS_DEMO=1` (sample transcript), `WALRUS_NO_USAGE_PROBE`, `WALRUS_NO_GITHUB_POLL`, `WALRUS_MCP_BIN` (override the walrus-mcp binary path).

### Don't steal the user's focus

The user keeps working in other apps and Spaces while agents build and check Walrus. A test launch that comes to the front pulls them out of what they're doing and can switch them to another Space.

- To see UI, render snapshots (above). Isolated runs (`WALRUS_SNAPSHOT`, the soaks and `WALRUS_STATUS_E2E`) run as background accessory apps: they have no Dock icon or main window and never activate. Keep it that way. A new debug harness must be an isolated run and must not call `NSApp.activate`, `makeKeyAndOrderFront` or `NSRunningApplication.activate`. If it needs a window on screen, use `orderFrontRegardless()` or `orderBack(nil)`, like the soaks.
- A bare `swift run Walrus` decides for itself (`LaunchActivation`). It walks its parent processes and stays in the background when a coding agent (claude, codex, cursor-agent, agy, grok, gemini, an ACP adapter or Walrus's session host) is among them. Otherwise it comes forward as usual, for example from a person's terminal or VS Code's debugger. `WALRUS_BACKGROUND=0` forces it forward, and any other non-empty value keeps it back. A non-snapshot launch uses the user's real state and config, so prefer snapshots.
- Bundled builds don't activate themselves at launch (user actions like reopen still do), so `open -g` holds. macOS activates a bundle before any of its code runs, so the app can't refuse a plain `open`. Instead, Walrus puts an `open` shim first on the PATH of the ACP agents it starts (`AgentShims`, in the per-user temp folder); it adds `-g` to every `open`. Call `/usr/bin/open` only if the user wants something in front. Terminal UI agents and other tools don't get the shim, so still write `open -g` (or `open -g -j`, hidden) yourself. Don't launch a second bundle while the user's Walrus is running unless they ask: it shares the bundle ID, state and session host. `scripts/bundle.sh --install` copies the app and doesn't launch it.
- Quit anything you launched when you're done.

Set `WALRUS_SNAPSHOT_ONLY=NavigationSoak` with `WALRUS_SNAPSHOT` to exercise thread and project switching in a mounted workspace with 512 saved threads. It reports selection and synchronous layout times, main-thread work until the pane settles, and idle main-thread CPU. `WALRUS_NAV_KIND`, `WALRUS_NAV_ID` and `WALRUS_NAV_COPIES` narrow its transcript to find which rows are expensive to mount. In that soak, `.textSelection(.enabled)` on many small `Text`s was the largest single cost (see `DiffView.block`).

Logic that lives in the app target can't be reached by `walrus-tests`, so some snapshot areas also run headless checks against a real `AppModel` and print a result line. Read the output, not only the PNGs.

- `ThreadNav`: unread markers, plus keyboard navigation and the read rules (`PASS` / `FAIL` lines).
- `Composer`: runs `ComposerKeyChecks` with real key events (drafts, ⌘↑ / ⌘↓ history, ⇧Tab, inserts) and prints `composer keys: ok`.
- `Diff` with `WALRUS_DIFF_LIVE=1`: drives a real `DiffModel` (refresh, branch review, per-hunk actions) in a throwaway repo and prints `ok diff live`.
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

Bundled builds run the live `ThreadSession`s and subagent bridge in `walrus-mcp --session-host`. The GUI mirrors rows and sends controls over a private socket. An update hands the connection to the relaunched GUI. So does a plain Quit, and so does the window dying (crash, force quit): if any turn, queued prompt or subagent call is in flight, the host keeps the agents running for `SessionHost.defaultGrace` (10 minutes) and the next launch reattaches through the recovery record in `session-updates/`, which is kept on disk while a window owns the host. With nothing in flight, or if no window returns in time, the host stops its agents. Quit's "Stop Agents and Quit" stops them at once, as does a host from an older build (which has no time limit). Unbundled builds, snapshots and ACP smoke tests use direct sessions.

The host and the window can be different builds for a while (an update replaces the window first), so every field added to a host message is optional, and a new `SessionAction` case is only sent to a host that lists the matching `SessionHostFeature` (`Session/PromptReturn.swift`): an older host can't decode an unknown case and fails the action. The host lists its features in the attach reply and the window lists its own in the attach request; a side that predates the list supports none, and the control that needs it is hidden (queued-row edit/remove, Retry) or the old behaviour kept (a stopped queue is dropped with its bubbles left in place for a window that can't take prompts back). `swift run walrus-tests sessions.` covers both directions.

Prompts the agent never received go back to the composer instead of being lost: Stop or a crash with follow-ups queued, "edit" on a queued row, a switch to Terminal UI, shutdown and quit all end in `ThreadSession.onPromptsReturned` → `AppModel.restoreDraft`. Across the host socket that needs a receipt (`SessionHostFeature.returnReceipts`): the host keeps a return, and sends it again on the next attach, until the window answers `host/returned`, and `host/quit` carries the last ones in its reply. The window therefore applies each `ReturnedPrompt.id` at most once, and `DraftStore.takeReturns` writes the merged draft and the receipt ids in one file before the host is told, so a crash leaves neither or both, never a lost or doubled prompt. Subagents and hidden helpers never return prompts, and subagents get no queue editing or Retry.

### Composer

- Drafts are `AppModel.drafts`, saved by `DraftStore` to `drafts.json` beside `state.json` (`Paths.draftsFile`). It is its own file because a draft changes on every keystroke and the thread index should not be rewritten that often. Only text is kept; attachments have their own lifetime. `load(keeping:)` takes nil when the thread index could not be read, so an unreadable index never prunes every draft.
- Anything that adds text from outside the composer (file mentions, Reuse on a prompt, diff comments, terminal output, console errors, CI failures) calls `AppModel.insertIntoComposer`. It writes `drafts`, not a mounted view, so it reaches a thread whose composer is off screen, and `ComposerInsertion.merged` is the only place that picks the separator. Don't append to a draft or a text view directly. `ComposerSnippet` formats and caps the blocks. These actions insert and never send. A browser screenshot goes to the attachment tray (`AppModel.attach`) instead.
- `ComposerView.handleKey` matches modifiers exactly. ⇧Tab steps the permission mode through `ModeCycle`, which never lands on a full-access mode. ⌥⌘⏎ is the only key that answers with `allow_always`; plain ⏎ takes the first allow option, and ⌘⏎ is left alone because the diff panel uses it for Commit. ⌘↑ / ⌘↓ history is `PromptHistory`, fed from memory only (`AppModel.recallablePrompts`).
- `TranscriptCommands` is a registry of mounted transcripts, not model state, so opening the find bar or jumping to a prompt invalidates nothing that observes `AppModel`. ⇧⌘G belongs to GitHub Issues & PRs and steps the find back only while a find bar is open.

### Navigation, unread state and notifications

- A local key monitor (`NavigationKeys`, `AppModel+Navigation.swift`) handles ⌃Tab, ⌃⇧Tab, ⌥⌘arrows, ⇧⌘W and ⇧⌘J before the responder chain. The menu items carry the same keys, but a focused libghostty terminal claims every chord its config binds, and a web page can swallow keys too. A new shortcut that must work with a terminal focused goes there.
- `AppModel.canNavigate` (`NavigationGate` in `ThreadNavigation.swift`) is the one eligibility rule for the monitor, the menu items and the palette entries, so a key can't act where its menu item is disabled. Don't add a second check beside it.
- ⌃Tab and ⌘1–9 both read `AppModel.navigationThreads`, the sidebar's order. ⇧⌘J ranks by `ThreadNavigation.Attention`: permission prompts (a blocked subagent counts for its owner), then errors, then unread.
- `AppModel.watchedThread` is the single answer to "is the user looking at this thread", and `threadBecameVisible` is the only place a thread is marked read and its banners cleared. Call it from a new way of showing a thread; don't call `markThreadRead` yourself.
- A banner's Allow Once / Deny buttons appear only when `NotificationText.permission` could show the whole request on one line (`complete`) and the prompt has exactly one allow-once and one reject-once option (`BannerPayload.quickAnswers`). The buttons answer through `BannerTickets`, never the prompt id: that id is the adapter's JSON-RPC request id and can repeat after a reconnect, so a stale banner could approve a different command. Tickets live in memory, one per session.
- Mutes and the usage alerts already raised are in `notification-state.json` beside `state.json` (`NotificationState`, `NotificationPrefs`). Mutes are not on `ThreadInfo` because threads round-trip through the session host and an older host would drop the field. The feed keeps one unread entry per thread and kind only for a session's own events (`AppNotification.threadEvent`); everything else matches on title and body.

### Diff panel and landing

- Per-hunk stage / unstage / discard (`Git.applyHunk`, `GitHunkPatch.swift`) treats the diff on screen only as a pointer. It reads the file's diff again with its shape pinned against the user's Git config (`hunkSourceDiff`) and applies only when exactly one hunk matches byte for byte. New, deleted, renamed and binary files, and output that isn't valid UTF-8, get no per-hunk actions.
- The Branch view starts from `Git.branchBase`: `ThreadInfo.worktreeBaseSHA` while it is still an ancestor of HEAD, else the merge-base with the base branch. New Thread, Ramble and handoff worktrees record it when they create the branch.
- "Merge Branch into Base…" (`AppModel.mergeThreadBranch` → `Git.mergeIntoBase`) never switches a branch and never pushes. The main checkout must already be on the base, clean and not mid-operation. It merges the commit the user confirmed (`MergePlan.tip`); if the branch moved, the confirmation is shown again. It refuses when untracked or ignored files are in the way, aborts only a merge it started, and takes a `flock` on `walrus-merge.lock` in the git dir so two processes can't merge into one checkout at once. Subagent worktrees land through their parent, so only user threads get the item.
- Create Pull Request (`GitHub.createPullRequest`) reads the checkout again (a difference returns `.changed` and nothing runs), checks everything that can fail without writing, and only then pushes one commit to one branch of one named remote (`Git.pushForPullRequest`, an explicit refspec, because a bare `git push` can publish other branches) and runs `gh pr create` with every field given.
- PR checks are fetched only when the popover opens, never by the poll. "Send Failures to Agent" keeps a bounded tail of each failed run's log (`CIFailures`) and inserts it into the composer.
- The commit message button uses the thread's own agent and only a built-in one (`CommitMessageAI.generator`): the diff is never handed to another provider.

### Agent handoffs

Thread → Hand Off to Agent, a sidebar thread’s context menu, and the command palette open the same sheet.
`HandoffBrief` builds the summarizer input from the live chat or its saved transcript. The disposable
read-only `ThreadSession` lives in the GUI process, outside the thread index. The edited brief starts
an ordinary thread through `AppModel.startThread`. A shared checkout keeps its working files. A new
worktree starts at the source HEAD and can carry uncommitted edits into a baseline commit. Threads sharing
a Walrus-managed worktree keep its root alive until the last thread is deleted. A shared external checkout
stays under its owner's control.
Run `swift run walrus-tests handoff` for the core tests. With `WALRUS_SNAPSHOT=/tmp/snaps`,
`WALRUS_SNAPSHOT_ONLY=Handoff` renders the sheet and `WALRUS_SNAPSHOT_ONLY=HandoffFlow` tests
both launch paths using fixture ACP agents. Set `WALRUS_HANDOFF_SUMMARIZER=claude` on the flow
test to exercise an installed summarizer with the synthetic transcript. Set
`WALRUS_HANDOFF_RECIPIENT=codex` to have a real receiving agent read back a checkout-specific marker.

### ACP fixtures

`Tests/Fixtures/acp/<agent>/<scenario>.jsonl` are real protocol captures, with every line logged as `{"t","dir":"in|out|err","msg"}`. Tests replay them through the reducer, and through a Python "fixture player" stand-in agent for end-to-end `ThreadSession` tests. `ACPFakeAgent.swift` is a scriptable fake agent for robustness cases (crashes, closed stdout, permissions). `scripts/acp-capture/capture.py <agent> <scenario>` records new fixtures. The repo is public, so scrub personal paths and data from captured fixtures.

### Terminals and Terminal UI mode

- All tmux use goes through `Tmux` on a private socket named `walrus`, never the user's own server. Another tool may start that server with its own globals, so options are pinned per session rather than relying on `-f`.
- Embedded terminals use libghostty (`GhosttyTerminal`) attached to tmux sessions, so they survive app restarts.
- "Terminal UI" mode (`Sources/Walrus/Terminal/AgentTUI.swift`) runs the agent's own TUI (`claude --resume <id>`, `codex resume <id>`, …) in tmux, on the same conversation. Its state is `ThreadSession.handedOff`, persisted as `ThreadInfo.terminalHandoff`. While it is on, the ACP agent stays stopped. Switching back to Chat stops the TUI and reloads the session over ACP.

### New-worktree setup

A project can copy files from its main checkout and run a command in each worktree Walrus creates (`Project.worktreeSetup`, edited from the project context menu's New Worktree Setup…). It is kept only in the user's state, never read from the repository, so a clone can't run code or pull files out of the main checkout. `Git` notes each checkout it creates in `FreshWorktrees`, and the thread created for it claims it (`AppModel.runWorktreeSetup` from `createThread` and Ramble, `SubagentCoordinator` for subagents), so reused checkouts are skipped. A note is a receipt for the folder that was made (device, inode, creation time), not for its path. Setup waits for that claim because an abandoned launch can only discard a pristine checkout. `WorktreeSetup.apply` never overwrites, and never reads or writes outside the two trees wherever a path or symlink really leads. The command runs in a tmux window of its own in the thread's terminal session (`Tmux.threadSessionName`), so nothing is typed into a shell the user already opened, and it doesn't hold the first prompt. `WorktreeSetupRuns` tracks one run per thread so deleting the thread stops it before its terminal is cleaned up. A thread for a pull request from a fork gets no setup (`withholdWorktreeSetup`): it would copy local files next to a contributor's code and run it. A session host from an older build runs no setup for subagent worktrees. Run `swift run walrus-tests worktree-setup`.

### Cross-agent subagents

Agents can spawn other agents as subagents. The flow is: `walrus-mcp`, launched by the agent as an MCP server, connects to `SubagentBridgeServer`, a Unix socket at `/tmp/walrus-<uid>.sock`. The bridge authenticates the caller with a per-thread HMAC token (`WALRUS_BRIDGE_TOKEN`, derived from a `0600` key in `bridge.key`) and hands the call to `SubagentCoordinator`. Each subagent is a full persistent `ThreadSession` and can nest up to `config.subagentMaxDepth`. The coordinator caches agent-advertised options in `Paths.agentCatalogURL`. Every session starts in the agent's own auto mode (Claude/agy `auto`, Codex `agent`, which Walrus labels "Approve for me" like the Codex CLI). User sessions offer every mode the agent has; subagents get only auto or full access (`bypassPermissions` / `agent-full-access`), see `ThreadSession.offeredModes`. The tokens are deterministic, so live TUI sessions reconnect after the app restarts. `SubagentSkill` packages the `walrus-subagents` skill and MCP instructions. It stages them per thread under `Paths.bridgeSessionsDir/<threadID>/` and never modifies the user's global `~/.claude`, `~/.codex` or `~/.gemini` configs.

### Built-in browser

Every agent session, subagents included, gets `browser_*` tools on the same `walrus` MCP server: navigate, snapshot (an accessibility-style outline with `[ref=eN]` handles), screenshot, click, hover, type, press_key, wait_for, evaluate, console and close. It is a native WKWebView rather than Playwright: there is nothing to install, it docks as a pane beside the agent's thread, and the tools reach every agent through the existing bridge and auth. The rationale is at the top of `WalrusCore/Browser/BrowserProtocol.swift`.

- `WalrusCore/Browser/` holds argument parsing, `BrowserURLPolicy` and the reply format, all tested. `SubagentCoordinator` authenticates the caller like any bridge tool, refuses Ramble planners, and hands a `BrowserRequest` to its `browser` driver. The server is injected when either subagents or the browser apply to a thread (`config.bridgeEnabled`), and `bridge/meta` tells `walrus-mcp` which tool families to list.
- `WalrusBrowser` has one `BrowserPage` per thread, with a non-persistent data store and helper JS in an isolated content world. `BrowserManager` is the driver.
- The user opens a thread's browser themselves with the top bar's globe or ⇧⌘O (`AppModel.toggleBrowser`). It is the same page the thread's agent drives, created empty if the agent hasn't opened one, and toggling again hides the pane but keeps the page.
- `browserAutoOpen` defaults to true and controls docking when a page is created. Hiding a pane keeps the page alive. The thread's globe shows the same page again. Action highlights are pane overlays so WebKit screenshots stay clean.
- In bundled builds the bridge lives in the session host, but the pages must be in the GUI. `BrowserRelay` queues requests that the GUI long-polls (`host/browserNext`) and answers (`host/browserReply`).
- By default the browser opens only local addresses (`*.localhost` only on macOS 26+, where it always resolves to loopback). Every navigation, frames included, is checked, not just the URLs agents pass; a local app's own fetches and subresources aren't restricted. `browserAllowExternal` lifts the rule, and turning it off moves open pages away from other sites. The bundle's ATS keys (`NSAllowsArbitraryLoadsInWebContent`) let web content load plain http, so this policy is what restricts it. The user can take over a pane, which refuses the agent's actions until they hand it back. Panes aren't persisted.
- Browser-only tokens exist now (subagents off, "Can invoke" off, or the nesting limit), so the coordinator refuses subagent tools at dispatch, not only in `tools/list`.
- Click and hover move a pointer first: the page aims (`W.aim`), then `BrowserPage` sends a native left-drag `NSEvent` straight to the web view (WebKit only fully hit-tests plain mouse moves in an active window; the page still sees no buttons pressed). That gives trusted over/enter/out/leave events and CSS `:hover`, without moving the user's cursor. If it doesn't arrive, the page synthesizes the boundary events in WebKit's order.
- `acp-smoke <agent> "<prompt>" --browser` runs a headless page in-process and prints each call.

### Rambles

A Ramble (⇧⌘B, the megaphone in the top bar) is free-form input that a hidden planner session turns into agent sessions for the user to approve. The model types are `Ramble` and `RambleTask`, with `RamblePlanner` and `RambleScheduler` (prompts, parsing, merging and launch plans) in `WalrusCore/Ramble/`. The app side is in `Sources/Walrus/Ramble/`.

- The planner is a normal ACP thread marked `isRamblePlanner`. `ThreadInfo.isHidden` keeps it out of the sidebar, palette and notifications. It runs read-only in `Paths.rambleDir`, not the project, so it stays out of the project's agent history and doesn't load its AGENTS.md. Its first message carries a `RambleProjectBrief`. Read and search permission requests are auto-approved and anything else is refused. It gets no walrus MCP, and the bridge refuses it.
- It ends every reply with a fenced `walrus-plan` JSON block, which works with any agent. Follow-ups send the board back, so user edits survive; approved tasks are locked.
- An approved task starts right away as an ordinary thread in a new worktree off the project's HEAD, in the agent's auto mode. An interrupted launch reuses its own checkout. Tasks never wait on each other: the planner puts ordered work into one task with a **Steps** section, and that session may use subagents. Once every task kept on the board has started and taken its first prompt, the ramble deletes itself. Its threads keep `rambleTitle` as a label.
- Debug the prompt headlessly with `swift run acp-smoke claude "<ramble>" --ramble --cwd <project>`. Run it against a throwaway copy, because without `--ramble` the agent works on the repo in auto mode.

### Status

Status (`StatusFeature.name` in `WalrusCore/Status/StatusSettings.swift`, the one place to rename it; the top-bar checklist button or ⌘K) is an exploratory per-project report of what is left to do. ⇧⌘U (Thread menu) also opens it. It reuses the Ramble planner's hidden-session pattern (`ThreadInfo.isStatusAgent`, `isHidden`, read-only mode, `answerPlannerPermission`, no walrus MCP, refused by the bridge) but runs in `AppModel.statusWorkDir` (`Paths.statusDir`), deletes its own session when it finishes, and is always a direct in-process `ThreadSession` (never created through the session host, whose older versions would ignore `isStatusAgent` and run it without the read-only rules).

- It only reads. `StatusDigest` builds a bounded text digest from the project's open threads' **cached transcripts** (`threads/<id>.json`, loaded off the main thread) plus the live status and pending permission title of sessions that already exist. It never creates, resumes, prompts or cancels another thread's session.
- Candidates are picked once with `StatusDigest.select` (threads waiting on a permission first, then the most recent, up to `StatusSettings.maxThreads`); only those transcripts are read, and `build` applies the same rule. The eligible total travels into the digest and `StatusReport.eligibleCount`, so the UI says "reviewed 40 of 63 open threads". `Limits.maxBytes` caps the whole digest in UTF-8 bytes, header included. "No eligible threads" and "none fit" are different outcomes.
- The agent ends its reply with a fenced `walrus-status` JSON block (shared fence parsing in `Text/FencedBlock.swift`). `StatusParser` never fails: items link back to threads through the digest's `T1…` refs, unknown categories become needs-work, items filed as done are dropped, bare strings become items, unreadable entries are counted (`skippedItems`), and a list with nothing readable is shown as plain text, never as "Nothing outstanding". A scan that hit the entry limit is marked partial (`partialNote`), and saved counts are clamped so a hostile `state.json` can't trap in `Store.load()`. A valid `{"items": []}` is a real all-clear. A saved report whose list can't be decoded carries `StatusReport.unreadableNote`.
- Settings › Status is the whole control surface (the popover's gear shows the same `StatusProjectControls`): the master switch (`WalrusConfig.status: StatusConfig`, stored flat; off = no button, palette item, schedule or runs, in-flight runs cancelled, reports kept), top-bar button and badge, the defaults (`StatusSettings`: schedule, only-when-active, agent/model/effort, threads per run, time limit) and one row per project (on/off as `ProjectStatus.enabled`, optional separate settings, last run, Run Now, Clear Result). Every field decodes tolerantly. Agent warnings come from `StatusAgentCheck`. Pickers read `AppModel.statusOffers`, fetched asynchronously (`refreshStatusOffers`), never the synchronous host RPC.
- A never-run project's popover shows a first-run setup (schedule + Run) instead of running on open. The scheduler (`tickStatus`, from `AppModel.refreshActivity`) checks the interval before it stats any transcript, and starts nothing while `statusUpdatePending` (set when an update begins; a running Status run gets a ~5s grace to finish, then it is cancelled, so it never outlasts the installer's 20s wait; Sparkle's abort clears the flag and the wait task). Default agent is Claude sonnet/low (about 10s on the demo). Not the `haiku` alias: Claude Code runs it as Sonnet in plan mode whatever order mode and model are set in, and the model option may still read "haiku", so `StatusAgentCheck.readOnlySubstitutes` maps it (saved settings load as sonnet, the picker hides it). A pinned Haiku id is unaffected and does run as Haiku. agy can't run it (no plan/read-only mode, as for the planner).
- `AppModel+Status.swift` runs it; `Sources/Walrus/Status/StatusView.swift` is the popover and settings. Orphaned status threads from a quit are swept on the first tick (only those whose cwd is the Status folder). `ThreadInfo`'s helper flags use `@HelperFlag`: a garbled value reads as hidden instead of failing the whole index.
- Try it headlessly with `swift run acp-smoke claude demo --status --model sonnet --effort low --cwd /tmp`, which uses `StatusDemo` (a synthetic project with a known answer key: 7 threads, 5 with something outstanding). `WALRUS_STATUS_E2E=claude:sonnet:low swift run Walrus` drives the real app path against that demo with no window, and checks it left every demo thread alone, linked at least one item, and that the report survives a reload. Each run uses its own temp root (store, demo project, Status folder). Like snapshot runs it is an isolated run (`Snapshots.isIsolatedRun`): all startup maintenance (scratch reaping and window restoration, usage and GitHub polling, Sparkle, session host, subagent bridge) is skipped, the bridge key is ephemeral, `saveConfig` is a no-op, and `AdapterInstaller.refuseInstalls` makes a missing adapter fail instead of running npm. Isolated runs also use an empty in-memory `ScratchStore` and an inert `UsageMonitor` (no cache I/O, no tmux probes). Use that one predicate for any new startup side effect. A Status helper never installs an adapter (it fails fast with "open a thread with it once"), so it can't race the host's installs; Ramble planners keep installing on demand. If the configured model or effort can't be applied exactly (unavailable, rejected, or silently substituted), a Status run fails naming the setting instead of running on the provider default, so a removed cheap model can't silently change what scheduled runs cost. The catalog stores the agent's full advertised mode list from whichever session reported it, even a subagent whose own picker is filtered (that's what Settings' read-only warning reads). Quit and the orphan sweep only ever remove genuine Status helpers (tracked run, or cwd == the Status folder), and the quit warning counts Ramble planners.

### State and layout

- `Store`: `~/Library/Application Support/walrus/state.json` holds projects, the thread index and layouts. `threads/<id>.json` caches each transcript for instant display on reopen.
- Two more files sit beside `state.json`: `drafts.json` (see Composer) and `notification-state.json` (see Navigation, unread state and notifications). Isolated runs keep both off the user's disk.
- `Project` also carries `pinnedThreads` (the pinned block has its own order, apart from `threadOrder`, so unpinning puts a thread back where it was), `lastLaunch` (the New Thread sheet's last picks per agent) and `worktreeSetup`. Each decodes tolerantly. Removing a project forgets its records and never touches a checkout (`ProjectRemovalSummary`).
- User config is `~/.config/walrus/config.json` (`WalrusConfig` / `AgentSpec`, with `Paths` for locations).
- Every built-in agent ships enabled, but pickers, subagents and usage only offer agents that are on *and* installed (`WalrusConfig.availableAgents`, `AgentSpec.isInstalled`). Claude and Codex count as installed by their own CLI, because Walrus pre-installs their adapters.
- `ProjectSpaces` keeps one `WorkspaceLayout` (a split tree of panes) per project. Invariant: a project's layout only holds that project's threads, plus its non-thread panes such as terminals and notes. Background projects keep running.
- Old state formats must keep loading. The legacy single `workspace` layout is still written for older builds and is migrated from when `workspaces` is missing (see `Tests/Fixtures/state/legacy-workspace.json`).

### Other subsystems in WalrusCore

`Git/` (status/diff parsing and stage/unstage/discard, driven by the diff panel), `GitHub/` (feed and PR/CI badges via the `gh` CLI), `Usage/` (Claude, agy and Cursor limits probed from each CLI's own `/usage` screen in hidden tmux, Codex limits read from its local session logs), `Notifications/`, `Files/` (file index, tree, syntax, content search, external editor).

- `FileContentSearch` runs `git grep`. It falls back to plain `grep` only when the folder is not a repository at all: plain grep knows no `.gitignore` and would list matches from `.env`.
- `ExternalEditor` (`config.externalEditor`) splits a command template into arguments before the path is filled in and runs it without a shell, so a file name can't add an argument. A template it can't read is `.invalid` and runs nothing. With no editor, `defaultOpen` decides: runnable text opens in the plain-text editor, and anything that would start by being opened is refused.

## Conventions

- Every target compiles in Swift 5 language mode (`.swiftLanguageMode(.v5)`) with tools-version 6.2.
- Code style is 2-space indentation with `///` doc comments that explain *why*. Keep that style.
- The repo is public: no personal info in fixtures, demo data or snapshots.
- Chat prose is selectable across paragraphs, headings, lists and quotes because each run of them renders in one read-only `NSTextView` (`Views/Chat/SelectableProse.swift`, opted into with `MarkdownView(selectableProse: true)`); SwiftUI's `.textSelection` stops every drag at the edge of a `Text`. Its height comes only from `sizeThatFits` (cached per width), it rebuilds only when its blocks, theme, size or file links change, and a streamed token replaces just the last paragraph. `WALRUS_SNAPSHOT_ONLY=Chat` checks copy output, idle passes (no rebuilds or measuring), streaming (selections kept) and focus going back to the composer.
- Don't put variable-height rows (markdown, expandable cards, anything that changes size after it appears) in a `LazyVStack`/`LazyVGrid` unless there are too many for an eager stack. That shape caused every "100% CPU" hang so far (sidebar, subagent drawer, transcript): the lazy stack flips a row's phase at the viewport edge on every pass and never settles, even with its window hidden. Use a `VStack` (or `AdaptiveGrid` for cards). The transcript, which can hold hundreds of rows, loads fixed groups lazily and lays out the messages within each group eagerly, keeping each message in place as output arrives (`TranscriptLayout`). Fixed-height rows (file lists, diff lines, the palette) are fine lazy. `MainThreadWatchdog` logs `walrus: main thread busy` and rebuilds the transcript history if one slips through.
- Don't drive an indicator that stays up for a whole turn with a SwiftUI `repeatForever` animation. It re-evaluates the hosting view on every display frame: the "Working…" shimmer cost 12 to 19% of the main thread for every turn, even scrolled out of sight. Use a Core Animation layer, which runs in the render server (`Shimmer`), and for a ticking label an AppKit view that sets a text layer on a timer (`TurnElapsedLabel`; a `TimelineView` would re-lay out the transcript every tick). Check with `WALRUS_SOAK_WORKING=1` in the layout soak.
