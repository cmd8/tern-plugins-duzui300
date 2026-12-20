--!strict

local KIND = "bosquejo.explorer"
local LINK_SCHEME = "tern-bosquejo://"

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
		local root_name = trim(data.root_name)
		if root_name == "" then
			root_name = "root"
		end
		local current = if type(data.current) == "string" then data.current else nil
		local items: { PickItem } = {}
		for _, entry in ipairs(dirs) do
			if type(entry) == "table" and type(entry.path) == "string" then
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
			send_block_action(cx2, pane_id, "drill-to", picked_id)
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
	end

	return { handled = true }
end)
