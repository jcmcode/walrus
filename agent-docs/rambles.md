# Rambles

Read this before changing the Ramble planner, its plan format or how tasks launch.

A Ramble (⇧⌘B, or Tools in the top bar) is free-form input that a hidden planner session turns into agent sessions for the user to approve. The model types are `Ramble` and `RambleTask`, with `RamblePlanner` and `RambleScheduler` (prompts, parsing, merging and launch plans) in `WalrusCore/Ramble/`. The app side is in `Sources/Walrus/Ramble/`.

- The planner is a normal ACP thread marked `isRamblePlanner`. `ThreadInfo.isHidden` keeps it out of the sidebar, palette and notifications. It runs read-only in `Paths.rambleDir`, not the project, so it stays out of the project's agent history and doesn't load its AGENTS.md. Its first message carries a `RambleProjectBrief`. Read and search permission requests are auto-approved and anything else is refused. It gets no walrus MCP, and the bridge refuses it.
- It ends every reply with a fenced `walrus-plan` JSON block, which works with any agent. Follow-ups send the board back, so user edits survive; approved tasks are locked.
- An approved task starts right away as an ordinary thread in a new worktree off the project's HEAD, in the agent's auto mode. An interrupted launch can reuse the checkout at its saved branch and path. If the task’s branch exists and no checkout has it, the launch takes the next free name, `-2` to `-9` (`Git.addOrReuseWorktree`). Setup also requires the single-use creation receipt described in [New-worktree setup](worktree-setup.md). Tasks never wait on each other: the planner puts ordered work into one task with a **Steps** section, and that session may use subagents. Once every task kept on the board has started and taken its first prompt, the ramble deletes itself. Its threads keep `rambleTitle` as a label.
- Debug the prompt headlessly with `swift run acp-smoke claude "<ramble>" --ramble --cwd <project>`. Run it against a throwaway copy, because without `--ramble` the agent works on the repo in auto mode.
