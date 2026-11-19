# Security Policy

## Supported Versions

The latest version on the default branch is the supported version.

## Reporting A Vulnerability

Please report security issues privately instead of opening a public issue when the report includes account data, local file paths, thread or task titles, local runtime database contents, Skill files, or other sensitive information.

Include:

- macOS version.
- codexU version.
- Whether the issue affects app launch, local file reads, quota reads, packaging, or update distribution.
- Minimal reproduction steps without private Codex data.

## Local Data Scope

codexU reads:

- `~/.codex/state_5.sqlite`
- `~/.codex/automations/**/automation.toml`
- local responses from `codex app-server`
- `~/.codex/sessions/**/rollout-*.jsonl` and `~/.codex/archived_sessions/*.jsonl` token metadata
- `~/.claude/projects/**/*.jsonl` assistant `message.usage` and `tool_use.name` metadata
- `~/.claude/tasks/**/*.json` task status/title metadata
- optional `~/Library/Caches/codexU/claude-code/statusline-snapshot.json`
- the optional local MimoCode database, by default `~/.local/share/mimocode/mimocode.db`, for structured message, session, project, part, task, model/provider, token, timing, and upstream cost-estimate metadata
- local `SKILL.md` files explicitly referenced by MimoCode Skill records, only to calculate static byte and token estimates
- valid `.mimocode/scheduled_tasks.json` files under recognized MimoCode projects, limited to the identifiers, kinds, cadence, creation time, and last-run metadata needed to show scheduled tasks; prompt values are used only for structural validation and are never displayed or persisted
- optional `~/Library/Caches/codexU/agentdesk-update-check.json` for cached GitHub Release update metadata

It should not upload local usage, transcript, task, thread, account, Skill, database, or path data to a third-party service. Runtime parsing must not expose or retain prompt text, assistant response text, general tool arguments, tool output, or raw logs. MimoCode parsing must not read, display, or export access tokens, refresh tokens, or other account secrets; only the minimum structured fields needed for the visible local statistics are in scope. A referenced `SKILL.md` body may be read locally to calculate static size and token estimates, but must not be displayed, persisted, or included in diagnostics.

The non-zero upstream USD estimate in MimoCode `message.data.cost` and any local API-equivalent fallback estimates are informational statistics, not an official bill, subscription charge, or final settlement. An upstream zero is treated as unknown because it can also indicate missing pricing metadata. Cost coverage is checked independently by period and trend day; an incomplete range must remain unavailable rather than exposing a partial total. Its local database is not an authoritative account-quota source, so codexU must leave quota unavailable instead of inferring it from tokens or costs.

## Network Scope

codexU is local-first. The update checker may request public GitHub Release metadata from `https://api.github.com/repos/skylight-f/ModelMeter/releases` during automatic checks when enabled or when the user manually checks for updates.

Update requests must not include local usage, transcript, task, thread, account, database, Skill, path, prompt, response, tool argument, or tool output data. The update checker may send standard HTTPS headers such as `User-Agent` and `If-None-Match` for ETag caching.

codexU must not silently download, install, replace, or relaunch the app as part of the GitHub Release check. It may open the user's default browser to a matching DMG asset or the Release page.

## Derived startup data

The home display cache retains at most two 256 KiB snapshots with usage summaries and bounded task titles/identifiers. It excludes account quota, raw transcripts, prompts, responses and tool arguments; restored tasks do not assert live running state. Files use mode 0600 inside a 0700 directory, with atomic replacement and fsync. The production history pipeline uses a separate SQLite index containing typed statistical facts and parser state under a single-writer lock. It opens original Codex databases read-only. Parser helpers have bounded frames and deadlines. Large Codex message/tool-output bodies are validated as a stream while only allowlisted statistical scalars survive in checkpoints; raw output and message text are discarded. Unknown or unsupported oversized statistical records are marked incomplete rather than silently counted. No usage, path, transcript, or account information is uploaded.
