# Worktrees and the threads that use them

Read this before changing what archiving, deleting or "Remove Worktree…" do to a checkout.

A thread owns its transcript and its branch. Its worktree is only a checkout of that branch: it can be removed to free disk space and recreated later, and the thread stays the whole time. Deleting a thread is the only thing that removes a transcript.

## Where things live

- Walrus's transcript is `threads/<id>.json` beside `state.json`, keyed by thread ID. The agent's own history is in the agent's home folder (`~/.claude/projects/<folder slug>/`, `~/.codex/sessions/`). Neither is inside the worktree, so removing one loses no conversation.
- Reading a thread never needs its folder. Continuing it does: the agent process starts in the thread's `cwd` and `session/load` passes that path, and Claude files its history under a name made from it. That is why a worktree is recreated at the same path.

## Project sidebar

Worktrees beside Archived counts linked registrations except the open checkout. Closed sections observe their own project. Open sections also track chat paths across projects, check status and ahead/behind counts, cache conflicting paths by both tips and measure allocated blocks one checkout at a time. Counts run independently of the two scan workers. An unknown size only affects the estimate. Click a row for its newest chat or draft a request to resolve a conflict.

Remove All Merged requires a reachable tip with a commit in the branch reflog. The last entry must be a commit or a completed rebase that kept work beyond its onto commit. Fresh branches, fast-forwards, expired evidence and squash-only merges stay out. Match paths with `Git.checkoutKey` and `containsCheckoutKey`, including project and editor paths. Derive the managed folder from the main checkout.

`ListedWorktreeRemoval` checks registration, base, activity and full contents before shutdown and again afterward. The final fresh index and physical nested-repository walk follow terminal and process checks. Git cannot compare and remove atomically. Bulk never kills terminals or forces removal. Unsaved editor tabs block single and bulk removal. Single confirmations name ignored local files outside common build folders. Bulk skips unverified files (3 s Git listing, 128 KiB of names, 256 entries, 8 MiB comparison budget). Chatless removal uses the same recovery and notes as thread removal. Run `walrus-tests worktree-sidebar` and snapshot `Worktree` and `TerminalMode` with `WALRUS_WORKTREE_LIVE=1`.

## Removing a worktree (the thread stays)

`AppModel.removeWorktree` (the "Remove Worktree…" menu item and palette command, after the sidebar's confirmation), archiving (`removeWorktreesOnArchive`, on unless `config.archiveRemovesWorktree` is off) and the agent tool `finish_agent_worktree remove` all end in `Git.removeWorktreeKeepingThreads`:

- The branch is kept. Staged changes, edits and untracked files are saved to a `walrus-wt-delete-<n>` branch (`Git.removeWorktreeSaving`, which `removeWorktreeKeepingBranch` wraps). Ignored files (build output, dependencies, copied `.env`) are deleted with the folder. So are empty folders, and an intent-to-add entry comes back as an untracked file.
- What recreating needs is noted in the repository, under `refs/walrus/removed/<hash of the checkout's path>/`: `head` (the commit it was on), `work` (the commit holding the files as they were on disk), `index` (the index's tree, always beside `work`) and `recovery` (a symbolic ref naming the recovery branch). They are written from what the removal reports it saved, never inferred from the shape of the recovery commits, and all or nothing: if one can't be written they are all dropped. Refs, not a `ThreadInfo` field, because threads round-trip through the session host and an older host would drop the field; and named for the path, not a thread, because several threads can share a checkout. Delete them with `update-ref --no-deref`: deleting through `recovery` would delete the branch. Like the recovery branches they are local refs, and a `git push --mirror` would publish them.
- `WorktreeRelease` lists every thread working in the checkout (handoffs share it; a subagent that inherited its parent's folder runs inside it). Their agents, drawer tabs and ⌘T terminals are stopped first (via `host/prepareWorktreeRemoval` in bundled builds when the host advertises `SessionHostFeature.worktreeControl`, which refuses without stopping anything when an unloaded hosted session is mid-turn, and cancels host-side `WorktreeSetupRuns` and waits for in-flight `finish_agent_worktree remove` calls), and the user's action refuses while one of them is mid-turn. Drawer tabs, ⌘T companion panes and Terminal UI state are only forgotten once removal succeeds, so a refused removal leaves them intact. Unarchiving a thread while an archive-triggered removal is still stopping its agents calls the removal off. Stopping is not waited for by name: an older session host may run an agent this window never opened, so `CheckoutProcesses.waitUntilEmpty` waits until no process has its working directory in the checkout, and the removal is refused, naming what is left, if something still does or if that couldn't be checked (`lsof` failing never reads as "nothing runs"). `finish_agent_worktree remove` waits the same way and reports removals back to the window through `worktreeRemovedNotices`. It sees working directories only: a process elsewhere that merely has files open in the checkout is not seen.
- Archiving frees a checkout only when no thread still in the list uses it (`WorktreeRelease.onArchive`; an archived thread elsewhere doesn't hold one) and only when Walrus made it (`AppModel.isManagedWorktree`: it is in the project's worktree folder; that is location, not a record, so a worktree the user made inside that folder counts too). A worktree the user made elsewhere, such as one a GitHub item was assigned to, is removed only by "Remove Worktree…". The Archive buttons say "and Remove Worktree" when they will, and saved uncommitted work is always announced with its branch.
- A subagent in its parent's folder never offers to remove that folder.
- From the moment a removal starts the thread is unavailable (`worktreeWork` in `unavailableAgentMessage`), so nothing is sent into a checkout on its way out, and a delete of the thread is refused until it has finished (`worktreeIdle`).

## A thread without its worktree

`AppModel.missingWorktrees` is read from the disk (at launch, on activation, every minute, and after each removal or recreation), never stored; a scan that began before a removal or recreation finished is dropped (`worktreeEpoch`). For those threads `unavailableAgentMessage` is set, so nothing connects, Terminal UI and the ⌘J drawer are off, the composer is disabled and "Merge Branch into Base…" is unavailable; `ThreadView` shows `WorktreeRemovedBanner` with "Recreate Worktree" and the sidebar row carries a folder mark. The confirmation for "Remove Worktree…" is presented by `RootView`, which is always mounted, because the request also comes from a subagent's menu and the palette. As a backstop `ThreadSession.establish` refuses to start an agent in a folder that is gone and says why (`ThreadInfo.missingFolderMessage`), which also covers hosted sessions and a project folder that was moved.

## Recreating it

`AppModel.recreateWorktree` → `Git.recreateWorktree`: `git worktree add` of the branch at the old path, then the saved work is put back (`git restore --source` from `work` for the files and from `index` for the index). It refuses rather than guesses:

- an existing folder at the path, or a missing parent folder (a disk that isn't mounted), fails with nothing changed;
- a locked registration or a branch checked out elsewhere fails with no checkout made (a stale registration of the missing folder may already have been cleared);
- a branch deleted meanwhile is created again at the noted commit; with no note it fails;
- if the checkout comes back on a different commit than it was removed at, the saved work is not laid over it: it stays on its recovery branch and the notification names it;
- a stale registration of the missing folder is cleared only when it is on a branch with nothing staged; one holding staged work or a detached commit (a folder that was moved, not deleted) is refused with what to run;
- the recovery branch is deleted only after the checkout provably holds the same files and the same index, and it is the branch the notes name (one step, never through a symbolic branch, never one checked out somewhere). With the `index` note missing it is kept.

Saved work is stored as git commits, so it comes back as git would check it out: a file whose line endings git normalizes (`text eol=lf`) returns normalized, and a `post-checkout` hook's edits to a tracked file are replaced by the saved version.

A worktree removed by an older session host, or deleted by hand, has no notes: it comes back clean, and any `walrus-wt-delete-<n>` branch made at the time still holds its work.

The recreated checkout is one Walrus just made for this thread, so it gets the project's new-worktree setup again (fork pull requests stay withheld).

## Deleting

`AppModel.deleteThreads` removes the transcript and the worktree (unless another thread still uses it). A user thread's uncommitted work goes to a recovery branch. A subagent's worktree is removed with its branch when clean and merged; when that is refused and the folder is still this repository's checkout of the subagent's branch, its work is saved to a recovery branch too, so no checkout is left without a thread. A deleted thread whose worktree was already removed drops its `refs/walrus/removed` notes; the recovery branch stays.

## Checks

`swift run walrus-tests worktree-recreate` (the git round trip) and `thread-lifecycle` (which checkouts a removal or an archive frees). `WALRUS_WORKTREE_LIVE=1 WALRUS_SNAPSHOT=/tmp/snaps WALRUS_SNAPSHOT_ONLY=TerminalMode swift run Walrus` drives remove, recreate and `archiveThread` (a worktree Walrus made goes, one the user made stays) through a real `AppModel` in a throwaway repo and prints `ok worktree live`; the same area renders the banner (`worktree-removed-chat.png`).
