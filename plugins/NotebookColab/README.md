# Colab Notebook (`notebook-colab`)

A Tern 1.0.3 plugin for opening, editing, and executing local `.ipynb` notebooks against a Google Colab runtime through `google-colab-cli`.

## Prerequisites

1. Install [`google-colab-cli`](https://github.com/googlecolab/colab-cli) (for example via `uv tool install google-colab-cli`).
2. Sign in once from a terminal:

```sh
colab usage
```

This plugin never creates or stops a Colab VM automatically. Provisioning (`colab new`) and stopping (`colab stop`) always require explicit user confirmation.

## Installation

Link the plugin into Tern:

```sh
tern plugin link plugins/NotebookColab
```

Opening any `.ipynb` file from the Files pane, command palette, drag-and-drop, or links opens it in the Colab Notebook block. `tern open <file.ipynb>` and in-place replaces stay unrouted so Tern's built-in file and local notebook views remain reachable.

## Features

- Opens and saves nbformat 4.x `.ipynb` files while preserving unknown top-level, cell, and output keys, source formatting, and existing disk cell IDs.
- Supports code and Markdown cells with Python syntax highlighting, line-number gutters, native selection and undo, and double-click-to-edit Markdown previews.
- Renders `stdout`, `stderr`, ANSI text, rich `text/plain` and `text/markdown` outputs, tracebacks, and inline PNG/JPEG/GIF/WebP images via content-hashed `cx:blob` caching.
- Shares one persistent bridge process and FIFO execution queue per Colab session across multiple open notebook panes, routing cell outputs strictly to the owning pane.
- Automatically attaches on load only when exactly one active non-orphaned Colab session exists.
- Automatically hot-reloads external `.ipynb` changes from disk while protecting unsaved edits and active cell runs with a non-destructive reload banner.
- One-click **Ask Agent** split-pane handoff from the toolbar, individual cell cards (highlighted on error cells), and command palette, with automatic notebook save and plot PNG export.
- Palette commands (`Colab Notebook: ...`) for running all cells, picking/creating/stopping sessions, interrupting or restarting the kernel, saving, reloading from disk, asking an agent, copying the Claude Code MCP setup command, and retrying the streaming bridge.

## Keyboard Shortcuts

### Anywhere in the block

| Shortcut | Action |
| --- | --- |
| `Shift+Enter` | Run selected code cell (or render Markdown) and advance to the next cell |
| `Ctrl+Enter` / `Cmd+Enter` | Run selected code cell (or render Markdown) in place |
| `Ctrl+S` / `Cmd+S` | Save `.ipynb` to disk |
| `Escape` | Leave editor into Command mode (or dismiss banner) |

### Command mode (no editor focused)

| Key | Action |
| --- | --- |
| `j` / `Down` | Select next cell |
| `k` / `Up` | Select previous cell |
| `Enter` | Focus selected cell editor |
| `a` | Insert code cell above |
| `b` | Insert code cell below |
| `m` | Convert cell to Markdown |
| `y` | Convert cell to Code |
| `x` | Delete cell (with Undo banner) |
| `u` | Undo last cell deletion |

## Agent Integration (Claude Code / Codex)

### One-click Ask Agent split pane

Click **Ask Agent** in the notebook toolbar to send a grounded overview of the notebook, or click **Ask** on any cell header (accented when the cell errored) to focus on that cell's source, outputs, and traceback. Before opening or reusing a split Agent pane via Tern's `cx.agents` API, the host flushes unsaved edits to disk and exports up to 4 rendered plot images (`PNG`/`JPEG`/`GIF`/`WebP`) so multimodal agents can inspect plots directly.

Block-scoped palette commands:

- **Colab Notebook: Ask Agent (Notebook)**. Sends a notebook overview to the split Agent pane.
- **Colab Notebook: Ask Agent (Selected Cell)**. Sends the focused or selected cell to the split Agent pane.
- **Colab Notebook: Ask Claude Code (Split)**. Opens or reuses a `claude` split pane with notebook context.
- **Colab Notebook: Reload from Disk**. Force-reloads the `.ipynb` file from disk.
- **Colab Notebook: Copy Claude Code MCP Command**. Copies the ready-to-run `claude mcp add` command to the clipboard.

### Automatic `.ipynb` hot-reload

The host watches the open `.ipynb` file on disk every 1.5 seconds via SHA-256 content hashing. When an external agent or editor saves changes:

- If the pane has no unsaved local edits and no active cell runs, the notebook hot-reloads in place, preserving unchanged cell editors and content-hashed image blobs.
- If local edits are unsaved or a cell is queued/running, the pane keeps your local state intact and displays a **Reload from Disk** warning banner instead of overwriting your work.

### Closed-loop CLI helper and MCP server

`scripts/nb_agent.py` lets terminal agents inspect, edit, and execute notebooks atomically without provisioning or stopping Colab VMs:

```sh
python scripts/nb_agent.py read --notebook path/to/notebook.ipynb
python scripts/nb_agent.py edit --notebook path/to/notebook.ipynb --cell <id_or_idx> --source-file cell.py
python scripts/nb_agent.py run --notebook path/to/notebook.ipynb --session <session> --cell <id_or_idx>
```

To expose the same notebook tools to Claude Code over stdio MCP, run **Colab Notebook: Copy Claude Code MCP Command** from the palette or register the server directly:

```sh
claude mcp add notebook-colab -- "<python>" "<plugin-dir>/scripts/nb_agent.py" --mcp
```

## Streaming Bridge vs CLI Fallback

By default, the host launches `scripts/colab_bridge.py` inside the `google-colab-cli` Python virtual environment. The bridge holds one WebSocket connection per Colab session, streams `stdout`/`stderr`/`display_data`/`clear_output`/`update_display_data` live, supports `interrupt` without killing the kernel, and keeps `_own_kernel = False` so closing Tern never tears down your remote runtime.

If the venv Python is unavailable, `google-colab-cli` changes its internal API (bridge exit code `2`), the handshake times out, or the bridge exits repeatedly, the executor switches automatically to `colab exec -s <session> -f <tmp.ipynb> --timeout 0`. Outputs still appear and persist to disk when each cell finishes, and you can click the `CLI fallback` chip or run **Colab Notebook: Retry Streaming Bridge** at any time.

## Remote Working Directory Note

Remote Colab cells execute on the remote Google Colab VM (where `google-colab-cli` sets the kernel directory to `/content`), not in your local machine's working directory. Local `.ipynb` files are read and saved on your host machine; only cell code and outputs cross the wire.

## Development Tests

Run the Luau unit tests with `lune` and the Python bridge protocol tests with `unittest`:

```sh
lune run tests/notebook_spec.luau
lune run tests/executor_spec.luau
lune run tests/agent_prompt_spec.luau
python -m unittest discover -s tests -p "test_*.py"
```
