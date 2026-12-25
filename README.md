# Tern Plugins

A small collection of plugins for [Tern](https://stencil.so/tern), Stencil's Rust-native neoterminal. Each plugin lives in its own directory under `plugins/`, with its own README, installation notes and screenshots.

## Plugins

| Plugin | What it does | Status |
| --- | --- | --- |
| [Agent Sessions](plugins/agent-sessions/README.md) | Browse local Claude Code, Antigravity, Pi, omp and Carly session histories in a native block, resume or focus live panes, Quick Resume from the palette, and tag them cleanly. | Available |
| [Bosquejo](plugins/Bosquejo/README.md) | A spatial drill-down directory explorer block with nested module cards, file-type composition bars, Git priority sorting, manual drag order, in-tab Auto-Follow, native instant preview, fuzzy folder jump, rename, and two-step delete. | Available |
| [Colab Notebook](plugins/NotebookColab/README.md) | Open, edit, and run local `.ipynb` notebooks on Google Colab via `google-colab-cli` with streaming outputs, inline plots, calm document canvas, cell-level 3-way merge, split-pane Agent Copilot handoffs, and a closed-loop CLI/MCP helper. | Available |
| [Flow Board](plugins/flowboard/README.md) | A responsive Markdown board with drag-and-drop lanes, balanced columns, layout animations, a docked card inspector, live disk sync, and in-place `TODO.md` editing. | Available |
| [NetEase](plugins/netease/README.md) | Now playing, cover art, lyrics drawer, play/pause, next and previous, per-app volume, Carly tools, and widget-bar controls for the NetEase Cloud Music desktop client. No login. | Available (Windows) |
| [Tab Design](plugins/tab-appearance/README.md) | Set a custom icon and background for each tab in the sidebar and horizontal tab bar using the native editor or Carly. | Available (macOS) |
| [Todo Canvas](plugins/TodoCanvas/README.md) | An interactive 19th-century uranographic constellation atlas for Markdown TODO files with semantic links, drag-and-drop group management, Quick-Capture, and lossless two-way sync. | Available |

## Install

From GitHub (replace `<plugin>` with any folder under `plugins/`):

```sh
tern plugin install github.com/duzui300/tern-plugins/plugins/NotebookColab
tern plugin reload
```

From a local checkout:

```sh
tern plugin link plugins/NotebookColab
tern plugin reload
```

`tern plugin install` copies the folder into Tern's plugin directory. `tern plugin link` keeps a checkout live for development. Run `tern plugin reload` after changes.

## Repository layout

```
plugins/
  agent-sessions/     Unified local AI agent session browser & quick resume (Luau + Node.js)
  Bosquejo/           Spatial drill-down directory explorer & instant preview (Luau + Node.js)
  flowboard/          Responsive Markdown Kanban board with live disk sync (Luau)
  netease/            NetEase Cloud Music player & widget controls (Luau + Windows C# helper)
  NotebookColab/      Google Colab .ipynb runner & Agent Copilot workflow (Luau + Python)
  tab-appearance/     Per-tab icons and backgrounds with a native macOS editor (Luau + Swift)
  TodoCanvas/         Uranographic constellation atlas for Markdown TODOs (Luau + Node.js)
```

Every plugin directory is self-contained with its `plugin.toml` manifest, Luau entry files (`host.luau` / `window.luau`), stylesheets, optional helper scripts, tests, README, and `docs/` screenshots. There is no build step and no package manager.

## Development

- [CONTRIBUTING.md](CONTRIBUTING.md): adding a plugin, local linking and release checks.
- [AGENTS.md](AGENTS.md): conventions for coding agents working in this repository.
- Tern's plugin SDK ships with Tern (`tern plugin types DIR` writes `tern.d.luau`), and the SDK book is at <https://docs.stencil.so/tern/>.

## License

MIT. See [LICENSE](LICENSE).
