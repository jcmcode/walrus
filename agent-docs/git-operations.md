# Git operations

Read this before changing the branch graph's actions, the review sheet, or anything that switches, merges, rebases, or adds and removes checkouts.

Every operation goes through one review: `AppModel.reviewGitOperation(_:project:cwd:)` opens `GitOperationSheet` (mounted in `RootView`), whoever asked: the branch graph's panel and menus, the checkout switcher in the graph, ⌘K, the rail's branch menu or the sidebar's "Merge Branch into Base…". Don't add a second confirmation. The one exception is a worktree a chat owns, which keeps the removal dialog in [worktrees.md](worktrees.md).

## Plan, run, undo (WalrusCore/Git)

- `GitOperation` names what is asked. `Git.planOperation` only reads the repository and returns a `GitOperationPlan`: the folder it runs in, before and after pictures, consequences, warnings, conflicts, a blocker with one way forward, and the equivalent command. It is called again just before running, and **an unequal plan runs nothing** and is shown again. So a plan must be deterministic: no current date, no unordered output.
- `plan.operation` is normalized (full commit IDs, `fastForward` false where it can't apply). Run that, not the request.
- The folder isn't always the one on screen. Merging into `main` runs where `main` is checked out, a rebase where the branch is. A branch that is open nowhere is a blocker that offers to switch first.
- Ids starting `preview:` are commits that don't exist yet. They must never reach git or the pasteboard.
- `main` is always the first consequence, so people learn where to look. Say in words what the picture shows; never by color alone.
- Conflicts are predicted (`git merge-tree`, once for a merge and once per commit for a rebase). Walrus never starts a merge or rebase it knows will conflict and doesn't leave one half done. The request to an agent goes into its composer and is never sent. For X into `main`, the agent merges `main` into X in X's folder, so `main` is never left conflicted.
- `Git.runOperation` checks everything again itself under the `walrus-merge.lock`, and works from the commits in `plan.tips`, never from short names (a tag called `main` wins over the branch).
  - A merge commit goes through `Git.mergeIntoBase` ([diff-landing.md](diff-landing.md)).
  - A rebase is the real `git rebase` with the options that change its shape pinned off (`--no-update-refs`, `--no-autostash`, `--no-rebase-merges` and so on), because the user's config can turn each on. The user's hooks run. A failure is aborted, and the result is checked to be back where it was. The abort resets every file, so it is the one failure left unfinished when something edited or staged a file meanwhile (`editsSinceStop`), and the message says so.
  - Edits hidden from `git status` (`assume-unchanged`, `skip-worktree`) refuse a merge or rebase up front (`Git.hiddenEdits`).
  - Git silently overwrites ignored files (`.env`) in a merge, rebase or `reset --keep`. Files in the way are looked for first, in every intermediate commit of a rebase too, and under another spelling on a disk that ignores case.
  - Submodules keep the commit they have checked out, as with Git's own commands, so one that is out of step isn't an edit (`submoduleIsAt`).
- Undo (`GitUndo`) is for the last operation only: `reset --keep` to the old commit, refused once the branch has moved, something is staged, or a remote has the new commit. The old commit is kept from garbage collection by `refs/walrus/undo/<hash of the folder>`. `GitGraph.load` leaves `refs/walrus/*` out.
- Nothing here pushes, fetches or stashes.

## In the app (`Landing/AppModel+GitOperations.swift`)

- `gitOperationBlocker` is Walrus's own objection: an agent working in the folder, Terminal UI, a commit or push running. A chat's worktree keeps its branch (recreating it depends on `ThreadInfo.branch`), so switching there is refused, but a merge or rebase is fine. The check is repeated after every wait.
- Graph removal checks the same inventory and ignored files as Worktrees. Unsaved editor tabs block it. The runner holds the checkout lock through journaled removal. The displayed Git command is only a manual equivalent.
- Hold `switchingCheckout` while HEAD can move. Unsaved editor files are saved first, through the editor's own conflict check.
- A rebase, or merging the base branch in, moves `worktreeBaseSHA` for the chats in that folder (`ReviewStart.swift`). Otherwise the Branch view would show `main`'s commits as the chat's work. Undo puts it back.
- Afterwards `gitRevision` changes and an open graph reads again quietly. Set `gitOperationOutcome` in the same turn, or the new commit isn't selected.
- "Open in Terminal" types the command into a **new** terminal and never presses Return (`Tmux.type`, which refuses newlines and control characters).

## Checks

`swift run walrus-tests git-op` (plans against real repositories, running, undoing). `WALRUS_GIT_OPS_LIVE=1 WALRUS_SNAPSHOT=/tmp/snaps WALRUS_SNAPSHOT_ONLY=TerminalMode swift run Walrus` merges, rebases and undoes through a real `AppModel` in a throwaway repository and prints `ok git operations live`. `WALRUS_SNAPSHOT_ONLY=GitGraph` renders the graph and every state of the sheet.

## Folders and terminals

Every operation that moves HEAD goes through `moveHead`, which refuses a commit that lacks the folder of a project open in Walrus (`requireProjectFolder`): Git would remove it. Removing a folder first closes its own terminals that sit at a prompt; one with something running refuses the removal and is named. The rail's Pull goes through `AppModel.pull`, because it moves HEAD too.
