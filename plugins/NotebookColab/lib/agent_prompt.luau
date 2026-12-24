--!strict

local Notebook = require("./notebook")

export type ExportedImage = {
	cell_index: number,
	cell_id: string,
	path: string,
}

export type PromptOptions = {
	notebook_path: string,
	session: string?,
	doc: Notebook.NotebookDoc,
	cell_id: string?,
	exported_images: { ExportedImage }?,
	python_bin: string?,
	agent_script: string?,
}

export type ReconcileResult = {
	selected_cell_id: string?,
	keep_focus: boolean,
	changed_editor_ids: { [string]: boolean },
	changed_count: number,
	cell_count_changed: boolean,
}

local MAX_SOURCE_CHARS = 4000
local MAX_OUTPUT_CHARS = 4000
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

function AgentPrompt.build_prompt(opts: PromptOptions): string
	local py = if opts.python_bin ~= nil and opts.python_bin ~= "" then opts.python_bin else "python"
	local script = if opts.agent_script ~= nil and opts.agent_script ~= ""
		then opts.agent_script
		else "scripts/nb_agent.py"
	local session = if opts.session ~= nil and opts.session ~= "" then opts.session else nil

	local lines: { string } = {
		"Notebook: " .. opts.notebook_path,
		if session ~= nil
			then ("Active Colab session: " .. session)
			else "Active Colab session: none attached yet",
	}

	local target_cell: Notebook.Cell? = nil
	local target_idx: number? = nil
	if opts.cell_id ~= nil and opts.cell_id ~= "" then
		target_cell, target_idx = Notebook.find_cell(opts.doc, opts.cell_id)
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
		local raw_ref = if string.match(target_cell.id, "^[A-Za-z0-9_.-]+$") ~= nil
			then target_cell.id
			else tostring(target_idx)
		cell_ref = quote_arg(raw_ref)
	end

	table.insert(lines, "")
	table.insert(lines, "Notebook helper CLI:")
	table.insert(lines, string.format("- Read: %s read --notebook %s", cli_prefix, nb_quoted))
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

return AgentPrompt
