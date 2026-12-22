# Install and first-run setup

Read this before changing `scripts/install.sh` or what Walrus checks for on a new Mac.

`scripts/install.sh` is served from `main` (the README one-liner) and shipped in the app bundle (`scripts/bundle.sh`). `SetupCheck` (`WalrusCore/Setup/`) is the app's check for a coding agent, Node.js, git, tmux and `gh`; `SetupSheet` shows the result and runs the bundled script with `--deps-only` in Terminal, so a disk image install gets the same prerequisites. The app installs nothing itself. A new requirement goes in both.

Without an administrator account there is no Homebrew: the script takes Node.js from nodejs.org into `~/.local` and puts Walrus in `~/Applications`.

## Checks

`swift run walrus-tests setup.check`, and `WALRUS_SNAPSHOT=/tmp/snaps WALRUS_SNAPSHOT_ONLY=Setup swift run Walrus`. `bash scripts/install.sh --check` previews without changing anything. Try an install only with a throwaway `HOME` and `--deps-only`; skill sync writes the real `~/.agents/skills` whatever `HOME` says.
