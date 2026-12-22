# Cross-agent subagents

Read this before changing the subagent bridge, its tokens, the agent catalog or the modes subagents are offered.

Agents can spawn other agents as subagents. The flow is: `walrus-mcp`, launched by the agent as an MCP server, connects to `SubagentBridgeServer`, a Unix socket at `/tmp/walrus-<uid>.sock`. The bridge authenticates the caller with a per-thread HMAC token (`WALRUS_BRIDGE_TOKEN`, derived from a `0600` key in `bridge.key`) and hands the call to `SubagentCoordinator`. Each subagent is a full persistent `ThreadSession` and can nest up to `config.subagentMaxDepth`. The coordinator caches agent-advertised options in `Paths.agentCatalogURL`. Every session starts in the agent's own auto mode (Claude/agy `auto`, Codex `agent`, which Walrus labels "Approve for me" like the Codex CLI). User sessions offer every mode the agent has; subagents get only auto or full access (`bypassPermissions` / `agent-full-access`), see `ThreadSession.offeredModes`. The tokens are deterministic, so live TUI sessions reconnect after the app restarts. `SubagentSkill` packages the `walrus-subagents` skill and MCP instructions. It stages them per thread under `Paths.bridgeSessionsDir/<threadID>/` and never modifies the user's global `~/.claude`, `~/.codex` or `~/.gemini` configs.

## In the chat

`Views/Subagents/SubagentPanel.swift` shows a chat's subagents as one tree growing from the chat: "Walrus agents" (child threads, with their own children nested) and "Inside <agent>" (the agent's native subagents). `SubagentRoster` reads both kinds into one `SubagentPhase`.

- `SubagentSidePanel` sits beside the transcript when the pane is at least `SubagentPanelState.minimumPaneWidth` wide. It opens when a subagent runs while the chat is on screen and stays until the user closes it; a chat whose subagents finished earlier opens without it. Narrower panes, Terminal UI and the detail sheet show the same tree in a popover from `SubagentButton`, which also presents the detail sheet and so stays mounted with no subagents.
- `ThreadView` only hands `SubagentPanelState` on and never reads it, so subagent activity doesn't re-evaluate the transcript. The panel's width changes at once and only its contents slide: animating the width would lay out the transcript on every frame. `ChatBesidePanel` replaces an `HStack`, whose measuring made switching chats about 15% slower.
- The running arc (`OrbitArc`) and the pulse along a branch (`TreeBranch`) are Core Animation layers, still in the background and with Reduce Motion. `WALRUS_SNAPSHOT_ONLY=LayoutSoak` fails if the panel costs main-thread time while an agent runs.
- Snapshots: `WALRUS_SNAPSHOT_ONLY=Subagent,Chrome` (`subagents-tree`, `chrome-window-subagents`).
