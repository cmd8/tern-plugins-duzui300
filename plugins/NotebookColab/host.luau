--!strict

local Notebook = require("./lib/notebook")
local TextEdit = require("./lib/textedit")
local ColabCli = require("./lib/colab_cli")
local Ipc = require("./lib/ipc")
local Executor = require("./lib/executor")
local View = require("./lib/view")
local AgentPrompt = require("./lib/agent_prompt")
local CopilotLink = require("./lib/copilot_link")

type BlockState = {
	pane: number,
	cx: BlockCx,
	path: string,
	doc: Notebook.NotebookDoc,
	base_doc: Notebook.NotebookDoc,
	pre_agent_doc: Notebook.NotebookDoc?,
	agent_changes: { [string]: AgentPrompt.AgentChangeKind },
	agent_changed_list: { AgentPrompt.AgentChangeEntry },
	disk_hash: string?,
	disk_conflict_hash: string?,
	deferred_reload_hash: string?,
	watch_timer: TimerHandle?,
	dirty: boolean,
	read_error: boolean,
	stopped: boolean,
	session: string?,
	sub: Executor.Subscription?,
	attach_gen: number,
	kernel_state: Executor.KernelState,
	exec_mode: Executor.ExecMode,
	peers: number,
	hardware: string?,
	fallback_reason: string?,
	selected_cell_id: string?,
	focused_cell_id: string?,
	editors: { [string]: TextEdit.EditorState },
	cell_run_state: { [string]: View.CellRunState },
	cell_pending_jobs: { [string]: { string } },
	cell_running_job: { [string]: string },
	submitting_done_jobs: { [string]: boolean }?,
	md_editing: { [string]: boolean },
	pending_clear: { [string]: boolean },
	collapsed_outputs: { [string]: boolean },
	cell_started_at: { [string]: number },
	cell_duration_ms: { [string]: number },
	copilot: CopilotLink.CopilotStatus,
	blob_cache: { [string]: string },
	banner: View.BannerState?,
	last_deleted: { cell: Notebook.Cell, index: number }?,
	auto_pick_done: boolean,
	colab_bin: string?,
}

local KV_COLAB_BIN = "nb_colab_bin"
local KV_COLAB_PYTHON = "nb_colab_python"

local JSON_CODEC: Notebook.JsonCodec = {
	array = function(t: { any }?): any
		return tern.json.array(t or {})
	end,
	null = tern.json.null,
	is_null = function(v: any): boolean
		return v == tern.json.null
	end,
}

local BRIDGE_SCRIPT = ColabCli.join_path(tern.plugin.dir, "scripts/colab_bridge.py")
local AGENT_SCRIPT = ColabCli.join_path(tern.plugin.dir, "scripts/nb_agent.py")

local MAX_NOTEBOOK_BYTES = 32 * 1024 * 1024
local DISK_WATCH_INTERVAL_MS = 1500
local MAX_AGENT_IMAGES = 4
local MAX_EXPORT_IMAGE_BYTES = 4 * 1024 * 1024
local EXPORT_IMAGE_SPECS = {
	{ mime = "image/png", ext = "png" },
	{ mime = "image/jpeg", ext = "jpg" },
	{ mime = "image/gif", ext = "gif" },
	{ mime = "image/webp", ext = "webp" },
}

local executor = Executor.new()
local panes_by_id: { [number]: BlockState } = {}

local resolved_colab_bin: string? = nil
local resolved_python_bin: string? = nil
local resolving_bins = false
local bins_resolved = false
local on_bins_ready_waiters: { () -> () } = {}

local function safe_kv_get(key: string): any
	local ok, val = pcall(tern.kv.get, key)
	if ok then
		return val
	end
	return nil
end

local function safe_kv_set(key: string, val: any)
	pcall(tern.kv.set, key, val)
end

local function is_usable_file(path: any): boolean
	if type(path) ~= "string" or path == "" then
		return false
	end
	if not ColabCli.is_absolute_path(path) then
		return false
	end
	return tern.fs.exists(path)
end

local function notify_bins_ready()
	bins_resolved = resolved_colab_bin ~= nil
	resolving_bins = false
	executor:update_config({
		colab_bin = resolved_colab_bin,
		python_bin = resolved_python_bin,
		bridge_script = BRIDGE_SCRIPT,
	})
	for _, st in pairs(panes_by_id) do
		if not st.stopped then
			st.colab_bin = resolved_colab_bin
		end
	end
	local waiters = on_bins_ready_waiters
	on_bins_ready_waiters = {}
	for _, cb in ipairs(waiters) do
		pcall(cb)
	end
end

local function probe_python_candidates(candidates: { string }, idx: number)
	if idx > #candidates then
		notify_bins_ready()
		return
	end
	local candidate = candidates[idx]
	if ColabCli.is_absolute_path(candidate) and not tern.fs.exists(candidate) then
		probe_python_candidates(candidates, idx + 1)
		return
	end
	local ok_run = pcall(function()
		tern.process.run(
			{ candidate, "-u", BRIDGE_SCRIPT, "--check" },
			{ stdin = "", env = ColabCli.utf8_env(), timeout_ms = 5000 },
			function(res)
				if res.status == 0 and not res.timed_out then
					resolved_python_bin = candidate
					if ColabCli.is_absolute_path(candidate) then
						safe_kv_set(KV_COLAB_PYTHON, candidate)
					end
					notify_bins_ready()
				else
					probe_python_candidates(candidates, idx + 1)
				end
			end
		)
	end)
	if not ok_run then
		probe_python_candidates(candidates, idx + 1)
	end
end

local function finish_colab_bin_step(found_bin: string?)
	resolved_colab_bin = found_bin
	if found_bin ~= nil and ColabCli.is_absolute_path(found_bin) then
		safe_kv_set(KV_COLAB_BIN, found_bin)
	end

	local cached_py = safe_kv_get(KV_COLAB_PYTHON)
	if is_usable_file(cached_py) then
		local py_str = cached_py :: string
		local ok_run = pcall(function()
			tern.process.run(
				{ py_str, "-u", BRIDGE_SCRIPT, "--check" },
				{ stdin = "", env = ColabCli.utf8_env(), timeout_ms = 5000 },
				function(res)
					if res.status == 0 and not res.timed_out then
						resolved_python_bin = py_str
						notify_bins_ready()
					else
						local cands = ColabCli.candidate_pythons(tern.getenv, tern.runtime.os, found_bin)
						probe_python_candidates(cands, 1)
					end
				end
			)
		end)
		if ok_run then
			return
		end
	end

	local py_candidates = ColabCli.candidate_pythons(tern.getenv, tern.runtime.os, found_bin)
	probe_python_candidates(py_candidates, 1)
end

local function ensure_binaries(cb: (() -> ())?)
	if bins_resolved and resolved_colab_bin ~= nil then
		if cb ~= nil then
			cb()
		end
		return
	end
	if cb ~= nil then
		table.insert(on_bins_ready_waiters, cb)
	end
	if resolving_bins then
		return
	end
	resolving_bins = true

	local ok_start, start_err = pcall(function()
		local cached_bin = safe_kv_get(KV_COLAB_BIN)
		if is_usable_file(cached_bin) then
			finish_colab_bin_step(cached_bin :: string)
			return
		end

		local candidates = ColabCli.candidate_bins(tern.getenv, tern.runtime.os)
		for _, cand in ipairs(candidates) do
			if is_usable_file(cand) then
				finish_colab_bin_step(cand)
				return
			end
		end

		local is_windows = tern.runtime.os == "windows"
		local lookup_argv = if is_windows then { "where.exe", "colab" } else { "sh", "-c", "command -v colab" }
		local ok_run = pcall(function()
			tern.process.run(lookup_argv, { stdin = "", timeout_ms = 5000 }, function(res)
				if res.status == 0 and type(res.stdout) == "string" then
					for line in string.gmatch(res.stdout, "[^\r\n]+") do
						local trimmed = string.match(line, "^%s*(.-)%s*$") or ""
						if trimmed ~= "" then
							finish_colab_bin_step(trimmed)
							return
						end
					end
				end
				finish_colab_bin_step(nil)
			end)
		end)
		if not ok_run then
			finish_colab_bin_step(nil)
		end
	end)
	if not ok_start then
		resolving_bins = false
		notify_bins_ready()
		if tern.log and tern.log.warn then
			tern.log.warn("ensure_binaries failed", tostring(start_err))
		end
	end
end

local function ensure_editor(state: BlockState, cell: Notebook.Cell): TextEdit.EditorState
	local ed = state.editors[cell.id]
	if ed == nil then
		ed = TextEdit.new_editor(TextEdit.utf16_len(cell.source))
		state.editors[cell.id] = ed
	end
	return ed
end

local function utf16_prev(s: string, offset16: number): number
	if offset16 <= 0 then
		return 0
	end
	local len = #s
	local i = 1
	local units = 0
	local last_units = 0
	while i <= len and units < offset16 do
		last_units = units
		local b = string.byte(s, i)
		local step = 1
		local u = 1
		if b < 0x80 or b < 0xC0 then
			step = 1
			u = 1
		elseif b < 0xE0 then
			step = 2
			u = 1
		elseif b < 0xF0 then
			step = 3
			u = 1
		else
			step = 4
			u = 2
		end
		i = math.min(i + step, len + 1)
		units += u
	end
	return last_units
end

local function utf16_next(s: string, offset16: number): number
	local total = TextEdit.utf16_len(s)
	if offset16 >= total then
		return total
	end
	local len = #s
	local i = 1
	local units = 0
	while i <= len do
		local b = string.byte(s, i)
		local step = 1
		local u = 1
		if b < 0x80 or b < 0xC0 then
			step = 1
			u = 1
		elseif b < 0xE0 then
			step = 2
			u = 1
		elseif b < 0xF0 then
			step = 3
			u = 1
		else
			step = 4
			u = 2
		end
		if units >= offset16 then
			return math.min(units + u, total)
		end
		i = math.min(i + step, len + 1)
		units += u
	end
	return total
end

local function line_bounds_16(s: string, offset16: number): (number, number)
	local byte_pos = TextEdit.utf16_to_byte(s, offset16)
	local line_start_b = 1
	for i = byte_pos - 1, 1, -1 do
		if string.byte(s, i) == 10 then
			line_start_b = i + 1
			break
		end
	end
	local next_nl = string.find(s, "\n", byte_pos, true)
	local line_end_b = if next_nl ~= nil then next_nl - 1 else #s
	local start16 = TextEdit.utf16_len(string.sub(s, 1, line_start_b - 1))
	local end16 = TextEdit.utf16_len(string.sub(s, 1, line_end_b))
	return start16, end16
end

local function move_vertical_16(s: string, offset16: number, delta: number): number
	local cur_start, cur_end = line_bounds_16(s, offset16)
	local col = offset16 - cur_start
	if delta < 0 then
		if cur_start == 0 then
			return 0
		end
		local prev_end = cur_start - 1
		local prev_start = line_bounds_16(s, prev_end)
		return math.min(prev_start + col, prev_end)
	end
	local total = TextEdit.utf16_len(s)
	if cur_end >= total then
		return total
	end
	local next_start = cur_end + 1
	local _, next_end = line_bounds_16(s, next_start)
	return math.min(next_start + col, next_end)
end

local function save_notebook(
	state: BlockState,
	notify_success: boolean,
	force_overwrite: boolean?,
	doc_override: Notebook.NotebookDoc?
): boolean
	local overwrite = force_overwrite == true
	if state.read_error and not overwrite then
		return false
	end
	local doc_to_save = doc_override or state.doc
	if not overwrite then
		local conflict_hash: string? = state.disk_conflict_hash
		if state.disk_hash ~= nil then
			local read_ok, raw = pcall(tern.fs.read, state.path, MAX_NOTEBOOK_BYTES)
			if read_ok and type(raw) == "string" then
				local current_disk_hash = tern.sha256(raw)
				if current_disk_hash ~= state.disk_hash then
					conflict_hash = current_disk_hash
				end
			end
		end
		if conflict_hash ~= nil then
			state.disk_conflict_hash = conflict_hash
			state.banner = {
				kind = "warn",
				text = "Notebook changed on disk; auto-save paused. Reload from Disk or press Ctrl+S to overwrite.",
				action = "reload_from_disk",
				action_label = "Reload from Disk",
			}
			if doc_override == nil then
				state.dirty = true
			end
			if not state.stopped then
				state.cx:render()
			end
			return false
		end
	end
	local enc_ok, payload = pcall(function()
		return tern.json.encode(Notebook.encode(doc_to_save, JSON_CODEC), true)
	end)
	if not enc_ok or type(payload) ~= "string" then
		local msg = "Failed to encode notebook: " .. tostring(payload)
		state.banner = { kind = "error", text = msg }
		if not state.stopped then
			state.cx:toast("error", "Save failed", msg)
		end
		return false
	end
	local write_ok, write_err = pcall(tern.fs.write, state.path, payload)
	if not write_ok then
		local msg = "Could not write " .. ColabCli.basename(state.path) .. ": " .. tostring(write_err)
		state.banner = { kind = "error", text = msg }
		if not state.stopped then
			state.cx:toast("error", "Save failed", tostring(write_err))
		end
		return false
	end
	state.base_doc = Notebook.clone_doc(doc_to_save, JSON_CODEC)
	state.disk_hash = tern.sha256(payload)
	state.disk_conflict_hash = nil
	state.deferred_reload_hash = nil
	state.dirty = false
	state.read_error = false
	if state.banner ~= nil and state.banner.action == "reload_from_disk" then
		state.banner = nil
	end
	if notify_success and not state.stopped then
		state.cx:toast("success", "Saved", ColabCli.basename(state.path))
	end
	return true
end

local function focus_cell(state: BlockState, cx: BlockCx, cell_id: string?)
	if cell_id == nil then
		state.focused_cell_id = nil
		cx:frame({ { "focus", tern.json.null } })
		return
	end
	local cell = Notebook.find_cell(state.doc, cell_id)
	if cell == nil then
		state.focused_cell_id = nil
		cx:frame({ { "focus", tern.json.null } })
		return
	end
	state.selected_cell_id = cell.id
	if cell.cell_type == "markdown" then
		state.md_editing[cell.id] = true
	end
	ensure_editor(state, cell)
	state.focused_cell_id = cell.id
	cx:frame({ { "focus", View.editor_node_id(cell.id) } })
end

local function blur_editor(state: BlockState, cx: BlockCx)
	local prev = state.focused_cell_id
	state.focused_cell_id = nil
	if prev ~= nil then
		local cell = Notebook.find_cell(state.doc, prev)
		if cell ~= nil and cell.cell_type == "markdown" then
			state.md_editing[prev] = false
		end
	end
	cx:frame({ { "focus", tern.json.null } })
end

local function has_active_run(state: BlockState): boolean
	for _, run_state in pairs(state.cell_run_state) do
		if run_state == "running" or run_state == "queued" then
			return true
		end
	end
	return false
end

local function clear_cell_exec_tracking(state: BlockState, cell_id: string)
	state.cell_run_state[cell_id] = nil
	state.cell_pending_jobs[cell_id] = nil
	state.cell_running_job[cell_id] = nil
	state.pending_clear[cell_id] = nil
	state.collapsed_outputs[cell_id] = nil
	state.cell_started_at[cell_id] = nil
	state.cell_duration_ms[cell_id] = nil
end

local function clear_agent_provenance(state: BlockState)
	state.agent_changes = {}
	state.agent_changed_list = {}
	state.pre_agent_doc = nil
end

local function mark_local_mutation(state: BlockState)
	state.dirty = true
	state.pre_agent_doc = nil
end

local function cancel_disk_watch(state: BlockState)
	if state.watch_timer ~= nil then
		local handle = state.watch_timer
		state.watch_timer = nil
		pcall(function()
			handle:cancel()
		end)
	end
end

local function reload_from_disk(state: BlockState, cx: BlockCx, force: boolean): boolean
	if state.stopped then
		return false
	end
	if not tern.fs.exists(state.path) then
		if force then
			cx:toast("warning", "Reload failed", "File not found: " .. ColabCli.basename(state.path))
		end
		return false
	end
	local read_ok, raw = pcall(tern.fs.read, state.path, MAX_NOTEBOOK_BYTES)
	if not read_ok or type(raw) ~= "string" then
		if force then
			cx:toast("warning", "Reload failed", tostring(raw))
		end
		return false
	end
	local hash = tern.sha256(raw)
	if not force and (hash == state.disk_hash or hash == state.disk_conflict_hash) then
		if hash == state.disk_hash and state.deferred_reload_hash ~= nil then
			state.deferred_reload_hash = nil
			if state.banner ~= nil and state.banner.kind == "info" and state.banner.action == "reload_from_disk" then
				state.banner = nil
				cx:render()
			end
		end
		return false
	end
	if not force and has_active_run(state) then
		if state.deferred_reload_hash ~= hash then
			state.deferred_reload_hash = hash
			state.banner = {
				kind = "info",
				text = "Notebook changed on disk; will merge when running cell finishes.",
				action = "reload_from_disk",
				action_label = "Reload now",
			}
			cx:render()
		end
		return false
	end
	state.deferred_reload_hash = nil
	if string.match(raw, "^%s*$") ~= nil then
		if force then
			cx:toast("warning", "Reload failed", "Notebook file is empty.")
		end
		return false
	end
	local dec_ok, decoded = pcall(tern.json.decode, raw)
	if not dec_ok then
		if force then
			cx:toast("warning", "Reload failed", "Invalid notebook JSON: " .. tostring(decoded))
		end
		return false
	end
	local new_doc, nb_err = Notebook.decode(decoded, JSON_CODEC)
	if new_doc == nil then
		if force then
			cx:toast("warning", "Reload failed", nb_err or "Invalid nbformat notebook.")
		end
		return false
	end

	local next_doc: Notebook.NotebookDoc
	local next_dirty = false
	local changed_editor_ids: { [string]: boolean }
	local next_selected: string?
	local keep_focus: boolean
	local show_reload_toast = force

	if force then
		local reconciled = AgentPrompt.reconcile_reload(
			state.doc,
			new_doc,
			state.selected_cell_id,
			state.focused_cell_id
		)
		next_doc = new_doc
		changed_editor_ids = reconciled.changed_editor_ids
		next_selected = reconciled.selected_cell_id
		keep_focus = reconciled.keep_focus
		clear_agent_provenance(state)
	else
		local res = AgentPrompt.reconcile_three_way(
			state.base_doc,
			state.doc,
			new_doc,
			state.dirty,
			state.selected_cell_id,
			state.focused_cell_id
		)
		if res.kind == "conflict" or res.doc == nil then
			state.disk_conflict_hash = hash
			state.banner = {
				kind = "warn",
				text = "Notebook changed on disk in cells with unsaved local edits.",
				action = "reload_from_disk",
				action_label = "Reload from disk",
			}
			cx:render()
			return false
		end

		if #res.changed_list > 0 then
			state.pre_agent_doc = Notebook.clone_doc(state.doc, JSON_CODEC)
			state.agent_changes = res.agent_changes
			state.agent_changed_list = res.changed_list
		else
			show_reload_toast = true
		end
		next_doc = res.doc
		next_dirty = res.local_still_dirty
		changed_editor_ids = res.changed_editor_ids
		next_selected = res.selected_cell_id
		keep_focus = res.keep_focus
	end

	local had_read_error = state.read_error
	state.doc = next_doc
	state.base_doc = Notebook.clone_doc(new_doc, JSON_CODEC)
	state.disk_hash = hash
	state.disk_conflict_hash = nil
	state.dirty = next_dirty
	state.read_error = false
	state.last_deleted = nil

	for cid in pairs(changed_editor_ids) do
		state.editors[cid] = nil
	end

	local surviving: { [string]: boolean } = {}
	for _, cell in ipairs(next_doc.cells) do
		surviving[cell.id] = true
		local existing_run = state.cell_run_state[cell.id]
		if existing_run ~= "running" and existing_run ~= "queued" then
			if cell.cell_type == "code" and Notebook.has_error_output(cell.outputs) then
				state.cell_run_state[cell.id] = "error"
			elseif existing_run == "error" then
				state.cell_run_state[cell.id] = "idle"
			end
		end
	end
	local removed_exec_ids: { [string]: boolean } = {}
	for cid in pairs(state.cell_run_state) do
		if not surviving[cid] then
			removed_exec_ids[cid] = true
		end
	end
	for cid in pairs(state.cell_pending_jobs) do
		if not surviving[cid] then
			removed_exec_ids[cid] = true
		end
	end
	for cid in pairs(state.cell_running_job) do
		if not surviving[cid] then
			removed_exec_ids[cid] = true
		end
	end
	for cid in pairs(state.pending_clear) do
		if not surviving[cid] then
			removed_exec_ids[cid] = true
		end
	end
	for cid in pairs(removed_exec_ids) do
		clear_cell_exec_tracking(state, cid)
	end
	for cid in pairs(state.md_editing) do
		if not surviving[cid] then
			state.md_editing[cid] = nil
		end
	end
	for cid in pairs(state.collapsed_outputs) do
		if not surviving[cid] then
			state.collapsed_outputs[cid] = nil
		end
	end

	if state.focused_cell_id ~= nil and not keep_focus then
		blur_editor(state, cx)
	end
	state.selected_cell_id = next_selected

	if state.banner ~= nil and (state.banner.action == "reload_from_disk" or had_read_error) then
		state.banner = nil
	end
	if not state.stopped then
		if show_reload_toast then
			cx:toast("info", "Reloaded from disk", ColabCli.basename(state.path))
		end
		cx:render()
	end
	return true
end

local function schedule_disk_watch(state: BlockState)
	cancel_disk_watch(state)
	if state.stopped then
		return
	end
	local handle: TimerHandle? = nil
	handle = tern.timer(DISK_WATCH_INTERVAL_MS, function()
		if state.watch_timer == handle then
			state.watch_timer = nil
		end
		if state.stopped then
			return
		end
		if not has_active_run(state) and state.deferred_reload_hash ~= nil then
			state.deferred_reload_hash = nil
		end
		local ok, err = pcall(reload_from_disk, state, state.cx, false)
		if not ok and tern.log and tern.log.warn then
			tern.log.warn("disk watch reload failed: " .. tostring(err))
		end
		schedule_disk_watch(state)
	end)
	state.watch_timer = handle
end

local function export_agent_images(state: BlockState, target_cell_id: string?): { AgentPrompt.ExportedImage }
	local exported: { AgentPrompt.ExportedImage } = {}
	local candidates: { { index: number, cell: Notebook.Cell } } = {}
	if target_cell_id ~= nil and target_cell_id ~= "" then
		local cell, idx = Notebook.find_cell(state.doc, target_cell_id)
		if cell ~= nil and idx ~= nil then
			table.insert(candidates, { index = idx, cell = cell })
		end
	else
		for i = #state.doc.cells, 1, -1 do
			table.insert(candidates, { index = i, cell = state.doc.cells[i] })
		end
	end

	local img_dir = ColabCli.join_path(tern.plugin.data, "agent-images")
	local dir_ready = false

	for _, entry in ipairs(candidates) do
		if #exported >= MAX_AGENT_IMAGES then
			break
		end
		local cell = entry.cell
		if cell.cell_type == "code" then
			for _, out in ipairs(cell.outputs) do
				if #exported >= MAX_AGENT_IMAGES then
					break
				end
				if (out.output_type == "display_data" or out.output_type == "execute_result") and out.data ~= nil then
					for _, spec in ipairs(EXPORT_IMAGE_SPECS) do
						local b64 = out.data[spec.mime]
						if type(b64) == "string" and b64 ~= "" then
							local approx_bytes = math.floor((#b64 * 3) / 4)
							if approx_bytes <= MAX_EXPORT_IMAGE_BYTES + 16 then
								local dec_ok, decoded = pcall(tern.base64.decode, b64)
								if dec_ok and type(decoded) == "string" and #decoded <= MAX_EXPORT_IMAGE_BYTES then
									if not dir_ready then
										pcall(tern.fs.mkdir, img_dir)
										dir_ready = true
									end
									local digest = string.sub(tern.sha256(decoded), 1, 12)
									local filename = string.format("cell-%d-%s.%s", entry.index, digest, spec.ext)
									local out_path = ColabCli.join_path(img_dir, filename)
									local write_ok = pcall(tern.fs.write, out_path, decoded)
									if write_ok then
										table.insert(exported, {
											cell_index = entry.index,
											cell_id = cell.id,
											path = out_path,
										})
									end
								end
							end
							break
						end
					end
				end
			end
		end
	end

	if target_cell_id == nil and #exported > 1 then
		local reversed: { AgentPrompt.ExportedImage } = {}
		for i = #exported, 1, -1 do
			table.insert(reversed, exported[i])
		end
		return reversed
	end
	return exported
end

local function sync_block_status(state: BlockState)
	if state.stopped then
		return
	end
	if state.kernel_state == "busy" or state.kernel_state == "restarting" then
		state.cx:status("working", {
			msg = if state.session ~= nil then ("Colab: " .. state.session) else "Running notebook",
		})
	elseif state.kernel_state == "error" then
		state.cx:status("error", { msg = "Colab session error" })
	else
		state.cx:status("idle")
	end
end

local function track_pending_job(state: BlockState, cell_id: string, job_id: string)
	local list = state.cell_pending_jobs[cell_id]
	if list == nil then
		list = {}
		state.cell_pending_jobs[cell_id] = list
	end
	table.insert(list, job_id)
end

local function remove_pending_job(state: BlockState, cell_id: string, job_id: string): number
	local list = state.cell_pending_jobs[cell_id]
	if list == nil then
		return 0
	end
	for i = 1, #list do
		if list[i] == job_id then
			table.remove(list, i)
			break
		end
	end
	if #list == 0 then
		state.cell_pending_jobs[cell_id] = nil
		return 0
	end
	return #list
end

local function detach_current_session(state: BlockState)
	state.attach_gen += 1
	if state.sub ~= nil then
		executor:detach(state.sub)
		state.sub = nil
	end
	state.session = nil
	state.kernel_state = "disconnected"
	state.peers = 0
	state.hardware = nil
	state.fallback_reason = nil
	state.cell_pending_jobs = {}
	state.cell_running_job = {}
	state.cell_started_at = {}
	for cell_id, st in pairs(state.cell_run_state) do
		if st == "queued" or st == "running" then
			state.cell_run_state[cell_id] = "idle"
		end
	end
	sync_block_status(state)
end

local function handle_exec_event(state: BlockState, ev: Executor.ExecEvent)
	if state.stopped or state.session ~= ev.session then
		return
	end

	if ev.ev == "status" then
		state.kernel_state = ev.state
		state.exec_mode = ev.mode
		state.peers = ev.peers or 1
		if ev.hardware ~= nil then
			state.hardware = ev.hardware
		end
		state.fallback_reason = ev.fallback_reason
		sync_block_status(state)
		state.cx:render()
		return
	end

	if ev.ev == "mode_changed" then
		state.exec_mode = ev.mode
		state.fallback_reason = ev.reason
		if ev.mode == "cli_fallback" then
			state.banner = {
				kind = "warn",
				text = ev.reason or "Switched to CLI fallback mode (outputs arrive when cell completes).",
				action = "retry_bridge",
				action_label = "Retry Bridge",
			}
		end
		state.cx:render()
		return
	end

	if ev.ev == "error" then
		local detail = tostring(ev.detail or "Colab runtime error.")
		if ev.code == "auth_failed" then
			state.banner = {
				kind = "error",
				text = "Colab authentication required. Run 'colab usage' in a terminal to sign in, then retry.",
				action = "retry_bridge",
				action_label = "Retry",
			}
		elseif ev.code == "session_missing" then
			state.banner = {
				kind = "error",
				text = detail .. " Pick another Colab session to continue.",
				action = "pick_session",
				action_label = "Pick Session",
			}
		else
			state.banner = { kind = "error", text = detail }
		end
		state.cx:render()
		return
	end

	if ev.ev == "job_started" then
		local cell_id = ev.cell_id :: string
		local cell = Notebook.find_cell(state.doc, cell_id)
		if cell == nil or cell.cell_type ~= "code" then
			return
		end
		if type(ev.job_id) == "string" then
			state.cell_running_job[cell_id] = ev.job_id
		end
		Notebook.prepare_cell_run(state.doc, cell_id)
		state.cell_run_state[cell_id] = "running"
		state.cell_started_at[cell_id] = tern.now()
		state.cell_duration_ms[cell_id] = nil
		state.pending_clear[cell_id] = false
		sync_block_status(state)
		state.cx:render()
		return
	end

	if ev.ev == "clear_output" then
		local cell_id = ev.cell_id :: string
		if ev.job_id ~= nil and state.cell_running_job[cell_id] ~= ev.job_id then
			return
		end
		local cell = Notebook.find_cell(state.doc, cell_id)
		if cell == nil or cell.cell_type ~= "code" then
			return
		end
		if ev.wait == true then
			state.pending_clear[cell_id] = true
		else
			state.pending_clear[cell_id] = false
			Notebook.clear_outputs(state.doc, cell_id)
		end
		state.cx:render()
		return
	end

	if ev.ev == "output" then
		local cell_id = ev.cell_id :: string
		if ev.job_id ~= nil and state.cell_running_job[cell_id] ~= ev.job_id then
			return
		end
		local cell = Notebook.find_cell(state.doc, cell_id)
		if cell == nil or cell.cell_type ~= "code" then
			return
		end
		local pending = state.pending_clear[cell_id] == true
		state.pending_clear[cell_id] = false
		(Notebook.append_output :: any)(state.doc, cell_id, ev.output, pending, JSON_CODEC)
		mark_local_mutation(state)
		state.cx:render()
		return
	end

	if ev.ev == "update_display" then
		local cell_id = ev.cell_id :: string
		if ev.job_id ~= nil and state.cell_running_job[cell_id] ~= ev.job_id then
			return
		end
		local cell = Notebook.find_cell(state.doc, cell_id)
		if cell == nil or cell.cell_type ~= "code" then
			return
		end
		Notebook.update_display(state.doc, cell_id, ev.display_id, ev.data, ev.metadata)
		mark_local_mutation(state)
		state.cx:render()
		return
	end

	if ev.ev == "job_done" then
		if state.submitting_done_jobs ~= nil and type(ev.job_id) == "string" then
			state.submitting_done_jobs[ev.job_id] = true
		end
		local cell_id = ev.cell_id :: string
		local remaining = if type(ev.job_id) == "string"
			then remove_pending_job(state, cell_id, ev.job_id)
			else 0
		local is_running_job = (ev.job_id ~= nil and state.cell_running_job[cell_id] == ev.job_id)
		local started: number? = nil
		if is_running_job then
			state.cell_running_job[cell_id] = nil
			started = state.cell_started_at[cell_id]
			state.cell_started_at[cell_id] = nil
			state.pending_clear[cell_id] = false
		end
		local cell = Notebook.find_cell(state.doc, cell_id)
		if cell == nil or cell.cell_type ~= "code" then
			clear_cell_exec_tracking(state, cell_id)
			if not has_active_run(state) and state.deferred_reload_hash ~= nil then
				state.deferred_reload_hash = nil
				reload_from_disk(state, state.cx, false)
			end
			sync_block_status(state)
			state.cx:render()
			return
		end
		if ev.status == "aborted" then
			if not is_running_job and state.cell_running_job[cell_id] ~= nil then
				state.cell_run_state[cell_id] = "running"
			else
				state.cell_run_state[cell_id] = if remaining > 0 then "queued" else "idle"
			end
			if not has_active_run(state) and state.deferred_reload_hash ~= nil then
				state.deferred_reload_hash = nil
				reload_from_disk(state, state.cx, false)
			end
		else
			if is_running_job and started ~= nil then
				state.cell_duration_ms[cell_id] = math.max(0, tern.now() - started)
			end
			Notebook.finish_cell_run(state.doc, cell_id, ev.execution_count)
			if not is_running_job and state.cell_running_job[cell_id] ~= nil then
				state.cell_run_state[cell_id] = "running"
			elseif remaining > 0 then
				state.cell_run_state[cell_id] = "queued"
			else
				state.cell_run_state[cell_id] = if ev.status == "error" then "error" else "idle"
			end
			mark_local_mutation(state)
			if not has_active_run(state) then
				if state.deferred_reload_hash ~= nil then
					state.deferred_reload_hash = nil
				end
				reload_from_disk(state, state.cx, false)
			end
			save_notebook(state, false)
		end
		sync_block_status(state)
		state.cx:render()
		return
	end

	if ev.ev == "op_done" then
		if ev.op == "interrupt" and ev.code == "other_pane_busy" then
			state.cx:open(Ipc.encode_link("confirm_interrupt_shared", {
				pane = tostring(state.pane),
				session = state.session or "",
			}))
			return
		end
		if ev.ok == true then
			if ev.op == "restart" then
				state.cx:toast("success", "Kernel restarted", state.session)
			elseif ev.op == "interrupt" then
				state.cx:toast("info", "Interrupt sent", state.session)
			end
		else
			state.cx:toast("warning", "Colab " .. tostring(ev.op or "operation"), tostring(ev.detail or "Failed"))
		end
		state.cx:render()
	end
end

local function attach_session(state: BlockState, session_name: string?)
	if session_name == nil or session_name == "" then
		detach_current_session(state)
		state.cx:render()
		return
	end
	local safe = ColabCli.sanitize_session_name(session_name)
	if safe == nil then
		state.cx:toast("warning", "Invalid session name", tostring(session_name))
		return
	end
	if state.session == safe and state.sub ~= nil and state.sub.active then
		return
	end

	detach_current_session(state)
	state.attach_gen += 1
	local gen = state.attach_gen
	state.session = safe
	state.banner = nil
	state.kernel_state = "connecting"

	local function do_attach()
		if state.stopped or state.attach_gen ~= gen or state.session ~= safe then
			return
		end
		if state.sub ~= nil and state.sub.active and state.sub.session == safe then
			return
		end
		state.sub = executor:attach(state.pane, safe, {
			colab_bin = resolved_colab_bin,
			python_bin = resolved_python_bin,
			bridge_script = BRIDGE_SCRIPT,
			data_dir = tern.plugin.data,
			on_event = function(ev)
				handle_exec_event(state, ev)
			end,
		})
		local snap = executor:snapshot(state.sub)
		if snap ~= nil then
			state.kernel_state = snap.state
			state.exec_mode = snap.mode
			state.peers = snap.peers
			state.hardware = snap.hardware
			state.fallback_reason = snap.fallback_reason
		end
		sync_block_status(state)
		state.cx:render()
	end

	ensure_binaries(do_attach)
end

local function query_sessions_async(cb: (rows: { ColabCli.SessionRow }, problem_kind: string?, detail: string?) -> ())
	ensure_binaries(function()
		local bin = resolved_colab_bin
		if bin == nil or bin == "" then
			cb({}, "missing_cli", "google-colab-cli ('colab') not found. Install it with 'uv tool install google-colab-cli'.")
			return
		end
		local ok_run, run_err = pcall(function()
			tern.process.run(
				ColabCli.build_sessions_args(bin),
				{ stdin = "", env = ColabCli.utf8_env(), timeout_ms = 20000 },
				function(sess_res)
					local rows = ColabCli.parse_sessions(sess_res.stdout or "")
					if #rows > 0 then
						cb(rows, nil, nil)
						return
					end
					local err_kind, err_detail = ColabCli.diagnose_empty_sessions(sess_res, nil)
					if err_kind ~= nil then
						cb({}, err_kind, err_detail)
						return
					end
					-- Cross-check `colab usage` for google-colab-cli 0.8.0 silent auth failures.
					local ok_u = pcall(function()
						tern.process.run(
							ColabCli.build_usage_args(bin),
							{ stdin = "", env = ColabCli.utf8_env(), timeout_ms = 20000 },
							function(usage_res)
								local u_kind, u_detail = ColabCli.diagnose_empty_sessions(sess_res, usage_res)
								cb({}, u_kind, u_detail)
							end
						)
					end)
					if not ok_u then
						cb({}, nil, nil)
					end
				end
			)
		end)
		if not ok_run then
			cb({}, "cli_error", tostring(run_err))
		end
	end)
end

local function maybe_auto_pick_session(state: BlockState)
	if state.auto_pick_done or state.session ~= nil or state.stopped then
		return
	end
	state.auto_pick_done = true
	query_sessions_async(function(rows, problem_kind, detail)
		if state.stopped or state.session ~= nil then
			return
		end
		if problem_kind == "missing_cli" then
			state.banner = { kind = "warn", text = detail or "google-colab-cli not found." }
			state.cx:render()
			return
		end
		if problem_kind == "auth" then
			state.banner = {
				kind = "warn",
				text = "Sign in to Google Colab by running 'colab usage' in a terminal, then pick a session.",
				action = "pick_session",
				action_label = "Pick Session",
			}
			state.cx:render()
			return
		end
		local active: { ColabCli.SessionRow } = {}
		for _, row in ipairs(rows) do
			if not row.orphaned then
				table.insert(active, row)
			end
		end
		if #active == 1 then
			state.hardware = active[1].hardware
			attach_session(state, active[1].name)
		end
	end)
end

local function submit_cell_job(state: BlockState, cell: Notebook.Cell)
	if state.sub == nil or not state.sub.active then
		return
	end
	if state.cell_running_job[cell.id] == nil then
		state.cell_run_state[cell.id] = "queued"
	end
	local done_now: { [string]: boolean } = {}
	state.submitting_done_jobs = done_now
	local job_id = executor:submit_run(state.sub, {
		cell_id = cell.id,
		code = cell.source,
	})
	state.submitting_done_jobs = nil
	if not done_now[job_id] then
		track_pending_job(state, cell.id, job_id)
	end
end

local function run_code_cell(state: BlockState, cx: BlockCx, cell_id: string)
	local cell = Notebook.find_cell(state.doc, cell_id)
	if cell == nil or cell.cell_type ~= "code" then
		return
	end
	if state.session == nil or state.sub == nil or not state.sub.active then
		cx:toast("info", "No Colab session", "Pick or create a Colab session to run cells.")
		cx:open(Ipc.encode_link("pick_session", { pane = tostring(state.pane) }))
		return
	end
	if state.dirty then
		save_notebook(state, false)
	end
	submit_cell_job(state, cell)
end

local function run_code_cells_list(state: BlockState, cx: BlockCx, ids: { string }, empty_msg: string)
	if state.session == nil or state.sub == nil or not state.sub.active then
		cx:toast("info", "No Colab session", "Pick or create a Colab session to run cells.")
		cx:open(Ipc.encode_link("pick_session", { pane = tostring(state.pane) }))
		return
	end
	if #ids == 0 then
		cx:toast("info", "Nothing to run", empty_msg)
		return
	end
	if state.dirty then
		save_notebook(state, false)
	end
	for _, cid in ipairs(ids) do
		local cell = Notebook.find_cell(state.doc, cid)
		if cell ~= nil and cell.cell_type == "code" then
			submit_cell_job(state, cell)
		end
	end
end

local function run_all_cells(state: BlockState, cx: BlockCx)
	run_code_cells_list(state, cx, Notebook.code_cell_ids(state.doc), "Add a code cell to run.")
end

local function run_cells_above(state: BlockState, cx: BlockCx, target_id: string?)
	if target_id == nil then
		cx:toast("info", "Nothing to run", "Select a cell first.")
		return
	end
	local _, idx = Notebook.find_cell(state.doc, target_id)
	if idx == nil then
		return
	end
	local ids: { string } = {}
	for i = 1, idx - 1 do
		local c = state.doc.cells[i]
		if c.cell_type == "code" then
			table.insert(ids, c.id)
		end
	end
	run_code_cells_list(state, cx, ids, "No code cells above the selected cell.")
end

local function run_cells_below(state: BlockState, cx: BlockCx, target_id: string?)
	if target_id == nil then
		cx:toast("info", "Nothing to run", "Select a cell first.")
		return
	end
	local _, idx = Notebook.find_cell(state.doc, target_id)
	if idx == nil then
		return
	end
	local ids: { string } = {}
	for i = idx, #state.doc.cells do
		local c = state.doc.cells[i]
		if c.cell_type == "code" then
			table.insert(ids, c.id)
		end
	end
	run_code_cells_list(state, cx, ids, "No code cells at or below the selected cell.")
end

local function clear_cell_output_state(state: BlockState, cell_id: string)
	local cell = Notebook.find_cell(state.doc, cell_id)
	if cell == nil or cell.cell_type ~= "code" then
		return
	end
	local rs = state.cell_run_state[cell_id]
	if rs == "running" or rs == "queued" then
		return
	end
	Notebook.clear_outputs(state.doc, cell_id)
	cell.execution_count = nil
	state.cell_run_state[cell_id] = "idle"
	state.cell_duration_ms[cell_id] = nil
	state.collapsed_outputs[cell_id] = nil
	mark_local_mutation(state)
end

local function clear_all_outputs_state(state: BlockState)
	local changed = false
	for _, cell in ipairs(state.doc.cells) do
		if cell.cell_type == "code" then
			local rs = state.cell_run_state[cell.id]
			if rs ~= "running" and rs ~= "queued" then
				if #cell.outputs > 0 or cell.execution_count ~= nil then
					Notebook.clear_outputs(state.doc, cell.id)
					cell.execution_count = nil
					changed = true
				end
				state.cell_run_state[cell.id] = "idle"
				state.cell_duration_ms[cell.id] = nil
				state.collapsed_outputs[cell.id] = nil
			end
		end
	end
	if changed then
		mark_local_mutation(state)
	end
end

local function undo_agent_edit(state: BlockState, cx: BlockCx)
	if state.read_error then
		return
	end
	local prev = state.pre_agent_doc
	if prev == nil then
		return
	end
	local reverted = Notebook.clone_doc(prev, JSON_CODEC)
	if not save_notebook(state, false, false, reverted) then
		return
	end
	if state.focused_cell_id ~= nil then
		blur_editor(state, cx)
	end
	state.doc = reverted
	clear_agent_provenance(state)
	state.editors = {}
	state.collapsed_outputs = {}
	state.md_editing = {}
	state.last_deleted = nil
	if state.selected_cell_id == nil or Notebook.find_cell(state.doc, state.selected_cell_id) == nil then
		state.selected_cell_id = if #state.doc.cells > 0 then state.doc.cells[1].id else nil
	end
	for _, cell in ipairs(state.doc.cells) do
		local rs = state.cell_run_state[cell.id]
		if rs ~= "running" and rs ~= "queued" then
			if cell.cell_type == "code" and Notebook.has_error_output(cell.outputs) then
				state.cell_run_state[cell.id] = "error"
			elseif rs == "error" then
				state.cell_run_state[cell.id] = "idle"
			end
		end
	end
	cx:toast("info", "Reverted Agent edit", ColabCli.basename(state.path))
end

local function run_or_render_cell(state: BlockState, cx: BlockCx, cell_id: string, advance: boolean)
	local cell, idx = Notebook.find_cell(state.doc, cell_id)
	if cell == nil or idx == nil then
		return
	end
	if cell.cell_type == "code" then
		run_code_cell(state, cx, cell.id)
	elseif cell.cell_type == "markdown" then
		state.md_editing[cell.id] = false
		if state.focused_cell_id == cell.id then
			blur_editor(state, cx)
		end
	end

	if advance then
		local next_cell = state.doc.cells[idx + 1]
		if next_cell ~= nil then
			state.selected_cell_id = next_cell.id
			if next_cell.cell_type == "markdown" and not state.md_editing[next_cell.id] then
				blur_editor(state, cx)
			elseif state.focused_cell_id ~= nil then
				focus_cell(state, cx, next_cell.id)
			end
		elseif cell.cell_type == "markdown" then
			blur_editor(state, cx)
		end
	end
end

local function delete_cell_with_undo(state: BlockState, cx: BlockCx, cell_id: string)
	if state.sub ~= nil and state.sub.active then
		executor:cancel_cell(state.sub, cell_id)
	end
	local deleted, idx = Notebook.delete_cell(state.doc, cell_id)
	if deleted == nil or idx == nil then
		return
	end
	state.last_deleted = { cell = deleted, index = idx }
	clear_cell_exec_tracking(state, cell_id)
	mark_local_mutation(state)
	if state.focused_cell_id == cell_id then
		blur_editor(state, cx)
	end
	local next_cell = state.doc.cells[idx] or state.doc.cells[idx - 1]
	state.selected_cell_id = if next_cell ~= nil then next_cell.id else nil
	state.banner = {
		kind = "info",
		text = "Cell deleted.",
		action = "undo_delete",
		action_label = "Undo",
	}
end

local function undo_delete_cell(state: BlockState)
	local deleted = state.last_deleted
	if deleted == nil then
		return
	end
	state.last_deleted = nil
	Notebook.restore_cell(state.doc, deleted.cell, deleted.index)
	state.selected_cell_id = deleted.cell.id
	mark_local_mutation(state)
	if state.banner ~= nil and state.banner.action == "undo_delete" then
		state.banner = nil
	end
end

local function handle_editor_key(state: BlockState, cell: Notebook.Cell, key: Key, cx: BlockCx): boolean
	if key.ctrl or key.meta or key.alt then
		local primary = (key.ctrl or key.meta) and not key.alt
		if primary and ((key.shift and key.name == "z") or (not key.shift and key.name == "y")) then
			local ed = ensure_editor(state, cell)
			local ok, next_src = TextEdit.redo(cell.source, ed)
			if ok then
				Notebook.set_cell_source(state.doc, cell.id, next_src)
				state.agent_changes[cell.id] = nil
				mark_local_mutation(state)
				return true
			end
			return false
		end
		return false
	end
	if key.shift and not key.text and key.name ~= "enter" and key.name ~= "tab" then
		return false
	end

	local ed = ensure_editor(state, cell)
	local src = cell.source
	local total16 = TextEdit.utf16_len(src)
	local cur = math.clamp(ed.cursor, 0, total16)
	local anc = math.clamp(ed.anchor or cur, 0, total16)
	local sel_from = math.min(cur, anc)
	local sel_to = math.max(cur, anc)
	local has_sel = sel_from ~= sel_to

	local function apply_splice(from16: number, to16: number, insert: string)
		local applied, next_src = TextEdit.apply_edit(src, ed, {
			from = from16,
			to = to16,
			text = insert,
			len = total16,
		}, tern.now())
		if applied then
			Notebook.set_cell_source(state.doc, cell.id, next_src)
			state.agent_changes[cell.id] = nil
			mark_local_mutation(state)
		end
	end

	if key.name == "enter" then
		apply_splice(sel_from, sel_to, "\n")
		return true
	elseif key.name == "tab" then
		local indent = if cell.cell_type == "code" then "    " else "  "
		apply_splice(sel_from, sel_to, indent)
		return true
	elseif key.name == "backspace" then
		if has_sel then
			apply_splice(sel_from, sel_to, "")
			return true
		elseif cur > 0 then
			local prev = utf16_prev(src, cur)
			apply_splice(prev, cur, "")
			return true
		end
		return false
	elseif key.name == "delete" then
		if has_sel then
			apply_splice(sel_from, sel_to, "")
			return true
		elseif cur < total16 then
			local nxt = utf16_next(src, cur)
			apply_splice(cur, nxt, "")
			return true
		end
		return false
	elseif key.name == "left" then
		ed.cursor = if has_sel then sel_from else utf16_prev(src, cur)
		ed.anchor = ed.cursor
		return true
	elseif key.name == "right" then
		ed.cursor = if has_sel then sel_to else utf16_next(src, cur)
		ed.anchor = ed.cursor
		return true
	elseif key.name == "up" then
		ed.cursor = move_vertical_16(src, cur, -1)
		ed.anchor = ed.cursor
		return true
	elseif key.name == "down" then
		ed.cursor = move_vertical_16(src, cur, 1)
		ed.anchor = ed.cursor
		return true
	elseif key.name == "home" then
		local start16 = line_bounds_16(src, cur)
		ed.cursor = start16
		ed.anchor = start16
		return true
	elseif key.name == "end" then
		local _, end16 = line_bounds_16(src, cur)
		ed.cursor = end16
		ed.anchor = end16
		return true
	elseif type(key.text) == "string" and key.text ~= "" then
		local normalized = string.gsub(key.text, "\r\n", "\n")
		normalized = string.gsub(normalized, "\r", "\n")
		apply_splice(sel_from, sel_to, normalized)
		return true
	end

	return false
end

local function resolve_initial_path(cx: BlockCx, arg_path: string?, saved_path: string?): string
	local chosen = saved_path or arg_path
	if type(chosen) == "string" and chosen ~= "" then
		if ColabCli.is_absolute_path(chosen) then
			return chosen
		end
		if type(cx.cwd) == "string" and cx.cwd ~= "" then
			return ColabCli.join_path(cx.cwd, chosen)
		end
		return chosen
	end
	local base = if type(cx.cwd) == "string" and cx.cwd ~= "" then cx.cwd else tern.plugin.data
	return ColabCli.join_path(base, "untitled.ipynb")
end

local function load_notebook_file(path: string): (Notebook.NotebookDoc, boolean, View.BannerState?, string?)
	if not tern.fs.exists(path) then
		return Notebook.new_empty(JSON_CODEC), false, nil, nil
	end
	local read_ok, raw = pcall(tern.fs.read, path, MAX_NOTEBOOK_BYTES)
	if not read_ok or type(raw) ~= "string" then
		return Notebook.new_empty(JSON_CODEC), true, {
			kind = "error",
			text = "Could not read notebook: " .. tostring(raw),
		}, nil
	end
	local disk_hash = tern.sha256(raw)
	if string.match(raw, "^%s*$") ~= nil then
		return Notebook.new_empty(JSON_CODEC), false, nil, disk_hash
	end
	local dec_ok, decoded = pcall(tern.json.decode, raw)
	if not dec_ok then
		return Notebook.new_empty(JSON_CODEC), true, {
			kind = "error",
			text = "Invalid notebook JSON: " .. tostring(decoded),
		}, disk_hash
	end
	local doc, nb_err = Notebook.decode(decoded, JSON_CODEC)
	if doc == nil then
		return Notebook.new_empty(JSON_CODEC), true, {
			kind = "error",
			text = nb_err or "Invalid nbformat notebook.",
		}, disk_hash
	end
	return doc, false, nil, disk_hash
end

local notebook_block: BlockDef<BlockState> = {
	features = { "edit", "undo" },
	font = "sans",

	init = function(cx: BlockCx, args: { string }, saved: any): BlockState
		local saved_path = if type(saved) == "table" and type(saved.path) == "string" then saved.path else nil
		local saved_session = if type(saved) == "table" and type(saved.session) == "string" and saved.session ~= ""
			then saved.session
			else nil
		local saved_selected = if type(saved) == "table" and type(saved.selected_cell_id) == "string"
			then saved.selected_cell_id
			else nil

		local path = resolve_initial_path(cx, args[1], saved_path)
		local doc, read_error, load_banner, disk_hash = load_notebook_file(path)

		local selected_id: string? = nil
		if saved_selected ~= nil and Notebook.find_cell(doc, saved_selected) ~= nil then
			selected_id = saved_selected
		elseif #doc.cells > 0 then
			selected_id = doc.cells[1].id
		end

		local initial_run_state: { [string]: View.CellRunState } = {}
		for _, cell in ipairs(doc.cells) do
			if cell.cell_type == "code" and Notebook.has_error_output(cell.outputs) then
				initial_run_state[cell.id] = "error"
			end
		end

		local state: BlockState = {
			pane = cx.pane,
			cx = cx,
			path = path,
			doc = doc,
			base_doc = Notebook.clone_doc(doc, JSON_CODEC),
			pre_agent_doc = nil,
			agent_changes = {},
			agent_changed_list = {},
			disk_hash = disk_hash,
			disk_conflict_hash = nil,
			deferred_reload_hash = nil,
			watch_timer = nil,
			dirty = false,
			read_error = read_error,
			stopped = false,
			session = nil,
			sub = nil,
			attach_gen = 0,
			kernel_state = "disconnected",
			exec_mode = "bridge",
			peers = 0,
			hardware = nil,
			fallback_reason = nil,
			selected_cell_id = selected_id,
			focused_cell_id = nil,
			editors = {},
			cell_run_state = initial_run_state,
			cell_pending_jobs = {},
			cell_running_job = {},
			submitting_done_jobs = nil,
			md_editing = {},
			pending_clear = {},
			collapsed_outputs = {},
			cell_started_at = {},
			cell_duration_ms = {},
			copilot = CopilotLink.build_status(nil, 0),
			blob_cache = {},
			banner = load_banner,
			last_deleted = nil,
			auto_pick_done = false,
			colab_bin = resolved_colab_bin,
		}

		panes_by_id[cx.pane] = state
		ensure_binaries(nil)
		schedule_disk_watch(state)

		if saved_session ~= nil then
			attach_session(state, saved_session)
		else
			maybe_auto_pick_session(state)
		end

		return state
	end,

	title = function(state: BlockState): string?
		local name = ColabCli.basename(state.path)
		if name == "" then
			name = "Notebook"
		end
		if state.dirty then
			return "● " .. name
		end
		return name
	end,

	view = function(state: BlockState, cx: BlockCx): BlockView
		state.cx = cx
		return View.render(state :: any, cx)
	end,

	key = function(state: BlockState, key: Key, cx: BlockCx): boolean?
		state.cx = cx
		local primary = (key.ctrl or key.meta) and not key.alt
		local no_mod = not key.ctrl and not key.meta and not key.alt

		if primary and not key.shift and key.name == "s" then
			save_notebook(state, true, true)
			return true
		end

		if no_mod and key.shift and key.name == "enter" then
			local target_id = state.focused_cell_id or state.selected_cell_id
			if target_id ~= nil then
				run_or_render_cell(state, cx, target_id, true)
				return true
			end
			return false
		end

		if primary and not key.shift and key.name == "enter" then
			local target_id = state.focused_cell_id or state.selected_cell_id
			if target_id ~= nil then
				run_or_render_cell(state, cx, target_id, false)
				return true
			end
			return false
		end

		if no_mod and not key.shift and key.name == "escape" then
			if state.focused_cell_id ~= nil then
				blur_editor(state, cx)
				return true
			end
			if state.banner ~= nil then
				state.banner = nil
				return true
			end
			return false
		end

		if state.focused_cell_id ~= nil then
			local cell = Notebook.find_cell(state.doc, state.focused_cell_id)
			if cell == nil then
				blur_editor(state, cx)
				return true
			end
			return handle_editor_key(state, cell, key, cx)
		end

		if not no_mod or key.shift then
			return false
		end

		local cells = state.doc.cells
		local sel_cell: Notebook.Cell?, sel_idx: number? = nil, nil
		if state.selected_cell_id ~= nil then
			sel_cell, sel_idx = Notebook.find_cell(state.doc, state.selected_cell_id)
		end

		if key.name == "j" or key.name == "down" then
			if #cells == 0 then
				return false
			end
			local next_idx = if sel_idx ~= nil then math.min(sel_idx + 1, #cells) else 1
			state.selected_cell_id = cells[next_idx].id
			return true
		elseif key.name == "k" or key.name == "up" then
			if #cells == 0 then
				return false
			end
			local prev_idx = if sel_idx ~= nil then math.max(sel_idx - 1, 1) else 1
			state.selected_cell_id = cells[prev_idx].id
			return true
		elseif key.name == "enter" then
			if sel_cell ~= nil then
				focus_cell(state, cx, sel_cell.id)
				return true
			end
			return false
		elseif key.name == "a" then
			local created = Notebook.insert_cell(state.doc, state.selected_cell_id, "code", true)
			mark_local_mutation(state)
			focus_cell(state, cx, created.id)
			return true
		elseif key.name == "b" then
			local created = Notebook.insert_cell(state.doc, state.selected_cell_id, "code", false)
			mark_local_mutation(state)
			focus_cell(state, cx, created.id)
			return true
		elseif key.name == "m" then
			if sel_cell ~= nil and Notebook.set_cell_type(state.doc, sel_cell.id, "markdown") then
				if state.sub ~= nil and state.sub.active then
					executor:cancel_cell(state.sub, sel_cell.id)
				end
				clear_cell_exec_tracking(state, sel_cell.id)
				state.md_editing[sel_cell.id] = false
				mark_local_mutation(state)
				return true
			end
			return false
		elseif key.name == "y" then
			if sel_cell ~= nil and Notebook.set_cell_type(state.doc, sel_cell.id, "code") then
				state.md_editing[sel_cell.id] = nil
				mark_local_mutation(state)
				return true
			end
			return false
		elseif key.name == "x" then
			if sel_cell ~= nil then
				delete_cell_with_undo(state, cx, sel_cell.id)
				return true
			end
			return false
		elseif key.name == "u" then
			if state.last_deleted ~= nil then
				undo_delete_cell(state)
				return true
			end
			return false
		end

		return false
	end,

	event = function(state: BlockState, ev: UiEvent, cx: BlockCx)
		state.cx = cx

		if ev.ev == "focus" then
			local cid = View.parse_editor_node_id(ev.id, state.doc.cells)
			state.focused_cell_id = cid
			if cid ~= nil then
				state.selected_cell_id = cid
				local cell = Notebook.find_cell(state.doc, cid)
				if cell ~= nil then
					ensure_editor(state, cell)
				end
				cx:frame({ { "focus", ev.id } })
			else
				cx:frame({ { "focus", tern.json.null } })
			end
			return
		end

		if ev.ev == "edit" then
			local cid = View.parse_editor_node_id(ev.id, state.doc.cells) or state.focused_cell_id
			if cid == nil then
				return
			end
			local cell = Notebook.find_cell(state.doc, cid)
			if cell == nil then
				return
			end
			local ed = ensure_editor(state, cell)
			local from16 = tonumber(ev.from) or 0
			local to16 = tonumber(ev.to) or from16
			local len16 = tonumber(ev.len)
			if len16 == nil then
				return
			end
			local insert = tostring(ev.text or "")
			local cursor16 = if ev.cursor ~= nil then tonumber(ev.cursor) else nil
			local applied, next_src = TextEdit.apply_edit(cell.source, ed, {
				from = from16,
				to = to16,
				text = insert,
				cursor = cursor16,
				len = len16,
			}, tern.now())
			if applied and next_src ~= cell.source then
				Notebook.set_cell_source(state.doc, cell.id, next_src)
				state.agent_changes[cell.id] = nil
				mark_local_mutation(state)
			end
			return
		end

		if ev.ev == "undo" then
			local cid = View.parse_editor_node_id(ev.id, state.doc.cells) or state.focused_cell_id
			if cid == nil then
				return
			end
			local cell = Notebook.find_cell(state.doc, cid)
			if cell == nil then
				return
			end
			local ed = ensure_editor(state, cell)
			local applied, prev_src = TextEdit.undo(cell.source, ed)
			if applied then
				Notebook.set_cell_source(state.doc, cell.id, prev_src)
				state.agent_changes[cell.id] = nil
				mark_local_mutation(state)
			end
			return
		end

		local ipc_action, ipc_payload = Ipc.parse_event(ev, tern.json.decode)
		if ipc_action ~= nil then
			local payload = (ipc_payload or {}) :: { [string]: any }
			if ipc_action == "set_session" then
				local target = if type(payload.session) == "string" and payload.session ~= ""
					then payload.session
					else nil
				attach_session(state, target)
			elseif ipc_action == "run_all" then
				run_all_cells(state, cx)
			elseif ipc_action == "run_above" then
				run_cells_above(state, cx, state.focused_cell_id or state.selected_cell_id)
			elseif ipc_action == "run_below" then
				run_cells_below(state, cx, state.focused_cell_id or state.selected_cell_id)
			elseif ipc_action == "run_selected" then
				local target = state.focused_cell_id or state.selected_cell_id
				if target ~= nil then
					run_or_render_cell(state, cx, target, false)
				end
			elseif ipc_action == "copilot_status" then
				local st_val = payload.state
				local norm_state: CopilotLink.CopilotAgentState = if st_val == "idle"
						or st_val == "working"
						or st_val == "waiting_input"
					then st_val
					else (if payload.alive == true then "idle" else "disconnected")
				local next_copilot: CopilotLink.CopilotStatus = {
					alive = payload.alive == true,
					pane = if type(payload.pane) == "number" then payload.pane else nil,
					agent_name = if type(payload.agent_name) == "string" and payload.agent_name ~= ""
						then payload.agent_name
						else nil,
					title = if type(payload.title) == "string" and payload.title ~= "" then payload.title else nil,
					state = norm_state,
					queued = if type(payload.queued) == "number" and payload.queued > 0
						then math.floor(payload.queued)
						else 0,
				}
				local prev = state.copilot
				if
					prev.alive ~= next_copilot.alive
					or prev.pane ~= next_copilot.pane
					or prev.agent_name ~= next_copilot.agent_name
					or prev.title ~= next_copilot.title
					or prev.state ~= next_copilot.state
					or prev.queued ~= next_copilot.queued
				then
					state.copilot = next_copilot
					cx:render()
				end
			elseif ipc_action == "restart_kernel" then
				if state.sub ~= nil and state.sub.active then
					executor:restart(state.sub)
				else
					cx:toast("info", "No Colab session", "Attach to a session first.")
				end
			elseif ipc_action == "interrupt" then
				if state.sub ~= nil and state.sub.active then
					executor:interrupt(state.sub, payload.force == true)
				else
					cx:toast("info", "No Colab session", "Attach to a session first.")
				end
			elseif ipc_action == "save" then
				save_notebook(state, true, true)
			elseif ipc_action == "reload_disk" then
				reload_from_disk(state, cx, true)
			elseif ipc_action == "retry_bridge" then
				if state.sub ~= nil and state.sub.active then
					state.banner = nil
					executor:retry_bridge(state.sub)
				elseif state.session ~= nil then
					attach_session(state, state.session)
				end
			elseif ipc_action == "session_stopped" then
				if type(payload.session) == "string" and (state.session == payload.session or state.session == nil) then
					if state.session == payload.session then
						detach_current_session(state)
					end
					if state.session == nil then
						state.banner = {
							kind = "info",
							text = "Colab session '" .. payload.session .. "' was stopped.",
							action = "pick_session",
							action_label = "Pick Session",
						}
					end
				end
			elseif ipc_action == "sessions_changed" then
				if state.session == nil then
					state.auto_pick_done = false
					maybe_auto_pick_session(state)
				end
			end
			return
		end

		if ev.ev ~= "action" then
			return
		end

		local act = tostring(ev.act or "")
		local val = if ev.value ~= nil then tostring(ev.value) else nil
		if val == nil then
			local eq = string.find(act, "=", 1, true)
			if eq ~= nil then
				val = string.sub(act, eq + 1)
				act = string.sub(act, 1, eq - 1)
			end
		end

		if act == "pick_session" then
			cx:open(Ipc.encode_link("pick_session", {
				pane = tostring(state.pane),
				current = state.session,
			}))
		elseif act == "retry_bridge" then
			if state.sub ~= nil and state.sub.active then
				state.banner = nil
				executor:retry_bridge(state.sub)
			elseif state.session ~= nil then
				attach_session(state, state.session)
			end
		elseif act == "run_all" then
			run_all_cells(state, cx)
		elseif act == "run_above" then
			run_cells_above(state, cx, val or state.selected_cell_id)
		elseif act == "run_below" then
			run_cells_below(state, cx, val or state.selected_cell_id)
		elseif act == "interrupt" then
			if state.sub ~= nil and state.sub.active then
				executor:interrupt(state.sub, false)
			end
		elseif act == "restart" then
			if state.sub ~= nil and state.sub.active then
				executor:restart(state.sub)
			end
		elseif act == "save" then
			save_notebook(state, true, true)
		elseif act == "reload_from_disk" then
			reload_from_disk(state, cx, true)
		elseif act == "clear_cell_output" and val ~= nil then
			clear_cell_output_state(state, val)
		elseif act == "clear_all_outputs" then
			clear_all_outputs_state(state)
		elseif act == "toggle_collapse_output" and val ~= nil then
			state.collapsed_outputs[val] = not (state.collapsed_outputs[val] == true)
		elseif act == "ask_agent" then
			cx:open(Ipc.encode_link("ask_agent", {
				pane = tostring(state.pane),
				intent = "ask",
			}))
		elseif act == "pick_agent" then
			cx:open(Ipc.encode_link("pick_agent", {
				pane = tostring(state.pane),
			}))
		elseif act == "focus_agent" then
			cx:open(Ipc.encode_link("focus_agent", {
				pane = tostring(state.pane),
			}))
		elseif act == "interrupt_agent" then
			cx:open(Ipc.encode_link("interrupt_agent", {
				pane = tostring(state.pane),
			}))
		elseif act == "clear_agent_queue" then
			cx:open(Ipc.encode_link("clear_agent_queue", {
				pane = tostring(state.pane),
			}))
		elseif act == "send_summary" then
			cx:open(Ipc.encode_link("ask_agent", {
				pane = tostring(state.pane),
				intent = "general",
				direct = "1",
			}))
		elseif act == "new_agent_split" then
			cx:open(Ipc.encode_link("ask_agent", {
				pane = tostring(state.pane),
				intent = "ask",
				new_split = "1",
			}))
		elseif act == "pick_acp_preset" then
			cx:open(Ipc.encode_link("pick_acp_preset", {
				pane = tostring(state.pane),
			}))
		elseif act == "ask_cell" and val ~= nil then
			state.selected_cell_id = val
			cx:open(Ipc.encode_link("ask_agent", {
				pane = tostring(state.pane),
				cell = val,
				intent = "ask",
			}))
		elseif act == "fix_cell" and val ~= nil then
			state.selected_cell_id = val
			cx:open(Ipc.encode_link("ask_agent", {
				pane = tostring(state.pane),
				cell = val,
				intent = "fix_error",
				direct = "1",
			}))
		elseif act == "analyze_cell" and val ~= nil then
			state.selected_cell_id = val
			cx:open(Ipc.encode_link("ask_agent", {
				pane = tostring(state.pane),
				cell = val,
				intent = "analyze_output",
				direct = "1",
			}))
		elseif act == "copy_mcp_config" then
			cx:open(Ipc.encode_link("copy_mcp_config", {
				pane = tostring(state.pane),
			}))
		elseif act == "jump_agent_change" then
			for _, entry in ipairs(state.agent_changed_list) do
				if entry.kind ~= "deleted" and Notebook.find_cell(state.doc, entry.id) ~= nil then
					if state.focused_cell_id ~= nil and state.focused_cell_id ~= entry.id then
						blur_editor(state, cx)
					end
					state.selected_cell_id = entry.id
					break
				end
			end
		elseif act == "run_agent_changed" then
			local ids: { string } = {}
			for _, entry in ipairs(state.agent_changed_list) do
				if entry.kind == "edited" or entry.kind == "added" then
					local cell = Notebook.find_cell(state.doc, entry.id)
					if cell ~= nil and cell.cell_type == "code" then
						table.insert(ids, cell.id)
					end
				end
			end
			run_code_cells_list(state, cx, ids, "No changed code cells to run.")
		elseif act == "undo_agent_edit" then
			undo_agent_edit(state, cx)
		elseif act == "dismiss_agent_changes" then
			clear_agent_provenance(state)
		elseif act == "add_code" then
			local created = Notebook.insert_cell(state.doc, nil, "code", false)
			mark_local_mutation(state)
			focus_cell(state, cx, created.id)
		elseif act == "add_md" then
			local created = Notebook.insert_cell(state.doc, nil, "markdown", false)
			mark_local_mutation(state)
			focus_cell(state, cx, created.id)
		elseif act == "dismiss_banner" then
			state.banner = nil
		elseif act == "undo_delete" then
			undo_delete_cell(state)
		elseif act == "select_cell" and val ~= nil then
			if state.focused_cell_id ~= nil and state.focused_cell_id ~= val then
				blur_editor(state, cx)
			end
			state.selected_cell_id = val
		elseif act == "run_cell" and val ~= nil then
			state.selected_cell_id = val
			run_code_cell(state, cx, val)
		elseif act == "cancel_cell" and val ~= nil then
			if state.sub ~= nil and state.sub.active then
				executor:cancel_cell(state.sub, val)
			end
		elseif act == "edit_md" and val ~= nil then
			focus_cell(state, cx, val)
		elseif act == "preview_md" and val ~= nil then
			state.md_editing[val] = false
			if state.focused_cell_id == val then
				blur_editor(state, cx)
			end
		elseif act == "move_up" and val ~= nil then
			if Notebook.move_cell(state.doc, val, -1) then
				state.selected_cell_id = val
				mark_local_mutation(state)
			end
		elseif act == "move_down" and val ~= nil then
			if Notebook.move_cell(state.doc, val, 1) then
				state.selected_cell_id = val
				mark_local_mutation(state)
			end
		elseif act == "toggle_type" and val ~= nil then
			local cell = Notebook.find_cell(state.doc, val)
			if cell ~= nil then
				local next_type: Notebook.CellType = if cell.cell_type == "markdown" then "code" else "markdown"
				if Notebook.set_cell_type(state.doc, val, next_type) then
					if next_type ~= "code" then
						if state.sub ~= nil and state.sub.active then
							executor:cancel_cell(state.sub, val)
						end
						clear_cell_exec_tracking(state, val)
					end
					state.md_editing[val] = if next_type == "markdown" then false else nil
					if next_type == "markdown" and state.focused_cell_id == val then
						blur_editor(state, cx)
					end
					mark_local_mutation(state)
				end
			end
		elseif act == "add_below" and val ~= nil then
			local created = Notebook.insert_cell(state.doc, val, "code", false)
			mark_local_mutation(state)
			focus_cell(state, cx, created.id)
		elseif act == "delete_cell" and val ~= nil then
			delete_cell_with_undo(state, cx, val)
		end
	end,

	save = function(state: BlockState)
		return {
			path = state.path,
			session = state.session,
			selected_cell_id = state.selected_cell_id,
		}
	end,

	unmount = function(state: BlockState, _cx: BlockCx)
		state.stopped = true
		cancel_disk_watch(state)
		if state.dirty and not state.read_error then
			save_notebook(state, false)
		end
		if state.sub ~= nil then
			executor:detach(state.sub)
			state.sub = nil
		end
		panes_by_id[state.pane] = nil
	end,
}

tern.block.define("notebook", notebook_block)

tern.on("unload", function()
	for _, st in pairs(panes_by_id) do
		st.stopped = true
		cancel_disk_watch(st)
	end
	executor:shutdown_all()
end)

tern.on("message", function(ev: HostMessage, _cx: EffectCx)
	local req = ev.data
	if type(req) ~= "table" or type(req.op) ~= "string" then
		return nil
	end

	local op = req.op :: string

	if op == "list_sessions" then
		query_sessions_async(function(rows, problem_kind, detail)
			ev:reply({
				ok = problem_kind == nil,
				sessions = tern.json.array(rows),
				problem_kind = problem_kind,
				detail = detail,
			})
		end)
		return nil
	end

	if op == "create_session" then
		local safe = ColabCli.sanitize_session_name(if type(req.name) == "string" then req.name else nil)
		if safe == nil then
			ev:reply({ ok = false, detail = "Invalid session name." })
			return nil
		end
		ensure_binaries(function()
			local bin = resolved_colab_bin
			if bin == nil or bin == "" then
				ev:reply({ ok = false, detail = "google-colab-cli ('colab') not found." })
				return
			end
			local argv, arg_err = ColabCli.build_new_args(bin, safe, {
				gpu = if type(req.gpu) == "string" and req.gpu ~= "" then req.gpu else nil,
				tpu = if type(req.tpu) == "string" and req.tpu ~= "" then req.tpu else nil,
				high_mem = req.high_mem == true,
			})
			if argv == nil then
				ev:reply({ ok = false, detail = arg_err or "Invalid arguments." })
				return
			end
			local ok_run, run_err = pcall(function()
				tern.process.run(
					argv,
					{ stdin = "", env = ColabCli.utf8_env(), timeout_ms = 120000 },
					function(res)
						if res.status == 0 and not res.timed_out then
							ev:reply({ ok = true, session = safe })
						else
							local _, detail = ColabCli.classify_error(
								res.status or 1,
								res.stderr or "",
								res.stdout or "",
								res.timed_out
							)
							ev:reply({ ok = false, detail = detail })
						end
					end
				)
			end)
			if not ok_run then
				ev:reply({ ok = false, detail = tostring(run_err) })
			end
		end)
		return nil
	end

	if op == "stop_session" then
		local safe = ColabCli.sanitize_session_name(if type(req.name) == "string" then req.name else nil)
		if safe == nil then
			ev:reply({ ok = false, detail = "Invalid session name." })
			return nil
		end

		ensure_binaries(function()
			local bin = resolved_colab_bin
			if bin == nil or bin == "" then
				ev:reply({ ok = false, detail = "google-colab-cli ('colab') not found." })
				return
			end
			local argv, arg_err = ColabCli.build_stop_args(bin, safe)
			if argv == nil then
				ev:reply({ ok = false, detail = arg_err or "Invalid arguments." })
				return
			end

			local attached_panes: { BlockState } = {}
			for _, st in pairs(panes_by_id) do
				if not st.stopped and st.session == safe then
					table.insert(attached_panes, st)
					st.banner = {
						kind = "info",
						text = "Stopping Colab session '" .. safe .. "'…",
					}
					st.cx:render()
				end
			end

			local ok_run, run_err = pcall(function()
				tern.process.run(
					argv,
					{ stdin = "", env = ColabCli.utf8_env(), timeout_ms = 60000 },
					function(res)
						if res.status == 0 and not res.timed_out then
							executor:detach_session(safe)
							for _, st in ipairs(attached_panes) do
								if not st.stopped and (st.session == safe or st.session == nil) then
									st.attach_gen += 1
									st.sub = nil
									st.session = nil
									st.kernel_state = "disconnected"
									st.peers = 0
									st.hardware = nil
									st.fallback_reason = nil
									st.cell_pending_jobs = {}
									st.cell_running_job = {}
									st.cell_started_at = {}
									for cell_id, cst in pairs(st.cell_run_state) do
										if cst == "queued" or cst == "running" then
											st.cell_run_state[cell_id] = "idle"
										end
									end
									st.banner = {
										kind = "info",
										text = "Colab session '" .. safe .. "' was stopped.",
										action = "pick_session",
										action_label = "Pick Session",
									}
									sync_block_status(st)
									st.cx:render()
								end
							end
							ev:reply({ ok = true, session = safe })
						else
							local _, detail = ColabCli.classify_error(
								res.status or 1,
								res.stderr or "",
								res.stdout or "",
								res.timed_out
							)
							for _, st in ipairs(attached_panes) do
								if not st.stopped and st.session == safe then
									st.banner = {
										kind = "error",
										text = "Could not stop Colab session '" .. safe .. "': " .. detail,
									}
									st.cx:render()
								end
							end
							ev:reply({ ok = false, detail = detail })
						end
					end
				)
			end)
			if not ok_run then
				local detail = tostring(run_err)
				for _, st in ipairs(attached_panes) do
					if not st.stopped and st.session == safe then
						st.banner = {
							kind = "error",
							text = "Could not stop Colab session '" .. safe .. "': " .. detail,
						}
						st.cx:render()
					end
				end
				ev:reply({ ok = false, detail = detail })
			end
		end)
		return nil
	end

	if op == "prepare_agent_context" then
		local pane_id = tonumber(req.pane)
		local st = if pane_id ~= nil then panes_by_id[pane_id] else nil
		if st == nil or st.stopped then
			ev:reply({ ok = false, detail = "Notebook pane not found." })
			return nil
		end
		local target_cell_id: string? = nil
		if req.cell_id == "__selected__" then
			target_cell_id = st.focused_cell_id or st.selected_cell_id
		elseif type(req.cell_id) == "string" and req.cell_id ~= "" then
			target_cell_id = req.cell_id :: string
		end
		local target_cell_index: number? = nil
		if target_cell_id ~= nil then
			local found_cell, found_idx = Notebook.find_cell(st.doc, target_cell_id)
			if found_cell == nil then
				target_cell_id = nil
			else
				target_cell_index = found_idx
			end
		end
		if st.dirty and not st.read_error then
			save_notebook(st, false)
		end
		local imgs = export_agent_images(st, target_cell_id)

		local intent: AgentPrompt.PromptIntent? = nil
		if
			req.intent == "general"
			or req.intent == "fix_error"
			or req.intent == "analyze_output"
			or req.intent == "custom"
		then
			intent = req.intent :: AgentPrompt.PromptIntent
		end
		local instruction = if type(req.instruction) == "string" and req.instruction ~= ""
			then (req.instruction :: string)
			else nil

		local function reply_context()
			if st.stopped then
				ev:reply({ ok = false, detail = "Notebook pane closed." })
				return
			end
			local prompt = AgentPrompt.build_prompt({
				notebook_path = st.path,
				session = st.session,
				doc = st.doc,
				cell_id = target_cell_id,
				exported_images = imgs,
				python_bin = resolved_python_bin,
				agent_script = AGENT_SCRIPT,
				intent = intent,
				instruction = instruction,
			})
			local mcp_cmd = AgentPrompt.build_mcp_cli_command(resolved_python_bin, AGENT_SCRIPT)
			ev:reply({
				ok = true,
				notebook = st.path,
				cwd = ColabCli.dirname(st.path),
				session = st.session,
				cell_index = target_cell_index,
				prompt = prompt,
				mcp_command = mcp_cmd,
				image_count = #imgs,
			})
		end

		if resolved_python_bin ~= nil or bins_resolved then
			reply_context()
		else
			ensure_binaries(reply_context)
		end
		return nil
	end

	if op == "get_mcp_command" then
		local function reply_cmd()
			ev:reply({
				ok = true,
				command = AgentPrompt.build_mcp_cli_command(resolved_python_bin, AGENT_SCRIPT),
			})
		end
		if resolved_python_bin ~= nil or bins_resolved then
			reply_cmd()
		else
			ensure_binaries(reply_cmd)
		end
		return nil
	end

	if op == "usage" then
		ensure_binaries(function()
			local bin = resolved_colab_bin
			if bin == nil or bin == "" then
				ev:reply({ ok = false, detail = "google-colab-cli ('colab') not found." })
				return
			end
			local ok_run, run_err = pcall(function()
				tern.process.run(
					ColabCli.build_usage_args(bin),
					{ stdin = "", env = ColabCli.utf8_env(), timeout_ms = 20000 },
					function(res)
						if res.status == 0 and not res.timed_out then
							local raw = ColabCli.strip_update_banner(res.stdout or "")
							ev:reply({
								ok = true,
								usage = ColabCli.parse_usage(raw),
								raw = raw,
							})
						else
							local _, detail = ColabCli.classify_error(
								res.status or 1,
								res.stderr or "",
								res.stdout or "",
								res.timed_out
							)
							ev:reply({ ok = false, detail = detail })
						end
					end
				)
			end)
			if not ok_run then
				ev:reply({ ok = false, detail = tostring(run_err) })
			end
		end)
		return nil
	end

	return nil
end)
