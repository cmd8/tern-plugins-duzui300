# Bosquejo Design Notes & Tern 1.0.0 Constraints

Short notes on three recurring architecture and UX tradeoffs in Bosquejo.

## 1. Why Bosquejo cannot modify Tern's built-in Files block

Plugins cannot replace or inject views into Tern's built-in Files pane.

Under Tern 1.0.0 (`tern.d.luau`), the only public extension point on the Files pane is `tern.files.button`, which adds a button to the Files header (used by Bosquejo's **Open in Bosquejo** button). Plugins cannot register custom tabs or view modes inside the Files pane itself. Mounting a window panel via `tern.ui.mount` (`slot = "sidebar.panel"`) creates a separate sidebar panel and cannot replace the built-in Files renderer.

Integrating spatial cards directly into the built-in Files block as a toggleable view mode requires either a custom Files-view hook in Tern's plugin SDK or native support inside Tern itself.

## 2. Narrow preview drawer tradeoff: 160 ms double-click guard vs 0 ms instant open

Bosquejo reads regular files up to 96 KiB and non-SVG media in-process through `tern.fs.read` (under 1 ms, zero `node.exe` spawns) and fetches tracked diffs via direct async `git diff HEAD` (~45 ms). On wide split panes and when the narrow drawer is already open, switching previews takes under 2 ms.

When opening the slide-over drawer from a closed state in a narrow pane, there are two options:

- **Option A (chosen, 160 ms guard).** Single-click highlights the row immediately and waits 160 ms before opening the drawer. End-to-end open time is ~165 ms with full content rendered on the first frame (no `Loading preview...` flash), and double-clicking any file row opens it directly in a separate pane with zero drawer flash.
- **Option B (not chosen, 0 ms instant open).** Opening the drawer immediately on the first click matches the built-in Files pane's sub-5 ms open latency, but the right-side drawer covers the right column before the second click can land. Users would lose double-click on right-column files and have to rely on `Enter`, the drawer's **Open** button, or the context menu instead.

We chose Option A to preserve clean double-click open across the whole card grid while keeping single-click previews crisp and flicker-free.

## 3. Why Bosquejo cannot stay permanently pinned across tabs and sessions

In Tern 1.0.0, a `[[blocks]]` plugin pane lives strictly inside one tab of one session.

- `cx.layout:float` (PiP) only floats over a tiled leaf within its own tab.
- `cx.layout:park` hides the pane in the session's card deck instead of keeping it visible.
- Chasing tab switches by calling `cx.layout:move_to_tab` on `focus` mutates the session's layout tree across all attached windows and still cannot cross sessions or hosts.
- The only cross-tab persistent slot in Tern (`tern.ui.mount` with `slot = "sidebar.panel"`) cannot mount `[[blocks]]` or `host.luau` TSP views. It requires a separate restricted client-side UI bundle (`PaneUI` / `tern.kit`), and a narrow sidebar cannot comfortably display a multi-column spatial card grid.

Because of these SDK boundaries, Bosquejo stays a standard split block rather than hacking cross-tab layout moves.
