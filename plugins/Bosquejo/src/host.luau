local ui = tern.ui
local DIR = tern.plugin.dir

local WIDE_COLS = 115
local WIDE_SETTLE_MS = 240
local SUB_CLAMP = 5
local CHIP_CLAMP = 6
local COMPACT_CHIP_CLAMP = 8
local LEAF_CLAMP = 7
local DIRECT_STRIP_CLAMP = 3
local SEARCH_CARD_CAP = 40
local SEARCH_ROW_CLAMP = 8
local MENU_MAX_ITEMS = 64
local PICK_MAX_DIRS = 200
local JUMP_PARENT_CAP = 5
local SCAN_TIMEOUT_MS = 30000
local FILEOP_TIMEOUT_MS = 15000
local PREVIEW_CACHE_CAP = 32
local ROOT_CACHE_CAP = 8
local PREVIEW_DEBOUNCE_MS = 120
local NARROW_DRAWER_DELAY_MS = 160
local FOCUS_COOLDOWN_MS = 1500
local MAX_PREVIEW_BYTES = 96 * 1024
local BINARY_PROBE_BYTES = 8 * 1024
local MAX_UNTRACKED_DIFF_BYTES = 64 * 1024
local MAX_DIFF_MARKS = 500
local GIT_DIFF_TIMEOUT_MS = 3000
local MAX_GIT_DIFF_BUFFER = 2 * 1024 * 1024

local KV_APPEARANCE_KEY = "appearance"
local KV_MANUAL_ORDER_KEY = "manual_order"
local DEFAULT_SORT_BY = "git"
local DEFAULT_SORT_DIR = "desc"
local DEFAULT_BG_STYLE = "theme"
local DEFAULT_DRAWER_STYLE = "solid"

type SortOption = {
	id: string,
	label: string,
	default_dir: string,
}

type StyleOption = {
	id: string,
	label: string,
}

local SORT_OPTIONS: { SortOption } = {
	{ id = "git", label = "Git priority", default_dir = "desc" },
	{ id = "name", label = "Name", default_dir = "asc" },
	{ id = "size", label = "File size", default_dir = "desc" },
	{ id = "card_size", label = "Card size", default_dir = "desc" },
	{ id = "modified", label = "Modified", default_dir = "desc" },
	{ id = "created", label = "Created", default_dir = "desc" },
	{ id = "manual", label = "Manual (drag)", default_dir = "asc" },
}

local SORT_OPTION_BY_ID: { [string]: SortOption } = {}
for _, opt in ipairs(SORT_OPTIONS) do
	SORT_OPTION_BY_ID[opt.id] = opt
end

local BG_OPTIONS: { StyleOption } = {
	{ id = "transparent", label = "Transparent" },
	{ id = "theme", label = "Theme (Default)" },
	{ id = "solid", label = "Solid" },
}

local BG_OPTION_BY_ID: { [string]: StyleOption } = {}
for _, opt in ipairs(BG_OPTIONS) do
	BG_OPTION_BY_ID[opt.id] = opt
end

local DRAWER_OPTIONS: { StyleOption } = {
	{ id = "solid", label = "Solid (Default)" },
	{ id = "translucent", label = "Translucent" },
	{ id = "frosted", label = "Frosted Blur" },
	{ id = "liquid-glass", label = "Liquid Glass" },
}

local DRAWER_OPTION_BY_ID: { [string]: StyleOption } = {}
for _, opt in ipairs(DRAWER_OPTIONS) do
	DRAWER_OPTION_BY_ID[opt.id] = opt
end

local MEDIA_EXTS: { [string]: boolean } = {
	png = true,
	jpg = true,
	jpeg = true,
	gif = true,
	webp = true,
	svg = true,
	bmp = true,
	ico = true,
	avif = true,
	pdf = true,
	mp4 = true,
	webm = true,
	mp3 = true,
	wav = true,
	glb = true,
	gltf = true,
	usdz = true,
	obj = true,
	stl = true,
}

local TRACKED_DIFF_STATUSES: { [string]: boolean } = {
	M = true,
	A = true,
	D = true,
	R = true,
}

local MARK_TONE_PRIORITY: { [string]: number } = {
	error = 1,
	success = 2,
	warning = 3,
}

local EXT_LANG: { [string]: string } = {
	ts = "ts",
	tsx = "tsx",
	js = "js",
	jsx = "jsx",
	mjs = "js",
	cjs = "js",
	luau = "lua",
	lua = "lua",
	rs = "rust",
	py = "python",
	go = "go",
	json = "json",
	jsonc = "json",
	toml = "toml",
	yaml = "yaml",
	yml = "yaml",
	css = "css",
	scss = "css",
	less = "css",
	html = "html",
	xml = "html",
	svg = "html",
	sh = "bash",
	bash = "bash",
	ps1 = "powershell",
	md = "markdown",
	mdx = "markdown",
	c = "c",
	h = "c",
	cpp = "cpp",
	hpp = "cpp",
	java = "java",
	sql = "sql",
	rb = "ruby",
	php = "php",
	cs = "csharp",
	kt = "kotlin",
	swift = "swift",
	zig = "zig",
	dockerfile = "dockerfile",
	makefile = "makefile",
	ini = "ini",
	diff = "diff",
}

local KIND_ORDER = { "code", "doc", "media", "config", "other" }
local KIND_LABEL = {
	code = "Code",
	doc = "Docs",
	media = "Media",
	config = "Config",
	other = "Other",
}

local GIT_CLASS = {
	M = "bq-git-m",
	A = "bq-git-a",
	U = "bq-git-u",
	D = "bq-git-d",
	R = "bq-git-a",
}

local GIT_TONE = {
	M = "warning",
	A = "success",
	U = "info",
	D = "error",
	R = "accent",
}

local mounted_states: { [any]: boolean } = {}
local next_timer_id = 0

type FileEntry = {
	path: string,
	dir: string,
	name: string,
	ext: string,
	kind: string,
	size: number,
	mtimeMs: number,
	birthtimeMs: number?,
	git: string?,
}

type DirNode = {
	path: string,
	name: string,
	parent: string?,
	childPaths: { string },
	files: { FileEntry },
	directCount: number,
	totalFiles: number,
	totalBytes: number?,
	latestMtimeMs: number?,
	birthtimeMs: number?,
	dirtyCount: number,
	depth: number,
	composition: { [string]: number },
}

type DirSummary = {
	path: string,
	name: string,
	totalFiles: number,
	dirtyCount: number,
}

type ParentDirEntry = {
	path: string,
	name: string,
	up: number,
}

type Snapshot = {
	root: string,
	rootName: string,
	isGitRepo: boolean,
	truncated: boolean,
	totalFiles: number,
	totalDirs: number,
	totalDirty: number,
	scannedMs: number,
	dirs: { DirSummary },
	nodes: { [string]: DirNode },
}

type CachedRootEntry = {
	root: string,
	show_hidden: boolean,
	snapshot: Snapshot,
	snapshot_sig: string,
}

type DiffMark = {
	line: number,
	tone: string,
}

type PreviewData = {
	path: string,
	absPath: string,
	kind: string,
	isMedia: boolean,
	isBinary: boolean,
	truncated: boolean,
	size: number,
	lines: number,
	text: string?,
	diff: string?,
	diffMarks: { DiffMark }?,
	git: string?,
}

type DeleteModal = {
	kind: "delete",
	step: number,
	target_path: string,
	target_name: string,
	is_dir: boolean,
	item_count: number,
	busy: boolean,
	error: string?,
}

type CollapsedDir = {
	node: DirNode,
	segs: { string },
}

type BrowseCard = {
	card_kind: "current" | "nonleaf" | "leaf",
	key: string,
	col: CollapsedDir?,
	node: DirNode,
	files: { FileEntry },
	unclamped: boolean,
	parent_prefix: string?,
}

type SearchCard = {
	dir: string,
	files: { FileEntry },
	dirty_hits: number,
	total_bytes: number,
	latest_mtime: number,
	latest_birth: number,
}

type Projection = {
	mode: "browse" | "search",
	resolved_drill_path: string,
	browse_cards: { BrowseCard },
	search_folder_cards: { BrowseCard },
	search_cards: { SearchCard },
	omitted_cards: number,
	visible_files: { FileEntry },
	card_count: number,
	row_count: number,
}

type ManualOrderMap = { [string]: { string } }

local function trim(s: string?): string
	return (s or ""):match("^%s*(.-)%s*$") or ""
end

local function normalize_root(p: string?): string
	if type(p) ~= "string" then return "" end
	local s = trim(p):gsub("\\", "/")
	if s == "" then return "" end
	if s:match("^[a-zA-Z]:/$") or s == "/" then
		return s
	end
	while #s > 1 and s:sub(-1) == "/" do
		if s:match("^[a-zA-Z]:/$") then break end
		s = s:sub(1, -2)
	end
	return s
end

local function same_root(a: string?, b: string?): boolean
	local na = normalize_root(a)
	local nb = normalize_root(b)
	if na == "" or nb == "" then return false end
	if tern.runtime.os == "windows" then
		return na:lower() == nb:lower()
	end
	return na == nb
end

local function relative_subpath(root: string, target_dir: string): string?
	local nr = normalize_root(root)
	local nt = normalize_root(target_dir)
	if nr == "" or nt == "" then
		return nil
	end
	local cmp_r = if tern.runtime.os == "windows" then nr:lower() else nr
	local cmp_t = if tern.runtime.os == "windows" then nt:lower() else nt
	if cmp_r == cmp_t then
		return ""
	end
	if cmp_r:sub(-1) == "/" then
		if cmp_t:sub(1, #cmp_r) == cmp_r then
			return nt:sub(#nr + 1)
		end
		return nil
	end
	local prefix = cmp_r .. "/"
	if cmp_t:sub(1, #prefix) == prefix then
		return nt:sub(#nr + 2)
	end
	return nil
end

local function os_path(p: string): string
	if tern.runtime.os == "windows" then
		return p:gsub("/", "\\")
	end
	return p
end

local function resolve_abs_path(root: string, rel_path: string?): string
	local base = normalize_root(root)
	local rel = trim(rel_path):gsub("\\", "/"):gsub("^/+", ""):gsub("/+$", "")
	if rel == "" then return base end
	if base:sub(-1) == "/" then
		return base .. rel
	end
	return base .. "/" .. rel
end

local function parent_dir(rel_path: string): string
	if rel_path == "" then return "" end
	local parent = rel_path:match("^(.+)/[^/]+$")
	return parent or ""
end

local function basename_of(p: string?): string
	if type(p) ~= "string" or p == "" then return "" end
	local clean = p:gsub("\\", "/"):gsub("/+$", "")
	if clean == "" then return "/" end
	return clean:match("[^/]+$") or clean
end

local function parent_abs_dir(abs_path: string): string?
	local norm = normalize_root(abs_path)
	if norm == "" or norm == "/" or norm:match("^[a-zA-Z]:/?$") then
		return nil
	end
	if norm:match("^//[^/]+/[^/]+$") or norm:match("^//[^/]+$") then
		return nil
	end
	local head = norm:match("^(.*)/[^/]+$")
	if head == nil then
		return nil
	end
	if head == "" then
		return "/"
	end
	if head:match("^[a-zA-Z]:$") then
		return head .. "/"
	end
	return head
end

local function collect_parent_dirs(root: string, cap: number): { ParentDirEntry }
	local out: { ParentDirEntry } = {}
	local cur = normalize_root(root)
	if cur == "" or cap <= 0 then
		return out
	end
	for up = 1, cap do
		local p = parent_abs_dir(cur)
		if not p or p == cur then
			break
		end
		local name = if p == "/" or p:match("^[a-zA-Z]:/$") then p else basename_of(p)
		out[#out + 1] = {
			path = p,
			name = name,
			up = up,
		}
		cur = p
	end
	return out
end

local function format_bytes(n: number?): string
	local b = tonumber(n) or 0
	if b < 1024 then
		return tostring(math.floor(b)) .. " B"
	elseif b < 1024 * 1024 then
		return string.format("%.1f KB", b / 1024)
	elseif b < 1024 * 1024 * 1024 then
		return string.format("%.1f MB", b / (1024 * 1024))
	end
	return string.format("%.1f GB", b / (1024 * 1024 * 1024))
end

local function pluralize(n: number, singular: string, plural: string?): string
	if n == 1 then
		return tostring(n) .. " " .. singular
	end
	return tostring(n) .. " " .. (plural or (singular .. "s"))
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

local function prev_u16_offset(s: string, cur: number): number
	if cur <= 0 then return 0 end
	local units = 0
	local prev = 0
	for _, cp in utf8.codes(s) do
		local w = (cp > 0xFFFF) and 2 or 1
		if units + w >= cur then
			return units
		end
		prev = units
		units += w
	end
	return prev
end

local function next_u16_offset(s: string, cur: number): number
	local target = math.max(0, cur)
	local units = 0
	for _, cp in utf8.codes(s) do
		units += (cp > 0xFFFF) and 2 or 1
		if units > target then
			return units
		end
	end
	return units
end

local function splice16(s: string, from16: number, to16: number, repl: string): string
	local b1 = utf16_to_byte(s, math.max(0, from16))
	local b2 = utf16_to_byte(s, math.max(from16, to16))
	return s:sub(1, b1 - 1) .. repl .. s:sub(b2)
end

local function apply_search_edit(query: string, ev: UiEvent): (string, number)
	local raw_ins = ev.text or ""
	local clean_ins = raw_ins:gsub("[\r\n]+", " ")
	local next_query = splice16(query, ev.from, ev.to, clean_ins)
	local next_len = utf16_len(next_query)
	local ins_u16 = utf16_len(raw_ins)
	local raw_cursor = ev.cursor or (ev.from + ins_u16)
	local next_cursor: number
	if raw_cursor <= ev.from then
		next_cursor = raw_cursor
	elseif raw_cursor >= ev.from + ins_u16 then
		next_cursor = raw_cursor - (ins_u16 - utf16_len(clean_ins))
	else
		local prefix_end = utf16_to_byte(raw_ins, raw_cursor - ev.from) - 1
		local clean_prefix = raw_ins:sub(1, prefix_end):gsub("[\r\n]+", " ")
		next_cursor = ev.from + utf16_len(clean_prefix)
	end
	return next_query, math.max(0, math.min(next_cursor, next_len))
end

local function lang_for_ext(ext: string?): string?
	if not ext or ext == "" then return nil end
	return EXT_LANG[ext:lower()]
end

local function encode_link(op: string, payload: any): string
	local b64 = tern.base64.encode(tern.json.encode(payload), { url = true })
	return "tern-bosquejo://" .. op .. "?p=" .. b64
end

local function decode_b64_json(raw: string?): any
	if type(raw) ~= "string" or raw == "" then return nil end
	local ok1, decoded = pcall(tern.base64.decode, raw)
	if not ok1 or type(decoded) ~= "string" then return nil end
	local ok2, data = pcall(tern.json.decode, decoded)
	if not ok2 then return nil end
	return data
end

local function pane_alive(pane: number): boolean
	local ok, list = pcall(tern.pane.list)
	if not ok or type(list) ~= "table" then return true end
	for _, p in ipairs(list) do
		if p.pane == pane then return true end
	end
	return false
end

local function track_timer(state: any, ms: number, fn: () -> ()): number
	next_timer_id += 1
	local tid = next_timer_id
	local handle = tern.timer(ms, function()
		if state and state.timers then
			state.timers[tid] = nil
		end
		fn()
	end)
	if state and state.timers then
		state.timers[tid] = handle
	end
	return tid
end

local function cancel_timer(state: any, tid: number?)
	if not tid or not state or not state.timers then return end
	local handle = state.timers[tid]
	if handle then
		pcall(function() handle:cancel() end)
		state.timers[tid] = nil
	end
end

local function kill_child(state: any, child: any)
	if not child then return end
	local pid = child.pid
	pcall(function() child:kill() end)
	if pid and state and state.children then
		state.children[pid] = nil
	end
end

local function spawn_node_json(
	state: any,
	argv: { string },
	timeout_ms: number,
	on_done: (ok: boolean, data: any, err_msg: string?) -> ()
): any
	local out_chunks: { string } = {}
	local err_chunks: { string } = {}
	local finished = false
	local child_ref: any = nil
	local timer_id: number? = nil

	local function complete(ok: boolean, data: any, err_msg: string?)
		if finished then return end
		finished = true
		cancel_timer(state, timer_id)
		if child_ref and child_ref.pid and state.children then
			state.children[child_ref.pid] = nil
		end
		on_done(ok, data, err_msg)
	end

	local ok, child_or_err = pcall(function()
		return tern.process.spawn(argv, {
			split = "chunks",
			stdout = function(chunk)
				if not finished and chunk ~= "" then
					out_chunks[#out_chunks + 1] = chunk
				end
			end,
			stderr = function(chunk)
				if not finished and chunk ~= "" and #err_chunks < 32 then
					err_chunks[#err_chunks + 1] = chunk
				end
			end,
			exit = function(res)
				if finished then return end
				local raw_out = table.concat(out_chunks)
				local raw_err = trim(table.concat(err_chunks))
				if raw_err == "" then
					raw_err = trim(res.stderr or "")
				end
				if raw_out ~= "" then
					local okj, parsed = pcall(tern.json.decode, raw_out)
					if okj and type(parsed) == "table" then
						if parsed.ok == false then
							complete(false, parsed, tostring(parsed.error or "operation failed"))
						else
							complete(true, parsed, nil)
						end
						return
					end
				end
				if res.status ~= 0 then
					local detail = raw_err ~= "" and raw_err or ("process exited " .. tostring(res.status))
					complete(false, nil, detail:sub(1, 240))
				else
					complete(false, nil, "invalid JSON response")
				end
			end,
		})
	end)

	if not ok or not child_or_err then
		complete(false, nil, "Node.js unavailable: " .. tostring(child_or_err):sub(1, 200))
		return nil
	end

	child_ref = child_or_err
	if child_ref.pid then
		state.children[child_ref.pid] = child_ref
	end

	timer_id = track_timer(state, timeout_ms, function()
		if not finished then
			kill_child(state, child_ref)
			complete(false, nil, "operation timed out")
		end
	end)

	return child_ref
end

local function spawn_git_stdout(
	state: any,
	argv: { string },
	timeout_ms: number,
	on_done: (ok: boolean, stdout: string) -> ()
): any
	local out_chunks: { string } = {}
	local out_bytes = 0
	local finished = false
	local child_ref: any = nil
	local timer_id: number? = nil

	local function complete(ok: boolean, stdout: string)
		if finished then return end
		finished = true
		cancel_timer(state, timer_id)
		if child_ref and child_ref.pid and state.children then
			state.children[child_ref.pid] = nil
		end
		on_done(ok, stdout)
	end

	local ok, child_or_err = pcall(function()
		return tern.process.spawn(argv, {
			split = "chunks",
			stdout = function(chunk)
				if not finished and chunk ~= "" and out_bytes < MAX_GIT_DIFF_BUFFER then
					out_chunks[#out_chunks + 1] = chunk
					out_bytes += #chunk
				end
			end,
			exit = function(res)
				if finished then return end
				if res.status == 0 then
					complete(true, table.concat(out_chunks))
				else
					complete(false, "")
				end
			end,
		})
	end)

	if not ok or not child_or_err then
		complete(false, "")
		return nil
	end

	child_ref = child_or_err
	if child_ref.pid then
		state.children[child_ref.pid] = child_ref
	end

	timer_id = track_timer(state, timeout_ms, function()
		if not finished then
			kill_child(state, child_ref)
			complete(false, "")
		end
	end)

	return child_ref
end

local function count_lines(text: string): number
	local len = #text
	if len == 0 then return 0 end
	local count = 0
	local pos = 1
	while true do
		local nl = string.find(text, "\n", pos, true)
		if not nl then break end
		count += 1
		pos = nl + 1
	end
	if string.byte(text, len) == 10 then
		return count
	end
	return count + 1
end

local function truncate_utf8_bytes(str: string, max_bytes: number): string
	if #str <= max_bytes then return str end
	if max_bytes <= 0 then return "" end
	local i = max_bytes
	while i > 0 do
		local b = string.byte(str, i)
		if b < 0x80 or b >= 0xC0 then
			local need = if b < 0x80 then 1
				elseif b < 0xE0 then 2
				elseif b < 0xF0 then 3
				else 4
			if i + need - 1 <= max_bytes then
				return string.sub(str, 1, i + need - 1)
			end
			return string.sub(str, 1, i - 1)
		end
		i -= 1
	end
	return ""
end

local function synthesize_untracked_diff(rel_path: string, text: string): string
	if #text == 0 then
		return "--- /dev/null\n+++ b/" .. rel_path .. "\n"
	end
	local normalized = (text:gsub("\r\n", "\n"))
	local ends_with_nl = normalized:sub(-1) == "\n"
	local content = if ends_with_nl then normalized:sub(1, -2) else normalized
	local raw_lines = string.split(content, "\n")
	local out = table.create(#raw_lines)
	for i, line in ipairs(raw_lines) do
		out[i] = "+" .. line
	end
	local body = table.concat(out, "\n")
	local suffix = if ends_with_nl then "\n" else "\n\\ No newline at end of file\n"
	return "--- /dev/null\n+++ b/" .. rel_path .. "\n@@ -0,0 +1," .. tostring(#raw_lines) .. " @@\n" .. body .. suffix
end

local function match_hunk_new_start(line: string): number?
	if line:sub(1, 4) ~= "@@ -" then return nil end
	local _, p = line:find("^@@ %-%d+", 1)
	if not p then return nil end
	local _, p2 = line:find("^,%d+", p + 1)
	if p2 then p = p2 end
	local _, p3, start_str = line:find("^ %+(%d+)", p + 1)
	if not p3 or not start_str then return nil end
	local _, p4 = line:find("^,%d+", p3 + 1)
	if p4 then p3 = p4 end
	if line:sub(p3 + 1, p3 + 3) ~= " @@" then return nil end
	return tonumber(start_str)
end

local function parse_diff_marks(diff_text: string, total_lines: number): { DiffMark }
	if diff_text == "" or total_lines <= 0 then
		return {}
	end

	local marks_by_line: { [number]: string } = {}
	local in_hunk = false
	local new_line = 1
	local del_count = 0
	local add_lines: { number } = {}

	local function set_mark(line: number, tone: string)
		if line < 1 or line > total_lines then return end
		local prev = marks_by_line[line]
		if not prev or (MARK_TONE_PRIORITY[tone] or 0) > (MARK_TONE_PRIORITY[prev] or 0) then
			marks_by_line[line] = tone
		end
	end

	local function flush()
		local add_n = #add_lines
		if add_n > 0 and del_count == 0 then
			for i = 1, add_n do
				set_mark(add_lines[i], "success")
			end
		elseif add_n > 0 and del_count > 0 then
			local mod_count = math.min(add_n, del_count)
			for i = 1, mod_count do
				set_mark(add_lines[i], "warning")
			end
			for i = mod_count + 1, add_n do
				set_mark(add_lines[i], "success")
			end
		elseif del_count > 0 and total_lines > 0 then
			set_mark(math.max(1, math.min(total_lines, new_line)), "error")
		end
		del_count = 0
		if add_n > 0 then
			add_lines = {}
		end
	end

	local raw_lines = string.split((diff_text:gsub("\r\n", "\n")), "\n")
	for i = 1, #raw_lines do
		local line = raw_lines[i]
		local hunk_start = match_hunk_new_start(line)
		if hunk_start then
			flush()
			in_hunk = true
			new_line = hunk_start
		elseif in_hunk then
			local prefix = line:sub(1, 1)
			if prefix ~= "\\" then
				if prefix == "-" then
					del_count += 1
				elseif prefix == "+" then
					add_lines[#add_lines + 1] = new_line
					new_line += 1
				elseif prefix == " " or line == "" then
					flush()
					new_line += 1
				else
					flush()
					in_hunk = false
				end
			end
		end
	end
	flush()

	local sorted_lines: { number } = {}
	for line in pairs(marks_by_line) do
		sorted_lines[#sorted_lines + 1] = line
	end
	table.sort(sorted_lines)

	local limit = math.min(#sorted_lines, MAX_DIFF_MARKS)
	local marks = table.create(limit) :: { DiffMark }
	for i = 1, limit do
		local line = sorted_lines[i]
		marks[i] = { line = line, tone = marks_by_line[line] }
	end
	return marks
end

local function parse_snapshot(raw: any): Snapshot?
	if type(raw) ~= "table" or raw.ok ~= true or type(raw.nodes) ~= "table" or type(raw.nodes[""]) ~= "table" then
		return nil
	end
	if type(raw.dirs) ~= "table" then
		return nil
	end
	return {
		root = normalize_root(type(raw.root) == "string" and raw.root or ""),
		rootName = type(raw.rootName) == "string" and raw.rootName or basename_of(raw.root),
		isGitRepo = raw.isGitRepo == true,
		truncated = raw.truncated == true,
		totalFiles = tonumber(raw.totalFiles) or 0,
		totalDirs = tonumber(raw.totalDirs) or 0,
		totalDirty = tonumber(raw.totalDirty) or 0,
		scannedMs = tonumber(raw.scannedMs) or 0,
		dirs = raw.dirs,
		nodes = raw.nodes,
	}
end

local VALID_MARK_TONES: { [string]: boolean } = {
	success = true,
	warning = true,
	error = true,
}

local function parse_preview(raw: any, fallback_path: string, root: string): PreviewData?
	if type(raw) ~= "table" or raw.ok ~= true then return nil end
	local rel = type(raw.path) == "string" and raw.path or fallback_path
	local diff_marks: { DiffMark }? = nil
	if type(raw.diffMarks) == "table" then
		local parsed_marks: { DiffMark } = {}
		for _, entry in ipairs(raw.diffMarks) do
			if type(entry) == "table" then
				local line = entry.line
				local tone = entry.tone
				if type(line) == "number" and line >= 1 and math.floor(line) == line and type(tone) == "string" and VALID_MARK_TONES[tone] then
					parsed_marks[#parsed_marks + 1] = { line = line, tone = tone }
				end
			end
		end
		if #parsed_marks > 0 then
			diff_marks = parsed_marks
		end
	end
	return {
		path = rel,
		absPath = type(raw.absPath) == "string" and raw.absPath or resolve_abs_path(root, rel),
		kind = type(raw.kind) == "string" and raw.kind or "other",
		isMedia = raw.isMedia == true,
		isBinary = raw.isBinary == true,
		truncated = raw.truncated == true,
		size = tonumber(raw.size) or 0,
		lines = tonumber(raw.lines) or 0,
		text = type(raw.text) == "string" and raw.text or nil,
		diff = type(raw.diff) == "string" and raw.diff or nil,
		diffMarks = diff_marks,
		git = type(raw.git) == "string" and raw.git or nil,
	}
end

local function find_file(snapshot: Snapshot?, rel_path: string?): FileEntry?
	if not snapshot or not rel_path or rel_path == "" then return nil end
	local node = snapshot.nodes[parent_dir(rel_path)]
	if not node then return nil end
	for _, f in ipairs(node.files) do
		if f.path == rel_path then return f end
	end
	return nil
end

local function file_icon(file: FileEntry?): string
	if not file then return "doc" end
	if file.kind == "code" then return "code" end
	if file.kind == "config" then return "sliders" end
	if file.kind == "media" then return "sparkle" end
	return "doc"
end

local function files_composition(files: { FileEntry }): { [string]: number }
	local comp: { [string]: number } = { code = 0, doc = 0, media = 0, config = 0, other = 0 }
	for _, f in ipairs(files) do
		local k = KIND_LABEL[f.kind] and f.kind or "other"
		comp[k] += 1
	end
	return comp
end

local function collapse_chain(nodes: { [string]: DirNode }, start_path: string): CollapsedDir?
	local node = nodes[start_path]
	if not node then return nil end
	local segs: { string } = { node.name }
	local guard = 0
	while node.directCount == 0 and #node.childPaths == 1 and guard < 64 do
		local next_node = nodes[node.childPaths[1]]
		if not next_node then break end
		node = next_node
		segs[#segs + 1] = node.name
		guard += 1
	end
	return { node = node, segs = segs }
end

local function is_filtered_mode(state: any): boolean
	return trim(state.query) ~= "" or state.git_only == true
end

local function resolve_drill_node(snapshot: Snapshot, drill_path: string): (DirNode, string)
	local curr = snapshot.nodes[drill_path]
	if curr then
		return curr, drill_path
	end
	local p = drill_path
	while p ~= "" do
		p = parent_dir(p)
		if snapshot.nodes[p] then
			return snapshot.nodes[p], p
		end
	end
	return snapshot.nodes[""], ""
end

local function is_card_collapsed(state: any, card_key: string, card_kind: string): boolean
	if state.card_overrides and state.card_overrides[card_key] ~= nil then
		return state.card_overrides[card_key] == true
	end
	if card_kind == "current" then
		return false
	end
	return state.compact_cards == true
end

local function toggle_card_collapse(state: any, card_key: string, card_kind: string)
	local next_val = not is_card_collapsed(state, card_key, card_kind)
	local default_val = (card_kind ~= "current") and (state.compact_cards == true)
	state.card_overrides[card_key] = if next_val == default_val then nil else next_val
	state.collapse_ver = (state.collapse_ver or 0) + 1
end

local function file_preview_summary(files: { FileEntry }): string
	if #files == 0 then
		return "Empty folder"
	end
	local names: { string } = {}
	local shown = math.min(#files, 3)
	for i = 1, shown do
		names[i] = files[i].name
	end
	local summary = table.concat(names, " · ")
	if #files > 3 then
		summary = summary .. "  +" .. tostring(#files - 3)
	end
	return summary
end

local function validate_sort_by(raw: any): string
	if type(raw) == "string" and SORT_OPTION_BY_ID[raw] ~= nil then
		return raw
	end
	return DEFAULT_SORT_BY
end

local function validate_sort_dir(raw: any, fallback: string): string
	if raw == "asc" or raw == "desc" then
		return raw
	end
	return fallback
end

local function read_appearance_prefs(): (string, string)
	local bg_style = DEFAULT_BG_STYLE
	local drawer_style = DEFAULT_DRAWER_STYLE
	local ok, stored = pcall(tern.kv.get, KV_APPEARANCE_KEY)
	if ok and type(stored) == "table" then
		if type(stored.bg_style) == "string" and BG_OPTION_BY_ID[stored.bg_style] ~= nil then
			bg_style = stored.bg_style
		end
		if type(stored.drawer_style) == "string" and DRAWER_OPTION_BY_ID[stored.drawer_style] ~= nil then
			drawer_style = stored.drawer_style
		end
	end
	return bg_style, drawer_style
end

local function read_manual_orders(): ManualOrderMap
	local out: ManualOrderMap = {}
	local ok, stored = pcall(tern.kv.get, KV_MANUAL_ORDER_KEY)
	if not ok or type(stored) ~= "table" then
		return out
	end
	for k, v in pairs(stored) do
		if type(k) == "string" and type(v) == "table" then
			local list: { string } = {}
			for _, item in ipairs(v) do
				if type(item) == "string" and item ~= "" then
					list[#list + 1] = item
				end
			end
			if #list > 0 then
				out[k] = list
			end
		end
	end
	return out
end

local function manual_order_key(root: string, drill_path: string): string
	local norm = normalize_root(root)
	if tern.runtime.os == "windows" then
		norm = norm:lower()
	end
	return norm .. "::" .. (drill_path or "")
end

local function compare_numbers(a: number, b: number, dir: string): number
	if a == b then return 0 end
	if dir == "asc" then
		return a < b and -1 or 1
	end
	return a > b and -1 or 1
end

local function compare_names(a: string, b: string, dir: string): number
	local la = a:lower()
	local lb = b:lower()
	if la == lb then
		if a == b then return 0 end
		if dir == "asc" then
			return a < b and -1 or 1
		end
		return a > b and -1 or 1
	end
	if dir == "asc" then
		return la < lb and -1 or 1
	end
	return la > lb and -1 or 1
end

local function card_visual_weight(snapshot: Snapshot?, node: DirNode): number
	local child_count = #node.childPaths
	local file_count = #node.files
	if child_count == 0 then
		if file_count == 0 then
			return 32
		end
		return math.min(file_count, LEAF_CLAMP) * 28 + (file_count > LEAF_CLAMP and 28 or 0)
	end
	if snapshot == nil then
		return child_count * 70 + math.min(file_count, LEAF_CLAMP) * 28
	end

	local weight = 0
	if file_count > 0 then
		weight += math.min(file_count, DIRECT_STRIP_CLAMP) * 28
			+ (file_count > DIRECT_STRIP_CLAMP and 28 or 0)
			+ 16
	end

	local visible_subs = math.min(child_count, SUB_CLAMP)
	for i = 1, visible_subs do
		local cp = node.childPaths[i]
		local col = collapse_chain(snapshot.nodes, cp)
		local snode = if col then col.node else snapshot.nodes[cp]
		weight += 58
		if snode and #snode.childPaths > 0 then
			weight += 24 * math.ceil(math.min(#snode.childPaths, CHIP_CLAMP) / 3)
		else
			weight += 18
		end
	end

	if child_count > SUB_CLAMP then
		weight += 28
	end

	return weight
end

local function search_card_visual_weight(grp: SearchCard): number
	local file_count = #grp.files
	return math.min(file_count, SEARCH_ROW_CLAMP) * 28 + (file_count > SEARCH_ROW_CLAMP and 28 or 0)
end

local function sort_files(files: { FileEntry }, sort_by: string, sort_dir: string): { FileEntry }
	local out = table.create(#files) :: { FileEntry }
	for i = 1, #files do
		out[i] = files[i]
	end
	if #out <= 1 then
		return out
	end

	table.sort(out, function(a: FileEntry, b: FileEntry): boolean
		if sort_by == "name" then
			local c = compare_names(a.name, b.name, sort_dir)
			if c ~= 0 then return c < 0 end
			return a.path < b.path
		elseif sort_by == "size" then
			local c = compare_numbers(a.size or 0, b.size or 0, sort_dir)
			if c ~= 0 then return c < 0 end
			return compare_names(a.name, b.name, "asc") < 0
		elseif sort_by == "card_size" then
			local c = compare_names(a.name, b.name, "asc")
			if c ~= 0 then return c < 0 end
			return a.path < b.path
		elseif sort_by == "modified" then
			local c = compare_numbers(a.mtimeMs or 0, b.mtimeMs or 0, sort_dir)
			if c ~= 0 then return c < 0 end
			return compare_names(a.name, b.name, "asc") < 0
		elseif sort_by == "created" then
			local c = compare_numbers(a.birthtimeMs or 0, b.birthtimeMs or 0, sort_dir)
			if c ~= 0 then return c < 0 end
			return compare_names(a.name, b.name, "asc") < 0
		end

		local ad = a.git ~= nil
		local bd = b.git ~= nil
		if ad ~= bd then return ad end
		local mtime_dir = sort_by == "git" and sort_dir or "desc"
		local c = compare_numbers(a.mtimeMs or 0, b.mtimeMs or 0, mtime_dir)
		if c ~= 0 then return c < 0 end
		return compare_names(a.name, b.name, "asc") < 0
	end)

	return out
end

local function sort_collapsed_dirs(
	cols: { CollapsedDir },
	sort_by: string,
	sort_dir: string,
	manual_list: { string }?,
	snapshot: Snapshot?
): { CollapsedDir }
	local out = table.create(#cols) :: { CollapsedDir }
	for i = 1, #cols do
		out[i] = cols[i]
	end
	if #out <= 1 then
		return out
	end

	local rank: { [string]: number }? = nil
	if sort_by == "manual" and manual_list ~= nil then
		local map: { [string]: number } = {}
		for i, path in ipairs(manual_list) do
			if map[path] == nil then
				map[path] = i
			end
		end
		rank = map
	end

	local weights: { [CollapsedDir]: number }? = nil
	if sort_by == "card_size" then
		local wmap: { [CollapsedDir]: number } = {}
		for _, col in ipairs(out) do
			wmap[col] = card_visual_weight(snapshot, col.node)
		end
		weights = wmap
	end

	local function display_name(col: CollapsedDir): string
		return table.concat(col.segs, "/")
	end

	table.sort(out, function(a: CollapsedDir, b: CollapsedDir): boolean
		if rank ~= nil then
			local ra = rank[a.node.path]
			local rb = rank[b.node.path]
			if ra ~= nil and rb ~= nil then
				return ra < rb
			elseif ra ~= nil then
				return true
			elseif rb ~= nil then
				return false
			end
			local ad = a.node.dirtyCount > 0
			local bd = b.node.dirtyCount > 0
			if ad ~= bd then return ad end
			local c = compare_numbers(a.node.totalFiles, b.node.totalFiles, "desc")
			if c ~= 0 then return c < 0 end
			return compare_names(display_name(a), display_name(b), "asc") < 0
		end

		if sort_by == "name" then
			local c = compare_names(display_name(a), display_name(b), sort_dir)
			if c ~= 0 then return c < 0 end
			return a.node.path < b.node.path
		elseif sort_by == "size" then
			local c = compare_numbers(a.node.totalBytes or 0, b.node.totalBytes or 0, sort_dir)
			if c ~= 0 then return c < 0 end
			return compare_names(display_name(a), display_name(b), "asc") < 0
		elseif sort_by == "card_size" then
			local wa = if weights then weights[a] else card_visual_weight(snapshot, a.node)
			local wb = if weights then weights[b] else card_visual_weight(snapshot, b.node)
			local c = compare_numbers(wa, wb, sort_dir)
			if c ~= 0 then return c < 0 end
			local cf = compare_numbers(a.node.totalFiles, b.node.totalFiles, sort_dir)
			if cf ~= 0 then return cf < 0 end
			return compare_names(display_name(a), display_name(b), "asc") < 0
		elseif sort_by == "modified" then
			local c = compare_numbers(a.node.latestMtimeMs or 0, b.node.latestMtimeMs or 0, sort_dir)
			if c ~= 0 then return c < 0 end
			return compare_names(display_name(a), display_name(b), "asc") < 0
		elseif sort_by == "created" then
			local c = compare_numbers(a.node.birthtimeMs or 0, b.node.birthtimeMs or 0, sort_dir)
			if c ~= 0 then return c < 0 end
			return compare_names(display_name(a), display_name(b), "asc") < 0
		end

		local ad = a.node.dirtyCount > 0
		local bd = b.node.dirtyCount > 0
		if ad ~= bd then return ad end
		local count_dir = sort_by == "git" and sort_dir or "desc"
		local c = compare_numbers(a.node.totalFiles, b.node.totalFiles, count_dir)
		if c ~= 0 then return c < 0 end
		return compare_names(display_name(a), display_name(b), "asc") < 0
	end)

	return out
end

local function browse_projection(state: any, snapshot: Snapshot, drill_path: string, expanded_cards: { [string]: boolean }): Projection
	local curr, resolved_path = resolve_drill_node(snapshot, drill_path)
	local sort_by = state.sort_by or DEFAULT_SORT_BY
	local sort_dir = state.sort_dir or DEFAULT_SORT_DIR
	local cards: { BrowseCard } = {}
	local visible_files: { FileEntry } = {}
	local row_count = 0

	if #curr.files > 0 then
		local is_leaf_focus = (#curr.childPaths == 0)
		local ckey = "__current__:" .. resolved_path
		local sorted_curr_files = sort_files(curr.files, sort_by, sort_dir)
		cards[#cards + 1] = {
			card_kind = "current",
			key = ckey,
			col = nil,
			node = curr,
			files = sorted_curr_files,
			unclamped = is_leaf_focus,
		}
		if not is_card_collapsed(state, ckey, "current") then
			local limit = (is_leaf_focus or expanded_cards[ckey]) and #sorted_curr_files or math.min(#sorted_curr_files, LEAF_CLAMP)
			for i = 1, limit do
				visible_files[#visible_files + 1] = sorted_curr_files[i]
				row_count += 1
			end
		end
	end

	local child_cols: { CollapsedDir } = {}
	for _, child_path in ipairs(curr.childPaths) do
		local col = collapse_chain(snapshot.nodes, child_path)
		if col then
			child_cols[#child_cols + 1] = col
		end
	end

	local manual_list: { string }? = nil
	if sort_by == "manual" and state.manual_orders then
		manual_list = state.manual_orders[manual_order_key(state.root, resolved_path)]
	end
	local sorted_cols = sort_collapsed_dirs(child_cols, sort_by, sort_dir, manual_list, snapshot)

	for _, col in ipairs(sorted_cols) do
		local cnode = col.node
		local sorted_files = sort_files(cnode.files, sort_by, sort_dir)
		if #cnode.childPaths > 0 then
			cards[#cards + 1] = {
				card_kind = "nonleaf",
				key = cnode.path,
				col = col,
				node = cnode,
				files = sorted_files,
				unclamped = false,
			}
			if not is_card_collapsed(state, cnode.path, "nonleaf") then
				local direct_limit = math.min(#sorted_files, DIRECT_STRIP_CLAMP)
				for i = 1, direct_limit do
					visible_files[#visible_files + 1] = sorted_files[i]
					row_count += 1
				end
			end
		else
			cards[#cards + 1] = {
				card_kind = "leaf",
				key = cnode.path,
				col = col,
				node = cnode,
				files = sorted_files,
				unclamped = false,
			}
			if not is_card_collapsed(state, cnode.path, "leaf") then
				local limit = expanded_cards[cnode.path] and #sorted_files or math.min(#sorted_files, LEAF_CLAMP)
				for i = 1, limit do
					visible_files[#visible_files + 1] = sorted_files[i]
					row_count += 1
				end
			end
		end
	end

	return {
		mode = "browse",
		resolved_drill_path = resolved_path,
		browse_cards = cards,
		search_folder_cards = {},
		search_cards = {},
		omitted_cards = 0,
		visible_files = visible_files,
		card_count = #cards,
		row_count = row_count,
	}
end

local function token_matches_name(name_lower: string, path_lower: string, tok: string): boolean
	if name_lower:find(tok, 1, true) ~= nil then
		return true
	end
	if tok:find("/", 1, true) ~= nil then
		local tail = tok:match("([^/]+)/*$")
		if tail and name_lower:find(tail, 1, true) ~= nil and path_lower:find(tok, 1, true) ~= nil then
			return true
		end
	end
	return false
end

local function search_projection(
	state: any,
	snapshot: Snapshot,
	resolved_drill_path: string,
	query: string,
	git_only: boolean,
	sort_by: string,
	sort_dir: string,
	expanded_cards: { [string]: boolean }
): Projection
	local tokens: { string } = {}
	for tok in trim(query):lower():gmatch("%S+") do
		tokens[#tokens + 1] = tok
	end

	local folder_cards: { BrowseCard } = {}
	if #tokens > 0 then
		local candidates: { DirNode } = {}
		for _, node in pairs(snapshot.nodes) do
			if node.path ~= "" and ((not git_only) or node.dirtyCount > 0) then
				local path_lower = node.path:lower()
				local name_lower = node.name:lower()
				local hay = path_lower .. " " .. name_lower
				local all_ok = true
				local name_hit = false
				for _, tok in ipairs(tokens) do
					if not hay:find(tok, 1, true) then
						all_ok = false
						break
					end
					if not name_hit and token_matches_name(name_lower, path_lower, tok) then
						name_hit = true
					end
				end
				if all_ok and name_hit then
					candidates[#candidates + 1] = node
				end
			end
		end

		table.sort(candidates, function(a: DirNode, b: DirNode): boolean
			if #a.path ~= #b.path then
				return #a.path < #b.path
			end
			return a.path < b.path
		end)

		local matched_dir_set: { [string]: boolean } = {}
		local matched_cols: { CollapsedDir } = {}
		for _, node in ipairs(candidates) do
			local has_matched_ancestor = false
			local anc = parent_dir(node.path)
			while anc ~= "" do
				if matched_dir_set[anc] then
					has_matched_ancestor = true
					break
				end
				anc = parent_dir(anc)
			end
			if not has_matched_ancestor then
				matched_dir_set[node.path] = true
				matched_cols[#matched_cols + 1] = {
					node = node,
					segs = { node.name },
				}
			end
		end

		local sorted_cols = sort_collapsed_dirs(matched_cols, sort_by, sort_dir, nil, snapshot)
		for _, col in ipairs(sorted_cols) do
			local cnode = col.node
			local raw_files = cnode.files
			if git_only then
				local filtered: { FileEntry } = {}
				for _, f in ipairs(raw_files) do
					if f.git ~= nil then
						filtered[#filtered + 1] = f
					end
				end
				raw_files = filtered
			end
			local sorted_files = sort_files(raw_files, sort_by, sort_dir)
			local pdir = parent_dir(cnode.path)
			folder_cards[#folder_cards + 1] = {
				card_kind = #cnode.childPaths > 0 and "nonleaf" or "leaf",
				key = cnode.path,
				col = col,
				node = cnode,
				files = sorted_files,
				unclamped = false,
				parent_prefix = pdir ~= "" and pdir or nil,
			}
		end
	end

	local grouped: { [string]: SearchCard } = {}
	local order: { SearchCard } = {}

	for _, node in pairs(snapshot.nodes) do
		for _, f in ipairs(node.files) do
			local keep = true
			if git_only and not f.git then
				keep = false
			end
			if keep and #tokens > 0 then
				local path_lower = f.path:lower()
				local name_ext_lower = (f.name .. " " .. f.ext):lower()
				local hay = path_lower .. " " .. name_ext_lower
				local name_hit = false
				for _, tok in ipairs(tokens) do
					if not hay:find(tok, 1, true) then
						keep = false
						break
					end
					if not name_hit and token_matches_name(name_ext_lower, path_lower, tok) then
						name_hit = true
					end
				end
				if keep and not name_hit then
					keep = false
				end
			end
			if keep then
				local dir = f.dir
				local grp = grouped[dir]
				if not grp then
					grp = {
						dir = dir,
						files = {},
						dirty_hits = 0,
						total_bytes = 0,
						latest_mtime = 0,
						latest_birth = 0,
					}
					grouped[dir] = grp
					order[#order + 1] = grp
				end
				grp.files[#grp.files + 1] = f
				if f.git then
					grp.dirty_hits += 1
				end
				grp.total_bytes += (f.size or 0)
				local fmtime = f.mtimeMs or 0
				if fmtime > grp.latest_mtime then
					grp.latest_mtime = fmtime
				end
				local fbirth = f.birthtimeMs or 0
				if fbirth > grp.latest_birth then
					grp.latest_birth = fbirth
				end
			end
		end
	end

	for _, grp in ipairs(order) do
		grp.files = sort_files(grp.files, sort_by, sort_dir)
	end

	table.sort(order, function(a: SearchCard, b: SearchCard): boolean
		if sort_by == "name" then
			local c = compare_names(a.dir, b.dir, sort_dir)
			if c ~= 0 then return c < 0 end
			return a.dir < b.dir
		elseif sort_by == "size" then
			local c = compare_numbers(a.total_bytes, b.total_bytes, sort_dir)
			if c ~= 0 then return c < 0 end
			return compare_names(a.dir, b.dir, "asc") < 0
		elseif sort_by == "card_size" then
			local c = compare_numbers(search_card_visual_weight(a), search_card_visual_weight(b), sort_dir)
			if c ~= 0 then return c < 0 end
			local cf = compare_numbers(#a.files, #b.files, sort_dir)
			if cf ~= 0 then return cf < 0 end
			return compare_names(a.dir, b.dir, "asc") < 0
		elseif sort_by == "modified" then
			local c = compare_numbers(a.latest_mtime, b.latest_mtime, sort_dir)
			if c ~= 0 then return c < 0 end
			return compare_names(a.dir, b.dir, "asc") < 0
		elseif sort_by == "created" then
			local c = compare_numbers(a.latest_birth, b.latest_birth, sort_dir)
			if c ~= 0 then return c < 0 end
			return compare_names(a.dir, b.dir, "asc") < 0
		end

		local ad = a.dirty_hits > 0
		local bd = b.dirty_hits > 0
		if ad ~= bd then return ad end
		local count_dir = sort_by == "git" and sort_dir or "desc"
		local c = compare_numbers(#a.files, #b.files, count_dir)
		if c ~= 0 then return c < 0 end
		return compare_names(a.dir, b.dir, "asc") < 0
	end)

	local shown_folder_cards: { BrowseCard } = {}
	local shown_file_cards: { SearchCard } = {}
	local visible_files: { FileEntry } = {}
	local folder_cap = math.min(#folder_cards, SEARCH_CARD_CAP)
	local file_cap = math.min(#order, math.max(0, SEARCH_CARD_CAP - folder_cap))
	local row_count = 0

	for i = 1, folder_cap do
		local card = folder_cards[i]
		shown_folder_cards[i] = card
		if not is_card_collapsed(state, card.key, card.card_kind) then
			local limit = if card.card_kind == "nonleaf"
				then math.min(#card.files, DIRECT_STRIP_CLAMP)
				elseif expanded_cards[card.key] then #card.files
				else math.min(#card.files, LEAF_CLAMP)
			for j = 1, limit do
				visible_files[#visible_files + 1] = card.files[j]
				row_count += 1
			end
		end
	end

	for i = 1, file_cap do
		local grp = order[i]
		shown_file_cards[i] = grp
		local ekey = "search:" .. grp.dir
		local rlimit = expanded_cards[ekey] and #grp.files or math.min(#grp.files, SEARCH_ROW_CLAMP)
		for j = 1, rlimit do
			visible_files[#visible_files + 1] = grp.files[j]
			row_count += 1
		end
	end

	return {
		mode = "search",
		resolved_drill_path = resolved_drill_path,
		browse_cards = {},
		search_folder_cards = shown_folder_cards,
		search_cards = shown_file_cards,
		omitted_cards = math.max(0, (#folder_cards + #order) - (#shown_folder_cards + #shown_file_cards)),
		visible_files = visible_files,
		card_count = #shown_folder_cards + #shown_file_cards,
		row_count = row_count,
	}
end

local function compute_projection(state: any): Projection
	local snap = state.snapshot
	local drill_path = state.drill_path or ""
	local query = state.query or ""
	local git_only = state.git_only == true
	local sort_by = state.sort_by or DEFAULT_SORT_BY
	local sort_dir = state.sort_dir or DEFAULT_SORT_DIR
	local sort_ver = state.sort_ver or 0
	local expanded_ver = state.expanded_ver or 0
	local collapse_ver = state.collapse_ver or 0

	local cached = state._proj_cache
	if cached
		and cached.snap == snap
		and cached.drill_path == drill_path
		and cached.query == query
		and cached.git_only == git_only
		and cached.sort_by == sort_by
		and cached.sort_dir == sort_dir
		and cached.sort_ver == sort_ver
		and cached.expanded_ver == expanded_ver
		and cached.collapse_ver == collapse_ver
	then
		return cached.proj
	end

	local proj: Projection
	if not snap then
		proj = {
			mode = is_filtered_mode(state) and "search" or "browse",
			resolved_drill_path = drill_path,
			browse_cards = {},
			search_folder_cards = {},
			search_cards = {},
			omitted_cards = 0,
			visible_files = {},
			card_count = 0,
			row_count = 0,
		}
	else
		local _, resolved = resolve_drill_node(snap, drill_path)
		if is_filtered_mode(state) then
			proj = search_projection(state, snap, resolved, query, git_only, sort_by, sort_dir, state.expanded_cards)
		else
			proj = browse_projection(state, snap, resolved, state.expanded_cards)
		end
	end

	state._proj_cache = {
		snap = snap,
		drill_path = drill_path,
		query = query,
		git_only = git_only,
		sort_by = sort_by,
		sort_dir = sort_dir,
		sort_ver = sort_ver,
		expanded_ver = expanded_ver,
		collapse_ver = collapse_ver,
		proj = proj,
	}
	return proj
end

local function is_path_visible(proj: Projection, rel_path: string?): boolean
	if not rel_path or rel_path == "" then return false end
	for _, f in ipairs(proj.visible_files) do
		if f.path == rel_path then return true end
	end
	return false
end

local function selected_visible_path(state: any): string?
	if not state.selected_path or not state.snapshot then return nil end
	if is_path_visible(compute_projection(state), state.selected_path) then
		return state.selected_path
	end
	return nil
end

local function set_drill_path(state: any, raw_path: string)
	if state.snapshot then
		local _, resolved = resolve_drill_node(state.snapshot, raw_path)
		state.drill_path = resolved
	else
		state.drill_path = raw_path
	end
end

local function cache_touch_order(order: { string }, rel_path: string)
	for i = #order, 1, -1 do
		if order[i] == rel_path then
			table.remove(order, i)
			break
		end
	end
	order[#order + 1] = rel_path
end

local function cache_get_preview(state: any, rel_path: string): PreviewData?
	local cache = state.preview_cache
	if not cache then return nil end
	local entry = cache[rel_path]
	if not entry then return nil end
	if state.preview_cache_order then
		cache_touch_order(state.preview_cache_order, rel_path)
	end
	return entry
end

local function cache_put_preview(state: any, rel_path: string, preview_data: PreviewData)
	if not state.preview_cache then
		state.preview_cache = {}
	end
	if not state.preview_cache_order then
		state.preview_cache_order = {}
	end
	state.preview_cache[rel_path] = preview_data
	local order = state.preview_cache_order
	cache_touch_order(order, rel_path)
	while #order > PREVIEW_CACHE_CAP do
		local oldest = table.remove(order, 1)
		if oldest then
			state.preview_cache[oldest] = nil
		end
	end
end

local function clear_preview_cache(state: any)
	state.preview_cache = {}
	state.preview_cache_order = {}
end

local function root_cache_key(root: string, show_hidden: boolean): string
	local norm = normalize_root(root)
	if tern.runtime.os == "windows" then
		norm = norm:lower()
	end
	return norm .. "::" .. (show_hidden and "1" or "0")
end

local function cache_put_root(state: any, root: string, show_hidden: boolean, snap: Snapshot, sig: string)
	local norm = normalize_root(root)
	if norm == "" then
		return
	end
	if not state.root_cache then
		state.root_cache = {}
	end
	if not state.root_cache_order then
		state.root_cache_order = {}
	end
	local key = root_cache_key(norm, show_hidden)
	state.root_cache[key] = {
		root = norm,
		show_hidden = show_hidden == true,
		snapshot = snap,
		snapshot_sig = sig,
	}
	local order = state.root_cache_order
	cache_touch_order(order, key)
	while #order > ROOT_CACHE_CAP do
		local oldest = table.remove(order, 1)
		if oldest then
			state.root_cache[oldest] = nil
		end
	end
end

local function cache_get_root(state: any, root: string, show_hidden: boolean): CachedRootEntry?
	local cache = state.root_cache
	if not cache then
		return nil
	end
	local norm = normalize_root(root)
	if norm == "" then
		return nil
	end
	local key = root_cache_key(norm, show_hidden)
	local entry = cache[key]
	if not entry then
		return nil
	end
	if state.root_cache_order then
		cache_touch_order(state.root_cache_order, key)
	end
	return entry
end

local function cache_delete_root(state: any, root: string, show_hidden: boolean)
	local cache = state.root_cache
	if not cache then
		return
	end
	local norm = normalize_root(root)
	if norm == "" then
		return
	end
	local key = root_cache_key(norm, show_hidden)
	cache[key] = nil
	local order = state.root_cache_order
	if order then
		for i = #order, 1, -1 do
			if order[i] == key then
				table.remove(order, i)
				break
			end
		end
	end
end

local function is_wide_layout(state: any, cols_override: number?): boolean
	if cols_override ~= nil then
		return cols_override >= WIDE_COLS
	end
	return state.layout_wide == true
end

local function cancel_wide_settle(state: any)
	if state.wide_settle_timer then
		cancel_timer(state, state.wide_settle_timer)
		state.wide_settle_timer = nil
	end
end

local function cancel_pending_drawer(state: any)
	if state.pending_drawer_timer then
		cancel_timer(state, state.pending_drawer_timer)
		state.pending_drawer_timer = nil
	end
	state.pending_drawer_path = nil
end

local function cancel_preview_debounce(state: any)
	if state.preview_debounce_timer then
		cancel_timer(state, state.preview_debounce_timer)
		state.preview_debounce_timer = nil
	end
end

local function stop_preview(state: any)
	cancel_pending_drawer(state)
	cancel_preview_debounce(state)
	if state.preview_child then
		kill_child(state, state.preview_child)
		state.preview_child = nil
	end
	state.preview_loading = false
end

local function dismiss_narrow_drawer(state: any)
	cancel_pending_drawer(state)
	if state.narrow_preview_open then
		state.narrow_preview_open = false
		stop_preview(state)
	end
end

local function default_preview_tab(state: any): string
	return state.git_only and "diff" or "primary"
end

local function clear_selection(state: any)
	cancel_pending_drawer(state)
	stop_preview(state)
	state.preview_seq += 1
	state.selected_path = nil
	state.preview = nil
	state.preview_error = nil
	state.preview_tab = default_preview_tab(state)
	state.narrow_preview_open = false
end

local function fetch_git_diff_async(
	state: any,
	cx: BlockCx,
	root: string,
	abs_path: string,
	seq: number,
	on_diff: (diff_text: string) -> ()
)
	local root_os = os_path(root)
	local target_os = os_path(abs_path)
	local attempts: { { string } } = {
		{ "git", "-C", root_os, "diff", "HEAD", "--", target_os },
		{ "git", "-C", root_os, "diff", "--cached", "--", target_os },
		{ "git", "-C", root_os, "diff", "--", target_os },
	}

	local function run_attempt(idx: number)
		if state.preview_seq ~= seq or not pane_alive(cx.pane) then
			return
		end
		if idx > #attempts then
			state.preview_child = nil
			on_diff("")
			return
		end
		local child = spawn_git_stdout(state, attempts[idx], GIT_DIFF_TIMEOUT_MS, function(ok, stdout)
			if state.preview_seq ~= seq then
				return
			end
			state.preview_child = nil
			if not pane_alive(cx.pane) then
				return
			end
			if ok and stdout ~= "" then
				on_diff(stdout)
				return
			end
			run_attempt(idx + 1)
		end)
		if child ~= nil and state.preview_seq == seq then
			state.preview_child = child
		end
	end

	run_attempt(1)
end

local function try_native_preview(
	state: any,
	cx: BlockCx,
	rel_path: string,
	root: string,
	file: FileEntry?,
	seq: number
): boolean
	if file == nil then return false end

	local ext = (file.ext or ""):lower()
	local is_media = MEDIA_EXTS[ext] == true
	local should_read_text = (not is_media) or (ext == "svg")
	local abs_posix = resolve_abs_path(root, rel_path)
	local abs_os = os_path(abs_posix)

	if not should_read_text then
		local p: PreviewData = {
			path = rel_path,
			absPath = abs_posix,
			kind = "media",
			isMedia = true,
			isBinary = false,
			truncated = false,
			size = file.size,
			lines = 0,
			text = nil,
			diff = nil,
			diffMarks = nil,
			git = file.git,
		}
		state.preview = p
		state.preview_loading = false
		state.preview_error = nil
		cache_put_preview(state, rel_path, p)
		return true
	end

	if file.size > MAX_PREVIEW_BYTES then
		return false
	end

	local ok_read, raw = pcall(tern.fs.read, abs_os, MAX_PREVIEW_BYTES)
	if not ok_read or type(raw) ~= "string" then
		return false
	end

	local probe = raw:sub(1, math.min(#raw, BINARY_PROBE_BYTES))
	local is_binary = probe:find("\0", 1, true) ~= nil
	local text: string? = if is_binary then nil else raw
	local lines = if is_binary then 0 else count_lines(raw)
	local diff: string? = nil
	local diff_marks: { DiffMark }? = nil
	local needs_async_git = false

	if not is_binary and file.git ~= nil then
		if file.git == "U" and #raw <= MAX_UNTRACKED_DIFF_BYTES then
			local syn = synthesize_untracked_diff(rel_path, raw)
			diff_marks = parse_diff_marks(syn, lines)
			diff = truncate_utf8_bytes(syn, MAX_PREVIEW_BYTES)
		elseif TRACKED_DIFF_STATUSES[file.git] then
			needs_async_git = true
		end
	end

	local p: PreviewData = {
		path = rel_path,
		absPath = abs_posix,
		kind = file.kind,
		isMedia = is_media,
		isBinary = is_binary,
		truncated = false,
		size = #raw,
		lines = lines,
		text = text,
		diff = diff,
		diffMarks = diff_marks,
		git = file.git,
	}

	state.preview = p
	state.preview_loading = false
	state.preview_error = nil

	if not needs_async_git then
		cache_put_preview(state, rel_path, p)
		return true
	end

	fetch_git_diff_async(state, cx, root, abs_posix, seq, function(raw_diff: string)
		if state.preview_seq ~= seq or not pane_alive(cx.pane) then
			return
		end
		if raw_diff ~= "" then
			p.diffMarks = parse_diff_marks(raw_diff, lines)
			p.diff = truncate_utf8_bytes(raw_diff, MAX_PREVIEW_BYTES)
		end
		if same_root(state.root, root) then
			cache_put_preview(state, rel_path, p)
		end
		state.preview = p
		cx:render()
	end)
	return true
end

local function load_preview(state: any, cx: BlockCx, rel_path: string, force: boolean?)
	if rel_path == "" then return end
	if not force and state.selected_path == rel_path and state.preview and state.preview.path == rel_path and not state.preview_loading then
		cancel_pending_drawer(state)
		cancel_preview_debounce(state)
		return
	end

	if not force then
		local cached = cache_get_preview(state, rel_path)
		if cached then
			stop_preview(state)
			state.preview_seq += 1
			state.selected_path = rel_path
			state.preview = cached
			state.preview_loading = false
			state.preview_error = nil
			state.preview_tab = default_preview_tab(state)
			return
		end
	end

	stop_preview(state)
	state.selected_path = rel_path
	state.preview_tab = default_preview_tab(state)
	state.preview_loading = true
	state.preview_error = nil
	if not state.preview or state.preview.path ~= rel_path then
		state.preview = nil
	end

	state.preview_seq += 1
	local seq = state.preview_seq
	local root = state.root

	local f = state.snapshot and find_file(state.snapshot, rel_path)
	if try_native_preview(state, cx, rel_path, root, f, seq) then
		return
	end

	local argv: { string } = { "node", DIR .. "/helpers/fileops.js", "preview", root, rel_path }
	if f and not f.git then
		argv[#argv + 1] = "--no-git"
	end

	state.preview_child = spawn_node_json(
		state,
		argv,
		FILEOP_TIMEOUT_MS,
		function(ok, parsed, err_msg)
			if state.preview_seq ~= seq then return end
			state.preview_child = nil
			state.preview_loading = false
			if not pane_alive(cx.pane) then return end
			if ok then
				local p = parse_preview(parsed, rel_path, root)
				if p then
					if same_root(state.root, root) then
						cache_put_preview(state, rel_path, p)
					end
					state.preview = p
					state.preview_error = nil
				else
					state.preview = nil
					state.preview_error = "Invalid preview payload"
				end
			else
				state.preview = nil
				state.preview_error = err_msg or "Failed to load preview"
			end
			cx:render()
		end
	)
end

local function select_file(state: any, cx: BlockCx, rel_path: string, open_drawer_if_narrow: boolean)
	local narrow = not is_wide_layout(state)
	if open_drawer_if_narrow and narrow and not state.narrow_preview_open then
		cancel_pending_drawer(state)
		state.selected_path = rel_path
		state.pending_drawer_path = rel_path
		state.pending_drawer_timer = track_timer(state, NARROW_DRAWER_DELAY_MS, function()
			state.pending_drawer_timer = nil
			local target = state.pending_drawer_path
			state.pending_drawer_path = nil
			if not target or state.selected_path ~= target or not pane_alive(cx.pane) or state.modal ~= nil or is_wide_layout(state) then
				return
			end
			state.narrow_preview_open = true
			load_preview(state, cx, target, false)
			cx:render()
		end)
		return
	end

	cancel_pending_drawer(state)
	state.selected_path = rel_path
	if open_drawer_if_narrow and narrow then
		state.narrow_preview_open = true
	end
	load_preview(state, cx, rel_path, false)
end

local function ensure_selection_for_view(state: any, cx: BlockCx, cols_override: number?, debounce_auto: boolean?)
	if not state.snapshot then return end
	local proj = compute_projection(state)
	local wide = is_wide_layout(state, cols_override)
	local preview_visible = wide or state.narrow_preview_open
	local selected_missing = state.selected_path ~= nil and not is_path_visible(proj, state.selected_path)

	if not preview_visible then
		stop_preview(state)
		if selected_missing then
			clear_selection(state)
		end
		return
	end

	local next_path: string? = nil
	if selected_missing then
		if #proj.visible_files > 0 then
			next_path = proj.visible_files[1].path
		else
			clear_selection(state)
			return
		end
	elseif wide and not state.selected_path and #proj.visible_files > 0 then
		next_path = proj.visible_files[1].path
	elseif wide and state.selected_path and (not state.preview or state.preview.path ~= state.selected_path) and not state.preview_loading and not state.preview_error then
		next_path = state.selected_path
	end

	if not next_path then return end

	if cache_get_preview(state, next_path) then
		load_preview(state, cx, next_path, false)
		return
	end

	if debounce_auto then
		stop_preview(state)
		state.preview_seq += 1
		local seq = state.preview_seq
		state.selected_path = next_path
		state.preview = nil
		state.preview_error = nil
		state.preview_tab = default_preview_tab(state)
		state.preview_loading = true
		state.preview_debounce_timer = track_timer(state, PREVIEW_DEBOUNCE_MS, function()
			state.preview_debounce_timer = nil
			if state.preview_seq ~= seq then return end
			if not pane_alive(cx.pane) then return end
			if state.selected_path ~= next_path then return end
			load_preview(state, cx, next_path, false)
			if not state.preview_loading and state.preview ~= nil then
				cx:render()
			end
		end)
	else
		load_preview(state, cx, next_path, false)
	end
end

local function snapshot_signature(snap: Snapshot): string
	local parts: { string } = {
		snap.root,
		tostring(snap.isGitRepo),
		tostring(snap.totalDirty),
	}
	for _, dir in ipairs(snap.dirs) do
		local node = snap.nodes[dir.path]
		if node then
			parts[#parts + 1] = dir.path .. "|" .. tostring(node.dirtyCount)
			for _, f in ipairs(node.files) do
				parts[#parts + 1] = f.path .. "|" .. tostring(f.size) .. "|" .. tostring(f.mtimeMs) .. "|" .. tostring(f.git or "")
			end
		end
	end
	local raw = table.concat(parts, "\n")
	if type(tern.sha256) == "function" then
		return tern.sha256(raw)
	end
	return raw
end

local function file_meta_changed(old_f: FileEntry?, new_f: FileEntry?): boolean
	if new_f == nil or old_f == nil then
		return true
	end
	return old_f.size ~= new_f.size or old_f.mtimeMs ~= new_f.mtimeMs or old_f.git ~= new_f.git
end

local function invalidate_changed_previews(state: any, old_snap: Snapshot?, new_snap: Snapshot): boolean
	local stale: { [string]: boolean } = {}
	local old_lookup: { [string]: FileEntry? } = {}
	if state.preview_cache then
		for rel_path in pairs(state.preview_cache) do
			local old_f = old_snap and find_file(old_snap, rel_path) or nil
			old_lookup[rel_path] = old_f
			local new_f = find_file(new_snap, rel_path)
			if file_meta_changed(old_f, new_f) then
				stale[rel_path] = true
			end
		end
	end
	for rel_path in pairs(stale) do
		state.preview_cache[rel_path] = nil
	end
	if state.preview_cache_order and next(stale) ~= nil then
		for i = #state.preview_cache_order, 1, -1 do
			if stale[state.preview_cache_order[i]] then
				table.remove(state.preview_cache_order, i)
			end
		end
	end

	local sel = state.selected_path
	if type(sel) == "string" and sel ~= "" then
		local new_f = find_file(new_snap, sel)
		if new_f ~= nil then
			local old_f = old_lookup[sel]
			if old_f == nil and old_snap ~= nil and not stale[sel] then
				old_f = find_file(old_snap, sel)
			end
			if file_meta_changed(old_f, new_f) then
				return true
			end
		end
	end
	return false
end

local function stop_scan(state: any)
	if state.scan_child then
		kill_child(state, state.scan_child)
		state.scan_child = nil
	end
	state.scan_mode = "idle"
	state.pending_silent_scan = false
end

local function trigger_scan(state: any, cx: BlockCx, refresh_preview: boolean?, silent: boolean?)
	local is_silent = silent == true
	if is_silent and state.scan_mode ~= "idle" then
		state.pending_silent_scan = true
		return
	end

	if not is_silent then
		stop_scan(state)
		state.scan_mode = "active"
		state.scan_error = nil
	else
		state.scan_mode = "silent"
	end

	state.scan_seq += 1
	local seq = state.scan_seq
	local root = state.root
	local scan_hidden = state.show_hidden == true

	if not is_silent then
		cx:status("working", { msg = "Scanning " .. basename_of(root) .. "…" })
	end

	local argv: { string } = { "node", DIR .. "/helpers/scan.js", root }
	if scan_hidden then
		argv[#argv + 1] = "--hidden"
	end

	state.scan_child = spawn_node_json(state, argv, SCAN_TIMEOUT_MS, function(ok, parsed, err_msg)
		if state.scan_seq ~= seq then return end
		state.scan_child = nil
		state.scan_mode = "idle"
		state.last_scan_at = tern.now()
		if not pane_alive(cx.pane) then return end
		if not is_silent then
			cx:status(nil)
		end

		local function drain_pending()
			if state.pending_silent_scan then
				state.pending_silent_scan = false
				trigger_scan(state, cx, false, true)
			end
		end

		if not ok then
			if is_silent then
				drain_pending()
				return
			end
			state.scan_error = err_msg or "Directory scan failed"
			cx:toast("error", "Bosquejo scan failed", state.scan_error)
			cx:render()
			drain_pending()
			return
		end

		local snap = parse_snapshot(parsed)
		if not snap then
			if is_silent then
				drain_pending()
				return
			end
			state.scan_error = "Malformed snapshot from scanner"
			cx:toast("error", "Bosquejo scan failed", state.scan_error)
			cx:render()
			drain_pending()
			return
		end

		local new_sig = snapshot_signature(snap)
		cache_put_root(state, snap.root ~= "" and snap.root or root, scan_hidden, snap, new_sig)
		if is_silent and state.snapshot ~= nil and new_sig == state.snapshot_sig then
			drain_pending()
			return
		end

		local old_snap = state.snapshot
		local selected_changed = if is_silent then invalidate_changed_previews(state, old_snap, snap) else false

		state.snapshot = snap
		state.snapshot_sig = new_sig
		if snap.root ~= "" then
			state.root = snap.root
		end
		local _, resolved = resolve_drill_node(snap, state.drill_path)
		state.drill_path = resolved
		state.scan_error = nil

		if state.selected_path and not find_file(snap, state.selected_path) then
			clear_selection(state)
		elseif state.selected_path and (refresh_preview or (is_silent and selected_changed)) then
			local wide = is_wide_layout(state)
			if wide or state.narrow_preview_open then
				load_preview(state, cx, state.selected_path, true)
			else
				state.preview = nil
				state.preview_error = nil
			end
		end

		ensure_selection_for_view(state, cx, nil, false)
		cx:render()
		drain_pending()
	end)
end

local function open_file_link(state: any, cx: BlockCx, rel_path: string, how: string)
	if rel_path == "" then return end
	local abs_path = resolve_abs_path(state.root, rel_path)
	cx:open(encode_link("open_file", {
		path = abs_path,
		how = how,
	}))
end

local function open_terminal_link(state: any, cx: BlockCx, rel_dir: string)
	local abs_dir = resolve_abs_path(state.root, rel_dir)
	cx:open(encode_link("open_terminal", {
		dir = abs_dir,
	}))
end

local function trigger_rename_prompt(state: any, cx: BlockCx, rel_path: string, is_dir: boolean)
	if rel_path == "" then return end
	cx:open(encode_link("prompt_rename", {
		block_pane = cx.pane,
		rel_path = rel_path,
		name = basename_of(rel_path),
		is_dir = is_dir,
	}))
end

local function select_dirs_for_link_cap(dirs: { DirSummary }, current_path: string): { DirSummary }
	if #dirs <= PICK_MAX_DIRS then
		local out: { DirSummary } = {}
		for i = 1, #dirs do
			out[i] = dirs[i]
		end
		return out
	end

	local prioritized: { DirSummary } = {}
	for i = 1, #dirs do
		prioritized[i] = dirs[i]
	end
	table.sort(prioritized, function(a, b)
		if a.path == current_path then return true end
		if b.path == current_path then return false end
		if a.path == "" then return true end
		if b.path == "" then return false end
		local ad = a.dirtyCount > 0
		local bd = b.dirtyCount > 0
		if ad ~= bd then return ad end
		if a.totalFiles ~= b.totalFiles then return a.totalFiles > b.totalFiles end
		return a.path:lower() < b.path:lower()
	end)

	local capped: { DirSummary } = {}
	for i = 1, PICK_MAX_DIRS do
		capped[i] = prioritized[i]
	end
	return capped
end

local function trigger_prompt_root(state: any, cx: BlockCx)
	cx:open(encode_link("prompt_root", {
		block_pane = cx.pane,
		root = state.root,
	}))
end

local function trigger_pick_folder(state: any, cx: BlockCx)
	if not state.snapshot and state.root == "" then return end
	local snap = state.snapshot
	local picked = if snap then select_dirs_for_link_cap(snap.dirs, state.drill_path) else {}
	local root_name = if snap and snap.rootName ~= "" then snap.rootName else basename_of(state.root)
	local parents = collect_parent_dirs(state.root, JUMP_PARENT_CAP)
	cx:open(encode_link("pick_folder", {
		block_pane = cx.pane,
		root_name = root_name,
		current = state.drill_path,
		dirs = tern.json.array(picked),
		parents = tern.json.array(parents),
	}))
end

local function remap_path_prefix(current: string?, old_prefix: string, new_prefix: string): string?
	if not current then return nil end
	if current == old_prefix then return new_prefix end
	if current:sub(1, #old_prefix + 1) == old_prefix .. "/" then
		return new_prefix .. current:sub(#old_prefix + 1)
	end
	return current
end

local function remap_manual_orders(
	orders: ManualOrderMap,
	root: string,
	old_path: string,
	new_path: string
): (ManualOrderMap, boolean)
	if old_path == "" or old_path == new_path then
		return orders, false
	end
	local root_prefix = manual_order_key(root, "")
	local prefix_len = #root_prefix
	local out: ManualOrderMap = {}
	local remapped_keys: { [string]: boolean } = {}
	local changed = false

	for k, list in pairs(orders) do
		if k:sub(1, prefix_len) == root_prefix then
			local drill = k:sub(prefix_len + 1)
			local next_drill = remap_path_prefix(drill, old_path, new_path) or drill
			local next_key = root_prefix .. next_drill
			local key_changed = next_key ~= k
			local next_list = table.create(#list) :: { string }
			local list_changed = false
			for i, p in ipairs(list) do
				local next_p = remap_path_prefix(p, old_path, new_path) or p
				if next_p ~= p then
					list_changed = true
				end
				next_list[i] = next_p
			end
			if key_changed or list_changed then
				changed = true
			end
			if key_changed then
				remapped_keys[next_key] = true
				out[next_key] = next_list
			elseif not remapped_keys[next_key] then
				out[next_key] = next_list
			end
		else
			out[k] = list
		end
	end

	return out, changed
end

local function execute_rename(state: any, cx: BlockCx, rel_path: string, new_name: string)
	local clean_name = trim(new_name)
	if rel_path == "" or clean_name == "" or clean_name == basename_of(rel_path) then
		return
	end

	state.rename_seq += 1
	local seq = state.rename_seq
	local root = state.root

	spawn_node_json(
		state,
		{ "node", DIR .. "/helpers/fileops.js", "rename", root, rel_path, clean_name },
		FILEOP_TIMEOUT_MS,
		function(ok, parsed, err_msg)
			if not pane_alive(cx.pane) then return end
			local succeeded = ok and type(parsed) == "table" and parsed.ok == true
			if not succeeded then
				if state.rename_seq ~= seq then return end
				cx:toast("error", "Rename failed", err_msg or "Could not rename item")
				cx:render()
				return
			end

			local old_path = type(parsed.oldPath) == "string" and parsed.oldPath or rel_path
			local new_path = type(parsed.newPath) == "string" and parsed.newPath or rel_path
			cache_delete_root(state, root, false)
			cache_delete_root(state, root, true)
			if same_root(state.root, root) then
				clear_preview_cache(state)
				stop_preview(state)
				state.preview_seq += 1
				state.drill_path = remap_path_prefix(state.drill_path, old_path, new_path) or ""
				state.selected_path = remap_path_prefix(state.selected_path, old_path, new_path)
				if state.preview and (state.preview.path == old_path or state.preview.path:sub(1, #old_path + 1) == old_path .. "/") then
					state.preview = nil
				end
				local remapped, orders_changed = remap_manual_orders(read_manual_orders(), root, old_path, new_path)
				if orders_changed then
					state.manual_orders = remapped
					pcall(tern.kv.set, KV_MANUAL_ORDER_KEY, remapped)
					state.sort_ver = (state.sort_ver or 0) + 1
				end
				trigger_scan(state, cx, true)
			end

			cx:toast("success", "Renamed", basename_of(old_path) .. " → " .. basename_of(new_path))
			cx:render()
		end
	)
end

local function open_delete_modal(state: any, rel_path: string, is_dir: boolean)
	if rel_path == "" then return end
	local count = 1
	if is_dir and state.snapshot and state.snapshot.nodes[rel_path] then
		count = state.snapshot.nodes[rel_path].totalFiles
	end
	state.modal = {
		kind = "delete",
		step = 1,
		target_path = rel_path,
		target_name = basename_of(rel_path),
		is_dir = is_dir,
		item_count = count,
		busy = false,
		error = nil,
	}
end

local function execute_delete(state: any, cx: BlockCx)
	local modal: DeleteModal? = state.modal
	if not modal or modal.kind ~= "delete" or modal.step ~= 2 or modal.busy then
		return
	end

	modal.busy = true
	modal.error = nil
	cx:render()

	state.delete_seq += 1
	local seq = state.delete_seq
	local root = state.root
	local target_path = modal.target_path
	local target_name = modal.target_name

	spawn_node_json(
		state,
		{ "node", DIR .. "/helpers/fileops.js", "delete", root, target_path, "--confirm-delete" },
		FILEOP_TIMEOUT_MS,
		function(ok, parsed, err_msg)
			if not pane_alive(cx.pane) then return end
			local succeeded = ok and type(parsed) == "table" and parsed.ok == true

			if not succeeded then
				if state.delete_seq ~= seq then return end
				if state.modal and state.modal.target_path == target_path then
					state.modal.busy = false
					state.modal.error = err_msg or "Delete failed"
				end
				cx:toast("error", "Delete failed", err_msg or "Could not delete item")
				cx:render()
				return
			end

			if state.delete_seq == seq and state.modal and state.modal.target_path == target_path then
				state.modal = nil
			end
			cache_delete_root(state, root, false)
			cache_delete_root(state, root, true)
			if same_root(state.root, root) then
				clear_preview_cache(state)
				local deleted_prefix = target_path .. "/"
				if state.selected_path == target_path or (state.selected_path and state.selected_path:sub(1, #deleted_prefix) == deleted_prefix) then
					clear_selection(state)
				end
				if state.drill_path == target_path or state.drill_path:sub(1, #deleted_prefix) == deleted_prefix then
					set_drill_path(state, parent_dir(target_path))
				end
				trigger_scan(state, cx, false)
			end

			cx:toast("success", "Deleted", target_name)
			cx:render()
		end
	)
end

local function folder_context_menu(
	node: DirNode,
	collapse_key: string?,
	collapsed: boolean?,
	allow_manual_move: boolean?
): { any }
	local items: { any } = {}
	if collapse_key ~= nil then
		items[#items + 1] = {
			id = "toggle-card-collapse=" .. collapse_key,
			label = collapsed and "Expand card" or "Collapse card",
			icon = "layers",
		}
		if allow_manual_move then
			items[#items + 1] = {
				id = "move-card-up=" .. collapse_key,
				label = "Move earlier",
				icon = "arrow-left",
			}
			items[#items + 1] = {
				id = "move-card-down=" .. collapse_key,
				label = "Move later",
				icon = "arrow-right",
			}
		end
		items[#items + 1] = "-"
	end
	items[#items + 1] = { id = "drill=" .. node.path, label = "Open folder", icon = "folder" }
	items[#items + 1] = { id = "open-terminal=" .. node.path, label = "Open terminal here", icon = "terminal" }
	items[#items + 1] = { id = "copy-path=" .. node.path, label = "Copy absolute path", icon = "copy" }
	items[#items + 1] = { id = "copy-rel=" .. node.path, label = "Copy relative path", icon = "copy" }
	if node.path ~= "" then
		items[#items + 1] = "-"
		items[#items + 1] = { id = "ask-rename-dir=" .. node.path, label = "Rename…", icon = "pen" }
		items[#items + 1] = "-"
		items[#items + 1] = { id = "ask-delete-dir=" .. node.path, label = "Delete…", icon = "trash", danger = true }
	end
	return items
end

local function file_context_menu(file: FileEntry): { any }
	return {
		{ id = "open-beside=" .. file.path, label = "Open beside", icon = "doc" },
		{ id = "open-tab=" .. file.path, label = "Open in new tab", icon = "doc" },
		{ id = "glimpse=" .. file.path, label = "Glimpse", icon = "sparkle" },
		"-",
		{ id = "open-terminal=" .. file.dir, label = "Open terminal in folder", icon = "terminal" },
		{ id = "copy-path=" .. file.path, label = "Copy absolute path", icon = "copy" },
		{ id = "copy-rel=" .. file.path, label = "Copy relative path", icon = "copy" },
		"-",
		{ id = "ask-rename=" .. file.path, label = "Rename…", icon = "pen" },
		"-",
		{ id = "ask-delete=" .. file.path, label = "Delete…", icon = "trash", danger = true },
	}
end

local function build_comp_bar(comp: { [string]: number }?): Node?
	if not comp then return nil end
	local segs: { Node } = {}
	for _, k in ipairs(KIND_ORDER) do
		local count = comp[k] or 0
		if count > 0 then
			segs[#segs + 1] = ui.el("div", {
				key = k,
				class = "bq-comp-" .. k,
				grow = count,
				title = (KIND_LABEL[k] or k) .. ": " .. pluralize(count, "file"),
			})
		end
	end
	if #segs == 0 then return nil end
	return ui.node("row", { key = "comp", role = "bq.comp-bar" }, segs)
end

local function build_file_row(state: any, file: FileEntry, key_prefix: string): Node
	local selected = state.selected_path == file.path
	local meta_kids: { Node } = {}
	if file.git then
		meta_kids[#meta_kids + 1] = ui.el("span", {
			key = "git",
			class = GIT_CLASS[file.git] or "bq-git-m",
			text = file.git,
		})
	end
	meta_kids[#meta_kids + 1] = ui.el("span", {
		key = "sz",
		text = format_bytes(file.size),
	})

	return ui.el("div", {
		key = key_prefix .. ":" .. file.path,
		class = selected and "bq-file bq-file-active" or "bq-file",
		role = selected and "bq.file.sel" or "bq.file",
		title = file.path,
		actions = {
			click = "select=" .. file.path,
			dblclick = "open-beside=" .. file.path,
			menu = file_context_menu(file),
		},
	}, {
		ui.node("icon", { key = "ico", name = file_icon(file), tone = selected and "accent" or nil }),
		ui.el("span", { key = "name", class = "bq-file-name", text = file.name }),
		ui.el("div", { key = "meta", class = "bq-file-meta" }, meta_kids),
	})
end

local function build_card_header(
	title_nodes: { Node },
	subtitle: string?,
	total_files: number,
	dirty_count: number,
	compacted_n: number,
	click_act: string?,
	menu_items: { any }?,
	tooltip: string?
): Node
	local title_row_kids: { Node } = {
		ui.node("icon", { key = "ico", name = "folder", tone = dirty_count > 0 and "warning" or nil }),
		ui.node("row", { key = "ttext", gap = "xs", align = "center", wrap = true, grow = 1, shrink = 1, min = { w = 0 } }, title_nodes),
	}
	if compacted_n > 1 then
		title_row_kids[#title_row_kids + 1] = ui.el("span", {
			key = "chain",
			class = "bq-chain-badge",
			text = "x" .. tostring(compacted_n),
		})
	end

	local right_kids: { Node } = {}
	if dirty_count > 0 then
		right_kids[#right_kids + 1] = ui.el("span", {
			key = "dot",
			class = "bq-git-dot",
			role = "bq.dirty-dot",
			title = pluralize(dirty_count, "modified file"),
		})
	end
	right_kids[#right_kids + 1] = ui.badge(tostring(total_files), dirty_count > 0 and "warning" or "neutral")
	if click_act then
		right_kids[#right_kids + 1] = ui.text({ ui.span("→", "muted") })
	end

	local left_col_kids: { Node } = {
		ui.node("row", { key = "trow", gap = "xs", align = "center", min = { w = 0 } }, title_row_kids),
	}
	if subtitle and subtitle ~= "" then
		left_col_kids[#left_col_kids + 1] = ui.el("div", {
			key = "sub",
			class = "bq-card-sub",
			text = subtitle,
		})
	end

	local actions: { [string]: any }? = nil
	if click_act or menu_items then
		actions = {}
		if click_act then actions.click = click_act end
		if menu_items then actions.menu = menu_items end
	end

	return ui.el("div", {
		key = "head",
		class = "bq-card-head",
		role = "bq.card-head",
		title = tooltip,
		actions = actions,
	}, {
		ui.node("col", { key = "left", gap = "xs", grow = 1, shrink = 1, min = { w = 0 } }, left_col_kids),
		ui.node("row", { key = "right", gap = "xs", align = "center", shrink = 0 }, right_kids),
	})
end

local function chain_title_nodes(segs: { string }): { Node }
	local out: { Node } = {}
	local n = #segs
	if n == 0 then
		return out
	end
	for i = 1, n - 1 do
		out[#out + 1] = ui.el("span", { key = "p" .. tostring(i), class = "bq-seg-parent", text = segs[i] })
		out[#out + 1] = ui.el("span", { key = "s" .. tostring(i), class = "bq-seg-sep", text = "/" })
	end
	out[#out + 1] = ui.el("span", { key = "leaf", class = "bq-seg-leaf", text = segs[n] })
	return out
end

local function collect_sorted_sub_cols(state: any, snapshot: Snapshot, child_paths: { string }): { CollapsedDir }
	local sub_cols: { CollapsedDir } = {}
	for _, child_path in ipairs(child_paths) do
		local sub_col = collapse_chain(snapshot.nodes, child_path)
		if sub_col then
			sub_cols[#sub_cols + 1] = sub_col
		end
	end
	return sort_collapsed_dirs(sub_cols, state.sort_by or DEFAULT_SORT_BY, state.sort_dir or DEFAULT_SORT_DIR, nil, snapshot)
end

local function build_sub_block(state: any, snapshot: Snapshot, parent_node: DirNode, sub_col: CollapsedDir): Node
	local snode = sub_col.node
	local sub_title = table.concat(sub_col.segs, " / ")
	local pct = parent_node.totalFiles > 0 and math.floor((snode.totalFiles * 100 / parent_node.totalFiles) + 0.5) or 0
	local fill_w = math.max(8, math.min(100, pct))
	local rest_w = math.max(0, 100 - fill_w)

	local head_right: { Node } = {}
	if snode.dirtyCount > 0 then
		head_right[#head_right + 1] = ui.badge(tostring(snode.dirtyCount) .. " dirty", "warning")
	end
	local meta_text = if state.sort_by == "size"
		then tostring(snode.totalFiles) .. " · " .. format_bytes(snode.totalBytes or 0)
		else tostring(snode.totalFiles) .. " · " .. tostring(pct) .. "%"
	head_right[#head_right + 1] = ui.text({
		ui.span(meta_text, "muted mono"),
	})

	local sub_head = ui.el("div", {
		key = "shead",
		class = "bq-sub-head",
		role = "bq.sub-head",
	}, {
		ui.node("row", { key = "row", gap = "xs", align = "center", grow = 1, min = { w = 0 } }, {
			ui.node("icon", { key = "ico", name = "folder", tone = snode.dirtyCount > 0 and "warning" or nil }),
			ui.el("div", { key = "lbl", class = "bq-sub-name", grow = 1, shrink = 1, min = { w = 0 } }, {
				ui.text({ ui.span(sub_title, "strong") }),
			}),
			ui.node("row", { key = "meta", gap = "xs", align = "center" }, head_right),
		}),
	})

	local bar_children: { Node } = {
		ui.el("div", { key = "fill", class = "bq-sub-bar-fill", grow = fill_w }),
	}
	if rest_w > 0 then
		bar_children[#bar_children + 1] = ui.el("div", { key = "rest", class = "bq-sub-bar-rest", grow = rest_w })
	end
	local share_bar = ui.el("div", { key = "sbar", class = "bq-sub-bar", role = "bq.sub-bar" }, bar_children)

	local main_kids: { Node } = { sub_head, share_bar }
	local chips_node: Node? = nil

	if #snode.childPaths > 0 then
		local gc_cols = collect_sorted_sub_cols(state, snapshot, snode.childPaths)
		local chips: { Node } = {}
		local chip_limit = math.min(#gc_cols, CHIP_CLAMP)
		for i = 1, chip_limit do
			local gc_col = gc_cols[i]
			local gc_node = gc_col.node
			local gc_title = table.concat(gc_col.segs, "/")
			local chip_kids: { Node } = {}
			if gc_node.dirtyCount > 0 then
				chip_kids[#chip_kids + 1] = ui.el("span", { key = "d", class = "bq-git-dot", role = "bq.dirty-dot" })
			end
			chip_kids[#chip_kids + 1] = ui.text({
				ui.span(gc_title),
				ui.span(" " .. tostring(gc_node.totalFiles), "muted mono"),
			})
			chips[#chips + 1] = ui.el("div", {
				key = "gc:" .. gc_node.path,
				class = gc_node.dirtyCount > 0 and "bq-chip bq-chip-dirty" or "bq-chip",
				role = "bq.chip",
				title = gc_node.path .. " (" .. pluralize(gc_node.totalFiles, "file") .. ")",
				actions = {
					click = "drill=" .. gc_node.path,
				},
			}, chip_kids)
		end
		if #gc_cols > CHIP_CLAMP then
			local rem = #gc_cols - CHIP_CLAMP
			chips[#chips + 1] = ui.el("div", {
				key = "gc-more",
				class = "bq-chip bq-chip-more",
				role = "bq.chip",
				title = "Open " .. snode.path,
				actions = { click = "drill=" .. snode.path },
			}, {
				ui.text({ ui.span("+" .. tostring(rem), "muted mono") }),
			})
		end
		chips_node = ui.el("div", { key = "chips", class = "bq-chips", role = "bq.chips" }, chips)
	else
		local preview_files = sort_files(snode.files, state.sort_by or DEFAULT_SORT_BY, state.sort_dir or DEFAULT_SORT_DIR)
		main_kids[#main_kids + 1] = ui.el("div", { key = "prev", class = "bq-sub-preview", role = "bq.sub-preview" }, {
			ui.text({ ui.span(file_preview_summary(preview_files), "muted") }),
		})
	end

	local sub_main = ui.el("div", {
		key = "smain",
		class = "bq-sub-main",
		role = "bq.sub-main",
		title = snode.path,
		actions = {
			click = "drill=" .. snode.path,
			menu = folder_context_menu(snode),
		},
	}, main_kids)

	local body_kids: { Node } = { sub_main }
	if chips_node then
		body_kids[#body_kids + 1] = chips_node
	end

	return ui.el("div", {
		key = "sub:" .. snode.path,
		class = "bq-sub",
		role = "bq.sub",
	}, body_kids)
end

local function build_expand_button(key: string, click_act: string, label: string, tone: string): Node
	return ui.el("div", {
		key = key,
		class = "bq-expand-btn",
		role = "bq.expand-btn",
		actions = { click = click_act },
	}, {
		ui.text({ ui.span(label, tone) }),
	})
end

local function build_file_rows_body(
	state: any,
	files: { FileEntry },
	row_prefix: string,
	clamp: number,
	expand_key: string?,
	unclamped: boolean,
	unit_singular: string,
	unit_plural: string?
): { Node }
	local body_kids: { Node } = {}
	local expanded = unclamped or (expand_key ~= nil and state.expanded_cards[expand_key] == true)
	local limit = expanded and #files or math.min(#files, clamp)
	for i = 1, limit do
		body_kids[#body_kids + 1] = build_file_row(state, files[i], row_prefix)
	end
	if not unclamped and expand_key and #files > clamp then
		local rem = #files - clamp
		local label = expanded and "Collapse" or ("Show " .. pluralize(rem, unit_singular, unit_plural))
		body_kids[#body_kids + 1] = build_expand_button("exp", "expand-card=" .. expand_key, label, "accent")
	end
	return body_kids
end

local function build_card_shell(
	card_key: string,
	dirty: boolean,
	header: Node,
	comp: { [string]: number }?,
	body_kids: { Node },
	compact: boolean?
): Node
	local card_kids: { Node } = { header }
	local comp_bar = build_comp_bar(comp)
	if comp_bar then
		card_kids[#card_kids + 1] = comp_bar
	end
	card_kids[#card_kids + 1] = ui.el("div", { key = "body", class = "bq-card-body", role = "bq.card-body" }, body_kids)
	local cls = dirty and "bq-card bq-card-dirty" or "bq-card"
	if compact == true then
		cls = cls .. " bq-card-compact"
	end
	return ui.el("div", {
		key = card_key,
		class = cls,
		role = "bq.card",
	}, card_kids)
end

local function build_browse_card(state: any, snapshot: Snapshot, card: BrowseCard): Node
	local node = card.node
	local collapsed = is_card_collapsed(state, card.key, card.card_kind)

	if card.card_kind == "current" then
		local title_label = node.path == "" and (snapshot.rootName ~= "" and snapshot.rootName or "Current folder") or node.name
		local dirty_direct = 0
		for _, f in ipairs(card.files) do
			if f.git then dirty_direct += 1 end
		end
		local header = build_card_header(
			{
				ui.el("span", { key = "leaf", class = "bq-seg-leaf", text = "Current folder" }),
				ui.el("span", { key = "sep", class = "bq-seg-sep", text = "·" }),
				ui.el("span", { key = "lbl", class = "bq-seg-parent", text = title_label }),
			},
			pluralize(#card.files, "direct file"),
			#card.files,
			dirty_direct,
			1,
			nil,
			folder_context_menu(node, card.key, collapsed),
			node.path ~= "" and node.path or snapshot.root
		)
		if collapsed then
			local body_kids: { Node } = {
				ui.el("div", { key = "cfiles", class = "bq-sub-preview", role = "bq.compact-files" }, {
					ui.text({ ui.span(file_preview_summary(card.files), "muted") }),
				}),
			}
			if #card.files > 0 then
				body_kids[#body_kids + 1] = build_expand_button(
					"cexp",
					"toggle-card-collapse=" .. card.key,
					"Expand · " .. pluralize(#card.files, "file") .. " ▾",
					"accent"
				)
			end
			return build_card_shell("card:" .. card.key, dirty_direct > 0, header, files_composition(card.files), body_kids, true)
		end
		local body_kids = build_file_rows_body(state, card.files, "cf", LEAF_CLAMP, card.key, card.unclamped, "more file")
		return build_card_shell("card:" .. card.key, dirty_direct > 0, header, files_composition(card.files), body_kids)
	end

	local col = card.col :: CollapsedDir
	local cnode = col.node
	local allow_manual_move = state.sort_by == "manual" and not is_filtered_mode(state)

	if card.card_kind == "nonleaf" then
		local subtitle = pluralize(#cnode.childPaths, "module") .. " · " .. pluralize(math.max(1, cnode.depth), "level")
		if state.sort_by == "size" then
			subtitle = subtitle .. " · " .. format_bytes(cnode.totalBytes or 0)
		end
		if card.parent_prefix and card.parent_prefix ~= "" then
			subtitle = card.parent_prefix .. " · " .. subtitle
		end
		local header = build_card_header(
			chain_title_nodes(col.segs),
			subtitle,
			cnode.totalFiles,
			cnode.dirtyCount,
			#col.segs,
			"drill=" .. cnode.path,
			folder_context_menu(cnode, card.key, collapsed, allow_manual_move),
			cnode.path
		)
		local sub_cols = collect_sorted_sub_cols(state, snapshot, cnode.childPaths)
		if collapsed then
			local body_kids: { Node } = {}
			local chips: { Node } = {}
			local chip_limit = math.min(#sub_cols, COMPACT_CHIP_CLAMP)
			for i = 1, chip_limit do
				local sub_col = sub_cols[i]
				local sub_node = sub_col.node
				local sub_title = table.concat(sub_col.segs, "/")
				local chip_kids: { Node } = {}
				if sub_node.dirtyCount > 0 then
					chip_kids[#chip_kids + 1] = ui.el("span", { key = "d", class = "bq-git-dot", role = "bq.dirty-dot" })
				end
				chip_kids[#chip_kids + 1] = ui.text({
					ui.span(sub_title),
					ui.span(" " .. tostring(sub_node.totalFiles), "muted mono"),
				})
				chips[#chips + 1] = ui.el("div", {
					key = "cc:" .. sub_node.path,
					class = sub_node.dirtyCount > 0 and "bq-chip bq-chip-dirty" or "bq-chip",
					role = "bq.chip",
					title = sub_node.path .. " (" .. pluralize(sub_node.totalFiles, "file") .. ")",
					actions = { click = "drill=" .. sub_node.path },
				}, chip_kids)
			end
			if #sub_cols > COMPACT_CHIP_CLAMP then
				local rem = #sub_cols - COMPACT_CHIP_CLAMP
				chips[#chips + 1] = ui.el("div", {
					key = "cc-more",
					class = "bq-chip bq-chip-more",
					role = "bq.chip",
					title = "Open " .. cnode.path,
					actions = { click = "drill=" .. cnode.path },
				}, {
					ui.text({ ui.span("+" .. tostring(rem), "muted mono") }),
				})
			end
			if #chips > 0 then
				body_kids[#body_kids + 1] = ui.el("div", { key = "cchips", class = "bq-chips bq-chips-compact", role = "bq.chips" }, chips)
			end
			if #card.files > 0 then
				body_kids[#body_kids + 1] = ui.el("div", { key = "cfiles", class = "bq-sub-preview", role = "bq.compact-files" }, {
					ui.text({ ui.span(file_preview_summary(card.files), "muted") }),
				})
			end
			local label = "Expand · " .. pluralize(#cnode.childPaths, "module")
			if #card.files > 0 then
				label = label .. ", " .. pluralize(#card.files, "file")
			end
			label = label .. " ▾"
			body_kids[#body_kids + 1] = build_expand_button("cexp", "toggle-card-collapse=" .. card.key, label, "accent")
			return build_card_shell("card:" .. cnode.path, cnode.dirtyCount > 0, header, cnode.composition, body_kids, true)
		end

		local body_kids: { Node } = {}

		if #card.files > 0 then
			local strip_kids = build_file_rows_body(state, card.files, "df", DIRECT_STRIP_CLAMP, nil, false, "more file")
			if #card.files > DIRECT_STRIP_CLAMP then
				local rem = #card.files - DIRECT_STRIP_CLAMP
				strip_kids[#strip_kids + 1] = build_expand_button("dmore", "drill=" .. cnode.path, "+" .. tostring(rem) .. " more direct files →", "muted")
			end
			body_kids[#body_kids + 1] = ui.el("div", {
				key = "direct",
				class = "bq-direct-strip",
				role = "bq.direct-strip",
			}, strip_kids)
		end

		local expanded = state.expanded_cards[cnode.path] == true
		local sub_limit = expanded and #sub_cols or math.min(#sub_cols, SUB_CLAMP)
		for i = 1, sub_limit do
			body_kids[#body_kids + 1] = build_sub_block(state, snapshot, cnode, sub_cols[i])
		end

		if #sub_cols > SUB_CLAMP then
			local rem = #sub_cols - SUB_CLAMP
			local label = expanded and "Collapse modules" or ("Show " .. pluralize(rem, "more module"))
			body_kids[#body_kids + 1] = build_expand_button("exp", "expand-card=" .. cnode.path, label, "accent")
		end

		return build_card_shell("card:" .. cnode.path, cnode.dirtyCount > 0, header, cnode.composition, body_kids)
	end

	local leaf_sub = #card.files == 0 and "Empty folder" or pluralize(#card.files, "file")
	if state.sort_by == "size" then
		leaf_sub = leaf_sub .. " · " .. format_bytes(cnode.totalBytes or 0)
	end
	if card.parent_prefix and card.parent_prefix ~= "" then
		leaf_sub = card.parent_prefix .. " · " .. leaf_sub
	end
	local header = build_card_header(
		chain_title_nodes(col.segs),
		leaf_sub,
		cnode.totalFiles,
		cnode.dirtyCount,
		#col.segs,
		"drill=" .. cnode.path,
		folder_context_menu(cnode, card.key, collapsed, allow_manual_move),
		cnode.path
	)
	if collapsed then
		local body_kids: { Node } = {
			ui.el("div", { key = "cfiles", class = "bq-sub-preview", role = "bq.compact-files" }, {
				ui.text({ ui.span(file_preview_summary(card.files), "muted") }),
			}),
		}
		if #card.files > 0 then
			body_kids[#body_kids + 1] = build_expand_button(
				"cexp",
				"toggle-card-collapse=" .. card.key,
				"Expand · " .. pluralize(#card.files, "file") .. " ▾",
				"accent"
			)
		end
		return build_card_shell("card:" .. cnode.path, cnode.dirtyCount > 0, header, cnode.composition, body_kids, true)
	end
	local body_kids: { Node }
	if #card.files == 0 then
		body_kids = {
			ui.el("div", { key = "empty", class = "bq-sub-preview", role = "bq.empty-row" }, {
				ui.text({ ui.span("Empty folder", "muted") }),
			}),
		}
	else
		body_kids = build_file_rows_body(state, card.files, "lf", LEAF_CLAMP, cnode.path, false, "more file")
	end

	return build_card_shell("card:" .. cnode.path, cnode.dirtyCount > 0, header, cnode.composition, body_kids)
end

local function build_search_card(state: any, snapshot: Snapshot, grp: SearchCard): Node
	local dir_label = grp.dir == "" and (snapshot.rootName ~= "" and snapshot.rootName or ".") or basename_of(grp.dir)
	local pdir = grp.dir ~= "" and parent_dir(grp.dir) or ""
	local sub = pdir ~= "" and (pdir .. " · " .. pluralize(#grp.files, "match", "matches")) or pluralize(#grp.files, "match", "matches")
	local node = snapshot.nodes[grp.dir]
	local ekey = "search:" .. grp.dir
	local header = build_card_header(
		{ ui.el("span", { key = "leaf", class = "bq-seg-leaf", text = dir_label }) },
		sub,
		#grp.files,
		grp.dirty_hits,
		1,
		"drill-clear=" .. grp.dir,
		node and folder_context_menu(node) or nil,
		grp.dir ~= "" and grp.dir or snapshot.root
	)
	local body_kids = build_file_rows_body(state, grp.files, "sf", SEARCH_ROW_CLAMP, ekey, false, "more match", "more matches")
	return build_card_shell("scard:" .. (grp.dir == "" and "__root__" or grp.dir), grp.dirty_hits > 0, header, files_composition(grp.files), body_kids)
end

local function build_settings_menu_items(state: any): { any }
	local items: { any } = {
		{ header = "Sort by" },
	}
	for _, opt in ipairs(SORT_OPTIONS) do
		items[#items + 1] = {
			id = "set-sort=" .. opt.id,
			label = opt.label,
			radio = "sort",
			checked = state.sort_by == opt.id,
		}
	end

	local manual_disabled: string? = state.sort_by == "manual" and "Manual order does not use direction" or nil
	items[#items + 1] = "-"
	items[#items + 1] = { header = "Order" }
	items[#items + 1] = {
		id = "set-sort-dir=asc",
		label = "Ascending (↑)",
		radio = "order",
		checked = state.sort_dir == "asc",
		disabled = manual_disabled,
	}
	items[#items + 1] = {
		id = "set-sort-dir=desc",
		label = "Descending (↓)",
		radio = "order",
		checked = state.sort_dir == "desc",
		disabled = manual_disabled,
	}

	items[#items + 1] = "-"
	items[#items + 1] = { header = "View" }
	items[#items + 1] = {
		id = "toggle-compact",
		label = "Compact overview",
		checked = state.compact_cards,
	}
	items[#items + 1] = {
		id = "toggle-hidden",
		label = "Show hidden files",
		checked = state.show_hidden,
	}

	local bg_opt = BG_OPTION_BY_ID[state.bg_style] or BG_OPTION_BY_ID[DEFAULT_BG_STYLE]
	local bg_label = (bg_opt.label:gsub(" %(Default%)$", ""))
	local drawer_opt = DRAWER_OPTION_BY_ID[state.drawer_style] or DRAWER_OPTION_BY_ID[DEFAULT_DRAWER_STYLE]
	local drawer_label = (drawer_opt.label:gsub(" %(Default%)$", ""))

	items[#items + 1] = "-"
	items[#items + 1] = { header = "Appearance" }
	items[#items + 1] = {
		id = "pick-bg",
		label = "Background: " .. bg_label .. "…",
		icon = "layers",
	}
	items[#items + 1] = {
		id = "pick-drawer",
		label = "Preview drawer: " .. drawer_label .. "…",
		icon = "layers",
	}

	return items
end

local function sort_indicator_label(sort_by: string, sort_dir: string): string?
	if sort_by == "git" then
		if sort_dir == "asc" then
			return "Git ↑"
		end
		return nil
	end
	if sort_by == "manual" then
		return "Manual"
	end
	local opt = SORT_OPTION_BY_ID[sort_by]
	if not opt then return nil end
	return opt.label .. (sort_dir == "asc" and " ↑" or " ↓")
end

local function build_topbar(state: any): Node
	local snap = state.snapshot
	local root_name = (snap and snap.rootName ~= "" and snap.rootName) or basename_of(state.root) or "Files"
	local total_files = snap and snap.totalFiles or 0
	local total_dirty = snap and snap.totalDirty or 0

	local left_kids: { Node } = {
		ui.node("icon", { key = "repo-ico", name = "layers", tone = "accent" }),
		ui.button(root_name, {
			key = "root-btn",
			keys = { "o" },
			size = "sm",
			variant = "quiet",
			title = state.root .. " (click or press o to change root directory)",
			actions = { click = "prompt-root" },
		}),
		ui.badge(pluralize(total_files, "file"), "neutral"),
	}
	if snap and snap.truncated then
		left_kids[#left_kids + 1] = ui.badge("capped", "warning")
	end

	local git_label = total_dirty > 0 and ("Git " .. tostring(total_dirty)) or "Git"
	local right_kids: { Node } = {
		ui.button("Jump", {
			key = "jump-btn",
			icon = "search",
			keys = { "f" },
			size = "sm",
			variant = "quiet",
			disabled = snap == nil and state.root == "",
			title = "Jump to folder (f)",
			actions = { click = "jump-folder" },
		}),
		ui.button(git_label, {
			key = "git-btn",
			icon = "branch",
			keys = { "g" },
			size = "sm",
			variant = state.git_only and "default" or "quiet",
			on = state.git_only,
			tone = (state.git_only or total_dirty > 0) and "warning" or nil,
			title = "Show only Git-modified files (g)",
			actions = { click = "toggle-git" },
		}),
		ui.button(state.compact_cards and "Compact: on" or "Compact", {
			key = "compact-btn",
			icon = "layers",
			keys = { "c" },
			size = "sm",
			variant = state.compact_cards and "default" or "quiet",
			on = state.compact_cards,
			title = state.compact_cards and "Showing compact collapsed cards (c)" or "Collapse cards to compact module overview (c)",
			actions = { click = "toggle-compact" },
		}),
		ui.button("Refresh", {
			key = "refresh-btn",
			icon = "clock",
			keys = { "r" },
			size = "sm",
			variant = "quiet",
			busy = (state.scan_mode == "active"),
			title = "Rescan directory (r)",
			actions = { click = "refresh" },
		}),
		ui.button("", {
			key = "pin-btn",
			icon = "pin",
			role = "bq.icon-btn",
			size = "sm",
			variant = state.pinned and "default" or "quiet",
			on = state.pinned,
			title = state.pinned and "Pinned to current folder (click or press p to follow focused pane)" or "Following focused pane in this tab (click or press p to pin)",
			actions = { click = "toggle-pin" },
		}),
		ui.node("menu", {
			key = "settings-menu",
			icon = "sliders",
			title = "Sort, View & Appearance settings",
			trigger = "quiet",
			size = "sm",
			variant = "dense",
			align = "end",
			items = build_settings_menu_items(state),
		}),
	}

	return ui.node("row", {
		key = "topbar",
		role = "bq.topbar",
		justify = "between",
		align = "center",
		gap = "sm",
		wrap = true,
	}, {
		ui.node("row", { key = "tb-left", gap = "xs", align = "center", wrap = true }, left_kids),
		ui.node("row", { key = "tb-right", gap = "xs", align = "center", wrap = true }, right_kids),
	})
end

local function build_breadcrumb_bar(state: any, proj: Projection, wide: boolean): Node
	local snap = state.snapshot
	local drill_path = proj.resolved_drill_path
	local root_name = (snap and snap.rootName ~= "" and snap.rootName) or basename_of(state.root) or "Root"
	local crumbs: { Node } = {}

	local at_root = drill_path == "" and not is_filtered_mode(state)
	crumbs[#crumbs + 1] = ui.button(root_name, {
		key = "crumb-root",
		icon = "folder",
		size = "sm",
		variant = at_root and "default" or "quiet",
		actions = { click = "drill=" },
	})

	if snap and drill_path ~= "" then
		local segs: { string } = {}
		for seg in drill_path:gmatch("[^/]+") do
			segs[#segs + 1] = seg
		end

		local parent_path = ""
		for i, seg in ipairs(segs) do
			local target = parent_path == "" and seg or (parent_path .. "/" .. seg)
			local is_last = (i == #segs) and not is_filtered_mode(state)
			crumbs[#crumbs + 1] = ui.text({ ui.span("/", "dim") })

			local parent_node = snap.nodes[parent_path]
			local siblings = parent_node and parent_node.childPaths or {}

			if #siblings > 1 then
				local menu_items: { any } = {}
				local included_target = false
				for _, sib_path in ipairs(siblings) do
					if #menu_items < MENU_MAX_ITEMS then
						local sib = snap.nodes[sib_path]
						if sib then
							if sib.path == target then included_target = true end
							menu_items[#menu_items + 1] = {
								id = "drill=" .. sib.path,
								label = sib.name,
								detail = pluralize(sib.totalFiles, "file"),
								checked = (sib.path == target),
								icon = "folder",
							}
						end
					end
				end
				if not included_target and snap.nodes[target] then
					local cur_sib = snap.nodes[target]
					menu_items[#menu_items] = {
						id = "drill=" .. cur_sib.path,
						label = cur_sib.name,
						detail = pluralize(cur_sib.totalFiles, "file"),
						checked = true,
						icon = "folder",
					}
				end

				crumbs[#crumbs + 1] = ui.node("buttons", {
					key = "crumb-split-" .. tostring(i),
					variant = "split",
				}, {
					ui.button(seg, {
						key = "seg",
						size = "sm",
						variant = is_last and "default" or "quiet",
						actions = { click = "drill=" .. target },
					}),
					ui.node("menu", {
						key = "crumb-" .. tostring(i),
						trigger = is_last and "default" or "quiet",
						size = "sm",
						icon = "chev",
						title = "Switch sibling folder",
						items = menu_items,
					}),
				})
			else
				crumbs[#crumbs + 1] = ui.button(seg, {
					key = "crumb-seg-" .. tostring(i),
					size = "sm",
					variant = is_last and "default" or "quiet",
					actions = { click = "drill=" .. target },
				})
			end

			parent_path = target
		end
	end

	if is_filtered_mode(state) then
		crumbs[#crumbs + 1] = ui.badge(state.git_only and trim(state.query) ~= "" and "Git + Filter" or (state.git_only and "Git changes" or "Filtered"), "accent")
	end

	local right_kids: { Node } = {}
	if not wide and state.selected_path and not state.narrow_preview_open then
		right_kids[#right_kids + 1] = ui.button("Preview", {
			key = "open-prev",
			icon = "doc",
			size = "sm",
			variant = "quiet",
			actions = { click = "open-preview" },
		})
	end
	if drill_path ~= "" and not is_filtered_mode(state) then
		right_kids[#right_kids + 1] = ui.button("← Up", {
			key = "up-btn",
			size = "sm",
			variant = "quiet",
			keys = { "backspace" },
			actions = { click = "drill-up" },
		})
	end
	if not state.pinned then
		right_kids[#right_kids + 1] = ui.badge("Following", "accent")
	end
	local sort_badge = sort_indicator_label(state.sort_by or DEFAULT_SORT_BY, state.sort_dir or DEFAULT_SORT_DIR)
	if sort_badge then
		right_kids[#right_kids + 1] = ui.badge(sort_badge, "neutral")
	end
	right_kids[#right_kids + 1] = ui.text({
		ui.span(pluralize(proj.card_count, "card") .. " · " .. pluralize(proj.row_count, "file"), "muted mono"),
	})

	return ui.node("row", {
		key = "nav-bar",
		justify = "between",
		align = "center",
		gap = "sm",
		wrap = true,
	}, {
		ui.node("row", { key = "nav", role = "bq.nav", gap = "xs", align = "center", wrap = true }, crumbs),
		ui.node("row", { key = "nav-end", gap = "xs", align = "center" }, right_kids),
	})
end

local function build_cards_pane(state: any, proj: Projection, in_split: boolean): Node
	local kids: { Node } = {}

	if not state.snapshot then
		if state.scan_mode == "active" then
			kids[#kids + 1] = ui.node("spinner", {
				key = "scan-spin",
				label = { ui.span("Scanning workspace…", "muted") },
			})
		elseif state.scan_error then
			kids[#kids + 1] = ui.node("empty", {
				key = "scan-err",
				icon = "warn",
				title = "Could not scan folder",
				text = state.scan_error,
			})
		else
			kids[#kids + 1] = ui.node("empty", {
				key = "scan-init",
				icon = "folder",
				title = "No files loaded",
				text = "Press r to scan the current folder.",
			})
		end
	elseif proj.mode == "search" then
		local has_folders = #proj.search_folder_cards > 0
		local has_files = #proj.search_cards > 0
		if not has_folders and not has_files then
			local reason = state.git_only and trim(state.query) == ""
				and "No Git-modified files found in this workspace."
				or "No folders or files match your filter. Press Esc to clear."
			kids[#kids + 1] = ui.node("empty", {
				key = "search-empty",
				icon = "search",
				title = "No matching results",
				text = reason,
			})
		else
			if has_folders then
				if has_files then
					kids[#kids + 1] = ui.el("div", {
						key = "sec-folders",
						class = "bq-search-section",
						text = "Folders (" .. tostring(#proj.search_folder_cards) .. ")",
					})
				end
				local folder_grid_cards: { Node } = {}
				for i, card in ipairs(proj.search_folder_cards) do
					folder_grid_cards[i] = build_browse_card(state, state.snapshot, card)
				end
				kids[#kids + 1] = ui.el("div", { key = "grid-folders", class = "bq-grid", role = "bq.grid" }, folder_grid_cards)
			end
			if has_files then
				if has_folders then
					kids[#kids + 1] = ui.el("div", {
						key = "sec-files",
						class = "bq-search-section",
						text = "Files (" .. pluralize(#proj.search_cards, "folder") .. ")",
					})
				end
				local file_grid_cards: { Node } = {}
				for i, grp in ipairs(proj.search_cards) do
					file_grid_cards[i] = build_search_card(state, state.snapshot, grp)
				end
				kids[#kids + 1] = ui.el("div", { key = "grid", class = "bq-grid", role = "bq.grid" }, file_grid_cards)
			end
			if proj.omitted_cards > 0 then
				kids[#kids + 1] = ui.text({
					ui.span("Showing first " .. tostring(SEARCH_CARD_CAP) .. " cards (" .. tostring(proj.omitted_cards) .. " more hidden). Refine filter to narrow results.", "muted"),
				})
			end
		end
	else
		if #proj.browse_cards == 0 then
			kids[#kids + 1] = ui.node("empty", {
				key = "dir-empty",
				icon = "folder",
				title = "Empty directory",
				text = proj.resolved_drill_path ~= "" and "Press Backspace to go up one level." or "No visible files found in this directory.",
			})
		else
			local grid_cards: { Node } = {}
			local folder_card_count = 0
			for i, card in ipairs(proj.browse_cards) do
				grid_cards[i] = build_browse_card(state, state.snapshot, card)
				if card.card_kind ~= "current" then
					folder_card_count += 1
				end
			end
			local grid_props: { [string]: any } = {
				key = "grid",
				class = state.sort_by == "manual" and "bq-grid bq-grid-manual" or "bq-grid",
				role = "bq.grid",
			}
			if folder_card_count > 1 then
				grid_props.drag = "reorder-cards"
			end
			kids[#kids + 1] = ui.el("div", grid_props, grid_cards)
		end
	end

	return ui.node("col", {
		key = "cards-pane",
		role = "bq.left",
		gap = "sm",
		grow = (not in_split) and 1 or nil,
		min = { w = 0 },
	}, kids)
end

local function available_preview_tabs(file: FileEntry?, preview: PreviewData?, rel_path: string): ({ { id: string, label: string } }, string)
	local ext = (file and file.ext ~= "" and file.ext:lower()) or (rel_path:match("%.([^./]+)$") or ""):lower()
	local kind = (preview and preview.kind) or (file and file.kind) or "other"
	local is_media = (preview and preview.isMedia) or kind == "media"
	local is_md = (kind == "doc") and (ext == "md" or ext == "mdx")

	local primary_label = "Code"
	if is_media then
		primary_label = "Media"
	elseif is_md then
		primary_label = "Rendered"
	end

	local tabs = {
		{ id = "primary", label = primary_label },
	}
	if is_md or (ext == "svg" and preview and preview.text ~= nil) then
		tabs[#tabs + 1] = { id = "raw", label = "Raw" }
	end
	if preview and preview.diff and preview.diff ~= "" then
		tabs[#tabs + 1] = { id = "diff", label = "Diff" }
	end
	return tabs, ext
end

local function build_preview_content(state: any, rel_path: string?): { Node }
	if not rel_path or rel_path == "" then
		return {
			ui.node("empty", {
				key = "prev-none",
				icon = "layers",
				title = "Select a file to preview",
				text = "Click any file or use j/k to inspect code, Markdown, media, or Git diffs.",
			}),
		}
	end

	local file = find_file(state.snapshot, rel_path)
	local preview: PreviewData? = (state.preview and state.preview.path == rel_path) and state.preview or nil
	local git_code = (preview and preview.git) or (file and file.git)
	local size_bytes = (preview and preview.size) or (file and file.size) or 0
	local lines_n = preview and preview.lines or 0

	local meta_spans: { any } = { ui.span(format_bytes(size_bytes), "muted mono") }
	if preview and not preview.isMedia and not preview.isBinary and lines_n > 0 then
		meta_spans[#meta_spans + 1] = ui.span(" · " .. pluralize(lines_n, "line"), "muted mono")
	end
	if preview and preview.truncated then
		meta_spans[#meta_spans + 1] = ui.span(" · truncated", "warning")
	end

	local head_top_kids: { Node } = {
		ui.node("icon", { key = "ico", name = file_icon(file), tone = "accent" }),
		ui.el("div", { key = "path", class = "bq-prev-path", grow = 1, shrink = 1, min = { w = 0 } }, {
			ui.text({ ui.span(rel_path, "strong mono") }),
		}),
	}
	if git_code then
		head_top_kids[#head_top_kids + 1] = ui.badge(git_code, GIT_TONE[git_code] or "neutral")
	end

	local tab_items, ext = available_preview_tabs(file, preview, rel_path)
	local active_tab = "primary"
	for _, t in ipairs(tab_items) do
		if t.id == state.preview_tab then
			active_tab = t.id
			break
		end
	end

	local action_row = ui.node("row", { key = "pacts", gap = "xs", wrap = true, align = "center" }, {
		ui.button("Open", {
			key = "p-open",
			icon = "doc",
			size = "sm",
			variant = "primary",
			actions = { click = "open-beside=" .. rel_path },
		}),
		ui.button("Glimpse", {
			key = "p-glimpse",
			icon = "sparkle",
			size = "sm",
			variant = "quiet",
			actions = { click = "glimpse=" .. rel_path },
		}),
		ui.button("Copy", {
			key = "p-copy",
			icon = "copy",
			size = "sm",
			variant = "quiet",
			title = "Copy absolute path",
			actions = { click = "copy-path=" .. rel_path },
		}),
		ui.button("Rename", {
			key = "p-rename",
			icon = "pen",
			size = "sm",
			variant = "quiet",
			actions = { click = "ask-rename=" .. rel_path },
		}),
		ui.button("Delete", {
			key = "p-del",
			icon = "trash",
			size = "sm",
			variant = "danger",
			actions = { click = "ask-delete=" .. rel_path },
		}),
	})

	local meta_row_kids: { Node } = {
		ui.text(meta_spans),
	}
	if #tab_items > 1 then
		meta_row_kids[#meta_row_kids + 1] = ui.node("tabs", {
			key = "preview-tabs",
			variant = "segmented",
			active = active_tab,
			items = tab_items,
		})
	end

	local kids: { Node } = {
		ui.node("row", { key = "phead", role = "bq.preview-head", justify = "between", align = "center", gap = "sm", wrap = true }, {
			ui.node("col", { key = "pinfo", gap = "xs", grow = 1, shrink = 1, min = { w = 0 } }, {
				ui.node("row", { key = "ptop", gap = "xs", align = "center" }, head_top_kids),
				ui.node("row", { key = "pmeta", gap = "sm", align = "center", wrap = true }, meta_row_kids),
			}),
			action_row,
		}),
	}

	if state.preview_loading then
		kids[#kids + 1] = ui.node("empty", {
			key = "pload",
			icon = "doc",
			title = "Loading preview…",
			text = rel_path,
		})
	elseif state.preview_error then
		kids[#kids + 1] = ui.node("empty", {
			key = "perr",
			icon = "warn",
			title = "Preview failed",
			text = state.preview_error,
		})
	elseif not preview then
		kids[#kids + 1] = ui.node("empty", {
			key = "pload",
			icon = "doc",
			title = "Loading preview…",
			text = rel_path,
		})
	elseif active_tab == "diff" and preview.diff and preview.diff ~= "" then
		kids[#kids + 1] = ui.node("col", { key = "pbody", role = "bq.preview-body" }, {
			ui.node("diff", { key = "diff", text = preview.diff, path = rel_path, wrap = false }),
		})
	elseif preview.isMedia and active_tab == "primary" then
		kids[#kids + 1] = ui.node("col", { key = "pbody", role = "bq.preview-body" }, {
			ui.node("media", { key = "media", path = preview.absPath }),
		})
	elseif preview.kind == "doc" and (ext == "md" or ext == "mdx") and active_tab == "primary" then
		local abs_dir = resolve_abs_path(state.root, parent_dir(rel_path))
		kids[#kids + 1] = ui.node("col", { key = "pbody", role = "bq.preview-body" }, {
			ui.md(preview.text or "", { cwd = abs_dir, run = false, icons = true, head = "hover" }),
		})
	elseif preview.isBinary then
		kids[#kids + 1] = ui.node("empty", {
			key = "pbin",
			icon = "doc",
			title = "Binary file",
			text = "Cannot preview binary content inline. Press Enter to open externally.",
		})
	else
		local code_props: { [string]: any } = {
			key = "code",
			text = preview.text or "",
			lang = lang_for_ext(ext),
			numbers = true,
			wrap = false,
		}
		if preview.diffMarks and #preview.diffMarks > 0 then
			code_props.marks = preview.diffMarks
		end
		local body_nodes: { Node } = {
			ui.node("code", code_props),
		}
		if preview.truncated then
			body_nodes[#body_nodes + 1] = ui.text({
				ui.span("Preview truncated at 96 KiB. Open the file to view its full contents.", "muted"),
			})
		end
		kids[#kids + 1] = ui.node("col", { key = "pbody", role = "bq.preview-body", gap = "xs" }, body_nodes)
	end

	return kids
end

local function build_preview_pane(state: any): Node
	return ui.node("col", {
		key = "preview-pane",
		role = "bq.preview",
		gap = "sm",
		min = { w = 0 },
	}, build_preview_content(state, state.selected_path))
end

local function build_narrow_preview_overlay(state: any): Node
	local rel_path = state.selected_path or ""
	local kids: { Node } = {
		ui.button("", {
			key = "close",
			icon = "x",
			size = "sm",
			variant = "quiet",
			title = "Close preview (Esc)",
			actions = { click = "close-preview" },
		}),
	}
	for _, n in ipairs(build_preview_content(state, rel_path)) do
		kids[#kids + 1] = n
	end

	return ui.col({
		ui.node("overlay", {
			key = "preview-drawer",
			side = "right",
			size = "lg",
			modal = false,
			icon = "doc",
			head = basename_of(rel_path),
			meta = parent_dir(rel_path) ~= "" and parent_dir(rel_path) or nil,
			["end"] = "layer.preview-drawer.close",
			actions = { outside = "close-preview" },
		}, kids),
	})
end

local function build_delete_modal(state: any): Node?
	local modal: DeleteModal? = state.modal
	if not modal or modal.kind ~= "delete" then return nil end

	local type_desc = modal.is_dir
		and ("Folder (" .. pluralize(modal.item_count, "file") .. ")")
		or "File"

	local body: { Node } = {}
	local head_text = modal.step == 1 and "Delete from disk? (1/2)" or "Final delete confirmation (2/2)"

	if modal.step == 1 then
		body[#body + 1] = ui.text({
			ui.span("This permanently deletes the selected item from disk and cannot be undone.", "muted"),
		})
		local info_kids: { Node } = {
			ui.text({ ui.span(modal.target_name, "strong"), ui.span("  ·  " .. type_desc, "muted") }),
			ui.text({ ui.span(modal.target_path, "path muted") }),
		}
		if modal.is_dir then
			info_kids[#info_kids + 1] = ui.text({
				ui.span("All nested files and subfolders, including hidden and ignored files, will be permanently removed.", "warning"),
			})
		end
		body[#body + 1] = ui.node("col", { key = "target-info", role = "bq.del-box", gap = "xs" }, info_kids)
		body[#body + 1] = ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "cancel-delete" },
			}),
			ui.button("Continue to final confirm", {
				key = "arm",
				icon = "warn",
				variant = "default",
				actions = { click = "arm-delete" },
			}),
		})
	else
		local warn_kids: { Node } = {
			ui.text({
				ui.span(
					"Final confirmation (2/2): Permanently delete '" .. modal.target_name .. "' from disk?",
					"strong error"
				),
			}),
			ui.text({ ui.span(type_desc .. " · " .. modal.target_path, "path muted") }),
		}
		if modal.is_dir then
			warn_kids[#warn_kids + 1] = ui.text({
				ui.span("All nested files and subfolders, including hidden and ignored files, will be permanently removed.", "error"),
			})
		end
		if modal.error then
			warn_kids[#warn_kids + 1] = ui.text({ ui.span(modal.error, "error") })
		end
		body[#body + 1] = ui.node("col", { key = "step2", role = "bq.del-step2", gap = "xs" }, warn_kids)
		body[#body + 1] = ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Back", {
				key = "back",
				icon = "arrow-left",
				variant = "quiet",
				disabled = modal.busy,
				actions = { click = "disarm-delete" },
			}),
			ui.button("Cancel", {
				key = "cancel",
				variant = "quiet",
				keys = { "esc" },
				disabled = modal.busy,
				actions = { click = "cancel-delete" },
			}),
			ui.button("Delete permanently", {
				key = "confirm",
				icon = "trash",
				variant = "danger",
				busy = modal.busy,
				disabled = modal.busy,
				actions = { click = "confirm-delete" },
			}),
		})
	end

	return ui.col({
		ui.node("overlay", {
			key = "confirm-del",
			icon = "trash",
			head = { ui.span(head_text) },
			meta = type_desc,
			size = "md",
			modal = true,
			foot = "layer.confirm-del.foot",
			actions = { outside = "cancel-delete" },
		}, body),
	})
end

local function build_dock(state: any): Node
	local search_input = ui.node("input", {
		key = "search",
		text = state.query,
		cursor = state.search_cursor,
		placeholder = "Filter files… (/)",
		icon = "search",
		clear = true,
		grow = 1,
	})

	local legend = ui.text({
		ui.span("j/k", "key"), ui.span(" move · ", "muted"),
		ui.span("↵", "key"), ui.span(" open · ", "muted"),
		ui.span("space", "key"), ui.span(" glimpse · ", "muted"),
		ui.span("o", "key"), ui.span(" root · ", "muted"),
		ui.span("f", "key"), ui.span(" jump · ", "muted"),
		ui.span("g", "key"), ui.span(" git · ", "muted"),
		ui.span("c", "key"), ui.span(" compact · ", "muted"),
		ui.span("p", "key"), ui.span(" pin · ", "muted"),
		ui.span("f2", "key"), ui.span(" rename · ", "muted"),
		ui.span("d", "key"), ui.span(" delete · ", "muted"),
		ui.span("⌫", "key"), ui.span(" up · ", "muted"),
		ui.span("/", "key"), ui.span(" filter", "muted"),
	})

	return ui.col({
		ui.node("col", { key = "dock-row", role = "bq.dock", gap = "xs" }, {
			search_input,
			ui.node("row", { key = "legend", role = "bq.legend", gap = "xs", wrap = true }, { legend }),
		}),
	})
end

local function move_selection(state: any, cx: BlockCx, delta: number): boolean
	local proj = compute_projection(state)
	local files = proj.visible_files
	if #files == 0 then return false end

	local cur_idx = 0
	for i, f in ipairs(files) do
		if f.path == state.selected_path then
			cur_idx = i
			break
		end
	end

	local next_idx
	if cur_idx == 0 then
		next_idx = delta > 0 and 1 or #files
	else
		next_idx = math.max(1, math.min(#files, cur_idx + delta))
	end

	local chosen = files[next_idx]
	if chosen then
		load_preview(state, cx, chosen.path, false)
		return true
	end
	return false
end

local function resolve_initial_root(cx: BlockCx, args: any, saved: any): string
	if type(args) == "table" and type(args[1]) == "string" and trim(args[1]) ~= "" then
		return normalize_root(args[1])
	end
	if type(saved) == "table" and type(saved.root) == "string" and trim(saved.root) ~= "" then
		return normalize_root(saved.root)
	end
	if type(cx.cwd) == "string" and trim(cx.cwd) ~= "" then
		return normalize_root(cx.cwd)
	end
	local ok, panes = pcall(tern.pane.list)
	if ok and type(panes) == "table" then
		for _, p in ipairs(panes) do
			if type(p.cwd) == "string" and trim(p.cwd) ~= "" then
				return normalize_root(p.cwd)
			end
		end
	end
	local home = tern.getenv("USERPROFILE") or tern.getenv("HOME")
	if type(home) == "string" and trim(home) ~= "" then
		return normalize_root(home)
	end
	return "."
end

local function validate_split_sizes(raw: any): { number }?
	if type(raw) ~= "table" then return nil end
	local a = tonumber(raw[1])
	local b = tonumber(raw[2])
	if not a or not b or a <= 0 or b <= 0 then return nil end
	local sum = a + b
	local na = math.max(0.2, math.min(0.8, a / sum))
	return { na, 1 - na }
end

local function cleanup_state(state: any)
	mounted_states[state] = nil
	cancel_wide_settle(state)
	stop_scan(state)
	stop_preview(state)
	if state.children then
		for pid, child in pairs(state.children) do
			pcall(function() child:kill() end)
			state.children[pid] = nil
		end
	end
	if state.timers then
		for tid, handle in pairs(state.timers) do
			pcall(function() handle:cancel() end)
			state.timers[tid] = nil
		end
	end
end

local function parse_action_event(ev: UiEvent): (string, string)
	local act = ev.act or ""
	local val = type(ev.value) == "string" and ev.value or ""
	local eq = act:find("=", 1, true)
	if eq then
		return act:sub(1, eq - 1), act:sub(eq + 1)
	end
	return act, val
end

local function toggle_compact_mode(state: any, cx: BlockCx)
	state.compact_cards = not state.compact_cards
	state.card_overrides = {}
	state.collapse_ver = (state.collapse_ver or 0) + 1
	cancel_pending_drawer(state)
	ensure_selection_for_view(state, cx, nil, true)
end

local function toggle_git_filter(state: any, cx: BlockCx)
	state.git_only = not state.git_only
	state.preview_tab = default_preview_tab(state)
	ensure_selection_for_view(state, cx, nil, true)
end

local function toggle_pin(state: any)
	state.pinned = not state.pinned
end

local function extract_dragged_card_key(ev: UiEvent): string?
	local item_id = type(ev.item) == "string" and ev.item or ""
	if item_id == "" then
		return nil
	end
	local container_id = type(ev.id) == "string" and ev.id or ""
	if container_id ~= "" then
		local prefix = container_id .. ".card:"
		if item_id:sub(1, #prefix) == prefix then
			return item_id:sub(#prefix + 1)
		end
	end
	return item_id:match("%.card:(.+)$") or item_id:match("^card:(.+)$")
end

local function current_folder_card_paths(proj: Projection): ({ string }, boolean)
	local paths: { string } = {}
	local has_current = false
	for i, card in ipairs(proj.browse_cards) do
		if card.card_kind == "current" then
			if i == 1 then
				has_current = true
			end
		else
			paths[#paths + 1] = card.key
		end
	end
	return paths, has_current
end

local function save_manual_order(state: any, drill_path: string, paths: { string })
	local latest = read_manual_orders()
	latest[manual_order_key(state.root, drill_path)] = paths
	state.manual_orders = latest
	pcall(tern.kv.set, KV_MANUAL_ORDER_KEY, latest)
	state.sort_ver = (state.sort_ver or 0) + 1
end

local function handle_reorder_cards(state: any, ev: UiEvent, cx: BlockCx)
	local dragged_key = extract_dragged_card_key(ev)
	local raw_target = tonumber(ev.value)
	if not dragged_key or dragged_key == "" or dragged_key:sub(1, 12) == "__current__:" or raw_target == nil then
		return
	end
	local proj = compute_projection(state)
	if proj.mode ~= "browse" then return end
	local folder_paths, has_current = current_folder_card_paths(proj)
	if #folder_paths <= 1 then return end

	local src_idx: number? = nil
	for i, p in ipairs(folder_paths) do
		if p == dragged_key then
			src_idx = i
			break
		end
	end
	if src_idx == nil then return end

	local adjusted = if has_current then (raw_target - 1) else raw_target
	local target_idx = math.max(1, math.min(#folder_paths, math.floor(adjusted) + 1))
	if target_idx == src_idx then return end

	local moved = table.remove(folder_paths, src_idx)
	table.insert(folder_paths, target_idx, moved)

	local switched_to_manual = state.sort_by ~= "manual"
	if switched_to_manual then
		state.sort_by = "manual"
		state.sort_dir = SORT_OPTION_BY_ID["manual"].default_dir
	end

	save_manual_order(state, proj.resolved_drill_path, folder_paths)
	ensure_selection_for_view(state, cx, nil, true)
	if switched_to_manual then
		cx:toast("info", "Bosquejo", "Switched to Manual order")
	end
end

local function move_manual_card(state: any, cx: BlockCx, card_key: string, delta: number)
	if state.sort_by ~= "manual" or card_key == "" or card_key:sub(1, 12) == "__current__:" then
		return
	end
	local proj = compute_projection(state)
	if proj.mode ~= "browse" then return end
	local folder_paths = current_folder_card_paths(proj)
	if #folder_paths <= 1 then return end

	local src_idx: number? = nil
	for i, p in ipairs(folder_paths) do
		if p == card_key then
			src_idx = i
			break
		end
	end
	if src_idx == nil then return end

	local target_idx = math.max(1, math.min(#folder_paths, src_idx + delta))
	if target_idx == src_idx then return end

	local moved = table.remove(folder_paths, src_idx)
	table.insert(folder_paths, target_idx, moved)
	save_manual_order(state, proj.resolved_drill_path, folder_paths)
	ensure_selection_for_view(state, cx, nil, true)
end

local function find_node_rel(snap: Snapshot, rel: string): string?
	if rel == "" then
		return ""
	end
	if snap.nodes[rel] ~= nil then
		return rel
	end
	if tern.runtime.os == "windows" then
		local target_lower = rel:lower()
		for k in pairs(snap.nodes) do
			if k:lower() == target_lower then
				return k
			end
		end
	end
	return nil
end

local function switch_to_root(state: any, cx: BlockCx, target: string, reset_git_only: boolean)
	if state.snapshot ~= nil then
		cache_put_root(state, state.root, state.show_hidden, state.snapshot, state.snapshot_sig)
	end
	local was_active = state.scan_mode == "active"
	cancel_pending_drawer(state)
	if reset_git_only then
		state.git_only = false
	end
	clear_selection(state)
	clear_preview_cache(state)
	state.root = target
	state.drill_path = ""
	state.query = ""
	state.search_cursor = 0
	state.expanded_cards = {}
	state.expanded_ver = (state.expanded_ver or 0) + 1
	state.card_overrides = {}
	state.collapse_ver = (state.collapse_ver or 0) + 1

	local cached = cache_get_root(state, target, state.show_hidden)
	if cached ~= nil then
		stop_scan(state)
		if was_active then
			cx:status(nil)
		end
		state.root = cached.root
		state.snapshot = cached.snapshot
		state.snapshot_sig = cached.snapshot_sig
		state.scan_error = nil
		ensure_selection_for_view(state, cx, nil, true)
		trigger_scan(state, cx, false, true)
	else
		state.snapshot = nil
		state.snapshot_sig = ""
		state.last_scan_at = 0
		trigger_scan(state, cx, false, false)
	end
end

local function handle_follow_dir(state: any, cx: BlockCx, raw_dir: string)
	if state.pinned or state.modal ~= nil then
		return
	end
	local target = normalize_root(raw_dir)
	if target == "" then
		return
	end
	local rel = relative_subpath(state.root, target)
	if rel ~= nil and state.snapshot ~= nil then
		local matched = find_node_rel(state.snapshot, rel)
		if matched ~= nil then
			if matched == state.drill_path then
				return
			end
			cancel_pending_drawer(state)
			set_drill_path(state, matched)
			ensure_selection_for_view(state, cx, nil, true)
			return
		end
	elseif rel == "" and state.scan_mode == "active" then
		return
	end
	switch_to_root(state, cx, target, false)
end

local function handle_search_key(state: any, k: Key, cx: BlockCx): boolean
	if k.name == "escape" then
		state.search_focused = false
		cx:frame({ { "focus", tern.json.null } })
		return true
	elseif k.name == "enter" then
		state.search_focused = false
		cx:frame({ { "focus", tern.json.null } })
		local proj = compute_projection(state)
		if #proj.visible_files > 0 then
			select_file(state, cx, proj.visible_files[1].path, false)
		end
		return true
	elseif k.name == "up" then
		return move_selection(state, cx, -1)
	elseif k.name == "down" then
		return move_selection(state, cx, 1)
	end

	local len = utf16_len(state.query)
	local cur = math.max(0, math.min(state.search_cursor or 0, len))
	local no_mod = not k.ctrl and not k.meta and not k.alt

	if no_mod and not k.shift then
		if k.name == "left" then
			state.search_cursor = prev_u16_offset(state.query, cur)
			return true
		elseif k.name == "right" then
			state.search_cursor = next_u16_offset(state.query, cur)
			return true
		elseif k.name == "home" then
			state.search_cursor = 0
			return true
		elseif k.name == "end" then
			state.search_cursor = len
			return true
		end
	end

	if no_mod then
		if k.name == "backspace" then
			if cur > 0 then
				local prev = prev_u16_offset(state.query, cur)
				state.query = splice16(state.query, prev, cur, "")
				state.search_cursor = prev
				ensure_selection_for_view(state, cx, nil, true)
			end
			return true
		elseif k.name == "delete" then
			if cur < len then
				local next_pos = next_u16_offset(state.query, cur)
				state.query = splice16(state.query, cur, next_pos, "")
				state.search_cursor = cur
				ensure_selection_for_view(state, cx, nil, true)
			end
			return true
		end

		local raw_text: string? = k.text
		if (raw_text == nil or raw_text == "") and k.name == "space" then
			raw_text = " "
		end
		if type(raw_text) == "string" and raw_text ~= "" then
			local ins = (raw_text:gsub("[\r\n]+", " "))
			state.query = splice16(state.query, cur, cur, ins)
			state.search_cursor = cur + utf16_len(ins)
			ensure_selection_for_view(state, cx, nil, true)
			return true
		end
	elseif k.ctrl and not k.meta and not k.alt and k.name == "u" then
		if cur > 0 then
			state.query = splice16(state.query, 0, cur, "")
			state.search_cursor = 0
			ensure_selection_for_view(state, cx, nil, true)
		end
		return true
	end

	return false
end

local block_def: BlockDef<any> = {
	font = "sans",
	features = { "edit" },

	init = function(cx, args, saved)
		local root = resolve_initial_root(cx, args, saved)
		local restore_saved = type(saved) == "table" and same_root(root, saved.root)
		local sort_by = type(saved) == "table" and validate_sort_by(saved.sort_by) or DEFAULT_SORT_BY
		local sort_opt = SORT_OPTION_BY_ID[sort_by]
		local sort_dir = type(saved) == "table" and validate_sort_dir(saved.sort_dir, sort_opt.default_dir) or sort_opt.default_dir
		local bg_style, drawer_style = read_appearance_prefs()
		local manual_orders = read_manual_orders()
		local initial_wide = (cx.cols or 80) >= WIDE_COLS

		local state: any = {
			root = root,
			drill_path = (restore_saved and type(saved.drill_path) == "string") and saved.drill_path or "",
			pinned = if type(saved) == "table" and saved.pinned ~= nil then saved.pinned == true else true,
			show_hidden = (restore_saved and saved.show_hidden == true) or false,
			git_only = (restore_saved and saved.git_only == true) or false,
			compact_cards = type(saved) == "table" and saved.compact_cards == true,
			sort_by = sort_by,
			sort_dir = sort_dir,
			sort_ver = 0,
			manual_orders = manual_orders,
			bg_style = bg_style,
			drawer_style = drawer_style,
			card_overrides = {},
			collapse_ver = 0,
			split_sizes = restore_saved and validate_split_sizes(saved.split_sizes) or { 0.60, 0.40 },
			query = "",
			search_cursor = 0,
			search_focused = false,
			expanded_cards = {},
			expanded_ver = 0,
			_proj_cache = nil,
			last_wide = initial_wide,
			layout_wide = initial_wide,
			wide_settle_timer = nil,
			selected_path = nil,
			narrow_preview_open = false,
			pending_drawer_timer = nil,
			pending_drawer_path = nil,
			preview = nil,
			preview_tab = (restore_saved and saved.git_only == true) and "diff" or "primary",
			preview_loading = false,
			preview_error = nil,
			preview_seq = 0,
			preview_child = nil,
			preview_debounce_timer = nil,
			preview_cache = {},
			preview_cache_order = {},
			root_cache = {} :: { [string]: CachedRootEntry },
			root_cache_order = {} :: { string },
			snapshot = nil,
			snapshot_sig = "",
			scan_mode = "idle",
			last_scan_at = 0,
			pending_silent_scan = false,
			scan_error = nil,
			scan_seq = 0,
			scan_child = nil,
			rename_seq = 0,
			delete_seq = 0,
			modal = nil,
			children = {},
			timers = {},
		}

		mounted_states[state] = true
		trigger_scan(state, cx, false)
		return state
	end,

	title = function(state)
		local name = (state.snapshot and state.snapshot.rootName ~= "" and state.snapshot.rootName)
			or basename_of(state.root)
		if not name or name == "" then
			name = "Files"
		end
		local t = "Bosquejo · " .. name
		if state.drill_path and state.drill_path ~= "" then
			t = t .. " / " .. state.drill_path
		end
		return t
	end,

	view = function(state, _cx)
		local wide = is_wide_layout(state)
		local proj = compute_projection(state)
		local topbar = build_topbar(state)
		local nav = build_breadcrumb_bar(state, proj, wide)
		local left_pane = build_cards_pane(state, proj, wide)

		local body: Node
		if wide then
			local right_pane = build_preview_pane(state)
			body = ui.node("split", {
				key = "workspace",
				dir = "row",
				variant = "hairline",
				sizes = state.split_sizes or { 0.60, 0.40 },
				min = { "36ch", "30ch" },
				grow = 1,
			}, { left_pane, right_pane })
		else
			body = left_pane
		end

		local layer: Node? = nil
		if state.modal then
			layer = build_delete_modal(state)
		elseif not wide and state.narrow_preview_open and state.selected_path then
			layer = build_narrow_preview_overlay(state)
		end

		return {
			main = ui.node("col", { role = "bq.main", gap = "sm" }, {
				ui.node("col", { key = "shell", role = "bq.shell", gap = "sm", grow = 1 }, {
					topbar,
					nav,
					body,
				}),
			}),
			dock = build_dock(state),
			layer = layer,
		}
	end,

	resize = function(state, cols, _rows, cx)
		local target_wide = cols >= WIDE_COLS
		state.last_wide = target_wide
		if target_wide == state.layout_wide then
			cancel_wide_settle(state)
			return
		end
		cancel_wide_settle(state)
		state.wide_settle_timer = track_timer(state, WIDE_SETTLE_MS, function()
			state.wide_settle_timer = nil
			if not pane_alive(cx.pane) then return end
			if state.last_wide == state.layout_wide then return end
			state.layout_wide = state.last_wide
			if state.layout_wide then
				cancel_pending_drawer(state)
				state.narrow_preview_open = false
			end
			ensure_selection_for_view(state, cx, nil, false)
			cx:render()
		end)
	end,

	key = function(state, k, cx)
		if state.modal then
			if k.name == "escape" then
				if not state.modal.busy then
					state.modal = nil
					return true
				end
			end
			return false
		end

		if state.search_focused then
			return handle_search_key(state, k, cx)
		end

		local no_mod = not k.ctrl and not k.meta and not k.alt

		if k.name == "/" and no_mod then
			state.search_focused = true
			state.search_cursor = utf16_len(state.query)
			cx:frame({ { "focus", "dock.dock-row.search" } })
			return true
		elseif k.name == "backspace" and no_mod then
			if state.drill_path ~= "" and not is_filtered_mode(state) then
				cancel_pending_drawer(state)
				set_drill_path(state, parent_dir(state.drill_path))
				ensure_selection_for_view(state, cx, nil, true)
				return true
			end
			return false
		elseif k.name == "o" and no_mod then
			trigger_prompt_root(state, cx)
			return true
		elseif k.name == "f" and no_mod then
			trigger_pick_folder(state, cx)
			return true
		elseif k.name == "g" and no_mod then
			toggle_git_filter(state, cx)
			return true
		elseif k.name == "c" and no_mod then
			toggle_compact_mode(state, cx)
			return true
		elseif k.name == "p" and no_mod then
			toggle_pin(state)
			return true
		elseif k.name == "r" and no_mod then
			cache_delete_root(state, state.root, state.show_hidden)
			clear_preview_cache(state)
			trigger_scan(state, cx, true)
			return true
		elseif (k.name == "j" and no_mod) or k.name == "down" then
			return move_selection(state, cx, 1)
		elseif (k.name == "k" and no_mod) or k.name == "up" then
			return move_selection(state, cx, -1)
		elseif k.name == "enter" then
			local target = selected_visible_path(state)
			if target then
				dismiss_narrow_drawer(state)
				open_file_link(state, cx, target, "beside")
				return true
			end
			return false
		elseif k.name == "space" and no_mod then
			local target = selected_visible_path(state)
			if target then
				dismiss_narrow_drawer(state)
				open_file_link(state, cx, target, "glimpse")
				return true
			end
			return false
		elseif k.name == "f2" then
			local target = selected_visible_path(state)
			if target then
				trigger_rename_prompt(state, cx, target, false)
				return true
			end
			return false
		elseif k.name == "d" and no_mod then
			local target = selected_visible_path(state)
			if target then
				open_delete_modal(state, target, false)
				return true
			end
			return false
		elseif k.name == "escape" then
			if state.narrow_preview_open or state.pending_drawer_timer ~= nil then
				dismiss_narrow_drawer(state)
				return true
			elseif state.query ~= "" then
				state.query = ""
				state.search_cursor = 0
				ensure_selection_for_view(state, cx, nil, true)
				return true
			elseif state.git_only then
				state.git_only = false
				state.preview_tab = default_preview_tab(state)
				ensure_selection_for_view(state, cx, nil, true)
				return true
			elseif state.drill_path ~= "" then
				cancel_pending_drawer(state)
				set_drill_path(state, parent_dir(state.drill_path))
				ensure_selection_for_view(state, cx, nil, true)
				return true
			end
			return false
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

		if ev.ev == "focus" and ev.id and ev.id:sub(-7) == ".search" then
			state.search_focused = true
			cx:frame({ { "focus", ev.id } })
			return
		end

		if ev.ev == "edit" and ev.id and ev.id:sub(-7) == ".search" then
			if ev.len == utf16_len(state.query) then
				state.query, state.search_cursor = apply_search_edit(state.query, ev)
				ensure_selection_for_view(state, cx, nil, true)
			end
			return
		end

		if ev.ev == "change" and ev.id and (ev.id == "main.shell.workspace" or ev.id:sub(-10) == ".workspace") then
			local raw_sizes = type(ev.value) == "table" and ev.value or (type(ev.sizes) == "table" and ev.sizes or nil)
			local valid = validate_split_sizes(raw_sizes)
			if valid then
				state.split_sizes = valid
			end
			return
		end

		if ev.ev == "select" and ev.id and ev.id:sub(-13) == ".preview-tabs" and type(ev.item) == "string" then
			blur_search()
			state.preview_tab = ev.item
			return
		end

		if ev.ev ~= "action" then return end

		local act, val = parse_action_event(ev)

		if act == "auto-refresh" then
			if state.modal ~= nil or state.root == "" then
				return
			end
			if val == "focus" and state.last_scan_at > 0 and (tern.now() - state.last_scan_at) < FOCUS_COOLDOWN_MS then
				return
			end
			trigger_scan(state, cx, false, true)
			return
		end

		if act == "follow-dir" then
			handle_follow_dir(state, cx, val)
			return
		end

		if act == "sync-appearance" then
			local bg, dr = val:match("^([^|]+)|([^|]+)$")
			if bg and BG_OPTION_BY_ID[bg] and dr and DRAWER_OPTION_BY_ID[dr] then
				state.bg_style = bg
				state.drawer_style = dr
			else
				state.bg_style, state.drawer_style = read_appearance_prefs()
			end
			return
		end

		if act == "clear" then
			state.query = ""
			state.search_cursor = 0
			ensure_selection_for_view(state, cx, nil, true)
			return
		end

		blur_search()

		if act == "drill" or act == "drill-to" then
			cancel_pending_drawer(state)
			set_drill_path(state, val)
			if is_filtered_mode(state) then
				state.query = ""
				state.search_cursor = 0
				if state.git_only then
					state.git_only = false
					state.preview_tab = default_preview_tab(state)
				end
			end
			ensure_selection_for_view(state, cx, nil, true)
			return
		elseif act == "drill-clear" then
			cancel_pending_drawer(state)
			set_drill_path(state, val)
			state.query = ""
			state.search_cursor = 0
			if state.git_only then
				state.git_only = false
				state.preview_tab = default_preview_tab(state)
			end
			ensure_selection_for_view(state, cx, nil, true)
			return
		elseif act == "drill-up" then
			cancel_pending_drawer(state)
			if state.drill_path ~= "" then
				set_drill_path(state, parent_dir(state.drill_path))
				ensure_selection_for_view(state, cx, nil, true)
			end
			return
		elseif act == "select" and val ~= "" then
			select_file(state, cx, val, true)
			return
		elseif act == "open-preview" then
			local target = selected_visible_path(state)
			if target then
				state.narrow_preview_open = true
				load_preview(state, cx, target, false)
			end
			return
		elseif act == "close-preview" then
			dismiss_narrow_drawer(state)
			return
		elseif act == "expand-card" and val ~= "" then
			state.expanded_cards[val] = (not state.expanded_cards[val]) or nil
			state.expanded_ver = (state.expanded_ver or 0) + 1
			ensure_selection_for_view(state, cx, nil, true)
			return
		elseif act == "toggle-compact" then
			toggle_compact_mode(state, cx)
			return
		elseif act == "set-sort" and val ~= "" then
			local opt = SORT_OPTION_BY_ID[val]
			if opt then
				state.sort_by = opt.id
				state.sort_dir = opt.default_dir
				if opt.id == "manual" then
					state.manual_orders = read_manual_orders()
				end
				state.sort_ver = (state.sort_ver or 0) + 1
				cancel_pending_drawer(state)
				ensure_selection_for_view(state, cx, nil, true)
			end
			return
		elseif act == "set-sort-dir" and (val == "asc" or val == "desc") then
			state.sort_dir = val
			state.sort_ver = (state.sort_ver or 0) + 1
			cancel_pending_drawer(state)
			ensure_selection_for_view(state, cx, nil, true)
			return
		elseif act == "reorder-cards" then
			handle_reorder_cards(state, ev, cx)
			return
		elseif act == "move-card-up" and val ~= "" then
			move_manual_card(state, cx, val, -1)
			return
		elseif act == "move-card-down" and val ~= "" then
			move_manual_card(state, cx, val, 1)
			return
		elseif act == "pick-bg" then
			cx:open(encode_link("pick_bg", { block_pane = cx.pane }))
			return
		elseif act == "pick-drawer" then
			cx:open(encode_link("pick_drawer", { block_pane = cx.pane }))
			return
		elseif act == "toggle-card-collapse" and val ~= "" then
			local card_kind = val:sub(1, 12) == "__current__:" and "current" or "folder"
			toggle_card_collapse(state, val, card_kind)
			cancel_pending_drawer(state)
			ensure_selection_for_view(state, cx, nil, true)
			return
		elseif act == "toggle-git" then
			toggle_git_filter(state, cx)
			return
		elseif act == "toggle-hidden" then
			state.show_hidden = not state.show_hidden
			clear_preview_cache(state)
			trigger_scan(state, cx, true)
			return
		elseif act == "toggle-pin" then
			toggle_pin(state)
			return
		elseif act == "refresh" then
			cache_delete_root(state, state.root, state.show_hidden)
			clear_preview_cache(state)
			trigger_scan(state, cx, true)
			return
		elseif act == "jump-folder" then
			trigger_pick_folder(state, cx)
			return
		elseif act == "prompt-root" then
			trigger_prompt_root(state, cx)
			return
		elseif act == "set-root" and val ~= "" then
			local norm = normalize_root(val)
			if norm ~= "" then
				state.pinned = true
				switch_to_root(state, cx, norm, true)
			end
			return
		elseif act == "open-beside" and val ~= "" then
			dismiss_narrow_drawer(state)
			open_file_link(state, cx, val, "beside")
			return
		elseif act == "open-tab" and val ~= "" then
			dismiss_narrow_drawer(state)
			open_file_link(state, cx, val, "tab")
			return
		elseif act == "glimpse" and val ~= "" then
			dismiss_narrow_drawer(state)
			open_file_link(state, cx, val, "glimpse")
			return
		elseif act == "open-terminal" then
			open_terminal_link(state, cx, val)
			return
		elseif act == "copy-path" then
			local abs_p = os_path(resolve_abs_path(state.root, val))
			cx:copy(abs_p)
			cx:toast("info", "Copied path", abs_p)
			return
		elseif act == "copy-rel" then
			local rel_p = val ~= "" and val or "."
			cx:copy(rel_p)
			cx:toast("info", "Copied relative path", rel_p)
			return
		elseif act == "ask-rename" and val ~= "" then
			trigger_rename_prompt(state, cx, val, false)
			return
		elseif act == "ask-rename-dir" and val ~= "" then
			trigger_rename_prompt(state, cx, val, true)
			return
		elseif act == "apply-rename" and val ~= "" then
			local payload = decode_b64_json(val)
			if type(payload) == "table" and type(payload.rel_path) == "string" and type(payload.new_name) == "string" then
				execute_rename(state, cx, payload.rel_path, payload.new_name)
			end
			return
		elseif act == "ask-delete" and val ~= "" then
			open_delete_modal(state, val, false)
			return
		elseif act == "ask-delete-dir" and val ~= "" then
			open_delete_modal(state, val, true)
			return
		elseif act == "arm-delete" then
			if state.modal and state.modal.kind == "delete" and not state.modal.busy then
				state.modal.step = 2
				state.modal.error = nil
			end
			return
		elseif act == "disarm-delete" then
			if state.modal and state.modal.kind == "delete" and not state.modal.busy then
				state.modal.step = 1
				state.modal.error = nil
			end
			return
		elseif act == "cancel-delete" then
			if state.modal and not state.modal.busy then
				state.modal = nil
			end
			return
		elseif act == "confirm-delete" then
			execute_delete(state, cx)
			return
		end
	end,

	save = function(state)
		return {
			root = state.root,
			drill_path = state.drill_path,
			pinned = state.pinned,
			show_hidden = state.show_hidden,
			git_only = state.git_only,
			compact_cards = state.compact_cards,
			sort_by = state.sort_by,
			sort_dir = state.sort_dir,
			split_sizes = state.split_sizes,
		}
	end,

	unmount = function(state, _cx)
		cleanup_state(state)
	end,
}

tern.block.define("explorer", block_def)

tern.on("unload", function()
	for st in pairs(mounted_states) do
		cleanup_state(st)
	end
end)
