# AGENTS.md

Repository conventions for coding agents.

## Scope

`plugins/<id>/` is one Tern plugin. `plugin.toml` and the Luau entry define it; helper scripts sit beside them. There is no build step and no package manager.

## Rules

- Documentation and comments in English.
- Read Tern's plugin SDK before changing a view: the installed SDK writes `tern.d.luau` via `tern plugin types .`, and the book is at <https://docs.stencil.so/tern/>.
- Never commit secrets, tokens, session files, `*.db` sidecars, `__pycache__` / `*.pyc` files, or absolute paths from a developer machine.
- Keep window-half handlers inside the 50 ms budget. Move heavy file, SQLite, network, or runtime work into `host.luau` or a helper process started with `tern.process.run` / `tern.process.spawn`.
- Treat external tool data stores as read-only unless the task is explicitly a mutation or delete feature. Confirm destructive or billable actions (such as permanent deletion or provisioning/stopping remote Colab VMs) explicitly.
- Use `tern plugin link plugins/<dir>` and `tern plugin reload` to test. Watch for `plugin window entry failed to load` or CSS parse errors in Tern's log after edits.
- Run `node --check` on changed JavaScript helpers and run the plugin's unit tests (`lune run ...`, `python -B -m unittest ...`) when present before finishing.

## Pull requests

Keep one plugin per change when possible, update that plugin's README and screenshots, and bump its `plugin.toml` version for behavior changes.
