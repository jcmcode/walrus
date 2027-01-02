import Foundation

/// `text` is a single short paragraph with inline Markdown.
struct DocEntry: Identifiable, Hashable {
  let title: String
  let text: String
  var id: String { title }

  init(_ title: String, _ text: String) {
    self.title = title
    self.text = text
  }
}

struct DocTopic: Identifiable {
  let title: String
  let symbol: String
  let entries: [DocEntry]
  var id: String { title }

  init(_ title: String, symbol: String, entries: [DocEntry]) {
    self.title = title
    self.symbol = symbol
    self.entries = entries
  }

  static func search(_ query: String) -> [DocEntry] {
    let wanted = SettingsSearch.words(query)
    guard !wanted.isEmpty else { return [] }
    var hits: [(id: DocEntry, score: Int)] = []
    for topic in all {
      for entry in topic.entries {
        if let score = SettingsSearch.score(wanted, in: [(entry.title, 6), (topic.title, 3), (entry.text, 1)]) {
          hits.append((entry, score))
        }
      }
    }
    return SettingsSearch.ranked(hits)
  }

  static let keyboardShortcutsTitle = "Keyboard shortcuts"

  /// Name buttons and settings exactly as the app does; keep each answer to a few plain sentences.
  static let all: [DocTopic] = [
    DocTopic("Getting started", symbol: "sparkles", entries: [
      DocEntry("What is Walrus?", "A Mac app that runs coding agents side by side. It uses agents installed on your Mac, such as Claude Code or Codex, with your own accounts."),
      DocEntry("Install what’s missing", "Press ⌘K and choose **Set Up Walrus…** to see what your Mac needs. **Install Missing Tools…** opens Terminal and asks before installing anything."),
      DocEntry("Add a project", "Press ⌘O and choose a folder, or drop a folder on the sidebar."),
      DocEntry("Start your first chat", "Press ⌘N, then type what you want and press ⏎. Pick the agent and model at the message box."),
      DocEntry("Turn agents on or add your own", "Use the switches in **Settings › Agents**. For another agent that supports the Agent Client Protocol, click **Add Agent**, enter its **Chat command**, then click **Test**."),
    ]),
    DocTopic("Chats", symbol: "bubble.left.and.bubble.right", entries: [
      DocEntry("Unified chat or agent session?", "A unified chat lets you switch agents later. An agent session keeps the agent you pick first. ⌘N and ⇧⌘N start one each; **Settings › General** chooses which is which."),
      DocEntry("Change agent, model or permissions", "Use the menus at the message box. Switching agents works only in unified chats, and the new agent gets a text record of the chat. ⇧Tab steps through permission modes, skipping full access."),
      DocEntry("Answer a permission prompt", "With the message box empty, press ⏎ to allow or ⎋ to deny. ⌥⌘⏎ always allows, when the agent offers that. If you have scrolled away from the request, the first press shows it and the next one answers. A plan is shown formatted; **Show source** shows its exact text."),
      DocEntry("Approve everything in a chat", "On a permission request, click **Approve all for this session**. It allows everything waiting and later requests in that chat. Plans still wait for you. To stop, click **Ask me again** above the message box. Switching to a read-only mode or restarting the agents’ background process also stops it."),
      DocEntry("Send while the agent is working", "Press ⏎ to queue a follow-up. You can edit or remove queued messages, and some agents let you send one right away."),
      DocEntry("Retry an unsaved message", "If Walrus can’t save a message for sending, it stays in the chat or island. Wait a moment and try again. If it keeps happening, check your disk space or shorten the message."),
      DocEntry("Attach files and reuse prompts", "Drop or paste files and images into a chat, click **+**, or choose **Thread › Attach Files…**. In an empty message box, press Delete once to remove the last attachment. Press ⌘↑ or ⌘↓ to bring back earlier prompts, also in a new chat. What you were writing comes back after the newest one, or once you send. The arrow under a message you sent puts its text and files back in the message box. Unsent drafts are saved, even if you quit."),
      DocEntry("Mention a file or complete a command", "Suggestions appear only in the message box you’re typing in. Type @ and part of a local file name, then press Tab to fill in the path. Type / at the start of a message to see the agent’s commands. Use ↑ and ↓ to pick one."),
      DocEntry("Stop, retry, search or export", "Press ⌘. in the active chat to stop. If the agent hasn’t stopped after 5 seconds, press it again to force it. After a failed turn, click **Retry last message**, which may repeat work already done. Messages queued behind it go back to the message box. ⌘F searches the chat, including command output and deleted lines. **Thread › Export Transcript…** saves it."),
      DocEntry("Chat also open in the Codex app?", "Keep going in Walrus. It continues in a copy with the full history, and the original stays in the Codex app. Later messages in one don't show up in the other."),
      DocEntry("Hand work to another agent", "Choose **Thread › Hand Off to Agent…**. Pick the agents and click **Prepare Handoff**. Edit the summary, then click **Start Thread**."),
    ]),
    DocTopic("Projects and threads", symbol: "folder", entries: [
      DocEntry("Switch projects", "Use the project switcher at the top of the sidebar, ⌃1 to ⌃9, or ⇧⌘] and ⇧⌘[. Agents in other projects keep running."),
      DocEntry("See all your threads", "**Project** shows one project’s chats. **Threads** lists open threads from every project, newest first. Press ⇧⌘K to switch between them."),
      DocEntry("Organize threads", "In **Project**, right-click a thread to **Pin** it or **Move to Group**. Drag a group’s header to move the group."),
      DocEntry("Archive or delete?", "Right-click a thread. Archiving hides it and keeps the transcript, so you can restore it from **Archived**, the box icon under the project’s chats. It also stops the chat’s agent, except one in **Terminal UI** whose conversation Walrus couldn’t reopen. Deleting removes the transcript for good. Either can also remove its worktree."),
      DocEntry("Find an old thread", "Press ⇧⌘F to filter the sidebar. It searches archived threads too."),
    ]),
    DocTopic("Worktrees", symbol: "arrow.triangle.branch", entries: [
      DocEntry("What is a worktree?", "A separate copy of your project on its own git branch. Agents can work in parallel without changing each other’s files or your main folder."),
      DocEntry("Start a chat in a worktree", "In a new chat, choose **New worktree** instead of **Local**. In an agent session, turn on **Isolate in a git worktree**. Both let you pick which branch to start from (defaulting to the current HEAD); merging and pull requests still target the repository’s main branch. The project must use git."),
      DocEntry("Set up new worktrees", "Right-click a project and choose **New Worktree Setup…** to copy files such as `.env` and run a command such as `npm install`. The agent doesn’t wait for the command to finish."),
      DocEntry("Check worktrees", "Click the branch icon under a project’s chats for size, merge status and conflicts. **Remove All Merged…** lets you review idle, merged checkouts. It skips unsaved edits, changed skill files and unmatched local files. **Ask Agent to Resolve** opens a draft."),
      DocEntry("Interrupted removal", "Walrus tries again at launch and when you return. Use **Show in Finder** in Worktrees to inspect a blocked folder. Check the notification, then choose **Try Again**. **Dismiss** appears when the folder is gone. It forgets the removal and deletes no files. If the disk is missing, connect it. Use **Disk Gone?** only if it was erased, replaced or lost."),
      DocEntry("Free up disk space", "Right-click a thread and choose **Remove Worktree…**. The chat, branch and uncommitted changes are kept, but ignored files are deleted. Changed skill files are saved in **Skills**. If something is still running there, Walrus asks before stopping it. **Recreate Worktree** brings it back."),
      DocEntry("What archiving does to a worktree", "Archiving also removes a worktree Walrus made, unless another thread is using it. You can turn this off in **Settings › General**."),
      DocEntry("Bring the work back", "Right-click the thread and choose **Merge Branch into Base…**, or create a pull request. Both are covered under **Changes and Git**."),
    ]),
    DocTopic("MCP Servers", symbol: "server.rack", entries: [
      DocEntry("What is an MCP server?", "A program on your Mac or a service on the web that gives agents extra tools. For example, a server could let your agent look up a library’s documentation. Only add servers you trust."),
      DocEntry("Add an MCP server", "Click the server icon under a project’s chats, then **Add Server…**. Give it a name and enter a **Command** or **URL**. If you copied a server configuration, click **Paste JSON** to review it. Put secrets in environment variables for a command or headers for a URL. **Test** runs the command or connects to the URL right away."),
      DocEntry("Choose projects and agents for a server", "All agents in **This Project** get the tools in new chats. Choose **All Projects** to share them, or turn off **All agents** to pick agents. Use the switch in **MCP Servers** to turn a server off for just this project."),
      DocEntry("Use a server in Terminal UI", "Claude, Codex and Antigravity can use these tools in **Terminal UI**. For other agents, use **Chat**."),
      DocEntry("Edit or repair a server", "Click its name to edit or remove it. Open chats pick up changes in their next session. If Walrus can’t read an entry, click **Show File** to find it in Finder. Fix the file, then click **Reload**. Use **Clean Up Missing Projects…** to remove servers left behind by projects you removed."),
    ]),
    DocTopic("Skills", symbol: "book.closed", entries: [
      DocEntry("What is a skill?", "A folder of instructions for a task. An agent loads them when it needs them. The instructions are in a file called `SKILL.md`. The folder can also contain scripts or reference files. Agents can run the scripts, so only add skills you trust."),
      DocEntry("Add a skill", "Click the book icon under a project’s chats, then **Add Skill…**, or drop a folder, ZIP, `.skill` or single Markdown file onto the icon. For a collection, choose one skill by folder. Review the files before adding them. Walrus puts a copy in the project that Git ignores."),
      DocEntry("Share a skill", "A skill starts in this project only. Right-click it and click **Choose Projects…** to pick other projects or **All Projects**. New chats pick up changes. A project inside another folder can also use that folder’s skills."),
      DocEntry("Turn off a skill", "Use its switch in **Skills**, then start a new chat. An amber dot means there’s something to check. Files its scripts made come back if you turn it on again."),
      DocEntry("Keep edits or find saved files", "If you edit the project copy, **Keep As Original** saves your edits for every project using the skill. **Discard** restores the original or removes the copy if it’s turned off. After turning a skill off or removing a worktree, use **Show Saved Files** to find files its scripts created."),
    ]),
    DocTopic("Window and panes", symbol: "rectangle.split.2x1", entries: [
      DocEntry("Split the window", "Drag a chat from the sidebar to an edge of an open one. Drag a pane’s header to rearrange panes, or drag the dividers to resize them."),
      DocEntry("Focus, zoom or close a pane", "Press ⌥⌘← or ⌥⌘→ to move between panes and ⇧⌘⏎ to zoom one. ⌘W closes the active pane of a split; the chat keeps running and stays in the sidebar."),
      DocEntry("Close or hide the chat in Code", "The chat’s header has both. The hide button at its right end tucks it into the right-hand bar, where one click brings it back. The ✕ closes it: its agent keeps working and the chat stays in the list. Stop it from the header’s **⋯** menu."),
      DocEntry("Switch between Agents and Code", "Use **Agents** and **Code** above the sidebar, or press ⇧⌘M. **Code** puts the editor beside one chat, and ⇧⌘⏎ gives the editor the whole window. Your split is still there when you go back to **Agents**."),
      DocEntry("Collapse the sidebar", "Press ⌃⌘S or click the sidebar button at the top left."),
      DocEntry("Find anything quickly", "Press ⌘K for the command palette. Type to find a chat, message, file, issue or pull request, or to run a command."),
      DocEntry("Search messages across chats", "Press ⌘K and type words you remember. **Messages** shows matches from all projects, including archived chats. Click a match to open the chat at that message. In **Terminal UI**, the saved transcript opens and the terminal keeps running. Use ⌘F inside a chat for command output."),
    ]),
    DocTopic("Files and editor", symbol: "doc.text", entries: [
      DocEntry("Find and open files", "Press ⌘P to go to a file by name in the folder you are working in. Switch between ⌘P and ⌘K to keep your search. If Walrus can’t list files and there are no matches, press Return to retry. Press ⇧⌘E for the file list, where you can filter by name or search inside files. It is the folder icon in the sidebar of **Code**."),
      DocEntry("Use the Code sidebar", "In **Code**, the icons down the left edge of the sidebar pick a tool: **Files** (⇧⌘E), **Source Control** (⌃⇧G) and **Chats** (⇧⌘K). A number on an icon counts changed files, or chats waiting for you. Click the open tool’s icon again to put the sidebar away. The icons stay."),
      DocEntry("Read a file beside a chat", "In **Agents**, a file you open appears in a panel on the right, to read only. Drag its edge to resize it, or click the arrows to expand it over the chat. Esc goes back. **Open in Code** opens it in the editor."),
      DocEntry("Edit a file", "Go to **Code** (⇧⌘M), open a file and type in the editor. Nothing is written until you save with ⌘S. With the keyboard in the code, press ⌃G to go to a line (such as `42` or `42:10`) and ⌥⌘F to find and replace."),
      DocEntry("Open several files side by side", "Press ⌘\\ to split the editor, or use the split button on its tab bar. There is room for four panes, and the same file can be in two. Drag a tab along a tab bar to reorder it, or drop a tab or file from **Files** at a spot in a bar. Drag to a side of a pane to split it there, to the very edge of the editor for its whole height or width, or to the middle to open it in that pane. Drag a chat onto the editor to show it beside the code. ⌃⌘← and ⌃⌘→ step between panes. The **×** on a pane’s tab bar closes the pane and moves its files to the one beside it."),
      DocEntry("Change the editor’s font and size", "Open **Settings › Editor** for the font, size, line height, wrapping, tabs and what happens on save. In the editor, ⌘+ and ⌘− change the size and ⌘0 puts it back."),
      DocEntry("Ask about selected code", "Select lines, press ⌘L and type a question or change. ⏎ sends it to the chat named in the card, ⌘⏎ to a new one. The file is saved first so the agent sees your edits. **Explain**, **Review**, **Fix** and **Write Tests** ask in one click, and are in the right-click menu too."),
      DocEntry("Hand code off as a new task", "Click **Hand Off as New Task…** in that card. Say what to do, pick the agent, and choose this checkout or a new worktree. You see what is sent before it starts."),
      DocEntry("Use your own editor", "Choose one in **Settings › General** under **Open files in**. Then ⌘-click a file link in chat, or right-click a file, thread or project and choose **Open in External Editor**."),
      DocEntry("Errors and autocomplete", "Click the lightbulb beside the language name at the bottom of the editor, then **Turn On for This Project**. Only do this for code you trust, since it can run the project’s build scripts. A language server must be installed. When it is on and the keyboard is in the code, press ⌥⇧F to format, F12 to go to definition and ⌃- to go back."),
      DocEntry("Markdown, CSV, pictures and notes", "Pictures and PDFs open like any file. In **Code**, markdown opens with **Preview**, **Split** and **Code** views (⇧⌘P cycles them). The preview of a file joins wrapped lines; end a line with two spaces to break it. To start a markdown file, choose **File › New Markdown File** or **Tools › Markdown File** at the top right. In a CSV, select cells and right-click to ask an agent about them. Press ⌥⌘N for a new note."),
    ]),
    DocTopic("Changes and Git", symbol: "plusminus", entries: [
      DocEntry("Use Source Control", "Press ⌃⇧G, or click the branch icon in the sidebar of **Code**. Stage files, type a message and commit. Switch branch from the button at the top. Pull, push, fetch, merge, rebase and pull requests are below the commit button and in the **…** menu. Merges and rebases show a review first. **Graph** at the bottom lists recent commits; right-click one for more actions."),
      DocEntry("Review changes", "Press ⇧⌘D to see changed files and diffs. In a worktree, switch from **Working Tree** to **Branch** to see everything since it branched off, and mark files **Viewed** as you review them (a mark clears automatically if that file’s diff changes)."),
      DocEntry("Switch branch or worktree", "Click the folder name above the file list. Pick a worktree to look at its files, or a branch to switch this checkout to it. Walrus refuses while an agent is working there. A worktree made for a chat keeps its branch."),
      DocEntry("Stage, discard and commit", "Stage or discard whole files or single hunks. Type a commit message, or click the sparkles button to have the chat’s agent write one, where that agent supports it. **Stage All** and a commit of everything leave out skill copies Walrus added. If **Check the skill files** appears, it names skills to look at yourself."),
      DocEntry("Ask about a change", "Right-click a hunk and choose **Ask Agent About This Hunk**, or comment on a line. The text goes into the message box and is not sent until you send it."),
      DocEntry("Create a pull request", "Click **Branch** in the right-hand bar, then **Create Pull Request…**. Unsent text is kept as a draft, and a single-commit branch prefills its description. Click **Draft with <Agent>** to draft the title and description from the branch diff. Once it exists, **Checks** shows CI results with refresh and **Send Failures to Agent** adds the failing logs to your message. Needs the `gh` tool."),
      DocEntry("Merge a worktree branch", "Right-click the thread and choose **Merge Branch into Base…**. The review sheet shows what it does first, with an opt-in checkbox to archive an idle worktree chat after a successful merge. Your main checkout must be clean and on the base branch. It never pushes, and refuses if there are conflicts."),
      DocEntry("Issues, PRs and branch graph", "Press ⇧⌘G for GitHub issues and pull requests, where you can create and edit issues, and **Assign to Agent…** starts work on one. Press ⇧⌘Y for the branch graph."),
      DocEntry("Switch, merge and rebase", "Press ⇧⌘Y for the branch graph, then select a branch or right-click it. You can switch, create a branch or worktree, merge and rebase. A review sheet shows the history before and after, and nothing runs until you confirm. **Undo** takes back the last one. The Git command is there to copy or open in a terminal."),
      DocEntry("See how the code connects", "Press ⌥⌘Y for the code map. It shows what uses each folder, file, function or type, and what it uses. In a big file, functions next to each other can share a box: double-click it to see them. It reads Swift, TypeScript, JavaScript, Svelte and Vue, and never runs your code."),
    ]),
    DocTopic("Terminal", symbol: "terminal", entries: [
      DocEntry("Open a terminal", "Press ⌘T for a terminal beside the chat or a new tab in the focused terminal panel. ⌘J opens or focuses the panel in your current folder. Press it again to hide the panel. Click **Restart** to use an ended tab. Live tabs keep their names and selection after a restart. If Walrus can’t check for running terminals, click **Retry** or reopen the panel."),
      DocEntry("Run a command without typing it", "Click **Run** on the terminal panel for your project’s scripts, Git commands and saved commands. Hold ⌥ to put a command at the prompt without running it. If you switch tabs while the command starts, you can keep typing in the tab you chose."),
      DocEntry("Have an agent explain the output", "Click the question-mark button on the terminal panel. The recent output and a question go into the message box and are not sent until you send them."),
      DocEntry("Use the agent’s own terminal UI", "Pick **Terminal UI** on the **Chat | Terminal UI** switch, or press ⇧⌘T in the active chat. It continues the same conversation. After the terminal exits, click **Back to Chat** if the chat hasn’t reopened."),
      DocEntry("Do terminals keep running?", "Yes. Terminals run in tmux and keep going after you quit. The terminal panel remembers live tabs, their names and which one you selected. If Walrus can’t check which tabs are running, click **Retry**."),
      DocEntry("Send output to the agent", "Click the insert-text button on a terminal’s bar, or search ⌘K for **Insert Terminal Output into Message**. The question button adds a request to explain it. Nothing is sent until you send it."),
      DocEntry("Manage terminal tabs", "Right-click a tab to rename it, insert its output, or close it or the others. Walrus asks before closing a terminal with something still running."),
      DocEntry("Change colors and font", "In **Settings › Terminal**, keep **Match Walrus** or choose **Use my Ghostty config**. You don’t need the Ghostty app for the default look."),
    ]),
    DocTopic("Browser", symbol: "globe", entries: [
      DocEntry("Open the browser", "Press ⇧⌘O. Click the empty address bar to see local servers running on your Mac. The globe on the chat reopens its page. You and the chat’s agent share the same page."),
      DocEntry("Let agents use it", "Ask an agent to open or test a page. Browser tools are on by default. In **Settings › Browser**, see **What agents can do in the browser** or turn the tools off. Click **Take over** to pause the agent’s actions, then **Hand back** when you’re done. During takeover, dialogs appear only while the page has keyboard focus."),
      DocEntry("Open other websites", "By default only addresses on your Mac, such as localhost, open. Turn on **Allow sites beyond this Mac** in **Settings › Browser**. The browser does not use your other browsers’ logins."),
      DocEntry("Change page size or open in your default browser", "Use the page size menu beside the address to try **Phone**, **Tablet** or **Desktop**. Click the arrow in the address bar to open the page in your default browser. In a narrow pane, choose **Open in Default Browser** from the size menu."),
      DocEntry("Browser shortcuts and links", "With the keyboard in the browser’s page or address: ⌘R reload, ⌘L address, ⌘[ back, ⌘] forward. To open a link from a chat here, right-click it and choose **Open in Walrus Browser**."),
      DocEntry("Pick an element or take a screenshot", "Click the pointer in the toolbar, then click part of the page to add its details to your message. Press Esc to stop picking. The camera attaches a screenshot. Check the draft and pictures for private information before sending."),
      DocEntry("See recent actions", "Click the agent’s status at the bottom of the browser to see what it did and which actions failed. Click again to close the list."),
      DocEntry("See console errors and network requests", "Click **Console** or the count at the bottom to open the list. Choose **Network** for requests. **Insert into Chat** adds the list to your draft. The insert button beside the error count adds just the errors. Nothing is sent until you send it."),
    ]),
    DocTopic("Subagents, Ramble and Status", symbol: "point.3.connected.trianglepath.dotted", entries: [
      DocEntry("Let agents hand work to each other", "Ask an agent to use another, such as “have Codex review this”. This is on by default. Choose which agents may take part, or turn it off, in **Settings › Subagents**."),
      DocEntry("Keep the built-in subagent skill up to date", "The installer adds a link to the `walrus-subagents` skill in your agents’ skills folders. App updates keep them current. You can turn this off in **Settings › Subagents** and still use subagents in Walrus."),
      DocEntry("Review what subagents are allowed to do", "Subagents’ permission requests are approved for you by default. To answer them yourself, turn off **Approve subagents’ permission requests automatically** in **Settings › Subagents**."),
      DocEntry("Turn loose ideas into sessions with Ramble", "Press ⇧⌘B, type everything on your mind and click **Organize**. Nothing starts until you click **Approve** or **Approve All**. Each session gets its own worktree and runs in the agent’s auto mode. Text you haven’t sent is kept, and the Ramble stays until you send or clear it."),
      DocEntry("See what is left to do with Status", "Press ⇧⌘U and click **Run Now** for a report on a project’s open threads. It only reads them. Set a schedule or turn it off in **Settings › Status**."),
    ]),
    DocTopic("Remote devices", symbol: "server.rack", entries: [
      DocEntry("Run agents on another machine", "Turn on **Remote devices** in **Settings › Devices**, then click **Add Device** and enter an address you can already reach with SSH. The agent must be installed and signed in there. This is off by default."),
      DocEntry("Work on the same project from two machines", "Right-click a project and choose **Copies on Devices…** to put a copy on a device. In a new chat, pick where it runs. Each chat there gets its own branch and worktree. It starts from your last commit, so commit first."),
      DocEntry("Open a project that is only on a server", "Choose **Add Remote Project…** from the project switcher, pick the device and choose a folder. Its chats all run on that device."),
      DocEntry("Bring the work back to this Mac", "Right-click the thread and choose **Bring Branch to This Mac…**. It fetches what the agent has committed, then shows a review sheet before merging anything."),
      DocEntry("Can I close my laptop?", "Yes. Agents on a device keep working while your Mac sleeps, is offline or Walrus is closed. Open Walrus again to catch up and carry on. The device itself has to stay on."),
    ]),
    DocTopic("Notifications and usage", symbol: "bell", entries: [
      DocEntry("Choose what notifies you", "Open **Settings › Notifications** to pick needs input, finished and error alerts, sound, pull request updates and usage warnings. If macOS is blocking notifications, that page says so and links to System Settings. Click a subagent’s notification to open its conversation. To silence one thread, right-click it and choose **Mute Notifications**."),
      DocEntry("Answer from a banner", "Some permission banners offer **Allow Once** and **Deny**. These appear only when the whole command can be shown. Otherwise, click the banner to open the thread and review it."),
      DocEntry("Jump to what needs you", "Press ⇧⌘J to go to the next thread needing attention: permission requests first, then errors, then unread. Right-click a thread (or use **Thread** or ⌘K) to **Mark as Unread** or **Mark as Read**."),
      DocEntry("Check in from the menu bar", "Click the Walrus icon in the menu bar to see running threads, recent notifications and usage, or to start a new chat. The number beside the icon counts what needs your attention."),
      DocEntry("Keep an eye on agents from other apps", "Turn on **Show the island** in **Settings › Island**. It appears at the top of your display while agents work or wait, so you can approve requests, reply or stop a turn. When it can’t show a whole command, it offers **Deny** and **Review in Walrus** instead of allowing it."),
      DocEntry("Check limits, tokens and cost", "Plan limits show in the sidebar. Walrus can still check local usage logs for alerts in the background. **Settings › Usage** shows tokens and estimated cost at API list prices, read from local agent logs. Cursor provides no token counts."),
    ]),
    DocTopic("Quitting, updates and your data", symbol: "externaldrive", entries: [
      DocEntry("Close the window or quit", "Closing the window leaves agents running. If they are working when you quit, **Quit** keeps them going for 10 minutes so you can reopen. **Stop Agents and Quit** stops them now."),
      DocEntry("Update Walrus", "Choose **Walrus › Check for Updates…**, or set automatic checks and installs in **Settings › General**."),
      DocEntry("Find your settings and history", "Settings are in `~/.config/walrus/config.json`. Threads, drafts and other app data are in `~/Library/Application Support/walrus`."),
      DocEntry("Change how Walrus looks", "Pick a theme, accent color, text size and code font in **Settings › Appearance**. Press ⌃⌘T to try the next theme."),
    ]),
    DocTopic("Troubleshooting", symbol: "wrench.and.screwdriver", entries: [
      DocEntry("An agent is missing or won’t start", "Open **Settings › Agents**, expand the agent and click **Test**. If you’re signed out, sign in with the agent’s own command in a terminal. ⌘K › **Set Up Walrus…** checks for missing tools."),
      DocEntry("“The agent service stopped”", "Agents run in a separate process. If it stops, Walrus reconnects once by itself. If that fails, click **Reconnect** in a chat, or press ⌘K and choose **Reconnect Agent Service**. Your chats are saved, but a turn that was running may need a new message to continue."),
      DocEntry("macOS blocks the first launch", "Walrus isn’t notarized by Apple yet. Open **System Settings › Privacy & Security** and click **Open Anyway**. You only need to do this once."),
      DocEntry("GitHub features don’t work", "Walrus needs the GitHub CLI. In a terminal, run `brew install gh`, then `gh auth login`."),
      DocEntry("Subagent or browser tools are missing", "Check the feature is on in **Settings › Subagents** or **Settings › Browser**, then click **Apply to Sessions** there. Busy chats and Terminal UI sessions pick it up when restarted."),
      DocEntry("A prompt didn’t send", "Look in the message box, where unsent prompts usually return, or under **Not sent to the agent:** in the chat. If a turn failed, click **Retry last message**."),
      DocEntry("Report a bug", "Open an issue at `github.com/jcmcode/walrus/issues`. Include your Walrus version, shown in **Settings › General**, and leave out private code or credentials."),
    ]),
    DocTopic(keyboardShortcutsTitle, symbol: "keyboard", entries: [
      DocEntry("Open this list", "Choose **Help › Keyboard Shortcuts** or search ⌘K for **Keyboard Shortcuts**."),
      DocEntry("Chat shortcuts", "⌘N new chat · ⇧⌘N new agent session (**Settings › General** can swap them) · ⇧⌘B new Ramble · ⌘O add project · ⌘. stop · ⌘F find in chat · ⌘G find next · ⇧⌘G find previous while finding · ⌃⌘↑ / ⌃⌘↓ previous or next prompt"),
      DocEntry("Navigation shortcuts", "⌘K command palette (⌃N / ⌃J down, ⌃P / ⌃K up, ⌘⏎ split right) · ⌘1–9 jump to thread · ⌃Tab / ⌃⇧Tab next or previous thread · ⇧⌘J next needing attention · ⇧⌘K all threads · ⇧⌘F filter threads · ⌃1–9 switch project · ⇧⌘] / ⇧⌘[ next or previous project · ⌃⌘T / ⌃⇧⌘T next or previous theme · ⌘, settings"),
      DocEntry("Pane and view shortcuts", "⌘T new terminal · ⌘J terminal panel · ⇧⌘T Chat or Terminal UI · ⇧⌘M Agents or Code · ⇧⌘E files · ⌃⇧G Source Control · ⇧⌘O browser · ⌥⌘← / ⌥⌘→ switch pane · ⇧⌘⏎ zoom or maximize · ⌘W close · ⌃⌘S sidebar · ⌘\\ split the editor · ⌃⌘← / ⌃⌘→ switch editor pane"),
      DocEntry("Editor and file shortcuts", "⌘P go to file · ⌥⌘O open file in editor · ⌥⌘N new note · ⌘S save · ⇧⌘S save as · ⇧⌘P cycle Markdown Preview / Split / Code · ⌘+ / ⌘− / ⌘0 editor font size · ⌘L ask about selected code · ⌘/ toggle comment · ⌃G go to line · ⌥⌘F find and replace. With language help on: ⌥⇧F format · F12 go to definition · ⌃- go back"),
      DocEntry("Message box and permission shortcuts", "⏎ send · ⇧⏎ new line · ⌘↑ / ⌘↓ earlier or later prompt · ⇧Tab change permission mode. With the message box empty: ⏎ allow · ⎋ deny · ⌥⌘⏎ always allow"),
      DocEntry("Git and tool shortcuts", "⇧⌘D changes · ⇧⌘G GitHub issues and pull requests · ⇧⌘Y branch graph · ⌥⌘Y code map · ⇧⌘U Status"),
    ]),
  ]
}
