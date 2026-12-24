# Token usage

Plan-limit alerts use local file samples even in the background, at most once a minute on the scheduled loop. Scheduled CLI probes still wait for the foreground.

Read this before changing Settings > Usage, the token ledger, log readers or model prices. (Plan-limit gauges are separate: `UsageMonitor`, `UsageReaders`.)

- **Source.** `TokenImporter` reads the agents' own session logs, so it covers sessions outside Walrus and from before the feature. It never writes to them and never uses the network. Claude: `~/.claude/projects/**/*.jsonl`. Codex: `~/.codex/sessions` and `archived_sessions`, including `.jsonl.zst` through the `zstd` command when installed. Antigravity: `~/.gemini/antigravity-cli/conversations/*.db`. Cursor has no token counts in its files or ACP replies.
- **Ledger.** `token-usage.sqlite` in the support folder keeps one row per request, because Claude deletes logs after 30 days. It holds counts, model and project names only. Importing twice must never count twice: rows are keyed, and conflicts keep the larger counts.
- **Claude** repeats an answer's usage on every content-block line and copies old messages into resumed sessions, so the key is the message id.
- **Codex** writes a `token_usage_record` per response; older versions only have `token_count` with a running total, often repeated. The key is session + running total, and `token_count` is ignored once a log has records. A session that continues another opens by repeating that one's last `token_count`; that one is dropped. `thread_settings_applied` says when the priority tier (fast mode, 2x or more) is on. Its `input_tokens` include cached ones. Codex later compresses or archives a log, so a source's id is the rollout name, not its path.
- **Antigravity** rows are protobuf with no published schema (field numbers in `TokenLogs.antigravity`). It has no cache-write count, so Claude models used through it come out slightly cheap. A closed database is opened `immutable`: a plain read-only open fails without a `-wal` file.
- **Prices** (`ModelPrices.swift`) are API list prices, applied when shown, so a correction also fixes history. When adding a model, use the vendor's published price, include its long-prompt tier, and update `checked`. A model without one shows "No price" and is left out of the total: don't guess. A new tier size also goes in `promptTiers`.
- **When it runs.** While the page is open, and every six hours once the user has opened it (the ledger file exists). Isolated runs have no ledger URL and read nothing.
