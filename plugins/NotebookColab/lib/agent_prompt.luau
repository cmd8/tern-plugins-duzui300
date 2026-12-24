--!strict

local Notebook = require("./notebook")

export type ExportedImage = {
	cell_index: number,
	cell_id: string,
	path: string,
}

export type PromptIntent = "general" | "fix_error" | "analyze_output" | "custom"

export type PromptOptions = {
	notebook_path: string,
	session: string?,
	doc: Notebook.NotebookDoc,
	cell_id: string?,
	exported_images: { ExportedImage }?,
	python_bin: string?,
	agent_script: string?,
	intent: PromptIntent?,
	instruction: string?,
}

export type ReconcileResult = {
	selected_cell_id: string?,
	keep_focus: boolean,
	changed_editor_ids: { [string]: boolean },
	changed_count: number,
	cell_count_changed: boolean,
}

export type AgentChangeKind = "edited" | "added" | "ran" | "deleted"

export type AgentChangeEntry = {
	id: string,
	index: number,
	kind: AgentChangeKind,
}

export type ThreeWayResult = {
	kind: "merged" | "conflict",
	doc: Notebook.NotebookDoc?,
	local_still_dirty: boolean,
	conflict_cell_ids: { string },
	agent_changes: { [string]: AgentChangeKind },
	changed_list: { AgentChangeEntry },
	selected_cell_id: string?,
	keep_focus: boolean,
	changed_editor_ids: { [string]: boolean },
}

local MAX_SOURCE_CHARS = 4000
local MAX_OUTPUT_CHARS = 4000
local MAX_UPSTREAM_CHARS = 3000
local MAX_UPSTREAM_CELLS = 6
local MAX_PREVIEW_LINE_CHARS = 100
local IMAGE_MIMES = { "image/png", "image/jpeg", "image/gif", "image/webp" }

local AgentPrompt = {}

local function quote_arg(value: string): string
	local cleaned = string.gsub(value, "[\r\n%z]", "")
	cleaned = string.gsub(cleaned, "%c", "")
	if string.find(cleaned, "\\", 1, true) ~= nil or string.match(cleaned, "^[A-Za-z]:") ~= nil then
		local out = string.gsub(cleaned, '(\\*)"', function(bs: string): string
			return bs .. bs .. '\\"'
		end)
		out = string.gsub(out, "(\\+)$", function(bs: string): string
			return bs .. bs
		end)
		return '"' .. out .. '"'
	end
	return "'" .. string.gsub(cleaned, "'", "'\\''") .. "'"
end

local function strip_ansi(text: string): string
	local cleaned = string.gsub(text, "\27%[[0-9;?]*[ -/]*[@-~]", "")
	return cleaned
end

local function truncate_text(text: string, max_chars: number): string
	if #text <= max_chars then
		return text
	end
	return string.sub(text, 1, max_chars) .. string.format("\n... [truncated, %d chars total]", #text)
end

local function trim_line(line: string): string
	local trimmed = string.gsub(line, "^%s+", "")
	trimmed = string.gsub(trimmed, "%s+$", "")
	return trimmed
end

local function first_nonempty_line(source: string): string
	for line in string.gmatch(source, "[^\r\n]+") do
		local trimmed = trim_line(line)
		if trimmed ~= "" then
			if #trimmed > MAX_PREVIEW_LINE_CHARS then
				return string.sub(trimmed, 1, MAX_PREVIEW_LINE_CHARS - 3) .. "..."
			end
			return trimmed
		end
	end
	return "(empty)"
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

local function summarize_outputs(outputs: { Notebook.OutputItem }, max_chars: number): string
	if #outputs == 0 then
		return ""
	end
	local parts: { string } = {}
	for _, out in ipairs(outputs) do
		if out.output_type == "stream" then
			local stream_name = out.name or "stdout"
			local text = strip_ansi(out.text or "")
			if text ~= "" then
				table.insert(parts, string.format("[stream/%s]\n%s", stream_name, text))
			end
		elseif out.output_type == "execute_result" or out.output_type == "display_data" then
			local data = out.data or {}
			local found_image: string? = nil
			for _, mime in ipairs(IMAGE_MIMES) do
				if type(data[mime]) == "string" and data[mime] ~= "" then
					found_image = mime
					break
				end
			end
			if type(data["text/plain"]) == "string" and data["text/plain"] ~= "" then
				local label = if found_image ~= nil
					then string.format("[%s + %s]", out.output_type, found_image)
					else string.format("[%s]", out.output_type)
				table.insert(parts, label .. "\n" .. strip_ansi(data["text/plain"] :: string))
			elseif type(data["text/markdown"]) == "string" and data["text/markdown"] ~= "" then
				table.insert(parts, string.format("[%s text/markdown]\n%s", out.output_type, data["text/markdown"] :: string))
			elseif found_image ~= nil then
				table.insert(parts, string.format("[%s %s]", out.output_type, found_image))
			elseif data["text/html"] ~= nil or data["image/svg+xml"] ~= nil then
				table.insert(parts, string.format("[%s rich html/svg]", out.output_type))
			end
		elseif out.output_type == "error" then
			local ename = out.ename or "Error"
			local evalue = out.evalue or ""
			local head = if evalue ~= "" then (ename .. ": " .. evalue) else ename
			local tb_lines = out.traceback or {}
			if #tb_lines > 0 then
				local tb = strip_ansi(table.concat(tb_lines, "\n"))
				table.insert(parts, string.format("[error] %s\n%s", head, tb))
			else
				table.insert(parts, string.format("[error] %s", head))
			end
		end
	end
	if #parts == 0 then
		return ""
	end
	return truncate_text(table.concat(parts, "\n\n"), max_chars)
end

local function exec_tag(cell: Notebook.Cell): string
	if cell.cell_type == "markdown" then
		return "[md]"
	elseif cell.cell_type == "raw" then
		return "[raw]"
	elseif cell.execution_count ~= nil then
		return "[" .. tostring(cell.execution_count) .. "]"
	end
	return "[ ]"
end

function AgentPrompt.build_mcp_cli_command(python_bin: string?, agent_script: string): string
	local py = if python_bin ~= nil and python_bin ~= "" then python_bin else "python"
	return string.format("claude mcp add notebook-colab -- %s %s --mcp", quote_arg(py), quote_arg(agent_script))
end

local function format_upstream_executed_cells(doc: Notebook.NotebookDoc, target_idx: number): string?
	local upstream: { { index: number, cell: Notebook.Cell } } = {}
	for i = 1, target_idx - 1 do
		local c = doc.cells[i]
		if c.cell_type == "code" and c.execution_count ~= nil then
			table.insert(upstream, { index = i, cell = c })
		end
	end
	if #upstream == 0 then
		return nil
	end

	local start_pos = math.max(1, #upstream - MAX_UPSTREAM_CELLS + 1)
	local count = #upstream - start_pos + 1
	local per_cell_cap = math.max(350, math.floor((MAX_UPSTREAM_CHARS - 200) / count))
	local blocks: { string } = {}
	for i = start_pos, #upstream do
		local item = upstream[i]
		local cell = item.cell
		local src = truncate_text(cell.source, per_cell_cap)
		table.insert(
			blocks,
			string.format(
				"- #%d (id=%s, execution_count=%s):\n```python\n%s\n```",
				item.index,
				cell.id,
				tostring(cell.execution_count),
				src
			)
		)
	end
	return truncate_text(table.concat(blocks, "\n"), MAX_UPSTREAM_CHARS)
end

function AgentPrompt.build_prompt(opts: PromptOptions): string
	local py = if opts.python_bin ~= nil and opts.python_bin ~= "" then opts.python_bin else "python"
	local script = if opts.agent_script ~= nil and opts.agent_script ~= ""
		then opts.agent_script
		else "scripts/nb_agent.py"
	local session = if opts.session ~= nil and opts.session ~= "" then opts.session else nil
	local intent: PromptIntent = opts.intent or "general"

	local target_cell: Notebook.Cell? = nil
	local target_idx: number? = nil
	if opts.cell_id ~= nil and opts.cell_id ~= "" then
		target_cell, target_idx = Notebook.find_cell(opts.doc, opts.cell_id)
	end

	local lines: { string } = {}
	local task_line: string? = nil
	if intent == "custom" and opts.instruction ~= nil then
		local trimmed = trim_line(opts.instruction)
		if trimmed ~= "" then
			task_line = "Task: " .. trimmed
		end
	elseif intent == "fix_error" then
		if target_cell ~= nil and target_idx ~= nil then
			task_line = string.format(
				"Task: Diagnose and fix the error in cell #%d (id=%s), patch the cell, and re-run it on Colab to verify.",
				target_idx,
				target_cell.id
			)
		else
			task_line = "Task: Diagnose and fix the error in the notebook, patch the failing cell, and re-run it on Colab to verify."
		end
	elseif intent == "analyze_output" then
		if target_cell ~= nil and target_idx ~= nil then
			task_line = string.format(
				"Task: Inspect the outputs and exported plots from cell #%d (id=%s), interpret the experiment results, and suggest concrete next steps.",
				target_idx,
				target_cell.id
			)
		else
			task_line = "Task: Inspect the notebook outputs and exported plots, interpret the experiment results, and suggest concrete next steps."
		end
	end

	if task_line ~= nil then
		table.insert(lines, task_line)
		table.insert(lines, "")
	end

	table.insert(lines, "Notebook: " .. opts.notebook_path)
	table.insert(
		lines,
		if session ~= nil
			then ("Active Colab session: " .. session)
			else "Active Colab session: none attached yet"
	)

	if intent == "fix_error" and target_cell ~= nil and target_idx ~= nil then
		local upstream_summary = format_upstream_executed_cells(opts.doc, target_idx)
		if upstream_summary ~= nil then
			table.insert(lines, "")
			table.insert(lines, "Upstream executed cells:")
			table.insert(lines, upstream_summary)
		end
	end

	if target_cell ~= nil and target_idx ~= nil then
		local exec_str = if target_cell.execution_count ~= nil
			then tostring(target_cell.execution_count)
			else "none"
		local fence_lang = if target_cell.cell_type == "code"
			then "python"
			elseif target_cell.cell_type == "markdown" then "markdown"
			else ""
		table.insert(lines, "")
		table.insert(
			lines,
			string.format(
				"Selected cell (#%d, id=%s, type=%s, execution_count=%s):",
				target_idx,
				target_cell.id,
				target_cell.cell_type,
				exec_str
			)
		)
		table.insert(lines, "```" .. fence_lang)
		table.insert(lines, truncate_text(target_cell.source, MAX_SOURCE_CHARS))
		table.insert(lines, "```")

		local out_summary = summarize_outputs(target_cell.outputs, MAX_OUTPUT_CHARS)
		if out_summary ~= "" then
			table.insert(lines, "")
			table.insert(lines, "Cell outputs:")
			table.insert(lines, out_summary)
		end
	else
		local cells = opts.doc.cells
		table.insert(lines, "")
		table.insert(lines, string.format("Notebook cells (%d total):", #cells))
		if #cells == 0 then
			table.insert(lines, "- (no cells)")
		else
			for idx, cell in ipairs(cells) do
				local has_err, err_msg = Notebook.has_error_output(cell.outputs)
				local suffix = ""
				if has_err then
					suffix ..= " [ERROR: " .. (err_msg or "Error") .. "]"
				end
				if cell_has_image_output(cell) then
					suffix ..= " [image]"
				end
				table.insert(
					lines,
					string.format(
						"- #%d id=%s %s %s: %s%s",
						idx,
						cell.id,
						cell.cell_type,
						exec_tag(cell),
						first_nonempty_line(cell.source),
						suffix
					)
				)
			end
		end
	end

	local exported = opts.exported_images
	if exported ~= nil and #exported > 0 then
		table.insert(lines, "")
		table.insert(lines, "Exported plot images (readable directly):")
		for _, img in ipairs(exported) do
			table.insert(lines, string.format("- Cell #%d (id=%s): %s", img.cell_index, img.cell_id, img.path))
		end
	end

	local cli_prefix = quote_arg(py) .. " " .. quote_arg(script)
	local nb_quoted = quote_arg(opts.notebook_path)
	local cell_ref = "<id_or_idx>"
	if target_cell ~= nil and target_idx ~= nil then
		local raw_ref = if string.match(target_cell.id, "^[A-Za-z0-9][A-Za-z0-9_.-]*$") ~= nil
			then target_cell.id
			else tostring(target_idx)
		cell_ref = quote_arg(raw_ref)
	end

	table.insert(lines, "")
	table.insert(lines, "Notebook helper CLI:")
	table.insert(lines, string.format("- Read: %s read --notebook %s", cli_prefix, nb_quoted))
	table.insert(
		lines,
		string.format("- Patch: %s patch --notebook %s --cell %s --old <old> --new <new>", cli_prefix, nb_quoted, cell_ref)
	)
	table.insert(
		lines,
		string.format("- Edit: %s edit --notebook %s --cell %s --source-file <file>", cli_prefix, nb_quoted, cell_ref)
	)
	if session ~= nil then
		table.insert(
			lines,
			string.format(
				"- Run: %s run --notebook %s --session %s --cell %s",
				cli_prefix,
				nb_quoted,
				quote_arg(session),
				cell_ref
			)
		)
	end

	table.insert(lines, "")
	table.insert(lines, "Important:")
	table.insert(lines, "- Do NOT provision or stop Colab VMs (never run 'colab new' or 'colab stop').")
	table.insert(lines, "- Any edit saved to " .. opts.notebook_path .. " hot-reloads automatically in Tern.")

	return table.concat(lines, "\n")
end

function AgentPrompt.reconcile_reload(
	old_doc: Notebook.NotebookDoc,
	new_doc: Notebook.NotebookDoc,
	selected_cell_id: string?,
	focused_cell_id: string?
): ReconcileResult
	local old_by_id: { [string]: { cell: Notebook.Cell, index: number } } = {}
	for i, cell in ipairs(old_doc.cells) do
		old_by_id[cell.id] = { cell = cell, index = i }
	end

	local new_by_id: { [string]: { cell: Notebook.Cell, index: number } } = {}
	for i, cell in ipairs(new_doc.cells) do
		new_by_id[cell.id] = { cell = cell, index = i }
	end

	local changed_editor_ids: { [string]: boolean } = {}
	local changed_count = 0

	for _, old_cell in ipairs(old_doc.cells) do
		local entry = new_by_id[old_cell.id]
		if entry == nil or entry.cell.source ~= old_cell.source or entry.cell.cell_type ~= old_cell.cell_type then
			changed_editor_ids[old_cell.id] = true
			changed_count += 1
		end
	end

	for _, new_cell in ipairs(new_doc.cells) do
		if old_by_id[new_cell.id] == nil then
			changed_editor_ids[new_cell.id] = true
			changed_count += 1
		end
	end

	local next_selected: string? = nil
	if selected_cell_id ~= nil and new_by_id[selected_cell_id] ~= nil then
		next_selected = selected_cell_id
	elseif #new_doc.cells > 0 then
		if selected_cell_id ~= nil and old_by_id[selected_cell_id] ~= nil then
			local clamped = math.clamp(old_by_id[selected_cell_id].index, 1, #new_doc.cells)
			next_selected = new_doc.cells[clamped].id
		else
			next_selected = new_doc.cells[1].id
		end
	end

	local keep_focus = false
	if focused_cell_id ~= nil then
		local old_entry = old_by_id[focused_cell_id]
		local new_entry = new_by_id[focused_cell_id]
		if
			old_entry ~= nil
			and new_entry ~= nil
			and old_entry.cell.source == new_entry.cell.source
			and old_entry.cell.cell_type == new_entry.cell.cell_type
		then
			keep_focus = true
		end
	end

	return {
		selected_cell_id = next_selected,
		keep_focus = keep_focus,
		changed_editor_ids = changed_editor_ids,
		changed_count = changed_count,
		cell_count_changed = #old_doc.cells ~= #new_doc.cells,
	}
end

local function encode_len_str(s: string): string
	return tostring(#s) .. ":" .. s
end

local function canonical_value(v: any): string
	local tv = type(v)
	if v == nil then
		return "n"
	elseif tv == "string" then
		return "s" .. encode_len_str(v :: string)
	elseif tv == "number" then
		return "d" .. encode_len_str(tostring(v))
	elseif tv == "boolean" then
		return if v then "t" else "f"
	elseif tv == "table" then
		local tbl = v :: { [any]: any }
		local keys: { string } = {}
		local key_map: { [string]: any } = {}
		for k in pairs(tbl) do
			local ks = type(k) .. ":" .. tostring(k)
			table.insert(keys, ks)
			key_map[ks] = k
		end
		table.sort(keys)
		local parts: { string } = { "{" }
		for _, ks in ipairs(keys) do
			local orig_k = key_map[ks]
			table.insert(parts, encode_len_str(ks))
			table.insert(parts, canonical_value(tbl[orig_k]))
		end
		table.insert(parts, "}")
		return table.concat(parts, ";")
	end
	return "o" .. encode_len_str(tostring(v))
end

local function outputs_fingerprint(cell: Notebook.Cell): string
	local parts: { string } = {
		"ec=" .. if cell.execution_count ~= nil then tostring(cell.execution_count) else "nil",
		"n=" .. tostring(#cell.outputs),
	}
	for _, out in ipairs(cell.outputs) do
		table.insert(parts, "ot=" .. encode_len_str(out.output_type))
		table.insert(parts, "nm=" .. canonical_value(out.name))
		table.insert(parts, "tx=" .. canonical_value(out.text))
		table.insert(parts, "oec=" .. canonical_value(out.execution_count))
		table.insert(parts, "en=" .. canonical_value(out.ename))
		table.insert(parts, "ev=" .. canonical_value(out.evalue))
		table.insert(parts, "tb=" .. canonical_value(out.traceback))
		table.insert(parts, "di=" .. canonical_value(out.display_id))
		table.insert(parts, "dt=" .. canonical_value(out.data))
	end
	return table.concat(parts, "|")
end

local function cell_source_or_type_changed(a: Notebook.Cell, b: Notebook.Cell): boolean
	return a.source ~= b.source or a.cell_type ~= b.cell_type
end

local function cell_any_changed(a: Notebook.Cell, b: Notebook.Cell): boolean
	return cell_source_or_type_changed(a, b) or outputs_fingerprint(a) ~= outputs_fingerprint(b)
end

local function index_cells(doc: Notebook.NotebookDoc): { [string]: { cell: Notebook.Cell, index: number } }
	local by_id: { [string]: { cell: Notebook.Cell, index: number } } = {}
	for i, cell in ipairs(doc.cells) do
		by_id[cell.id] = { cell = cell, index = i }
	end
	return by_id
end

local function has_order_changed(
	base_by_id: { [string]: { cell: Notebook.Cell, index: number } },
	other_doc: Notebook.NotebookDoc
): boolean
	local prev_base_idx = 0
	for _, cell in ipairs(other_doc.cells) do
		local entry = base_by_id[cell.id]
		if entry ~= nil then
			if entry.index < prev_base_idx then
				return true
			end
			prev_base_idx = entry.index
		end
	end
	return false
end

local function compute_agent_changes(
	ref_doc: Notebook.NotebookDoc,
	disk_doc: Notebook.NotebookDoc
): ({ [string]: AgentChangeKind }, { AgentChangeEntry })
	local ref_by_id = index_cells(ref_doc)
	local disk_by_id = index_cells(disk_doc)
	local agent_changes: { [string]: AgentChangeKind } = {}
	local changed_list: { AgentChangeEntry } = {}

	for idx, disk_cell in ipairs(disk_doc.cells) do
		local ref_entry = ref_by_id[disk_cell.id]
		local kind: AgentChangeKind? = nil
		if ref_entry == nil then
			kind = "added"
		elseif cell_source_or_type_changed(ref_entry.cell, disk_cell) then
			kind = "edited"
		elseif outputs_fingerprint(ref_entry.cell) ~= outputs_fingerprint(disk_cell) then
			kind = "ran"
		end
		if kind ~= nil then
			agent_changes[disk_cell.id] = kind
			table.insert(changed_list, {
				id = disk_cell.id,
				index = idx,
				kind = kind,
			})
		end
	end

	for ref_idx, ref_cell in ipairs(ref_doc.cells) do
		if disk_by_id[ref_cell.id] == nil then
			agent_changes[ref_cell.id] = "deleted"
			table.insert(changed_list, {
				id = ref_cell.id,
				index = ref_idx,
				kind = "deleted",
			})
		end
	end

	return agent_changes, changed_list
end

local function build_changed_list_for_doc(
	doc: Notebook.NotebookDoc,
	agent_changes: { [string]: AgentChangeKind }
): { AgentChangeEntry }
	local list: { AgentChangeEntry } = {}
	for idx, cell in ipairs(doc.cells) do
		local kind = agent_changes[cell.id]
		if kind ~= nil then
			table.insert(list, {
				id = cell.id,
				index = idx,
				kind = kind,
			})
		end
	end
	return list
end

function AgentPrompt.reconcile_three_way(
	base_doc: Notebook.NotebookDoc?,
	local_doc: Notebook.NotebookDoc,
	disk_doc: Notebook.NotebookDoc,
	local_dirty: boolean,
	selected_cell_id: string?,
	focused_cell_id: string?
): ThreeWayResult
	local ref_doc = base_doc or local_doc
	local agent_changes, changed_list = compute_agent_changes(ref_doc, disk_doc)

	if not local_dirty then
		local rec = AgentPrompt.reconcile_reload(local_doc, disk_doc, selected_cell_id, focused_cell_id)
		return {
			kind = "merged",
			doc = disk_doc,
			local_still_dirty = false,
			conflict_cell_ids = {},
			agent_changes = agent_changes,
			changed_list = changed_list,
			selected_cell_id = rec.selected_cell_id,
			keep_focus = rec.keep_focus,
			changed_editor_ids = rec.changed_editor_ids,
		}
	end

	if base_doc == nil then
		return {
			kind = "conflict",
			doc = nil,
			local_still_dirty = true,
			conflict_cell_ids = {},
			agent_changes = agent_changes,
			changed_list = changed_list,
			selected_cell_id = selected_cell_id,
			keep_focus = focused_cell_id ~= nil,
			changed_editor_ids = {},
		}
	end

	local base_by_id = index_cells(base_doc)
	local local_by_id = index_cells(local_doc)
	local disk_by_id = index_cells(disk_doc)

	local local_edited_ids: { [string]: boolean } = {}
	local local_edited_order: { string } = {}
	local local_added_ids: { [string]: boolean } = {}
	local local_deleted_ids: { [string]: boolean } = {}
	local local_deleted_order: { string } = {}

	for _, local_cell in ipairs(local_doc.cells) do
		local base_entry = base_by_id[local_cell.id]
		if base_entry == nil then
			local_added_ids[local_cell.id] = true
		elseif cell_any_changed(base_entry.cell, local_cell) then
			local_edited_ids[local_cell.id] = true
			table.insert(local_edited_order, local_cell.id)
		end
	end

	for _, base_cell in ipairs(base_doc.cells) do
		if local_by_id[base_cell.id] == nil then
			local_deleted_ids[base_cell.id] = true
			table.insert(local_deleted_order, base_cell.id)
		end
	end

	local local_reordered = has_order_changed(base_by_id, local_doc)
	local local_structural_changed = (next(local_added_ids) ~= nil)
		or (next(local_deleted_ids) ~= nil)
		or local_reordered

	local disk_added = false
	for _, disk_cell in ipairs(disk_doc.cells) do
		if base_by_id[disk_cell.id] == nil then
			disk_added = true
			break
		end
	end

	local disk_deleted = false
	for _, base_cell in ipairs(base_doc.cells) do
		if disk_by_id[base_cell.id] == nil then
			disk_deleted = true
			break
		end
	end

	local disk_reordered = has_order_changed(base_by_id, disk_doc)
	local disk_structural_changed = disk_added or disk_deleted or disk_reordered

	local conflict_cell_ids: { string } = {}
	local seen_conflicts: { [string]: boolean } = {}

	for _, id in ipairs(local_edited_order) do
		local disk_entry = disk_by_id[id]
		local base_entry = base_by_id[id]
		if disk_entry == nil or (base_entry ~= nil and cell_any_changed(base_entry.cell, disk_entry.cell)) then
			if not seen_conflicts[id] then
				seen_conflicts[id] = true
				table.insert(conflict_cell_ids, id)
			end
		end
	end

	for _, id in ipairs(local_deleted_order) do
		local disk_entry = disk_by_id[id]
		local base_entry = base_by_id[id]
		if disk_entry ~= nil and base_entry ~= nil and cell_any_changed(base_entry.cell, disk_entry.cell) then
			if not seen_conflicts[id] then
				seen_conflicts[id] = true
				table.insert(conflict_cell_ids, id)
			end
		end
	end

	if (local_structural_changed and disk_structural_changed) or #conflict_cell_ids > 0 then
		return {
			kind = "conflict",
			doc = nil,
			local_still_dirty = true,
			conflict_cell_ids = conflict_cell_ids,
			agent_changes = agent_changes,
			changed_list = changed_list,
			selected_cell_id = selected_cell_id,
			keep_focus = focused_cell_id ~= nil,
			changed_editor_ids = {},
		}
	end

	local merged_cells: { Notebook.Cell } = {}
	if local_structural_changed then
		for _, local_cell in ipairs(local_doc.cells) do
			local disk_entry = disk_by_id[local_cell.id]
			if
				not local_edited_ids[local_cell.id]
				and not local_added_ids[local_cell.id]
				and disk_entry ~= nil
				and agent_changes[local_cell.id] ~= nil
			then
				table.insert(merged_cells, disk_entry.cell)
			else
				table.insert(merged_cells, local_cell)
			end
		end
	else
		for _, disk_cell in ipairs(disk_doc.cells) do
			if local_edited_ids[disk_cell.id] then
				table.insert(merged_cells, local_by_id[disk_cell.id].cell)
			else
				table.insert(merged_cells, disk_cell)
			end
		end
	end

	local merged_doc: Notebook.NotebookDoc = {
		nbformat = disk_doc.nbformat,
		nbformat_minor = disk_doc.nbformat_minor,
		metadata = disk_doc.metadata,
		cells = merged_cells,
		next_exec_count = math.max(disk_doc.next_exec_count, local_doc.next_exec_count),
		next_cell_seq = math.max(disk_doc.next_cell_seq, local_doc.next_cell_seq),
		raw = disk_doc.raw,
	}

	local rec = AgentPrompt.reconcile_reload(local_doc, merged_doc, selected_cell_id, focused_cell_id)
	local final_changed_list = if local_structural_changed
		then build_changed_list_for_doc(merged_doc, agent_changes)
		else changed_list

	return {
		kind = "merged",
		doc = merged_doc,
		local_still_dirty = true,
		conflict_cell_ids = {},
		agent_changes = agent_changes,
		changed_list = final_changed_list,
		selected_cell_id = rec.selected_cell_id,
		keep_focus = rec.keep_focus,
		changed_editor_ids = rec.changed_editor_ids,
	}
end

return AgentPrompt
