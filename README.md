# Tern Plugins

A small collection of plugins for [Tern](https://stencil.so/tern), Stencil's Rust-native neoterminal. Each plugin lives in its own directory under `plugins/`, with its own README, installation notes and screenshots.

## Plugins

| Plugin | What it does | Status |
| --- | --- | --- |
| [Agent Sessions](plugins/agent-sessions/README.md) | Browse local Claude Code, Antigravity, Pi, omp and Carly session histories in a native block, resume or focus live panes, Quick Resume from the palette, and tag them cleanly. | Available |
| [NetEase](plugins/netease/README.md) | Now playing, cover art, lyrics drawer, play/pause, next and previous, per-app volume, and widget-bar controls for the NetEase Cloud Music desktop client. No login. | Available (Windows) |
| [Flow Board](plugins/flowboard/README.md) | A responsive Markdown board with drag-and-drop lanes, balanced columns, a docked card inspector, live disk sync, and in-place `TODO.md` editing. | Available |
| [Todo Canvas](plugins/TodoCanvas/README.md) | An interactive 19th-century uranographic constellation atlas for Markdown TODO files with semantic links, drag-and-drop group management, Quick-Capture, and lossless two-way sync. | Available |
| [Bosquejo](plugins/Bosquejo/README.md) | A spatial drill-down directory explorer block with nested module cards, file-type composition bars, Git priority sorting, sibling-jump breadcrumbs, native instant preview, fuzzy folder jump, rename, and two-step delete. | Available |

## Install

From GitHub:

```sh
tern plugin install github.com/duzui300/tern-plugins/plugins/agent-sessions
```

From a local checkout:

```sh
tern plugin link plugins/agent-sessions
tern plugin reload
```

`tern plugin install` copies the folder into Tern's plugin directory. `tern plugin link` keeps a checkout live for development. Run `tern plugin reload` after changes.

## Repository layout

```
plugins/
  agent-sessions/     one self-contained plugin per directory
    plugin.toml
    window.luau
    scan.js
    transcript.js
    tags.js
    delete.js
    README.md
    docs/
```

Every plugin directory holds its manifest, Luau entry, helper scripts and documentation. Helper scripts are plain Node.js files beside the entry: no build step and no package manager.

## Development

- [CONTRIBUTING.md](CONTRIBUTING.md): adding a plugin, local linking and release checks.
- [AGENTS.md](AGENTS.md): conventions for coding agents working in this repository.
- Tern's plugin SDK ships with Tern (`tern plugin types DIR` writes `tern.d.luau`), and the SDK book is at <https://docs.stencil.so/tern/>.

## License

MIT. See [LICENSE](LICENSE).
