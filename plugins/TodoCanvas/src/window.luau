--!strict

local BOARD_NAMES = { "TODO.md", "TASKS.md", "BOARD.md", "KANBAN.md" }
local BOARD_NAME_SET: { [string]: boolean } = {
	["todo.md"] = true,
	["tasks.md"] = true,
	["board.md"] = true,
	["kanban.md"] = true,
}

type PendingOpen = {
	path: string?,
	how: string,
}

local server_child: Child? = nil
local server_port: number? = nil
local server_token: string? = nil
local server_starting = false
local server_start_seq = 0
local pending_opens: { PendingOpen } = {}
local last_browser_block: number? = nil
do
	local ok, saved = pcall(tern.kv.get, "last_browser_block")
	if ok and type(saved) == "number" then
		last_browser_block = saved
	end
end

local function trim(text: string): string
	return (text:match("^%s*(.-)%s*$")) or ""
end

local function join(directory: string, name: string): string
	if directory == "" then
		return name
	end
	local last = directory:sub(-1)
	if last == "/" or last == "\\" then
		return directory .. name
	end
	local sep = if directory:find("\\", 1, true) then "\\" else "/"
	return directory .. sep .. name
end

local function basename(path: string): string
	local stripped = path:gsub("[\\/]+$", "")
	if stripped == "" then
		return path
	end
	return stripped:match("[^\\/]+$") or stripped
end

local function expand_home(raw: string): string
	local path = trim(raw)
	if path == "~" or path:sub(1, 2) == "~/" or path:sub(1, 2) == "~\\" then
		local home = tern.getenv("USERPROFILE") or tern.getenv("HOME") or ""
		if home ~= "" then
			return if path == "~" then home else join(home, path:sub(3))
		end
	end
	return path
end

local function url_encode(text: string): string
	return (text:gsub("([^%w%-_%.~])", function(ch: string)
		return string.format("%%%02X", string.byte(ch))
	end))
end

local function save_last_path(path: string?)
	if type(path) == "string" and path ~= "" then
		pcall(tern.kv.set, "last_todo_path", path)
	end
end

local function save_browser_block(id: number?)
	last_browser_block = id
	pcall(tern.kv.set, "last_browser_block", id)
end

local function read_last_path(): string?
	local ok, val = pcall(tern.kv.get, "last_todo_path")
	if ok and type(val) == "string" and val ~= "" then
		local path = expand_home(val)
		if tern.fs.exists(path) then
			return path
		end
	end
	return nil
end

local function try_read_server_info(): boolean
	if server_port ~= nil and server_token ~= nil then
		return true
	end
	local info_path = join(tern.plugin.data, "server-info.json")
	if not tern.fs.exists(info_path) then
		return false
	end
	local ok_read, raw = pcall(tern.fs.read, info_path, 4096)
	if not ok_read or type(raw) ~= "string" then
		return false
	end
	local ok_dec, info = pcall(tern.json.decode, raw)
	if ok_dec and type(info) == "table" and type(info.port) == "number" and type(info.token) == "string" then
		server_port = info.port
		server_token = info.token
		server_starting = false
		return true
	end
	return false
end

local function build_url(path: string?): string?
	if not try_read_server_info() then
		return nil
	end
	local base = "http://127.0.0.1:"
		.. tostring(server_port)
		.. "/?token="
		.. url_encode(server_token :: string)
	if path ~= nil and path ~= "" then
		return base .. "&file=" .. url_encode(path)
	end
	return base
end

local function pick_owner_pane(cx: WindowCx): number?
	local focused = cx.session:focused()
	if focused ~= nil then
		return focused
	end
	local ok_p, panes = pcall(function()
		return cx.session:panes()
	end)
	if ok_p and type(panes) == "table" and #panes > 0 then
		return panes[1].pane
	end
	return nil
end

local function open_browser_pane(cx: WindowCx, path: string, how: string)
	local url = build_url(path)
	if url == nil then
		cx:toast("error", "Todo Canvas", "Constellation server is not ready yet.")
		return
	end
	save_last_path(path)

	-- Focus existing TodoCanvas browser pane if already open for this URL
	if last_browser_block ~= nil then
		local existing = cx.session:pane(last_browser_block)
		if existing and existing.kind == "browser" then
			local block_id = last_browser_block
			cx.browser:call({ op = "goto", block = block_id, url = url }):next(function(res, err, fresh_cx)
				if fresh_cx == nil then
					return
				end
				if err or (res and res.error) then
					save_browser_block(nil)
					open_browser_pane(fresh_cx, path, how)
					return
				end
				pcall(function()
					fresh_cx.browser:call({ op = "release", block = block_id })
				end)
				pcall(function()
					fresh_cx.layout:focus(block_id)
				end)
			end)
			return
		else
			save_browser_block(nil)
		end
	end

	local owner = pick_owner_pane(cx)
	if owner == nil then
		cx:toast("error", "Todo Canvas", "No active pane found to dock Todo Canvas.")
		return
	end

	local browser_how = if how == "over" or how == "below" or how == "beside" then how else "beside"
	cx.browser:call({
		op = "open",
		owner = owner,
		url = url,
		how = browser_how,
	}):next(function(res, err, fresh_cx)
		if fresh_cx == nil then
			return
		end
		if err then
			tern.log.warn("todo-canvas browser open await error: " .. tostring(err))
			fresh_cx:toast("error", "Todo Canvas", "Browser open failed: " .. tostring(err))
			return
		end
		if res and res.error then
			local msg = tostring(res.error.message or res.error.kind or "unknown error")
			tern.log.warn("todo-canvas browser open error: " .. msg)
			fresh_cx:toast("error", "Todo Canvas", "Browser open failed: " .. msg)
			return
		end
		if res and res.ok and type(res.ok.block) == "number" then
			save_browser_block(res.ok.block)
			-- Release automation banner while keeping the browser block open and interactive
			fresh_cx.browser:call({ op = "release", block = res.ok.block })
		end
	end)
end

local function flush_pending(fresh_cx: WindowCx?)
	local queue = pending_opens
	pending_opens = {}
	if fresh_cx == nil then
		tern.log.warn("todo-canvas flush_pending skipped: fresh_cx is nil")
		return
	end
	for _, item in ipairs(queue) do
		local ok, err = pcall(open_browser_pane, fresh_cx, item.path, item.how)
		if not ok then
			tern.log.warn("todo-canvas open_browser_pane error: " .. tostring(err))
			fresh_cx:toast("error", "Todo Canvas", tostring(err))
		end
	end
end

local function start_server(cx: WindowCx?)
	if server_child ~= nil or server_starting then
		return
	end
	server_starting = true
	server_start_seq += 1
	local start_seq = server_start_seq
	local script_path = join(join(tern.plugin.dir, "server"), "server.mjs")
	if not tern.fs.exists(script_path) then
		server_starting = false
		pending_opens = {}
		if cx then
			cx:toast("error", "Todo Canvas", "Missing server script: " .. script_path)
		end
		return
	end

	-- Remove any stale server-info.json before starting
	pcall(tern.fs.remove, join(tern.plugin.data, "server-info.json"))

	local ok, child_or_err = pcall(tern.process.spawn, {
		"node",
		script_path,
		"--data-dir",
		tern.plugin.data,
	}, {
		split = "lines",
		stdout = function(raw_line: string, fresh_cx: WindowCx?)
			local line = trim(raw_line)
			local json_str = line:match("^TODOCANVAS_READY%s+(.+)$")
			if json_str then
				local ok_dec, info = pcall(tern.json.decode, json_str)
				if ok_dec and type(info) == "table" and type(info.port) == "number" and type(info.token) == "string" then
					server_port = info.port
					server_token = info.token
					server_starting = false
					flush_pending(fresh_cx)
				else
					tern.log.warn("todo-canvas failed to decode READY json: " .. tostring(json_str))
				end
			end
		end,
		stderr = function(err_line: string)
			if trim(err_line) ~= "" then
				tern.log.warn("todo-canvas server stderr: " .. err_line)
			end
		end,
		exit = function(ev: SpawnExit)
			tern.log.warn("todo-canvas server exited code=" .. tostring(ev.status))
			if start_seq ~= server_start_seq then
				return
			end
			server_child = nil
			server_port = nil
			server_token = nil
			server_starting = false
			pending_opens = {}
		end,
	})

	if ok then
		server_child = child_or_err
		tern.timer(10000, function(fresh_cx: WindowCx?)
			if start_seq ~= server_start_seq or server_port ~= nil or server_child == nil then
				return
			end
			tern.log.warn("todo-canvas server did not report ready within 10s")
			pcall(function()
				(server_child :: Child):kill("terminate")
			end)
			server_child = nil
			server_starting = false
			pending_opens = {}
			if fresh_cx then
				fresh_cx:toast("error", "Todo Canvas", "Server did not start within 10 seconds.")
			end
		end)
	else
		server_starting = false
		pending_opens = {}
		tern.log.warn("todo-canvas spawn failed: " .. tostring(child_or_err))
		if cx then
			cx:toast("error", "Todo Canvas", "Failed to start Node server: " .. tostring(child_or_err))
		end
	end
end

local function use_existing_server(cx: WindowCx, path: string?, how: string): boolean
	if not try_read_server_info() then
		return false
	end
	local target_path = path or ""
	local ok = pcall(function()
		tern.fetch("http://127.0.0.1:" .. tostring(server_port) .. "/health", { timeout_ms = 800 }, function(result, fresh_cx)
			if fresh_cx == nil then
				return
			end
			if result and not result.error and result.status == 200 then
				open_browser_pane(fresh_cx, target_path, how)
				return
			end
			server_port = nil
			server_token = nil
			if server_starting then
				pending_opens = {}
			end
			table.insert(pending_opens, { path = path, how = how })
			start_server(fresh_cx)
		end)
	end)
	return ok
end

local function ensure_server_and_open(cx: WindowCx, path: string?, how: string)
	local target = if path ~= nil and path ~= "" then expand_home(path) else nil
	if target ~= nil and not tern.fs.exists(target) then
		cx:toast("error", "Todo Canvas", "File not found: " .. target)
		return
	end
	path = target

	if server_child ~= nil and try_read_server_info() then
		open_browser_pane(cx, path, how)
		return
	end
	if try_read_server_info() then
		if use_existing_server(cx, path, how) then
			return
		end
		server_port = nil
		server_token = nil
	end

	if server_starting then
		pending_opens = {}
	end
	table.insert(pending_opens, { path = path, how = how })
	start_server(cx)
end

-- The server starts on first use, so a window that never opens the atlas keeps no Node process.

tern.on("unload", function()
	-- The server outlives plugin reloads and shares its URL with other windows;
	-- it exits on its own after a long idle period with no clients.
	pending_opens = {}
	server_port = nil
	server_token = nil
	server_starting = false
	last_browser_block = nil
end)

local function resolve_board_path(cx: WindowCx, on_path: (string?, WindowCx) -> ())
	local focused = cx.session:focused()
	local info = focused and cx.session:pane(focused)

	if info and info.path and info.path ~= "" and BOARD_NAME_SET[basename(info.path):lower()] then
		on_path(info.path, cx)
		return
	end
	if info and info.cwd and info.cwd ~= "" then
		for _, name in ipairs(BOARD_NAMES) do
			local candidate = join(info.cwd, name)
			if tern.fs.exists(candidate) then
				on_path(candidate, cx)
				return
			end
		end
	end
	local last = read_last_path()
	if last then
		on_path(last, cx)
		return
	end
	cx.board:boards():next(function(boards, _err, fresh_cx)
		if fresh_cx == nil then
			return
		end
		if boards and #boards > 0 then
			on_path(boards[1].path, fresh_cx)
			return
		end
		on_path(nil, fresh_cx)
	end)
end

tern.command({
	id = "set-file",
	title = "Todo Canvas: Set TODO File",
	icon = "sparkle",
	group = "Todo Canvas",
	run = function(cx: WindowCx)
		local current = read_last_path() or "~/TODO.md"
		cx:prompt({
			placeholder = "Absolute path to Markdown TODO file (e.g. " .. current .. ")",
			icon = "sparkle",
			action = "connect file",
		}):next(function(input, _err, fresh_cx)
			if fresh_cx == nil or input == nil then
				return
			end
			local clean = expand_home((trim(input):gsub("^[\"']", ""):gsub("[\"']$", "")))
			if clean == "" then
				return
			end
			if not tern.fs.exists(clean) then
				fresh_cx:toast("error", "Todo Canvas", "File not found: " .. clean)
				return
			end
			save_last_path(clean)
			ensure_server_and_open(fresh_cx, clean, "beside")
		end)
	end,
})

tern.command({
	id = "open",
	title = "Todo Canvas: Open Constellation",
	icon = "sparkle",
	group = "Todo Canvas",
	run = function(cx: WindowCx)
		resolve_board_path(cx, function(path, fresh_cx)
			ensure_server_and_open(fresh_cx, path, "beside")
		end)
	end,
})

tern.command({
	id = "open-over",
	title = "Todo Canvas: Open Constellation (Full Pane)",
	icon = "sparkle",
	group = "Todo Canvas",
	run = function(cx: WindowCx)
		resolve_board_path(cx, function(path, fresh_cx)
			ensure_server_and_open(fresh_cx, path, "over")
		end)
	end,
})

tern.command({
	id = "quick-add",
	title = "Todo Canvas: Quick add star",
	icon = "plus",
	group = "Todo Canvas",
	run = function(cx: WindowCx)
		resolve_board_path(cx, function(path, cx1)
			if path == nil or path == "" then
				cx1:toast("info", "Todo Canvas", "Run 'Todo Canvas: Set TODO File' first.")
				return
			end
			cx1.board:read(path):next(function(snap, err, cx2)
				if cx2 == nil then
					return
				end
				if err or snap == nil or snap.lanes == nil or #snap.lanes == 0 then
					cx2:toast("info", "Todo Canvas", "No lanes found in " .. basename(path))
					return
				end
				local items: { PickItem } = {}
				for _, lane in ipairs(snap.lanes) do
					table.insert(items, {
						label = lane.title or "Untitled",
						detail = tostring(#(lane.cards or {})) .. " stars",
						icon = if lane.complete then "check" else "sparkle",
					})
				end
				cx2:pick({
					items = items,
					placeholder = "Add star to orbit in " .. basename(path),
					icon = "sparkle",
					action = "choose orbit",
				}):next(function(picked, _perr, cx3)
					if cx3 == nil or picked == nil then
						return
					end
					cx3:prompt({
						placeholder = "Task or idea title",
						icon = "plus",
						action = "add star",
					}):next(function(text, _prerr, cx4)
						if cx4 == nil or text == nil then
							return
						end
						local clean = trim(text)
						if clean == "" then
							return
						end
						cx4.board:add(path, { lane = picked.label, text = clean }):next(function(_id, aerr, cx5)
							if cx5 == nil then
								return
							end
							if aerr then
								cx5:toast("error", "Todo Canvas", tostring(aerr))
								return
							end
							cx5:toast("success", "Star added", picked.label .. " · " .. clean)
						end)
					end)
				end)
			end)
		end)
	end,
})

tern.carly.export("open", {
	sig = "(path?: string, how?: \"beside\" | \"over\" | \"below\") -> { path: string }",
	doc = "Open a Markdown TODO file as an interactive force-directed semantic constellation in Tern's browser pane.",
}, function(...)
	local n = select("#", ...)
	local cx: WindowCx = select(n - 1, ...)
	local raw_path = if n >= 3 then select(1, ...) else nil
	local raw_how = if n >= 4 then select(2, ...) else nil
	local how = if raw_how == "over" or raw_how == "below" then raw_how else "beside"

	if type(raw_path) == "string" and trim(raw_path) ~= "" then
		local target = expand_home(raw_path)
		ensure_server_and_open(cx, target, how)
		return { path = target }
	end

	local last = read_last_path()
	if last then
		ensure_server_and_open(cx, last, how)
		return { path = last }
	end
	resolve_board_path(cx, function(p, fresh_cx)
		ensure_server_and_open(fresh_cx, p, how)
	end)
	return { path = "" }
end)
