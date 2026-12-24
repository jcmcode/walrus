# AGENTS.md

Walrus is a native macOS (14+, Apple silicon) SwiftUI app that runs coding agents side by side over the [Agent Client Protocol](https://agentclientprotocol.com). SwiftPM only, no Xcode project.

This file holds the rules. How things work is in `agent-docs/`: read the matching guide before changing a subsystem, and put new detail there, not here.

## Git

- The repository owner must be the sole author and committer of every commit. Check that `git var GIT_AUTHOR_IDENT` and `git var GIT_COMMITTER_IDENT` both match the owner first. If unsure, leave the changes uncommitted.
- Never add `Co-authored-by` trailers or credit an agent, bot or collaborator.
- Never push as a collaborator, agent or bot. For a requested push, verify that the remote's credentials belong to the owner. If you can't, leave the push to the owner.
- Every push to `main` publishes a release that installed copies auto-update to. Put `[skip release]` in the commit message to avoid that. Pushes touching only `*.md`, `docs/**` or `.gitignore` don't release.
- The repo is public. Never commit personal data, credentials, private paths, or real account or session IDs. Use synthetic examples, and review the staged diff.
- `.gitignore` is an allowlist. Add a new public file's exact path after reviewing it; never force-add. Keep local agent instructions, session artifacts and raw captures ignored.

## Build and test

```sh
swift build
swift run walrus-tests            # full suite, needs tmux
swift run walrus-tests acp        # suites whose name contains the filter
WALRUS_SNAPSHOT=/tmp/snaps WALRUS_SNAPSHOT_ONLY=Chat,Diff swift run Walrus   # render UI to PNGs, then exit
scripts/bundle.sh [--install]     # build/Walrus.app
```

- Tests are not XCTest. Write `func fooTests(_ t: T) throws` and register it in `Tests/WalrusTests/main.swift`.
- Check UI with snapshots: look at the PNGs, and read the printed `PASS` / `FAIL` / `ok` lines too.
- Put logic in `WalrusCore` when you can. It is the only target the tests cover.

## Don't steal the user's focus

- The user works in other apps while you build. Never bring Walrus to the front: use snapshots, not a normal launch, which also uses the user's real state and config.
- Debug code must not call `NSApp.activate`, `makeKeyAndOrderFront` or `NSRunningApplication.activate`. An on-screen test window stays at `alphaValue = 0` and click-through.
- Use `open -g`, never plain `open`. Don't launch a second Walrus while the user's is running unless they ask. Quit anything you launched.

## Code

- Swift 5 language mode, 2-space indentation, `///` doc comments that explain *why*.
- No variable-height rows in `LazyVStack` / `LazyVGrid`, and no SwiftUI `repeatForever` for long-lived indicators. Both have pinned the main thread ([ui.md](agent-docs/ui.md)).
- Never call the session host synchronously from a view's `body`.
- Isolated runs (`Snapshots.isIsolatedRun`) must not start agents, save config or touch the user's state.
- The app and its session host can be different builds. New host message fields are optional, and a new `SessionAction` needs a `SessionHostFeature`.
- Saved state and config must keep loading: decode new fields tolerantly.
- Never lose a prompt or draft. Insert text with `AppModel.insertIntoComposer`, which never sends.
- Code that writes to the user's repository re-reads its state first and refuses rather than guesses.
- Never modify the user's global agent configs or their own tmux server.
- When a feature, label or shortcut that users see changes, update Settings › Docs (`Views/Settings/DocsContent.swift`) in the same change. Keep it short and plain.

## Guides

| Before changing | Read |
|---|---|
| Tests, snapshots, fixtures, launching, targets, releases | [testing.md](agent-docs/testing.md) |
| Views, scrolling, animation | [ui.md](agent-docs/ui.md) |
| Chat pipeline, session host, quitting | [session-host.md](agent-docs/session-host.md) |
| Drafts, composer keys, find | [composer.md](agent-docs/composer.md) |
| Unified chats | [unified-chat.md](agent-docs/unified-chat.md) |
| Handoffs, switching agents | [handoffs.md](agent-docs/handoffs.md) |
| Shortcuts, panes, unread, notifications | [navigation-notifications.md](agent-docs/navigation-notifications.md) |
| Saved state, workspace layout | [state-layout.md](agent-docs/state-layout.md) |
| Branch graph, switching, merging, rebasing | [git-operations.md](agent-docs/git-operations.md) |
| Diffs, merging, pull requests | [diff-landing.md](agent-docs/diff-landing.md) |
| GitHub screen, creating and editing issues | [github.md](agent-docs/github.md) |
| Install script, first-run setup | [setup.md](agent-docs/setup.md) |
| Worktree setup | [worktree-setup.md](agent-docs/worktree-setup.md) |
| Archiving, deleting, removing worktrees | [worktrees.md](agent-docs/worktrees.md) |
| Terminals, Terminal UI | [terminals.md](agent-docs/terminals.md) |
| Subagents, walrus MCP | [subagents.md](agent-docs/subagents.md) |
| Built-in browser | [browser.md](agent-docs/browser.md) |
| Code editor, Ask Agent, editor context | [editor.md](agent-docs/editor.md) |
| Code map | [code-map.md](agent-docs/code-map.md) |
| File search, external editor | [files.md](agent-docs/files.md) |
| Rambles | [rambles.md](agent-docs/rambles.md) |
| Remote devices (SSH) | [remote-devices.md](agent-docs/remote-devices.md) |
| Status | [status.md](agent-docs/status.md) |
| Token and cost history, model prices | [usage.md](agent-docs/usage.md) |
