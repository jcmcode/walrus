# Cross-agent subagents

Read this before changing the subagent bridge, its tokens, the agent catalog or the modes subagents are offered.

Agents can spawn other agents as subagents. The flow is: `walrus-mcp`, launched by the agent as an MCP server, connects to `SubagentBridgeServer`, a Unix socket at `/tmp/walrus-<uid>.sock`. The bridge authenticates the caller with a per-thread HMAC token (`WALRUS_BRIDGE_TOKEN`, derived from a `0600` key in `bridge.key`) and hands the call to `SubagentCoordinator`. Each subagent is a full persistent `ThreadSession` and can nest up to `config.subagentMaxDepth`. The coordinator caches agent-advertised options in `Paths.agentCatalogURL`. Every session starts in the agent's own auto mode (Claude/agy `auto`, Codex `agent`, which Walrus labels "Approve for me" like the Codex CLI). User sessions offer every mode the agent has; subagents get only auto or full access (`bypassPermissions` / `agent-full-access`), see `ThreadSession.offeredModes`. The tokens are deterministic, so live TUI sessions reconnect after the app restarts. `SubagentSkill` packages the `walrus-subagents` skill and MCP instructions. It stages them per thread under `Paths.bridgeSessionsDir/<threadID>/` and never modifies the user's global `~/.claude`, `~/.codex` or `~/.gemini` configs.

When two processes first start together, only one publishes `bridge.key`. Both use the winner’s key. The bridge accepts an existing key only from a regular file owned by the current user with mode `0600`. If it can’t load or create a valid key, it logs a warning and uses a temporary key for that run. Existing Terminal UI sessions then need a restart to reconnect to the bridge.

## Shared MCP servers

The Project sidebar is the only writer. `SharedMCPStore` keeps definitions, per-project switches
and credentials together in `mcp-servers.json` (0600) beside state.json. Never import repo files.
After ACP initialize, `SubagentCoordinator.attachMCP` appends eligible entries independently of
the Walrus bridge and checks `mcpCapabilities.http`. Hidden sessions get none. A host listing
`sharedMCP` reads the same file on each launch. Older hosts continue without shared entries
until replaced. Compare revision IDs in the optional `MCPLaunch` presentation or opt-in
`host/tui` reply to show pending changes. A bad entry leaves valid servers usable and the
list read-only. **Show File** reveals it in Finder for repair and **Reload** rereads it.
Only names visible together must be unique. Project removal verifies the complete list before
closing documents or deleting threads. When the project index loaded without losses,
**Clean Up Missing Projects…** offers to remove disconnected servers after rechecking the saved index.

Command servers, HTTP servers with headers and all supported Terminal UI launches use
`walrus-mcp --shared-mcp <id>`. The helper reads the private file, then replaces itself with the
command or forwards stdio to Streamable HTTP. Only headerless HTTP entries go directly to
ACP agents advertising HTTP. Distinct revision keys prevent merging with an agent’s own
server settings. Claude plugins already namespace their keys. Codex's bridge token stays
in a private per-thread file. `swift run walrus-tests mcp` builds and exercises the helper
using an explicit debug-only `--test-support-dir`. Render with `WALRUS_SNAPSHOT_ONLY=MCP`.

## Orchestrators

A subagent below the depth limit, on an agent allowed to start others (`canInvokeSubagents`), gets the same tools as a user chat, so it can run its own subagents. The limit is checked against the caller's `subagentDepth`: with `subagentMaxDepth` 3, levels 0 to 2 can spawn and level 3 gets no subagent tools.

- Agents only control their direct children (`resolveOwnedChild`). The MCP instructions, the `spawn_agent` description and `can_spawn_subagents` in `list_agents` say whether the agents a caller spawns can nest further.
- A subagent with no live session (it finished before a relaunch) is summarized from its saved transcript (`SubagentHost.savedTranscript`), never as idle with no output.
- A wait ends when the child is settled, however it got there: `noteSettled` covers a child stopped or shut down while starting, which ends no turn and reports no error.
- Nothing wakes an agent when its background subagents finish. A child that ended its turn too early is `idle` with `running_subagents` and a note, so its parent can send it back to wait.
- Stopping an agent stops everything below it, including through a child that is itself idle (`noteSessionCancelled`). Removing a thread's worktree only stops the threads in that checkout and drops its unfinished spawns (`dropPendingSpawns`); its subagents elsewhere keep working.

## In the chat

`Views/Subagents/SubagentPanel.swift` shows a chat's subagents as one tree growing from the chat: "Walrus agents" (child threads, with their own children nested) and "Inside <agent>" (the agent's native subagents). `SubagentRoster` reads both kinds into one `SubagentPhase`.

- `SubagentSidePanel` sits beside the transcript when the pane is at least `SubagentPanelState.minimumPaneWidth` wide. It opens when a subagent runs while the chat is on screen and stays while there are subagents to show, unless the user closes it (kept per chat for the life of the app). Finished native subagents leave with the next prompt, as they always have, and the panel with them if nothing else is in it. A chat whose subagents finished earlier opens without it. Narrower panes, Terminal UI and the detail sheet show the same tree in a popover from `SubagentButton`, which also presents the detail sheet and so stays mounted with no subagents. A card names the session its transcript belongs to (environment `transcriptThread`): in a Walrus subagent's sheet, that subagent's own subagents are not in the chat the sheet is over.
- `ThreadView` only hands `SubagentPanelState` on and never reads it, so subagent activity doesn't re-evaluate the transcript. The panel's width changes at once and only its contents slide: animating the width would lay out the transcript on every frame. `ChatBesidePanel` replaces an `HStack`, whose measuring made switching chats about 15% slower.
- The running arc (`OrbitArc`) and the pulse along a branch (`TreeBranch`) are Core Animation layers, still in the background and with Reduce Motion. `WALRUS_SNAPSHOT_ONLY=LayoutSoak` fails if the panel costs main-thread time while an agent runs.
- Snapshots: `WALRUS_SNAPSHOT_ONLY=Subagent,Chrome` (`subagents-tree`, `chrome-window-subagents`).
