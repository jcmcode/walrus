# AGENTS.md

Guidance for coding agents working in this repository.

Walrus is a native macOS (14+, Apple silicon) SwiftUI app that runs coding agents (Claude, Codex, Antigravity/agy, Grok, Cursor, any ACP agent) side by side through the [Agent Client Protocol](https://agentclientprotocol.com). SwiftPM only: no Xcode project, and the toolchain needs only the Command Line Tools.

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

UI is checked with offscreen PNG snapshots rather than UI tests. `WALRUS_SNAPSHOT=/tmp/snaps swift run Walrus` renders every area in `Sources/Walrus/Debug/*Snapshots.swift` and exits; `WALRUS_SNAPSHOT_ONLY=Chat,Diff` narrows which areas render (prefix match on the enum name). Snapshot runs use a throwaway store. Other debug env vars: `WALRUS_DEMO=1` (sample transcript), `WALRUS_NO_USAGE_PROBE`, `WALRUS_NO_GITHUB_POLL`, `WALRUS_MCP_BIN` (override the walrus-mcp binary path).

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

Bundled builds run the live `ThreadSession`s and subagent bridge in `walrus-mcp --session-host`. The GUI mirrors rows and sends controls over a private socket. An update hands the connection to the relaunched GUI. An explicit quit stops the host. Unbundled builds, snapshots and ACP smoke tests use direct sessions.

### ACP fixtures

`Tests/Fixtures/acp/<agent>/<scenario>.jsonl` are real protocol captures, with every line logged as `{"t","dir":"in|out|err","msg"}`. Tests replay them through the reducer, and through a Python "fixture player" stand-in agent for end-to-end `ThreadSession` tests. `ACPFakeAgent.swift` is a scriptable fake agent for robustness cases (crashes, closed stdout, permissions). `scripts/acp-capture/capture.py <agent> <scenario>` records new fixtures. The repo is public, so scrub personal paths and data from captured fixtures.

### Terminals and Terminal UI mode

- All tmux use goes through `Tmux` on a private socket named `walrus`, never the user's own server. Another tool may start that server with its own globals, so options are pinned per session rather than relying on `-f`.
- Embedded terminals use libghostty (`GhosttyTerminal`) attached to tmux sessions, so they survive app restarts.
- "Terminal UI" mode (`Sources/Walrus/Terminal/AgentTUI.swift`) runs the agent's own TUI (`claude --resume <id>`, `codex resume <id>`, …) in tmux, on the same conversation. Its state is `ThreadSession.handedOff`, persisted as `ThreadInfo.terminalHandoff`. While it is on, the ACP agent stays stopped. Switching back to Chat stops the TUI and reloads the session over ACP.

### Cross-agent subagents

Agents can spawn other agents as subagents. The flow is: `walrus-mcp`, launched by the agent as an MCP server, connects to `SubagentBridgeServer`, a Unix socket at `/tmp/walrus-<uid>.sock`. The bridge authenticates the caller with a per-thread HMAC token (`WALRUS_BRIDGE_TOKEN`, derived from a `0600` key in `bridge.key`) and hands the call to `SubagentCoordinator`. Each subagent is a full persistent `ThreadSession` and can nest up to `config.subagentMaxDepth`. The coordinator caches agent-advertised options in `Paths.agentCatalogURL`. Every session starts in the agent's own auto mode (Claude/agy `auto`, Codex `agent`, which Walrus labels "Approve for me" like the Codex CLI). User sessions offer every mode the agent has; subagents get only auto or full access (`bypassPermissions` / `agent-full-access`), see `ThreadSession.offeredModes`. The tokens are deterministic, so live TUI sessions reconnect after the app restarts. `SubagentSkill` packages the `walrus-subagents` skill and MCP instructions. It stages them per thread under `Paths.bridgeSessionsDir/<threadID>/` and never modifies the user's global `~/.claude`, `~/.codex` or `~/.gemini` configs.

### Built-in browser

Every agent session, subagents included, gets `browser_*` tools on the same `walrus` MCP server: navigate, snapshot (an accessibility-style outline with `[ref=eN]` handles), screenshot, click, hover, type, press_key, wait_for, evaluate, console and close. It is a native WKWebView rather than Playwright: there is nothing to install, it docks as a pane beside the agent's thread, and the tools reach every agent through the existing bridge and auth. The rationale is at the top of `WalrusCore/Browser/BrowserProtocol.swift`.

- `WalrusCore/Browser/` holds argument parsing, `BrowserURLPolicy` and the reply format, all tested. `SubagentCoordinator` authenticates the caller like any bridge tool, refuses Ramble planners, and hands a `BrowserRequest` to its `browser` driver. The server is injected when either subagents or the browser apply to a thread (`config.bridgeEnabled`), and `bridge/meta` tells `walrus-mcp` which tool families to list.
- `WalrusBrowser` has one `BrowserPage` per thread, with a non-persistent data store and helper JS in an isolated content world. `BrowserManager` is the driver.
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

### State and layout

- `Store`: `~/Library/Application Support/walrus/state.json` holds projects, the thread index and layouts. `threads/<id>.json` caches each transcript for instant display on reopen.
- User config is `~/.config/walrus/config.json` (`WalrusConfig` / `AgentSpec`, with `Paths` for locations).
- Every built-in agent ships enabled, but pickers, subagents and usage only offer agents that are on *and* installed (`WalrusConfig.availableAgents`, `AgentSpec.isInstalled`). Claude and Codex count as installed by their own CLI, because Walrus pre-installs their adapters.
- `ProjectSpaces` keeps one `WorkspaceLayout` (a split tree of panes) per project. Invariant: a project's layout only holds that project's threads, plus its non-thread panes such as terminals and notes. Background projects keep running.
- Old state formats must keep loading. The legacy single `workspace` layout is still written for older builds and is migrated from when `workspaces` is missing (see `Tests/Fixtures/state/legacy-workspace.json`).

### Other subsystems in WalrusCore

`Git/` (status/diff parsing and stage/unstage/discard, driven by the diff panel), `GitHub/` (feed and PR/CI badges via the `gh` CLI), `Usage/` (Claude, agy and Cursor limits probed from each CLI's own `/usage` screen in hidden tmux, Codex limits read from its local session logs), `Notifications/`, `Files/` (file index, tree, syntax).

## Conventions

- Every target compiles in Swift 5 language mode (`.swiftLanguageMode(.v5)`) with tools-version 6.2.
- Code style is 2-space indentation with `///` doc comments that explain *why*. Keep that style.
- The repo is public: no personal info in fixtures, demo data or snapshots.
