# Payload, layout, and cache design

Unlike Claude Code, Antigravity CLI (`agy`) sends session metadata (`conversation_id`, `conversation_title`, `agent_state`, `quota`, `subagents`, `sandbox`, `terminal_width`) directly in the documented `stdin` JSON payload. `agy-statusline` relies only on documented payload fields and standard POSIX/Git files—no undocumented internals, no parent-process registry walks, and no transcript reads.

## Payload mapping

| Payload field | Display location | Notes |
| --- | --- | --- |
| `tool_confirmation_pending` | Line 1 (overrides state) | Renders `▲ CONFIRM` in amber when `true` |
| `agent_state` | Line 1 | Maps `idle`, `working`, `tool_use`, `reviewing`, `authenticating`, `initializing`, `error` |
| `vim.mode` | Line 1 | Compact badge (`NOR`, `INS`, `VIS`, `V-L`) when Vim mode is active |
| `cycle_mode` | Line 1 | `PLAN`, `AUTO`, `ACCEPT` when non-default |
| `agent.name` | Line 1 | `@name` (truncated to 18 cells) when a non-default agent is active |
| `model.display_name` / `id` / `effort` | Line 1 | Strips trailing ` (<effort>)` or ` (... context)` to avoid duplicating `effort` |
| `subagents`, `pending_input_count`, `task_count`, `artifact_count` | Line 1 | Shown only when non-zero (`sub 2▶/3` or `sub 3✓`, `queued N`, `tasks N`, `art N`) |
| `sandbox.enabled` | Line 1 (`off`) / Line 3 (`on`) | `sbx:off` is surfaced prominently on Line 1; `sbx:on` sits quietly at the end of Line 3 |
| `conversation_title` | Line 1 | Dynamically sized to remaining width (up to 48 cells; dropped if `< 12` cells remain) |
| `context_window` | Line 2 | Bar + `used/limit (pct%)` using `current_usage` (`input_tokens + cache_read_input_tokens + cache_creation_input_tokens`); omits `used/limit` when `current_usage` is null or invalid; never adds cumulative `total_*` or `output_tokens` |
| `exceeds_200k_tokens` | Line 2 | Appends `>200k` warning next to the context meter when `true` |
| `quota` | Line 2 | Selects the tightest non-disabled bucket (`min remaining_fraction`), with human-readable `reset_in_seconds` countdown; falls back to `remaining_amount` |
| `cost.total_usd`, `cost.estimated` | Line 2 | Omitted when zero; prefixes `~` when estimated; shows 3 decimals below `$0.01` |
| `workspace.current_dir` / `cwd` | Line 3 | Shortened with `~` (respecting path boundaries) and wrapped in an OSC 8 `file://` hyperlink |
| `conversation_id` / `session_id` | Line 3 | Shown outside the directory link when it fits within `terminal_width` |
| `terminal_width` | Layout budget | Primary width source; falls back to `$COLUMNS` (default `120`) |

Fields intentionally not read or displayed:

- `transcript_path` is never opened (verified by a FIFO test).
- `email`, `plan_tier`, `product`, and `version` are omitted to preserve horizontal room for live telemetry.

## Narrow-terminal degradation

- **Line 1:** State always stays; mode badges, model (truncated if needed), effort, active counters, `sbx:off`, and `conversation_title` append in priority order while they fit.
- **Line 2:** Reserves ~20 cells for the Git branch when inside a repo. Under tight widths, the context bar shrinks `10 → 4 → 0` cells, quota compacts `quota 94% (6d11h) → Q:94%` (and drops unless critically low `< 20%`), token counts collapse to `pct%`, and branch truncates without splitting UTF-8 code points. Uncommitted `+add −del` counts appear only when non-zero and room remains.
- **Line 3:** Directory always stays; `conversation_id` and `sbx:on` appear only when they fit without wrapping.

## Why Git caching matters on Antigravity CLI

Antigravity CLI reruns the status line command on every agent state change (throttled to at most once every 300 ms), kills any run taking longer than 5 seconds, and disables the status line for the rest of the session after 30 consecutive failures.

To keep refreshes fast and well within those limits—even with 20+ sessions open across linked Git worktrees:

1. **Zero-fork warm path:** A single `jq -j` invocation extracts, sanitizes (stripping C0/C1 controls), and emits `(now | floor)` alongside all session fields—eliminating `cat`, `ps`, and `date` subprocesses even on macOS `/bin/bash` 3.2. Worktree discovery and `HEAD` parsing run in-process with `builtin cd -P` and `read`.
2. **Shared per-worktree cache:** `${XDG_CACHE_HOME:-~/.cache}/agy-statusline/worktrees<gitdir>/counts` stores `+add −del` counts for `AGY_STATUSLINE_GIT_TTL` seconds (default 10) and invalidates immediately whenever `HEAD`, `index`, `packed-refs`, or the active branch ref is newer than the cache. Linked worktrees resolve to separate cache paths automatically.
3. **Non-blocking `mkdir` lock + bounded single-threaded Git:** When counts expire, only the first caller takes `refresh.lock` and runs `git --no-optional-locks -c core.fsmonitor=false -c core.preloadIndex=false -c index.threads=1 diff --no-ext-diff --no-textconv --shortstat` behind a 2-second process-group-isolated FIFO watchdog. Concurrent sessions keep showing cached counts without waiting; failed refreshes back off for 5 seconds; abandoned locks from killed processes are reclaimed safely.
