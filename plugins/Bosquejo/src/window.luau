--!strict

local KIND = "bosquejo.explorer"
local LINK_SCHEME = "tern-bosquejo://"
local KV_APPEARANCE_KEY = "appearance"
local DEFAULT_BG_STYLE = "theme"
local DEFAULT_DRAWER_STYLE = "solid"
local AUTO_REFRESH_DEBOUNCE_MS = 350
local FOLLOW_DEBOUNCE_MS = 150

type StyleOption = {
	id: string,
	label: string,
	detail: string,
	css: string,
}

type AppearancePrefs = {
	bg_style: string,
	drawer_style: string,
}

type PendingRefresh = {
	all: boolean,
	panes: { [number]: boolean },
	reason: string,
}

type PendingFollow = {
	tab: number,
	dir: string,
}

local BG_STYLES: { StyleOption } = {
	{
		id = "transparent",
		label = "Transparent",
		detail = "Follow Tern window transparency with no extra fill",
		css = table.concat({
			".sf-main[data-surface='plugin.bosquejo.explorer'],",
			".sf-dock[data-surface='plugin.bosquejo.explorer'] {",
			"\tbackground: transparent;",
			"}",
		}, "\n"),
	},
	{
		id = "theme",
		label = "Theme (Default)",
		detail = "Match Tern theme surface background (--bg-3)",
		css = "",
	},
	{
		id = "solid",
		label = "Solid",
		detail = "Fully opaque background even in translucent windows",
		css = table.concat({
			".sf-main[data-surface='plugin.bosquejo.explorer'],",
			".sf-main[data-surface='plugin.bosquejo.explorer'] [data-role~='bq.preview-head'] {",
			"\tbackground: rgb(from var(--bg-3) r g b / 1);",
			"}",
			".sf-dock[data-surface='plugin.bosquejo.explorer'] {",
			"\tbackground: rgb(from var(--bg-2) r g b / 1);",
			"}",
		}, "\n"),
	},
}

local DRAWER_STYLES: { StyleOption } = {
	{
		id = "solid",
		label = "Solid (Default)",
		detail = "Opaque preview drawer, 0 MB backdrop VRAM",
		css = table.concat({
			".sf-layer[data-surface='plugin.bosquejo.explorer'] .sf-overlay.at-side .sf-ov-card {",
			"\tbackdrop-filter: none;",
			"\tbackground: rgb(from var(--bg-3) r g b / 1);",
			"}",
		}, "\n"),
	},
	{
		id = "translucent",
		label = "Translucent",
		detail = "Semi-transparent without blur, 0 MB backdrop VRAM",
		css = table.concat({
			".sf-layer[data-surface='plugin.bosquejo.explorer'] .sf-overlay.at-side .sf-ov-card {",
			"\tbackdrop-filter: none;",
			"\tbackground: color-mix(in srgb, rgb(from var(--bg-3) r g b / 1) 84%, transparent);",
			"}",
		}, "\n"),
	},
	{
		id = "frosted",
		label = "Frosted Blur",
		detail = "CSS blur(12px) frosted drawer (+8 MB VRAM)",
		css = table.concat({
			".sf-layer[data-surface='plugin.bosquejo.explorer'] .sf-overlay.at-side .sf-ov-card {",
			"\tbackdrop-filter: blur(12px);",
			"\tbackground: color-mix(in srgb, rgb(from var(--bg-3) r g b / 1) 74%, transparent);",
			"}",
		}, "\n"),
	},
	{
		id = "liquid-glass",
		label = "Liquid Glass",
		detail = "Tern native glass() refraction over cards (+12 MB VRAM)",
		css = table.concat({
			".sf-layer[data-surface='plugin.bosquejo.explorer'] .sf-overlay.at-side .sf-ov-card {",
			"\tbackdrop-filter: var(--modal-filter);",
			"\tbackground: var(--modal-fill);",
			"}",
		}, "\n"),
	},
}

local VALID_HOW: { [string]: How } = {
	default = "default",
	beside = "beside",
	below = "below",
	split = "split",
	tab = "tab",
	replace = "replace",
	over = "over",
	preview = "preview",
	glimpse = "glimpse",
}

local function trim(text: string?): string
	if type(text) ~= "string" then
		return ""
	end
	return (text:match("^%s*(.-)%s*$")) or ""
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

local function url_decode(text: string): string
	return (text:gsub("%%(%x%x)", function(hex: string)
		local byte = tonumber(hex, 16)
		return if byte then string.char(byte) else ""
	end))
end

local function b64url_encode(raw: string): string
	return tern.base64.encode(raw, { url = true })
end

local function b64url_decode(encoded: string): string?
	local ok, decoded = pcall(tern.base64.decode, url_decode(encoded))
	if ok and type(decoded) == "string" then
		return decoded
	end
	return nil
end

local function decode_link(url: string): (string, { [string]: any })
	local rest = url:sub(#LINK_SCHEME + 1)
	local op, query = rest:match("^([^?]+)%??(.*)$")
	op = op or ""
	query = query or ""
	local p_b64 = query:match("^p=([^&]+)") or query:match("&p=([^&]+)")
	if p_b64 and p_b64 ~= "" then
		local raw = b64url_decode(p_b64)
		if raw then
			local okj, data = pcall(tern.json.decode, raw)
			if okj and type(data) == "table" then
				return op, data
			end
		end
	end
	return op, {}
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

local function resolve_pane_dir(info: PaneInfo?): string
	if info == nil then
		return ""
	end
	if type(info.cwd) == "string" and trim(info.cwd) ~= "" then
		return trim(info.cwd)
	end
	if type(info.path) == "string" and trim(info.path) ~= "" then
		local clean_path = trim(info.path)
		if info.kind == "files" then
			return clean_path
		end
		return dirname(clean_path)
	end
	return ""
end

local function resolve_cwd(cx: WindowCx): string
	local focused_id = cx.session:focused()
	if focused_id then
		local info = cx.session:pane(focused_id)
		if info then
			if type(info.cwd) == "string" and trim(info.cwd) ~= "" then
				return trim(info.cwd)
			end
			if type(info.path) == "string" and trim(info.path) ~= "" then
				local parent = dirname(trim(info.path))
				if parent ~= "" then
					return parent
				end
			end
		end
	end
	for _, pane in ipairs(cx.session:panes()) do
		if type(pane.cwd) == "string" and trim(pane.cwd) ~= "" then
			return trim(pane.cwd)
		end
	end
	for _, pane in ipairs(cx.session:panes()) do
		if type(pane.path) == "string" and trim(pane.path) ~= "" then
			local parent = dirname(trim(pane.path))
			if parent ~= "" then
				return parent
			end
		end
	end
	return ""
end

local function open_bosquejo(cx: WindowCx, dir: string?, how: How?)
	if not is_local_host(cx, nil) then
		cx:toast("error", "Bosquejo only supports local folders")
		return
	end
	local target = trim(dir)
	local args: { string } = if target ~= "" then { target } else {}
	local pane = if how ~= nil then cx:new_block(KIND, args, how) else cx:new_block(KIND, args)
	if pane == nil then
		cx:toast("error", "Bosquejo", "Bosquejo isn't loaded on this host.")
	end
end

local function send_block_action(cx: WindowCx, pane_id: number, act: string, value: any)
	pcall(function()
		cx.session:event(pane_id, { ev = "action", act = act, value = value })
	end)
end

local refresh_timer: TimerHandle? = nil
local pending_refresh: PendingRefresh? = nil
local follow_timer: TimerHandle? = nil
local pending_follow: PendingFollow? = nil

local function cancel_refresh_timer()
	if refresh_timer ~= nil then
		local handle = refresh_timer
		refresh_timer = nil
		pcall(function()
			handle:cancel()
		end)
	end
end

local function cancel_follow_timer()
	if follow_timer ~= nil then
		local handle = follow_timer
		follow_timer = nil
		pcall(function()
			handle:cancel()
		end)
	end
end

local function schedule_follow(tab_id: number, dir: string)
	local clean = trim(dir)
	if clean == "" then
		return
	end
	cancel_follow_timer()
	pending_follow = { tab = tab_id, dir = clean }
	follow_timer = tern.timer(FOLLOW_DEBOUNCE_MS, function(cx: WindowCx?)
		follow_timer = nil
		local req = pending_follow
		pending_follow = nil
		if req == nil or cx == nil then
			return
		end
		for _, p in ipairs(cx.session:panes()) do
			if p.block == KIND and p.tab == req.tab and not p.parked then
				send_block_action(cx, p.pane, "follow-dir", req.dir)
			end
		end
	end)
end

local function schedule_auto_refresh(target_pane: number?, reason: string)
	local req: PendingRefresh
	if pending_refresh == nil then
		req = { all = false, panes = {}, reason = reason }
		pending_refresh = req
	else
		req = pending_refresh
		if reason ~= "focus" or req.reason == "focus" then
			req.reason = reason
		end
	end

	if target_pane == nil then
		req.all = true
	else
		req.panes[target_pane] = true
	end

	cancel_refresh_timer()
	refresh_timer = tern.timer(AUTO_REFRESH_DEBOUNCE_MS, function(cx: WindowCx?)
		refresh_timer = nil
		local current = pending_refresh
		pending_refresh = nil
		if current == nil or cx == nil then
			return
		end
		for _, p in ipairs(cx.session:panes()) do
			if p.block == KIND and (current.all or current.panes[p.pane]) then
				send_block_action(cx, p.pane, "auto-refresh", current.reason)
			end
		end
	end)
end

local function find_style(options: { StyleOption }, id: string?, fallback_id: string): StyleOption
	if type(id) == "string" then
		for _, opt in ipairs(options) do
			if opt.id == id then
				return opt
			end
		end
	end
	for _, opt in ipairs(options) do
		if opt.id == fallback_id then
			return opt
		end
	end
	return options[1]
end

local function load_appearance(): AppearancePrefs
	local bg_id: string? = nil
	local drawer_id: string? = nil
	local ok, stored = pcall(tern.kv.get, KV_APPEARANCE_KEY)
	if ok and type(stored) == "table" then
		if type(stored.bg_style) == "string" then
			bg_id = stored.bg_style
		end
		if type(stored.drawer_style) == "string" then
			drawer_id = stored.drawer_style
		end
	end
	return {
		bg_style = find_style(BG_STYLES, bg_id, DEFAULT_BG_STYLE).id,
		drawer_style = find_style(DRAWER_STYLES, drawer_id, DEFAULT_DRAWER_STYLE).id,
	}
end

local function apply_appearance(prefs: AppearancePrefs)
	local bg = find_style(BG_STYLES, prefs.bg_style, DEFAULT_BG_STYLE)
	local drawer = find_style(DRAWER_STYLES, prefs.drawer_style, DEFAULT_DRAWER_STYLE)
	local parts: { string } = {}
	if bg.css ~= "" then
		parts[#parts + 1] = bg.css
	end
	if drawer.css ~= "" then
		parts[#parts + 1] = drawer.css
	end
	pcall(tern.css, "appearance", table.concat(parts, "\n"))
end

local function broadcast_sync_appearance(cx: WindowCx, prefs: AppearancePrefs)
	local payload = prefs.bg_style .. "|" .. prefs.drawer_style
	for _, p in ipairs(cx.session:panes()) do
		if p.block == KIND then
			send_block_action(cx, p.pane, "sync-appearance", payload)
		end
	end
end

local function open_style_picker(
	cx: WindowCx,
	title: string,
	options: { StyleOption },
	current_id: string,
	on_pick: (prefs: AppearancePrefs, opt: StyleOption) -> string
)
	local items: { PickItem } = {}
	for _, opt in ipairs(options) do
		items[#items + 1] = {
			id = opt.id,
			label = opt.label,
			detail = opt.detail,
			icon = "layers",
			current = opt.id == current_id,
		}
	end
	cx:pick({
		items = items,
		placeholder = title,
		icon = "layers",
		action = "Apply",
	}):next(function(picked: PickItem?, _err: string?, cx2: WindowCx?)
		if picked == nil or cx2 == nil then
			return
		end
		local picked_id = if type(picked.id) == "string" then picked.id else nil
		if picked_id == nil then
			return
		end
		for _, opt in ipairs(options) do
			if opt.id == picked_id then
				local prefs = load_appearance()
				local message = on_pick(prefs, opt)
				local ok_save, save_err = pcall(tern.kv.set, KV_APPEARANCE_KEY, prefs)
				apply_appearance(prefs)
				broadcast_sync_appearance(cx2, prefs)
				if ok_save then
					cx2:toast("info", "Bosquejo", message)
				else
					cx2:toast("warning", "Bosquejo", message .. " (failed to save: " .. tostring(save_err) .. ")")
				end
				return
			end
		end
	end)
end

local function open_bg_style_picker(cx: WindowCx)
	local prefs = load_appearance()
	open_style_picker(cx, "Bosquejo: Background Style…", BG_STYLES, prefs.bg_style, function(next_prefs: AppearancePrefs, opt: StyleOption): string
		next_prefs.bg_style = opt.id
		return "Background style: " .. opt.label
	end)
end

local function open_drawer_style_picker(cx: WindowCx)
	local prefs = load_appearance()
	open_style_picker(cx, "Bosquejo: Preview Drawer Style…", DRAWER_STYLES, prefs.drawer_style, function(next_prefs: AppearancePrefs, opt: StyleOption): string
		next_prefs.drawer_style = opt.id
		return "Preview drawer style: " .. opt.label
	end)
end

apply_appearance(load_appearance())

tern.command({
	id = "open",
	title = "Open Bosquejo",
	icon = "layers",
	group = "Files",
	run = function(cx: WindowCx)
		open_bosquejo(cx, resolve_cwd(cx), nil)
	end,
})

tern.command({
	id = "open-beside",
	title = "Open Bosquejo Beside",
	icon = "layers",
	group = "Files",
	run = function(cx: WindowCx)
		open_bosquejo(cx, resolve_cwd(cx), "beside")
	end,
})

tern.command({
	id = "background-style",
	title = "Bosquejo: Background Style…",
	icon = "layers",
	group = "Bosquejo",
	run = open_bg_style_picker,
})

tern.command({
	id = "drawer-style",
	title = "Bosquejo: Preview Drawer Style…",
	icon = "layers",
	group = "Bosquejo",
	run = open_drawer_style_picker,
})

tern.files.button({
	id = "bosquejo-open",
	title = "Open in Bosquejo",
	icon = "layers",
	run = function(files: FilesInfo, cx: WindowCx)
		if not is_local_host(cx, files.host) then
			cx:toast("error", "Bosquejo only supports local folders")
			return
		end
		local root = trim(files.root)
		if root == "" then
			cx:toast("info", "Bosquejo", "Open a folder in Files first.")
			return
		end
		open_bosquejo(cx, root, "beside")
	end,
})

tern.route.link(function(link: LinkRequest, cx: WindowCx): RouteDecision?
	if link.url:sub(1, #LINK_SCHEME) ~= LINK_SCHEME then
		return nil
	end

	local op, data = decode_link(link.url)
	local pane_id = if type(data.block_pane) == "number" then data.block_pane else link.pane

	if op == "open_file" then
		local path = trim(data.path)
		if path ~= "" then
			local how: How = if type(data.how) == "string" and VALID_HOW[data.how] then VALID_HOW[data.how] else "beside"
			cx:open(path, how)
		end
	elseif op == "open_terminal" then
		local dir = trim(data.dir)
		local spec: TabSpec = if dir ~= "" then { cwd = dir } else {}
		local ok, tab_id, err = pcall(function()
			return cx.layout:tab(spec)
		end)
		if not ok then
			cx:toast("error", "Could not open terminal", tostring(tab_id):sub(1, 200))
		elseif not tab_id then
			cx:toast("error", "Could not open terminal", tostring(err or "unknown error"):sub(1, 200))
		end
	elseif op == "prompt_rename" then
		local rel_path = if type(data.rel_path) == "string" then data.rel_path else ""
		if rel_path == "" then
			return { handled = true }
		end
		local current_name = if type(data.name) == "string" then data.name else ""
		cx:prompt({
			value = current_name,
			placeholder = "New name…",
			icon = "pen",
			action = "Rename",
		}):next(function(val: string?, _err: string?, cx2: WindowCx?)
			if val == nil or cx2 == nil then
				return
			end
			local trimmed = trim(val)
			if trimmed == "" or trimmed == current_name then
				return
			end
			if trimmed == "." or trimmed == ".." or trimmed:find("[/\\]") ~= nil then
				cx2:toast("error", "Invalid name", "Name cannot contain path separators.")
				return
			end
			local encoded = b64url_encode(tern.json.encode({
				rel_path = rel_path,
				new_name = trimmed,
			}))
			send_block_action(cx2, pane_id, "apply-rename", encoded)
		end)
	elseif op == "pick_folder" then
		local dirs = if type(data.dirs) == "table" then data.dirs else {}
		local parents = if type(data.parents) == "table" then data.parents else {}
		local root_name = trim(data.root_name)
		if root_name == "" then
			root_name = "root"
		end
		local current = if type(data.current) == "string" then data.current else nil
		local items: { PickItem } = {}
		local function append_dir_item(entry: any)
			local dpath = entry.path
			local label = if dpath == "" then (root_name .. " (root)") else dpath
			local parts: { string } = {}
			if type(entry.totalFiles) == "number" then
				local unit = if entry.totalFiles == 1 then "file" else "files"
				parts[#parts + 1] = tostring(entry.totalFiles) .. " " .. unit
			end
			if type(entry.dirtyCount) == "number" and entry.dirtyCount > 0 then
				parts[#parts + 1] = tostring(entry.dirtyCount) .. " changed"
			end
			items[#items + 1] = {
				id = dpath,
				label = label,
				detail = if #parts > 0 then table.concat(parts, " · ") else nil,
				icon = "folder",
				current = if current ~= nil then dpath == current else nil,
			}
		end
		for _, entry in ipairs(dirs) do
			if type(entry) == "table" and entry.path == "" then
				append_dir_item(entry)
			end
		end
		for _, p in ipairs(parents) do
			if type(p) == "table" and type(p.path) == "string" and p.path ~= "" then
				local up = if type(p.up) == "number" and p.up >= 1 then math.floor(p.up) else 1
				local pname = if type(p.name) == "string" and p.name ~= "" then p.name else p.path
				items[#items + 1] = {
					id = "__root__:" .. p.path,
					label = string.rep("../", up):sub(1, -2) .. "  " .. pname,
					detail = "Parent folder · " .. p.path,
					icon = "arrow-left",
				}
			end
		end
		for _, entry in ipairs(dirs) do
			if type(entry) == "table" and type(entry.path) == "string" and entry.path ~= "" then
				append_dir_item(entry)
			end
		end
		if #items == 0 then
			cx:toast("info", "Bosquejo", "No folders available.")
			return { handled = true }
		end
		cx:pick({
			items = items,
			placeholder = "Jump to folder…",
			icon = "folder",
			action = "Jump",
		}):next(function(picked: PickItem?, _err: string?, cx2: WindowCx?)
			if picked == nil or cx2 == nil then
				return
			end
			local picked_id = if type(picked.id) == "string" then picked.id else ""
			if picked_id:sub(1, 9) == "__root__:" then
				send_block_action(cx2, pane_id, "set-root", picked_id:sub(10))
			else
				send_block_action(cx2, pane_id, "drill-to", picked_id)
			end
		end)
	elseif op == "prompt_root" then
		local current_root = if type(data.root) == "string" then data.root else ""
		cx:prompt({
			value = current_root,
			placeholder = "Directory path…",
			icon = "folder",
			action = "Open",
		}):next(function(val: string?, _err: string?, cx2: WindowCx?)
			if val == nil or cx2 == nil then
				return
			end
			local trimmed = trim(val)
			if trimmed == "" then
				return
			end
			send_block_action(cx2, pane_id, "set-root", trimmed)
		end)
	elseif op == "pick_bg" then
		open_bg_style_picker(cx)
	elseif op == "pick_drawer" then
		open_drawer_style_picker(cx)
	end

	return { handled = true }
end)

tern.on("agent_finished", function(_ev: any, _cx: WindowCx)
	schedule_auto_refresh(nil, "agent")
end)

tern.on("command_finished", function(_ev: any, _cx: WindowCx)
	schedule_auto_refresh(nil, "command")
end)

tern.on("focus", function(ev: FocusEvent, cx: WindowCx)
	if ev == nil or type(ev.pane) ~= "number" then
		return
	end
	local info = cx.session:pane(ev.pane)
	if info == nil then
		return
	end
	if info.block == KIND then
		schedule_auto_refresh(ev.pane, "focus")
	elseif type(ev.tab) == "number" then
		local dir = resolve_pane_dir(info)
		if dir ~= "" then
			schedule_follow(ev.tab, dir)
		end
	end
end)

tern.on("cwd", function(ev: CwdEvent, cx: WindowCx)
	if ev == nil or type(ev.pane) ~= "number" then
		return
	end
	local info = cx.session:pane(ev.pane)
	if info == nil or info.focused ~= true or info.block == KIND or type(info.tab) ~= "number" then
		return
	end
	local dir = trim(ev.path)
	if dir == "" then
		dir = resolve_pane_dir(info)
	end
	if dir ~= "" then
		schedule_follow(info.tab, dir)
	end
end)

tern.on("unload", function(_cx: any)
	cancel_refresh_timer()
	pending_refresh = nil
	cancel_follow_timer()
	pending_follow = nil
end)
