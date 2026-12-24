--!strict

local Notebook = require("./notebook")
local TextEdit = require("./textedit")
local ColabCli = require("./colab_cli")
local Executor = require("./executor")

export type CellRunState = "idle" | "queued" | "running" | "error"

export type BannerState = {
	kind: "info" | "warn" | "error",
	text: string,
	action: string?,
	action_label: string?,
}

export type ViewState = {
	path: string,
	doc: Notebook.NotebookDoc,
	dirty: boolean,
	session: string?,
	kernel_state: Executor.KernelState,
	exec_mode: Executor.ExecMode,
	peers: number,
	hardware: string?,
	fallback_reason: string?,
	selected_cell_id: string?,
	focused_cell_id: string?,
	editors: { [string]: TextEdit.EditorState },
	cell_run_state: { [string]: CellRunState },
	md_editing: { [string]: boolean },
	blob_cache: { [string]: string },
	banner: BannerState?,
	colab_bin: string?,
}

local MAX_TEXT_DISPLAY_BYTES = 65536
local MAX_IMAGE_DECODED_BYTES = 4 * 1024 * 1024

local View = {}

function View.cell_key(cell_id: string): string
	local escaped = string.gsub(cell_id, "[^A-Za-z0-9%-]", function(ch: string): string
		return string.format("_%02X", string.byte(ch))
	end)
	return "c-" .. escaped
end

function View.editor_node_id(cell_id: string): string
	return "main.scroll.cells." .. View.cell_key(cell_id) .. ".body.ed"
end

function View.parse_editor_node_id(node_id: string?, cells: { Notebook.Cell }): string?
	if type(node_id) ~= "string" or node_id == "" then
		return nil
	end
	for _, cell in ipairs(cells) do
		if View.editor_node_id(cell.id) == node_id then
			return cell.id
		end
	end
	return nil
end

local function truncate_for_display(text: string): (string, boolean, number)
	local total = #text
	if total <= MAX_TEXT_DISPLAY_BYTES then
		return text, false, total
	end
	return string.sub(text, 1, MAX_TEXT_DISPLAY_BYTES), true, total
end

local function format_bytes(n: number): string
	if n >= 1024 * 1024 then
		return string.format("%.1f MiB", n / (1024 * 1024))
	end
	if n >= 1024 then
		return string.format("%.1f KiB", n / 1024)
	end
	return tostring(n) .. " B"
end

local function line_gutter(source: string): { any }
	local count = 1
	local pos = 1
	while true do
		local nl = string.find(source, "\n", pos, true)
		if nl == nil then
			break
		end
		count += 1
		pos = nl + 1
	end
	local width = math.max(2, #tostring(count))
	local fmt = "%" .. tostring(width) .. "d "
	local gutter: { any } = {}
	for i = 1, count do
		gutter[i] = { tern.ui.span(string.format(fmt, i), "dim") }
	end
	return gutter
end

local function kernel_dot_tone(state: Executor.KernelState): string
	if state == "idle" then
		return "success"
	elseif state == "busy" then
		return "pending"
	elseif state == "connecting" or state == "restarting" then
		return "warning"
	elseif state == "error" then
		return "error"
	end
	return "muted"
end

local function kernel_status_word(state: Executor.KernelState): string
	if state == "idle" then
		return "Idle"
	elseif state == "busy" then
		return "Busy"
	elseif state == "connecting" then
		return "Connecting"
	elseif state == "restarting" then
		return "Restarting"
	elseif state == "error" then
		return "Error"
	end
	return "Disconnected"
end

local function render_truncated_notice(key: string, total: number): Node
	return tern.ui.node("text", {
		key = key,
		role = "nb.output-truncated",
		text = string.format(
			"Output truncated in preview (%s total; full output saved in .ipynb)",
			format_bytes(total)
		),
	})
end

local IMAGE_MIMES = { "image/png", "image/jpeg", "image/gif", "image/webp" }

local function resolve_image_blob(
	state: ViewState,
	cx: BlockCx,
	mime: string,
	b64: string
): (string?, string?)
	local approx_bytes = math.floor((#b64 * 3) / 4)
	if approx_bytes > MAX_IMAGE_DECODED_BYTES then
		return nil, string.format(
			"[Image omitted in preview (~%s > 4 MiB); saved in .ipynb]",
			format_bytes(approx_bytes)
		)
	end
	local cache_key = tern.sha256(mime .. "\0" .. b64)
	local cached = state.blob_cache[cache_key]
	if cached ~= nil then
		return cached, nil
	end
	local dec_ok, decoded = pcall(tern.base64.decode, b64)
	if not dec_ok or type(decoded) ~= "string" then
		return nil, "[Could not decode image output]"
	end
	if #decoded > MAX_IMAGE_DECODED_BYTES then
		return nil, string.format(
			"[Image omitted in preview (%s > 4 MiB); saved in .ipynb]",
			format_bytes(#decoded)
		)
	end
	local blob_id = cx:blob(decoded, mime)
	state.blob_cache[cache_key] = blob_id
	return blob_id, nil
end

local function render_output(state: ViewState, cx: BlockCx, out: Notebook.OutputItem, idx: number): { Node }
	local ui = tern.ui
	local prefix = "out-" .. tostring(idx)

	if out.output_type == "stream" then
		local raw = out.text or ""
		local shown, truncated, total = truncate_for_display(raw)
		local role = if out.name == "stderr"
			then "nb.output nb.output-stream nb.output-stderr"
			else "nb.output nb.output-stream"
		local nodes: { Node } = {
			ui.node("ansi", { key = prefix, text = shown, role = role }),
		}
		if truncated then
			table.insert(nodes, render_truncated_notice(prefix .. "-trunc", total))
		end
		return nodes
	end

	if out.output_type == "execute_result" or out.output_type == "display_data" then
		local data = out.data or {}
		for _, mime in ipairs(IMAGE_MIMES) do
			local b64 = data[mime]
			if type(b64) == "string" and b64 ~= "" then
				local blob_id, err_note = resolve_image_blob(state, cx, mime, b64)
				if blob_id ~= nil then
					return {
						ui.node("image", {
							key = prefix .. "-img",
							blob = blob_id,
							alt = "Cell output image",
							role = "nb.output nb.output-image",
						}),
					}
				end
				return {
					ui.node("text", {
						key = prefix .. "-imgerr",
						role = "nb.output nb.output-truncated",
						text = err_note or "[Image output unavailable]",
					}),
				}
			end
		end

		if type(data["text/markdown"]) == "string" then
			local shown, truncated, total = truncate_for_display(data["text/markdown"] :: string)
			local nodes: { Node } = {
				ui.node("md", {
					key = prefix .. "-md",
					text = shown,
					role = "nb.output nb.output-result",
					run = false,
				}),
			}
			if truncated then
				table.insert(nodes, render_truncated_notice(prefix .. "-trunc", total))
			end
			return nodes
		end

		if type(data["text/plain"]) == "string" then
			local shown, truncated, total = truncate_for_display(data["text/plain"] :: string)
			local nodes: { Node } = {
				ui.node("ansi", {
					key = prefix .. "-txt",
					text = shown,
					role = "nb.output nb.output-result",
				}),
			}
			if truncated then
				table.insert(nodes, render_truncated_notice(prefix .. "-trunc", total))
			end
			return nodes
		end

		if data["text/html"] ~= nil or data["image/svg+xml"] ~= nil then
			return {
				ui.node("text", {
					key = prefix .. "-rich",
					role = "nb.output nb.output-truncated",
					text = "[Rich HTML/SVG output saved in .ipynb]",
				}),
			}
		end

		return {}
	end

	if out.output_type == "error" then
		local ename = out.ename or "Error"
		local evalue = out.evalue or ""
		local headline = if evalue ~= "" then (ename .. ": " .. evalue) else ename
		local tb_text = table.concat(out.traceback or {}, "\n")
		local shown, truncated, total = truncate_for_display(tb_text)
		local children: { Node } = {
			ui.node("text", {
				key = "head",
				role = "nb.output-error-head",
				text = headline,
			}),
		}
		if shown ~= "" then
			table.insert(children, ui.node("ansi", { key = "tb", text = shown }))
		end
		if truncated then
			table.insert(children, render_truncated_notice("trunc", total))
		end
		return {
			ui.node("col", { key = prefix .. "-err", role = "nb.output nb.output-error" }, children),
		}
	end

	return {}
end

local function exec_badge_label(cell: Notebook.Cell, run_state: CellRunState): string
	if cell.cell_type == "markdown" then
		return "MD"
	elseif cell.cell_type == "raw" then
		return "RAW"
	elseif run_state == "running" then
		return "[*]"
	elseif run_state == "queued" then
		return "[…]"
	elseif cell.execution_count ~= nil then
		return "[" .. tostring(cell.execution_count) .. "]"
	end
	return "[ ]"
end

local function render_cell(state: ViewState, cx: BlockCx, cell: Notebook.Cell, idx: number, total: number): Node
	local ui = tern.ui
	local run_state: CellRunState = state.cell_run_state[cell.id] or "idle"
	local is_selected = state.selected_cell_id == cell.id
	local is_focused = state.focused_cell_id == cell.id
	local is_markdown = cell.cell_type == "markdown"
	local is_md_editing = is_markdown and (state.md_editing[cell.id] == true or is_focused)

	local roles: { string } = { "nb.cell" }
	if is_markdown then
		table.insert(roles, "nb.cell-markdown")
	end
	if is_selected then
		table.insert(roles, "nb.cell-selected")
	end
	if run_state == "running" then
		table.insert(roles, "nb.cell-running")
	elseif run_state == "queued" then
		table.insert(roles, "nb.cell-queued")
	elseif run_state == "error" then
		table.insert(roles, "nb.cell-error")
	end

	local tools: { Node } = {}
	if cell.cell_type == "code" then
		if run_state == "running" then
			table.insert(
				tools,
				ui.button("Stop", {
					key = "stop",
					icon = "stop",
					size = "sm",
					variant = "danger",
					title = "Interrupt running cell",
					actions = { click = "interrupt" },
				})
			)
		elseif run_state == "queued" then
			table.insert(
				tools,
				ui.button("Cancel", {
					key = "cancel",
					icon = "x",
					size = "sm",
					variant = "quiet",
					title = "Remove cell from queue",
					actions = { click = "cancel_cell=" .. cell.id },
				})
			)
		else
			table.insert(
				tools,
				ui.button("Run", {
					key = "run",
					icon = "play",
					size = "sm",
					variant = if is_selected then "primary" else "default",
					title = "Run cell (Shift+Enter)",
					actions = { click = "run_cell=" .. cell.id },
				})
			)
		end
	elseif is_markdown then
		if is_md_editing then
			table.insert(
				tools,
				ui.button("Preview", {
					key = "preview",
					icon = "eye",
					size = "sm",
					variant = "default",
					title = "Render Markdown (Shift+Enter or Esc)",
					actions = { click = "preview_md=" .. cell.id },
				})
			)
		else
			table.insert(
				tools,
				ui.button("Edit", {
					key = "edit",
					icon = "pen",
					size = "sm",
					variant = "quiet",
					title = "Edit Markdown (Enter)",
					actions = { click = "edit_md=" .. cell.id },
				})
			)
		end
	end

	table.insert(
		tools,
		ui.button("Ask", {
			key = "ask",
			icon = "sparkle",
			size = "sm",
			variant = if run_state == "error" then "default" else "quiet",
			tone = if run_state == "error" then "accent" else nil,
			title = if run_state == "error"
				then "Ask Agent to fix this failing cell"
				else "Ask Agent about this cell",
			actions = { click = "ask_cell=" .. cell.id },
		})
	)
	table.insert(
		tools,
		ui.button("", {
			key = "up",
			icon = "arrow-up",
			size = "sm",
			variant = "quiet",
			disabled = idx == 1,
			title = "Move cell up",
			actions = { click = "move_up=" .. cell.id },
		})
	)
	table.insert(
		tools,
		ui.button("", {
			key = "down",
			icon = "arrow-down",
			size = "sm",
			variant = "quiet",
			disabled = idx == total,
			title = "Move cell down",
			actions = { click = "move_down=" .. cell.id },
		})
	)
	table.insert(
		tools,
		ui.button(if is_markdown then "Code" else "Md", {
			key = "type",
			icon = "swap",
			size = "sm",
			variant = "quiet",
			title = if is_markdown then "Convert to Code cell (y)" else "Convert to Markdown cell (m)",
			actions = { click = "toggle_type=" .. cell.id },
		})
	)
	table.insert(
		tools,
		ui.button("", {
			key = "add",
			icon = "plus",
			size = "sm",
			variant = "quiet",
			title = "Insert code cell below (b)",
			actions = { click = "add_below=" .. cell.id },
		})
	)
	table.insert(
		tools,
		ui.button("", {
			key = "del",
			icon = "trash",
			size = "sm",
			variant = "quiet",
			title = "Delete cell (x)",
			actions = { click = "delete_cell=" .. cell.id },
		})
	)

	local type_label = if cell.cell_type == "code"
		then "Python"
		elseif cell.cell_type == "markdown" then "Markdown"
		else "Raw"

	local head = ui.node("row", {
		key = "head",
		role = "nb.cell-head",
		actions = { click = "select_cell=" .. cell.id },
	}, {
		ui.node("row", { key = "meta", role = "nb.cell-meta" }, {
			ui.node("text", {
				key = "exec",
				role = "nb.cell-exec-count",
				text = exec_badge_label(cell, run_state),
			}),
			ui.node("text", {
				key = "kind",
				role = "nb.cell-type",
				text = type_label,
			}),
		}),
		ui.node("row", { key = "tools", role = "nb.cell-tools" }, tools),
	})

	local body_child: Node
	if is_markdown and not is_md_editing then
		local trimmed = string.match(cell.source, "^%s*(.-)%s*$") or ""
		if trimmed == "" then
			body_child = ui.node("text", {
				key = "md-empty",
				role = "nb.cell-md-empty",
				text = "Empty Markdown cell (double-click to edit)",
				actions = {
					click = "select_cell=" .. cell.id,
					dblclick = "edit_md=" .. cell.id,
				},
			})
		else
			body_child = ui.node("md", {
				key = "md",
				role = "nb.cell-md",
				text = cell.source,
				run = false,
				actions = {
					click = "select_cell=" .. cell.id,
					dblclick = "edit_md=" .. cell.id,
				},
			})
		end
	else
		local ed = state.editors[cell.id]
		local cursor = if ed ~= nil then ed.cursor else TextEdit.utf16_len(cell.source)
		local anchor = if ed ~= nil and ed.anchor ~= ed.cursor then ed.anchor else nil
		local lang: string? = nil
		if cell.cell_type == "code" then
			lang = "python"
		elseif is_markdown then
			lang = "markdown"
		end
		local ed_props: { [string]: any } = {
			key = "ed",
			role = "nb.cell-editor",
			text = cell.source,
			cursor = cursor,
			anchor = anchor,
			lang = lang,
			highlight = lang ~= nil,
			placeholder = if cell.cell_type == "code"
				then "# Write Python code (Shift+Enter to run)"
				else "Write Markdown (Shift+Enter or Esc to preview)",
			aria = if cell.cell_type == "code" then "Python code cell" else "Markdown cell",
		}
		if cell.cell_type == "code" then
			ed_props.gutter = line_gutter(cell.source)
		end
		body_child = ui.node("editor", ed_props)
	end

	local body_props: { [string]: any } = { key = "body", role = "nb.cell-body" }
	if is_markdown and not is_md_editing then
		body_props.actions = {
			click = "select_cell=" .. cell.id,
			dblclick = "edit_md=" .. cell.id,
		}
	end
	local body = ui.node("col", body_props, { body_child })
	local card_children: { Node } = { head, body }

	if cell.cell_type == "code" and #cell.outputs > 0 then
		local output_nodes: { Node } = {}
		for oidx, out in ipairs(cell.outputs) do
			for _, node in ipairs(render_output(state, cx, out, oidx)) do
				table.insert(output_nodes, node)
			end
		end
		if #output_nodes > 0 then
			table.insert(card_children, ui.node("col", { key = "outputs", role = "nb.outputs" }, output_nodes))
		end
	end

	return ui.node("col", {
		key = View.cell_key(cell.id),
		role = table.concat(roles, " "),
	}, card_children)
end

local function render_toolbar(state: ViewState): Node
	local ui = tern.ui
	local filename = ColabCli.basename(state.path)
	if filename == "" then
		filename = "untitled.ipynb"
	end

	local session_label: string
	if state.session ~= nil and state.session ~= "" then
		local parts: { string } = { state.session }
		if state.hardware ~= nil and state.hardware ~= "" then
			table.insert(parts, state.hardware)
		end
		if state.peers > 1 then
			table.insert(parts, tostring(state.peers) .. " panes")
		end
		session_label = table.concat(parts, " · ")
	else
		session_label = "Pick Colab Session"
	end

	local left_items: { Node } = {
		ui.node("text", {
			key = "title",
			role = "nb.title",
			text = filename,
			title = state.path,
		}),
		ui.node("text", {
			key = "dirty",
			role = "nb.dirty-dot",
			text = "●",
			hidden = not state.dirty,
			title = "Unsaved changes",
		}),
		ui.node("row", {
			key = "session",
			role = "nb.session-chip",
			title = if state.session ~= nil
				then "Colab session (" .. kernel_status_word(state.kernel_state) .. ") — click to switch"
				else "Attach to a Google Colab session",
			actions = { click = "pick_session" },
		}, {
			ui.node("text", {
				key = "dot",
				role = "nb.kernel-dot",
				tone = kernel_dot_tone(state.kernel_state),
				text = "●",
			}),
			ui.node("text", {
				key = "name",
				text = session_label,
				truncate = "end",
			}),
		}),
	}

	if state.session ~= nil and state.session ~= "" then
		local mode_text = if state.exec_mode == "cli_fallback" then "CLI fallback" else "Bridge"
		local mode_props: { [string]: any } = {
			key = "mode",
			role = "nb.mode-chip",
			text = mode_text,
			title = if state.exec_mode == "cli_fallback"
				then (state.fallback_reason or "CLI fallback mode") .. " — click to retry streaming bridge"
				else "Persistent streaming Python bridge",
		}
		if state.exec_mode == "cli_fallback" or state.kernel_state == "error" then
			mode_props.actions = { click = "retry_bridge" }
		end
		table.insert(left_items, ui.node("text", mode_props))
	end

	local is_busy = state.kernel_state == "busy" or state.kernel_state == "restarting"
	local right_items: { Node } = {
		ui.button("Run All", {
			key = "run-all",
			icon = "fast-forward",
			size = "sm",
			title = "Run all code cells in order",
			actions = { click = "run_all" },
		}),
	}
	if is_busy then
		table.insert(
			right_items,
			ui.button("Interrupt", {
				key = "interrupt",
				icon = "stop",
				size = "sm",
				variant = "danger",
				title = "Interrupt remote kernel",
				actions = { click = "interrupt" },
			})
		)
	end
	table.insert(
		right_items,
		ui.button("Restart", {
			key = "restart",
			icon = "repeat",
			size = "sm",
			variant = "quiet",
			disabled = state.session == nil,
			title = "Restart remote Colab kernel",
			actions = { click = "restart" },
		})
	)
	table.insert(
		right_items,
		ui.button("Save", {
			key = "save",
			icon = "save",
			size = "sm",
			variant = if state.dirty then "primary" else "default",
			title = "Save notebook (Ctrl+S)",
			actions = { click = "save" },
		})
	)
	table.insert(
		right_items,
		ui.button("Ask Agent", {
			key = "ask-agent",
			icon = "sparkle",
			size = "sm",
			variant = "default",
			title = "Send notebook context to an Agent split pane",
			actions = { click = "ask_agent" },
		})
	)
	table.insert(
		right_items,
		ui.button("+ Code", {
			key = "add-code",
			size = "sm",
			variant = "quiet",
			title = "Add code cell",
			actions = { click = "add_code" },
		})
	)
	table.insert(
		right_items,
		ui.button("+ Md", {
			key = "add-md",
			size = "sm",
			variant = "quiet",
			title = "Add Markdown cell",
			actions = { click = "add_md" },
		})
	)

	return ui.node("row", { key = "toolbar", role = "nb.toolbar" }, {
		ui.node("row", { key = "left", role = "nb.toolbar-left" }, left_items),
		ui.node("row", { key = "right", role = "nb.toolbar-right" }, right_items),
	})
end

local function render_banner(banner: BannerState): Node
	local ui = tern.ui
	local modifier = if banner.kind == "error"
		then "nb.banner-error"
		elseif banner.kind == "warn" then "nb.banner-warn"
		else "nb.banner-info"

	local controls: { Node } = {}
	if banner.action ~= nil and banner.action ~= "" then
		table.insert(
			controls,
			ui.button(banner.action_label or "Action", {
				key = "act",
				size = "sm",
				variant = "default",
				actions = { click = banner.action },
			})
		)
	end
	table.insert(
		controls,
		ui.button("", {
			key = "dismiss",
			icon = "x",
			size = "sm",
			variant = "quiet",
			title = "Dismiss",
			actions = { click = "dismiss_banner" },
		})
	)

	return ui.node("row", { key = "banner", role = "nb.banner " .. modifier }, {
		ui.node("text", { key = "msg", text = banner.text, grow = 1 }),
		ui.node("row", { key = "acts", gap = "xs" }, controls),
	})
end

local function render_dock(state: ViewState): Node
	local ui = tern.ui
	local left_parts: { any } = {}
	if state.session ~= nil and state.session ~= "" then
		table.insert(left_parts, ui.span(state.session, "strong"))
		table.insert(left_parts, ui.span(" · " .. kernel_status_word(state.kernel_state), "muted"))
		if state.hardware ~= nil and state.hardware ~= "" then
			table.insert(left_parts, ui.span(" · " .. state.hardware, "muted"))
		end
		table.insert(
			left_parts,
			ui.span(if state.exec_mode == "cli_fallback" then " · CLI fallback" else " · Bridge", "dim")
		)
	else
		table.insert(left_parts, ui.span("No Colab session attached", "muted"))
	end

	local mode_hint = if state.focused_cell_id ~= nil
		then "Edit mode  ·  Shift+Enter Run  ·  Ctrl+S Save  ·  Esc Command"
		else "Command mode  ·  j/k Select  ·  Enter Edit  ·  a/b Insert  ·  x Delete  ·  Shift+Enter Run"

	return ui.node("row", { key = "dock", role = "nb.dock" }, {
		ui.node("text", { key = "status", spans = left_parts }),
		ui.node("text", { key = "hints", spans = { ui.span(mode_hint, "dim") } }),
	})
end

function View.render(state: ViewState, cx: BlockCx): BlockView
	local ui = tern.ui
	local main_children: { Node } = {
		render_toolbar(state),
	}

	if state.banner ~= nil then
		table.insert(main_children, render_banner(state.banner))
	end

	local cells = state.doc.cells
	local scroll_child: Node
	if #cells == 0 then
		scroll_child = ui.node("col", { key = "empty", role = "nb.empty" }, {
			ui.text({ ui.span("This notebook has no cells yet.", "strong") }),
			ui.text({ ui.span("Add a Python or Markdown cell to get started.", "muted") }),
			ui.node("row", { key = "acts", gap = "sm" }, {
				ui.button("+ Add Code Cell", {
					key = "add-code",
					variant = "primary",
					actions = { click = "add_code" },
				}),
				ui.button("+ Add Markdown Cell", {
					key = "add-md",
					actions = { click = "add_md" },
				}),
			}),
		})
	else
		local cards: { Node } = {}
		for i, cell in ipairs(cells) do
			cards[i] = render_cell(state, cx, cell, i, #cells)
		end
		scroll_child = ui.node("col", { key = "cells", role = "nb.cells" }, cards)
	end

	table.insert(
		main_children,
		ui.node("scroll", { key = "scroll", role = "nb.scroll", grow = 1 }, { scroll_child })
	)

	local footer = ui.node("row", { key = "footer", role = "nb.footer" }, {
		ui.node("row", { key = "add", gap = "xs" }, {
			ui.button("Code Cell", {
				key = "code",
				icon = "plus",
				size = "sm",
				variant = "quiet",
				actions = { click = "add_code" },
			}),
			ui.button("Markdown Cell", {
				key = "md",
				icon = "plus",
				size = "sm",
				variant = "quiet",
				actions = { click = "add_md" },
			}),
		}),
		ui.node("text", {
			key = "count",
			text = string.format("%d %s", #cells, if #cells == 1 then "cell" else "cells"),
		}),
	})
	table.insert(main_children, footer)

	return {
		main = ui.col(main_children),
		dock = ui.col({ render_dock(state) }),
	}
end

return View
