# Colab Notebook (`notebook-colab`)

A Tern plugin for opening, editing, and executing local `.ipynb` notebooks against a Google Colab runtime through `google-colab-cli`, paired with a split-pane Agent Copilot workflow.

<p align="center">
  <img src="docs/canvas-dark.png" alt="Colab Notebook calm document canvas in dark theme" width="820" />
</p>

| Light theme | Split-pane Copilot & 3-way merge |
| :---: | :---: |
| <img src="docs/canvas-light.png" alt="Colab Notebook calm document canvas in light theme" width="460" /> | <img src="docs/split-copilot.png" alt="Colab Notebook narrow split pane after live 3-way merge" width="320" /> |

## Prerequisites

1. Install [`google-colab-cli`](https://github.com/googlecolab/colab-cli) (for example via `uv tool install google-colab-cli`).
2. Sign in once from a terminal:

```sh
colab usage
```

This plugin never creates or stops a Colab VM automatically. Provisioning (`colab new`) and stopping (`colab stop`) always require explicit user confirmation.

## Install

From GitHub:

```sh
tern plugin install github.com/duzui300/tern-plugins/plugins/NotebookColab
tern plugin reload
```

From a local checkout:

```sh
tern plugin link plugins/NotebookColab
tern plugin reload
tern plugin list
```

Opening any `.ipynb` file from the Files pane, command palette, drag-and-drop, or links opens it in the Colab Notebook block. `tern open <file.ipynb>` and in-place replaces stay unrouted so Tern's built-in file and local notebook views remain reachable.

## Features

- **Calm document canvas.** Borderless two-column cell layout with a left execution gutter, live running spinner and elapsed timer, completed cell durations, recessed Python editors, canvas-native Markdown previews (double-click or press `Enter` to edit), and a single compact toolbar plus native Tern `status` dock that stay clean down to 600 px split-pane width.
- **Focused cell chrome and native right-click menu.** Only the selected cell shows an action strip (with one primary **Run** button). Every cell exposes a native right-click menu for running the cell, running above/below, asking or fixing with an Agent, reordering, converting type, collapsing or clearing outputs, and deleting.
- **Full nbformat 4.x fidelity.** Opens and saves `.ipynb` files while preserving unknown top-level, cell, and output keys, source formatting, and existing disk cell IDs.
- **Streaming remote execution.** Shares one persistent bridge process and FIFO execution queue per Colab session across multiple open notebook panes, routing `stdout`, `stderr`, ANSI text, Markdown, tracebacks, and inline PNG/JPEG/GIF/WebP images strictly to the owning pane.
- **Cell-level 3-way merge and Copilot provenance.** External Agent edits to disjoint cells merge seamlessly without interrupting local editing (edits arriving during an active run are deferred and auto-merged as soon as execution completes). A contextual Copilot strip summarizes edited, added, ran, or removed cells with one-click **Jump**, **Run Changed** (edited/added code cells), and conflict-safe **Undo**.
- **Single-pane ACP Agent Copilot.** Defaults to Tern's native ACP split (`tern acp claude`, configurable via **Default ACP agent…**). Each notebook stays bound to one persistent Agent pane, auto-attaching any live ACP pane already open in the same tab so **Analyze**, **Fix with Agent**, **Send notebook summary**, and **Ask…** route there without spawning duplicates. Prompts sent while the connected agent is working queue automatically and flush when it becomes idle.
- **Palette commands (`Colab Notebook: ...`).** Run all, above, or below selected cell; pick, create, or stop sessions; interrupt or restart the kernel; save or reload from disk; ask an Agent, send a notebook summary, connect or switch agents, focus the connected Agent, pick the default ACP preset, or open a new ACP split; copy the MCP command; and retry the streaming bridge.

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

## Agent Integration (Tern ACP)

### Persistent ACP Copilot, Auto-Attach, and Busy Queuing

- **Default Tern ACP split.** New Agent splits launch `tern acp claude` by default. Open **Default ACP agent…** from the toolbar `…` menu (or the command palette) to choose Claude Code, Codex, Antigravity, GitHub Copilot, Mistral Vibe, or Tern's default `settings.agent_command`.
- **One persistent Agent pane per notebook.** Opening a notebook automatically attaches to any live ACP Agent pane already open in the same tab. **Copilot**, **Ask…**, **Send notebook summary**, **Fix with Agent** (traceback plus upstream executed cells), and **Analyze** (up to 4 exported `PNG`/`JPEG`/`GIF`/`WebP` figures) route prompts to that bound pane via `cx.agents:try_ask` instead of spawning duplicate splits.
- **Automatic busy prompt queue.** If you click **Analyze**, **Fix with Agent**, or **Ask…** while the connected Agent is mid-turn, the prompt queues (up to 8 entries) and flushes automatically as soon as the Agent returns to idle.
- **Live companion controls.** The toolbar **Copilot** button and bottom status dock display live agent name, state (`Live`, `Working`, `Input`), and queued prompt count. Click the dock badge to jump straight to the connected Agent pane, or use the toolbar `…` menu for **Connect / Switch Agent…**, **Focus**, **Interrupt**, **Send notebook summary**, **Clear queued prompts**, and **Open new ACP split…**.

### Automatic 3-way merge and Undo Agent Edit

The host watches the open `.ipynb` file on disk every 1.5 seconds via SHA-256 content hashing:

- Disjoint edits by an external agent merge cleanly with unsaved local edits in other cells, preserving your cursor and editor focus.
- External edits arriving while a cell is running are deferred and auto-merged once execution finishes.
- Changed cells are tagged (`Agent edited`, `Agent added`, `Agent ran`, or `Agent removed`) and surfaced in a dismissible Copilot strip with **Jump**, **Run Changed** (runs edited and added code cells), and conflict-safe **Undo**.
- Overlapping edits to the same cell keep your local state safe and show a **Reload from disk** warning strip.

### Closed-loop CLI helper and MCP server

`scripts/nb_agent.py` lets terminal agents inspect, patch, edit, and execute notebooks atomically without provisioning or stopping Colab VMs:

```sh
python scripts/nb_agent.py read --notebook path/to/notebook.ipynb
python scripts/nb_agent.py patch --notebook path/to/notebook.ipynb --cell <id_or_idx> --old "lr = 1e-2" --new "lr = 1e-3"
python scripts/nb_agent.py edit --notebook path/to/notebook.ipynb --cell <id_or_idx> --source-file cell.py
python scripts/nb_agent.py run --notebook path/to/notebook.ipynb --session <session> --cell <id_or_idx>
```

To expose the same 8 notebook tools (`notebook_read`, `notebook_get_outputs`, `notebook_edit_cell`, `notebook_patch_cell`, `notebook_add_cell`, `notebook_delete_cell`, `notebook_run`, `colab_list_sessions`) to Claude Code over stdio MCP, select **Copy MCP command** from the toolbar `…` menu (or the command palette), or register the server directly:

```sh
claude mcp add notebook-colab -- "<python>" "<plugin-dir>/scripts/nb_agent.py" --mcp
```

## Streaming Bridge vs CLI Fallback

By default, the host launches `scripts/colab_bridge.py` inside the `google-colab-cli` Python virtual environment. The bridge holds one WebSocket connection per Colab session, streams `stdout`/`stderr`/`display_data`/`clear_output`/`update_display_data` live, supports `interrupt` without killing the kernel, and keeps `_own_kernel = False` so closing Tern never tears down your remote runtime.

If the venv Python is unavailable, `google-colab-cli` changes its internal API (bridge exit code `2`), the handshake times out, or the bridge exits repeatedly, the executor switches automatically to `colab exec -s <session> -f <tmp.ipynb> --timeout 0`. A `CLI fallback` chip appears in the toolbar so you can click it or run **Colab Notebook: Retry Streaming Bridge** at any time.

## Limitations

- **Remote working directory.** Remote Colab cells execute on the Google Colab VM (where `google-colab-cli` sets the kernel directory to `/content`), not in your local working directory. Local `.ipynb` files are read and saved on your host machine; only cell code and outputs cross the wire.
- **No interactive widgets or `stdin` prompts.** Because Tern blocks render native elements rather than a webview, `input()`, `getpass()`, `%matplotlib widget`, `ipywidgets`, and JavaScript-heavy HTML outputs (such as Plotly JS or Altair/Vega) are not interactive. Static rendered images (`PNG`, `JPEG`, `GIF`, `WebP`), Markdown, ANSI streams, and error tracebacks render natively.
- **No automatic VM lifecycle.** Provisioning (`colab new`) and terminating (`colab stop`) runtimes always require explicit user confirmation.

## Development Tests

Run the Luau unit tests with `lune` and the Python tests with `unittest`:

```sh
lune run tests/notebook_spec.luau
lune run tests/copilot_link_spec.luau
lune run tests/executor_spec.luau
lune run tests/agent_prompt_spec.luau
python -B -m unittest discover -s tests -p "test_*.py"
```

## License

MIT. See the repository [LICENSE](../../LICENSE).
