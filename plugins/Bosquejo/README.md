# Bosquejo

Bosquejo is a spatial directory explorer block for Tern. It projects local folders into a responsive grid of nested cards so you can inspect directory structure, Git status, and file previews without leaving Tern.

<p align="center">
  <img src="docs/bosquejo.png" alt="Bosquejo spatial directory explorer" width="820" />
</p>

| Compact overview (`c`) | Narrow preview drawer |
| :---: | :---: |
| <img src="docs/compact-view.png" alt="Bosquejo compact overview mode" width="390" /> | <img src="docs/preview-drawer.png" alt="Bosquejo narrow preview drawer" width="390" /> |

## What it does

- **Spatial drill-down cards.** Each directory renders as a card with a file-type composition bar, nested child modules, clickable grandchild chips, and direct file rows. Single-child directory chains collapse into compact paths.
- **Compact overview mode.** Press `c` or click **Compact** in the top bar to collapse cards into dense module chip summaries and one-line file previews. Expand or collapse any individual card from its right-click menu or by clicking a collapsed card's expand bar.
- **Multi-mode sorting and manual drag order.** Open the top-right **Settings** menu to sort cards, nested modules, and files by **Git priority**, **Name**, **File size**, **Card size**, **Modified**, **Created**, or **Manual (drag)** with an independent **Ascending** or **Descending** order toggle. **File size** orders by total bytes, while **Card size** orders by rendered card visual weight. **Git priority** keeps uncommitted changes ahead of clean entries, and pressing `g` or clicking **Git** hides clean entries while selecting the **Diff** preview tab. Drag folder cards directly on the grid in any browse sort mode to snapshot the current order and switch to **Manual (drag)** automatically (persisted per directory in `tern.kv`), or use **Move earlier** and **Move later** from a card's context menu when **Manual (drag)** is active.
- **In-tab Auto-Follow & Pin.** Bosquejo opens pinned to its folder by default. Press `p` or click the top-right **Pin** icon button to unpin and follow the focused pane's folder within the same tab (`Following` badge shown in the breadcrumb bar). Switching to a subfolder inside the current root drills immediately without rescanning, and switching across up to 8 recently visited roots restores from an in-memory LRU snapshot cache with silent background revalidation. Manually changing the root re-pins the pane.
- **Built-in Settings menu.** Click **Settings** in the top-right bar to switch sort mode, sort order, **Compact overview**, **Show hidden files**, **Background style**, and **Preview drawer** style from one place.
- **Sibling-jump breadcrumbs.** Click any segment in the breadcrumb bar to climb back up, or open its menu to switch directly to a sibling folder.
- **Native instant preview.** Selecting a file loads its preview in the right pane (or in a slide-over drawer on narrow panes) using Tern's native code, Markdown, media, and Git diff renderers. Code and Markdown Raw previews display inline Git gutter marks for added, modified, and deleted lines, and tracked diffs compare against `HEAD` to combine staged and unstaged changes.
- **Fuzzy folder jump.** Press `f` or click **Jump** to open Tern's fuzzy folder picker (`cx:pick`) and jump to any directory in the scanned tree, or climb directly to ancestor parent folders above the current root without typing a path.
- **Smart search filter.** Press `/` or click the bottom filter bar to search across the scanned tree. Folder-name matches render as deduplicated nested skeleton cards (with parent paths in the subtitle), while filename matches render as direct clickable file cards with leaf-first headers. Press `Escape` once to leave the input (keeping results for `j`/`k` navigation) and a second time to clear the filter.
- **Safe rename and delete.** Rename validates target names inside the root directory, and delete requires a two-step confirmation overlay.
- **Silent auto-refresh.** Bosquejo quietly rescans when a pane gains focus, a shell command finishes, or an agent turn finishes, updating only when files or Git status change. Press `r` at any time for a manual rescan.

## Install

From GitHub:

```sh
tern plugin install github.com/duzui300/tern-plugins/plugins/Bosquejo
tern plugin reload
```

From a local checkout:

```sh
tern plugin link plugins/Bosquejo
tern plugin reload
tern plugin list
```

## Entry points

- **Files pane button.** Click **Open in Bosquejo** in the built-in Files pane header to open the active local folder beside the current pane.
- **Command Palette.** Run **Open Bosquejo** (`plugin.bosquejo.open`) to open Bosquejo at the focused pane's working directory, or run **Open Bosquejo Beside** (`plugin.bosquejo.open-beside`) to open it in a split.
- **Block picker.** Create a **Bosquejo** block directly from the palette block list.

## Appearance

Customize Bosquejo's surface and preview drawer live from the top-right **Settings** menu (**Appearance**) or from the Command Palette. Selections persist in `tern.kv` and sync immediately across all open Bosquejo panes.

- **Background style** (`plugin.bosquejo.background-style`). Choose **Transparent** (follows Tern window transparency with no extra fill), **Theme (Default)** (matches `--bg-3`), or **Solid** (opaque background even in translucent windows).
- **Preview drawer** (`plugin.bosquejo.drawer-style`). Choose **Solid (Default)** (opaque drawer, 0 MB backdrop VRAM), **Translucent** (semi-transparent without blur, 0 MB backdrop VRAM), **Frosted Blur** (CSS `blur(12px)`, +8 MB VRAM), or **Liquid Glass** (Tern native `glass()` refraction, +12 MB VRAM).

## Keyboard shortcuts

| Key | Action |
| --- | --- |
| `j` / `k` or `↑` / `↓` | Move selection across visible files and update the live preview |
| `Enter` | Open the selected file beside in Tern |
| `Space` | Open the selected file in Tern's native glimpse preview |
| `o` | Open or change the root folder |
| `f` | Open the fuzzy folder jump picker (`cx:pick`), including parent folders above the current root |
| `g` | Toggle the Git-modified files filter (selects the Diff preview tab) |
| `c` | Toggle global Compact card overview mode |
| `p` | Toggle Pin / Auto-Follow for the focused pane in the current tab |
| `/` | Focus the bottom search filter (folder-name matches render nested skeleton cards; filename matches render direct file cards) |
| `Backspace` | Drill up one directory level |
| `F2` | Rename the selected file |
| `d` | Open the two-step delete confirmation modal for the selected file |
| `r` | Rescan the current root directory |
| `Escape` | Close an open modal or narrow preview drawer, clear the search or Git filter, or drill up one directory level when none are active |

To rename or delete a folder, right-click a folder card header or child module and choose **Rename…** or **Delete…** from its context menu.

## Mouse actions

- **Click** a file row to select it and open its preview (in the right split on wide panes, or in the slide-over drawer on narrow panes).
- **Double-click** a file row to open it directly in a separate pane beside Bosquejo without flashing or leaving the narrow preview drawer open.
- **Right-click** a file row, folder card header, or child module to open its context menu. Folder cards include **Collapse card** and **Expand card** actions at the top of the menu, plus **Move earlier** and **Move later** when **Manual (drag)** sort is active. Collapsed cards also offer an expand bar at the bottom of the card body.
- **Drag** folder cards on the grid in any browse sort mode to reorder them; dragging in a non-manual sort mode automatically snapshots the visible order and switches to **Manual (drag)** (persisted per directory in `tern.kv`). The **Current folder** card stays pinned first.

## Rename and two-step delete safety

Rename opens Tern's native prompt prefilled with the current name. Press `F2` to rename the selected file, or right-click any non-root folder card and choose **Rename…**. Before writing to disk, both `src/window.luau` and `helpers/fileops.js` reject empty names, path separators, `.`, `..`, existing sibling collisions, and any path outside the opened root.

Delete never removes a file or directory on a single press:

1. Press `d` for the selected file, click **Delete** in the preview header, or choose **Delete…** from a file or folder right-click context menu to open the confirmation overlay and review the exact relative path.
2. Click **Continue to final confirm** to arm step 2, then click **Delete permanently**. The host invokes `helpers/fileops.js delete` with `--confirm-delete` only after step 2 completes. The helper refuses root paths, `.git`, and any resolved target outside the root.

## Limitations

- **Local folders only.** Remote SSH or non-local hosts are not supported. Clicking the Files pane button or running a Bosquejo command on a remote host shows an error toast.
- **Requires Node in `PATH`.** Directory scanning (`helpers/scan.js`) and preview or file mutations (`helpers/fileops.js`) run through `node` with zero third-party packages.
- **Scan cap and ignore rules.** Scanning skips `.git`, `node_modules`, common build directories, and patterns in the root `.gitignore`, and caps large trees so renders stay responsive.
- **Design tradeoffs and SDK limits.** See [DESIGN_NOTES.md](docs/DESIGN_NOTES.md) for why Bosquejo cannot replace Tern's built-in Files block, why narrow previews keep a 160 ms double-click guard, and why `[[blocks]]` cannot stay pinned across tabs or sessions.
