# GitHub screen and issues

Read this before changing the issue list, the issue editor or how either talks to `gh`. Pull requests are in [diff-landing.md](diff-landing.md).

- The poller (`AppModel.refreshGitHub`) lists open issues and pull requests with `gh` and caches them per project. The list is minutes old at worst, so nothing that writes may trust it.
- The editor (`GitHubIssueSheet`, opened through `AppModel.githubIssueEditor`) creates issues and edits the title, description, labels and assignees. All its logic is in `GitHubIssues` (WalrusCore), whose `gh` runner the tests replace. No test, snapshot or check may write to GitHub.
- Writes use `gh api` with a JSON body, not `gh issue create` / `edit`: their `--label` splits names on commas. The host and repository are always given. An existing issue's come from its own address; a new one goes where `gh repo view` says, the repository the list came from, and the sheet names it.
- `GitHubIssueEdit` holds the issue as it was and as typed. A save reads the issue again, sends only the changed fields, and applies label and assignee changes to GitHub's current ones. If the title or description changed on both sides nothing is written: the sheet says so, and only the next save replaces GitHub's text. A stored draft keeps its old `original` until then, so reopening it warns again.
- GitHub silently drops labels and assignees from an account without triage access, so the sheet hides them for one.
- A write that times out may have happened. The message says to check first, and nothing retries by itself.
- Unsent text is saved on every edit (`GitHubIssueDraftStore`, one draft per project and issue) and forgotten once GitHub has it. Create and Save are ⌘↩ only, so a stray Return can't publish.
- The saved issue comes back in GitHub's reply and goes straight into the list. A poll that started before the save would undo that, so `githubWrites` is applied on top of its result.
