# Worktrees and the threads that use them

Read this before changing what archiving, deleting or "Remove Worktree…" do to a checkout.

## Skill copies

Git ignores the skill copies Walrus places, so a recovery branch never has them. Every removal goes through `Git.removeWorktreeSaving`, which asks `SkillRemoval` first. The store comes from `Git.removalSkills`, set beside the journal in the app and the session host.

- `placed` holds unchanged files and links (`SkillStore.placedPaths`). They are the only skill files exempt from the ignored-file check. `leftovers` holds edited copies, script output, output in replaced copies under `.agents/.walrus-*`, and anything else hidden by Walrus’s block in `info/exclude`.
- A branch's rules can show a copy to Git. `shown` (from `SkillStore.managed`) keeps those folders off the recovery branch, and their changes are leftovers like any others. Everything else Git shows goes to the recovery branch only, including the user's own skills. If ownership is unclear, the worktree stays.
- A single removal copies leftovers to `skill-copies` and records them for the Skills row. `SavedSkill.removal` holds output until that worktree is recreated (`SkillStore.settle`), so a new chat at the path never gets it. An edited copy waits for review. Bulk removal and discarding a fresh checkout refuse instead.
- Unreadable files or records, or a failed save, keep the worktree. Unreadable records don’t matter in a checkout with no skill folders.
- Saving happens after the journal is written and before anything moves. The copy’s name comes from its contents, so a retry after a crash reuses it. A rollback, also one in recovery, deletes the copies it made if the files are still in the checkout.
- The skill lock for the checkout is held until the folder is gone, and the fingerprint proves nothing changed after the save. Lock order: removal, Git operation, skill checkout, settings. Never wait for the first two while holding a skill lock.
- Setup’s `checkedPaths(in:)` skips entire folders and is unsafe for cleanup.

Run `walrus-tests removal-skills`.

A thread owns its transcript and its branch. Its worktree is only a checkout of that branch: it can be removed to free disk space and recreated later, and the thread stays the whole time. Deleting a thread is the only thing that removes a transcript.

## Where things live

- Walrus's transcript is `threads/<id>.json` beside `state.json`, keyed by thread ID. The agent's own history is in the agent's home folder (`~/.claude/projects/<folder slug>/`, `~/.codex/sessions/`). Neither is inside the worktree, so removing one loses no conversation.
- Reading a thread never needs its folder. Continuing it does: the agent process starts in the thread's `cwd` and `session/load` passes that path, and Claude files its history under a name made from it. That is why a worktree is recreated at the same path.

## Project sidebar

Worktrees beside Archived counts linked registrations except the open checkout. Closed sections observe their own project. Open sections also track chat paths across projects, check status and ahead/behind counts, cache conflicting paths by both tips and measure allocated blocks one checkout at a time. Counts run independently of the two scan workers. An unknown size only affects the estimate. Click a row for its newest chat or draft a request to resolve a conflict.

Remove All Merged requires a reachable tip with a commit in the branch reflog. The last entry must be a commit or a completed rebase that kept work beyond its onto commit. Fresh branches, fast-forwards, expired evidence and squash-only merges stay out. Merged means reachable even after a later revert. Match paths with `Git.checkoutKey` and `containsCheckoutKey`, including project and editor paths. Derive the managed folder from the main checkout.

`ListedWorktreeRemoval` checks registration, base, activity and full contents before shutdown and again afterward. Bulk checks both folder and chat terminals, including sessions whose shells changed directory. It never kills terminals or forces removal. Unsaved editor tabs block single and bulk removal. Confirmations check package clones too. Only Git-ignored build folders get an exclusion, and even there keys, certificates, databases and `.env*` names are compared. Single confirmations name unverified local files. Bulk skips them (5 s Git listing, 128 KiB of names, 256 entries, 8 MiB comparison budget). With `--separate-git-dir`, Git can list storage as the main checkout and an identical local file may still cause a skip. Chatless removal uses the same recovery and notes as thread removal. Run `walrus-tests worktree-sidebar` and snapshot `Worktree` and `TerminalMode` with `WALRUS_WORKTREE_LIVE=1`.

## Removing a worktree (the thread stays)

`AppModel.removeWorktree` (the "Remove Worktree…" menu item and palette command, after the sidebar's confirmation), archiving (`removeWorktreesOnArchive`, on unless `config.archiveRemovesWorktree` is off) and the agent tool `finish_agent_worktree remove` all end in `Git.removeWorktreeKeepingThreads`:

- The branch is kept. Staged changes, edits and untracked files are saved to a `walrus-wt-delete-<n>` branch (`Git.removeWorktreeSaving`, which `removeWorktreeKeepingBranch` wraps). Ignored files (build output, dependencies, copied `.env`) are deleted with the folder. So are empty folders, and an intent-to-add entry comes back as an untracked file.
- Inspect device IDs, flags and nested repositories before saving. Git-ignored `.build`, `SourcePackages` and `node_modules` clones need clean raw files, no stash and commits covered by remote-tracking refs or tags. In a bare SwiftPM repositories mirror with exactly `remote.origin.mirror=true` and `+refs/*:refs/*`, all refs count as remote copies. A local ref added by hand is indistinguishable. An index, linked worktrees or reflog-only history block this exception. Empty gitlinks are allowed. Verified tracked package fixtures, SwiftPM’s llbuild schema and a venv’s certifi bundle matching its wheel RECORD are recognized as generated content. Private commits in HEAD's log and `refs/worktree/*` block bulk removal. Single removal anchors them on a recovery branch that survives recreation. Rewrites with no other surviving evidence get the same protection.
- Write local refs under `refs/walrus/removed/<checkout path hash>/` before moving anything. They record `head`, `work`, `index`, symbolic `recovery` and optional `extras` for raw bytes, permissions and history. Delete with `update-ref --no-deref`. Like recovery branches, a mirror push publishes these refs.
- The app and session host share per-checkout locks and a journal beside state. Lock the registration against prune and index/HEAD writes. Rename the folder to a unique sibling, repeat the checks there and move the registration outside Git's worktree list. Until the journal marks the decision committed, undo both moves on failure. Then dispose of just those two folders off the main thread without a deletion timeout. Launch, activation and host restart retry rollback or disposal. Require volume UUID, inode and creation time. Only the live walk uses device numbers. Worktrees offers Try Again and Show in Finder for unresolved records and reports unjournaled folders without touching them. Rollback keeps the checkout parked when its branch is checked out elsewhere or has moved, or when the path has newer notes. A missing folder counts as gone only while its disk is there (`DirectoryID.vanished`). If Walrus had not moved it yet and Git forgot it, or removal was committed, the record clears itself. Otherwise the row stays and offers Dismiss (never while a disk is disconnected), which renames the record to `.dismissed` and touches no checkout. The removal returns if the folder does. Mark a replacement checkout before dropping notes. A committed removal also deletes the branch of a rolled-back checkout, if it is still at the recorded commit. New worktrees may use a path whose old folder is still being cleaned up. A new Git checkout at the old path stays separate. Drop recreation notes after rollback, deletion, discard and fresh checkout. Keep the recovery branch. Never reuse or save a pending checkout. Git has no atomic compare-and-remove. Open descriptors, external ref changes and writers targeting the parked folder can still race the last check.
- `WorktreeRelease` lists every thread working in the checkout (handoffs share it; a subagent that inherited its parent's folder runs inside it). Their agents, drawer tabs and ⌘T terminals are stopped first (via `host/prepareWorktreeRemoval` in bundled builds when the host advertises `SessionHostFeature.worktreeControl`, which refuses without stopping anything when an unloaded hosted session is mid-turn, and cancels host-side `WorktreeSetupRuns` and waits for in-flight `finish_agent_worktree remove` calls), and the user's action refuses while one of them is mid-turn. Drawer tabs, ⌘T companion panes and Terminal UI state are only forgotten once removal succeeds, so a refused removal leaves them intact. Unarchiving a thread while an archive-triggered removal is still stopping its agents calls the removal off. Stopping is not waited for by name: an older session host may run an agent this window never opened, so `CheckoutProcesses.waitUntilEmpty` waits until no process has its working directory in the checkout, and the removal is refused, naming what is left, if something still does or if that couldn't be checked (`lsof` failing never reads as "nothing runs"). `finish_agent_worktree remove` waits the same way and reports removals back to the window through `worktreeRemovedNotices`. It sees working directories only: a process elsewhere that merely has files open in the checkout is not seen.
- Archiving frees a checkout only when no thread still in the list uses it (`WorktreeRelease.onArchive`; an archived thread elsewhere doesn't hold one) and only when Walrus made it (`AppModel.isManagedWorktree`: it is in the project's worktree folder; that is location, not a record, so a worktree the user made inside that folder counts too). A worktree the user made elsewhere, such as one a GitHub item was assigned to, is removed only by "Remove Worktree…". The Archive buttons say "and Remove Worktree" when they will, and saved uncommitted work is always announced with its branch.
- Archiving also frees every subagent worktree under the thread, wherever it is (a spawn records `worktreeBaseSHA`, so Walrus made it even if the worktree location has changed since), then cleans up the subagents' branches (below), including those whose worktree was removed earlier.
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
- a failing `post-checkout` hook doesn’t stop it: Git keeps that checkout, so the work goes back and the hook’s error is reported;
- a `.recreating` file beside the journal marks a recreate until the notes are gone. While it exists the path counts as pending. Recovery, another recreate or a removal finishes it, but only if every file is still the committed or the saved version. Otherwise the recovery branch or commit is named. Recovery waits while Git still works there. A checkout Git never finished (its own `initializing` lock) is moved to `<path>-unfinished-…`, and deleted only if every file is the commit's;
- a removal never overwrites notes whose work wasn’t put back without keeping the branch under `earlier/`, which the next recreate reports;
- a stale registration of the missing folder is cleared only when it is on a branch with nothing staged; one holding staged work or a detached commit (a folder that was moved, not deleted) is refused with what to run;
- the recovery branch is deleted only after the checkout provably holds the same files and the same index, and it is the branch the notes name (one step, never through a symbolic branch, never one checked out somewhere). With the `index` note missing it is kept.

The recovery tree uses raw regular-file bytes, including filtered output and line endings. Recreate restores these and private `0600` permissions. Git keeps the executable bit. Extended attributes, ACLs, other permission details and index flags are outside this backup. A `post-checkout` hook's edits to a tracked file are replaced by the saved version.

A worktree removed by an older session host, or deleted by hand, has no notes: it comes back clean, and any `walrus-wt-delete-<n>` branch made at the time still holds its work.

The recreated checkout is one Walrus just made for this thread, so it gets the project's new-worktree setup again (fork pull requests stay withheld).

## Deleting

`AppModel.deleteThreads` removes the transcript and the worktree (unless another thread still uses it). A user thread's uncommitted work goes to a recovery branch. So does a subagent's, whatever branch it is on, as long as the folder is still its own and nothing runs there; then its branch is cleaned up (below), also when the worktree went earlier. A deleted thread whose worktree was already removed drops its `refs/walrus/removed` notes; the recovery branch stays.

## Subagent branches

A user thread's branch is never deleted. A subagent's (`subagent/…`, a name Walrus made up) goes when its chat is archived or deleted, unless it has unmerged work: `Git.cleanUpSubagentBranch`. `git branch -d` is the wrong test, because it compares with the main checkout's HEAD, while the work was merged into the parent's branch, and a carried baseline is never merged anywhere.

- Deleted when each of its commits is on another local branch or a tag (the baseline snapshot of the parent's edits aside), or when merging it into a branch of a thread above it, or the main checkout's, would change nothing (`git merge-tree`; this is what recognizes a squash or a cherry-pick). That merge runs in an empty scratch repository borrowing the objects, because a merge driver set up in the user's could hide changes. A squash whose lines were edited again since conflicts, so that branch stays.
- Not evidence: recovery branches, remote-tracking refs (`fetch --prune` drops them), symbolic refs, and `git cherry`, which ignores whitespace even inside a string. A name that differs only in case from another branch, or one a rebase or bisect is using, is left alone.
- The deletion writes `refs/walrus/deleted/<branch>-<commit>` in the same transaction, so nothing in the branch's history becomes unreachable, the parent's snapshot included (commits only its reflog had, from an amend, go as with `git branch -D`). `git for-each-ref refs/walrus/deleted` lists them and `git branch <name> <ref>` brings one back. The graph leaves `refs/walrus/` out.
- Two subagent branches can vouch for each other, so they are checked and deleted one at a time.
- Archiving also requires the `head` note under `refs/walrus/removed`, so "Recreate Worktree" makes the branch again.
- `finish_agent_worktree remove` keeps the branch, because the parent may not have merged it yet. With `archiveRemovesWorktree` off, archiving touches neither worktrees nor branches.

Archiving, deleting and `finish_agent_worktree remove` check that the folder is still the subagent's (`Git.isSubagentCheckout`), so a worktree someone later made at the same path is kept. A checkout made for a subagent is marked with a `walrus-subagent` file in its own Git folder, which goes with it; one from before that counts while it is on its branch and no removal of it was noted. A new checkout reusing the name gets an empty mark before stale notes go, so the older chat cannot claim it.

Unmerged work is named, by the same rule: the delete confirmation lists it before anything goes (`Git.unmergedSubagentWork`, read before the dialog opens, given up on after three seconds, and then it says it couldn't check), "Delete Subagent" asks only when there is some, one notification after a delete names the branches kept, and archiving, which can be undone, only posts one notification that opens the chat.

## Checks

`swift run walrus-tests worktree-recreate` (the git round trip), `subagent-branch-cleanup` (which branches go) and `thread-lifecycle` (which checkouts a removal or an archive frees). `WALRUS_WORKTREE_LIVE=1 WALRUS_SNAPSHOT=/tmp/snaps WALRUS_SNAPSHOT_ONLY=TerminalMode swift run Walrus` drives remove, recreate and `archiveThread` (a worktree Walrus made goes, one the user made stays) through a real `AppModel` in a throwaway repo and prints `ok worktree live`; the same area renders the banner (`worktree-removed-chat.png`).

Run `walrus-tests removal-` for interrupted removal and loss cases. Opt in to the hidden APFS test image with `WALRUS_REMOVAL_VOLUMES=1`, the 120,000-file slow cleanup with `WALRUS_REMOVAL_STRESS=1` and the 32-clone timing test with `WALRUS_REMOVAL_PACKAGES=1`. Use disposable repositories only.

For a local layout test, set `WALRUS_REMOVAL_FIXTURE` to a temporary copy under `/tmp` containing SwiftPM’s `repositories` and `checkouts` directories, including Sparkle. The test copies it again and redirects the checkouts’ absolute object paths and origins before exercising removal. Set `WALRUS_REMOVAL_VENV` to a disposable Python environment under `/tmp` to include its installed files. Run `walrus-tests removal-layout`.
