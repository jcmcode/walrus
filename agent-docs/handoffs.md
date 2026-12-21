# Agent handoffs

Full detail behind AGENTS.md's section of the same name. Read it before changing the handoff sheet, its summarizer or how the receiving thread's checkout is chosen.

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
