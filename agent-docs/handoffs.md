# Agent handoffs

Read this before changing the handoff sheet, its summarizer or how the receiving thread's checkout is chosen.

Thread → Hand Off to Agent, a sidebar thread’s context menu, and the command palette open the same sheet.
`HandoffBrief` builds the summarizer input from the live chat or its saved transcript. The disposable
read-only `ThreadSession` lives in the GUI process, outside the thread index. The edited brief starts
an ordinary thread through `AppModel.startThread`. A shared checkout keeps its working files. A new
worktree starts at the source HEAD and can carry uncommitted edits into a baseline commit. Threads sharing
a Walrus-managed worktree keep its root alive until the last thread is deleted, or until it is
removed while they stay (see [worktrees.md](worktrees.md)). A shared external checkout
stays under its owner's control.
Run `swift run walrus-tests handoff` for the core tests. With `WALRUS_SNAPSHOT=/tmp/snaps`,
`WALRUS_SNAPSHOT_ONLY=Handoff` renders the sheet and `WALRUS_SNAPSHOT_ONLY=HandoffFlow` tests
both launch paths using fixture ACP agents. Set `WALRUS_HANDOFF_SUMMARIZER=claude` on the flow
test to exercise an installed summarizer with the synthetic transcript. Set
`WALRUS_HANDOFF_RECIPIENT=codex` to have a real receiving agent read back a checkout-specific marker.

A task handed off from the editor uses the same sheet (`HandoffDraft.subject`). It has no summary step: the code reference and the instruction are what is sent, both editable. It opens at review, saves the file first, and says when a new worktree would lack uncommitted changes. The new worktree must hold the file the task is about, else it is rolled back. A task from a checkout whose setup is withheld (a fork) stays withheld. For a chat, "Skip Summary" goes on with the instruction alone.

## Switching agents mid-thread

Switch Agent continues the same thread with another agent instead of starting a new one. It
belongs to unified chats only (`AppModel.offersAgentSwitching(_:)`, gating `canSwitchAgent`):
agent sessions keep the agent they started with. There, picking another agent's model in
the composer's model menu switches at once (`AppModel.switchAgent(_:to:model:)`, then the model
is set and applied on connect), and the transcript row says what was handed over. Thread →
Switch Agent…, the sidebar context menu and the palette open `AgentSwitchSheet` instead, which
shows what the new agent will get, measured from the same rows, and the limits: a fitted text
record, not attachments, tool state, permissions or the old agent's private reasoning; mode and
effort start at the new agent's defaults.

- `ThreadSession.switchAgent` refuses mid-turn, with prompts queued or held for Retry, in
  Terminal UI mode, and for subagents and hidden helpers (`canSwitchAgent`). It stops the old
  agent, appends an info row carrying `ChatItem.agentSwitch`, clears `acpSessionID`, model,
  mode and settings, sets `ThreadInfo.pendingAgentHandoff` to the row's id and connects the
  new agent, which starts a fresh ACP session. A second switch before anything was sent
  replaces the row (or marks the earlier one `superseded`) and keeps the original source agent.
- The next prompt (`pump`) builds `AgentHandoff.context` off the main thread from the rows
  before that marker and sends it as its own text block ahead of the user's blocks. Fitting
  reuses `HandoffBrief.pack` (first ask, later user messages, then the newest rows; gaps
  marked), within `AgentHandoff.defaultBudget`. Terminal UI stays off until then, because the
  agent's own TUI would resume the new session without it. Thoughts, unsent prompts and attachment
  contents stay out; attachments are listed by name and path. Once the prompt is written the
  pending id is cleared and the marker records how many rows went (`sentRows`/`totalRows`).
- The transcript shows only what the user typed. `TranscriptReducer` drops a leading
  `<walrus-handoff>…</walrus-handoff>` block from user chunks, live or replayed, and every row
  inside the block is defused so its first close tag is the real one. Attachment fingerprints
  cover only the user's blocks. A `session/load` replay of the new agent therefore lines up
  with the cached turns after the switch, and the old agent's rows stay as they were.
- Across the session host it is `SessionAction.switchAgent`, sent only to a host listing
  `SessionHostFeature.agentSwitch`; with an older host the control is disabled. The host
  resolves the spec itself, and `AppModel.threadChanged` gives a mirror the new spec.

## When a session can't be reopened

A new session in a chat that already has turns knows none of them: `session/load` failed, or the
agent can't load sessions. `ThreadSession.noteLostSession` then adds a plain info row saying so and
points `pendingAgentHandoff` at it, so the next prompt (a Retry too) carries the same record, with a
preamble for the same agent. The row's text is rewritten once the record went out. The new session
id and the pending id are saved in one update. An agent that can't load sessions gets this after
every reconnect. A handoff already pending is left alone, and hidden helpers get no record. If a
reloaded session already has a prompt, the record went with it (Walrus stopped before noting that),
so the pending id is cleared.

`swift run walrus-tests agent-switch` covers fitting, stripping, replay alignment, a direct
session switching between two fake agents and the hosted path. `WALRUS_SNAPSHOT_ONLY=Handoff`
renders the sheet and the transcript rows.
