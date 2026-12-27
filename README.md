# Walrus

A lightweight native macOS app for working with all your coding agents in one place.

- **One chat for every agent.** Claude, Codex and Antigravity (agy) all run through the
  [Agent Client Protocol](https://agentclientprotocol.com), so they share the same clean chat:
  streaming markdown, thinking, tool calls, inline diffs, plans and permission prompts, with
  model / mode / effort pickers for whatever each agent offers. Add any other ACP agent in Settings.
- **A composer that keeps your words.** Drafts and their attachments survive a quit or an update, ⌘↑ / ⌘↓ recall earlier
  prompts (from the project's other threads too), and queued follow-ups can be edited or removed.
  A prompt the agent never received (Stop, a crash) comes back to the composer, and a failed turn
  offers **Retry last message**.
- **Mention a file.** Type `@` anywhere in a draft, including the first message of a new chat, and press Tab to complete a file path.
- **Find your place.** ⌘F searches the transcript, ⌃⌘↑ / ⌃⌘↓ step between your prompts, and a
  transcript can be copied or exported as Markdown.
- **Projects → threads.** Add repos, start threads per agent, optionally in a fresh git worktree
  that a per-project setup prepares (files to copy, a command to run).
- **Real terminals underneath.** ⌘T (or the top bar's terminal button) opens a terminal beside the
  current chat, in its directory; it belongs to that chat, leaving the screen with it and coming back
  in the same arrangement. ⌘J opens a terminal panel across the bottom of the window, with a Run
  menu for the project's own commands. Live tabs keep their names and selection across restarts.
  If Walrus can’t check which sessions are running, click **Retry** or reopen the panel. Terminals are embedded
  (libghostty, themed to match Walrus; no Ghostty install needed, or opt into your own Ghostty config
  in Settings › Terminal) and backed by tmux on a private `walrus` socket, so they survive restarts.
  Each chat pane has a "Chat | Terminal UI" switch (⇧⌘T) that swaps the chat for the agent's own TUI,
  in the same pane, on the same conversation (`claude --resume`, `codex resume`, `agy --conversation`).
- **Markdown panel.** Clicking a `.md` path in chat opens it (a `notes.md:120` link at that line) in a slide-over panel (⇧⌘M) that covers
  the right column of a split, or sits beside a single session, without touching the layout: tabs,
  Preview / Split / Code views and explicit Save.
- **CSV viewer.** Choose **File → Open CSV File…**, click a CSV link in chat, or select a CSV in the Files
  panel. Drag across cells and right-click for **Explain Selection** or **Check Selection for Issues**.
  Walrus adds the range, source lines and an excerpt to an editable chat draft. **Row 1 labels** includes
  column names in the grid and the question. Click the issue count to jump to uneven rows or malformed quotes.
  The grid accepts comma-delimited UTF-8 files up to 4 MB and previews the first 5,000 rows and 64 columns.
- **Diff panel.** Changed files, unified diffs, stage / unstage / discard by file or by hunk, a
  Working Tree / Branch switch to review everything a worktree branch changed, and line comments or
  **Ask Agent About This Hunk** that land in the composer. The thread's agent can draft the commit message.
- **Landing the work.** Create a pull request from the branch button, see its checks and send the
  failing logs to the agent (PR + CI badge via `gh`), or merge a worktree branch into its base from
  the thread's context menu. Every step shows what it will do first. A merge never pushes, and a
  conflict is refused before your main checkout is touched (needs Git 2.38+).
- **Branch graph.** ⇧⌘Y draws the repository's branches and merges, and works on them: switch or create a
  branch, open one in its own worktree or remove it, merge, and rebase. One review sheet shows the history
  before and after, whether `main` moves, which commits get rewritten, and conflicts before they happen.
  **Undo** takes back the last one. Nothing is pushed. The Git command is always there to copy, or to open in a
  terminal, typed and ready for you to run.
- **Code view.** ⇧⌘M puts the editor beside one of your chats: code in the middle, the
  agent on its right, with **Changes** as the editor's first tab. The sidebar there has icons for Files,
  Source Control (stage, commit, push, pull, merge and a commit graph) and your chats. ⇧⌘⏎ gives the editor the
  whole window, and the status bar still says which agents are waiting for you. Split it into up to four
  panes (⌘\), look at any worktree or switch branches from the Files header, and set its font, size and
  indentation in Settings › Editor.
- **Ask about code.** Select lines in the editor and press ⌘L. Type a question or a change in the card that
  opens there, then ⏎ sends it to the chat beside the code, or ⌘⏎ to a new agent. The file, the lines and
  the right worktree go with it.
- **Files.** ⇧⌘E lists the checkout in the sidebar of Code view, and searches file names or contents. In Agents a file
  opens in a panel beside the chat, to read only, that expands over it; in Code it opens in the editor. Pictures, PDFs
  and SVGs open too, with zoom. File links in chat open at the line they name, ⌘-click opens a
  link in your editor, and **Open in Editor** uses the editor set in Settings › General.
- **Pass things to the agent.** Insert a terminal's recent output or a browser page's console
  errors into the thread's message, attach a screenshot of the page, or pick an element on it. Nothing is sent until you send it.
- **Find what was said.** ⌘K also searches the messages of every chat, in all projects and archived
  ones included, and opens the chat at the one you pick. For a chat in Terminal UI, it shows
  the saved transcript and leaves the terminal running.
- **Usage in the sidebar.** Claude limits (live from the agent), Codex limits (from its local
  session logs, checked at most once a minute in the background). Scheduled CLI probes wait
  until a Walrus window is visible.
- Notifications that say what happened, with **Allow Once** / **Deny** on the banner when it shows
  the whole shell command on one line (with its folder when that isn't the thread's checkout), plus a dock badge, unread dots in the sidebar, a menu bar extra and the ⌘K
  command palette. Click a subagent’s notification to open its conversation.
  Choose which events notify in Settings › Notifications, or mute a single thread.

## Install

> **Beta:** Walrus is in beta until 1.0. Expect rough edges, and please file issues.

Requires an Apple silicon Mac on macOS 14+ and an account with at least one coding agent (Claude
Code, Codex, Antigravity `agy`, Cursor or Grok). Nothing else has to be installed first.

**One line.** Paste this into Terminal. It checks your Mac, lists what is missing (git, tmux,
Node.js 22+ and optionally `gh`) and asks before installing it with Homebrew, offers to install
Claude Code or Codex if you have no agent yet, and installs or updates `/Applications/Walrus.app`:

```sh
curl -fsSL https://raw.githubusercontent.com/jcmcode/walrus/main/scripts/install.sh | bash
```

Pass `--check` to preview without changing anything, `--yes` to install the missing tools without
being asked, or `--skip-deps` to install only `Walrus.app`.
Append flags as `| bash -s -- --check`.

Homebrew needs an administrator account. Without one the installer still works: it installs
Node.js from nodejs.org into `~/.local`, puts Walrus in `~/Applications`, and lists what an
administrator would have to add (tmux, and git if the Command Line Tools are missing). It does the
same for Node.js when Homebrew has no build for your macOS.

**Or the disk image:** download [Walrus.dmg](https://github.com/jcmcode/walrus/releases/latest/download/Walrus.dmg),
open it and drag Walrus to Applications. Walrus isn't notarized by Apple yet, so the first launch
is blocked: open **System Settings › Privacy & Security** and click **Open Anyway** (once).
On first launch Walrus checks for a coding agent, Node.js, git and tmux, and **Set Up Walrus**
lists what is missing; **Install Missing Tools…** runs the same installer for those in Terminal.
Open it again any time from the command palette (⌘K › Set Up Walrus…).

The installer links the global `walrus-subagents` skill folder in `~/.agents/skills` and
`~/.claude/skills` to the copy inside
Walrus.app. A disk image install sets up the link on first launch. App updates then update the
skill even when Walrus is closed. You can turn this off in **Settings › Subagents**.

**From source** (needs the Xcode Command Line Tools):

```sh
scripts/bundle.sh --install   # builds a release Walrus.app into /Applications
```

## Updates

Walrus updates itself from GitHub Releases with [Sparkle](https://sparkle-project.org): it checks
daily and installs updates quietly when you quit (Walrus › Check for Updates… to check now;
Settings › General › Updates to change this).

Closing the window leaves agents running. During an update, a background helper keeps Chat
turns, queued prompts, permission requests, and subagents alive. The new window reconnects
to them automatically. **Quit Walrus** asks first when agents are still working: **Quit** keeps
them running for 10 minutes so you can reopen Walrus and pick up where they are, and
**Stop Agents and Quit** stops them at once. If Walrus isn't reopened in time, they stop.
Terminal UI sessions keep running in tmux.

**Releasing is automatic.** Every push to `main` runs `.github/workflows/release.yml`, which tests,
builds, signs and publishes a release, and installed copies pick it up. Versions are
`<VERSION file>.<commits since VERSION changed>`: edit `VERSION` (e.g. to `0.2`, or `1.0` to leave
beta) to start a new series. Pushes that only touch Markdown or `docs/` don't release, and
`[skip release]` in the commit message skips one.

The workflow signs with the `SPARKLE_PRIVATE_KEY` repo secret, the Sparkle EdDSA key whose public
half is in `scripts/bundle.sh`. Keep a backup of it: without it, installed copies can't be
updated. `scripts/release.sh [X.Y.Z] [--dry-run]` does the same release by hand, signing with the
key in your login keychain.

## Projects

Each project is its own space with its own split layout. The switcher at the top of the
sidebar shows the active project and lists every project with live activity (running agents,
threads waiting on you, unread notifications); the sidebar lists only the active project's
threads (toggle "All projects" for the grouped view). Switching is instant and never stops the
other projects' agents, terminals or TUIs. Opening a thread from another project (palette,
notifications, menu bar) switches to that project first; dragging one onto a pane is refused.
Right-click a project to pick its color or its default agent, rename it, move it up or down,
or edit its **New Worktree Setup…**. **Remove Project…** keeps the checkouts and removes
Walrus skill copies, saving edits and script output separately.

Click the server icon under a project’s chats and choose **Add Server…**.
Enter a command or Streamable HTTP URL, or use **Paste JSON** to review an `mcpServers` list.
**Test** runs the command or contacts the URL immediately, so use only servers you trust.
Keep secrets in environment variables or headers. Click a server to edit or remove it.
By default all agents in this project get it on their next chat or subagent start. You can
pick agents, share across projects and switch it off per project. Separate projects can use
the same server name. Walrus relays URLs for agents that only accept commands. Terminal UI
supports Claude, Codex and Antigravity. For other agents, use Chat. If an entry is damaged,
**Show File** reveals the list in Finder. Fix the entry and click **Reload**.

Drop a skill folder, ZIP, `.skill` or Markdown file on the book icon under a project’s chats, or click
it and choose **Add Skill…**. Review its
files before adding it. Agents can run scripts. The skill starts in this project only.
Right-click it to choose projects, including **All Projects** for future projects, or show
the original in Finder. Folders added directly to the library start off everywhere.
Walrus puts a Git-ignored copy in the project and its worktrees. Existing skills win.
If you change a file Walrus placed, **Keep As Original** saves your edits to the library.
**Discard** restores the library version. Switching off takes the copy out of the agent’s
skill folders. **Show Saved Files** opens edited copies and script output. Output returns
when you switch the skill back on. Agents in a nested project can also read skills from
a parent project. **Choose Projects…** points out where this can happen.
If another worktree has its own skill with the same name, Walrus pauses placement across
that repository so Git can see your files. Open chats pick up changes in their next session.

Right-click a thread to pin it to the top of its project or mute its notifications. The sidebar
filter (⇧⌘F) also finds archived threads, and **Delete All Archived…** clears them in one step.
⌘N opens a new chat, where you pick the agent and model and can switch them later. ⇧⌘N starts an
agent session instead, which keeps the agent you pick first; Settings › General swaps the two.
The New Agent Session sheet remembers the model, effort and mode you last chose for each agent, and
names a new worktree's branch from your first message when you leave the name empty.

The switch at the top of the sidebar moves between two views. **Project** is one project with its
chats. **Threads** (⇧⌘K) shows every project's sessions at once, and the sidebar lists your
projects so you can narrow it to one. An amber count on the switch says how many wait for you.

See sessions as a board or as a list by project, and filter them by title, branch, agent or
project. The board's columns are Needs you, Working, Ready and Done. Cards follow each session's
live status: errors count as Needs you, and archived threads as Done. Drag a card to another column
to keep it there, or choose **Follow Live Status** in its menu to undo that. With one project
selected you can also drag cards into your own order. Click a session to open it in its project.
Moving cards never archives or restores a thread.

Press ⌃⌘S to collapse the sidebar to a strip of agent logos. A line separates projects, and a
tinted band ties each group’s threads together. Hover over a logo for the full thread name,
project, group, and worktree details. Click it to open that thread in its project.

Click the branch icon under a project’s chats to see each checkout’s
approximate disk use and merge state. Click a row to open its newest chat. For conflicts,
**Ask Agent to Resolve…** drafts a request you can edit before sending. **Remove All Merged…**
lists clean, idle worktrees in the project’s worktree folder for review. It skips checkouts
with ignored local files it can’t match to the main checkout, such as a changed `.env`.
Unsaved editor tabs block removal. Chats and branches stay. Removal deletes ignored files,
including build output. Check the local files named in a single worktree’s confirmation.
Walrus checks for private package changes and worktree-only commits before removal.
It recognizes SwiftPM mirrors, clean dependency clones and ignored Python virtual
environments. Keep personal commits outside package-manager mirrors, where Walrus
treats every ref as a remote copy.
It saves edits and private commits on a recovery branch and resumes interrupted cleanup
at launch and when Walrus becomes active. If cleanup stalls, use **Show in Finder**
and **Try Again** under Worktrees. “Merged” describes branch history, so a later revert still counts as merged.

## Remote devices

Agents can run on another machine you reach over SSH, such as a VPS, and they **keep working when
you close your laptop** or quit Walrus. Open it again and the chat is there, still running or done.
This is new and off until you turn it on in **Settings › Devices**.

- **Set up:** add a device with `user@host`, an alias from `~/.ssh/config`, or a pasted `ssh …`
  command, and confirm its key. The server needs an agent's CLI, signed in there. Walrus puts the
  rest in `~/.walrus` on the server, including Node.js if it has none. It signs in with your SSH keys
  and stores no passwords.
- **A project that is only there:** **Add Remote Project…** and pick its folder.
- **A project you also have here:** right-click it and choose **Copies on Devices…**. An empty folder
  on the server is filled from this Mac, with no GitHub sign-in needed. Then choose the device when
  you start a chat. Each task gets its own branch and worktree there, so agents on both machines
  never edit the same files, and **Bring Branch to This Mac** fetches the commits for you to merge.
- **Subagents:** agents here can send tasks to a device too, and merge what comes back.

Ignored files such as `.env` aren't copied. Files, changes, terminals and the built-in browser don't
reach devices yet. A message queued behind a running turn is sent when your Mac is back.

## Handing a chat to another agent

Choose **Thread → Hand Off to Agent…**, right-click the thread in the sidebar, or search for “hand off” in ⌘K.
Pick a summarizer with a read-only mode and a receiving agent. **Prepare Handoff** takes a snapshot of the
chat and asks the summarizer for the goal, decisions, relevant files, and remaining work. You can edit the
brief before sending it as the first prompt in a new thread. The source chat stays available.
If Walrus cannot confirm delivery, the receiving thread’s composer keeps the edited brief for you to retry.

Use the same folder to keep working with staged, unstaged, and untracked files. A fresh worktree starts
a new branch at the source checkout’s current commit. Select **Include uncommitted changes** to copy
tracked edits and non-ignored untracked files into its starting commit. For a Terminal UI thread, switch
back to Chat first. The handoff uses the conversation visible in Chat.

## Arranging sessions

Drag a session from the sidebar to an edge of an open session to split the workspace left,
right, above, or below. Drag a pane header onto another pane to rearrange it. A center drop
swaps two open panes or replaces the target with a session from the sidebar. Drag the dividers
to resize panes. Closing a pane keeps its session in the sidebar.

Drag sessions up or down within their project to set a custom sidebar order. Walrus restores
the order, split sizes, and active pane when you reopen the app.

Open the **…** menu above the chat list, choose **New Group…**, give it a name, and check the threads you want to include. To add more
later, click **Add Threads…** in the group. A group can include sessions from different
worktrees in the same project. Its **…** menu lets you rename it, remove members, or move
the whole group up or down. Removing a group keeps its sessions in the sidebar.

You can also drag sessions into a group, drop one onto the **New Group** target that appears above
the list or onto the center of another
ungrouped session to create a group, and drag a group’s heading to reposition it.

## Keys

| Key | Action |
| --- | --- |
| ⌘N / ⇧⌘N | New chat / new agent session |
| ⌘O | Add project |
| ⌘K | Command palette |
| ⌘P | Go to File in the active chat’s checkout. Switch between files and all commands with ⌘P and ⌘K. |
| ⇧⌘K | All open threads / back to the project |
| ⌘T | New terminal beside the current chat (a project terminal without one) |
| ⌘J | Open the terminal panel, move into it, or hide it |
| ⇧⌘T | Switch thread between Chat and the agent's Terminal UI |
| ⇧⌘D | Toggle changes (a tab of the editor in Code view) |
| ⌘. | Stop |
| ⇧⌘E | Files in the sidebar of Code view, or put the sidebar away |
| ⌃⇧G | Source Control in the same sidebar |
| ⇧⌘M | Switch between Agents and Code |
| ⌘1–9 | Jump to thread, in sidebar order |
| ⌃Tab / ⌃⇧Tab | Next / previous thread (a text field other than the composer keeps the key) |
| ⇧⌘J | Next thread needing attention (permission prompts, then errors, then unread), opening a waiting subagent |
| ⌃1–9 | Switch to project N |
| ⇧⌘] / ⇧⌘[ | Next / previous project |
| ⌥⌘→ / ⌥⌘← | Focus next / previous pane |
| ⇧⌘⏎ | Zoom the active pane, or maximize the editor in Code view |
| ⌘\ | Split the editor |
| ⌃⌘→ / ⌃⌘← | Next / previous editor pane |
| ⌘+ / ⌘− / ⌘0 | Editor text size, while the editor has the keyboard |
| ⌘W | Close the active pane of a split (asks before ending a running process; a chat keeps running), the editor's tab in Code view, else the window |
| ⌘F | Find in the transcript, including command output and deleted lines (⌘G next, ⇧⌘G previous while the find bar is open) |
| ⇧⌘F | Filter threads |
| ⌃⌘↑ / ⌃⌘↓ | Previous / next prompt in the transcript |
| ⏎ / ⇧⏎ | Send / newline (⏎ / ⎋ answer a permission prompt when the composer is empty) |
| ⌥⌘⏎ | Always allow, for a pending permission prompt with the composer empty |
| ⌘↑ / ⌘↓ | Older / newer prompt in the composer |
| ⇧Tab | Next permission mode (never onto full access) |

## Configuration

`~/.config/walrus/config.json` (also editable in Settings): agents (ACP command, env, resume
commands), default agent, worktree location, notifications, chat font size, external editor
(`externalEditor`: an app name or a command such as `zed {path}:{line}`). App state lives in
`~/Library/Application Support/walrus`.

Turn on **Settings › Island** to see active sessions across projects at the top of the primary
display. Click the island to review a permission request, message a session, or open the New Thread
sheet. The island follows the theme and accent selected in **Settings › Appearance**.
A finished turn appears for eight seconds and stays in the expanded list for five minutes.
The island is off by default. This example enables it in `config.json`.

```json
{
  "island": { "enabled": true, "showCompletions": true, "showWhenIdle": false }
}
```

## Development

```sh
swift build
swift run walrus-tests            # test runner (no Xcode needed)
swift run acp-smoke claude "Reply with just OK" --cwd /some/repo
```

The original terminal UI version is preserved at tag `tui-v0`.
