local DIR = tern.plugin.dir
local DATA_DIR = tern.plugin.data
local BLOCK_KIND = "agent-sessions.manager"
local LINK_PREFIX = "tern-agent-sessions://"
local SAFE_ID = "^[%w%-_%.]+$"
local RECENT_CACHE_MAX = 40

local AGENT_LABEL = {
	claude = "Claude",
	antigravity = "Agy",
	omp = "omp",
	pi = "Pi",
	carly = "Carly",
}

local cached_recent: { any } = {}
local cached_aliases_tags: { [string]: any } = {}
local cached_live: { [string]: any } = {}
local cached_live_json = ""
local sync_timer: TimerHandle? = nil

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

local function cut_chars(t: string?, maxc: number): string
	local s = t or ""
	local ok, n = pcall(utf8.len, s)
	if not ok or not n or n <= maxc then return s end
	local off = utf8.offset(s, maxc + 1)
	if not off then return s end
	return s:sub(1, off - 1) .. "…"
end

local function safe_id(id: any): string?
	if type(id) == "string" and id ~= "" and id ~= "." and id ~= ".." and id:match(SAFE_ID) then
		return id
	end
	return nil
end

local function key_of(s: any): string
	return (s.agent or "") .. ":" .. (s.id or "")
end

local function short_cwd(cwd: string?): string
	if not cwd or cwd == "" then return "" end
	return cwd:match("[^\\/]+$") or cwd
end

local function home_dir(): string
	return tern.getenv("USERPROFILE") or tern.getenv("HOME") or ""
end

local function agent_icon(a: string): string
	if a == "claude" then return "app-claude" end
	if a == "pi" then return "pi-mark" end
	if a == "omp" then return "app-omp" end
	if a == "antigravity" then return "provider-google" end
	if a == "carly" then return "sparkle" end
	return "puzzle"
end

local function format_ago(ms: number?): string
	if not ms or ms <= 0 then return "" end
	local ok, text = pcall(tern.i18n.ago, math.floor(ms / 1000), { form = "compact" })
	if ok and type(text) == "string" then return text end
	return ""
end

local function kv_table(key: string): { [string]: any }
	local ok, v = pcall(tern.kv.get, key)
	if ok and type(v) == "table" then return v end
	return {}
end

local function reload_caches()
	local ok_r, rec = pcall(tern.kv.get, "recent_sessions")
	cached_recent = (ok_r and type(rec) == "table") and rec or {}
	cached_aliases_tags = kv_table("aliases_tags")
	cached_live = kv_table("live_agents")
end

local CACHE_TTL_S = 120
local recent_scan_running = false
local last_background_scan = 0
local active_scan_children: { [number]: any } = {}

local function cache_is_fresh(): boolean
	local ok, at = pcall(tern.kv.get, "recent_at")
	return ok and type(at) == "number" and os.time() - at <= CACHE_TTL_S
end

local function compact_recent_row(s: any): any
	return {
		agent = s.agent,
		id = s.id,
		title = s.title or "",
		cwd = s.cwd or "",
		path = s.path or "",
		time = s.time or 0,
	}
end

local function persist_recent(rows: { any }, limit: number?): { any }
	local max_rows = limit or RECENT_CACHE_MAX
	local top = {}
	for i = 1, math.min(#rows, max_rows) do
		top[i] = compact_recent_row(rows[i])
	end
	cached_recent = top
	pcall(tern.kv.set, "recent_sessions", tern.json.array(top))
	pcall(tern.kv.set, "recent_at", os.time())
	return top
end

local function insert_top(top: { any }, limit: number, row: any)
	local t = row.time or 0
	local n = #top
	if n >= limit and t <= (top[n].time or 0) then
		return
	end
	local pos = n + 1
	while pos > 1 and t > (top[pos - 1].time or 0) do
		pos -= 1
	end
	table.insert(top, pos, row)
	if #top > limit then
		table.remove(top)
	end
end

local function scan_recent_stream(
	limit: number,
	filter: ((any) -> boolean)?,
	on_done: (any, string?, WindowCx?) -> ()
)
	local top: { any } = {}
	local err_lines: { string } = {}
	local spawned_pid: number? = nil
	local ok, child_or_err = pcall(function()
		return tern.process.spawn({ "node", DIR .. "/scan.js", "--ndjson" }, {
			env = { TERN_PLUGIN_DATA = DATA_DIR },
			split = "lines",
			stdout = function(line)
				if line == "" then return end
				local okj, row = pcall(tern.json.decode, line)
				if okj and type(row) == "table" and row.agent and row.id then
					if not filter or filter(row) then
						insert_top(top, limit, row)
					end
				end
			end,
			stderr = function(line)
				local t = trim(line)
				if t ~= "" and #err_lines < 5 then
					err_lines[#err_lines + 1] = t
				end
			end,
			exit = function(res, cx)
				if spawned_pid then
					active_scan_children[spawned_pid] = nil
				end
				if res.status ~= 0 and #top == 0 then
					local message = if type(res.stderr) == "string" and trim(res.stderr) ~= ""
						then trim(res.stderr)
						elseif #err_lines > 0 then table.concat(err_lines, "\n")
						else "scan exited " .. tostring(res.status)
					on_done(nil, message:sub(1, 200), cx)
				else
					on_done(top, nil, cx)
				end
			end,
		})
	end)
	if ok and child_or_err then
		spawned_pid = child_or_err.pid
		active_scan_children[spawned_pid] = child_or_err
	elseif not ok then
		on_done(nil, tostring(child_or_err):sub(1, 200), nil)
	end
end

local function background_scan_recent()
	if recent_scan_running then
		return
	end
	local now = os.time()
	if now - last_background_scan < 30 then
		return
	end
	last_background_scan = now
	recent_scan_running = true
	scan_recent_stream(RECENT_CACHE_MAX, nil, function(rows, err, _cx)
		recent_scan_running = false
		if err or not rows then
			return
		end
		persist_recent(rows)
		tern.chrome.refresh()
	end)
end

local recent_refresh_timer: TimerHandle? = nil

local function schedule_recent_refresh()
	if recent_refresh_timer then
		return
	end
	recent_refresh_timer = tern.timer(2000, function()
		recent_refresh_timer = nil
		background_scan_recent()
	end)
end

local function display_title_of(s: any): string
	local entry = cached_aliases_tags[key_of(s)]
	if type(entry) == "table" and type(entry.alias) == "string" and trim(entry.alias) ~= "" then
		return trim(entry.alias)
	end
	if type(s.title) == "string" and trim(s.title) ~= "" then
		return trim(s.title)
	end
	return "(untitled)"
end

local function bypass_enabled(): boolean
	local prefs = kv_table("prefs")
	return prefs.bypass_permissions == true
end

type ResumeMode = "acp" | "tui"

type ResumeModeSpec = {
	cmd: string,
	bypass_flag: string?,
}

local RESUME_SPEC: { [string]: { acp: ResumeModeSpec, tui: ResumeModeSpec } } = {
	claude = {
		acp = { cmd = "tern acp claude --resume ", bypass_flag = " --mode bypassPermissions" },
		tui = { cmd = "tern plain claude --resume ", bypass_flag = " --dangerously-skip-permissions" },
	},
	antigravity = {
		acp = { cmd = "tern acp agy --resume ", bypass_flag = " --mode auto" },
		tui = { cmd = "tern plain agy --conversation ", bypass_flag = " --dangerously-skip-permissions" },
	},
	omp = {
		acp = { cmd = "omp --resume ", bypass_flag = " --approval-mode=yolo" },
		tui = { cmd = "tern plain omp --resume ", bypass_flag = " --approval-mode=yolo" },
	},
	pi = {
		acp = { cmd = "pi --session " },
		tui = { cmd = "pi --session " },
	},
}

local function normalize_resume_mode(mode: any): ResumeMode
	return mode == "tui" and "tui" or "acp"
end

local function resume_cmd(agent: string, id: string, bypass: boolean, mode: string?): string?
	local sid = safe_id(id)
	if not sid then return nil end
	local spec = RESUME_SPEC[agent]
	if not spec then return nil end
	local entry = spec[normalize_resume_mode(mode)]
	if bypass and entry.bypass_flag then
		return entry.cmd .. sid .. entry.bypass_flag
	end
	return entry.cmd .. sid
end

local function shell_quote_dir(shell: string?, cwd: string): string
	local base = ((shell or ""):match("[^\\/]+$") or shell or ""):lower()
	if base:find("cmd", 1, true) then
		return 'cd /d "' .. cwd .. '"'
	elseif base:find("pwsh", 1, true) or base:find("powershell", 1, true) then
		return "Set-Location -LiteralPath '" .. cwd:gsub("'", "''") .. "'"
	elseif base:find("bash", 1, true) or base:find("zsh", 1, true) or base:find("fish", 1, true) or base == "sh" then
		return "cd '" .. cwd:gsub("'", "'\\''") .. "'"
	end
	if tern.runtime.os == "windows" then
		return "Set-Location -LiteralPath '" .. cwd:gsub("'", "''") .. "'"
	end
	return "cd '" .. cwd:gsub("'", "'\\''") .. "'"
end

local function program_to_agent(program: string?, command: string?): string?
	local p = ((program or "") .. " " .. (command or "")):lower()
	if p:find("claude", 1, true) then return "claude" end
	if p:find("antigravity", 1, true) or p:match("%f[%w]agy%f[%W]") then return "antigravity" end
	if p:match("%f[%w]omp%f[%W]") then return "omp" end
	if p:match("%f[%w]pi%f[%W]") then return "pi" end
	return nil
end

local function match_live_panes_by_id(rows: { any }, live_list: { any }): ({ [string]: number }, { [number]: boolean })
	local map: { [string]: number } = {}
	local claimed_pane: { [number]: boolean } = {}
	for _, s in ipairs(rows) do
		local sid = s.id or ""
		if sid ~= "" then
			for _, live in ipairs(live_list) do
				local hay = (live.command or "") .. " " .. (live.title or "")
				if hay:find(sid, 1, true) then
					map[key_of(s)] = live.pane
					claimed_pane[live.pane] = true
					break
				end
			end
		end
	end
	return map, claimed_pane
end

local function match_newest_session_per_agent_cwd(rows: { any }, live_list: { any }, map: { [string]: number }, claimed_pane: { [number]: boolean })
	local claimed_bucket: { [string]: boolean } = {}
	for _, s in ipairs(rows) do
		local k = key_of(s)
		local scwd = normalize_path(s.cwd)
		if not map[k] and scwd ~= "" then
			local bucket = (s.agent or "") .. "|" .. scwd:lower()
			if not claimed_bucket[bucket] then
				for _, live in ipairs(live_list) do
					if not claimed_pane[live.pane] then
						local la = program_to_agent(live.program, live.command)
						local lcwd = normalize_path(live.cwd)
						if la == s.agent and lcwd ~= "" and lcwd:lower() == scwd:lower() then
							map[k] = live.pane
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

local function compute_live_map(rows: { any }): { [string]: number }
	local live_list = {}
	for _, info in pairs(cached_live) do
		if type(info) == "table" and type(info.pane) == "number" then
			live_list[#live_list + 1] = info
		end
	end
	if #live_list == 0 then return {} end

	local map, claimed_pane = match_live_panes_by_id(rows, live_list)
	match_newest_session_per_agent_cwd(rows, live_list, map, claimed_pane)
	return map
end

local function focus_pane(cx: WindowCx, pane: number): boolean
	local info = cx.session:pane(pane)
	if not info then
		cx:toast("info", "That agent pane is no longer open")
		return false
	end
	if info.parked then
		cx.layout:unpark(pane)
	end
	cx.layout:focus(pane)
	return true
end

local function notify_manager_blocks(cx: WindowCx, act: string)
	for _, p in ipairs(cx.session:panes()) do
		if p.block == BLOCK_KIND then
			pcall(function()
				cx.session:event(p.pane, { ev = "action", id = "main", act = act })
			end)
		end
	end
end

local function open_manager(cx: WindowCx)
	for _, p in ipairs(cx.session:panes()) do
		if p.block == BLOCK_KIND then
			if p.parked then
				cx.layout:unpark(p.pane)
			end
			cx.layout:focus(p.pane)
			return
		end
	end
	local focused_id = cx.session:focused()
	local cwd = ""
	if focused_id then
		local info = cx.session:pane(focused_id)
		if info and info.cwd and info.cwd ~= "" then
			cwd = normalize_path(info.cwd)
			pcall(tern.kv.set, "focused_cwd", cwd)
		end
	end
	local args = cwd ~= "" and { cwd } or {}
	local pane = cx:new_block(BLOCK_KIND, args)
	if not pane then
		cx:toast("error", "Could not open Agent Sessions block")
	end
end

local function resume_session(cx: WindowCx, s: any, bypass_override: boolean?, mode_override: string?)
	local bypass = if bypass_override ~= nil then bypass_override else bypass_enabled()
	local cmd = resume_cmd(s.agent or "", s.id or "", bypass, mode_override)
	if not cmd then
		if s.path and s.path ~= "" then
			cx:copy(s.path)
			cx:toast("info", "Session cannot be resumed directly; copied transcript path", s.path)
		else
			cx:toast("error", "No resume command for " .. tostring(s.agent))
		end
		return
	end

	local raw_cwd = normalize_path(s.cwd)
	local effective_cwd = raw_cwd
	if effective_cwd == "" then
		effective_cwd = home_dir()
	else
		local exists = false
		pcall(function() exists = tern.fs.exists(effective_cwd) end)
		if not exists then
			local fallback = home_dir()
			cx:toast("info", "Original folder not found; opening in home", effective_cwd)
			effective_cwd = fallback
		end
	end

	local title = trim(s.title) ~= "" and trim(s.title) or display_title_of(s)
	local tab_name = cut_chars(title:gsub("%s+", " "), 28)
	if tab_name == "" or tab_name == "(untitled)" then
		tab_name = (AGENT_LABEL[s.agent] or s.agent or "Agent") .. " session"
	end

	local spec: TabSpec = {
		name = tab_name,
		launch = { command = cmd },
	}
	if effective_cwd ~= "" then
		spec.cwd = effective_cwd
	end
	local tab, err = cx.layout:tab(spec)
	if not tab then
		cx:toast("error", "Could not open resume tab", tostring(err):sub(1, 200))
	end
end

local function handoff_to_carly(cx: WindowCx, s: any)
	local title = trim(s.title) ~= "" and trim(s.title) or display_title_of(s)
	local lines = {
		"Continue from this previous " .. (AGENT_LABEL[s.agent] or s.agent or "agent") .. " session:",
		"- Title: " .. title,
		"- Agent: " .. tostring(s.agent or "") .. " (id: " .. tostring(s.id or "") .. ")",
	}
	if s.cwd and s.cwd ~= "" then
		lines[#lines + 1] = "- Folder: " .. s.cwd
	end
	if s.path and s.path ~= "" then
		lines[#lines + 1] = "- Transcript: " .. s.path
	end
	lines[#lines + 1] = 'Read its transcript via `plugins["agent-sessions"].transcript(agent, path)` if helpful, then summarize where it left off and ask how I want to proceed.'
	cx:ask_carly(table.concat(lines, "\n"))
end

local function sync_live_agents_now(cx: WindowCx)
	local snapshot: { [string]: any } = {}
	local ok_a, agents = pcall(function() return cx.agents:list() end)
	if ok_a and type(agents) == "table" then
		for _, a in ipairs(agents) do
			if a.state ~= "exited" then
				local pinfo = cx.session:pane(a.pane)
				snapshot[tostring(a.pane)] = {
					pane = a.pane,
					cwd = normalize_path(a.cwd),
					program = (pinfo and pinfo.program) or "",
					command = type(a.command) == "string" and a.command or "",
					title = (pinfo and pinfo.title) or "",
					state = a.state or "idle",
				}
			end
		end
	end

	for _, p in ipairs(cx.session:panes()) do
		local key = tostring(p.pane)
		local is_exec_pane = p.kind == "terminal" or p.kind == "agent"
		if not snapshot[key] and is_exec_pane and not p.exited then
			local running_line = type(p.running) == "table" and type(p.running.line) == "string" and p.running.line or ""
			local ag = running_line ~= "" and program_to_agent(p.program, running_line) or nil
			if not ag and p.kind == "agent" then
				ag = program_to_agent(p.program, nil)
			end
			if ag then
				snapshot[key] = {
					pane = p.pane,
					cwd = normalize_path(p.cwd),
					program = p.program or ag,
					command = running_line,
					title = p.title or "",
					state = p.busy and "working" or "idle",
				}
			end
		end
	end

	local encoded = tern.json.encode(snapshot)
	reload_caches()
	cached_live = snapshot
	if encoded ~= cached_live_json then
		cached_live_json = encoded
		pcall(tern.kv.set, "live_agents", snapshot)
		tern.chrome.refresh()
		notify_manager_blocks(cx, "live-sync")
	end
end

local function schedule_live_sync()
	if sync_timer then
		sync_timer:cancel()
		sync_timer = nil
	end
	sync_timer = tern.timer(250, function(cx)
		sync_timer = nil
		if cx then
			sync_live_agents_now(cx)
		end
	end)
end

local function open_quick_resume_picker(cx: WindowCx, rows: { any })
	reload_caches()
	local live_map = compute_live_map(rows)
	local items: { PickItem } = {}
	local live_items: { PickItem } = {}
	local recent_items: { PickItem } = {}

	for _, s in ipairs(rows) do
		local title = display_title_of(s)
		local folder = short_cwd(s.cwd)
		local ago = format_ago(s.time)
		local live_pane = live_map[key_of(s)]
		local parts = { AGENT_LABEL[s.agent] or s.agent }
		if folder ~= "" then parts[#parts + 1] = folder end
		if ago ~= "" then parts[#parts + 1] = ago end
		if live_pane then parts[#parts + 1] = "live pane #" .. tostring(live_pane) end

		local item: PickItem = {
			label = cut_chars(title, 64),
			detail = table.concat(parts, " · "),
			group = live_pane and "Live" or "Recent",
			icon = agent_icon(s.agent),
			current = live_pane ~= nil,
			session = s,
			live_pane = live_pane,
		}
		if live_pane then
			live_items[#live_items + 1] = item
		else
			recent_items[#recent_items + 1] = item
		end
	end

	for _, it in ipairs(live_items) do items[#items + 1] = it end
	for _, it in ipairs(recent_items) do items[#items + 1] = it end

	if #items == 0 then
		cx:toast("info", "No agent sessions found")
		return
	end

	cx:pick({
		items = items,
		placeholder = "Quick resume agent session…",
		icon = "history",
		action = "resume",
	}):next(function(picked, _err, cx2)
		if not picked or not cx2 then return end
		if picked.live_pane then
			focus_pane(cx2, picked.live_pane)
		elseif picked.session then
			if picked.session.agent == "carly" then
				open_manager(cx2)
			else
				resume_session(cx2, picked.session)
			end
		end
	end)
end

local function quick_resume(cx: WindowCx)
	reload_caches()
	if #cached_recent > 0 and cache_is_fresh() then
		open_quick_resume_picker(cx, cached_recent)
		return
	end
	cx:toast("info", "Scanning agent sessions…")
	recent_scan_running = true
	scan_recent_stream(RECENT_CACHE_MAX, nil, function(rows, err, cx2)
		recent_scan_running = false
		local use_cx = cx2 or cx
		if err or not rows then
			use_cx:toast("error", "Session scan failed", err or "unknown error")
			return
		end
		local top = persist_recent(rows)
		tern.chrome.refresh()
		open_quick_resume_picker(use_cx, top)
	end)
end

local function decode_link_payload(url: string): (string, any)
	local rest = url:sub(#LINK_PREFIX + 1)
	local action, query = rest:match("^([^?]+)%??(.*)$")
	action = action or ""
	query = query or ""
	local p_b64 = query:match("p=([^&]+)")
	if p_b64 then
		local okb, raw = pcall(tern.base64.decode, p_b64)
		if okb and raw then
			local okj, data = pcall(tern.json.decode, raw)
			if okj then return action, data end
		end
	end
	local pane_str = query:match("pane=(%d+)")
	if pane_str then
		return action, { pane = tonumber(pane_str) }
	end
	return action, {}
end

tern.route.link(function(link, cx)
	if link.url:sub(1, #LINK_PREFIX) ~= LINK_PREFIX then
		return nil
	end
	local action, data = decode_link_payload(link.url)
	if type(data) ~= "table" then data = {} end

	if action == "resume" then
		resume_session(cx, data, data.bypass, data.mode)
	elseif action == "copy_cmd" then
		local bypass = if data.bypass ~= nil then data.bypass else bypass_enabled()
		local mode = normalize_resume_mode(data.mode)
		local cmd = resume_cmd(data.agent or "", data.id or "", bypass, mode)
		if cmd then
			local cwd = normalize_path(data.cwd)
			local prefix = ""
			if cwd ~= "" then
				local shell = ""
				pcall(function() shell = tostring(cx.settings:get("shell") or "") end)
				prefix = shell_quote_dir(shell, cwd) .. "\n"
			end
			cx:copy(prefix .. cmd)
			cx:toast("info", mode == "tui" and "Copied TUI resume command" or "Copied resume command", cmd)
		elseif data.path and data.path ~= "" then
			cx:copy(data.path)
			cx:toast("info", "Copied transcript path", data.path)
		end
	elseif action == "focus" then
		if type(data.pane) == "number" then
			focus_pane(cx, data.pane)
		end
	elseif action == "prompt_rename" then
		local k = key_of(data)
		local map = kv_table("aliases_tags")
		local cur = type(map[k]) == "table" and map[k] or { alias = "", tags = {} }
		cx:prompt({
			value = cur.alias or "",
			placeholder = "Custom session name (empty to clear)",
			icon = "pen",
			action = "save",
		}):next(function(line, _err, cx2)
			if line == nil or not cx2 then return end
			local latest = kv_table("aliases_tags")
			local entry = type(latest[k]) == "table" and latest[k] or { alias = "", tags = {} }
			local cleaned = trim(line)
			local cur_tags = type(entry.tags) == "table" and entry.tags or {}
			if cleaned == "" and #cur_tags == 0 then
				latest[k] = nil
			else
				latest[k] = { alias = cleaned, tags = tern.json.array(cur_tags) }
			end
			pcall(tern.kv.set, "aliases_tags", latest)
			cached_aliases_tags = latest
			notify_manager_blocks(cx2, "kv-sync")
			tern.chrome.refresh()
		end)
	elseif action == "prompt_tags" then
		local k = key_of(data)
		local map = kv_table("aliases_tags")
		local cur = type(map[k]) == "table" and map[k] or { alias = "", tags = {} }
		local cur_tags = type(cur.tags) == "table" and cur.tags or {}
		cx:prompt({
			value = table.concat(cur_tags, ", "),
			placeholder = "tag1, tag2",
			icon = "tag",
			action = "save",
		}):next(function(line, _err, cx2)
			if line == nil or not cx2 then return end
			local parsed, seen = {}, {}
			for part in line:gmatch("[^,]+") do
				local tag = trim(part)
				if tag ~= "" and not seen[tag] then
					seen[tag] = true
					parsed[#parsed + 1] = tag
				end
			end
			local latest = kv_table("aliases_tags")
			local entry = type(latest[k]) == "table" and latest[k] or { alias = "", tags = {} }
			local alias = type(entry.alias) == "string" and trim(entry.alias) or ""
			if alias == "" and #parsed == 0 then
				latest[k] = nil
			else
				latest[k] = { alias = alias, tags = tern.json.array(parsed) }
			end
			pcall(tern.kv.set, "aliases_tags", latest)
			cached_aliases_tags = latest
			notify_manager_blocks(cx2, "kv-sync")
			tern.chrome.refresh()
		end)
	elseif action == "carly" then
		handoff_to_carly(cx, data)
	end

	return { handled = true }
end)

tern.command({
	id = "open",
	title = "Agent sessions",
	icon = "history",
	group = "Agents",
	run = function(cx)
		open_manager(cx)
	end,
})

tern.command({
	id = "quick-resume",
	title = "Quick resume agent session",
	icon = "play",
	group = "Agents",
	run = function(cx)
		quick_resume(cx)
	end,
})

tern.on("window_start", function(cx)
	reload_caches()
	sync_live_agents_now(cx)
	tern.chrome.refresh()
	if not cache_is_fresh() then
		schedule_recent_refresh()
	end
end)

-- window_start does not rerun after a plugin reload; refresh the window-side views once.
tern.timer(1200, function(cx)
	reload_caches()
	if not cache_is_fresh() then
		schedule_recent_refresh()
	end
	if cx then
		sync_live_agents_now(cx)
	end
	tern.chrome.refresh()
end)

tern.on("unload", function()
	for pid, child in pairs(active_scan_children) do
		pcall(function()
			child:kill("terminate")
		end)
		active_scan_children[pid] = nil
	end
	recent_scan_running = false
	if recent_refresh_timer then
		pcall(function()
			recent_refresh_timer:cancel()
		end)
		recent_refresh_timer = nil
	end
	if sync_timer then
		pcall(function()
			sync_timer:cancel()
		end)
		sync_timer = nil
	end
end)

tern.on("agent_state", function(_ev, _cx)
	schedule_live_sync()
end)

tern.on("agent_finished", function(_ev, _cx)
	schedule_live_sync()
	schedule_recent_refresh()
end)

tern.on("pane_created", function(_ev, _cx)
	schedule_live_sync()
end)

tern.on("pane_closed", function(_ev, _cx)
	schedule_live_sync()
end)

tern.on("focus", function(ev, cx)
	local info = cx.session:pane(ev.pane)
	if info then
		if info.block == BLOCK_KIND then
			reload_caches()
			tern.chrome.refresh()
		elseif info.cwd and info.cwd ~= "" then
			pcall(tern.kv.set, "focused_cwd", normalize_path(info.cwd))
		end
	end
end)

tern.chrome.widget("recent", {
	name = "Agent Sessions",
	description = "Active agents and latest coding sessions with 1-click resume",
	icon = "history",
	styles = { "text" },
	render = function(_pane)
		reload_caches()
		local active = 0
		for _ in pairs(cached_live) do active += 1 end
		local total = #cached_recent
		local live_map = compute_live_map(cached_recent)

		local card: { WidgetCardRow } = {}
		local limit = math.min(total, 6)
		for i = 1, limit do
			local s = cached_recent[i]
			local k = key_of(s)
			local live_pane = live_map[k]
			local ago = format_ago(s.time)
			local title = cut_chars(display_title_of(s), 42)
			local line = ago ~= "" and (title .. " · " .. ago) or title
			local btn_id = live_pane and "focus" or ((s.agent == "carly") and "open" or "resume")
			local btn_label = live_pane and "Focus" or ((s.agent == "carly") and "Open" or "Resume")
			card[#card + 1] = {
				id = "k:" .. k,
				label = AGENT_LABEL[s.agent] or s.agent,
				text = line,
				tone = live_pane and "accent" or nil,
				actions = { { id = btn_id, label = btn_label } },
			}
		end

		local text
		if active > 0 and total > 0 then
			text = tostring(active) .. " live · " .. tostring(total)
		elseif active > 0 then
			text = tostring(active) .. " live"
		elseif total > 0 then
			text = tostring(total)
		else
			text = "Sessions"
		end

		return {
			text = text,
			tone = active > 0 and "accent" or nil,
			command = "plugin.agent-sessions.open",
			card = #card > 0 and card or nil,
		}
	end,
})

tern.on("widget_action", function(ev, cx)
	if ev.widget ~= "recent" then return false end
	reload_caches()
	local target_key = (ev.row or ""):match("^k:(.+)$")
	local s: any = nil
	if target_key then
		for _, item in ipairs(cached_recent) do
			if key_of(item) == target_key then
				s = item
				break
			end
		end
	end
	if not s then
		open_manager(cx)
		return true
	end
	if ev.act == "focus" then
		local live_pane = compute_live_map(cached_recent)[key_of(s)]
		if live_pane then
			focus_pane(cx, live_pane)
		else
			resume_session(cx, s)
		end
	elseif ev.act == "resume" then
		resume_session(cx, s)
	else
		open_manager(cx)
	end
	return true
end)

local function enrich_session(s: any): { [string]: any }
	local entry = cached_aliases_tags[key_of(s)]
	local alias = (type(entry) == "table" and type(entry.alias) == "string" and trim(entry.alias) ~= "") and trim(entry.alias) or nil
	local tags = (type(entry) == "table" and type(entry.tags) == "table") and entry.tags or {}
	return {
		agent = s.agent or "",
		id = s.id or "",
		title = s.title or "",
		alias = alias,
		tags = tern.json.array(tags),
		cwd = s.cwd or "",
		path = s.path or "",
		time = s.time or 0,
	}
end

tern.carly.context(function(_cx)
	reload_caches()
	local active_names = {}
	for _, info in pairs(cached_live) do
		if type(info) == "table" then
			local ag = program_to_agent(info.program, info.command) or info.program or "agent"
			local dir = short_cwd(info.cwd)
			active_names[#active_names + 1] = dir ~= "" and (ag .. "@" .. dir) or ag
		end
	end
	local msg = "Agent Sessions: " .. tostring(#cached_recent) .. " cached recent sessions"
	if #active_names > 0 then
		msg ..= "; " .. tostring(#active_names) .. " live (" .. table.concat(active_names, ", ") .. ")"
	end
	msg ..= ". Exports: recent(limit?), search(query, agent?), transcript(agent, path)."
	if #msg > 400 then
		msg = msg:sub(1, 397) .. "..."
	end
	return msg
end)

tern.carly.export("recent", {
	sig = "(limit: number?) -> { { agent: string, id: string, title: string, alias: string?, tags: { string }, cwd: string, path: string, time: number } }",
	doc = "List recent agent sessions across Claude Code, Antigravity, omp, Pi and Carly, newest first.",
}, function(limit, _cx, call)
	local n = (type(limit) == "number" and limit > 0) and math.min(math.floor(limit), 100) or 20
	reload_caches()
	if #cached_recent > 0 and n <= #cached_recent and cache_is_fresh() then
		local out = {}
		for i = 1, math.min(n, #cached_recent) do
			out[i] = enrich_session(cached_recent[i])
		end
		return tern.json.array(out)
	end
	scan_recent_stream(n, nil, function(rows, err, _cx)
		if call.cancelled then return end
		if err or not rows then
			call:fail("scan failed: " .. (err or "unknown error"))
			return
		end
		reload_caches()
		local out = {}
		for i = 1, math.min(n, #rows) do
			out[i] = enrich_session(rows[i])
		end
		call:reply(tern.json.array(out))
	end)
	return call:wait(30000)
end)

tern.carly.export("search", {
	sig = "(query: string, agent: string?) -> { { agent: string, id: string, title: string, alias: string?, tags: { string }, cwd: string, path: string, time: number } }",
	doc = "Search agent sessions by title, alias, folder path or tag, optionally filtered by agent.",
}, function(query, agent, _cx, call)
	local q = trim(type(query) == "string" and query or ""):lower()
	local ag = (type(agent) == "string" and trim(agent) ~= "") and trim(agent):lower() or nil
	reload_caches()
	local function matches(s: any): boolean
		if ag and (s.agent or ""):lower() ~= ag then
			return false
		end
		if q == "" then
			return true
		end
		local en = enrich_session(s)
		local hay = ((en.alias or "") .. " " .. en.title .. " " .. en.cwd .. " " .. en.agent .. " " .. table.concat(en.tags, " ")):lower()
		for word in q:gmatch("%S+") do
			if not hay:find(word, 1, true) then
				return false
			end
		end
		return true
	end
	scan_recent_stream(40, matches, function(rows, err, _cx)
		if call.cancelled then return end
		if err or not rows then
			call:fail("scan failed: " .. (err or "unknown error"))
			return
		end
		local out = {}
		for _, s in ipairs(rows) do
			out[#out + 1] = enrich_session(s)
		end
		call:reply(tern.json.array(out))
	end)
	return call:wait(30000)
end)

tern.carly.export("transcript", {
	sig = "(agent: string, path: string) -> string",
	doc = "Read an agent session transcript rendered as Markdown (capped at 160 KB).",
}, function(agent, file_path, _cx, call)
	if type(agent) ~= "string" or trim(agent) == "" then
		error("agent is required")
	end
	if type(file_path) ~= "string" or trim(file_path) == "" then
		error("path is required")
	end
	tern.process.run(
		{ "node", DIR .. "/transcript.js", "--agent", trim(agent), "--path", file_path },
		{ timeout_ms = 25000 },
		function(r)
			if call.cancelled then return end
			if r.status ~= 0 then
				call:fail("transcript failed: " .. (r.stderr or ""):sub(1, 200))
				return
			end
			call:reply(r.stdout or "")
		end
	)
	return call:wait(30000)
end)
