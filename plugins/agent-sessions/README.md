# Agent Sessions

A Tern plugin block that unifies Claude Code, Antigravity, Pi, omp and Carly session histories into one fast, searchable manager with instant resume, live-agent tracking, widget-bar quick access and Carly integration.

<p align="center">
  <img src="docs/full-preview.png" alt="Agent Sessions full split preview" height="420" />
  &nbsp;&nbsp;
  <img src="docs/compact-view.png" alt="Agent Sessions compact view with ACP and TUI menu" height="420" />
</p>

## Features

- **Native Tern block (`agent-sessions.manager`)**: opens in `font = "sans"` with keyboard navigation (`Up`/`Down`, `Enter`, `/`, `r`, `Escape`), a sticky dock with inline search, glass confirmation modals and a responsive side-by-side master-detail split when the pane is at least 110 columns wide.
- **Instant recent view**: opens directly into expanded `Today`, `Yesterday`, `This Week` and `Older` groups with relative timestamps, 1-click grouping (`Recent | Agent | Folder | Tag`), segmented agent filter tabs (`All | Claude | Agy | omp | Pi | Carly`) and a 1-click **This folder** filter seeded from the focused pane.
- **Fast streaming scan with persistent cache**: `scan.js --ndjson` streams sessions incrementally as each store finishes and caches `(mtimeMs, size)` file metadata and Antigravity conversation summaries in `scan-cache.json` under `tern.plugin.data` so unchanged sessions are not re-parsed.
- **Live agent awareness & automatic sync**: active agent panes show a live status dot and a **Focus** button instead of spawning duplicates, and the session list and live indicators refresh automatically as agent panes open, finish turns, and close.
- **ACP chat by default, vanilla TUI on demand**: resuming Claude Code or Antigravity sessions opens in Tern ACP chat (`tern acp`), and omp sessions open in Tern native chat (`omp --resume`). Click the compact terminal button beside **Resume** (or **TUI** in the detail bar / **Resume as TUI** in the context menu) to launch the vanilla terminal TUI via `tern plain`.
- **Safe by default**:
  - Resumed sessions default to **Safe resume** (permission prompts enabled). Toggle **Bypass permissions** in the dock to opt into skip-permission flags for both ACP and TUI launches, persisted in `tern.kv`.
  - Transcript Markdown renders with `run = false`, so code blocks in historical transcripts cannot execute on a single click.
  - Permanent deletion runs behind a glass modal overlay that lists exact target paths, warns and guards against active or recently modified (<60 s) sessions, and removes batch targets in one `delete.js --batch` process.
- **Quick Resume picker**: run **Quick resume agent session** (`plugin.agent-sessions.quick-resume`) from the palette to jump into live or recent sessions in under two seconds without opening the full panel.
- **Widget bar card**: offers the `agent-sessions/recent` widget showing active/recent counts and a hover card of the latest 6 sessions with 1-click **Focus**, **Resume** or **Open** buttons.
- **Carly integration**: provides request context plus `recent(limit?)`, `search(query, agent?)` and `transcript(agent, path)` exports so Carly can inspect past sessions or continue a conversation via **Continue in Carly**.
- **Zero-spawn metadata in `tern.kv`**: aliases, tags, hidden flags and preferences live in `tern.kv` without touching agent session files. Existing `tags.db` files from v0.4.x migrate automatically on first launch via `tags.js export`.

## Where sessions come from

| Agent | Session files | Default resume (ACP / Tern chat) | Vanilla TUI resume (`tern plain`) |
| --- | --- | --- | --- |
| Claude Code | `~/.claude/projects/<project>/<id>.jsonl` | `tern acp claude --resume <id>` (`--mode bypassPermissions` in bypass mode) | `tern plain claude --resume <id>` (`--dangerously-skip-permissions` in bypass mode) |
| Antigravity | `~/.gemini/antigravity{,-cli}/conversation_summaries.db`, plus `brain/<id>/.system_generated/logs/transcript_full.jsonl` (or numeric chunks under `chunks/transcript_full/`) | `tern acp agy --resume <id>` (`--mode auto` in bypass mode) | `tern plain agy --conversation <id>` (`--dangerously-skip-permissions` in bypass mode) |
| omp | `~/.omp/agent/sessions/<project>/<time>_<id>.jsonl` | `omp --resume <id>` (`--approval-mode=yolo` in bypass mode) | `tern plain omp --resume <id>` (`--approval-mode=yolo` in bypass mode) |
| Pi | `~/.pi/agent/sessions/<project>/<time>_<id>.jsonl` | `pi --session <id>` (TUI only) | `pi --session <id>` |
| Carly | `%LOCALAPPDATA%\Tern\carly\main\sessions\<time>_<id>.jsonl` on Windows; `~/Library/Application Support/Tern/...` on macOS; `~/.local/share/Tern/...` on Linux | Read-only (Open / Copy path / Continue in Carly) | Read-only |

Agent stores are opened read-only except during an explicitly confirmed delete.

## Install

```sh
tern plugin install github.com/duzui300/tern-plugins/plugins/agent-sessions
```

Or from a local checkout:

```sh
tern plugin link plugins/agent-sessions
tern plugin reload
tern plugin list
```

Requires Tern 0.9+ and Node.js 22.13+ (or 23.4+) for built-in `node:sqlite`. Without `node:sqlite`, Claude Code, Pi, omp and Carly sessions still work while Antigravity sessions are skipped with a warning.

## Usage

### Commands

- **Agent sessions** (`plugin.agent-sessions.open`): focuses an existing `agent-sessions.manager` pane (unparking it if needed) or opens a new block seeded with the focused pane's folder.
- **Quick resume agent session** (`plugin.agent-sessions.quick-resume`): opens a native picker over live and recent sessions for immediate Focus or Resume.

### Inside the Agent Sessions block

- **Navigate**: `Up`/`Down` (or `j`/`k`) move selection, `Enter` opens or resumes, `/` focuses the inline search bar, `r` rescans, `Escape` clears search or exits detail/select mode.
- **Row actions**: each row aligns its primary button (**Focus**, **Resume** or **Open**) in a fixed right-hand column, with a compact terminal button beside **Resume** to launch as vanilla TUI for Claude Code, Antigravity and omp. Right-click any row for **Resume in ACP chat** / **Resume in Tern chat**, **Resume as TUI**, **Copy ACP command** / **Copy chat command**, **Copy TUI command**, **Copy path**, **Continue in Carly**, **Rename…**, **Edit tags…**, **Hide**/**Unhide** and **Delete…**.
- **Batch delete**: click **Select** in the dock, pick rows (or **Select all**), then click **Delete selected…** to review targets in the modal overlay.
- **Permission mode**: click **Safe resume** / **Bypass permissions** in the dock to toggle skip-permission flags for future resumes.

### Carly exports

Carly discovers these exports via `help("plugins.agent-sessions")`:

- `plugins["agent-sessions"].recent(limit?)` returns the newest sessions with aliases and tags.
- `plugins["agent-sessions"].search(query, agent?)` searches titles, aliases, folders and tags across stores.
- `plugins["agent-sessions"].transcript(agent, path)` returns a Markdown transcript (capped at 160 KB) with inline tool-call summaries.

## Architecture

- `host.luau`: defines the `agent-sessions.manager` block, streams `scan.js --ndjson`, manages inline search, master-detail layout, safe Markdown transcripts and modal batch deletes, and persists metadata in `tern.kv`.
- `window.luau`: registers palette commands, `tern-agent-sessions://` link routing (origin-checked, named resume tabs with missing-folder fallback, OS-aware shell quoting for copy, native rename/tag prompts, Carly handoff), debounced live-agent tracking with automatic open/finish/close sync, the `recent` widget-bar card and Carly exports.
- `styles/sessions.css`: surface-scoped styles using Tern theme variables.
- `scan.js`: scans the five stores, normalizes Windows drive casing, reads both head and tail for late-appended titles, caches `(mtimeMs, size)` file metadata and Antigravity summaries in `scan-cache.json`, and supports both JSON array and `--ndjson` output.
- `transcript.js`: renders transcripts to Markdown with fence-safe truncation at 8 KB per message and a newest-turn 160 KB preview cap, inline tool-call summaries, numeric Antigravity chunk sorting and tail reading for transcripts over 8 MB.
- `delete.js`: deletes single sessions (argv) or batch lists (`--batch` JSON stdin), cleans both Antigravity roots (`antigravity` and `antigravity-cli`), and skips `conversation_summaries` DB removal if disk deletion fails.
- `tags.js`: read-only migration helper (`tags.js export`) that imports legacy `tags.db` entries into `tern.kv` once.

## Limitations

- Agent session formats are internal to each tool and can change across releases. Parsers tolerate malformed lines and skip unreadable files.
- Antigravity conversations without a `.system_generated` transcript show their summary title and no messages.
- Transcripts are capped at 8 KB per message and keep the newest turns within 160 KB total in the viewer (with automatic fence closing). Use **Copy path** to open the full raw file.
- Deleting a session whose files are currently locked by a running agent fails safely without removing the summary database row.

## License

MIT. See the repository [LICENSE](../../LICENSE).
