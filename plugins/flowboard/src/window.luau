--!strict

local KIND = "flowboard.board"
local BOARD_NAMES = { "TODO.md", "TASKS.md", "BOARD.md", "KANBAN.md" }
local BOARD_NAME_SET: { [string]: boolean } = {
	["todo.md"] = true,
	["tasks.md"] = true,
	["board.md"] = true,
	["kanban.md"] = true,
}

type SummaryCard = {
	id: number,
	lane: string,
	text: string,
	raw_text: string?,
	due: string?,
	due_tone: string?,
	tags: { string }?,
}

type SummaryLane = {
	title: string,
	done: boolean,
	count: number,
}

type BoardSummary = {
	pane: number?,
	seq: number?,
	path: string,
	name: string?,
	dir: string?,
	open: number,
	done: number,
	overdue: number?,
	due_today: number?,
	updated_at: number?,
	lanes: { SummaryLane }?,
	top_cards: { SummaryCard }?,
}

local SYNC_INTERVAL_MS = 1500
local INSPECT_DELAY_MS = 250

local board_panes: { [number]: boolean } = {}
local pane_paths: { [number]: string } = {}
local sync_timer: TimerHandle? = nil
local pending_inspect_timer: TimerHandle? = nil
local pending_inspect_pane: number? = nil
local last_summary_sig: string = ""

local function trim(text: string): string
	return (text:match("^%s*(.-)%s*$")) or ""
end

local function utf8_truncate_bytes(text: string, max_bytes: number): string
	if max_bytes <= 0 then
		return ""
	end
	if #text <= max_bytes then
		return text
	end
	local cut = max_bytes
	while cut > 0 do
		local next_byte = text:byte(cut + 1)
		if next_byte == nil or next_byte < 0x80 or next_byte > 0xBF then
			break
		end
		cut -= 1
	end
	return text:sub(1, cut)
end

local function truncate(text: string, limit: number): string
	if limit <= 0 then
		return ""
	end
	local count = utf8.len(text)
	if count == nil then
		if #text <= limit then
			return text
		end
		if limit <= 3 then
			return utf8_truncate_bytes(text, limit)
		end
		return utf8_truncate_bytes(text, limit - 3) .. "..."
	end
	if count <= limit then
		return text
	end
	if limit <= 3 then
		local stop = utf8.offset(text, limit + 1)
		return if stop then text:sub(1, stop - 1) else text
	end
	local stop = utf8.offset(text, limit - 2)
	return (if stop then text:sub(1, stop - 1) else text) .. "..."
end

local function join(directory: string, name: string): string
	if directory == "" then
		return name
	end
	local last = directory:sub(-1)
	if last == "/" or last == "\\" then
		return directory .. name
	end
	local separator = if directory:find("\\", 1, true) then "\\" else "/"
	return directory .. separator .. name
end

local function basename(path: string): string
	local stripped = path:gsub("[\\/]+$", "")
	if stripped == "" then
		return path
	end
	return stripped:match("[^\\/]+$") or stripped
end

local function dirname(path: string): string
	if path == "" then
		return ""
	end
	if path == "/" or path:match("^[A-Za-z]:[\\/]?$") then
		return path
	end
	local stripped = path:gsub("[\\/]+$", "")
	local dir = stripped:match("^(.*)[\\/][^\\/]+$")
	if dir == nil then
		return ""
	end
	if dir == "" then
		return "/"
	end
	if dir:match("^[A-Za-z]:$") then
		local sep = if path:find("\\", 1, true) then "\\" else "/"
		return dir .. sep
	end
	return dir
end

local function clean_display_path(path: string): string
	local prefix8 = path:sub(1, 8):upper()
	if prefix8 == "\\\\?\\UNC\\" then
		return "\\\\" .. path:sub(9)
	elseif prefix8 == "//?/UNC/" then
		return "//" .. path:sub(9)
	end
	local prefix4 = path:sub(1, 4)
	if prefix4 == "\\\\?\\" or prefix4 == "//?/" then
		return path:sub(5)
	end
	return path
end

local function normalize_path(path: string): string
	return clean_display_path(path):gsub("\\", "/"):lower()
end

local function display_board_name(summary: BoardSummary): string
	if summary.name and summary.name ~= "" then
		return clean_display_path(summary.name)
	end
	return basename(clean_display_path(summary.path))
end

local function read_summary(): BoardSummary?
	local ok, val = pcall(tern.kv.get, "board_summary")
	if not ok or type(val) ~= "table" or type(val.path) ~= "string" then
		return nil
	end
	return val :: BoardSummary
end

local function today_iso(): string?
	local ok, result = pcall(os.date, "%Y-%m-%d")
	if ok and type(result) == "string" and result:match("^%d%d%d%d%-%d%d%-%d%d$") then
		return result
	end
	return nil
end

local function compute_due_tone(due: string?, done: boolean): string?
	if due == nil then
		return nil
	end
	if done then
		return "muted"
	end
	local today = today_iso()
	if today == nil then
		return "muted"
	end
	if due < today then
		return "error"
	elseif due == today then
		return "warning"
	end
	return "muted"
end

local function summary_signature(summary: BoardSummary): string
	if type(summary.seq) == "number" then
		return "seq:" .. tostring(summary.seq)
	end
	return tostring(summary.updated_at or 0)
		.. ":" .. tostring(summary.open or 0)
		.. ":" .. tostring(summary.done or 0)
		.. ":" .. summary.path
end

local function publish_summary_from_snapshot(snap: BoardSnapshot, pane_id: number?)
	local prev = read_summary()
	local prev_seq = if prev and type(prev.seq) == "number" then prev.seq else 0
	local seq = math.max(math.floor(tern.now()), prev_seq + 1)
	local lanes_info: { SummaryLane } = {}
	local candidates: { { rank: number, lane: string, text: string, due: string?, due_tone: string?, tags: { string } } } = {}
	local open_count, done_count, overdue_count, due_today_count = 0, 0, 0, 0
	local order = 0

	for _, lane in ipairs(snap.lanes or {}) do
		local title = lane.title or "Untitled"
		local cards = lane.cards or {}
		table.insert(lanes_info, {
			title = title,
			done = lane.complete == true,
			count = #cards + (lane.more or 0),
		})
		for _, card in ipairs(cards) do
			if card.done then
				done_count += 1
			else
				open_count += 1
				local due = card.due
				local due_tone = compute_due_tone(due, false)
				if due_tone == "error" then
					overdue_count += 1
				elseif due_tone == "warning" then
					due_today_count += 1
				end
				order += 1
				local rank = order
				if due_tone == "error" then
					rank -= 100000
				elseif due_tone == "warning" then
					rank -= 50000
				elseif due ~= nil then
					rank -= 10000
				end
				table.insert(candidates, {
					rank = rank,
					lane = title,
					text = card.text,
					due = due,
					due_tone = due_tone,
					tags = card.tags or {},
				})
			end
		end
	end

	table.sort(candidates, function(a, b)
		return a.rank < b.rank
	end)
	local top_cards: { SummaryCard } = {}
	for i = 1, math.min(8, #candidates) do
		local entry = candidates[i]
		table.insert(top_cards, {
			id = i,
			lane = entry.lane,
			text = entry.text,
			raw_text = entry.text,
			due = entry.due,
			due_tone = entry.due_tone,
			tags = tern.json.array(entry.tags),
		})
	end

	local ok_time, now = pcall(os.time)
	local display_path = clean_display_path(snap.path)
	local next_summary: BoardSummary = {
		pane = pane_id,
		seq = seq,
		path = snap.path,
		name = basename(display_path),
		dir = dirname(display_path),
		open = if type(snap.open) == "number" then snap.open else open_count,
		done = if type(snap.done) == "number" then snap.done else done_count,
		overdue = overdue_count,
		due_today = due_today_count,
		updated_at = if ok_time then now else 0,
		lanes = tern.json.array(lanes_info),
		top_cards = tern.json.array(top_cards),
	}
	pcall(tern.kv.set, "board_summary", next_summary)
	last_summary_sig = summary_signature(next_summary)
end

local function refresh_summary_from_board(cx: WindowCx, board_path: string, on_done: (() -> ())?)
	cx.board:read(board_path, { rows = 500 }):next(function(snap, err, _cx_after)
		if not err and snap then
			publish_summary_from_snapshot(snap, nil)
		end
		tern.chrome.refresh()
		if on_done then
			on_done()
		end
	end)
end

local function url_decode(text: string): string
	local spaced = text:gsub("%+", " ")
	return (spaced:gsub("%%(%x%x)", function(hex: string)
		local byte = tonumber(hex, 16)
		return if byte then string.char(byte) else ""
	end))
end

local function parse_query(url: string): { [string]: string }
	local params: { [string]: string } = {}
	local query = url:match("%?(.*)$")
	if not query then
		return params
	end
	for pair in query:gmatch("[^&]+") do
		local k, v = pair:match("^([^=]+)=(.*)$")
		if k then
			params[url_decode(k)] = url_decode(v or "")
		end
	end
	return params
end

local function has_board_panes(): boolean
	return next(board_panes) ~= nil
end

local function stop_sync()
	if sync_timer then
		pcall(function()
			sync_timer:cancel()
		end)
		sync_timer = nil
	end
end

local function cancel_pending_inspect()
	if pending_inspect_timer then
		pcall(function()
			pending_inspect_timer:cancel()
		end)
		pending_inspect_timer = nil
	end
	pending_inspect_pane = nil
end

local schedule_sync: () -> ()

local function sync_once(cx: WindowCx?)
	sync_timer = nil
	if cx == nil then
		return
	end
	local live: { [number]: boolean } = {}
	for _, pane in cx.session:panes() do
		if pane.block == KIND then
			live[pane.pane] = true
			board_panes[pane.pane] = true
		end
	end
	for pane_id in board_panes do
		if not live[pane_id] then
			board_panes[pane_id] = nil
			pane_paths[pane_id] = nil
		end
	end
	for pane_id in pane_paths do
		if not live[pane_id] then
			pane_paths[pane_id] = nil
		end
	end
	local summary = read_summary()
	if summary then
		local summary_pane = summary.pane
		if type(summary_pane) == "number" and live[summary_pane] and summary.path ~= "" then
			pane_paths[summary_pane] = summary.path
		end
		local sig = summary_signature(summary)
		if sig ~= last_summary_sig then
			last_summary_sig = sig
			tern.chrome.refresh()
		end
	end
	if has_board_panes() then
		schedule_sync()
	end
end

schedule_sync = function()
	if sync_timer ~= nil or not has_board_panes() then
		return
	end
	sync_timer = tern.timer(SYNC_INTERVAL_MS, sync_once)
end

local function scan_panes(cx: WindowCx)
	board_panes = {}
	for _, pane in cx.session:panes() do
		if pane.block == KIND then
			board_panes[pane.pane] = true
		end
	end
	for pane_id in pane_paths do
		if not board_panes[pane_id] then
			pane_paths[pane_id] = nil
		end
	end
	local summary = read_summary()
	if summary then
		local summary_pane = summary.pane
		if type(summary_pane) == "number" and board_panes[summary_pane] and summary.path ~= "" then
			pane_paths[summary_pane] = summary.path
		end
	end
	if has_board_panes() then
		schedule_sync()
	else
		stop_sync()
	end
end

tern.on("window_start", function(cx: WindowCx)
	scan_panes(cx)
end)

-- window_start does not rerun after a plugin reload; catch panes that survived it.
tern.timer(1000, function(cx)
	if cx and not has_board_panes() then
		scan_panes(cx)
	end
end)

tern.on("pane_created", function(ev: PaneLifecycleEvent, cx: WindowCx)
	local info = cx.session:pane(ev.pane)
	if info and info.block == KIND then
		board_panes[ev.pane] = true
		schedule_sync()
	end
end)

tern.on("pane_closed", function(ev: PaneLifecycleEvent, _cx: WindowCx)
	board_panes[ev.pane] = nil
	pane_paths[ev.pane] = nil
	if pending_inspect_pane == ev.pane then
		cancel_pending_inspect()
	end
	if not has_board_panes() then
		stop_sync()
	end
end)

tern.on("focus", function(ev: FocusEvent, cx: WindowCx)
	local info = cx.session:pane(ev.pane)
	if info and info.block == KIND then
		board_panes[ev.pane] = true
		schedule_sync()
		tern.chrome.refresh()
	end
end)

tern.on("unload", function()
	stop_sync()
	cancel_pending_inspect()
end)

local function notify_board_panes(cx: WindowCx, act: string, value: any?)
	for _, pane in cx.session:panes() do
		if pane.block == KIND then
			pcall(function()
				cx.session:event(pane.pane, { ev = "action", act = act, value = value })
			end)
		end
	end
end

local function find_summary_flowboard_pane(cx: WindowCx, summary: BoardSummary): number?
	local pane_id = summary.pane
	if type(pane_id) ~= "number" then
		return nil
	end
	local info = cx.session:pane(pane_id)
	if info and info.block == KIND then
		return info.pane
	end
	return nil
end

local function has_matching_flowboard_pane(cx: WindowCx, target_path: string): boolean
	local summary = read_summary()
	if summary == nil or normalize_path(summary.path) ~= normalize_path(target_path) then
		return false
	end
	return find_summary_flowboard_pane(cx, summary) ~= nil
end

local function is_local_host(cx: WindowCx, host_name: string?): boolean
	local ok_cur, cur = pcall(function()
		return cx.hosts:current()
	end)
	local current_is_local = ok_cur and cur ~= nil and cur.kind == "local"
	if host_name == nil or host_name == "" then
		return current_is_local
	end
	if host_name:lower() == "local" then
		return true
	end
	local ok_list, list = pcall(function()
		return cx.hosts:list()
	end)
	if ok_list and type(list) == "table" then
		for _, host in ipairs(list) do
			if host.name == host_name then
				return host.kind == "local"
			end
		end
	end
	return false
end

local function is_within_dir(norm_cwd: string, bdir: string): boolean
	if bdir == "" then
		return false
	end
	if bdir == norm_cwd then
		return true
	end
	if norm_cwd:sub(1, #bdir) ~= bdir then
		return false
	end
	return bdir:sub(-1) == "/" or norm_cwd:sub(#bdir + 1, #bdir + 1) == "/"
end

local function open_path(cx: WindowCx, path: string, how: How): number?
	local pane = cx:new_block(KIND, { path }, how)
	if pane == nil then
		cx:toast("error", "Flow Board", "Flow Board isn't loaded on this host.")
		return nil
	end
	board_panes[pane] = true
	pane_paths[pane] = path
	schedule_sync()
	return pane
end

local function board_title_name(title: string?): string?
	if title == nil or title == "" then
		return nil
	end
	local name = title:match("^(.-)%s·%sFlow Board$")
	if name and name ~= "" then
		return name
	end
	return nil
end

local function pick_best_board(
	boards: { { path: string, pane: number?, open: boolean } },
	focused_cwd: string?,
	summary: BoardSummary?
): string?
	if focused_cwd and focused_cwd ~= "" then
		local norm_cwd = normalize_path(focused_cwd)
		for _, b in ipairs(boards) do
			local bdir = normalize_path(dirname(b.path))
			if is_within_dir(norm_cwd, bdir) then
				return b.path
			end
		end
	end
	for _, b in ipairs(boards) do
		if b.open then
			return b.path
		end
	end
	if #boards > 0 then
		return boards[1].path
	end
	if summary and summary.path ~= "" then
		return summary.path
	end
	return nil
end

local function open_board(cx: WindowCx, how: How)
	local focused = cx.session:focused()
	local info = focused and cx.session:pane(focused)
	local summary = read_summary()

	if info and info.kind == "board" and info.path and info.path ~= "" then
		open_path(cx, info.path, how)
		return
	end

	local focused_flowboard_pane: number? = nil
	local focused_board_name: string? = nil
	if info and info.block == KIND then
		if how ~= "tab" then
			cx.layout:focus(info.pane)
			return
		end
		if info.path and info.path ~= "" then
			open_path(cx, info.path, how)
			return
		end
		if summary and summary.pane == info.pane and summary.path ~= "" then
			pane_paths[info.pane] = summary.path
			open_path(cx, summary.path, how)
			return
		end
		local known_path = pane_paths[info.pane]
		if known_path and known_path ~= "" then
			open_path(cx, known_path, how)
			return
		end
		focused_flowboard_pane = info.pane
		focused_board_name = board_title_name(info.title)
	end

	local focused_cwd = info and info.cwd
	local focused_path = info and info.path
	cx.board:boards():next(function(boards, _err, fresh_cx)
		if fresh_cx == nil then
			return
		end
		local list = boards or {}
		if focused_flowboard_pane ~= nil then
			for _, b in ipairs(list) do
				if b.pane == focused_flowboard_pane then
					open_path(fresh_cx, b.path, how)
					return
				end
			end
		end
		if focused_path and focused_path ~= "" then
			local norm = normalize_path(focused_path)
			for _, b in ipairs(list) do
				if normalize_path(b.path) == norm then
					open_path(fresh_cx, b.path, how)
					return
				end
			end
		end
		if focused_board_name ~= nil then
			local target_name = focused_board_name:lower()
			if focused_cwd and focused_cwd ~= "" then
				local norm_cwd = normalize_path(focused_cwd)
				for _, b in ipairs(list) do
					local bdir = normalize_path(dirname(b.path))
					if is_within_dir(norm_cwd, bdir) and basename(clean_display_path(b.path)):lower() == target_name then
						open_path(fresh_cx, b.path, how)
						return
					end
				end
			end
			for _, b in ipairs(list) do
				if basename(clean_display_path(b.path)):lower() == target_name then
					open_path(fresh_cx, b.path, how)
					return
				end
			end
		end
		local chosen = pick_best_board(list, focused_cwd, summary)
		if chosen then
			open_path(fresh_cx, chosen, how)
			return
		end
		if focused_cwd and focused_cwd ~= "" then
			if is_local_host(fresh_cx, nil) then
				for _, name in ipairs(BOARD_NAMES) do
					local candidate = join(focused_cwd, name)
					if tern.fs.exists(candidate) then
						open_path(fresh_cx, candidate, how)
						return
					end
				end
			end
			open_path(fresh_cx, join(focused_cwd, "TODO.md"), how)
			return
		end
		fresh_cx:toast("info", "Flow Board", "No Markdown board found in the current workspace.")
	end)
end

local function quick_add_flow(cx: WindowCx, preferred_path: string?)
	local focused = cx.session:focused()
	local info = focused and cx.session:pane(focused)
	local focused_cwd = info and info.cwd
	local summary = read_summary()

	local function with_board(target_path: string, cx1: WindowCx)
		cx1.board:read(target_path):next(function(snap, err, cx2)
			if cx2 == nil then
				return
			end
			local lane_items: { PickItem } = {}
			local lanes = snap and snap.lanes or {}
			if #lanes > 0 then
				for _, lane in ipairs(lanes) do
					local title = lane.title or "Untitled"
					table.insert(lane_items, {
						label = title,
						detail = tostring(#lane.cards) .. " cards",
						icon = if lane.complete then "check" else "kanban",
					})
				end
			elseif err then
				cx2:toast("error", "Flow Board", tostring(err))
				return
			elseif summary and summary.path and normalize_path(summary.path) == normalize_path(target_path)
				and summary.lanes and #summary.lanes > 0 then
				for _, lane in ipairs(summary.lanes) do
					table.insert(lane_items, {
						label = lane.title,
						detail = tostring(lane.count) .. " cards",
						icon = if lane.done then "check" else "kanban",
					})
				end
			else
				cx2:toast("info", "Flow Board", "Board has no lanes yet. Open it to create default lanes.")
				return
			end
			cx2:pick({
				items = lane_items,
				placeholder = "Add card to lane in " .. basename(clean_display_path(target_path)),
				icon = "kanban",
				action = "choose lane",
			}):next(function(picked, _pick_err, cx3)
				if cx3 == nil or picked == nil then
					return
				end
				local lane_title = picked.label
				cx3:prompt({
					placeholder = "Card title (supports #tags and due:YYYY-MM-DD)",
					icon = "plus",
					action = "add card",
				}):next(function(text, _prompt_err, cx4)
					if cx4 == nil or text == nil then
						return
					end
					local clean = trim(text)
					if clean == "" then
						return
					end
					cx4.board:add(target_path, { lane = lane_title, text = clean }):next(function(_id, add_err, cx5)
						if cx5 == nil then
							return
						end
						if add_err then
							cx5:toast("error", "Flow Board", tostring(add_err))
							return
						end
						cx5:toast("success", "Card added", lane_title .. " · " .. clean)
						notify_board_panes(cx5, "reload_external", nil)
						if not has_matching_flowboard_pane(cx5, target_path) then
							refresh_summary_from_board(cx5, target_path, nil)
						else
							tern.chrome.refresh()
						end
					end)
				end)
			end)
		end)
	end

	if preferred_path and preferred_path ~= "" then
		with_board(preferred_path, cx)
		return
	end

	cx.board:boards():next(function(boards, _err, cx1)
		if cx1 == nil then
			return
		end
		local list = boards or {}
		local target = pick_best_board(list, focused_cwd, summary)
		if target then
			with_board(target, cx1)
			return
		end
		cx1:toast("info", "Flow Board", "No Markdown task board found to add a card to.")
	end)
end

tern.command({
	id = "open",
	title = "Flow Board: Open board",
	icon = "kanban",
	group = "Flow Board",
	run = function(cx: WindowCx)
		open_board(cx, "beside")
	end,
})

tern.command({
	id = "open-tab",
	title = "Flow Board: Open board in a tab",
	icon = "kanban",
	group = "Flow Board",
	run = function(cx: WindowCx)
		open_board(cx, "tab")
	end,
})

tern.command({
	id = "quick-add",
	title = "Flow Board: Quick add card",
	icon = "plus",
	group = "Flow Board",
	run = function(cx: WindowCx)
		quick_add_flow(cx, nil)
	end,
})

tern.files.button({
	id = "open-board",
	title = "Open folder's Flow Board",
	icon = "kanban",
	run = function(files: FilesInfo, cx: WindowCx)
		for _, sel in ipairs(files.selection or {}) do
			local name = basename(sel):lower()
			if BOARD_NAME_SET[name] then
				open_path(cx, sel, "beside")
				return
			end
		end
		if files.root and files.root ~= "" then
			if is_local_host(cx, files.host) then
				for _, name in ipairs(BOARD_NAMES) do
					local candidate = join(files.root, name)
					if tern.fs.exists(candidate) then
						open_path(cx, candidate, "beside")
						return
					end
				end
			end
			open_path(cx, join(files.root, "TODO.md"), "beside")
			return
		end
		cx:toast("info", "Flow Board", "Open a folder in Files first.")
	end,
})

tern.route.link(function(link: LinkRequest, cx: WindowCx): RouteDecision?
	if not link.url:match("^tern%-flowboard://agent") then
		return nil
	end
	local params = parse_query(link.url)
	local title = trim(params.title or "")
	if title == "" then
		return { handled = true }
	end
	local path = params.path or ""
	local lane = params.lane or ""
	local body = trim(params.body or "")
	local cwd = params.cwd or ""
	local display_path = clean_display_path(path)
	if cwd == "" and display_path ~= "" then
		cwd = dirname(display_path)
	end
	if cwd == "" then
		local focused = cx.session:focused()
		local info = focused and cx.session:pane(focused)
		cwd = (info and info.cwd) or "~"
	end

	local lines: { string } = {
		"Work on this task from " .. (if display_path ~= "" then basename(display_path) else "the board") .. (if lane ~= "" then " (lane: " .. lane .. ")" else "") .. ":",
		"Task: " .. title,
	}
	if display_path ~= "" then
		table.insert(lines, "Board file: " .. display_path)
	end
	if body ~= "" then
		table.insert(lines, "")
		table.insert(lines, "Details:")
		table.insert(lines, body)
	end
	table.insert(lines, "")
	table.insert(lines, "Inspect the workspace, complete the task, and update the board file when done.")

	local prompt = table.concat(lines, "\n")
	local ok, err = pcall(function()
		cx.agents:start({
			prompt = prompt,
			cwd = cwd,
			how = "split",
		})
	end)
	if ok then
		cx:toast("info", "Flow Board", "Sent task to agent")
	else
		cx:toast("error", "Flow Board", "Failed to start agent: " .. tostring(err))
	end
	return { handled = true }
end)

tern.chrome.widget("progress", {
	name = "Flow Board",
	description = "Open/done task progress and quick actions for the active board",
	icon = "kanban",
	styles = { "text", "ring", "bar" },
	render = function(_pane: StatusPaneInfo?): WidgetView?
		local summary = read_summary()
		if summary == nil then
			return nil
		end
		local open = summary.open or 0
		local done = summary.done or 0
		local total = open + done
		local overdue = summary.overdue or 0
		local due_today = summary.due_today or 0
		local ratio = if total > 0 then done / total else 0
		local tone: string? = nil
		if overdue > 0 then
			tone = "error"
		elseif due_today > 0 then
			tone = "warning"
		elseif total > 0 and open == 0 then
			tone = "success"
		end

		local rows: { WidgetCardRow } = {
			{
				id = "board",
				label = truncate(display_board_name(summary), 40),
				text = tostring(open) .. " open · " .. tostring(done) .. " done"
					.. (if overdue > 0 then " · " .. tostring(overdue) .. " overdue" else ""),
				actions = {
					{ id = "open", label = "Open" },
					{ id = "add", label = "Add" },
				},
			},
		}
		for i, card in ipairs(summary.top_cards or {}) do
			if i > 6 then
				break
			end
			local row_tone: string? = nil
			if card.due_tone == "error" then
				row_tone = "error"
			elseif card.due_tone == "warning" then
				row_tone = "warn"
			end
			local due_suffix = if card.due then " (" .. card.due .. ")" else ""
			local label_text = truncate(card.lane or "", 28)
			local row_text = truncate((if card.text and card.text ~= "" then card.text else "(empty)") .. due_suffix, 120)
			table.insert(rows, {
				id = "card:" .. tostring(i),
				label = if label_text ~= "" then label_text else nil,
				text = row_text,
				tone = row_tone,
				actions = {
					{ id = "done", label = "Done" },
					{ id = "open", label = "Open" },
				},
			})
		end

		return {
			text = tostring(open) .. "/" .. tostring(total),
			value = ratio,
			tone = tone,
			command = "plugin.flowboard.open",
			card = rows,
		}
	end,
})

local function find_matching_summary_card_id(
	summary: BoardSummary,
	needle_lane: string,
	needle_raw: string,
	needle_text: string
): number?
	local cards = summary.top_cards
	if cards == nil then
		return nil
	end
	for _, c in ipairs(cards) do
		local c_raw = c.raw_text or c.text
		if c.lane == needle_lane and (c_raw == needle_raw or c.text == needle_text) then
			return c.id
		end
	end
	for _, c in ipairs(cards) do
		local c_raw = c.raw_text or c.text
		if c_raw == needle_raw or c.text == needle_text then
			return c.id
		end
	end
	return nil
end

local function schedule_deferred_inspect(pane_id: number, card: SummaryCard, had_live_pane: boolean)
	cancel_pending_inspect()
	local fallback_id: string? = if had_live_pane then tostring(card.id) else nil
	local needle_lane = card.lane
	local needle_raw = card.raw_text or card.text
	local needle_text = card.text
	pending_inspect_pane = pane_id
	pending_inspect_timer = tern.timer(INSPECT_DELAY_MS, function(timer_cx: WindowCx?)
		pending_inspect_timer = nil
		pending_inspect_pane = nil
		if timer_cx == nil then
			return
		end
		local info = timer_cx.session:pane(pane_id)
		if info == nil or info.block ~= KIND then
			return
		end
		local target_id: string? = fallback_id
		local latest = read_summary()
		if latest and latest.pane == pane_id then
			local matched = find_matching_summary_card_id(latest, needle_lane, needle_raw, needle_text)
			if matched ~= nil then
				target_id = tostring(matched)
			end
		end
		if target_id ~= nil then
			pcall(function()
				timer_cx.session:event(pane_id, { ev = "action", act = "inspect_card", value = target_id })
			end)
		end
	end)
end

tern.on("widget_action", function(ev: WidgetActionEvent, cx: WindowCx): boolean?
	if ev.widget ~= "progress" then
		return false
	end
	local summary = read_summary()
	if summary == nil then
		return true
	end
	if ev.row == "board" then
		if ev.act == "open" then
			local existing = find_summary_flowboard_pane(cx, summary)
			if existing then
				cx.layout:focus(existing)
			else
				open_path(cx, summary.path, "beside")
			end
			return true
		elseif ev.act == "add" then
			quick_add_flow(cx, summary.path)
			return true
		end
		return true
	end
	local idx_s = ev.row:match("^card:(%d+)$")
	if idx_s then
		local idx = tonumber(idx_s)
		local card = idx and summary.top_cards and summary.top_cards[idx]
		if card == nil then
			return true
		end
		if ev.act == "open" then
			local existing = find_summary_flowboard_pane(cx, summary)
			if existing then
				cx.layout:focus(existing)
				cx.session:event(existing, { ev = "action", act = "inspect_card", value = tostring(card.id) })
			else
				local created = open_path(cx, summary.path, "beside")
				if created ~= nil then
					schedule_deferred_inspect(created, card, type(summary.pane) == "number")
				end
			end
			return true
		elseif ev.act == "done" then
			local existing = find_summary_flowboard_pane(cx, summary)
			if existing then
				board_panes[existing] = true
				schedule_sync()
				cx.session:event(existing, { ev = "action", act = "complete_card", value = tostring(card.id) })
				return true
			end
			local needle = card.raw_text or card.text
			cx.board:read(summary.path, { rows = 500 }):next(function(snap, err, cx2)
				if cx2 == nil then
					return
				end
				if err or snap == nil then
					cx2:toast("error", "Flow Board", tostring(err or "Failed to read board"))
					return
				end
				local target_id: BoardId? = nil
				for _, lane in ipairs(snap.lanes or {}) do
					for _, c in ipairs(lane.cards or {}) do
						if not c.done and (c.text == needle or c.text == card.text) then
							target_id = c.id
							break
						end
					end
					if target_id then
						break
					end
				end
				if target_id == nil then
					cx2:toast("info", "Flow Board", "Card no longer found on disk.")
					return
				end
				cx2.board:check(target_id, true):next(function(_ok, check_err, cx3)
					if cx3 == nil then
						return
					end
					if check_err then
						cx3:toast("error", "Flow Board", tostring(check_err))
						return
					end
					cx3:toast("success", "Completed", card.text)
					notify_board_panes(cx3, "reload_external", nil)
					refresh_summary_from_board(cx3, summary.path, nil)
				end)
			end)
			return true
		end
	end
	return true
end)

tern.carly.context(function(_cx: WindowCx): string?
	local summary = read_summary()
	if summary == nil then
		return nil
	end
	local open = summary.open or 0
	local done = summary.done or 0
	local overdue = summary.overdue or 0
	local head = "Flow Board ("
		.. display_board_name(summary)
		.. "): "
		.. tostring(open)
		.. " open, "
		.. tostring(done)
		.. " done"
		.. (if overdue > 0 then " (" .. tostring(overdue) .. " overdue)" else "")
	local cards = summary.top_cards or {}
	if #cards == 0 then
		return truncate(head, 400)
	end
	local parts: { string } = {}
	for i, card in ipairs(cards) do
		if i > 4 then
			break
		end
		local label = "[" .. (card.lane or "") .. "] " .. (card.text or "")
		if card.due then
			label ..= " (due " .. card.due .. ")"
		end
		table.insert(parts, label)
	end
	return truncate(head .. ". Top: " .. table.concat(parts, "; "), 400)
end)

tern.carly.export("summary", {
	sig = "() -> {path: string?, name: string?, open: number, done: number, overdue: number, top_cards: {any}}",
	doc = "Return the latest Flow Board summary (counts and top open cards) from plugin KV.",
}, function(_cx: WindowCx, _call: ExportCall)
	local summary = read_summary()
	if summary == nil then
		return {
			open = 0,
			done = 0,
			overdue = 0,
			top_cards = tern.json.array(),
		}
	end
	return {
		path = summary.path,
		name = display_board_name(summary),
		open = summary.open or 0,
		done = summary.done or 0,
		overdue = summary.overdue or 0,
		top_cards = tern.json.array(summary.top_cards or {}),
	}
end)

tern.carly.export("list_boards", {
	sig = "() -> {{path: string, pane: number?, open: boolean}}",
	doc = "List open boards and Markdown task board files in local workspace folders.",
}, function(cx: WindowCx, call: ExportCall)
	cx.board:boards():next(function(boards, err, _fresh_cx)
		if call.cancelled then
			return
		end
		if err then
			call:fail(tostring(err))
			return
		end
		call:reply(tern.json.array(boards or {}))
	end)
	return call:wait(10000)
end)

tern.carly.export("quick_add", {
	sig = "(text: string, lane: string?, path: string?) -> {ok: boolean, path: string, lane: string, id: string?}",
	doc = "Add a card to a Markdown task board lane and refresh open Flow Board views.",
}, function(text: any, lane: any, path: any, cx: WindowCx, call: ExportCall)
	if type(text) ~= "string" or trim(text) == "" then
		error("text must be a non-empty string")
	end
	local card_text = trim(text)
	local requested_lane = if type(lane) == "string" and trim(lane) ~= "" then trim(lane) else nil
	local requested_path = if type(path) == "string" and trim(path) ~= "" then trim(path) else nil

	local function add_to_board(target_path: string, fresh_cx: WindowCx)
		local function do_add(target_lane: string, cx_add: WindowCx)
			cx_add.board:add(target_path, { lane = target_lane, text = card_text }):next(function(card_id, add_err, cx_done)
				if call.cancelled then
					return
				end
				if add_err then
					call:fail(tostring(add_err))
					return
				end
				local function reply_ok()
					if not call.cancelled then
						call:reply({
							ok = true,
							path = target_path,
							lane = target_lane,
							id = card_id,
						})
					end
				end
				if cx_done then
					notify_board_panes(cx_done, "reload_external", nil)
					if not has_matching_flowboard_pane(cx_done, target_path) then
						refresh_summary_from_board(cx_done, target_path, reply_ok)
						return
					end
					tern.chrome.refresh()
				end
				reply_ok()
			end)
		end

		if requested_lane then
			do_add(requested_lane, fresh_cx)
			return
		end
		fresh_cx.board:read(target_path):next(function(snap, read_err, cx_read)
			if call.cancelled then
				return
			end
			if read_err or snap == nil or not snap.lanes or #snap.lanes == 0 then
				call:fail(tostring(read_err or "Board has no lanes"))
				return
			end
			local default_lane: string? = nil
			for _, candidate in ipairs(snap.lanes) do
				if not candidate.complete and candidate.title and candidate.title ~= "" then
					default_lane = candidate.title
					break
				end
			end
			default_lane = default_lane or snap.lanes[1].title or "Todo"
			if cx_read then
				do_add(default_lane, cx_read)
			else
				call:fail("Window context unavailable")
			end
		end)
	end

	if requested_path then
		add_to_board(requested_path, cx)
		return call:wait(15000)
	end

	local summary = read_summary()
	local focused = cx.session:focused()
	local info = focused and cx.session:pane(focused)
	local focused_cwd = info and info.cwd

	cx.board:boards():next(function(boards, err, fresh_cx)
		if call.cancelled then
			return
		end
		if err or fresh_cx == nil then
			call:fail(tostring(err or "Unable to list boards"))
			return
		end
		local chosen = pick_best_board(boards or {}, focused_cwd, summary)
		if not chosen then
			call:fail("No board found; pass an explicit path")
			return
		end
		add_to_board(chosen, fresh_cx)
	end)
	return call:wait(15000)
end)
