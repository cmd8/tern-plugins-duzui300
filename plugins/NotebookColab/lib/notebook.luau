--!strict

export type JsonCodec = {
	array: (t: { any }?) -> any,
	null: any,
	is_null: ((v: any) -> boolean)?,
}

export type SourceShape = "string" | "lines"
export type CellType = "code" | "markdown" | "raw"

export type OutputItem = {
	output_type: string,
	name: string?,
	text: string?,
	text_shape: SourceShape?,
	data: { [string]: any }?,
	metadata: { [string]: any }?,
	execution_count: number?,
	ename: string?,
	evalue: string?,
	traceback: { string }?,
	display_id: string?,
	transient: { [string]: any }?,
	raw: { [string]: any }?,
}

export type Cell = {
	id: string,
	has_disk_id: boolean,
	cell_type: CellType,
	source: string,
	source_shape: SourceShape,
	metadata: { [string]: any },
	execution_count: number?,
	outputs: { OutputItem },
	raw: { [string]: any }?,
}

export type NotebookDoc = {
	nbformat: number,
	nbformat_minor: number,
	metadata: { [string]: any },
	cells: { Cell },
	next_exec_count: number,
	next_cell_seq: number,
	raw: { [string]: any }?,
}

local Notebook = {}

local TOP_KNOWN: { [string]: boolean } = {
	nbformat = true,
	nbformat_minor = true,
	metadata = true,
	cells = true,
}

local CELL_KNOWN: { [string]: boolean } = {
	id = true,
	cell_type = true,
	source = true,
	metadata = true,
	execution_count = true,
	outputs = true,
}

local OUTPUT_KNOWN: { [string]: boolean } = {
	output_type = true,
	name = true,
	text = true,
	text_shape = true,
	data = true,
	metadata = true,
	execution_count = true,
	ename = true,
	evalue = true,
	traceback = true,
	transient = true,
	display_id = true,
}

local function is_null(v: any, codec: JsonCodec?): boolean
	if v == nil then
		return true
	end
	if codec ~= nil then
		if codec.is_null ~= nil and codec.is_null(v) then
			return true
		end
		if codec.null ~= nil and v == codec.null then
			return true
		end
	end
	return false
end

local function is_sequence_array(t: { [any]: any }): boolean
	local n = #t
	if n == 0 then
		return false
	end
	local count = 0
	for k in pairs(t) do
		if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then
			return false
		end
		count += 1
	end
	return count == n
end

local function is_valid_array_table(t: { [any]: any }): boolean
	if next(t) == nil then
		return true
	end
	return is_sequence_array(t)
end

local function clone_value(v: any, codec: JsonCodec?): any
	if is_null(v, codec) then
		if v == nil then
			return nil
		end
		if codec ~= nil and codec.null ~= nil then
			return codec.null
		end
		return v
	end
	if type(v) ~= "table" then
		return v
	end
	local tbl = v :: { [any]: any }
	if next(tbl) == nil then
		-- tern.json.array sets __metatable = true, so getmetatable returns a boolean;
		-- re-tag empty arrays through codec.array instead of copying the metatable.
		if getmetatable(tbl) ~= nil and codec ~= nil and codec.array ~= nil then
			return codec.array({})
		end
		return {}
	end
	if codec ~= nil and codec.array ~= nil and is_sequence_array(tbl) then
		local arr: { any } = {}
		for i = 1, #tbl do
			arr[i] = clone_value(tbl[i], codec)
		end
		return codec.array(arr)
	end
	local copy: { [any]: any } = {}
	for k, val in pairs(tbl) do
		copy[k] = clone_value(val, codec)
	end
	return copy
end

local function clone_table(t: any, codec: JsonCodec?): { [string]: any }
	if type(t) ~= "table" or is_null(t, codec) then
		return {}
	end
	return clone_value(t, codec) :: { [string]: any }
end

local function extract_unknown(src: { [any]: any }, known: { [string]: boolean }, codec: JsonCodec?): { [string]: any }?
	local extra: { [string]: any }? = nil
	for k, v in pairs(src) do
		if type(k) == "string" and not known[k] then
			if extra == nil then
				extra = {}
			end
			(extra :: { [string]: any })[k] = clone_value(v, codec)
		end
	end
	return extra
end

local function copy_unknown(dst: { [string]: any }, raw: { [string]: any }?, codec: JsonCodec?)
	if raw == nil then
		return
	end
	for k, v in pairs(raw) do
		dst[k] = clone_value(v, codec)
	end
end

local function is_string_array(t: any): boolean
	if type(t) ~= "table" then
		return false
	end
	local count = 0
	for k, v in pairs(t :: { [any]: any }) do
		if type(k) ~= "number" or k < 1 or k % 1 ~= 0 or type(v) ~= "string" then
			return false
		end
		count += 1
	end
	return count == #(t :: { any })
end

local function normalize_text_field(raw: any, codec: JsonCodec?): (string, SourceShape)
	if is_null(raw, codec) then
		return "", "lines"
	end
	if type(raw) == "string" then
		return raw, "string"
	end
	if type(raw) == "table" then
		local parts: { string } = {}
		local n = #(raw :: { any })
		for i = 1, n do
			local item = (raw :: { any })[i]
			if type(item) == "string" then
				parts[i] = item
			elseif not is_null(item, codec) then
				parts[i] = tostring(item)
			else
				parts[i] = ""
			end
		end
		return table.concat(parts), "lines"
	end
	return tostring(raw), "string"
end

local function normalize_mime_bundle(raw_data: any, codec: JsonCodec?): { [string]: any }
	local out: { [string]: any } = {}
	if type(raw_data) ~= "table" or is_null(raw_data, codec) then
		return out
	end
	for mime, val in pairs(raw_data :: { [any]: any }) do
		if type(mime) == "string" then
			if type(val) == "string" then
				out[mime] = val
			elseif type(val) == "table" and not is_null(val, codec) then
				local arr = val :: { any }
				if #arr > 0 and is_string_array(arr) then
					out[mime] = table.concat(arr :: { string })
				elseif #arr == 0 and next(arr) == nil and (string.sub(mime, 1, 5) == "text/" or string.sub(mime, 1, 6) == "image/") then
					out[mime] = ""
				else
					out[mime] = clone_value(val, codec)
				end
			else
				out[mime] = clone_value(val, codec)
			end
		end
	end
	return out
end

local function split_lines(s: string): { string }
	if s == "" then
		return {}
	end
	local lines: { string } = {}
	local pos = 1
	local len = #s
	while pos <= len do
		local nl = string.find(s, "\n", pos, true)
		if nl then
			table.insert(lines, string.sub(s, pos, nl))
			pos = nl + 1
		else
			table.insert(lines, string.sub(s, pos))
			break
		end
	end
	return lines
end

local function clone_string_array(arr: { string }?): { string }
	local copy: { string } = {}
	if arr == nil then
		return copy
	end
	for i = 1, #arr do
		copy[i] = arr[i]
	end
	return copy
end

local function allocate_cell_id(doc: NotebookDoc): string
	local used: { [string]: boolean } = {}
	for _, cell in ipairs(doc.cells) do
		used[cell.id] = true
	end
	while true do
		doc.next_cell_seq += 1
		local candidate = "cell-" .. tostring(doc.next_cell_seq)
		if not used[candidate] then
			return candidate
		end
	end
end

function Notebook.new_empty(_codec: JsonCodec?): NotebookDoc
	return {
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = {
			{
				id = "cell-1",
				has_disk_id = true,
				cell_type = "code",
				source = "",
				source_shape = "lines",
				metadata = {},
				execution_count = nil,
				outputs = {},
				raw = nil,
			},
		},
		next_exec_count = 1,
		next_cell_seq = 1,
		raw = nil,
	}
end

function Notebook.normalize_output(raw_out: any, codec: JsonCodec?): OutputItem?
	if type(raw_out) ~= "table" or is_null(raw_out, codec) then
		return nil
	end
	local tbl = raw_out :: { [any]: any }
	if type(tbl.output_type) ~= "string" or tbl.output_type == "" then
		return nil
	end
	local output_type = tbl.output_type :: string
	local item: OutputItem = {
		output_type = output_type,
		raw = extract_unknown(tbl, OUTPUT_KNOWN, codec),
	}

	if output_type == "stream" then
		item.name = if type(tbl.name) == "string" and tbl.name ~= "" then tbl.name else "stdout"
		local text_str, inferred_shape = normalize_text_field(tbl.text, codec)
		item.text = text_str
		if tbl.text_shape == "string" or tbl.text_shape == "lines" then
			item.text_shape = tbl.text_shape :: SourceShape
		else
			item.text_shape = inferred_shape
		end
	elseif output_type == "display_data" or output_type == "execute_result" then
		item.data = normalize_mime_bundle(tbl.data, codec)
		item.metadata = clone_table(tbl.metadata, codec)
		if output_type == "execute_result" and type(tbl.execution_count) == "number" then
			item.execution_count = tbl.execution_count
		end
		local transient: { [string]: any }? = nil
		if type(tbl.transient) == "table" and not is_null(tbl.transient, codec) then
			transient = clone_table(tbl.transient, codec)
		end
		local display_id: string? = nil
		if type(tbl.display_id) == "string" and tbl.display_id ~= "" then
			display_id = tbl.display_id
		elseif transient ~= nil and type(transient.display_id) == "string" and transient.display_id ~= "" then
			display_id = transient.display_id :: string
		end
		if display_id ~= nil then
			item.display_id = display_id
			if transient == nil then
				transient = { display_id = display_id }
			elseif transient.display_id == nil then
				transient.display_id = display_id
			end
		end
		item.transient = transient
	elseif output_type == "error" then
		item.ename = if type(tbl.ename) == "string" then tbl.ename else ""
		item.evalue = if type(tbl.evalue) == "string" then tbl.evalue else ""
		local tb: { string } = {}
		if type(tbl.traceback) == "table" and not is_null(tbl.traceback, codec) then
			for i = 1, #(tbl.traceback :: { any }) do
				local line = (tbl.traceback :: { any })[i]
				if type(line) == "string" then
					table.insert(tb, line)
				elseif not is_null(line, codec) then
					table.insert(tb, tostring(line))
				end
			end
		elseif type(tbl.traceback) == "string" then
			table.insert(tb, tbl.traceback)
		end
		item.traceback = tb
	else
		if tbl.text ~= nil and not is_null(tbl.text, codec) then
			local text_str = normalize_text_field(tbl.text, codec)
			item.text = text_str
		end
		if type(tbl.data) == "table" and not is_null(tbl.data, codec) then
			item.data = normalize_mime_bundle(tbl.data, codec)
		end
		if type(tbl.metadata) == "table" and not is_null(tbl.metadata, codec) then
			item.metadata = clone_table(tbl.metadata, codec)
		end
	end

	return item
end

function Notebook.decode(raw_tbl: any, codec: JsonCodec?): (NotebookDoc?, string?)
	if type(raw_tbl) ~= "table" or is_null(raw_tbl, codec) then
		return nil, "invalid notebook: expected JSON object"
	end
	local tbl = raw_tbl :: { [any]: any }
	if type(tbl.cells) ~= "table" or is_null(tbl.cells, codec) then
		return nil, "invalid notebook: missing cells array"
	end
	if not is_valid_array_table(tbl.cells :: { [any]: any }) then
		return nil, "Invalid notebook: 'cells' must be an array."
	end

	local nbformat = if type(tbl.nbformat) == "number" then tbl.nbformat else 4
	local nbformat_minor = if type(tbl.nbformat_minor) == "number" then tbl.nbformat_minor else 5
	local raw_cells = tbl.cells :: { any }

	local reserved_ids: { [string]: boolean } = {}
	for i = 1, #raw_cells do
		local rc = raw_cells[i]
		if type(rc) == "table" and type((rc :: { [any]: any }).id) == "string" and (rc :: { [any]: any }).id ~= "" then
			reserved_ids[(rc :: { [any]: any }).id :: string] = true
		end
	end

	local assigned_ids: { [string]: boolean } = {}
	local cells: { Cell } = {}
	local next_cell_seq = 0
	local max_exec = 0

	for i = 1, #raw_cells do
		local rc = raw_cells[i]
		if type(rc) == "table" and not is_null(rc, codec) then
			local rc_tbl = rc :: { [any]: any }
			local cell_type: CellType = "code"
			if rc_tbl.cell_type == "markdown" or rc_tbl.cell_type == "raw" or rc_tbl.cell_type == "code" then
				cell_type = rc_tbl.cell_type :: CellType
			end

			local cell_id: string
			local has_disk_id = false
			if type(rc_tbl.id) == "string" and rc_tbl.id ~= "" and not assigned_ids[rc_tbl.id :: string] then
				cell_id = rc_tbl.id :: string
				has_disk_id = true
				assigned_ids[cell_id] = true
			else
				repeat
					next_cell_seq += 1
					cell_id = "cell-" .. tostring(next_cell_seq)
				until not reserved_ids[cell_id] and not assigned_ids[cell_id]
				reserved_ids[cell_id] = true
				assigned_ids[cell_id] = true
			end

			local source, source_shape = normalize_text_field(rc_tbl.source, codec)
			local exec_count: number? = nil
			local outputs: { OutputItem } = {}

			if cell_type == "code" then
				if type(rc_tbl.execution_count) == "number" then
					exec_count = rc_tbl.execution_count
					if (exec_count :: number) > max_exec then
						max_exec = exec_count :: number
					end
				end
				if type(rc_tbl.outputs) == "table" and not is_null(rc_tbl.outputs, codec) then
					local raw_outputs = rc_tbl.outputs :: { any }
					for j = 1, #raw_outputs do
						local norm = Notebook.normalize_output(raw_outputs[j], codec)
						if norm ~= nil then
							table.insert(outputs, norm)
						end
					end
				end
			end

			table.insert(cells, {
				id = cell_id,
				has_disk_id = has_disk_id,
				cell_type = cell_type,
				source = source,
				source_shape = source_shape,
				metadata = clone_table(rc_tbl.metadata, codec),
				execution_count = exec_count,
				outputs = outputs,
				raw = extract_unknown(rc_tbl, CELL_KNOWN, codec),
			})
		end
	end

	return {
		nbformat = nbformat,
		nbformat_minor = nbformat_minor,
		metadata = clone_table(tbl.metadata, codec),
		cells = cells,
		next_exec_count = math.max(1, max_exec + 1),
		next_cell_seq = math.max(next_cell_seq, #cells),
		raw = extract_unknown(tbl, TOP_KNOWN, codec),
	}, nil
end

local function encode_output(out: OutputItem, codec: JsonCodec): { [string]: any }
	local encoded: { [string]: any } = {}
	copy_unknown(encoded, out.raw, codec)
	encoded.output_type = out.output_type

	if out.output_type == "stream" then
		encoded.name = out.name or "stdout"
		local text = out.text or ""
		if out.text_shape == "lines" then
			encoded.text = codec.array(split_lines(text))
		else
			encoded.text = text
		end
	elseif out.output_type == "display_data" or out.output_type == "execute_result" then
		encoded.data = clone_table(out.data, codec)
		encoded.metadata = clone_table(out.metadata, codec)
		if out.output_type == "execute_result" then
			encoded.execution_count = if out.execution_count ~= nil then out.execution_count else codec.null
		end
		if out.transient ~= nil or out.display_id ~= nil then
			local tr = clone_table(out.transient, codec)
			if out.display_id ~= nil then
				tr.display_id = out.display_id
			end
			encoded.transient = tr
		end
	elseif out.output_type == "error" then
		encoded.ename = out.ename or ""
		encoded.evalue = out.evalue or ""
		encoded.traceback = codec.array(clone_string_array(out.traceback))
	else
		if out.text ~= nil then
			encoded.text = out.text
		end
		if out.data ~= nil then
			encoded.data = clone_table(out.data, codec)
		end
		if out.metadata ~= nil then
			encoded.metadata = clone_table(out.metadata, codec)
		end
		if out.traceback ~= nil then
			encoded.traceback = codec.array(clone_string_array(out.traceback))
		end
	end

	return encoded
end

function Notebook.encode(doc: NotebookDoc, codec: JsonCodec): any
	local encoded_cells: { any } = {}
	for i, cell in ipairs(doc.cells) do
		local c: { [string]: any } = {}
		copy_unknown(c, cell.raw, codec)
		c.cell_type = cell.cell_type
		if cell.has_disk_id then
			c.id = cell.id
		end
		c.metadata = clone_table(cell.metadata, codec)
		if cell.source_shape == "lines" then
			c.source = codec.array(split_lines(cell.source))
		else
			c.source = cell.source
		end
		if cell.cell_type == "code" then
			c.execution_count = if cell.execution_count ~= nil then cell.execution_count else codec.null
			local encoded_outputs: { any } = {}
			for j, out in ipairs(cell.outputs) do
				encoded_outputs[j] = encode_output(out, codec)
			end
			c.outputs = codec.array(encoded_outputs)
		end
		encoded_cells[i] = c
	end

	local root: { [string]: any } = {}
	copy_unknown(root, doc.raw, codec)
	root.nbformat = doc.nbformat
	root.nbformat_minor = doc.nbformat_minor
	root.metadata = clone_table(doc.metadata, codec)
	root.cells = codec.array(encoded_cells)
	return root
end

local function clone_output(out: OutputItem, codec: JsonCodec?): OutputItem
	return {
		output_type = out.output_type,
		name = out.name,
		text = out.text,
		text_shape = out.text_shape,
		data = if out.data ~= nil and not is_null(out.data, codec) then clone_table(out.data, codec) else nil,
		metadata = if out.metadata ~= nil and not is_null(out.metadata, codec)
			then clone_table(out.metadata, codec)
			else nil,
		execution_count = out.execution_count,
		ename = out.ename,
		evalue = out.evalue,
		traceback = if out.traceback ~= nil and not is_null(out.traceback, codec)
			then clone_string_array(out.traceback)
			else nil,
		display_id = out.display_id,
		transient = if out.transient ~= nil and not is_null(out.transient, codec)
			then clone_table(out.transient, codec)
			else nil,
		raw = if out.raw ~= nil and not is_null(out.raw, codec) then clone_table(out.raw, codec) else nil,
	}
end

function Notebook.clone_doc(doc: NotebookDoc, codec: JsonCodec?): NotebookDoc
	local cells: { Cell } = {}
	for i, cell in ipairs(doc.cells) do
		local outputs: { OutputItem } = {}
		for j, out in ipairs(cell.outputs) do
			outputs[j] = clone_output(out, codec)
		end
		cells[i] = {
			id = cell.id,
			has_disk_id = cell.has_disk_id,
			cell_type = cell.cell_type,
			source = cell.source,
			source_shape = cell.source_shape,
			metadata = clone_table(cell.metadata, codec),
			execution_count = cell.execution_count,
			outputs = outputs,
			raw = if cell.raw ~= nil and not is_null(cell.raw, codec) then clone_table(cell.raw, codec) else nil,
		}
	end
	return {
		nbformat = doc.nbformat,
		nbformat_minor = doc.nbformat_minor,
		metadata = clone_table(doc.metadata, codec),
		cells = cells,
		next_exec_count = doc.next_exec_count,
		next_cell_seq = doc.next_cell_seq,
		raw = if doc.raw ~= nil and not is_null(doc.raw, codec) then clone_table(doc.raw, codec) else nil,
	}
end

function Notebook.encode_single_cell(code: string, codec: JsonCodec): any
	return {
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = codec.array({
			{
				id = "cell-1",
				cell_type = "code",
				metadata = {},
				source = code,
				execution_count = codec.null,
				outputs = codec.array({}),
			},
		}),
	}
end

function Notebook.extract_single_cell_outputs(raw_tbl: any, codec: JsonCodec?): ({ OutputItem }?, string?)
	if type(raw_tbl) ~= "table" or is_null(raw_tbl, codec) then
		return nil, "invalid output notebook: expected JSON object"
	end
	local tbl = raw_tbl :: { [any]: any }
	if type(tbl.cells) ~= "table" or is_null(tbl.cells, codec) then
		return nil, "invalid output notebook: missing cells array"
	end
	local raw_cells = tbl.cells :: { any }
	if #raw_cells == 0 then
		return nil, "invalid output notebook: no cells"
	end
	local target: { [any]: any }? = nil
	for i = 1, #raw_cells do
		local c = raw_cells[i]
		if type(c) == "table" and (c :: { [any]: any }).cell_type == "code" then
			target = c :: { [any]: any }
			break
		end
	end
	if target == nil and type(raw_cells[1]) == "table" then
		target = raw_cells[1] :: { [any]: any }
	end
	if target == nil then
		return nil, "invalid output notebook: malformed cell"
	end

	local outputs: { OutputItem } = {}
	local raw_outputs = target.outputs
	if type(raw_outputs) == "table" and not is_null(raw_outputs, codec) then
		for i = 1, #(raw_outputs :: { any }) do
			local norm = Notebook.normalize_output((raw_outputs :: { any })[i], codec)
			if norm ~= nil then
				table.insert(outputs, norm)
			end
		end
	end
	return outputs, nil
end

function Notebook.has_error_output(outputs: { OutputItem }): (boolean, string?)
	for _, out in ipairs(outputs) do
		if out.output_type == "error" then
			local ename = out.ename or ""
			local evalue = out.evalue or ""
			if ename ~= "" and evalue ~= "" then
				return true, ename .. ": " .. evalue
			elseif ename ~= "" then
				return true, ename
			elseif evalue ~= "" then
				return true, evalue
			end
			return true, "Error"
		end
	end
	return false, nil
end

function Notebook.find_cell(doc: NotebookDoc, cell_id: string): (Cell?, number?)
	for i, cell in ipairs(doc.cells) do
		if cell.id == cell_id then
			return cell, i
		end
	end
	return nil, nil
end

function Notebook.set_cell_source(doc: NotebookDoc, cell_id: string, source: string): boolean
	local cell = Notebook.find_cell(doc, cell_id)
	if cell == nil then
		return false
	end
	cell.source = source
	return true
end

function Notebook.prepare_cell_run(doc: NotebookDoc, cell_id: string): boolean
	local cell = Notebook.find_cell(doc, cell_id)
	if cell == nil then
		return false
	end
	cell.outputs = {}
	cell.execution_count = nil
	return true
end

function Notebook.append_output(
	doc: NotebookDoc,
	cell_id: string,
	out: OutputItem,
	pending_clear: boolean?,
	codec: JsonCodec?
): boolean
	local cell = Notebook.find_cell(doc, cell_id)
	if cell == nil then
		return false
	end
	local norm = Notebook.normalize_output(out, codec)
	if norm == nil then
		return false
	end
	if pending_clear then
		cell.outputs = {}
	end
	if norm.output_type == "stream" and #cell.outputs > 0 then
		local last = cell.outputs[#cell.outputs]
		if last.output_type == "stream" and (last.name or "stdout") == (norm.name or "stdout") then
			last.text = (last.text or "") .. (norm.text or "")
			return true
		end
	end
	table.insert(cell.outputs, norm)
	return true
end

local function update_display_in_cell(cell: Cell, display_id: string, data: { [string]: any }, metadata: { [string]: any }?): boolean
	local norm_data = normalize_mime_bundle(data, nil)
	local updated = false
	for _, out in ipairs(cell.outputs) do
		local out_did = out.display_id
		if out_did == nil and out.transient ~= nil and type(out.transient.display_id) == "string" then
			out_did = out.transient.display_id :: string
		end
		if out_did == display_id then
			out.data = clone_table(norm_data, nil)
			if metadata ~= nil then
				out.metadata = clone_table(metadata, nil)
			end
			updated = true
		end
	end
	return updated
end

function Notebook.update_display(
	doc: NotebookDoc,
	cell_id: string?,
	display_id: string,
	data: { [string]: any },
	metadata: { [string]: any }?
): boolean
	if display_id == "" then
		return false
	end
	if cell_id ~= nil then
		local cell = Notebook.find_cell(doc, cell_id)
		if cell == nil then
			return false
		end
		return update_display_in_cell(cell, display_id, data, metadata)
	end
	local updated = false
	for _, cell in ipairs(doc.cells) do
		if update_display_in_cell(cell, display_id, data, metadata) then
			updated = true
		end
	end
	return updated
end

function Notebook.clear_outputs(doc: NotebookDoc, cell_id: string): boolean
	local cell = Notebook.find_cell(doc, cell_id)
	if cell == nil then
		return false
	end
	cell.outputs = {}
	return true
end

function Notebook.finish_cell_run(doc: NotebookDoc, cell_id: string, exec_count: number?): number
	local cell = Notebook.find_cell(doc, cell_id)
	if cell == nil then
		return 0
	end
	local count = if exec_count ~= nil and exec_count > 0 then exec_count else doc.next_exec_count
	cell.execution_count = count
	for _, out in ipairs(cell.outputs) do
		if out.output_type == "execute_result" and out.execution_count == nil then
			out.execution_count = count
		end
	end
	if count >= doc.next_exec_count then
		doc.next_exec_count = count + 1
	end
	return count
end

function Notebook.insert_cell(
	doc: NotebookDoc,
	index_or_after_id: (number | string)?,
	cell_type: CellType?,
	before: boolean?
): Cell
	local resolved_type: CellType = if cell_type == "markdown" or cell_type == "raw" or cell_type == "code"
		then cell_type
		else "code"
	local pos: number
	if type(index_or_after_id) == "number" then
		pos = math.clamp(math.floor(index_or_after_id), 1, #doc.cells + 1)
	elseif type(index_or_after_id) == "string" then
		local _, idx = Notebook.find_cell(doc, index_or_after_id)
		if idx ~= nil then
			pos = if before then idx else idx + 1
		else
			pos = #doc.cells + 1
		end
	else
		pos = if before then 1 else #doc.cells + 1
	end

	local has_disk_id = doc.nbformat > 4 or (doc.nbformat == 4 and doc.nbformat_minor >= 5)
	local cell: Cell = {
		id = allocate_cell_id(doc),
		has_disk_id = has_disk_id,
		cell_type = resolved_type,
		source = "",
		source_shape = "lines",
		metadata = {},
		execution_count = nil,
		outputs = {},
		raw = nil,
	}
	table.insert(doc.cells, pos, cell)
	return cell
end

function Notebook.delete_cell(doc: NotebookDoc, cell_id: string): (Cell?, number?)
	local cell, idx = Notebook.find_cell(doc, cell_id)
	if cell == nil or idx == nil then
		return nil, nil
	end
	table.remove(doc.cells, idx)
	return cell, idx
end

function Notebook.restore_cell(doc: NotebookDoc, cell: Cell, index: number): number
	local pos = math.clamp(math.floor(index), 1, #doc.cells + 1)
	table.insert(doc.cells, pos, cell)
	return pos
end

function Notebook.move_cell(doc: NotebookDoc, cell_id: string, delta: number): boolean
	if delta == 0 then
		return false
	end
	local cell, idx = Notebook.find_cell(doc, cell_id)
	if cell == nil or idx == nil then
		return false
	end
	local target = idx + delta
	if target < 1 or target > #doc.cells then
		return false
	end
	table.remove(doc.cells, idx)
	table.insert(doc.cells, target, cell)
	return true
end

function Notebook.set_cell_type(doc: NotebookDoc, cell_id: string, cell_type: CellType): boolean
	if cell_type ~= "code" and cell_type ~= "markdown" and cell_type ~= "raw" then
		return false
	end
	local cell = Notebook.find_cell(doc, cell_id)
	if cell == nil or cell.cell_type == cell_type then
		return false
	end
	cell.cell_type = cell_type
	if cell_type ~= "code" then
		cell.outputs = {}
		cell.execution_count = nil
	end
	return true
end

function Notebook.code_cell_ids(doc: NotebookDoc): { string }
	local ids: { string } = {}
	for _, cell in ipairs(doc.cells) do
		if cell.cell_type == "code" then
			table.insert(ids, cell.id)
		end
	end
	return ids
end

return Notebook
