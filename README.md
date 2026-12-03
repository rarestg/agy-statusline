# agy-statusline

An [Antigravity CLI](https://antigravity.google) (`agy`) status line that stays cheap when you run many sessions at once. It's one Bash script. A warm refresh starts only `jq`—zero `git`, `ps`, or `date` subprocesses, even on macOS's system Bash 3.2. It starts no Node or Python process, reads no transcripts, makes no network requests, and runs no daemon.

```text
● READY · PLAN · Gemini 4 Argon · medium · tasks 1 · art 2 · sbx:off · Explain the factorial function
⎇ feat/statusline-demo · +5 −1 · quota 94% (6d11h) · $0.42 · [█░░░░░░░░░] 84k/1.0M (14%)
~/code/my-app · 12345678-abcd-ef01-2345-6789abcdef01
```

Built with the same single-script, shared-worktree-cache architecture as [claude-statusline](https://github.com/rarestg/claude-statusline), adapted to Antigravity CLI's native JSON state payload.

## What it shows

- **Line 1:** live agent state (`● READY`, `◉ WORKING`, `▸ TOOL`, `◈ REVIEW`, `◌ AUTH`, `◌ INIT`, `✖ ERROR`, or `▲ CONFIRM` when a tool confirmation dialog is open), non-default modes (Vim `NOR`/`INS`/`VIS`/`V-L`, Shift+Tab cycle mode `PLAN`/`AUTO`/`ACCEPT`, custom `@agent`), model and effort level, active runtime counts when non-zero (`sub 2▶/3` or `sub 3✓`, `queued N`, `tasks N`, `art N`), `sbx:off` when the terminal sandbox is disabled, and the conversation title.
- **Line 2:** the Git branch, staged plus unstaged line changes (`+add −del`), the tightest active quota bucket with reset countdown (`quota 94% (6d11h)`), estimated session cost (`$0.42` / `~$1.05`), and context usage (`[█░░░░░░░░░] 84k/1.0M (14%)`, plus `>200k` when `exceeds_200k_tokens` is true).
- **Line 3:** the current directory shortened with `~` as a clickable `file://` OSC 8 link, the `conversation_id`, and `sbx:on` when sandboxed.

Context occupancy adds up `current_usage`'s `input_tokens`, `cache_creation_input_tokens`, and `cache_read_input_tokens`. It leaves out `output_tokens` and cumulative `total_*` session totals. When Antigravity supplies `used_percentage`, the script displays that percentage; when `current_usage` is null or invalid, it degrades to percentage-only rather than fabricating a token count.

On narrow terminals (using Antigravity's `terminal_width`, falling back to `$COLUMNS`), the context bar shrinks first, then quota compacts, then optional details drop out so lines don't wrap. Line 1 keeps state and model, line 2 reserves room for the Git branch, and line 3 drops `conversation_id` and `sbx:on` when they don't fit after the directory. See [docs/design.md](docs/design.md) for the full payload and layout rules.

## Install

You need Bash 3.2 or newer at `/bin/bash`, `jq`, and Git (plus standard utilities like `mkfifo`, `stat`, and `ps` on cold Git lock paths).

```sh
git clone https://github.com/rarestg/agy-statusline.git
cd agy-statusline
bash scripts/install.sh --dry-run   # shows what it will change
bash scripts/install.sh
```

The installer copies `statusline.sh` to `~/.gemini/antigravity-cli/statusline.sh` and updates only `statusLine` in `~/.gemini/antigravity-cli/settings.json`. If you set `AGY_CONFIG_DIR`, it uses that directory instead of `~/.gemini/antigravity-cli`. It keeps your other settings, the file's permissions, and a symlinked `settings.json`, and stops if `settings.json` isn't writable. Pass `--stack-with-default` to set `"stack_with_default": true`, or `--settings /abs/path/settings.json --destination /abs/path/statusline.sh` for custom locations. It prints a backup directory; keep that path, because uninstalling needs it.

To set it up by hand, copy `statusline.sh` to `~/.gemini/antigravity-cli/statusline.sh`, `chmod +x` it, and either run `/statusline ~/.gemini/antigravity-cli/statusline.sh` in the TUI or add this to `~/.gemini/antigravity-cli/settings.json`:

```json
{
  "statusLine": {
    "type": "command",
    "command": "exec /bin/bash ~/.gemini/antigravity-cli/statusline.sh",
    "padding": 0
  }
}
```

Using `exec /bin/bash` avoids keeping the outer `sh -c` shell alive for the duration of each refresh.

## Uninstall

```sh
bash scripts/uninstall.sh --restore-statusline /path/to/backup/printed/by/install
```

This restores the previous `statusLine` value (or deletes the key if there wasn't one) and restores or removes `statusline.sh`. If either changed since installation, or `settings.json` changes while it runs, it stops rather than overwriting your edits.

## How it stays cheap

- **Built for Antigravity's 300 ms refresh loop.** Antigravity CLI reruns the status line on every agent state change (throttled to at most once every 300 ms), kills runs slower than 5 seconds, and disables the status line after 30 consecutive failures. Staying fast and always exiting `0` keeps the bar responsive even during rapid tool loops.
- **One `jq` call, zero warm-path helpers.** Session state arrives in `stdin` JSON on every refresh and is never cached. A single `jq -j` invocation extracts, strips control characters, and emits `(now | floor)` alongside the session fields—avoiding `cat`, `date`, and `ps` forks even on macOS Bash 3.2. Rendering stays in pure Bash.
- **Sessions in the same worktree share Git counts.** Branch and `HEAD` are read in-process with `builtin cd -P` and `read`, without starting Git. When cached `+add −del` counts are older than 10 seconds (or `HEAD`, `index`, `packed-refs`, or the active branch ref is newer), the first session to notice takes a `mkdir` lock and refreshes them. Concurrent sessions keep showing cached counts and never block. Linked worktrees get separate caches.
- **Git work is bounded.** Each `git diff --shortstat` has a 2-second deadline enforced by a process-group-isolated FIFO watchdog that still reaps Git even if the status line itself is killed. Failed refreshes back off for 5 seconds, and locks left by killed processes are recovered. Diffs run with `--no-optional-locks`, `-c core.fsmonitor=false`, `-c core.preloadIndex=false`, `-c index.threads=1`, `--no-ext-diff`, and `--no-textconv` so large repos don't burn hundreds of milliseconds of parallel index-preload CPU. Your Git config isn't modified.

Caches live in `${XDG_CACHE_HOME:-~/.cache}/agy-statusline`, readable only by you (`umask 077`). Deleting the directory is safe; the next refresh rebuilds it. If the directory isn't writable, the status line still renders cleanly without Git line counts.

## Configuration

Set environment variables ahead of `exec /bin/bash` in `statusLine.command`, for example `"command": "AGY_STATUSLINE_GIT_TTL=30 exec /bin/bash ~/.gemini/antigravity-cli/statusline.sh"`.

| Variable | Default | Purpose |
| --- | --- | --- |
| `AGY_STATUSLINE_GIT_TTL` | `10` | Seconds before Git counts refresh (`1–60`) |
| `AGY_STATUSLINE_GIT_TIMEOUT` | `2` | Deadline per `git diff` in seconds (`1–10`) |
| `AGY_STATUSLINE_COLOR` | `1` | `0` turns off ANSI colors |
| `AGY_STATUSLINE_LINKS` | `1` | `0` turns off the `file://` directory link |
| `NO_COLOR` | unset | When set, turns off colors and links |
| `AGY_STATUSLINE_CACHE_DIR` | `${XDG_CACHE_HOME:-~/.cache}/agy-statusline` | Shared Git cache location |
| `AGY_CONFIG_DIR` | `~/.gemini/antigravity-cli` | Config directory used by `scripts/install.sh` |
| `COLUMNS` | `120` | Fallback width when `terminal_width` is absent |

## Limits

- **Git clean filters still run.** A clean filter configured in `.gitattributes` (such as Git LFS) runs during `git diff`, the same as when running `git diff` manually.
- **Caches assume one machine.** If `~/.cache` is shared across machines or containers, a lock held on one host can look abandoned from another. Counts remain accurate, though refreshes may repeat.
- Bare repositories and custom `GIT_DIR` / `GIT_WORK_TREE` layouts aren't supported.
- No dynamic widget configuration file—edit `statusline.sh` directly to customize layout or colors.

## Measurements

CPU per call, including child processes, measured on Apple Silicon (`macOS-26.5.1-arm64`) with `/bin/bash` 3.2 across four Git worktrees and synthetic Antigravity JSON payloads (`warm_helper_calls_per_request: {"jq": 1}`):

| Case | 1 client | 22 concurrent clients |
| --- | ---: | ---: |
| Warm cache | 15.9 ms CPU (19.9 ms wall) | 28.1 ms CPU (77.8 ms median wall) |
| Git counts expired | 66.9 ms CPU (94.4 ms wall) | 51.2 ms CPU (108.6 ms median wall) |
| First run, empty cache | 74.4 ms CPU (133.2 ms wall) | 40.8 ms CPU (109.7 ms median wall) |

Raw measurements are in [bench/results.json](bench/results.json) and [bench/single-client-results.json](bench/single-client-results.json).

## Tests and benchmarks

Python 3 is needed only to run the test suite and benchmark:

```sh
/bin/bash -n statusline.sh scripts/common.sh scripts/install.sh scripts/uninstall.sh
python3 -m unittest discover -s tests -v
python3 -S bench/benchmark.py --clients 22 --rounds 5
```

Pass `--baseline '<command>'` to `bench/benchmark.py` to compare CPU usage against another status line command. The tests and benchmark use isolated temporary caches and Git repositories and never touch your settings.

## License

[MIT](LICENSE)
