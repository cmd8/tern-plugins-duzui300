local ui = tern.ui
local DIR = tern.plugin.dir
local DATA_DIR = tern.plugin.data

local PAGE_SIZE = 60
local WIDE_COLS = 110
local ACTIVE_MTIME_MS = 10 * 60 * 1000
local RECENT_CACHE_MAX = 40
local SAFE_ID = "^[%w_][%w%-_%.]*$"

local AGENT_ORDER = { claude = 1, antigravity = 2, omp = 3, pi = 4, carly = 5 }
local AGENT_LABEL = {
	claude = "Claude",
	antigravity = "Agy",
	omp = "omp",
	pi = "Pi",
	carly = "Carly",
}
local RECENT_ORDER = { Today = 1, Yesterday = 2, ["This Week"] = 3, Older = 4 }

local active_children: { [number]: any } = {}

local function trim(s: string?): string
	return (s or ""):match("^%s*(.-)%s*$") or ""
end

local function normalize_path(p: string?): string
	if type(p) ~= "string" or p == "" then return "" end
	local s = trim(p)
	if s == "" then return "" end
	local drive, rest = s:match("^([a-zA-Z]):([\\/].*)$")
	if drive and rest then
		rest = rest:gsub("/", "\\")
		while #rest > 1 and rest:sub(-1) == "\\" do
			rest = rest:sub(1, -2)
		end
		return drive:upper() .. ":" .. rest
	end
	if tern.runtime.os == "windows" then
		s = s:gsub("/", "\\")
		while #s > 1 and s:sub(-1) == "\\" and s:sub(-2) ~= ":\\" do
			s = s:sub(1, -2)
		end
	else
		while #s > 1 and s:sub(-1) == "/" do
			s = s:sub(1, -2)
		end
	end
	return s
end

local function path_key(p: string?): string
	local norm = normalize_path(p)
	if tern.runtime.os == "windows" then
		return norm:lower()
	end
	return norm
end

local function cut_chars(t: string?, maxc: number): string
	local s = t or ""
	local ok, n = pcall(utf8.len, s)
	if not ok or not n or n <= maxc then return s end
	local off = utf8.offset(s, maxc + 1)
	if not off then return s end
	return s:sub(1, off - 1) .. "…"
end

local function utf16_len(s: string): number
	local units = 0
	for _, cp in utf8.codes(s) do
		units += (cp > 0xFFFF) and 2 or 1
	end
	return units
end

local function utf16_to_byte(s: string, u16: number): number
	if u16 <= 0 then return 1 end
	local units = 0
	for pos, cp in utf8.codes(s) do
		if units >= u16 then return pos end
		units += (cp > 0xFFFF) and 2 or 1
	end
	return #s + 1
end

local function splice16(s: string, from16: number, to16: number, repl: string): string
	local b1 = utf16_to_byte(s, math.max(0, from16))
	local b2 = utf16_to_byte(s, math.max(from16, to16))
	return s:sub(1, b1 - 1) .. repl .. s:sub(b2)
end

local function prev_char16(s: string, cur16: number): number
	if cur16 <= 0 then return 0 end
	local prev = 0
	local units = 0
	for _, cp in utf8.codes(s) do
		local w = (cp > 0xFFFF) and 2 or 1
		if units + w >= cur16 then
			return units
		end
		prev = units
		units += w
	end
	return prev
end

local function next_char16(s: string, cur16: number): number
	local units = 0
	for _, cp in utf8.codes(s) do
		local w = (cp > 0xFFFF) and 2 or 1
		if units >= cur16 then
			return units + w
		end
		units += w
	end
	return units
end

local function safe_id(id: any): string?
	if type(id) == "string" and id ~= "" and id ~= "." and id ~= ".." and id:match(SAFE_ID) then
		return id
	end
	return nil
end

local function agent_icon(a: string): string
	if a == "claude" then return "app-claude" end
	if a == "pi" then return "pi-mark" end
	if a == "omp" then return "app-omp" end
	if a == "antigravity" then return "provider-google" end
	if a == "carly" then return "sparkle" end
	return "puzzle"
end

local function key_of(s: any): string
	return (s.agent or "") .. ":" .. (s.id or "")
end

local function short_cwd(cwd: string?): string
	if not cwd or cwd == "" then return "" end
	return cwd:match("[^\\/]+$") or cwd
end

local function format_ago(ms: number?): string
	if not ms or ms <= 0 then return "" end
	local ok, text = pcall(tern.i18n.ago, math.floor(ms / 1000), { form = "compact" })
	if ok and type(text) == "string" then return text end
	return ""
end

local function short_title(s: string?): string
	local t = trim((s or ""):gsub("%s+", " "))
	if t == "" then return "(untitled)" end
	return cut_chars(t, 56)
end

local function encode_link(action: string, payload: any): string
	local b64 = tern.base64.encode(tern.json.encode(payload), { url = true })
	return "tern-agent-sessions://" .. action .. "?p=" .. b64
end

local function kv_table(key: string): { [string]: any }
	local ok, v = pcall(tern.kv.get, key)
	if ok and type(v) == "table" then return v end
	return {}
end

local function sync_kv_into_state(state: any)
	state.aliases_tags = kv_table("aliases_tags")
	state.hidden = kv_table("hidden")
	state.live_agents = kv_table("live_agents")
	local prefs = kv_table("prefs")
	state.prefs = {
		bypass_permissions = prefs.bypass_permissions == true,
	}
end

local function persist_prefs(state: any)
	local prefs = kv_table("prefs")
	prefs.bypass_permissions = state.prefs.bypass_permissions == true
	pcall(tern.kv.set, "prefs", prefs)
end

local function persist_hidden(state: any)
	pcall(tern.kv.set, "hidden", state.hidden)
end

local function persist_recent_cache(rows: { any })
	local top = {}
	local limit = math.min(#rows, RECENT_CACHE_MAX)
	for i = 1, limit do
		local s = rows[i]
		top[i] = {
			agent = s.agent,
			id = s.id,
			title = s.title or "",
			cwd = s.cwd or "",
			path = s.path or "",
			time = s.time or 0,
		}
	end
	pcall(tern.kv.set, "recent_sessions", tern.json.array(top))
	pcall(tern.kv.set, "recent_at", os.time())
end

local function tags_of(state: any, s: any): { alias: string, tags: { string } }
	local entry = state.aliases_tags[key_of(s)]
	if type(entry) == "table" then
		return {
			alias = type(entry.alias) == "string" and entry.alias or "",
			tags = type(entry.tags) == "table" and entry.tags or {},
		}
	end
	return { alias = "", tags = {} }
end

local function label_of(state: any, s: any): string
	local t = tags_of(state, s)
	if trim(t.alias) ~= "" then return trim(t.alias) end
	if trim(s.title) ~= "" then return trim(s.title) end
	return "(untitled)"
end

type AgentResumeCap = {
	tui_alt: boolean,
	resume_label: string,
	resume_tip: string,
	copy_label: string,
}

local AGENT_RESUME_CAP: { [string]: AgentResumeCap } = {
	claude = {
		tui_alt = true,
		resume_label = "Resume in ACP chat",
		resume_tip = "Resume in Tern ACP chat",
		copy_label = "Copy ACP command",
	},
	antigravity = {
		tui_alt = true,
		resume_label = "Resume in ACP chat",
		resume_tip = "Resume in Tern ACP chat",
		copy_label = "Copy ACP command",
	},
	omp = {
		tui_alt = true,
		resume_label = "Resume in Tern chat",
		resume_tip = "Resume in Tern native chat",
		copy_label = "Copy chat command",
	},
	pi = {
		tui_alt = false,
		resume_label = "Resume in new tab",
		resume_tip = "Resume in terminal",
		copy_label = "Copy command",
	},
}

local function resume_cap(s: any): AgentResumeCap?
	if not safe_id(s.id) then return nil end
	return AGENT_RESUME_CAP[s.agent]
end

local function is_resumable(s: any): boolean
	return resume_cap(s) ~= nil
end

local function program_to_agent(program: string?, command: string?): string?
	local p = ((program or "") .. " " .. (command or "")):lower()
	if p:find("claude", 1, true) then return "claude" end
	if p:find("antigravity", 1, true) or p:match("%f[%w]agy%f[%W]") then return "antigravity" end
	if p:match("%f[%w]omp%f[%W]") then return "omp" end
	if p:match("%f[%w]pi%f[%W]") then return "pi" end
	return nil
end

local function contains_id_token(hay: string, sid: string): boolean
	if #sid < 6 then return false end
	local start = 1
	while true do
		local i, j = hay:find(sid, start, true)
		if not i or not j then return false end
		local before_ok = (i == 1) or (hay:sub(i - 1, i - 1):match("[%w_%-]") == nil)
		local after_ok = (j == #hay) or (hay:sub(j + 1, j + 1):match("[%w_%-]") == nil)
		if before_ok and after_ok then
			return true
		end
		start = i + 1
	end
end

local function match_live_panes_by_id(rows: { any }, live_list: { any }): ({ [string]: any }, { [number]: boolean })
	local map: { [string]: any } = {}
	local claimed_pane: { [number]: boolean } = {}
	for _, s in ipairs(rows) do
		local sid = s.id or ""
		if #sid >= 6 then
			for _, live in ipairs(live_list) do
				local hay = (live.command or "") .. " " .. (live.title or "")
				if contains_id_token(hay, sid) then
					map[key_of(s)] = live
					claimed_pane[live.pane] = true
					break
				end
			end
		end
	end
	return map, claimed_pane
end

local function match_newest_session_per_agent_cwd(rows: { any }, live_list: { any }, map: { [string]: any }, claimed_pane: { [number]: boolean })
	local claimed_bucket: { [string]: boolean } = {}
	for _, s in ipairs(rows) do
		local k = key_of(s)
		local scwd = path_key(s.cwd)
		if not map[k] and scwd ~= "" then
			local bucket = s.agent .. "|" .. scwd
			if not claimed_bucket[bucket] then
				for _, live in ipairs(live_list) do
					if not claimed_pane[live.pane] then
						local la = program_to_agent(live.program, live.command)
						local lcwd = path_key(live.cwd)
						if la == s.agent and lcwd ~= "" and lcwd == scwd then
							map[k] = live
							claimed_pane[live.pane] = true
							claimed_bucket[bucket] = true
							break
						end
					end
				end
			end
		end
	end
end

local function compute_live_map(state: any): { [string]: any }
	local live_list = {}
	for _, info in pairs(state.live_agents or {}) do
		if type(info) == "table" and type(info.pane) == "number" then
			live_list[#live_list + 1] = info
		end
	end
	if #live_list == 0 then return {} end

	local map, claimed_pane = match_live_panes_by_id(state.rows, live_list)
	match_newest_session_per_agent_cwd(state.rows, live_list, map, claimed_pane)
	return map
end

local function recent_boundaries(): (number, number, number)
	local now = os.time()
	local ok, d = pcall(os.date, "*t", now)
	if ok and type(d) == "table" then
		local ok2, midnight = pcall(os.time, {
			year = d.year, month = d.month, day = d.day, hour = 0, min = 0, sec = 0,
		})
		if ok2 and type(midnight) == "number" then
			return midnight * 1000, (midnight - 86400) * 1000, (midnight - 6 * 86400) * 1000
		end
	end
	return (now - 86400) * 1000, (now - 2 * 86400) * 1000, (now - 7 * 86400) * 1000
end

local function recent_bucket(ms: number?, today_ms: number, yesterday_ms: number, week_ms: number): string
	local t = ms or 0
	if t >= today_ms then return "Today" end
	if t >= yesterday_ms then return "Yesterday" end
	if t >= week_ms then return "This Week" end
	return "Older"
end

local function matches_base(state: any, s: any): boolean
	if state.hidden[key_of(s)] and not state.show_hidden then return false end
	if state.this_folder and state.seed_cwd ~= "" then
		if path_key(s.cwd) ~= path_key(state.seed_cwd) then return false end
	end
	if state.folder_filter and state.folder_filter ~= "" then
		if path_key(s.cwd) ~= path_key(state.folder_filter) then return false end
	end
	local t = tags_of(state, s)
	if state.tag_filter and state.tag_filter ~= "" then
		local hit = false
		for _, tag in ipairs(t.tags) do
			if tag == state.tag_filter then hit = true; break end
		end
		if not hit then return false end
	end
	local q = trim(state.query)
	if q ~= "" then
		local hay = (t.alias .. " " .. (s.title or "") .. " " .. (s.cwd or "") .. " " .. (s.agent or "") .. " " .. table.concat(t.tags, " ")):lower()
		for word in q:lower():gmatch("%S+") do
			if not hay:find(word, 1, true) then return false end
		end
	end
	return true
end

local function group_of(state: any, s: any, today_ms: number, yesterday_ms: number, week_ms: number): string
	if state.group == "recent" then
		return recent_bucket(s.time, today_ms, yesterday_ms, week_ms)
	elseif state.group == "folder" then
		return (s.cwd and s.cwd ~= "") and s.cwd or "(no folder)"
	elseif state.group == "tag" then
		local t = tags_of(state, s).tags
		if #t > 0 then return t[1] end
		return "(untagged)"
	end
	return s.agent or "unknown"
end

local function group_label(state: any, g: string): string
	if state.group == "agent" then return AGENT_LABEL[g] or g end
	if g == "(no folder)" or g == "(untagged)" then return g end
	if g:find("[\\/]") then
		local sep = tern.runtime.os == "windows" and "\\" or "/"
		local parts = {}
		for seg in g:gmatch("[^\\/]+") do parts[#parts + 1] = seg end
		if #parts > 2 then
			return "…" .. sep .. parts[#parts - 1] .. sep .. parts[#parts]
		end
	end
	return cut_chars(g, 48)
end

local function group_open(state: any, g: string): boolean
	return state.collapsed[g] ~= true
end

local function find_session(state: any, key: string?): any
	if not key then return nil end
	for _, s in ipairs(state.rows) do
		if key_of(s) == key then return s end
	end
	return nil
end

local function filtered_items(state: any): ({ any }, { [string]: number })
	local items = {}
	local counts: { [string]: number } = { all = 0, claude = 0, antigravity = 0, omp = 0, pi = 0, carly = 0 }
	for _, s in ipairs(state.rows) do
		if matches_base(state, s) then
			counts.all += 1
			counts[s.agent] = (counts[s.agent] or 0) + 1
			if state.agent_filter == "all" or s.agent == state.agent_filter then
				items[#items + 1] = s
			end
		end
	end
	return items, counts
end

local function build_entries(state: any, items: { any }, today_ms: number?, yesterday_ms: number?, week_ms: number?): ({ any }, { [string]: { any } }, { string })
	local t_ms, y_ms, w_ms
	if today_ms ~= nil and yesterday_ms ~= nil and week_ms ~= nil then
		t_ms, y_ms, w_ms = today_ms, yesterday_ms, week_ms
	else
		t_ms, y_ms, w_ms = recent_boundaries()
	end
	local groups: { [string]: { any } } = {}
	local order: { string } = {}
	for _, s in ipairs(items) do
		local g = group_of(state, s, t_ms, y_ms, w_ms)
		if not groups[g] then
			groups[g] = {}
			order[#order + 1] = g
		end
		table.insert(groups[g], s)
	end

	if state.group == "recent" then
		table.sort(order, function(a, b) return (RECENT_ORDER[a] or 9) < (RECENT_ORDER[b] or 9) end)
	elseif state.group == "agent" then
		table.sort(order, function(a, b) return (AGENT_ORDER[a] or 9) < (AGENT_ORDER[b] or 9) end)
	else
		table.sort(order, function(a, b) return a:lower() < b:lower() end)
	end

	local entries = {}
	for _, g in ipairs(order) do
		entries[#entries + 1] = { head = g, n = #groups[g] }
		if group_open(state, g) then
			for _, s in ipairs(groups[g]) do
				entries[#entries + 1] = { row = s }
			end
		end
	end
	return entries, groups, order
end

local function load_transcript(state: any, cx: BlockCx, s: any)
	local k = key_of(s)
	if state.detail_key == k and (state.transcript_loading or state.transcript ~= nil) then
		return
	end
	state.detail_key = k
	state.transcript = nil
	state.transcript_loading = true
	local seq = (state.transcript_seq or 0) + 1
	state.transcript_seq = seq
	local ok, err = pcall(function()
		tern.process.run(
			{ "node", DIR .. "/transcript.js", "--agent", s.agent, "--path", s.path or "", "--id", s.id },
			{ timeout_ms = 30000 },
			function(r)
				if state.unmounted or state.transcript_seq ~= seq or state.detail_key ~= k then return end
				state.transcript_loading = false
				if r.status == 0 and r.stdout ~= "" then
					state.transcript = r.stdout
				else
					state.transcript = "_Could not read this transcript._\n\n```\n" .. (r.stderr or ""):sub(1, 600) .. "\n```"
				end
				pcall(function() cx:render() end)
			end
		)
	end)
	if not ok then
		state.transcript_loading = false
		state.transcript = "_Node.js is unavailable: " .. tostring(err):sub(1, 200) .. "_"
	end
end

local function find_in_list(items: { any }, key: string?): any
	if not key then return nil end
	for _, s in ipairs(items) do
		if key_of(s) == key then return s end
	end
	return nil
end

local function ensure_transcript(state: any, cx: BlockCx, cols_override: number?)
	local wide = (cols_override or cx.cols or 80) >= WIDE_COLS
	if wide then
		local items = filtered_items(state)
		local chosen = find_in_list(items, state.sel_key)
		if not chosen and not state.scanning then
			chosen = items[1]
		end
		if chosen then
			local k = key_of(chosen)
			if not state.scanning or state.sel_key == nil then
				state.sel_key = k
			end
			if state.detail_key ~= k or (not state.transcript_loading and state.transcript == nil) then
				load_transcript(state, cx, chosen)
			end
		elseif not state.scanning then
			state.sel_key = nil
			state.detail_key = nil
			state.transcript = nil
			state.transcript_loading = false
		end
	elseif state.view_mode == "detail" then
		local s = find_session(state, state.detail_key)
		if not s then
			if not state.scanning then
				state.view_mode = "list"
				state.detail_key = nil
				state.transcript = nil
				state.transcript_loading = false
			end
		elseif not state.transcript_loading and state.transcript == nil then
			load_transcript(state, cx, s)
		end
	end
end

local function stop_scan(state: any, cx: BlockCx?)
	state.scan_seq = (state.scan_seq or 0) + 1
	if state.scan_timer then
		pcall(function() state.scan_timer:cancel() end)
		state.scan_timer = nil
	end
	if state.scan_child then
		pcall(function() state.scan_child:kill() end)
		active_children[state.scan_child.pid] = nil
		state.scan_child = nil
	end
	state.scanning = false
	if cx then
		pcall(function() cx:status(nil) end)
	end
end

local function start_scan(state: any, cx: BlockCx)
	stop_scan(state, cx)
	sync_kv_into_state(state)

	local had_rows = #state.rows > 0
	state.scanning = true
	state.scan_error = nil
	state.scan_count = 0

	local incoming: { any } = {}
	local seen: { [string]: number } = {}
	local stderr_lines: { string } = {}
	local spawned_pid: number? = nil
	local seq = state.scan_seq

	pcall(function() cx:status("working", { msg = "Scanning agent sessions…" }) end)

	local function flush_incoming(final: boolean)
		if state.unmounted or state.scan_seq ~= seq then return end
		if not final then
			state.scan_count = #incoming
			if had_rows then
				pcall(function()
					cx:status("working", { msg = "Scanning agent sessions… (" .. tostring(#incoming) .. ")" })
				end)
			else
				local copy = {}
				for i = 1, #incoming do copy[i] = incoming[i] end
				table.sort(copy, function(a, b) return (a.time or 0) > (b.time or 0) end)
				state.rows = copy
			end
			pcall(function() cx:render() end)
			return
		end

		table.sort(incoming, function(a, b) return (a.time or 0) > (b.time or 0) end)
		state.rows = incoming
		state.scan_count = #incoming
		state.scanning = false
		state.scan_child = nil
		if state.scan_timer then
			pcall(function() state.scan_timer:cancel() end)
			state.scan_timer = nil
		end
		pcall(function() cx:status(nil) end)
		local live_keys: { [string]: boolean } = {}
		for _, s in ipairs(incoming) do live_keys[key_of(s)] = true end
		for k in pairs(state.selected) do
			if not live_keys[k] then state.selected[k] = nil end
		end
		persist_recent_cache(incoming)
		pcall(tern.chrome.refresh)
		ensure_transcript(state, cx)
		pcall(function() cx:render() end)
	end

	local function schedule_stream_render()
		if state.scan_timer then return end
		state.scan_timer = tern.timer(120, function()
			state.scan_timer = nil
			if state.unmounted or state.scan_seq ~= seq or not state.scanning then return end
			flush_incoming(false)
		end)
	end

	local ok, child_or_err = pcall(function()
		return tern.process.spawn(
			{ "node", DIR .. "/scan.js", "--ndjson" },
			{
				env = { TERN_PLUGIN_DATA = DATA_DIR },
				split = "lines",
				stdout = function(line)
					if state.unmounted or state.scan_seq ~= seq then return end
					if line == "" then return end
					local okj, row = pcall(tern.json.decode, line)
					if okj and type(row) == "table" and row.agent and row.id then
						local k = key_of(row)
						local idx = seen[k]
						if idx then
							incoming[idx] = row
						else
							incoming[#incoming + 1] = row
							seen[k] = #incoming
						end
						if #incoming == 1 or #incoming % 40 == 0 then
							schedule_stream_render()
						end
					end
				end,
				stderr = function(line)
					if state.unmounted or state.scan_seq ~= seq then return end
					if line ~= "" and #stderr_lines < 20 then
						stderr_lines[#stderr_lines + 1] = line
					end
					if line:find("warning:", 1, true) and not state.warned_sqlite then
						state.warned_sqlite = true
						pcall(function() cx:toast("info", "Agent Sessions", line:sub(1, 220)) end)
					end
				end,
				exit = function(res)
					local exited_pid = res.pid or spawned_pid
					if exited_pid then
						active_children[exited_pid] = nil
						if state.scan_child and state.scan_child.pid == exited_pid then
							state.scan_child = nil
						end
					end
					if state.unmounted or state.scan_seq ~= seq then return end
					if res.status ~= 0 then
						state.scanning = false
						state.scan_child = nil
						if state.scan_timer then
							pcall(function() state.scan_timer:cancel() end)
							state.scan_timer = nil
						end
						local err_text = trim(table.concat(stderr_lines, "\n"))
						if err_text == "" then err_text = trim(res.stderr or "") end
						if err_text == "" then err_text = "scan exited " .. tostring(res.status) end
						state.scan_error = err_text:sub(1, 240)
						pcall(function() cx:status("error", { msg = "Scan failed: " .. state.scan_error }) end)
						pcall(function() cx:toast("error", "Session scan failed", state.scan_error) end)
						pcall(function() cx:render() end)
						return
					end
					flush_incoming(true)
				end,
			}
		)
	end)

	if ok and child_or_err then
		spawned_pid = child_or_err.pid
		state.scan_child = child_or_err
		active_children[child_or_err.pid] = child_or_err
	else
		state.scanning = false
		state.scan_error = "Node.js not found: " .. tostring(child_or_err):sub(1, 200)
		pcall(function() cx:status("error", { msg = state.scan_error }) end)
		pcall(function() cx:toast("error", "Agent Sessions: node not found", state.scan_error) end)
	end
end

local function maybe_migrate_tags_db(state: any, cx: BlockCx)
	local ok, done = pcall(tern.kv.get, "migrated_tags_db")
	if ok and done == true then return end
	local db_path = DATA_DIR .. "/tags.db"
	local exists = false
	pcall(function() exists = tern.fs.exists(db_path) end)
	if not exists then
		pcall(tern.kv.set, "migrated_tags_db", true)
		return
	end
	pcall(function()
		tern.process.run(
			{ "node", DIR .. "/tags.js", "export" },
			{ env = { TERN_PLUGIN_DATA = DATA_DIR }, timeout_ms = 10000 },
			function(r)
				if r.status ~= 0 then return end
				local okj, exported = pcall(tern.json.decode, r.stdout)
				if not okj or type(exported) ~= "table" then return end
				local cur_tags = kv_table("aliases_tags")
				local cur_hidden = kv_table("hidden")
				if type(exported.aliases_tags) == "table" then
					for k, v in pairs(exported.aliases_tags) do
						if cur_tags[k] == nil then cur_tags[k] = v end
					end
				end
				if type(exported.hidden) == "table" then
					for k, v in pairs(exported.hidden) do
						if v then cur_hidden[k] = true end
					end
				end
				pcall(tern.kv.set, "aliases_tags", cur_tags)
				pcall(tern.kv.set, "hidden", cur_hidden)
				pcall(tern.kv.set, "migrated_tags_db", true)
				if not state.unmounted then
					sync_kv_into_state(state)
					ensure_transcript(state, cx)
					pcall(function() cx:render() end)
				end
			end
		)
	end)
end

local function collect_active_warnings(state: any, targets: { any }): { string }
	local live_map = compute_live_map(state)
	local now_ms = os.time() * 1000
	local warnings = {}
	for _, s in ipairs(targets) do
		local k = key_of(s)
		local name = short_title(label_of(state, s))
		if live_map[k] then
			warnings[#warnings + 1] = name .. " is currently open in pane #" .. tostring(live_map[k].pane)
		elseif s.time and s.time > 0 and (now_ms - s.time) >= 0 and (now_ms - s.time) < ACTIVE_MTIME_MS then
			warnings[#warnings + 1] = name .. " was modified in the last 10 minutes"
		end
	end
	return warnings
end

local function open_delete_modal(state: any, targets: { any }, cx: BlockCx?)
	local deletable = {}
	local skipped = 0
	for _, s in ipairs(targets) do
		if s.agent == "carly" then
			skipped += 1
		else
			deletable[#deletable + 1] = s
		end
	end
	if #deletable == 0 then
		if cx and skipped > 0 then
			cx:toast("info", "Carly sessions are read-only here")
		end
		return
	end
	if cx and skipped > 0 then
		cx:toast("info", "Skipped " .. tostring(skipped) .. " read-only Carly session(s)")
	end
	targets = deletable
	sync_kv_into_state(state)
	local warnings = collect_active_warnings(state, targets)
	state.confirm_delete = {
		targets = targets,
		active_warnings = warnings,
		has_active = #warnings > 0,
		acknowledged_active = false,
		deleting = false,
	}
end

local function execute_delete(state: any, cx: BlockCx)
	local dlg = state.confirm_delete
	if not dlg or dlg.deleting then return end
	if dlg.has_active and not dlg.acknowledged_active then return end

	sync_kv_into_state(state)
	local live_map = compute_live_map(state)
	local newly_live = false
	for _, s in ipairs(dlg.targets) do
		if live_map[key_of(s)] then
			newly_live = true
			break
		end
	end
	if newly_live and not dlg.acknowledged_active then
		dlg.active_warnings = collect_active_warnings(state, dlg.targets)
		dlg.has_active = true
		cx:toast("warning", "Active session detected", "Acknowledge the warning before deleting.")
		cx:render()
		return
	end

	dlg.deleting = true
	cx:render()

	local payload = {}
	for i, s in ipairs(dlg.targets) do
		payload[i] = { agent = s.agent, id = s.id, path = s.path or "" }
	end

	local ok, err = pcall(function()
		tern.process.run(
			{ "node", DIR .. "/delete.js", "--batch" },
			{ stdin = tern.json.encode(tern.json.array(payload)), timeout_ms = 60000 },
			function(r)
				local alive = not state.unmounted
				local okj, parsed = pcall(tern.json.decode, r.stdout)
				local top_errors = (okj and type(parsed) == "table" and type(parsed.errors) == "table") and parsed.errors or {}
				if not okj or type(parsed) ~= "table" or (parsed.ok == false and #(parsed.results or {}) == 0) then
					if alive then
						state.confirm_delete = nil
						local err_detail = #top_errors > 0 and table.concat(top_errors, "; ") or (r.stderr ~= "" and r.stderr or "invalid response")
						cx:toast("error", "Delete failed", err_detail:sub(1, 220))
						cx:render()
					end
					return
				end

				local removed: { [string]: boolean } = {}
				local failed_keys: { [string]: boolean } = {}
				local failed_msgs = {}
				local warn_msgs = {}
				for _, e in ipairs(top_errors) do
					failed_msgs[#failed_msgs + 1] = tostring(e)
				end
				for _, item in ipairs(parsed.results or {}) do
					local k = (item.agent or "") .. ":" .. (item.id or "")
					if item.ok then
						removed[k] = true
						for _, w in ipairs(item.warnings or {}) do
							warn_msgs[#warn_msgs + 1] = tostring(w)
						end
					else
						failed_keys[k] = true
						failed_msgs[#failed_msgs + 1] = (item.id or k) .. ": " .. table.concat(item.errors or {}, "; ")
					end
				end

				if next(removed) ~= nil then
					local fresh_tags = kv_table("aliases_tags")
					local fresh_hidden = kv_table("hidden")
					local tags_dirty = false
					local hidden_dirty = false
					for k in pairs(removed) do
						if fresh_tags[k] ~= nil then
							fresh_tags[k] = nil
							tags_dirty = true
						end
						if fresh_hidden[k] ~= nil then
							fresh_hidden[k] = nil
							hidden_dirty = true
						end
					end
					if tags_dirty then
						pcall(tern.kv.set, "aliases_tags", fresh_tags)
					end
					if hidden_dirty then
						pcall(tern.kv.set, "hidden", fresh_hidden)
					end

					if alive then
						state.aliases_tags = fresh_tags
						state.hidden = fresh_hidden
						local kept = {}
						for _, s in ipairs(state.rows) do
							local k = key_of(s)
							if removed[k] then
								state.selected[k] = nil
								if state.detail_key == k then
									state.detail_key = nil
									state.transcript = nil
									state.transcript_loading = false
									state.view_mode = "list"
								end
								if state.sel_key == k then
									state.sel_key = nil
								end
							else
								kept[#kept + 1] = s
							end
						end
						state.rows = kept
						persist_recent_cache(kept)
					else
						local fresh_recent = kv_table("recent_sessions")
						local kept_recent = {}
						for _, s in ipairs(fresh_recent) do
							if not removed[key_of(s)] then
								kept_recent[#kept_recent + 1] = s
							end
						end
						pcall(tern.kv.set, "recent_sessions", tern.json.array(kept_recent))
						pcall(tern.kv.set, "recent_at", os.time())
					end
					pcall(tern.chrome.refresh)
				end

				if not alive then return end

				state.confirm_delete = nil
				local failed_n = parsed.failed or 0
				if failed_n > 0 and next(failed_keys) ~= nil then
					state.selecting = true
					state.selected = failed_keys
				else
					state.selecting = false
					state.selected = {}
				end
				ensure_transcript(state, cx)

				local deleted_n = parsed.deleted or 0
				if #failed_msgs > 0 or parsed.ok == false then
					local detail = #failed_msgs > 0 and table.concat(failed_msgs, "; ") or "delete reported failure"
					cx:toast(
						"error",
						"Deleted " .. tostring(deleted_n) .. " of " .. tostring(#dlg.targets) .. " sessions",
						detail:sub(1, 240)
					)
				else
					cx:toast("success", "Deleted " .. tostring(deleted_n) .. (deleted_n == 1 and " session" or " sessions"))
				end
				if #warn_msgs > 0 then
					cx:toast("info", "Cleanup warning", table.concat(warn_msgs, "; "):sub(1, 240))
				end
				cx:render()
			end
		)
	end)

	if not ok then
		state.confirm_delete = nil
		cx:toast("error", "Could not start delete helper", tostring(err):sub(1, 200))
	end
end

local function trigger_resume(state: any, cx: BlockCx, s: any, mode: string?)
	cx:open(encode_link("resume", {
		agent = s.agent,
		id = s.id,
		title = label_of(state, s),
		cwd = s.cwd or "",
		path = s.path or "",
		mode = mode or "acp",
	}))
end

local function trigger_copy_cmd(state: any, cx: BlockCx, s: any, mode: string?)
	if is_resumable(s) then
		cx:open(encode_link("copy_cmd", {
			agent = s.agent,
			id = s.id,
			cwd = s.cwd or "",
			path = s.path or "",
			mode = mode or "acp",
		}))
	elseif s.path and s.path ~= "" then
		cx:copy(s.path)
		cx:toast("info", "Copied transcript path", s.path)
	end
end

local function trigger_carly(state: any, cx: BlockCx, s: any)
	cx:open(encode_link("carly", {
		agent = s.agent,
		id = s.id,
		title = label_of(state, s),
		cwd = s.cwd or "",
		path = s.path or "",
	}))
end

local function row_context_menu(state: any, s: any, live: any): { any }
	local k = key_of(s)
	local items: { any } = {}
	if live then
		items[#items + 1] = { id = "focus=" .. tostring(live.pane), label = "Focus live pane", icon = "terminal" }
	end
	local cap = resume_cap(s)
	if cap then
		items[#items + 1] = { id = "resume=" .. k, label = cap.resume_label, icon = "play" }
		if cap.tui_alt then
			items[#items + 1] = { id = "resume-tui=" .. k, label = "Resume as TUI", icon = "terminal" }
		end
		items[#items + 1] = { id = "copy-cmd=" .. k, label = cap.copy_label, icon = "copy" }
		if cap.tui_alt then
			items[#items + 1] = { id = "copy-tui-cmd=" .. k, label = "Copy TUI command", icon = "terminal" }
		end
	end
	if s.path and s.path ~= "" then
		items[#items + 1] = { id = "copy-path=" .. k, label = "Copy path", icon = "file" }
	end
	items[#items + 1] = { id = "carly=" .. k, label = "Continue in Carly", icon = "sparkle" }
	items[#items + 1] = "-"
	items[#items + 1] = { id = "rename=" .. k, label = "Rename…", icon = "pen" }
	items[#items + 1] = { id = "tags=" .. k, label = "Edit tags…", icon = "tag" }
	if state.hidden[k] then
		items[#items + 1] = { id = "unhide=" .. k, label = "Unhide", icon = "eye" }
	else
		items[#items + 1] = { id = "hide=" .. k, label = "Hide", icon = "eye-off" }
	end
	items[#items + 1] = "-"
	if s.agent ~= "carly" then
		items[#items + 1] = { id = "ask-delete=" .. k, label = "Delete…", icon = "trash", danger = true }
	end
	items[#items + 1] = { id = "copy", hidden = true }
	return items
end

local function build_row(state: any, s: any, live_map: { [string]: any }, is_selected: boolean): Node
	local k = key_of(s)
	local t = tags_of(state, s)
	local live = live_map[k]
	local title_txt = short_title(label_of(state, s))
	local full_title = label_of(state, s)

	local meta_spans: { any } = {}
	local folder = short_cwd(s.cwd)
	if folder ~= "" then
		meta_spans[#meta_spans + 1] = ui.span(folder, "muted")
	end
	local ago = format_ago(s.time)
	if ago ~= "" then
		if #meta_spans > 0 then meta_spans[#meta_spans + 1] = ui.span(" · ", "dim") end
		meta_spans[#meta_spans + 1] = ui.span(ago, "muted mono")
	end
	if live then
		if #meta_spans > 0 then meta_spans[#meta_spans + 1] = ui.span(" · ", "dim") end
		local st_label = live.state == "working" and "working" or (live.state == "waiting_input" and "waiting" or "live")
		local st_tok = live.state == "working" and "accent" or (live.state == "waiting_input" and "pending" or "success")
		meta_spans[#meta_spans + 1] = ui.span(st_label, st_tok)
	end
	if #t.tags > 0 then
		if #meta_spans > 0 then meta_spans[#meta_spans + 1] = ui.span(" · ", "dim") end
		local shown = math.min(#t.tags, 3)
		for i = 1, shown do
			if i > 1 then meta_spans[#meta_spans + 1] = ui.span(" ", "dim") end
			meta_spans[#meta_spans + 1] = ui.span("#" .. cut_chars(t.tags[i], 14), "info")
		end
		if #t.tags > shown then
			meta_spans[#meta_spans + 1] = ui.span(" +" .. tostring(#t.tags - shown), "dim")
		end
	end
	if state.hidden[k] then
		if #meta_spans > 0 then meta_spans[#meta_spans + 1] = ui.span(" · ", "dim") end
		meta_spans[#meta_spans + 1] = ui.span("hidden", "dim")
	end
	if #meta_spans == 0 then
		meta_spans[1] = ui.span(AGENT_LABEL[s.agent] or s.agent, "muted")
	end

	local title_spans: { any } = { ui.span(title_txt, is_selected and "strong" or nil) }
	if trim(t.alias) ~= "" and trim(s.title) ~= "" and trim(t.alias) ~= trim(s.title) then
		title_spans[#title_spans + 1] = ui.span("  " .. cut_chars(s.title, 28), "dim")
	end

	local kids: { Node } = {}
	if state.selecting then
		local checked = state.selected[k] == true
		kids[#kids + 1] = ui.button(nil, {
			key = "chk",
			icon = checked and "check" or "box",
			size = "sm",
			variant = "quiet",
			on = checked,
			title = checked and "Deselect" or "Select",
			actions = { click = "mark=" .. k },
		})
	end

	if live then
		local dot_tone = live.state == "working" and "accent" or (live.state == "waiting_input" and "pending" or "success")
		kids[#kids + 1] = ui.el("span", {
			key = "dot",
			role = "as.live-dot",
			tone = dot_tone,
			title = "Live in pane #" .. tostring(live.pane),
		})
	end

	kids[#kids + 1] = ui.node("icon", { key = "ico", name = agent_icon(s.agent), tone = live and "accent" or nil })
	kids[#kids + 1] = ui.node("col", { key = "info", role = "as.row-info", gap = "xs", grow = 1, shrink = 1, min = { w = 0 } }, {
		ui.text(title_spans),
		ui.text(meta_spans),
	})

	if not state.selecting then
		local cap = resume_cap(s)
		local act_btns: { Node } = {}
		if not live and cap and cap.tui_alt then
			act_btns[#act_btns + 1] = ui.button("", {
				key = "act-tui",
				role = "as.tui-act",
				icon = "terminal",
				size = "sm",
				variant = "quiet",
				title = "Resume as vanilla TUI",
				actions = { click = "resume-tui=" .. k },
			})
		end
		if live then
			act_btns[#act_btns + 1] = ui.button("Focus", {
				key = "act",
				role = "as.primary-act",
				icon = "terminal",
				size = "sm",
				variant = is_selected and "primary" or "default",
				actions = { click = "focus=" .. tostring(live.pane) },
			})
		elseif cap then
			act_btns[#act_btns + 1] = ui.button("Resume", {
				key = "act",
				role = "as.primary-act",
				icon = "play",
				size = "sm",
				variant = is_selected and "primary" or "default",
				title = cap.resume_tip,
				actions = { click = "resume=" .. k },
			})
		else
			act_btns[#act_btns + 1] = ui.button("Open", {
				key = "act",
				role = "as.primary-act",
				icon = "file",
				size = "sm",
				variant = is_selected and "primary" or "default",
				actions = { click = "open=" .. k },
			})
		end
		kids[#kids + 1] = ui.node("row", { key = "acts", role = "as.row-acts", gap = "xs", align = "center" }, act_btns)
	end

	return ui.node("row", {
		key = "row:" .. k,
		role = is_selected and "as.row.sel" or "as.row",
		gap = "sm",
		align = "center",
		title = full_title,
		actions = {
			click = (state.selecting and "mark=" or "open=") .. k,
			menu = row_context_menu(state, s, live),
		},
	}, kids)
end

local function build_group_head(state: any, g: string, count: number): Node
	local icon = "history"
	if state.group == "agent" then
		icon = agent_icon(g)
	elseif state.group == "folder" then
		icon = "folder"
	elseif state.group == "tag" then
		icon = "tag"
	end
	return ui.node("row", {
		key = "grp:" .. g,
		role = "as.group-head",
		gap = "sm",
		align = "center",
		actions = { click = "toggle-group=" .. g },
	}, {
		ui.node("icon", { name = group_open(state, g) and "chev" or "chev-r" }),
		ui.node("icon", { name = icon }),
		ui.text({ ui.span(group_label(state, g), "strong") }),
		ui.badge(tostring(count), "neutral"),
	})
end

local function build_detail_panel(state: any, s: any, live_map: { [string]: any }, wide: boolean): Node
	local k = key_of(s)
	local t = tags_of(state, s)
	local live = live_map[k]
	local ago = format_ago(s.time)

	local header_meta: { any } = { ui.span(AGENT_LABEL[s.agent] or s.agent, "muted") }
	if ago ~= "" then
		header_meta[#header_meta + 1] = ui.span(" · " .. ago, "muted mono")
	end
	if live then
		header_meta[#header_meta + 1] = ui.span(" · live pane #" .. tostring(live.pane), "success")
	end

	local head_left: { Node } = {}
	if not wide then
		head_left[#head_left + 1] = ui.button("Back", {
			key = "back",
			icon = "arrow-left",
			size = "sm",
			variant = "quiet",
			keys = { "esc" },
			actions = { click = "back" },
		})
	end
	head_left[#head_left + 1] = ui.node("icon", { name = agent_icon(s.agent) })
	head_left[#head_left + 1] = ui.node("col", { gap = "xs", grow = 1, shrink = 1, min = { w = 0 } }, {
		ui.text({ ui.span(label_of(state, s), "title") }),
		ui.text(header_meta),
	})

	local kids: { Node } = {
		ui.node("row", { key = "dhead", gap = "sm", align = "center" }, head_left),
	}

	if wide then
		local cap = resume_cap(s)
		local action_btns: { Node } = {}
		if live then
			action_btns[#action_btns + 1] = ui.button("Focus", {
				key = "d-focus", icon = "terminal", size = "sm", variant = "primary",
				actions = { click = "focus=" .. tostring(live.pane) },
			})
		elseif cap then
			action_btns[#action_btns + 1] = ui.button("Resume", {
				key = "d-resume", icon = "play", size = "sm", variant = "primary",
				title = cap.resume_tip,
				actions = { click = "resume=" .. k },
			})
			if cap.tui_alt then
				action_btns[#action_btns + 1] = ui.button("TUI", {
					key = "d-resume-tui", icon = "terminal", size = "sm", variant = "quiet",
					title = "Resume as vanilla TUI",
					actions = { click = "resume-tui=" .. k },
				})
			end
		end
		if cap then
			action_btns[#action_btns + 1] = ui.button("Copy", {
				key = "d-copy", icon = "copy", size = "sm", variant = "quiet",
				title = cap.copy_label,
				actions = { click = "copy-cmd=" .. k },
			})
		elseif s.path and s.path ~= "" then
			action_btns[#action_btns + 1] = ui.button("Copy path", {
				key = "d-copypath", icon = "copy", size = "sm", variant = "quiet",
				actions = { click = "copy-path=" .. k },
			})
		end
		action_btns[#action_btns + 1] = ui.button("Continue in Carly", {
			key = "d-carly", icon = "sparkle", size = "sm", variant = "quiet",
			actions = { click = "carly=" .. k },
		})
		action_btns[#action_btns + 1] = ui.button("Rename", {
			key = "d-rename", icon = "pen", size = "sm", variant = "quiet",
			actions = { click = "rename=" .. k },
		})
		action_btns[#action_btns + 1] = ui.button("Tags", {
			key = "d-tags", icon = "tag", size = "sm", variant = "quiet",
			actions = { click = "tags=" .. k },
		})
		if s.agent ~= "carly" then
			action_btns[#action_btns + 1] = ui.button("Delete", {
				key = "d-del", icon = "trash", size = "sm", variant = "danger",
				actions = { click = "ask-delete=" .. k },
			})
		end
		kids[#kids + 1] = ui.node("row", { key = "dacts", gap = "xs", wrap = true }, action_btns)
	end

	local meta_items: { Node } = {}
	if s.cwd and s.cwd ~= "" then
		meta_items[#meta_items + 1] = ui.text({ ui.span(s.cwd, "path muted") })
	end
	for i, tag in ipairs(t.tags) do
		meta_items[#meta_items + 1] = ui.badge("#" .. cut_chars(tag, 20), "info")
		if i >= 6 then break end
	end
	if #meta_items > 0 then
		kids[#kids + 1] = ui.node("row", { key = "dmeta", gap = "xs", wrap = true, align = "center" }, meta_items)
	end

	if s.agent == "carly" then
		kids[#kids + 1] = ui.text({
			ui.span("Carly sessions are read-only here. Use Copy path or Continue in Carly to pick up where it left off.", "muted"),
		})
	end

	kids[#kids + 1] = ui.rule("")

	if state.transcript_loading or state.detail_key ~= k then
		kids[#kids + 1] = ui.node("spinner", { key = "spin", label = { ui.span("Loading transcript…", "muted") } })
	else
		kids[#kids + 1] = ui.node("col", { key = "mdwrap", role = "as.transcript" }, {
			ui.md(state.transcript or "_No messages found._", { run = false, icons = true, head = "hover" }),
		})
	end

	return ui.node("col", { key = "detail-pane", role = wide and "as.detail-pane" or "as.detail-solo", gap = "sm", grow = 1, basis = 0 }, kids)
end

local function build_delete_overlay(state: any): Node?
	local dlg = state.confirm_delete
	if not dlg then return nil end

	local targets = dlg.targets
	local n = #targets
	local head_txt = n == 1 and "Delete session permanently?" or ("Delete " .. tostring(n) .. " sessions permanently?")

	local body: { Node } = {}
	if dlg.has_active then
		local warn_lines: { Node } = {
			ui.text({ ui.span("Warning: active or recently modified session detected", "strong warning") }),
		}
		for i = 1, math.min(#dlg.active_warnings, 5) do
			warn_lines[#warn_lines + 1] = ui.text({ ui.span("• " .. dlg.active_warnings[i], "warning") })
		end
		warn_lines[#warn_lines + 1] = ui.button(
			dlg.acknowledged_active and "Active-session guard unlocked" or "I understand — unlock permanent delete",
			{
				key = "ack-active",
				icon = dlg.acknowledged_active and "check" or "warn",
				size = "sm",
				variant = dlg.acknowledged_active and "default" or "quiet",
				on = dlg.acknowledged_active,
				actions = { click = "toggle-ack-active" },
			}
		)
		body[#body + 1] = ui.node("col", { key = "warn", role = "as.del-warn", gap = "xs" }, warn_lines)
	else
		body[#body + 1] = ui.text({ ui.span("These files will be removed from disk and cannot be restored.", "muted") })
	end

	local target_rows: { Node } = {}
	local shown = math.min(n, 8)
	for i = 1, shown do
		local s = targets[i]
		target_rows[#target_rows + 1] = ui.node("col", { key = "t" .. tostring(i), gap = "xs" }, {
			ui.text({
				ui.span(short_title(label_of(state, s)), "strong"),
				ui.span("  [" .. (AGENT_LABEL[s.agent] or s.agent) .. "]", "muted"),
			}),
			ui.text({ ui.span(s.path or s.id or "", "path muted") }),
		})
	end
	if n > shown then
		target_rows[#target_rows + 1] = ui.text({ ui.span("… and " .. tostring(n - shown) .. " more", "muted") })
	end
	body[#body + 1] = ui.node("col", { key = "targets", role = "as.del-targets", gap = "xs" }, target_rows)

	local blocked = dlg.has_active and not dlg.acknowledged_active
	body[#body + 1] = ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
		ui.button("Cancel", {
			key = "cancel",
			variant = "quiet",
			keys = { "esc" },
			disabled = dlg.deleting,
			actions = { click = "cancel-delete" },
		}),
		ui.button("Delete permanently", {
			key = "confirm",
			icon = "trash",
			variant = "danger",
			keys = not blocked and { "enter" } or nil,
			disabled = blocked and "Acknowledge the active session warning first" or dlg.deleting,
			busy = dlg.deleting,
			actions = { click = "confirm-delete" },
		}),
	})

	return ui.col({
		ui.node("overlay", {
			key = "confirm-del",
			icon = "trash",
			head = { ui.span(head_txt) },
			meta = tostring(n) .. (n == 1 and " session" or " sessions"),
			size = "md",
			modal = true,
			foot = "layer.confirm-del.foot",
			actions = { outside = "cancel-delete" },
		}, body),
	})
end

local function build_dock(state: any, cx: BlockCx, wide: boolean, total_items: number, selected_visible: number, page: number, pages: number, live_map: { [string]: any }): Node
	if not wide and state.view_mode == "detail" then
		local s = find_session(state, state.detail_key)
		if s then
			local k = key_of(s)
			local live = live_map[k]
			local cap = resume_cap(s)
			local btns: { Node } = {
				ui.button("Back", { key = "back", icon = "arrow-left", size = "sm", variant = "quiet", keys = { "esc" }, actions = { click = "back" } }),
			}
			if live then
				btns[#btns + 1] = ui.button("Focus", { key = "focus", icon = "terminal", size = "sm", variant = "primary", actions = { click = "focus=" .. tostring(live.pane) } })
			elseif cap then
				btns[#btns + 1] = ui.button("Resume", { key = "resume", icon = "play", size = "sm", variant = "primary", title = cap.resume_tip, actions = { click = "resume=" .. k } })
				if cap.tui_alt then
					btns[#btns + 1] = ui.button("TUI", { key = "resume-tui", icon = "terminal", size = "sm", variant = "quiet", title = "Resume as vanilla TUI", actions = { click = "resume-tui=" .. k } })
				end
			end
			if cap then
				btns[#btns + 1] = ui.button("Copy", { key = "copy", icon = "copy", size = "sm", variant = "quiet", title = cap.copy_label, actions = { click = "copy-cmd=" .. k } })
			elseif s.path and s.path ~= "" then
				btns[#btns + 1] = ui.button("Copy path", { key = "copypath", icon = "copy", size = "sm", variant = "quiet", actions = { click = "copy-path=" .. k } })
			end
			btns[#btns + 1] = ui.button("Continue in Carly", { key = "carly", icon = "sparkle", size = "sm", variant = "quiet", actions = { click = "carly=" .. k } })
			btns[#btns + 1] = ui.button("Rename", { key = "rename", icon = "pen", size = "sm", variant = "quiet", actions = { click = "rename=" .. k } })
			btns[#btns + 1] = ui.button("Tags", { key = "tags", icon = "tag", size = "sm", variant = "quiet", actions = { click = "tags=" .. k } })
			if s.agent ~= "carly" then
				btns[#btns + 1] = ui.button("Delete", { key = "del", icon = "trash", size = "sm", variant = "danger", actions = { click = "ask-delete=" .. k } })
			end
			return ui.col({ ui.node("row", { key = "detail-bar", gap = "xs", wrap = true, align = "center" }, btns) })
		end
	end

	local dock_rows: { Node } = {}

	if state.selecting then
		local chosen = selected_visible
		local all_selected = total_items > 0 and chosen >= total_items
		dock_rows[#dock_rows + 1] = ui.node("row", { key = "batch-bar", gap = "sm", wrap = true, align = "center" }, {
			ui.button("Done", { key = "done", icon = "x", size = "sm", variant = "quiet", actions = { click = "toggle-select" } }),
			ui.button(all_selected and "Clear all" or "Select all", { key = "sel-all", icon = "list-checks", size = "sm", actions = { click = "select-all" } }),
			ui.text({ ui.span(tostring(chosen) .. " selected", chosen > 0 and "accent strong" or "muted") }),
			ui.button("Delete selected…", {
				key = "del-sel",
				icon = "trash",
				size = "sm",
				variant = "danger",
				disabled = chosen == 0,
				actions = { click = "delete-selected" },
			}),
		})
	else
		local search_children: { Node } = {
			ui.node("input", {
				key = "search",
				text = state.query,
				cursor = state.query_cursor,
				placeholder = "Search title, folder, tag…",
				icon = "search",
				keys = { "/" },
				clear = true,
				grow = 1,
			}),
			ui.button(
				state.prefs.bypass_permissions and "Bypass permissions" or "Safe resume",
				{
					key = "bypass",
					icon = state.prefs.bypass_permissions and "warn" or "lock",
					size = "sm",
					variant = state.prefs.bypass_permissions and "default" or "quiet",
					on = state.prefs.bypass_permissions,
					tone = state.prefs.bypass_permissions and "warning" or nil,
					title = state.prefs.bypass_permissions
						and "Resumed agents run with permission prompts skipped (click for safe resume)"
						or "Resumed agents ask for permissions normally (click to bypass prompts)",
					actions = { click = "toggle-bypass" },
				}
			),
			ui.button("Select", {
				key = "sel-btn",
				icon = "list-checks",
				size = "sm",
				variant = "quiet",
				actions = { click = "toggle-select" },
			}),
			ui.button("", {
				key = "hidden-btn",
				icon = state.show_hidden and "eye" or "eye-off",
				size = "sm",
				variant = "quiet",
				on = state.show_hidden,
				title = state.show_hidden and "Showing hidden sessions" or "Show hidden sessions",
				actions = { click = "toggle-hidden" },
			}),
			ui.button("", {
				key = "rescan-btn",
				icon = "repeat",
				size = "sm",
				variant = "quiet",
				busy = state.scanning,
				title = "Rescan sessions (r)",
				actions = { click = "rescan" },
			}),
		}
		dock_rows[#dock_rows + 1] = ui.node("row", { key = "search-row", role = "as.search-row", gap = "sm", align = "center" }, search_children)
	end

	local chips: { Node } = {}
	if state.this_folder and state.seed_cwd ~= "" then
		chips[#chips + 1] = ui.badge("folder: " .. short_cwd(state.seed_cwd), "accent")
	end
	if state.folder_filter and state.folder_filter ~= "" then
		chips[#chips + 1] = ui.badge("dir: " .. short_cwd(state.folder_filter), "info")
	end
	if state.tag_filter and state.tag_filter ~= "" then
		chips[#chips + 1] = ui.badge("#" .. cut_chars(state.tag_filter, 20), "info")
	end
	if state.agent_filter ~= "all" then
		chips[#chips + 1] = ui.badge(AGENT_LABEL[state.agent_filter] or state.agent_filter, "neutral")
	end
	if trim(state.query) ~= "" then
		chips[#chips + 1] = ui.badge('"' .. cut_chars(trim(state.query), 24) .. '"', "neutral")
	end
	if #chips > 0 then
		chips[#chips + 1] = ui.button("Clear filters", {
			key = "clear-f", icon = "x", size = "sm", variant = "quiet",
			actions = { click = "clear-filters" },
		})
		dock_rows[#dock_rows + 1] = ui.node("row", { key = "chips", gap = "xs", wrap = true, align = "center" }, chips)
	end

	local footer_left: { Node } = {}
	if pages > 1 then
		footer_left[#footer_left + 1] = ui.button("Prev", {
			key = "prev",
			icon = "arrow-left",
			size = "sm",
			variant = "quiet",
			disabled = page <= 0,
			actions = { click = "page-prev" },
		})
		footer_left[#footer_left + 1] = ui.text({
			ui.span("Page " .. tostring(page + 1) .. " / " .. tostring(pages), "muted mono"),
		})
		footer_left[#footer_left + 1] = ui.button("Next", {
			key = "next",
			icon = "arrow-right",
			size = "sm",
			variant = "quiet",
			disabled = page >= pages - 1,
			actions = { click = "page-next" },
		})
	end

	local legend = ui.text({
		ui.span("↑/↓", "key"), ui.span(" select  ", "muted"),
		ui.span("↵", "key"), ui.span(" open  ", "muted"),
		ui.span("/", "key"), ui.span(" search  ", "muted"),
		ui.span("r", "key"), ui.span(" rescan  ", "muted"),
		ui.span("esc", "key"), ui.span(" back", "muted"),
	})

	dock_rows[#dock_rows + 1] = ui.node("row", { key = "foot-row", role = "as.legend", justify = "between", align = "center", wrap = true }, {
		#footer_left > 0 and ui.node("row", { key = "pager", gap = "xs", align = "center" }, footer_left) or ui.text({ ui.span(tostring(total_items) .. " sessions", "muted mono") }),
		legend,
	})

	return ui.node("col", { gap = "xs" }, dock_rows)
end

local function move_selection(state: any, cx: BlockCx, delta: number): boolean
	local items = filtered_items(state)
	if #items == 0 then return false end
	local idx = 1
	for i, s in ipairs(items) do
		if key_of(s) == state.sel_key then
			idx = i
			break
		end
	end
	local next_idx = math.max(1, math.min(#items, idx + delta))
	local chosen = items[next_idx]
	state.sel_key = key_of(chosen)

	local entries = build_entries(state, items)
	for pos, e in ipairs(entries) do
		if e.row and key_of(e.row) == state.sel_key then
			state.page = math.floor((pos - 1) / PAGE_SIZE)
			break
		end
	end

	ensure_transcript(state, cx)
	return true
end

local block_def: BlockDef<any> = {
	font = "sans",
	features = { "edit" },

	init = function(cx, args, saved)
		local seed = ""
		if args and type(args[1]) == "string" and args[1] ~= "" then
			seed = normalize_path(args[1])
		elseif cx.cwd and cx.cwd ~= "" then
			seed = normalize_path(cx.cwd)
		else
			local ok, kv_cwd = pcall(tern.kv.get, "focused_cwd")
			if ok and type(kv_cwd) == "string" then
				seed = normalize_path(kv_cwd)
			end
		end

		local saved_page = (saved and type(saved.page) == "number" and saved.page >= 0) and math.floor(saved.page) or 0
		local saved_detail_key = (saved and type(saved.detail_key) == "string" and saved.detail_key ~= "") and saved.detail_key or nil
		local saved_view_mode = (saved and saved.view_mode == "detail" and saved_detail_key ~= nil) and "detail" or "list"

		local state: any = {
			rows = {},
			aliases_tags = {},
			hidden = {},
			live_agents = {},
			prefs = { bypass_permissions = false },
			group = (saved and saved.group) or "recent",
			agent_filter = (saved and saved.agent_filter) or "all",
			this_folder = (saved and saved.this_folder == true) or false,
			seed_cwd = seed,
			folder_filter = saved and saved.folder_filter or nil,
			tag_filter = saved and saved.tag_filter or nil,
			show_hidden = (saved and saved.show_hidden == true) or false,
			query = (saved and saved.query) or "",
			query_cursor = 0,
			search_focused = false,
			collapsed = (saved and type(saved.collapsed) == "table" and saved.collapsed) or {},
			page = saved_page,
			sel_key = saved and saved.sel_key or nil,
			view_mode = saved_view_mode,
			detail_key = saved_detail_key,
			transcript = nil,
			transcript_loading = false,
			transcript_seq = 0,
			selecting = false,
			selected = {},
			confirm_delete = nil,
			scanning = false,
			scan_count = 0,
			scan_error = nil,
			scan_child = nil,
			scan_timer = nil,
			scan_seq = 0,
			warned_sqlite = false,
			unmounted = false,
		}
		state.query_cursor = utf16_len(state.query)
		sync_kv_into_state(state)

		local ok, cached = pcall(tern.kv.get, "recent_sessions")
		local has_cached = ok and type(cached) == "table" and #cached > 0
		if has_cached then
			state.rows = cached
			if not state.sel_key and cached[1] then
				state.sel_key = key_of(cached[1])
			end
		end

		maybe_migrate_tags_db(state, cx)
		start_scan(state, cx)
		if has_cached then
			ensure_transcript(state, cx)
		end
		return state
	end,

	title = function(state)
		local n = #state.rows
		if state.scanning then
			return n > 0 and ("Agent Sessions (" .. tostring(n) .. "…)") or "Agent Sessions…"
		end
		return n > 0 and ("Agent Sessions (" .. tostring(n) .. ")") or "Agent Sessions"
	end,

	view = function(state, cx)
		local wide = (cx.cols or 80) >= WIDE_COLS
		local today_ms, yesterday_ms, week_ms = recent_boundaries()
		local live_map = compute_live_map(state)
		local items, counts = filtered_items(state)
		local entries, groups = build_entries(state, items, today_ms, yesterday_ms, week_ms)

		local pages = math.max(1, math.ceil(#entries / PAGE_SIZE))
		local page = math.max(0, math.min(state.page or 0, pages - 1))
		state.page = page

		local selected_visible = 0
		if state.selecting then
			for _, s in ipairs(items) do
				if state.selected[key_of(s)] then selected_visible += 1 end
			end
		end

		local layer = build_delete_overlay(state)
		local dock = build_dock(state, cx, wide, #items, selected_visible, page, pages, live_map)

		if not wide and state.view_mode == "detail" then
			local detail_s = find_session(state, state.detail_key)
			if detail_s then
				return {
					main = ui.col({ build_detail_panel(state, detail_s, live_map, false) }),
					dock = dock,
					layer = layer,
				}
			end
			if not state.scanning then
				state.view_mode = "list"
			end
		end

		local live_count = 0
		for _ in pairs(live_map) do live_count += 1 end
		local hidden_count = 0
		for _ in pairs(state.hidden) do hidden_count += 1 end

		local meta_spans: { any } = {
			ui.span("Agent Sessions", "title"),
			ui.span("   " .. tostring(#items) .. " shown", "muted"),
		}
		if live_count > 0 then
			meta_spans[#meta_spans + 1] = ui.span(" · " .. tostring(live_count) .. " live", "success")
		end
		if hidden_count > 0 and not state.show_hidden then
			meta_spans[#meta_spans + 1] = ui.span(" · " .. tostring(hidden_count) .. " hidden", "dim")
		end
		if state.scanning then
			local scan_msg = state.scan_count > 0 and (" · scanning (" .. tostring(state.scan_count) .. ")…") or " · scanning…"
			meta_spans[#meta_spans + 1] = ui.span(scan_msg, "accent")
		end

		local group_tabs = ui.node("tabs", {
			key = "grp-tabs",
			variant = "segmented",
			active = state.group,
			items = {
				{ id = "recent", label = "Recent" },
				{ id = "agent", label = "Agent" },
				{ id = "folder", label = "Folder" },
				{ id = "tag", label = "Tag" },
			},
		})

		local head_row = ui.node("row", { key = "head", justify = "between", align = "center", wrap = true, gap = "sm" }, {
			ui.text(meta_spans),
			ui.node("row", { key = "head-end", gap = "sm", align = "center", wrap = true }, {
				ui.button("This folder", {
					key = "this-folder",
					icon = "folder",
					size = "sm",
					variant = state.this_folder and "default" or "quiet",
					on = state.this_folder,
					disabled = state.seed_cwd == "" and "No focused folder" or false,
					title = state.seed_cwd ~= "" and state.seed_cwd or "No focused folder",
					actions = { click = "toggle-this-folder" },
				}),
				group_tabs,
			}),
		})

		local function agent_tab_item(id: string, name: string, n: number): any
			if n > 0 then
				return { id = id, label = name, badge = tostring(n) }
			end
			return { id = id, label = name }
		end

		local agent_tabs = ui.node("tabs", {
			key = "agent-tabs",
			variant = "segmented",
			active = state.agent_filter,
			items = {
				agent_tab_item("all", "All", counts.all or 0),
				agent_tab_item("claude", "Claude", counts.claude or 0),
				agent_tab_item("antigravity", "Agy", counts.antigravity or 0),
				agent_tab_item("omp", "omp", counts.omp or 0),
				agent_tab_item("pi", "Pi", counts.pi or 0),
				agent_tab_item("carly", "Carly", counts.carly or 0),
			},
		})

		local list_kids: { Node } = {}
		if #items == 0 then
			if state.scanning then
				list_kids[#list_kids + 1] = ui.node("spinner", { key = "scan-spin", label = { ui.span("Scanning session stores…", "muted") } })
			elseif state.scan_error then
				list_kids[#list_kids + 1] = ui.node("empty", {
					key = "err-empty",
					icon = "warn",
					title = "Scan failed",
					text = state.scan_error,
				})
			else
				list_kids[#list_kids + 1] = ui.node("empty", {
					key = "no-match",
					icon = "search",
					title = "No matching sessions",
					text = "Adjust filters or press r to rescan.",
				})
			end
		else
			local from = page * PAGE_SIZE + 1
			local to = math.min(#entries, from + PAGE_SIZE - 1)
			if entries[from] and entries[from].row then
				local g = group_of(state, entries[from].row, today_ms, yesterday_ms, week_ms)
				list_kids[#list_kids + 1] = build_group_head(state, g, #(groups[g] or {}))
			end
			for i = from, to do
				local e = entries[i]
				if e.head then
					list_kids[#list_kids + 1] = build_group_head(state, e.head, e.n)
				elseif e.row then
					list_kids[#list_kids + 1] = build_row(state, e.row, live_map, key_of(e.row) == state.sel_key)
				end
			end
		end

		local list_col = ui.node("col", { key = "list-pane", role = "as.list-pane", gap = "xs", grow = 1, basis = 0 }, list_kids)

		local content: Node
		if wide then
			local detail_s = find_in_list(items, state.sel_key) or find_in_list(items, state.detail_key) or items[1]
			local right_pane: Node
			if detail_s then
				right_pane = build_detail_panel(state, detail_s, live_map, true)
			else
				right_pane = ui.node("col", { key = "detail-empty", role = "as.detail-pane", grow = 1, basis = 0 }, {
					ui.node("empty", { icon = "history", title = "Select a session", text = "Pick a session on the left to inspect its transcript." }),
				})
			end
			content = ui.node("row", { key = "split", role = "as.split", align = "stretch", gap = "lg" }, {
				list_col,
				right_pane,
			})
		else
			content = list_col
		end

		return {
			main = ui.node("col", { gap = "md" }, { head_row, agent_tabs, content }),
			dock = dock,
			layer = layer,
		}
	end,

	resize = function(state, cols, _rows, cx)
		ensure_transcript(state, cx, cols)
	end,

	key = function(state, k, cx)
		if state.confirm_delete then
			local dlg = state.confirm_delete
			if k.name == "escape" then
				if not dlg.deleting then
					state.confirm_delete = nil
				end
			elseif k.name == "space" then
				if dlg.has_active and not dlg.deleting then
					dlg.acknowledged_active = not dlg.acknowledged_active
				end
			elseif k.name == "enter" then
				if not dlg.deleting and (not dlg.has_active or dlg.acknowledged_active) then
					execute_delete(state, cx)
				end
			end
			return true
		end

		if state.search_focused then
			if k.name == "escape" then
				if state.query ~= "" then
					state.query = ""
					state.query_cursor = 0
					state.page = 0
					ensure_transcript(state, cx)
				else
					state.search_focused = false
					cx:frame({ { "focus", tern.json.null } })
				end
				return true
			elseif k.name == "enter" then
				state.search_focused = false
				cx:frame({ { "focus", tern.json.null } })
				return true
			elseif k.name == "up" then
				return move_selection(state, cx, -1)
			elseif k.name == "down" then
				return move_selection(state, cx, 1)
			elseif k.name == "left" then
				state.query_cursor = prev_char16(state.query, state.query_cursor)
				return true
			elseif k.name == "right" then
				state.query_cursor = next_char16(state.query, state.query_cursor)
				return true
			elseif k.name == "home" then
				state.query_cursor = 0
				return true
			elseif k.name == "end" then
				state.query_cursor = utf16_len(state.query)
				return true
			elseif k.name == "backspace" then
				if state.query_cursor > 0 then
					local prev = prev_char16(state.query, state.query_cursor)
					state.query = splice16(state.query, prev, state.query_cursor, "")
					state.query_cursor = prev
					state.page = 0
					ensure_transcript(state, cx)
					return true
				end
				return false
			elseif k.name == "delete" then
				local total = utf16_len(state.query)
				if state.query_cursor < total then
					local nxt = next_char16(state.query, state.query_cursor)
					state.query = splice16(state.query, state.query_cursor, nxt, "")
					state.page = 0
					ensure_transcript(state, cx)
					return true
				end
				return false
			elseif (k.name == "paste" or (k.text and not k.ctrl and not k.meta and not k.alt)) and k.text then
				local ins = (k.text or ""):gsub("[\r\n]+", " ")
				if ins ~= "" then
					state.query = splice16(state.query, state.query_cursor, state.query_cursor, ins)
					state.query_cursor += utf16_len(ins)
					state.page = 0
					ensure_transcript(state, cx)
					return true
				end
				return false
			end
			return false
		end

		local wide = (cx.cols or 80) >= WIDE_COLS
		local narrow_detail = not wide and state.view_mode == "detail"

		if k.name == "/" and not k.ctrl and not k.meta and not k.alt then
			if state.selecting then return false end
			state.view_mode = "list"
			state.search_focused = true
			cx:frame({ { "focus", "dock.search-row.search" } })
			return true
		elseif k.name == "escape" then
			if state.view_mode == "detail" then
				state.view_mode = "list"
				return true
			elseif state.selecting then
				state.selecting = false
				state.selected = {}
				return true
			elseif state.query ~= "" then
				state.query = ""
				state.query_cursor = 0
				state.page = 0
				ensure_transcript(state, cx)
				return true
			end
			return false
		elseif k.name == "r" and not k.ctrl and not k.meta and not k.alt then
			start_scan(state, cx)
			return true
		elseif k.name == "up" or k.name == "k" then
			if narrow_detail then return false end
			return move_selection(state, cx, -1)
		elseif k.name == "down" or k.name == "j" then
			if narrow_detail then return false end
			return move_selection(state, cx, 1)
		elseif k.name == "enter" then
			local s
			if narrow_detail then
				s = find_session(state, state.detail_key)
			else
				s = find_session(state, state.sel_key)
				if not s then
					local items = filtered_items(state)
					s = items[1]
				end
			end
			if not s then return false end
			state.sel_key = key_of(s)
			if not wide and state.view_mode == "list" then
				state.view_mode = "detail"
				load_transcript(state, cx, s)
				return true
			end
			local live = compute_live_map(state)[key_of(s)]
			if live then
				cx:open("tern-agent-sessions://focus?pane=" .. tostring(live.pane))
			elseif is_resumable(s) then
				trigger_resume(state, cx, s)
			else
				load_transcript(state, cx, s)
			end
			return true
		end
		return false
	end,

	event = function(state, ev, cx)
		local function blur_search()
			if state.search_focused then
				state.search_focused = false
				cx:frame({ { "focus", tern.json.null } })
			end
		end

		if ev.ev == "blur" and ev.id and ev.id:sub(-7) == ".search" then
			state.search_focused = false
			return
		end

		if ev.ev == "focus" then
			if ev.id and ev.id:sub(-7) == ".search" then
				state.search_focused = true
				cx:frame({ { "focus", ev.id } })
			else
				state.search_focused = false
			end
			return
		end

		if ev.ev == "edit" and ev.id and ev.id:sub(-7) == ".search" then
			if ev.len == utf16_len(state.query) then
				local clean_ins = (ev.text or ""):gsub("[\r\n]+", " ")
				state.query = splice16(state.query, ev.from, ev.to, clean_ins)
				state.query_cursor = math.min(ev.cursor or utf16_len(state.query), utf16_len(state.query))
				state.page = 0
				ensure_transcript(state, cx)
			end
			return
		end

		if ev.ev == "select" then
			blur_search()
			if ev.id and ev.id:sub(-9) == ".grp-tabs" and type(ev.item) == "string" then
				state.group = ev.item
				state.page = 0
				ensure_transcript(state, cx)
				return
			elseif ev.id and ev.id:sub(-11) == ".agent-tabs" and type(ev.item) == "string" then
				state.agent_filter = ev.item
				state.page = 0
				ensure_transcript(state, cx)
				return
			end
			return
		end

		if ev.ev ~= "action" then
			if ev.id and ev.id:sub(-7) ~= ".search" then
				state.search_focused = false
			end
			return
		end
		local act = ev.act or ""
		local val = type(ev.value) == "string" and ev.value or ""

		if act == "kv-sync" or act == "live-sync" then
			sync_kv_into_state(state)
			ensure_transcript(state, cx)
			return
		elseif act == "recent-sync" then
			sync_kv_into_state(state)
			local ok_r, recent = pcall(tern.kv.get, "recent_sessions")
			if ok_r and type(recent) == "table" and #recent > 0 and not state.scanning then
				local idx_by_key: { [string]: number } = {}
				for i, r in ipairs(state.rows) do
					idx_by_key[key_of(r)] = i
				end
				for _, r in ipairs(recent) do
					if type(r) == "table" and r.agent and r.id then
						local k = key_of(r)
						local idx = idx_by_key[k]
						if idx then
							state.rows[idx] = r
						else
							state.rows[#state.rows + 1] = r
							idx_by_key[k] = #state.rows
						end
					end
				end
				table.sort(state.rows, function(a, b) return (a.time or 0) > (b.time or 0) end)
				if state.sel_key == nil then
					ensure_transcript(state, cx)
				end
			end
			return
		end

		if ev.id and ev.id:sub(-7) ~= ".search" then
			state.search_focused = false
		end

		if act == "clear" then
			state.query = ""
			state.query_cursor = 0
			state.page = 0
			ensure_transcript(state, cx)
			return
		end

		blur_search()

		if act == "back" then
			state.view_mode = "list"
			return
		elseif act == "rescan" then
			start_scan(state, cx)
			return
		elseif act == "toggle-this-folder" then
			state.this_folder = not state.this_folder
			state.page = 0
			ensure_transcript(state, cx)
			return
		elseif act == "toggle-hidden" then
			state.show_hidden = not state.show_hidden
			state.page = 0
			ensure_transcript(state, cx)
			return
		elseif act == "toggle-bypass" then
			state.prefs.bypass_permissions = not state.prefs.bypass_permissions
			persist_prefs(state)
			pcall(tern.chrome.refresh)
			cx:toast(
				"info",
				state.prefs.bypass_permissions and "Bypass permissions enabled" or "Safe resume enabled",
				state.prefs.bypass_permissions and "Resumed agents will skip approval prompts." or "Resumed agents will prompt normally."
			)
			return
		elseif act == "clear-filters" then
			state.agent_filter = "all"
			state.this_folder = false
			state.folder_filter = nil
			state.tag_filter = nil
			state.query = ""
			state.query_cursor = 0
			state.page = 0
			ensure_transcript(state, cx)
			return
		elseif act == "page-prev" then
			state.page = math.max(0, (state.page or 0) - 1)
			return
		elseif act == "page-next" then
			local items = filtered_items(state)
			local entries = build_entries(state, items)
			local pages = math.max(1, math.ceil(#entries / PAGE_SIZE))
			state.page = math.min(pages - 1, (state.page or 0) + 1)
			return
		elseif act == "toggle-group" and val ~= "" then
			state.collapsed[val] = group_open(state, val)
			return
		elseif act == "toggle-select" then
			state.selecting = not state.selecting
			state.selected = {}
			return
		elseif act == "select-all" then
			local items = filtered_items(state)
			local all_on = #items > 0
			for _, s in ipairs(items) do
				if not state.selected[key_of(s)] then all_on = false; break end
			end
			for _, s in ipairs(items) do
				state.selected[key_of(s)] = (not all_on) or nil
			end
			return
		elseif act == "delete-selected" then
			local targets = {}
			for _, s in ipairs(filtered_items(state)) do
				if state.selected[key_of(s)] then targets[#targets + 1] = s end
			end
			open_delete_modal(state, targets, cx)
			return
		elseif act == "cancel-delete" then
			if state.confirm_delete and not state.confirm_delete.deleting then
				state.confirm_delete = nil
			end
			return
		elseif act == "toggle-ack-active" then
			if state.confirm_delete and not state.confirm_delete.deleting then
				state.confirm_delete.acknowledged_active = not state.confirm_delete.acknowledged_active
			end
			return
		elseif act == "confirm-delete" then
			execute_delete(state, cx)
			return
		elseif act == "focus" and val ~= "" then
			cx:open("tern-agent-sessions://focus?pane=" .. val)
			return
		end

		local s = find_session(state, val)
		if not s then return end
		local k = key_of(s)

		if act == "open" then
			state.sel_key = k
			if cx.cols < WIDE_COLS then
				state.view_mode = "detail"
			end
			load_transcript(state, cx, s)
		elseif act == "mark" then
			state.selected[k] = (not state.selected[k]) or nil
		elseif act == "resume" then
			trigger_resume(state, cx, s)
		elseif act == "resume-tui" then
			trigger_resume(state, cx, s, "tui")
		elseif act == "copy-cmd" then
			trigger_copy_cmd(state, cx, s)
		elseif act == "copy-tui-cmd" then
			trigger_copy_cmd(state, cx, s, "tui")
		elseif act == "copy-path" then
			if s.path and s.path ~= "" then
				cx:copy(s.path)
				cx:toast("info", "Copied transcript path", s.path)
			end
		elseif act == "carly" then
			trigger_carly(state, cx, s)
		elseif act == "rename" then
			cx:open(encode_link("prompt_rename", {
				agent = s.agent,
				id = s.id,
				title = label_of(state, s),
				block_pane = cx.pane,
			}))
		elseif act == "tags" then
			cx:open(encode_link("prompt_tags", {
				agent = s.agent,
				id = s.id,
				title = label_of(state, s),
				block_pane = cx.pane,
			}))
		elseif act == "hide" then
			local fresh_hidden = kv_table("hidden")
			fresh_hidden[k] = true
			state.hidden = fresh_hidden
			persist_hidden(state)
			pcall(tern.chrome.refresh)
			ensure_transcript(state, cx)
			cx:toast("info", "Session hidden", short_title(label_of(state, s)))
		elseif act == "unhide" then
			local fresh_hidden = kv_table("hidden")
			fresh_hidden[k] = nil
			state.hidden = fresh_hidden
			persist_hidden(state)
			pcall(tern.chrome.refresh)
			ensure_transcript(state, cx)
			cx:toast("info", "Session restored", short_title(label_of(state, s)))
		elseif act == "ask-delete" then
			open_delete_modal(state, { s }, cx)
		end
	end,

	save = function(state)
		return {
			group = state.group,
			agent_filter = state.agent_filter,
			this_folder = state.this_folder,
			folder_filter = state.folder_filter,
			tag_filter = state.tag_filter,
			show_hidden = state.show_hidden,
			query = state.query,
			collapsed = state.collapsed,
			sel_key = state.sel_key,
			page = state.page,
			view_mode = state.view_mode,
			detail_key = state.detail_key,
		}
	end,

	unmount = function(state, cx)
		state.unmounted = true
		stop_scan(state, cx)
	end,
}

tern.block.define("manager", block_def)

tern.on("unload", function()
	for pid, child in pairs(active_children) do
		pcall(function() child:kill() end)
		active_children[pid] = nil
	end
end)
