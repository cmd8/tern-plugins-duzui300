--!strict

local Notebook = require("./notebook")
local TextEdit = require("./textedit")
local Executor = require("./executor")
local AgentPrompt = require("./agent_prompt")
local CopilotLink = require("./copilot_link")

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
	agent_changes: { [string]: AgentPrompt.AgentChangeKind }?,
	agent_changed_list: { AgentPrompt.AgentChangeEntry }?,
	pre_agent_doc: Notebook.NotebookDoc?,
	collapsed_outputs: { [string]: boolean }?,
	cell_started_at: { [string]: number }?,
	cell_duration_ms: { [string]: number }?,
	copilot: CopilotLink.CopilotStatus?,
	now_ms: number?,
}

local MAX_TEXT_DISPLAY_BYTES = 65536
local MAX_IMAGE_DECODED_BYTES = 4 * 1024 * 1024
local MAX_TOOLBAR_AGENT_CHARS = 16
local IMAGE_MIMES = { "image/png", "image/jpeg", "image/gif", "image/webp" }

local View = {}

function View.cell_key(cell_id: string): string
	local escaped = string.gsub(cell_id, "[^A-Za-z0-9%-]", function(ch: string): string
		return string.format("_%02X", string.byte(ch))
	end)
	return "c-" .. escaped
end

function View.editor_node_id(cell_id: string): string
	return "main.scroll.cells." .. View.cell_key(cell_id) .. ".main.body.ed"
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

local function truncate_label(s: string, max_chars: number): string
	if max_chars <= 0 then
		return ""
	end
	local char_len = utf8.len(s)
	if char_len == nil then
		if #s <= max_chars then
			return s
		end
		if max_chars == 1 then
			return "…"
		end
		return string.sub(s, 1, max_chars - 1) .. "…"
	end
	if char_len <= max_chars then
		return s
	end
	if max_chars == 1 then
		return "…"
	end
	local cut_byte = utf8.offset(s, max_chars)
	if cut_byte == nil then
		return s
	end
	return string.sub(s, 1, cut_byte - 1) .. "…"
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

local function agent_change_label(kind: AgentPrompt.AgentChangeKind): string
	if kind == "added" then
		return "Agent added"
	elseif kind == "ran" then
		return "Agent ran"
	elseif kind == "deleted" then
		return "Agent removed"
	end
	return "Agent edited"
end

local function cell_has_image_output(cell: Notebook.Cell): boolean
	for _, out in ipairs(cell.outputs) do
		if (out.output_type == "display_data" or out.output_type == "execute_result") and out.data ~= nil then
			for _, mime in ipairs(IMAGE_MIMES) do
				local val = out.data[mime]
				if type(val) == "string" and val ~= "" then
					return true
				end
			end
		end
	end
	return false
end

local function cell_has_analyzable_output(cell: Notebook.Cell): boolean
	if cell_has_image_output(cell) then
		return true
	end
	for _, out in ipairs(cell.outputs) do
		if out.output_type == "execute_result" or out.output_type == "display_data" then
			return true
		end
		if out.output_type == "stream" and type(out.text) == "string" and string.match(out.text, "%S") ~= nil then
			return true
		end
	end
	return false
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

local function render_output(
	state: ViewState,
	cx: BlockCx,
	cell_id: string,
	out: Notebook.OutputItem,
	idx: number
): { Node }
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
			ui.node("row", { key = "head-row", role = "nb.output-error-row" }, {
				ui.node("text", {
					key = "head",
					role = "nb.output-error-head",
					text = headline,
					grow = 1,
				}),
				ui.button("Fix with Agent", {
					key = "fix",
					icon = "sparkle",
					size = "sm",
					variant = "quiet",
					tone = "accent",
					title = "Send traceback and upstream context to Agent",
					actions = { click = "fix_cell=" .. cell_id },
				}),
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

local function build_cell_context_menu(
	cell: Notebook.Cell,
	idx: number,
	total: number,
	has_error: boolean,
	is_collapsed: boolean
): { any }
	local is_markdown = cell.cell_type == "markdown"
	local items: { any } = {}

	if cell.cell_type == "code" then
		table.insert(items, {
			id = "run_cell=" .. cell.id,
			label = "Run cell",
			icon = "play",
			keys = { "shift", "Enter" },
		})
		table.insert(items, {
			id = "run_above=" .. cell.id,
			label = "Run above",
			icon = "arrow-up",
			disabled = idx == 1,
		})
		table.insert(items, {
			id = "run_below=" .. cell.id,
			label = "Run below",
			icon = "arrow-down",
		})
		table.insert(items, "-")
	end

	table.insert(items, {
		id = "ask_cell=" .. cell.id,
		label = "Ask Agent…",
		icon = "sparkle",
	})
	if has_error then
		table.insert(items, {
			id = "fix_cell=" .. cell.id,
			label = "Fix error with Agent",
			icon = "wand",
		})
	end
	if cell.cell_type == "code" and cell_has_analyzable_output(cell) and not has_error then
		table.insert(items, {
			id = "analyze_cell=" .. cell.id,
			label = "Analyze output with Agent",
			icon = "sparkle",
		})
	end

	table.insert(items, "-")
	table.insert(items, {
		id = "move_up=" .. cell.id,
		label = "Move up",
		icon = "arrow-up",
		disabled = idx == 1,
	})
	table.insert(items, {
		id = "move_down=" .. cell.id,
		label = "Move down",
		icon = "arrow-down",
		disabled = idx == total,
	})
	table.insert(items, {
		id = "toggle_type=" .. cell.id,
		label = if is_markdown then "Convert to Code" else "Convert to Markdown",
		icon = "swap",
	})
	table.insert(items, {
		id = "add_below=" .. cell.id,
		label = "Insert code below",
		icon = "plus",
	})

	if cell.cell_type == "code" and #cell.outputs > 0 then
		table.insert(items, "-")
		table.insert(items, {
			id = "clear_cell_output=" .. cell.id,
			label = "Clear output",
			icon = "eraser",
		})
		table.insert(items, {
			id = "toggle_collapse_output=" .. cell.id,
			label = if is_collapsed then "Expand output" else "Collapse output",
			icon = if is_collapsed then "expand" else "shrink",
		})
	end

	table.insert(items, "-")
	table.insert(items, {
		id = "delete_cell=" .. cell.id,
		label = "Delete cell",
		icon = "trash",
		danger = true,
	})

	return items
end

local function render_cell(
	state: ViewState,
	cx: BlockCx,
	cell: Notebook.Cell,
	idx: number,
	total: number,
	now_ms: number
): Node
	local ui = tern.ui
	local run_state: CellRunState = state.cell_run_state[cell.id] or "idle"
	local is_selected = state.selected_cell_id == cell.id
	local is_focused = state.focused_cell_id == cell.id
	local is_markdown = cell.cell_type == "markdown"
	local is_md_editing = is_markdown and (state.md_editing[cell.id] == true or is_focused)
	local agent_change = if state.agent_changes ~= nil then state.agent_changes[cell.id] else nil
	local is_collapsed = state.collapsed_outputs ~= nil and state.collapsed_outputs[cell.id] == true
	local has_error = run_state == "error" or (cell.cell_type == "code" and Notebook.has_error_output(cell.outputs))

	local roles: { string } = { "nb.cell" }
	if is_markdown then
		table.insert(roles, "nb.cell-markdown")
		if not is_md_editing then
			table.insert(roles, "nb.cell-md-preview")
		end
	end
	if is_selected then
		table.insert(roles, "nb.cell-selected")
	end
	if agent_change ~= nil then
		table.insert(roles, "nb.cell-agent")
	end
	if run_state == "running" then
		table.insert(roles, "nb.cell-running")
	elseif run_state == "queued" then
		table.insert(roles, "nb.cell-queued")
	elseif has_error then
		table.insert(roles, "nb.cell-error")
	end

	local gutter_children: { Node } = {}
	if cell.cell_type == "code" then
		local run_btn: Node
		local exec_text: string
		if run_state == "running" then
			run_btn = ui.button("", {
				key = "stop",
				role = "nb.gutter-run",
				icon = "stop",
				size = "sm",
				variant = "quiet",
				tone = "error",
				title = "Interrupt kernel",
				actions = { click = "interrupt" },
			})
			exec_text = "[*]"
		elseif run_state == "queued" then
			run_btn = ui.button("", {
				key = "cancel",
				role = "nb.gutter-run",
				icon = "x",
				size = "sm",
				variant = "quiet",
				title = "Cancel queued run",
				actions = { click = "cancel_cell=" .. cell.id },
			})
			exec_text = "[…]"
		else
			run_btn = ui.button("", {
				key = "run",
				role = "nb.gutter-run",
				icon = "play",
				size = "sm",
				variant = "quiet",
				title = "Run cell (Shift+Enter)",
				actions = { click = "run_cell=" .. cell.id },
			})
			exec_text = if cell.execution_count ~= nil
				then ("[" .. tostring(cell.execution_count) .. "]")
				else "[ ]"
		end

		table.insert(
			gutter_children,
			ui.node("row", { key = "row", role = "nb.gutter-row" }, {
				run_btn,
				ui.node("text", {
					key = "exec",
					role = "nb.cell-exec-count",
					text = exec_text,
					actions = { click = "select_cell=" .. cell.id },
				}),
			})
		)

		if run_state == "running" then
			local started = if state.cell_started_at ~= nil then state.cell_started_at[cell.id] else nil
			local age_ms = if started ~= nil then math.max(0, now_ms - started) else 0
			table.insert(
				gutter_children,
				ui.node("row", { key = "meta", role = "nb.gutter-meta" }, {
					ui.node("spinner", { key = "spin", style = "dots", tone = "accent" }),
					ui.node("elapsed", { key = "el", age = age_ms }),
				})
			)
		elseif run_state ~= "queued" then
			local dur_ms = if state.cell_duration_ms ~= nil then state.cell_duration_ms[cell.id] else nil
			if dur_ms ~= nil then
				table.insert(gutter_children, ui.node("elapsed", { key = "dur", stopped = dur_ms }))
			end
		end
	elseif agent_change ~= nil then
		table.insert(
			gutter_children,
			ui.node("text", { key = "dot", role = "nb.gutter-dot", tone = "accent", text = "●" })
		)
	else
		-- Tern omits empty col nodes; keep a space so non-code cells retain the 64px gutter alignment.
		table.insert(
			gutter_children,
			ui.node("text", { key = "spacer", role = "nb.gutter-spacer", text = " " })
		)
	end

	local gutter = ui.node("col", {
		key = "gutter",
		role = "nb.gutter",
		actions = { click = "select_cell=" .. cell.id },
	}, gutter_children)

	local main_children: { Node } = {}

	if agent_change ~= nil then
		table.insert(
			main_children,
			ui.node("text", {
				key = "provenance",
				role = "nb.agent-tag",
				text = agent_change_label(agent_change),
			})
		)
	end

	local float_tools: { Node } = {}
	if cell.cell_type == "code" then
		table.insert(
			float_tools,
			ui.button("Ask…", {
				key = "ask",
				icon = "sparkle",
				size = "sm",
				variant = "quiet",
				title = "Ask Agent about this cell",
				actions = { click = "ask_cell=" .. cell.id },
			})
		)
		if idx > 1 then
			table.insert(
				float_tools,
				ui.button("", {
					key = "up",
					icon = "arrow-up",
					size = "sm",
					variant = "quiet",
					title = "Move cell up",
					actions = { click = "move_up=" .. cell.id },
				})
			)
		end
		if idx < total then
			table.insert(
				float_tools,
				ui.button("", {
					key = "down",
					icon = "arrow-down",
					size = "sm",
					variant = "quiet",
					title = "Move cell down",
					actions = { click = "move_down=" .. cell.id },
				})
			)
		end
		table.insert(
			float_tools,
			ui.button("", {
				key = "del",
				icon = "trash",
				size = "sm",
				variant = "quiet",
				title = "Delete cell (x)",
				actions = { click = "delete_cell=" .. cell.id },
			})
		)
	elseif is_markdown then
		if is_md_editing then
			table.insert(
				float_tools,
				ui.button("Done", {
					key = "preview",
					icon = "eye",
					size = "sm",
					variant = "primary",
					title = "Render Markdown (Shift+Enter or Esc)",
					actions = { click = "preview_md=" .. cell.id },
				})
			)
			table.insert(
				float_tools,
				ui.button("Ask…", {
					key = "ask",
					icon = "sparkle",
					size = "sm",
					variant = "quiet",
					title = "Ask Agent about this cell",
					actions = { click = "ask_cell=" .. cell.id },
				})
			)
		else
			table.insert(
				float_tools,
				ui.button("Edit", {
					key = "edit",
					icon = "pen",
					size = "sm",
					variant = "quiet",
					title = "Edit Markdown (Enter)",
					actions = { click = "edit_md=" .. cell.id },
				})
			)
			table.insert(
				float_tools,
				ui.button("Ask…", {
					key = "ask",
					icon = "sparkle",
					size = "sm",
					variant = "quiet",
					title = "Ask Agent about this cell",
					actions = { click = "ask_cell=" .. cell.id },
				})
			)
			table.insert(
				float_tools,
				ui.button("Code", {
					key = "type",
					icon = "swap",
					size = "sm",
					variant = "quiet",
					title = "Convert to Code cell (y)",
					actions = { click = "toggle_type=" .. cell.id },
				})
			)
			table.insert(
				float_tools,
				ui.button("", {
					key = "del",
					icon = "trash",
					size = "sm",
					variant = "quiet",
					title = "Delete cell (x)",
					actions = { click = "delete_cell=" .. cell.id },
				})
			)
		end
	else
		table.insert(
			float_tools,
			ui.button("Code", {
				key = "type",
				icon = "swap",
				size = "sm",
				variant = "quiet",
				title = "Convert to Code cell (y)",
				actions = { click = "toggle_type=" .. cell.id },
			})
		)
		table.insert(
			float_tools,
			ui.button("", {
				key = "del",
				icon = "trash",
				size = "sm",
				variant = "quiet",
				title = "Delete cell (x)",
				actions = { click = "delete_cell=" .. cell.id },
			})
		)
	end

	table.insert(
		main_children,
		ui.node("row", { key = "float-bar", role = "nb.cell-float-bar" }, float_tools)
	)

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
	table.insert(main_children, ui.node("col", body_props, { body_child }))

	if cell.cell_type == "code" and #cell.outputs > 0 then
		if is_collapsed then
			local count = #cell.outputs
			local summary = string.format("Output collapsed (%d %s)", count, if count == 1 then "item" else "items")
			table.insert(
				main_children,
				ui.node("row", { key = "outputs", role = "nb.outputs nb.output-collapsed" }, {
					ui.node("text", { key = "label", text = summary }),
					ui.button("Expand", {
						key = "expand",
						size = "sm",
						variant = "quiet",
						actions = { click = "toggle_collapse_output=" .. cell.id },
					}),
				})
			)
		else
			local output_nodes: { Node } = {}
			for oidx, out in ipairs(cell.outputs) do
				for _, node in ipairs(render_output(state, cx, cell.id, out, oidx)) do
					table.insert(output_nodes, node)
				end
			end
			if #output_nodes > 0 then
				if not has_error or cell_has_image_output(cell) then
					local out_acts: { Node } = {}
					if cell_has_analyzable_output(cell) then
						table.insert(
							out_acts,
							ui.button("Analyze", {
								key = "analyze",
								icon = "sparkle",
								size = "sm",
								variant = "quiet",
								title = "Ask Agent to analyze this output",
								actions = { click = "analyze_cell=" .. cell.id },
							})
						)
					end
					table.insert(
						out_acts,
						ui.button("Collapse", {
							key = "collapse",
							size = "sm",
							variant = "quiet",
							actions = { click = "toggle_collapse_output=" .. cell.id },
						})
					)
					table.insert(
						out_acts,
						ui.button("Clear", {
							key = "clear",
							size = "sm",
							variant = "quiet",
							actions = { click = "clear_cell_output=" .. cell.id },
						})
					)
					table.insert(
						output_nodes,
						ui.node("row", { key = "out-acts", role = "nb.output-actions" }, out_acts)
					)
				end
				table.insert(
					main_children,
					ui.node("col", { key = "outputs", role = "nb.outputs" }, output_nodes)
				)
			end
		end
	end

	local main_col = ui.node("col", { key = "main", role = "nb.cell-main" }, main_children)

	return ui.node("row", {
		key = View.cell_key(cell.id),
		role = table.concat(roles, " "),
		actions = {
			menu = build_cell_context_menu(cell, idx, total, has_error, is_collapsed),
		},
	}, { gutter, main_col })
end

local function get_copilot_status(state: ViewState): CopilotLink.CopilotStatus
	if state.copilot ~= nil then
		return state.copilot
	end
	return CopilotLink.build_status(nil, 0)
end

local function render_toolbar(state: ViewState): Node
	local ui = tern.ui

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
		session_label = "Select Colab session…"
	end

	local left_items: { Node } = {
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
		ui.node("text", {
			key = "dirty",
			role = "nb.dirty-dot",
			text = "●",
			hidden = not state.dirty,
			title = "Unsaved changes",
		}),
	}

	local show_fallback = state.session ~= nil
		and state.session ~= ""
		and (state.exec_mode == "cli_fallback" or state.kernel_state == "error")
	if show_fallback then
		local is_err = state.kernel_state == "error" and state.exec_mode ~= "cli_fallback"
		table.insert(
			left_items,
			ui.node("text", {
				key = "mode",
				role = if is_err then "nb.mode-chip nb.mode-chip-error" else "nb.mode-chip",
				text = if is_err then "Kernel error" else "CLI fallback",
				title = if state.exec_mode == "cli_fallback"
					then (state.fallback_reason or "CLI fallback mode") .. " — click to retry streaming bridge"
					else "Click to retry streaming bridge",
				actions = { click = "retry_bridge" },
			})
		)
	end

	local menu_items: { any } = {
		{ id = "save", label = "Save", icon = "save", keys = { "ctrl", "S" } },
		{ id = "reload_from_disk", label = "Reload from disk", icon = "repeat" },
		"-",
		{
			id = "run_above",
			label = "Run above selected",
			icon = "arrow-up",
			disabled = state.selected_cell_id == nil,
		},
		{
			id = "run_below",
			label = "Run below selected",
			icon = "arrow-down",
			disabled = state.selected_cell_id == nil,
		},
		{
			id = "restart",
			label = "Restart kernel",
			icon = "revert",
			disabled = state.session == nil,
		},
		{ id = "clear_all_outputs", label = "Clear all outputs", icon = "eraser" },
		"-",
		{ id = "pick_session", label = "Pick Colab session…", icon = "server" },
	}
	if state.exec_mode == "cli_fallback" or state.kernel_state == "error" then
		table.insert(menu_items, {
			id = "retry_bridge",
			label = "Retry streaming bridge",
			icon = "repeat",
		})
	end
	local copilot = get_copilot_status(state)
	local copilot_alive = copilot.alive == true
	local copilot_name = copilot.agent_name or "Copilot"
	local copilot_queued = copilot.queued or 0

	table.insert(menu_items, "-")
	table.insert(menu_items, {
		id = "pick_agent",
		label = if copilot_alive then "Switch Agent…" else "Connect Agent…",
		icon = "sparkle",
	})
	table.insert(menu_items, {
		id = "send_summary",
		label = "Send notebook summary",
		icon = "sparkle",
	})
	if copilot_alive then
		table.insert(menu_items, {
			id = "focus_agent",
			label = "Focus " .. copilot_name,
			icon = "eye",
		})
	end
	if copilot_alive and (copilot.state == "working" or copilot.state == "waiting_input") then
		table.insert(menu_items, {
			id = "interrupt_agent",
			label = "Interrupt " .. copilot_name,
			icon = "stop",
		})
	end
	if copilot_queued > 0 then
		table.insert(menu_items, {
			id = "clear_agent_queue",
			label = string.format(
				"Clear %d queued prompt%s",
				copilot_queued,
				if copilot_queued == 1 then "" else "s"
			),
			icon = "x",
		})
	end
	table.insert(menu_items, {
		id = "new_agent_split",
		label = "Open new ACP split…",
		icon = "plus",
	})
	table.insert(menu_items, {
		id = "pick_acp_preset",
		label = "Default ACP agent…",
		icon = "server",
	})
	table.insert(menu_items, { id = "copy_mcp_config", label = "Copy MCP command", icon = "copy" })

	local is_busy = state.kernel_state == "busy" or state.kernel_state == "restarting"
	local right_items: { Node } = {
		ui.button("Run All", {
			key = "run-all",
			icon = "fast-forward",
			size = "sm",
			variant = "default",
			title = "Run all code cells",
			actions = { click = "run_all" },
		}),
	}
	if is_busy then
		table.insert(
			right_items,
			ui.button("Stop", {
				key = "stop",
				icon = "stop",
				size = "sm",
				variant = "danger",
				title = "Interrupt remote kernel",
				actions = { click = "interrupt" },
			})
		)
	end
	local copilot_btn_text: string
	local copilot_btn_tone: string?
	local copilot_btn_title: string
	if not copilot_alive then
		copilot_btn_text = "Copilot"
		copilot_btn_tone = nil
		copilot_btn_title = "Ask or open ACP Agent split pane"
	else
		local copilot_label = truncate_label(copilot_name, MAX_TOOLBAR_AGENT_CHARS)
		if copilot_queued > 0 then
			copilot_btn_text = string.format("%s · %d queued", copilot_label, copilot_queued)
		elseif copilot.state == "working" then
			copilot_btn_text = copilot_label .. " · Working"
		elseif copilot.state == "waiting_input" then
			copilot_btn_text = copilot_label .. " · Input"
		else
			copilot_btn_text = copilot_label
		end
		if copilot.state == "waiting_input" then
			copilot_btn_tone = "warning"
		elseif copilot.state == "working" or copilot_queued > 0 then
			copilot_btn_tone = "accent"
		else
			copilot_btn_tone = "success"
		end
		copilot_btn_title = "Ask " .. copilot_name
	end
	table.insert(
		right_items,
		ui.button(copilot_btn_text, {
			key = "copilot",
			icon = "sparkle",
			size = "sm",
			variant = "quiet",
			tone = copilot_btn_tone,
			title = copilot_btn_title,
			actions = { click = "ask_agent" },
		})
	)
	table.insert(
		right_items,
		ui.node("menu", {
			key = "more",
			size = "sm",
			trigger = "quiet",
			align = "end",
			title = "Notebook actions",
			items = menu_items,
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
		ui.node("text", { key = "msg", text = banner.text, grow = 1, truncate = "end", title = banner.text }),
		ui.node("row", { key = "acts", gap = "xs" }, controls),
	})
end

local function render_copilot_strip(state: ViewState): Node
	local ui = tern.ui
	local list = state.agent_changed_list or {}
	local count = #list

	local refs: { string } = {}
	local limit = math.min(count, 4)
	for i = 1, limit do
		table.insert(refs, "#" .. tostring(list[i].index))
	end
	if count > limit then
		table.insert(refs, "+" .. tostring(count - limit))
	end

	local all_deleted = count > 0
	for _, entry in ipairs(list) do
		if entry.kind ~= "deleted" then
			all_deleted = false
			break
		end
	end

	local summary: string
	if all_deleted then
		summary = if count == 1
			then "Agent removed 1 cell"
			else string.format("Agent removed %d cells", count)
	elseif count == 1 then
		local verb = if list[1].kind == "added"
			then "added"
			elseif list[1].kind == "ran" then "ran"
			else "updated"
		summary = string.format("Agent %s cell #%d", verb, list[1].index)
	else
		summary = string.format("Agent updated %d cells (%s)", count, table.concat(refs, ", "))
	end

	local has_surviving_change = false
	local has_changed_code = false
	for _, entry in ipairs(list) do
		if entry.kind ~= "deleted" then
			local cell = Notebook.find_cell(state.doc, entry.id)
			if cell ~= nil then
				has_surviving_change = true
				if (entry.kind == "edited" or entry.kind == "added") and cell.cell_type == "code" then
					has_changed_code = true
				end
			end
		end
	end

	local acts: { Node } = {}
	if has_surviving_change then
		table.insert(
			acts,
			ui.button("Jump", {
				key = "jump",
				size = "sm",
				variant = "quiet",
				actions = { click = "jump_agent_change" },
			})
		)
	end
	if has_changed_code then
		table.insert(
			acts,
			ui.button("Run Changed", {
				key = "run-changed",
				size = "sm",
				variant = "quiet",
				actions = { click = "run_agent_changed" },
			})
		)
	end
	if state.pre_agent_doc ~= nil then
		table.insert(
			acts,
			ui.button("Undo", {
				key = "undo",
				size = "sm",
				variant = "quiet",
				actions = { click = "undo_agent_edit" },
			})
		)
	end
	table.insert(
		acts,
		ui.button("", {
			key = "dismiss",
			icon = "x",
			size = "sm",
			variant = "quiet",
			title = "Dismiss",
			actions = { click = "dismiss_agent_changes" },
		})
	)

	return ui.node("row", { key = "copilot", role = "nb.copilot-strip" }, {
		ui.node("row", { key = "left", role = "nb.copilot-strip-left" }, {
			ui.node("icon", { key = "ic", name = "sparkle", tone = "accent" }),
			ui.node("text", { key = "msg", text = summary, truncate = "end", title = summary }),
		}),
		ui.node("row", { key = "acts", role = "nb.copilot-strip-acts" }, acts),
	})
end

local function render_dock(state: ViewState): Node
	local ui = tern.ui
	local cells = state.doc.cells
	local is_edit = state.focused_cell_id ~= nil

	local copilot = get_copilot_status(state)
	local copilot_alive = copilot.alive == true
	local copilot_name = copilot.agent_name or "Copilot"
	local copilot_queued = copilot.queued or 0
	local dock_copilot_text: string
	local dock_copilot_tone: string
	if not copilot_alive then
		dock_copilot_text = "Copilot"
		dock_copilot_tone = "muted"
	else
		if copilot_queued > 0 then
			dock_copilot_text = string.format("%s · %d queued", copilot_name, copilot_queued)
		elseif copilot.state == "working" then
			dock_copilot_text = copilot_name .. " · Working"
		elseif copilot.state == "waiting_input" then
			dock_copilot_text = copilot_name .. " · Input"
		else
			dock_copilot_text = copilot_name .. " · Live"
		end
		if copilot.state == "waiting_input" then
			dock_copilot_tone = "warning"
		elseif copilot.state == "working" or copilot_queued > 0 then
			dock_copilot_tone = "accent"
		else
			dock_copilot_tone = "success"
		end
	end

	local segs: { Node } = {
		ui.node("seg", {
			key = "save",
			priority = 10,
			icon = "save",
			text = if state.dirty then "Unsaved" else "Saved",
			tone = if state.dirty then "warning" else "muted",
			actions = { click = "save" },
		}),
		ui.node("seg", {
			key = "copilot",
			priority = 9,
			icon = "sparkle",
			text = dock_copilot_text,
			tone = dock_copilot_tone,
			actions = { click = if copilot_alive then "focus_agent" else "pick_agent" },
		}),
		ui.node("seg", {
			key = "count",
			priority = 5,
			text = string.format("%d %s", #cells, if #cells == 1 then "cell" else "cells"),
			tone = "muted",
		}),
		ui.node("seg", {
			key = "mode",
			side = "right",
			priority = 8,
			text = if is_edit then "Edit" else "Command",
			tone = "muted",
		}),
	}

	if is_edit then
		table.insert(
			segs,
			ui.node("seg", {
				key = "k-run",
				side = "right",
				priority = 4,
				spans = { ui.span("⇧⏎", "key"), ui.span(" Run", "dim") },
			})
		)
		table.insert(
			segs,
			ui.node("seg", {
				key = "k-save",
				side = "right",
				priority = 3,
				spans = { ui.span("⌃S", "key"), ui.span(" Save", "dim") },
			})
		)
		table.insert(
			segs,
			ui.node("seg", {
				key = "k-esc",
				side = "right",
				priority = 2,
				spans = { ui.span("Esc", "key"), ui.span(" Command", "dim") },
			})
		)
	else
		table.insert(
			segs,
			ui.node("seg", {
				key = "k-run",
				side = "right",
				priority = 4,
				spans = { ui.span("⇧⏎", "key"), ui.span(" Run", "dim") },
			})
		)
		table.insert(
			segs,
			ui.node("seg", {
				key = "k-edit",
				side = "right",
				priority = 3,
				spans = { ui.span("⏎", "key"), ui.span(" Edit", "dim") },
			})
		)
		table.insert(
			segs,
			ui.node("seg", {
				key = "k-nav",
				side = "right",
				priority = 2,
				spans = { ui.span("j/k", "key"), ui.span(" Move", "dim") },
			})
		)
		table.insert(
			segs,
			ui.node("seg", {
				key = "k-add",
				side = "right",
				priority = 1,
				spans = { ui.span("a/b", "key"), ui.span(" Insert", "dim") },
			})
		)
	end

	return ui.col({
		ui.node("status", { key = "bar" }, segs),
	})
end

function View.render(state: ViewState, cx: BlockCx): BlockView
	local ui = tern.ui
	local now_ms = state.now_ms or (if tern ~= nil and tern.now ~= nil then tern.now() else 0)

	local main_children: { Node } = {
		render_toolbar(state),
	}

	if state.banner ~= nil then
		table.insert(main_children, render_banner(state.banner))
	elseif state.agent_changed_list ~= nil and #state.agent_changed_list > 0 then
		table.insert(main_children, render_copilot_strip(state))
	end

	local cells = state.doc.cells
	local scroll_child: Node
	if #cells == 0 then
		scroll_child = ui.node("col", { key = "empty", role = "nb.empty" }, {
			ui.text({ ui.span("This notebook has no cells yet.", "strong") }),
			ui.text({ ui.span("Add a Python or Markdown cell to get started.", "muted") }),
			ui.node("row", { key = "acts", gap = "sm" }, {
				ui.button("Code", {
					key = "add-code",
					icon = "plus",
					variant = "primary",
					actions = { click = "add_code" },
				}),
				ui.button("Markdown", {
					key = "add-md",
					icon = "plus",
					actions = { click = "add_md" },
				}),
			}),
		})
	else
		local rows: { Node } = {}
		for i, cell in ipairs(cells) do
			rows[i] = render_cell(state, cx, cell, i, #cells, now_ms)
		end
		table.insert(
			rows,
			ui.node("row", { key = "add", role = "nb.canvas-add" }, {
				ui.button("Code", {
					key = "code",
					icon = "plus",
					size = "sm",
					variant = "quiet",
					title = "Add code cell",
					actions = { click = "add_code" },
				}),
				ui.button("Markdown", {
					key = "md",
					icon = "plus",
					size = "sm",
					variant = "quiet",
					title = "Add Markdown cell",
					actions = { click = "add_md" },
				}),
			})
		)
		scroll_child = ui.node("col", { key = "cells", role = "nb.cells" }, rows)
	end

	table.insert(
		main_children,
		ui.node("scroll", { key = "scroll", role = "nb.scroll", grow = 1 }, { scroll_child })
	)

	return {
		main = ui.col(main_children),
		dock = render_dock(state),
	}
end

return View
