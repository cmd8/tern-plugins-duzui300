--!strict

local ui = tern.ui

local MAX_BOARD_BYTES = 4 * 1024 * 1024
local MAX_LCS_MATRIX_CELLS = 250000
local SYNC_INTERVAL_MS = 2500
local DONE_MARKER = "<!-- flowboard:done -->"
local LANE_CELLS = 34
local MAX_UNDO = 60
local MOTION_CARD_LIMIT = 40
local DAY_CACHE_TTL_MS = 15000

type Subtask = {
	line_index: number,
	text: string,
	done: boolean,
}

type DayContext = {
	iso: string?,
	year: number?,
	time: number?,
}

type FilterQuery = {
	empty: boolean,
	tags: { string },
	terms: { string },
}

type CardMeta = {
	display: string,
	spans: { Span }?,
	has_rich_spans: boolean,
	tags: { string },
	tag_set: { [string]: boolean },
	search_blob: string,
	due: string?,
	due_y: number?,
	due_m: number?,
	due_d: number?,
	due_time: number?,
	due_tone: string?,
	cached_due_day: string?,
	cached_due_done: boolean?,
	cached_due_label: string?,
	subtasks: { Subtask },
	sub_done: number,
	sub_total: number,
	note_lines: { string },
	notes_md: string,
}

type Card = {
	id: number,
	text: string,
	done: boolean,
	bullet: string,
	raw: string?,
	body: { string },
	home: number?,
	meta: CardMeta,
	_ver: number,
	_ck_ver: number,
	_ck_lane: number,
	_ck_sel: boolean,
	_ck_insp: boolean,
	_ck_motion: boolean,
	_ck_lsig: string,
	_ck_day: string,
	_ck_node: Node?,
}

type Lane = {
	id: number,
	slug: string,
	title: string,
	done: boolean,
	cards: { Card },
	gaps: { [number]: { string } },
	heading_raw: string?,
}

type Editing = {
	kind: "card" | "lane",
	lane: number,
	card: number?,
	at: number?,
	text: string,
	cursor: number,
	undo_stack: { { text: string, cursor: number } },
	new_lane: boolean?,
	base_text: string?,
}

type Doc = {
	lanes: { Lane },
	preamble: { string },
	newline: string,
	final_newline: boolean,
}

type InspectorModal = {
	kind: "inspector",
	card_id: number,
	subtask_draft: string,
	subtask_cursor: number,
	subtask_undo: { { text: string, cursor: number } },
}

type ModalState =
	| { kind: "none" }
	| InspectorModal
	| { kind: "diff" }
	| { kind: "confirm_delete_lane", lane_id: number }
	| { kind: "shortcuts" }

type State = {
	pane: number,
	path: string,
	lanes: { Lane },
	preamble: { string },
	newline: string,
	final_newline: boolean,
	file_missing: boolean,
	disk_text: string?,
	disk_hash: string?,
	clean_text: string,
	conflict: boolean,
	conflict_disk_text: string?,
	cols: number,
	filter: string,
	filter_cursor: number,
	filter_undo: { { text: string, cursor: number } },
	hide_done: boolean,
	view: "board" | "list",
	last_rendered_view: ("board" | "list")?,
	folded: { [string]: boolean },
	editing: Editing?,
	focus: string?,
	selected: { lane: number, card: number }?,
	modal: ModalState,
	undo: { string },
	redo: { string },
	error: string?,
	stopped: boolean,
}

local active_timers: { [number]: TimerHandle } = {}
local last_summary_seq = 0

tern.on("unload", function()
	for pane, handle in active_timers do
		pcall(function()
			handle:cancel()
		end)
		active_timers[pane] = nil
	end
end)

local function mk_span(t: string, s: string?): Span
	if s and s ~= "" then
		return { t = t, s = s }
	end
	return { t = t }
end

local function mk_link(t: string, href: string, s: string?): Span
	if s and s ~= "" then
		return { t = t, href = href, s = s }
	end
	return { t = t, href = href }
end

local function mk_node(k: string, p: { [string]: any }?, c: { Node }?): Node
	return {
		k = k,
		p = p,
		c = if c and #c > 0 then c else nil,
	}
end

local function mk_el(tag: string, props: { [string]: any }?, children: { Node }?): Node
	local p: { [string]: any } = props or {}
	p.tag = tag
	return {
		k = "el",
		p = p,
		c = if children and #children > 0 then children else nil,
	}
end

local function mk_col(children: { Node }): Node
	return {
		k = "col",
		p = { gap = "sm" },
		c = if #children > 0 then children else nil,
	}
end

local function mk_text(spans: Spans): Node
	return {
		k = "text",
		p = { spans = spans },
	}
end

local function mk_badge(text: string, tone: string, extra: { [string]: any }?): Node
	local p: { [string]: any } = extra or {}
	p.text = text
	p.tone = tone
	return {
		k = "badge",
		p = p,
	}
end

local function mk_button(text: string?, props: { [string]: any }?): Node
	local p: { [string]: any } = props or {}
	p.text = text or ""
	return {
		k = "button",
		p = p,
	}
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
	if path:sub(1, 8):upper() == "\\\\?\\UNC\\" then
		return "\\\\" .. path:sub(9)
	end
	if path:sub(1, 4) == "\\\\?\\" then
		return path:sub(5)
	end
	if path:sub(1, 8):upper() == "//?/UNC/" then
		return "//" .. path:sub(9)
	end
	if path:sub(1, 4) == "//?/" then
		return path:sub(5)
	end
	return path
end

local function undo_hint(): string
	if tern.runtime and tern.runtime.os == "macos" then
		return "Cmd+Z"
	end
	return "Ctrl+Z"
end

local function url_encode(text: string): string
	return (text:gsub("([^%w%-%_%.%~])", function(ch: string)
		return string.format("%%%02X", string.byte(ch))
	end))
end

local function today_iso(): string?
	local ok, result = pcall(os.date, "%Y-%m-%d")
	if ok and type(result) == "string" and result:match("^%d%d%d%d%-%d%d%-%d%d$") then
		return result
	end
	return nil
end

local function utf16_len(text: string): number
	local length = 0
	for _, codepoint in utf8.codes(text) do
		length += if codepoint > 0xFFFF then 2 else 1
	end
	return length
end

local function u16_to_byte(text: string, index: number): number
	if index <= 0 then
		return 1
	end
	local units = 0
	local byte = 1
	while byte <= #text do
		if units >= index then
			return byte
		end
		local codepoint = utf8.codepoint(text, byte)
		local width = if codepoint > 0xFFFF then 2 else 1
		if units + width > index then
			return byte
		end
		units += width
		local next_byte = utf8.offset(text, 2, byte)
		byte = next_byte or (#text + 1)
	end
	return #text + 1
end

local function splice16(text: string, from: number, to: number, insert: string): string
	local start = u16_to_byte(text, from)
	local stop = u16_to_byte(text, to)
	return text:sub(1, start - 1) .. insert .. text:sub(stop)
end

local function utf8_truncate(text: string, max_bytes: number): string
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

local function is_absolute_path(path: string): boolean
	return path:sub(1, 1) == "/" or path:sub(1, 2) == "\\\\" or path:match("^[A-Za-z]:[\\/]") ~= nil
end

local function previous16(text: string, cursor: number): number
	if cursor <= 0 then
		return 0
	end
	local units = 0
	local prev_units = 0
	for _, codepoint in utf8.codes(text) do
		local width = if codepoint > 0xFFFF then 2 else 1
		if units + width >= cursor then
			return units
		end
		prev_units = units
		units += width
	end
	return prev_units
end

local function next16(text: string, cursor: number): number
	local target = math.max(0, cursor)
	local units = 0
	for _, codepoint in utf8.codes(text) do
		local width = if codepoint > 0xFFFF then 2 else 1
		units += width
		if units > target then
			return units
		end
	end
	return units
end

local last_card_id = 0
local last_lane_id = 0

local function new_card_id(): number
	last_card_id += 1
	return last_card_id
end

local function new_lane_id(): number
	last_lane_id += 1
	return last_lane_id
end

local function lane_slug(title: string): string
	local slug = title:lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
	return if slug == "" then "lane" else slug
end

local function split_lines(text: string): { string }
	local lines: { string } = {}
	if text == "" then
		return lines
	end
	local pos = 1
	while pos <= #text do
		local nl = text:find("\n", pos, true)
		if nl then
			table.insert(lines, text:sub(pos, nl - 1))
			pos = nl + 1
		else
			table.insert(lines, text:sub(pos))
			break
		end
	end
	return lines
end

local function fence_mark(line: string): (string?, number?)
	local ticks, rest = line:match("^%s*(```+)(.*)$")
	if ticks and rest ~= nil then
		-- CommonMark backtick fences cannot contain backticks in the info string.
		if not rest:find("`", 1, true) then
			return "`", #ticks
		end
		return nil, nil
	end
	local tildes = line:match("^%s*(~~~+)")
	if tildes then
		return "~", #tildes
	end
	return nil, nil
end

local function closes_fence(line: string, fence_char: string, fence_len: number): boolean
	local run = line:match("^%s*([`~]+)%s*$")
	if not run then
		return false
	end
	if run:sub(1, 1) ~= fence_char or #run < fence_len then
		return false
	end
	for i = 2, #run do
		if run:sub(i, i) ~= fence_char then
			return false
		end
	end
	return true
end

local function is_indented(line: string): boolean
	return line:sub(1, 1) == "\t" or line:sub(1, 2) == "  "
end

local function is_blank(line: string): boolean
	return line:match("^%s*$") ~= nil
end

local function parse_task_line(line: string): (string?, boolean?, string?)
	local bullet, check, rest = line:match("^([%-%*%+])%s+%[([ xX])%](.*)$")
	if not bullet then
		return nil, nil, nil
	end
	if rest == "" then
		return bullet, check ~= " ", ""
	end
	local after = rest:match("^%s+(.*)$")
	if after == nil then
		return nil, nil, nil
	end
	return bullet, check ~= " ", after
end

local DAYS_IN_MONTH = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
local SHORT_MONTHS = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }

local function valid_iso_date(date_str: string): boolean
	local y, m, d = date_str:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
	if not y then
		return false
	end
	local year = tonumber(y) or 0
	local month = tonumber(m) or 0
	local day = tonumber(d) or 0
	if month < 1 or month > 12 or day < 1 then
		return false
	end
	local max_day = DAYS_IN_MONTH[month]
	if month == 2 and ((year % 4 == 0 and year % 100 ~= 0) or (year % 400 == 0)) then
		max_day = 29
	end
	return day <= max_day
end

local cached_day_ctx: DayContext? = nil
local last_day_check_ms = -DAY_CACHE_TTL_MS

local function get_day_context(): DayContext
	local now_ms = tern.now()
	if cached_day_ctx ~= nil and (now_ms - last_day_check_ms) <= DAY_CACHE_TTL_MS then
		return cached_day_ctx
	end
	last_day_check_ms = now_ms
	local iso = today_iso()
	local year: number? = nil
	local t_today: number? = nil
	if iso then
		local ty_s, tm_s, td_s = iso:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
		local ty = tonumber(ty_s)
		local tm = tonumber(tm_s)
		local td = tonumber(td_s)
		if ty and tm and td then
			year = ty
			local ok_today, t = pcall(os.time, { year = ty, month = tm, day = td, hour = 12 })
			if ok_today and type(t) == "number" then
				t_today = t
			end
		end
	end
	local ctx: DayContext = {
		iso = iso,
		year = year,
		time = t_today,
	}
	cached_day_ctx = ctx
	return ctx
end

local function due_tone_for(due: string?, done: boolean, day_ctx: DayContext): string?
	if due == nil then
		return nil
	end
	if done then
		return "muted"
	end
	local today = day_ctx.iso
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

local function format_due_label_cached(meta: CardMeta, done: boolean, tone: string?, day_ctx: DayContext): string
	local due = meta.due
	if due == nil then
		return ""
	end
	local day_key = day_ctx.iso or ""
	if meta.cached_due_day == day_key and meta.cached_due_done == done and meta.cached_due_label ~= nil then
		return meta.cached_due_label
	end
	local year = meta.due_y
	local month = meta.due_m
	local day = meta.due_d
	if not (year and month and day and month >= 1 and month <= 12) then
		meta.cached_due_day = day_key
		meta.cached_due_done = done
		meta.cached_due_label = due
		return due
	end
	local short_date = SHORT_MONTHS[month] .. " " .. tostring(day)
	if day_ctx.year ~= nil and year ~= day_ctx.year then
		short_date = short_date .. ", " .. tostring(year)
	end
	local day_diff: number? = nil
	if meta.due_time ~= nil and day_ctx.time ~= nil then
		day_diff = math.floor((meta.due_time - day_ctx.time) / 86400 + 0.5)
	end
	local label: string
	if day_diff == 0 then
		label = "Today"
	elseif day_diff == 1 then
		label = "Tomorrow"
	elseif day_diff == -1 then
		label = "Yesterday"
	elseif tone == "error" then
		label = "Overdue · " .. short_date
	else
		label = short_date
	end
	meta.cached_due_day = day_key
	meta.cached_due_done = done
	meta.cached_due_label = label
	return label
end

local function strip_inline_code_and_urls(text: string): string
	local cleaned = text:gsub("``.-``", " ")
	cleaned = cleaned:gsub("`[^`]*`", " ")
	cleaned = cleaned:gsub("%[([^%]]+)%]%([^%)]+%)", "%1")
	cleaned = cleaned:gsub("https?://%S+", " ")
	return cleaned
end

local function dedent_notes(lines: { string }): string
	local min_indent: number? = nil
	local first_non_empty: number? = nil
	local last_non_empty = 0
	for i, line in ipairs(lines) do
		if not is_blank(line) then
			if first_non_empty == nil then
				first_non_empty = i
			end
			last_non_empty = i
			local expanded = line:gsub("^\t", "  ")
			local lead = #(expanded:match("^( *)") or "")
			if min_indent == nil or lead < min_indent then
				min_indent = lead
			end
		end
	end
	if first_non_empty == nil then
		return ""
	end
	local cut = min_indent or 0
	local out: { string } = {}
	for i = first_non_empty, last_non_empty do
		local expanded = lines[i]:gsub("^\t", "  ")
		if is_blank(expanded) then
			table.insert(out, "")
		else
			table.insert(out, expanded:sub(cut + 1))
		end
	end
	return table.concat(out, "\n")
end

local function strip_meta_from_display(text: string): string
	local parts: { string } = {}
	local pos = 1
	local len = #text
	local function clean_plain(seg: string, at_start: boolean): string
		local s = (if at_start then "\1 " else "") .. seg
		-- Mark parens/brackets that hosted a stripped tag so we collapse only newly emptied pairs, not literal calls like init().
		s = s:gsub("([%s%(%[])#[A-Za-z][A-Za-z0-9_%-]*", function(prefix: string)
			if prefix == "(" or prefix == "[" then
				return prefix .. "\2"
			end
			return prefix
		end)
		s = s:gsub("(%s)([Dd][Uu][Ee]:(%d%d%d%d%-%d%d%-%d%d)[%w%-]*)", function(ws: string, full: string, date_str: string)
			if #full == 14 and valid_iso_date(date_str) then
				return ""
			end
			return ws .. full
		end)
		s = s:gsub("(%s)(@[Dd][Uu][Ee]%((%d%d%d%d%-%d%d%-%d%d)%))", function(ws: string, full: string, date_str: string)
			if valid_iso_date(date_str) then
				return ""
			end
			return ws .. full
		end)
		s = s:gsub("%(\2%s*%)", "")
		s = s:gsub("%[\2%s*%]", "")
		s = s:gsub("\2", "")
		return if at_start then (s:gsub("^\1%s?", "")) else s
	end
	while pos <= len do
		local c2_s, c2_e = text:find("``.-``", pos)
		local c_s, c_e = text:find("`[^`]*`", pos)
		local l_s, l_e = text:find("%[[^%]]+%]%([^%)]+%)", pos)
		local u_s, u_e = text:find("https?://%S+", pos)
		local best_s: number? = nil
		local best_e: number? = nil
		local function consider(s: number?, e: number?)
			if s and e and (best_s == nil or s < best_s) then
				best_s, best_e = s, e
			end
		end
		consider(c2_s, c2_e)
		consider(c_s, c_e)
		consider(l_s, l_e)
		consider(u_s, u_e)
		if best_s and best_e then
			if best_s > pos then
				table.insert(parts, clean_plain(text:sub(pos, best_s - 1), pos == 1))
			end
			table.insert(parts, text:sub(best_s, best_e))
			pos = best_e + 1
		else
			table.insert(parts, clean_plain(text:sub(pos), pos == 1))
			break
		end
	end
	local display = trim(table.concat(parts, ""):gsub("%s+", " "))
	return if display == "" then text else display
end

local function parse_inline_spans(text: string): { Span }
	if text == "" then
		return { mk_span("(empty)", "muted") }
	end
	local spans: { Span } = {}
	local pos = 1
	local len = #text
	while pos <= len do
		local c2_s, c2_e, c2_body = text:find("``(.-)``", pos)
		local c1_s, c1_e, c1_body = text:find("`([^`]+)`", pos)
		local b_s, b_e, b_body = text:find("%*%*([^%*]+)%*%*", pos)
		local l_s, l_e, l_label, l_url = text:find("%[([^%]]+)%]%((https?://[^%s%)]+)%)", pos)

		local kind: string? = nil
		local best_s: number? = nil
		local best_e: number? = nil
		local function consider(k: string, s: number?, e: number?)
			if s and e and (best_s == nil or s < best_s) then
				kind, best_s, best_e = k, s, e
			end
		end
		if c2_s and c2_e and c2_body and c2_body ~= "" then
			consider("code2", c2_s, c2_e)
		end
		if c1_s and c1_e and c1_body and c1_body ~= "" then
			consider("code1", c1_s, c1_e)
		end
		if b_s and b_e and b_body and b_body ~= "" then
			consider("bold", b_s, b_e)
		end
		if l_s and l_e and l_label and l_url then
			consider("link", l_s, l_e)
		end

		if not (kind and best_s and best_e) then
			table.insert(spans, mk_span(text:sub(pos)))
			break
		end
		if best_s > pos then
			table.insert(spans, mk_span(text:sub(pos, best_s - 1)))
		end
		if kind == "code2" and c2_body then
			table.insert(spans, mk_span(trim(c2_body), "code"))
		elseif kind == "code1" and c1_body then
			table.insert(spans, mk_span(c1_body, "code"))
		elseif kind == "bold" and b_body then
			table.insert(spans, mk_span(b_body, "strong"))
		elseif kind == "link" and l_label and l_url then
			table.insert(spans, mk_link(l_label, l_url))
		end
		pos = best_e + 1
	end
	if #spans == 0 then
		return { mk_span(text) }
	end
	return spans
end

local function analyze_card(text: string, done: boolean, body: { string }): CardMeta
	local scannable = strip_inline_code_and_urls(text)
	local tags: { string } = {}
	local seen_tags: { [string]: boolean } = {}
	for tag in (" " .. scannable):gmatch("[%s%(%[]#([A-Za-z][A-Za-z0-9_%-]*)") do
		local key = tag:lower()
		if not seen_tags[key] then
			seen_tags[key] = true
			table.insert(tags, tag)
		end
	end

	local padded = " " .. scannable
	local due: string? = nil
	for full, date_str in padded:gmatch("%s([Dd][Uu][Ee]:(%d%d%d%d%-%d%d%-%d%d)[%w%-]*)") do
		if #full == 14 and valid_iso_date(date_str) then
			due = date_str
			break
		end
	end
	if due == nil then
		for date_str in padded:gmatch("%s@[Dd][Uu][Ee]%((%d%d%d%d%-%d%d%-%d%d)%)") do
			if valid_iso_date(date_str) then
				due = date_str
				break
			end
		end
	end

	local due_y: number? = nil
	local due_m: number? = nil
	local due_d: number? = nil
	local due_time: number? = nil
	if due ~= nil then
		local y_s, m_s, d_s = due:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
		due_y = tonumber(y_s)
		due_m = tonumber(m_s)
		due_d = tonumber(d_s)
		if due_y and due_m and due_d then
			local ok_due, t_due = pcall(os.time, { year = due_y, month = due_m, day = due_d, hour = 12 })
			if ok_due and type(t_due) == "number" then
				due_time = t_due
			end
		end
	end

	local display = strip_meta_from_display(text)
	local spans: { Span }? = nil
	local has_rich_spans = false
	if display == "" then
		spans = { mk_span("(empty)", "muted") }
		has_rich_spans = true
	else
		local parsed_spans = parse_inline_spans(display)
		if #parsed_spans > 1 or (#parsed_spans == 1 and (parsed_spans[1].s ~= nil or parsed_spans[1].href ~= nil)) then
			spans = parsed_spans
			has_rich_spans = true
		end
	end

	local subtasks: { Subtask } = {}
	local sub_done = 0
	local note_lines: { string } = {}
	local in_fence_char: string? = nil
	local in_fence_len = 0
	for i, line in ipairs(body) do
		if in_fence_char then
			table.insert(note_lines, line)
			if closes_fence(line, in_fence_char, in_fence_len) then
				in_fence_char = nil
				in_fence_len = 0
			end
		else
			local fc, fl = fence_mark(line)
			if fc and fl then
				in_fence_char = fc
				in_fence_len = fl
				table.insert(note_lines, line)
			else
				local check, sub_rest = line:match("^%s+[%-%*%+]%s+%[([ xX])%](.*)$")
				if check and (sub_rest == "" or sub_rest:sub(1, 1):match("%s") ~= nil) then
					local is_done = check ~= " "
					if is_done then
						sub_done += 1
					end
					table.insert(subtasks, {
						line_index = i,
						text = trim(sub_rest),
						done = is_done,
					})
				elseif not is_blank(line) or #note_lines > 0 then
					table.insert(note_lines, line)
				end
			end
		end
	end

	local notes_md = dedent_notes(note_lines)
	if notes_md == "" then
		note_lines = {}
	end

	local search_blob = if #body > 0
		then (text .. "\n" .. table.concat(body, "\n")):lower()
		else text:lower()

	return {
		display = display,
		spans = spans,
		has_rich_spans = has_rich_spans,
		tags = tags,
		tag_set = seen_tags,
		search_blob = search_blob,
		due = due,
		due_y = due_y,
		due_m = due_m,
		due_d = due_d,
		due_time = due_time,
		due_tone = due_tone_for(due, done, get_day_context()),
		cached_due_day = nil,
		cached_due_done = nil,
		cached_due_label = nil,
		subtasks = subtasks,
		sub_done = sub_done,
		sub_total = #subtasks,
		note_lines = note_lines,
		notes_md = notes_md,
	}
end

local function refresh_card_meta(card: Card)
	card.meta = analyze_card(card.text, card.done, card.body)
	card._ver += 1
end

local function make_card(text: string, done: boolean, bullet: string?, raw: string?, body: { string }?): Card
	local card_body = body or {}
	return {
		id = new_card_id(),
		text = text,
		done = done,
		bullet = bullet or "-",
		raw = raw,
		body = card_body,
		home = nil,
		meta = analyze_card(text, done, card_body),
		_ver = 1,
		_ck_ver = 0,
		_ck_lane = 0,
		_ck_sel = false,
		_ck_insp = false,
		_ck_motion = false,
		_ck_lsig = "",
		_ck_day = "",
		_ck_node = nil,
	}
end

local function parse(text: string): Doc
	local newline = if text:find("\r\n", 1, true) then "\r\n" else "\n"
	local normalized = text:gsub("\r\n", "\n")
	local doc: Doc = {
		lanes = {},
		preamble = {},
		newline = newline,
		final_newline = normalized == "" or normalized:sub(-1) == "\n",
	}
	local lane: Lane? = nil
	local card_index = 0
	local fence_char: string? = nil
	local fence_len = 0
	local fence_in_card = false
	local pending_blanks: { string } = {}

	local function add_gap(line: string)
		if lane then
			local bucket = lane.gaps[card_index]
			if bucket == nil then
				bucket = {}
				lane.gaps[card_index] = bucket
			end
			table.insert(bucket, line)
		else
			table.insert(doc.preamble, line)
		end
	end

	local function flush_blanks_to_gap()
		if #pending_blanks == 0 then
			return
		end
		for _, blank in ipairs(pending_blanks) do
			add_gap(blank)
		end
		pending_blanks = {}
	end

	local function flush_blanks_to_card(card: Card)
		if #pending_blanks == 0 then
			return
		end
		for _, blank in ipairs(pending_blanks) do
			table.insert(card.body, blank)
		end
		pending_blanks = {}
	end

	for _, line in ipairs(split_lines(normalized)) do
		if fence_char then
			if fence_in_card and lane and card_index > 0 then
				table.insert(lane.cards[card_index].body, line)
			else
				add_gap(line)
			end
			if closes_fence(line, fence_char, fence_len) then
				fence_char = nil
				fence_len = 0
				fence_in_card = false
			end
		else
			local fc, fl = fence_mark(line)
			if fc and fl then
				if lane and card_index > 0 and is_indented(line) then
					local current_card = lane.cards[card_index]
					flush_blanks_to_card(current_card)
					table.insert(current_card.body, line)
					fence_in_card = true
				else
					flush_blanks_to_gap()
					add_gap(line)
					fence_in_card = false
				end
				fence_char = fc
				fence_len = fl
			else
				local title = line:match("^##%s+(.-)%s*$")
				if title then
					flush_blanks_to_gap()
					lane = {
						id = new_lane_id(),
						slug = lane_slug(title),
						title = title,
						done = title:lower() == "done",
						cards = {},
						gaps = { [0] = {} },
						heading_raw = line,
					}
					table.insert(doc.lanes, lane)
					card_index = 0
				elseif lane then
					local bullet, checked, body_text = parse_task_line(line)
					if bullet and checked ~= nil and body_text ~= nil then
						flush_blanks_to_gap()
						table.insert(lane.cards, make_card(body_text, checked, bullet, line, {}))
						card_index = #lane.cards
						lane.gaps[card_index] = {}
					elseif not is_indented(line) and trim(line) == DONE_MARKER then
						flush_blanks_to_gap()
						lane.done = true
					elseif card_index > 0 and is_blank(line) then
						table.insert(pending_blanks, line)
					elseif card_index > 0 and is_indented(line) then
						local current_card = lane.cards[card_index]
						flush_blanks_to_card(current_card)
						table.insert(current_card.body, line)
					else
						flush_blanks_to_gap()
						add_gap(line)
					end
				else
					add_gap(line)
				end
			end
		end
	end
	flush_blanks_to_gap()

	for _, parsed_lane in ipairs(doc.lanes) do
		for _, card in ipairs(parsed_lane.cards) do
			if #card.body > 0 then
				refresh_card_meta(card)
			end
		end
	end
	return doc
end

local function card_body_sig(card: Card): string
	return table.concat(card.body, "\n")
end

local function reconcile_ids(prev_lanes: { Lane }, next_lanes: { Lane })
	local prev_lane_by_key: { [string]: number } = {}
	local prev_lane_occ: { [string]: number } = {}
	local used_lane_ids: { [number]: boolean } = {}

	local prev_cards_exact: { [string]: { number } } = {}
	local prev_cards_global: { [string]: { number } } = {}
	local prev_cards_text: { [string]: { number } } = {}
	local prev_home_by_id: { [number]: number } = {}

	local function push_id(map: { [string]: { number } }, key: string, id: number)
		local list = map[key]
		if list == nil then
			list = {}
			map[key] = list
		end
		table.insert(list, id)
	end

	for _, lane in ipairs(prev_lanes) do
		local occ = (prev_lane_occ[lane.slug] or 0) + 1
		prev_lane_occ[lane.slug] = occ
		prev_lane_by_key[lane.slug .. "\0" .. tostring(occ)] = lane.id
		for _, card in ipairs(lane.cards) do
			local body_sig = card_body_sig(card)
			push_id(prev_cards_exact, tostring(lane.id) .. "\0" .. card.text .. "\0" .. body_sig, card.id)
			push_id(prev_cards_global, card.text .. "\0" .. body_sig, card.id)
			push_id(prev_cards_text, tostring(lane.id) .. "\0" .. card.text, card.id)
			if card.home then
				prev_home_by_id[card.id] = card.home
			end
		end
	end

	local next_lane_occ: { [string]: number } = {}
	for _, lane in ipairs(next_lanes) do
		local occ = (next_lane_occ[lane.slug] or 0) + 1
		next_lane_occ[lane.slug] = occ
		local prev_id = prev_lane_by_key[lane.slug .. "\0" .. tostring(occ)]
		if prev_id and not used_lane_ids[prev_id] then
			lane.id = prev_id
			used_lane_ids[prev_id] = true
		else
			local id = new_lane_id()
			while used_lane_ids[id] do
				id = new_lane_id()
			end
			lane.id = id
			used_lane_ids[id] = true
		end
	end

	local used_card_ids: { [number]: boolean } = {}
	local function claim_id(map: { [string]: { number } }, key: string): number?
		local list = map[key]
		if list == nil then
			return nil
		end
		for _, id in ipairs(list) do
			if not used_card_ids[id] then
				used_card_ids[id] = true
				return id
			end
		end
		return nil
	end

	for _, lane in ipairs(next_lanes) do
		for _, card in ipairs(lane.cards) do
			local body_sig = card_body_sig(card)
			local matched = claim_id(prev_cards_exact, tostring(lane.id) .. "\0" .. card.text .. "\0" .. body_sig)
				or claim_id(prev_cards_global, card.text .. "\0" .. body_sig)
				or claim_id(prev_cards_text, tostring(lane.id) .. "\0" .. card.text)
			if matched then
				card.id = matched
				if prev_home_by_id[matched] then
					card.home = prev_home_by_id[matched]
				end
			else
				local id = new_card_id()
				while used_card_ids[id] do
					id = new_card_id()
				end
				card.id = id
				used_card_ids[id] = true
			end
		end
	end
end

local function format_card_line(card: Card): string
	local check_str = if card.done then "[x]" else "[ ]"
	if card.raw and card.raw ~= "" then
		return (card.raw:gsub("%[([ xX])%]", check_str, 1))
	end
	local bullet = if card.bullet ~= "" then card.bullet else "-"
	if card.text == "" then
		return bullet .. " " .. check_str
	end
	return bullet .. " " .. check_str .. " " .. card.text
end

local function serialize(state: State): string
	local out: { string } = {}
	local function emit(line: string)
		table.insert(out, line)
	end
	for _, line in ipairs(state.preamble) do
		emit(line)
	end
	for index, lane in ipairs(state.lanes) do
		emit(lane.heading_raw or ("## " .. (if lane.title == "" then "Untitled" else lane.title)))
		if lane.done and lane.title:lower() ~= "done" then
			emit(DONE_MARKER)
		end
		local function emit_gaps(anchor: number)
			for _, line in ipairs(lane.gaps[anchor] or {}) do
				if trim(line) ~= DONE_MARKER then
					emit(line)
				end
			end
		end
		emit_gaps(0)
		for card_index, card in ipairs(lane.cards) do
			emit(format_card_line(card))
			for _, body_line in ipairs(card.body) do
				emit(body_line)
			end
			emit_gaps(card_index)
		end
		if index < #state.lanes then
			if out[#out] ~= "" then
				emit("")
			end
		end
	end
	if #out == 0 then
		return ""
	end
	local text = table.concat(out, state.newline)
	if state.final_newline then
		text = text .. state.newline
	end
	return text
end

local function read_board(path: string): (Doc?, string?, string?, boolean)
	if not is_absolute_path(path) then
		return nil, nil, "Board path must be absolute.", false
	end
	if not tern.fs.exists(path) then
		return { lanes = {}, preamble = {}, newline = "\n", final_newline = true }, nil, nil, true
	end
	local ok, text = pcall(tern.fs.read, path, MAX_BOARD_BYTES)
	if not ok then
		return nil, nil, tostring(text), false
	end
	return parse(text), text, nil, false
end

local function find_card_by_id(state: State, card_id: number): (number?, number?, Lane?, Card?)
	for lane_index, lane in ipairs(state.lanes) do
		for card_index, card in ipairs(lane.cards) do
			if card.id == card_id then
				return lane_index, card_index, lane, card
			end
		end
	end
	return nil, nil, nil, nil
end

local function find_lane_by_id(state: State, lane_id: number): (number?, Lane?)
	for lane_index, lane in ipairs(state.lanes) do
		if lane.id == lane_id then
			return lane_index, lane
		end
	end
	return nil, nil
end

local function counts(lanes: { Lane }, day_ctx: DayContext?): (number, number, number, number)
	local ctx = day_ctx or get_day_context()
	local open, done, overdue, due_today = 0, 0, 0, 0
	for _, lane in ipairs(lanes) do
		for _, card in ipairs(lane.cards) do
			if card.done then
				done += 1
			else
				open += 1
				local tone = due_tone_for(card.meta.due, false, ctx)
				if tone == "error" then
					overdue += 1
				elseif tone == "warning" then
					due_today += 1
				end
			end
		end
	end
	return open, done, overdue, due_today
end

local function next_summary_seq(): number
	local now_ms = math.floor(tern.now())
	last_summary_seq = if now_ms > last_summary_seq then now_ms else (last_summary_seq + 1)
	return last_summary_seq
end

local function publish_summary(state: State)
	local day_ctx = get_day_context()
	local open, done, overdue, due_today = counts(state.lanes, day_ctx)
	local lanes_info: { any } = {}
	local top: { { rank: number, card: Card, lane: string, due_tone: string? } } = {}
	local TOP_LIMIT = 8
	local order = 0
	for _, lane in ipairs(state.lanes) do
		lanes_info[#lanes_info + 1] = {
			title = lane.title,
			done = lane.done,
			count = #lane.cards,
		}
		for _, card in ipairs(lane.cards) do
			if not card.done then
				order += 1
				local tone = due_tone_for(card.meta.due, false, day_ctx)
				local rank = order
				if tone == "error" then
					rank -= 100000
				elseif tone == "warning" then
					rank -= 50000
				elseif card.meta.due ~= nil then
					rank -= 10000
				end
				local n = #top
				if n < TOP_LIMIT or rank < top[n].rank then
					local pos = n + 1
					while pos > 1 and rank < top[pos - 1].rank do
						pos -= 1
					end
					table.insert(top, pos, {
						rank = rank,
						card = card,
						lane = lane.title,
						due_tone = tone,
					})
					if #top > TOP_LIMIT then
						top[TOP_LIMIT + 1] = nil
					end
				end
			end
		end
	end
	local top_cards: { any } = {}
	for i = 1, #top do
		local entry = top[i]
		local c = entry.card
		top_cards[i] = {
			id = c.id,
			lane = entry.lane,
			text = c.meta.display,
			raw_text = c.text,
			due = c.meta.due,
			due_tone = entry.due_tone,
			tags = tern.json.array(c.meta.tags),
		}
	end
	local ok_time, now = pcall(os.time)
	pcall(tern.kv.set, "board_summary", {
		pane = state.pane,
		seq = next_summary_seq(),
		path = state.path,
		name = basename(state.path),
		dir = dirname(state.path),
		open = open,
		done = done,
		overdue = overdue,
		due_today = due_today,
		updated_at = if ok_time then now else 0,
		lanes = tern.json.array(lanes_info),
		top_cards = tern.json.array(top_cards),
	})
end

local function inspected_card_id(state: State): number?
	local modal = state.modal
	if modal.kind == "inspector" then
		return modal.card_id
	end
	return nil
end

local function close_modal(state: State, cx: BlockCx?)
	state.modal = { kind = "none" }
	if state.focus == "subtask" then
		state.focus = nil
		if cx then
			cx:frame({ { "focus", tern.json.null } })
		end
	end
end

local function open_inspector(state: State, card_id: number)
	local modal = state.modal
	if modal.kind == "inspector" and modal.card_id == card_id then
		return
	end
	state.modal = {
		kind = "inspector",
		card_id = card_id,
		subtask_draft = "",
		subtask_cursor = 0,
		subtask_undo = {},
	}
end

local function reconcile_modal(state: State, cx: BlockCx?)
	local modal = state.modal
	if modal.kind == "inspector" then
		if not find_card_by_id(state, modal.card_id) then
			close_modal(state, cx)
		end
	elseif modal.kind == "confirm_delete_lane" then
		if not find_lane_by_id(state, modal.lane_id) then
			close_modal(state, cx)
		end
	elseif modal.kind == "diff" then
		if not state.conflict then
			close_modal(state, cx)
		end
	end
end

local function clear_conflict(state: State, cx: BlockCx?)
	local was = state.conflict
	state.conflict = false
	state.conflict_disk_text = nil
	if state.modal.kind == "diff" then
		close_modal(state, cx)
	end
	if was and cx then
		pcall(function()
			cx:status(nil)
		end)
	end
end

local function set_conflict(state: State, cx: BlockCx?, disk_text: string?, message: string)
	state.conflict = true
	state.conflict_disk_text = disk_text
	state.error = message
	if cx then
		pcall(function()
			cx:status("blocked", { kind = "question", msg = "Board changed on disk" })
		end)
	end
end

local function apply_doc(state: State, doc: Doc, text: string, preserve_ids: boolean)
	local prev_sel_id: number? = nil
	if preserve_ids and state.selected then
		local prev_lane = state.lanes[state.selected.lane]
		local prev_card = prev_lane and prev_lane.cards[state.selected.card]
		if prev_card then
			prev_sel_id = prev_card.id
		end
	end
	if preserve_ids then
		reconcile_ids(state.lanes, doc.lanes)
	end
	state.lanes = doc.lanes
	state.preamble = doc.preamble
	state.newline = doc.newline
	state.final_newline = doc.final_newline
	state.file_missing = false
	state.disk_text = text
	state.disk_hash = tern.sha256(text)
	state.clean_text = serialize(state)
	if preserve_ids then
		if prev_sel_id then
			local l, c = find_card_by_id(state, prev_sel_id)
			state.selected = if l and c then { lane = l, card = c } else nil
		end
		reconcile_modal(state, nil)
	end
end

local function write_board(state: State, cx: BlockCx?, force: boolean?): boolean
	if not is_absolute_path(state.path) then
		state.error = "Board path must be absolute."
		return false
	end
	local text = serialize(state)
	if state.file_missing then
		if not force and tern.fs.exists(state.path) then
			local ok_disk, current_disk = pcall(tern.fs.read, state.path, MAX_BOARD_BYTES)
			set_conflict(
				state,
				cx,
				if ok_disk and type(current_disk) == "string" then current_disk else nil,
				"The file was created on disk. Reload from disk, inspect the diff, or overwrite."
			)
			return false
		end
	else
		local ok, current = pcall(tern.fs.read, state.path, MAX_BOARD_BYTES)
		if not ok then
			if state.disk_text ~= nil and not force then
				set_conflict(state, cx, nil, "The board file is missing or unreadable. Reload from disk, or overwrite it.")
				return false
			end
		elseif state.disk_text ~= nil and current ~= state.disk_text and not force then
			set_conflict(state, cx, current, "The file changed on disk. Reload from disk, inspect the diff, or overwrite.")
			return false
		end
		if ok and current == text then
			state.disk_text = current
			state.disk_hash = tern.sha256(current)
			state.clean_text = text
			state.file_missing = false
			clear_conflict(state, cx)
			state.error = nil
			publish_summary(state)
			return true
		end
	end
	local wrote, message = pcall(tern.fs.write, state.path, text)
	if not wrote then
		state.error = tostring(message)
		return false
	end
	state.disk_text = text
	state.disk_hash = tern.sha256(text)
	state.clean_text = text
	state.file_missing = false
	clear_conflict(state, cx)
	state.error = nil
	publish_summary(state)
	return true
end

local function unified_diff(old_text: string, new_text: string, filename: string): string
	local a = split_lines((old_text:gsub("\r\n", "\n")))
	local b = split_lines((new_text:gsub("\r\n", "\n")))
	local m, n = #a, #b
	local ops: { { kind: string, line: string, ai: number, bi: number } } = {}

	if m * n <= MAX_LCS_MATRIX_CELLS then
		local dp: { { number } } = {}
		for i = m + 1, 1, -1 do
			dp[i] = {}
			for j = n + 1, 1, -1 do
				if i > m or j > n then
					dp[i][j] = 0
				elseif a[i] == b[j] then
					dp[i][j] = dp[i + 1][j + 1] + 1
				else
					local down = dp[i + 1][j]
					local right = dp[i][j + 1]
					dp[i][j] = if down >= right then down else right
				end
			end
		end
		local i, j = 1, 1
		while i <= m and j <= n do
			if a[i] == b[j] then
				table.insert(ops, { kind = " ", line = a[i], ai = i, bi = j })
				i += 1
				j += 1
			elseif dp[i + 1][j] >= dp[i][j + 1] then
				table.insert(ops, { kind = "-", line = a[i], ai = i, bi = j })
				i += 1
			else
				table.insert(ops, { kind = "+", line = b[j], ai = i, bi = j })
				j += 1
			end
		end
		while i <= m do
			table.insert(ops, { kind = "-", line = a[i], ai = i, bi = j })
			i += 1
		end
		while j <= n do
			table.insert(ops, { kind = "+", line = b[j], ai = i, bi = j })
			j += 1
		end
	else
		for i = 1, m do
			table.insert(ops, { kind = "-", line = a[i], ai = i, bi = 1 })
		end
		for j = 1, n do
			table.insert(ops, { kind = "+", line = b[j], ai = m + 1, bi = j })
		end
	end

	local out: { string } = {
		"--- disk/" .. filename,
		"+++ local/" .. filename,
	}
	local ctx = 3
	local idx = 1
	local total = #ops
	while idx <= total do
		while idx <= total and ops[idx].kind == " " do
			idx += 1
		end
		if idx > total then
			break
		end
		local hunk_start = math.max(1, idx - ctx)
		local hunk_end = idx
		local last_change = idx
		while hunk_end <= total do
			if ops[hunk_end].kind ~= " " then
				last_change = hunk_end
			elseif hunk_end - last_change > ctx * 2 then
				break
			end
			hunk_end += 1
		end
		hunk_end = math.min(total, last_change + ctx)
		local a_start = ops[hunk_start].ai
		local b_start = ops[hunk_start].bi
		local a_count, b_count = 0, 0
		local hunk_lines: { string } = {}
		for k = hunk_start, hunk_end do
			local op = ops[k]
			if op.kind == " " then
				a_count += 1
				b_count += 1
			elseif op.kind == "-" then
				a_count += 1
			else
				b_count += 1
			end
			table.insert(hunk_lines, op.kind .. op.line)
		end
		table.insert(out, string.format("@@ -%d,%d +%d,%d @@", a_start, a_count, b_start, b_count))
		for _, l in ipairs(hunk_lines) do
			table.insert(out, l)
		end
		idx = hunk_end + 1
	end
	if #out == 2 then
		return "--- disk/" .. filename .. "\n+++ local/" .. filename .. "\n@@ -0,0 +0,0 @@\n (no differences)"
	end
	return table.concat(out, "\n")
end

local function parse_filter(raw: string): FilterQuery
	local query = trim(raw):lower()
	if query == "" then
		return { empty = true, tags = {}, terms = {} }
	end
	local tags: { string } = {}
	local terms: { string } = {}
	for token in query:gmatch("%S+") do
		if token:sub(1, 1) == "#" and #token > 1 then
			tags[#tags + 1] = token:sub(2)
		else
			terms[#terms + 1] = token
		end
	end
	return {
		empty = false,
		tags = tags,
		terms = terms,
	}
end

local function card_matches_query(hide_done: boolean, query: FilterQuery, card: Card): boolean
	if hide_done and card.done then
		return false
	end
	if query.empty then
		return true
	end
	local tag_set = card.meta.tag_set
	for _, target_tag in ipairs(query.tags) do
		if not tag_set[target_tag] then
			return false
		end
	end
	local blob = card.meta.search_blob
	for _, term in ipairs(query.terms) do
		if blob:find(term, 1, true) == nil then
			return false
		end
	end
	return true
end

local function visible_cards(state: State, lane: Lane): { number }
	local query = parse_filter(state.filter)
	local list: { number } = {}
	for i, card in ipairs(lane.cards) do
		if card_matches_query(state.hide_done, query, card) then
			list[#list + 1] = i
		end
	end
	return list
end

local function compute_visibility(state: State): ({ [number]: { number } }, boolean, number, number)
	local query = parse_filter(state.filter)
	local has_filter = not query.empty
	local visible_by_lane: { [number]: { number } } = {}
	local total_cards = 0
	local total_visible_cards = 0
	for lane_index, lane in ipairs(state.lanes) do
		total_cards += #lane.cards
		local vis: { number } = {}
		for card_index, card in ipairs(lane.cards) do
			if card_matches_query(state.hide_done, query, card) then
				vis[#vis + 1] = card_index
			end
		end
		visible_by_lane[lane_index] = vis
		total_visible_cards += #vis
	end
	return visible_by_lane, has_filter, total_cards, total_visible_cards
end

local function lane_is_visible_with(state: State, lane_index: number, has_filter: boolean, vis_cards: { number }): boolean
	if not has_filter then
		return true
	end
	if state.editing and state.editing.lane == lane_index then
		return true
	end
	return #vis_cards > 0
end

local function estimated_with(lane: Lane, vis_cards: { number }, state: State): number
	if state.folded[tostring(lane.id)] == true then
		return 4.5
	end
	local height = 4.5 + 2.75 + 1
	for _, card_index in ipairs(vis_cards) do
		local card = lane.cards[card_index]
		local chars = utf8.len(card.meta.display) or #card.meta.display
		local lines = math.max(1, math.ceil(chars / 32))
		local meta_row = if (#card.meta.tags > 0 or card.meta.due ~= nil or card.meta.sub_total > 0 or #card.meta.note_lines > 0)
			then 1.7
			else 0
		height += 4.25 + (lines - 1) * 2.3 + meta_row + 0.5
	end
	return height
end

local function packed_columns(
	state: State,
	lanes: { Lane },
	lane_index_by_id: { [number]: number },
	visible_by_lane: { [number]: { number } },
	cols: number
): { { Lane } }
	local count = math.max(1, math.min(#lanes, math.floor(math.max(LANE_CELLS, cols) / LANE_CELLS)))
	if count <= 1 or #lanes == 0 then
		return { lanes }
	end
	local prefix: { number } = { 0 }
	for index, lane in ipairs(lanes) do
		local lane_index = lane_index_by_id[lane.id]
		local vis_cards = if lane_index then visible_by_lane[lane_index] else {}
		prefix[index + 1] = prefix[index] + estimated_with(lane, vis_cards, state)
	end
	local dp: { { number } } = {}
	local cut: { { number } } = {}
	for column = 1, count do
		dp[column] = {}
		cut[column] = {}
	end
	for index = 1, #lanes do
		dp[1][index] = prefix[index + 1]
	end
	for column = 2, count do
		for index = 1, #lanes do
			dp[column][index] = math.huge
			for split = column - 1, index - 1 do
				local cost = math.max(dp[column - 1][split], prefix[index + 1] - prefix[split + 1])
				if cost < dp[column][index] then
					dp[column][index] = cost
					cut[column][index] = split
				end
			end
		end
	end
	local groups: { { Lane } } = {}
	local index = #lanes
	for column = count, 2, -1 do
		local split = cut[column][index]
		local group: { Lane } = {}
		for lane_index = split + 1, index do
			table.insert(group, lanes[lane_index])
		end
		table.insert(groups, 1, group)
		index = split
	end
	local first: { Lane } = {}
	for lane_index = 1, index do
		table.insert(first, lanes[lane_index])
	end
	table.insert(groups, 1, first)
	return groups
end

local function packed_visible_columns(
	state: State,
	visible_by_lane: { [number]: { number } },
	has_filter: boolean
): ({ { Lane } }, { [number]: number })
	local vis: { Lane } = {}
	local lane_index_by_id: { [number]: number } = {}
	for lane_index, lane in ipairs(state.lanes) do
		lane_index_by_id[lane.id] = lane_index
		if lane_is_visible_with(state, lane_index, has_filter, visible_by_lane[lane_index]) then
			vis[#vis + 1] = lane
		end
	end
	if #vis == 0 then
		return {}, lane_index_by_id
	end
	return packed_columns(state, vis, lane_index_by_id, visible_by_lane, state.cols), lane_index_by_id
end

local function done_lane(state: State): number
	for index, lane in ipairs(state.lanes) do
		if lane.done then
			return index
		end
	end
	for index, lane in ipairs(state.lanes) do
		if lane.title:lower() == "done" then
			lane.done = true
			return index
		end
	end
	table.insert(state.lanes, {
		id = new_lane_id(),
		slug = "done",
		title = "Done",
		done = true,
		cards = {},
		gaps = { [0] = {} },
		heading_raw = nil,
	})
	return #state.lanes
end

local function push_undo(state: State, text: string)
	table.insert(state.undo, text)
	if #state.undo > MAX_UNDO then
		table.remove(state.undo, 1)
	end
	state.redo = {}
end

local function remember(state: State)
	local snapshot = if state.clean_text ~= "" and not state.conflict and state.error == nil
		then state.clean_text
		else serialize(state)
	push_undo(state, snapshot)
end

local function restore_text(state: State, text: string)
	local doc = parse(text)
	reconcile_ids(state.lanes, doc.lanes)
	local prev_sel_id: number? = nil
	if state.selected then
		local prev_lane = state.lanes[state.selected.lane]
		local prev_card = prev_lane and prev_lane.cards[state.selected.card]
		if prev_card then
			prev_sel_id = prev_card.id
		end
	end
	state.lanes = doc.lanes
	state.preamble = doc.preamble
	state.newline = doc.newline
	state.final_newline = doc.final_newline
	state.editing = nil
	if state.modal.kind == "confirm_delete_lane" then
		state.modal = { kind = "none" }
	end
	if prev_sel_id then
		local l, c = find_card_by_id(state, prev_sel_id)
		state.selected = if l and c then { lane = l, card = c } else nil
	else
		state.selected = nil
	end
	reconcile_modal(state, nil)
end

local function undo(state: State, cx: BlockCx?)
	if #state.undo == 0 then
		return
	end
	local clear_focus = state.focus == "editor"
	table.insert(state.redo, serialize(state))
	local text = table.remove(state.undo) or ""
	restore_text(state, text)
	if clear_focus then
		state.focus = nil
		if cx then
			cx:frame({ { "focus", tern.json.null } })
		end
	end
	write_board(state, cx)
end

local function redo(state: State, cx: BlockCx?)
	if #state.redo == 0 then
		return
	end
	local clear_focus = state.focus == "editor"
	table.insert(state.undo, serialize(state))
	local text = table.remove(state.redo) or ""
	restore_text(state, text)
	if clear_focus then
		state.focus = nil
		if cx then
			cx:frame({ { "focus", tern.json.null } })
		end
	end
	write_board(state, cx)
end

local function fold_trailing_gap(lane: Lane, index: number)
	local trailing = lane.gaps[index]
	if trailing == nil or #trailing == 0 then
		return
	end
	local previous = lane.gaps[index - 1] or {}
	for _, line in ipairs(trailing) do
		if not (line == "" and #previous > 0 and previous[#previous] == "") then
			table.insert(previous, line)
		end
	end
	lane.gaps[index - 1] = previous
end

local function take_card(lane: Lane, index: number): Card
	local card = lane.cards[index]
	local count = #lane.cards
	fold_trailing_gap(lane, index)
	table.remove(lane.cards, index)
	for k = index + 1, count do
		lane.gaps[k - 1] = lane.gaps[k]
	end
	lane.gaps[count] = nil
	return card
end

local function put_card(lane: Lane, at: number, card: Card)
	local count = #lane.cards
	at = math.max(1, math.min(count + 1, at))
	for k = count, at, -1 do
		lane.gaps[k + 1] = lane.gaps[k]
	end
	table.insert(lane.cards, at, card)
	lane.gaps[at] = {}
	lane.gaps[0] = lane.gaps[0] or {}
end

local function remove_card(lane: Lane, index: number)
	take_card(lane, index)
end

local function focus_later(cx: BlockCx?, id: string)
	if not cx then
		return
	end
	tern.timer(0, function()
		pcall(function()
			cx:frame({ { "focus", id } })
		end)
	end)
end

local function clear_editing(state: State, cx: BlockCx?)
	state.editing = nil
	if state.focus == "editor" then
		state.focus = nil
		if cx then
			cx:frame({ { "focus", tern.json.null } })
		end
	end
end

local editor_id: (State, string, number) -> string
local commit_editor: (State, BlockCx?) -> ()

local function selected_card(state: State): (Lane?, Card?, number?)
	local selected = state.selected
	if selected == nil then
		return nil, nil, nil
	end
	local lane = state.lanes[selected.lane]
	local card = lane and lane.cards[selected.card]
	return lane, card, selected.card
end

local function toggle_card(state: State, lane_index: number, card_index: number, checked: boolean, cx: BlockCx?): boolean
	local lane = state.lanes[lane_index]
	if lane == nil then
		return false
	end
	local card = lane.cards[card_index]
	if card == nil then
		return false
	end
	if checked == card.done and ((checked and lane.done) or (not checked and not lane.done)) then
		return true
	end
	remember(state)
	card = take_card(lane, card_index)
	card.done = checked
	refresh_card_meta(card)
	if checked then
		if not lane.done then
			card.home = lane.id
		end
		local target = done_lane(state)
		local destination = state.lanes[target]
		put_card(destination, #destination.cards + 1, card)
		state.selected = { lane = target, card = #destination.cards }
	else
		local target: number? = nil
		if card.home then
			for index, candidate in ipairs(state.lanes) do
				if candidate.id == card.home and not candidate.done then
					target = index
					break
				end
			end
		end
		if target == nil and not lane.done then
			target = lane_index
		end
		if target == nil then
			for index, candidate in ipairs(state.lanes) do
				if not candidate.done then
					target = index
					break
				end
			end
		end
		if target then
			local destination = state.lanes[target]
			put_card(destination, #destination.cards + 1, card)
			state.selected = { lane = target, card = #destination.cards }
		else
			local at = math.min(card_index, #lane.cards + 1)
			put_card(lane, at, card)
			state.selected = { lane = lane_index, card = at }
		end
		card.home = nil
	end
	return write_board(state, cx)
end

local function move_card_to_lane(
	state: State,
	source_index: number,
	card_index: number,
	target_index: number,
	at: number?,
	cx: BlockCx?
)
	local source = state.lanes[source_index]
	local target = state.lanes[target_index]
	local card = source and source.cards[card_index]
	if not (source and target and card) then
		return
	end
	if source == target then
		local dst = at or #target.cards
		if dst == card_index then
			return
		end
		remember(state)
		local moved = take_card(source, card_index)
		local insert_at = math.max(1, math.min(#source.cards + 1, dst))
		put_card(source, insert_at, moved)
		state.selected = { lane = source_index, card = insert_at }
		write_board(state, cx)
		return
	end
	remember(state)
	local moved = take_card(source, card_index)
	moved.done = target.done
	moved.home = if target.done and not source.done then source.id else nil
	refresh_card_meta(moved)
	local insert_at = math.max(1, math.min(#target.cards + 1, at or (#target.cards + 1)))
	put_card(target, insert_at, moved)
	state.selected = { lane = target_index, card = insert_at }
	clear_editing(state, cx)
	write_board(state, cx)
end

local function toggle_subtask(state: State, card_id: number, line_index: number, checked: boolean, cx: BlockCx?)
	local _, _, _, card = find_card_by_id(state, card_id)
	if card == nil then
		return
	end
	local line = card.body[line_index]
	if line == nil then
		return
	end
	local updated, count = line:gsub("%[([ xX])%]", if checked then "[x]" else "[ ]", 1)
	if count == 0 or updated == line then
		return
	end
	remember(state)
	card.body[line_index] = updated
	refresh_card_meta(card)
	write_board(state, cx)
end

local function add_subtask_from_draft(state: State, cx: BlockCx?): boolean
	local modal = state.modal
	if modal.kind ~= "inspector" then
		return false
	end
	local clean = trim(modal.subtask_draft)
	if clean == "" then
		return false
	end
	local _, _, _, card = find_card_by_id(state, modal.card_id)
	if card == nil then
		return false
	end
	local prefix = "  - [ ] "
	local insert_at = #card.body + 1
	if #card.meta.subtasks > 0 then
		local last_sub = card.meta.subtasks[#card.meta.subtasks]
		insert_at = last_sub.line_index + 1
		local existing_line = card.body[last_sub.line_index]
		if existing_line then
			local indent, bullet = existing_line:match("^(%s+)([%-%*%+])%s+%[[ xX]%]")
			if indent and bullet then
				prefix = indent .. bullet .. " [ ] "
			end
		end
	end
	remember(state)
	table.insert(card.body, insert_at, prefix .. clean)
	refresh_card_meta(card)
	modal.subtask_draft = ""
	modal.subtask_cursor = 0
	modal.subtask_undo = {}
	write_board(state, cx)
	return true
end

local function delete_card_at(state: State, li: number, ci: number, cx: BlockCx)
	local lane = state.lanes[li]
	local card = lane and lane.cards[ci]
	if not (lane and card) then
		return
	end
	local deleted_id = card.id
	local vis_before = visible_cards(state, lane)
	local vis_pos: number? = nil
	for idx, c_idx in ipairs(vis_before) do
		if c_idx == ci then
			vis_pos = idx
			break
		end
	end
	remember(state)
	remove_card(lane, ci)
	if vis_pos then
		local vis_after = visible_cards(state, lane)
		if #vis_after > 0 then
			local next_pos = math.min(vis_pos, #vis_after)
			state.selected = { lane = li, card = vis_after[next_pos] }
		else
			state.selected = nil
		end
	elseif state.selected and state.selected.lane == li then
		if state.selected.card == ci then
			local vis_after = visible_cards(state, lane)
			state.selected = if #vis_after > 0 then { lane = li, card = vis_after[1] } else nil
		elseif state.selected.card > ci then
			state.selected.card -= 1
		end
	end
	if inspected_card_id(state) == deleted_id then
		close_modal(state, cx)
	end
	clear_editing(state, cx)
	write_board(state, cx)
	cx:toast("info", "Card deleted", "Press " .. undo_hint() .. " to undo")
end

local function start_card_edit(state: State, cx: BlockCx, lane_index: number, card_index: number?, at: number?)
	local initial_lane = state.lanes[lane_index]
	local target_lane_id = initial_lane and initial_lane.id
	local target_card_id = if initial_lane and card_index and initial_lane.cards[card_index]
		then initial_lane.cards[card_index].id
		else nil
	if state.editing then
		commit_editor(state, cx)
	end
	if target_card_id then
		local resolved_lane, resolved_card = find_card_by_id(state, target_card_id)
		if not (resolved_lane and resolved_card) then
			return
		end
		lane_index, card_index = resolved_lane, resolved_card
	elseif target_lane_id then
		local resolved_lane = find_lane_by_id(state, target_lane_id)
		if not resolved_lane then
			return
		end
		lane_index = resolved_lane
	end
	local lane = state.lanes[lane_index]
	if lane == nil then
		return
	end
	local text = ""
	local cursor = 0
	if card_index then
		local card = lane.cards[card_index]
		if card then
			text = card.text
			cursor = utf16_len(text)
		end
	end
	state.editing = {
		kind = "card",
		lane = lane_index,
		card = card_index,
		at = at or (#lane.cards + 1),
		text = text,
		cursor = cursor,
		undo_stack = {},
	}
	state.focus = "editor"
	state.selected = if card_index then { lane = lane_index, card = card_index } else nil
	state.folded[tostring(lane.id)] = nil
	focus_later(cx, editor_id(state, "card", lane_index))
end

local function start_lane_edit(state: State, cx: BlockCx, lane_index: number, new_lane: boolean?, base_text: string?)
	local target_lane_id = state.lanes[lane_index] and state.lanes[lane_index].id
	if state.editing then
		commit_editor(state, cx)
	end
	if target_lane_id then
		local resolved = find_lane_by_id(state, target_lane_id)
		if not resolved then
			return
		end
		lane_index = resolved
	end
	local lane = state.lanes[lane_index]
	if lane == nil then
		return
	end
	local initial_text = if new_lane then "" else lane.title
	state.editing = {
		kind = "lane",
		lane = lane_index,
		text = initial_text,
		cursor = utf16_len(initial_text),
		undo_stack = {},
		new_lane = new_lane,
		base_text = base_text,
	}
	state.focus = "editor"
	state.folded[tostring(lane.id)] = nil
	focus_later(cx, editor_id(state, "lane", lane_index))
end

local function remove_placeholder_lane(state: State, index: number)
	if state.lanes[index] then
		table.remove(state.lanes, index)
		if state.selected then
			if state.selected.lane == index then
				state.selected = nil
			elseif state.selected.lane > index then
				state.selected.lane -= 1
			end
		end
	end
end

commit_editor = function(state: State, cx: BlockCx?)
	local editing = state.editing
	if editing == nil then
		return
	end
	local text = trim(editing.text)
	if editing.kind == "card" then
		if text == "" then
			state.editing = nil
			if state.focus == "editor" then
				state.focus = nil
			end
			return
		end
		local lane = state.lanes[editing.lane]
		if lane == nil then
			state.editing = nil
			if state.focus == "editor" then
				state.focus = nil
			end
			return
		end
		if editing.card then
			local card = lane.cards[editing.card]
			if card and card.text ~= text then
				remember(state)
				card.text = text
				card.raw = nil
				refresh_card_meta(card)
			else
				state.editing = nil
				if state.focus == "editor" then
					state.focus = nil
				end
				return
			end
		else
			remember(state)
			local at = math.max(1, math.min(#lane.cards + 1, editing.at or (#lane.cards + 1)))
			local created = make_card(text, lane.done, "-", nil, {})
			put_card(lane, at, created)
			state.selected = { lane = editing.lane, card = at }
		end
	else
		local lane = state.lanes[editing.lane]
		if lane then
			if editing.new_lane and text == "" then
				remove_placeholder_lane(state, editing.lane)
				state.editing = nil
				if state.focus == "editor" then
					state.focus = nil
				end
				return
			end
			if text == "" then
				state.editing = nil
				if state.focus == "editor" then
					state.focus = nil
				end
				return
			end
			if editing.new_lane then
				push_undo(state, editing.base_text or serialize(state))
			elseif lane.title ~= text then
				remember(state)
			else
				state.editing = nil
				if state.focus == "editor" then
					state.focus = nil
				end
				return
			end
			local was_done = lane.done
			lane.title = text
			lane.slug = lane_slug(text)
			lane.done = was_done or text:lower() == "done"
			lane.heading_raw = nil
		end
	end
	state.editing = nil
	if state.focus == "editor" then
		state.focus = nil
	end
	write_board(state, cx)
end

local function cancel_editor(state: State, cx: BlockCx?)
	local editing = state.editing
	if editing and editing.kind == "lane" and editing.new_lane then
		remove_placeholder_lane(state, editing.lane)
	end
	state.editing = nil
	if state.focus == "editor" then
		state.focus = nil
	end
	if cx then
		cx:frame({ { "focus", tern.json.null } })
	end
end

local function insert_lane(state: State, cx: BlockCx, after: number?)
	local after_lane_id = if after and state.lanes[after] then state.lanes[after].id else nil
	if state.editing then
		commit_editor(state, cx)
	end
	if after_lane_id then
		after = find_lane_by_id(state, after_lane_id)
	end
	local base_text = serialize(state)
	local at = if after then math.min(#state.lanes + 1, after + 1) else #state.lanes + 1
	local lane: Lane = {
		id = new_lane_id(),
		slug = "new-lane",
		title = "New lane",
		done = false,
		cards = {},
		gaps = { [0] = {} },
		heading_raw = nil,
	}
	table.insert(state.lanes, at, lane)
	state.selected = nil
	start_lane_edit(state, cx, at, true, base_text)
end

local function send_card_to_agent(state: State, cx: BlockCx, card_id: number)
	local _, _, lane, card = find_card_by_id(state, card_id)
	if not (lane and card) then
		return
	end
	local body_preview = utf8_truncate(table.concat(card.body, "\n"), 1200)
	local url = "tern-flowboard://agent?cwd="
		.. url_encode(dirname(state.path))
		.. "&path="
		.. url_encode(state.path)
		.. "&lane="
		.. url_encode(lane.title)
		.. "&title="
		.. url_encode(card.text)
		.. "&body="
		.. url_encode(body_preview)
	cx:open(url)
end

local function card_menu(state: State, lane_index: number, card: Card): { any }
	local items: { any } = {
		{ id = "inspect_card=" .. card.id, label = "Inspect card", icon = "eye", keys = { "i" } },
		{ id = "edit_card:" .. card.id, label = "Edit card", icon = "pencil", keys = { "enter" } },
		{ id = "new_card_after:" .. card.id, label = "New card below", icon = "plus", keys = { "o" } },
		{ id = "send_to_agent=" .. card.id, label = "Send to Agent", icon = "sparkle" },
	}
	local moves: { any } = {}
	for index, lane in ipairs(state.lanes) do
		if index ~= lane_index then
			moves[#moves + 1] = {
				id = "move_card:" .. card.id .. ":" .. lane.id,
				label = "Move to " .. lane.title,
				icon = if lane.done then "check" else "arrow-right",
			}
		end
	end
	if #moves > 0 then
		items[#items + 1] = "-"
		for _, move in moves do
			items[#items + 1] = move
		end
	end
	items[#items + 1] = "-"
	items[#items + 1] = { id = "delete_card:" .. card.id, label = "Delete card", icon = "trash", danger = true }
	return items
end

local function card_meta_row(card: Card, day_ctx: DayContext): Node?
	local meta = card.meta
	local pills: { Node } = {}
	if meta.sub_total > 0 then
		local sub_class = "fb-pill fb-sub" .. (if meta.sub_done == meta.sub_total then " fb-sub-done" else "")
		pills[#pills + 1] = mk_el("span", {
			key = "sub",
			class = sub_class,
			text = tostring(meta.sub_done) .. "/" .. tostring(meta.sub_total),
			title = "Subtasks (" .. tostring(meta.sub_done) .. " of " .. tostring(meta.sub_total) .. " done)",
			actions = { click = "inspect_card=" .. card.id },
		})
	end
	if meta.due then
		local tone = due_tone_for(meta.due, card.done, day_ctx)
		local tone_cls = if tone == "error"
			then " fb-due-error"
			elseif tone == "warning" then " fb-due-warning"
			else " fb-due-muted"
		pills[#pills + 1] = mk_el("span", {
			key = "due",
			class = "fb-pill fb-due" .. tone_cls,
			text = format_due_label_cached(meta, card.done, tone, day_ctx),
			title = "Due " .. meta.due,
			actions = { click = "inspect_card=" .. card.id },
		})
	end
	if #meta.note_lines > 0 then
		pills[#pills + 1] = mk_el("span", {
			key = "note",
			class = "fb-pill fb-note",
			text = "Notes",
			title = "Inspect notes",
			actions = { click = "inspect_card=" .. card.id },
		})
	end
	for i, tag in ipairs(meta.tags) do
		pills[#pills + 1] = mk_el("span", {
			key = "tag-" .. i,
			class = "fb-pill fb-tag",
			text = "#" .. tag,
			title = "Filter by #" .. tag,
			actions = { click = "filter_tag=" .. tag },
		})
	end
	if #pills == 0 then
		return nil
	end
	return mk_el("div", { key = "meta", class = "fb-card-meta" }, pills)
end

local function card_row(
	state: State,
	lane_index: number,
	card_index: number,
	card: Card,
	use_motion: boolean,
	lanes_sig: string,
	day_ctx: DayContext
): Node
	local selected = state.selected
	local is_selected = selected ~= nil and selected.lane == lane_index and selected.card == card_index
	local is_inspected = inspected_card_id(state) == card.id
	local day_key = day_ctx.iso or ""
	if
		card._ck_node ~= nil
		and card._ck_ver == card._ver
		and card._ck_lane == lane_index
		and card._ck_sel == is_selected
		and card._ck_insp == is_inspected
		and card._ck_motion == use_motion
		and card._ck_lsig == lanes_sig
		and card._ck_day == day_key
	then
		return card._ck_node
	end
	local id = card.id
	local display = if card.meta.display ~= "" then card.meta.display else "(empty)"
	local title_node: Node
	if card.meta.has_rich_spans and card.meta.spans then
		title_node = mk_el("div", {
			key = "title",
			class = "fb-card-title",
		}, {
			mk_text(card.meta.spans),
		})
	else
		title_node = mk_el("div", {
			key = "title",
			class = "fb-card-title",
			text = display,
		})
	end
	local text_children: { Node } = { title_node }
	local meta_row = card_meta_row(card, day_ctx)
	if meta_row then
		text_children[2] = meta_row
	end
	local card_children: { Node } = {
		mk_el("input", {
			key = "check",
			type = "checkbox",
			name = "toggle:" .. id,
			checked = card.done,
			aria = (if card.done then "Mark incomplete: " else "Mark complete: ") .. display,
		}),
		mk_el("div", {
			key = "body",
			class = "fb-card-text",
			actions = {
				click = "select:" .. id,
				dblclick = "edit_card:" .. id,
			},
		}, text_children),
	}
	if is_selected or is_inspected then
		card_children[3] = mk_el("div", { key = "inspect-wrap", class = "fb-card-inspect" }, {
			mk_button("", {
				key = "inspect",
				icon = "eye",
				size = "sm",
				variant = "quiet",
				title = "Inspect card (i)",
				aria = "Inspect " .. display,
				actions = { click = "inspect_card=" .. id },
			}),
		})
	end
	local node = mk_el("div", {
		key = "card-" .. id,
		motionKey = if use_motion then ("card-" .. id) else nil,
		drop = "drop_card",
		class = "fb-card"
			.. (if card.done then " fb-done" else "")
			.. (if is_selected then " fb-selected" else "")
			.. (if is_inspected then " fb-inspected" else ""),
		role = "flowboard.card",
		actions = { menu = card_menu(state, lane_index, card) },
	}, card_children)
	card._ck_ver = card._ver
	card._ck_lane = lane_index
	card._ck_sel = is_selected
	card._ck_insp = is_inspected
	card._ck_motion = use_motion
	card._ck_lsig = lanes_sig
	card._ck_day = day_key
	card._ck_node = node
	return node
end

local function lane_menu(state: State, lane_index: number): { any }
	local lane = state.lanes[lane_index]
	local named_done = lane.title:lower() == "done"
	local is_folded = state.folded[tostring(lane.id)] == true
	return {
		{ id = "lane_new_card:" .. lane.id, label = "New card", icon = "plus" },
		{ id = "rename_lane:" .. lane.id, label = "Rename lane…", icon = "pencil" },
		{
			id = "fold:" .. lane.id,
			label = if is_folded then "Expand lane" else "Fold lane",
			icon = if is_folded then "chev-r" else "chev",
		},
		{ id = "new_lane_after:" .. lane.id, label = "New lane", icon = "plus" },
		"-",
		{ id = "move_lane_left:" .. lane.id, label = "Move lane left", disabled = lane_index <= 1 },
		{ id = "move_lane_right:" .. lane.id, label = "Move lane right", disabled = lane_index >= #state.lanes },
		{ id = "done_lane:" .. lane.id, label = "Done lane", checked = lane.done, disabled = named_done },
		"-",
		{ id = "delete_lane:" .. lane.id, label = "Delete lane…", icon = "trash", danger = true },
	}
end

local function board_menu(state: State): { any }
	local is_mac = tern.runtime ~= nil and tern.runtime.os == "macos"
	local undo_keys = if is_mac then { "cmd", "z" } else { "ctrl", "z" }
	local redo_keys = if is_mac then { "cmd", "shift", "z" } else { "ctrl", "y" }
	local items: { any } = {
		{ id = "new_card_below", label = "New card below", icon = "plus", keys = { "o" } },
		{ id = "new_lane", label = "New lane", icon = "plus" },
		"-",
		{ id = "undo", label = "Undo board change", icon = "undo", keys = undo_keys, disabled = #state.undo == 0 },
		{ id = "redo", label = "Redo board change", icon = "redo", keys = redo_keys, disabled = #state.redo == 0 },
		"-",
		{ id = "hide_done", label = "Hide done cards", keys = { "shift", "x" }, checked = state.hide_done },
		{ id = "switch_view", label = "Switch board/list view", keys = { "v" } },
		{ id = "show_shortcuts", label = "Keyboard shortcuts", keys = { "?" } },
		"-",
		{ id = "refresh", label = "Reload from disk", icon = "repeat" },
	}
	if state.conflict then
		table.insert(items, { id = "show_diff", label = "View disk diff", icon = "warn" })
		table.insert(items, { id = "force_write", label = "Overwrite file on disk", danger = true })
	end
	table.insert(items, "-")
	table.insert(items, { id = "open_markdown", label = "Open as Markdown", icon = "file" })
	table.insert(items, { id = "reveal", label = "Open folder", icon = "folder" })
	table.insert(items, { id = "copy_path", label = "Copy path", icon = "copy" })
	table.insert(items, "-")
	table.insert(items, { id = "close", label = "Close board", icon = "x" })
	return items
end

local function lane_view(
	state: State,
	lane_index: number,
	lane: Lane,
	vis_cards: { number },
	has_filter: boolean,
	use_motion: boolean,
	lanes_sig: string,
	day_ctx: DayContext
): Node?
	if not lane_is_visible_with(state, lane_index, has_filter, vis_cards) then
		return nil
	end

	local editing_lane = state.editing ~= nil and state.editing.kind == "lane" and state.editing.lane == lane_index
	local is_folded = state.folded[tostring(lane.id)] == true
	local head: { Node } = {}
	if state.view == "list" or is_folded then
		head[#head + 1] = mk_button("", {
			key = "fold",
			icon = if is_folded then "chev-r" else "chev",
			size = "sm",
			variant = "quiet",
			title = if is_folded then "Expand lane" else "Fold lane",
			aria = if is_folded then ("Expand " .. lane.title) else ("Fold " .. lane.title),
			actions = { click = "fold:" .. lane.id },
		})
	end
	if editing_lane and state.editing then
		head[#head + 1] = mk_el("div", { key = "editor", class = "fb-lane-title" }, {
			mk_node("input", {
				key = "lane-editor",
				text = state.editing.text,
				cursor = state.editing.cursor,
				placeholder = "Lane name",
				aria = "Lane name",
			}),
		})
	else
		head[#head + 1] = mk_el("div", {
			key = "title",
			class = "fb-lane-title",
			actions = { dblclick = "rename_lane:" .. lane.id },
		}, {
			mk_text({ mk_span(lane.title, "strong") }),
		})
	end
	local shown_count = #vis_cards
	local count_label = if (has_filter or state.hide_done) and shown_count ~= #lane.cards
		then tostring(shown_count) .. "/" .. tostring(#lane.cards)
		else tostring(#lane.cards)
	head[#head + 1] = mk_el("span", { key = "count", class = "fb-lane-count" }, {
		mk_text({ mk_span(count_label, "muted") }),
	})
	head[#head + 1] = mk_node("row", { key = "spacer", grow = 1 })
	head[#head + 1] = mk_button("", {
		key = "top-add",
		icon = "plus",
		size = "sm",
		variant = "quiet",
		title = "New card at the top",
		actions = { click = "new_card_top:" .. lane.id },
	})
	head[#head + 1] = mk_node("menu", {
		key = "lane-menu",
		icon = "more",
		size = "sm",
		title = "Lane menu",
		trigger = "quiet",
		align = "end",
		items = lane_menu(state, lane_index),
	})

	local cards_nodes: { Node } = {}
	local editing_card = state.editing ~= nil and state.editing.kind == "card" and state.editing.lane == lane_index
	if not editing_card then
		for _, card_index in ipairs(vis_cards) do
			cards_nodes[#cards_nodes + 1] =
				card_row(state, lane_index, card_index, lane.cards[card_index], use_motion, lanes_sig, day_ctx)
		end
	else
		local editing_existing = state.editing ~= nil and state.editing.card ~= nil
		local new_at = if state.editing ~= nil and state.editing.card == nil
			then (state.editing.at or (#lane.cards + 1))
			else nil
		local function editor_node(): Node
			return mk_el("div", { key = "editor", class = "fb-editor" }, {
				mk_node("input", {
					key = "card-editor",
					text = state.editing and state.editing.text or "",
					cursor = state.editing and state.editing.cursor or 0,
					placeholder = "Card title (#tag, due:YYYY-MM-DD)",
					aria = "Card title",
				}),
			})
		end
		local editor_added = false
		local function add_editor()
			if not editor_added then
				cards_nodes[#cards_nodes + 1] = editor_node()
				editor_added = true
			end
		end
		local vis_pos = 1
		local vis_len = #vis_cards
		if new_at == 1 then
			add_editor()
		end
		for card_index, card in ipairs(lane.cards) do
			local is_vis = vis_pos <= vis_len and vis_cards[vis_pos] == card_index
			if is_vis then
				vis_pos += 1
			end
			local is_editing = editing_existing and state.editing ~= nil and state.editing.card == card_index
			if is_editing then
				cards_nodes[#cards_nodes + 1] = editor_node()
			elseif is_vis then
				cards_nodes[#cards_nodes + 1] = card_row(state, lane_index, card_index, card, use_motion, lanes_sig, day_ctx)
			end
			if new_at == card_index + 1 then
				add_editor()
			end
		end
		if new_at ~= nil and new_at > #lane.cards then
			add_editor()
		end
	end

	local body: { Node } = {
		mk_el("div", {
			key = "cards",
			class = "fb-card-list",
			drag = if editing_card then nil else "reorder_card",
			drop = "drop_card",
		}, cards_nodes),
	}
	if #cards_nodes == 0 then
		body[#body + 1] = mk_el("div", { key = "empty", class = "fb-lane-empty", text = "No cards" })
	end
	body[#body + 1] = mk_el("div", { key = "add-wrap", class = "fb-lane-add-card" }, {
		mk_button("Add card", {
			key = "add-card",
			icon = "plus",
			size = "sm",
			variant = "quiet",
			actions = { click = "add_card:" .. lane.id },
		}),
	})

	return mk_el("div", {
		key = "lane-" .. lane.id,
		motionKey = if use_motion then ("lane-" .. lane.id) else nil,
		drop = "drop_card",
		class = "fb-lane" .. (if is_folded then " fb-folded" else ""),
		role = "flowboard.lane",
	}, {
		mk_el("div", { key = "head", class = "fb-lane-head" }, head),
		mk_el("div", { key = "body", class = "fb-lane-body" }, body),
	})
end

editor_id = function(state: State, kind: string, lane_index: number): string
	local lane = state.lanes[lane_index]
	local lane_key = if lane then "lane-" .. lane.id else "lane-" .. lane_index
	local lane_path = lane_key
	if state.view == "board" and lane then
		local visible_by_lane, has_filter = compute_visibility(state)
		local groups = packed_visible_columns(state, visible_by_lane, has_filter)
		local found = false
		for _, group in ipairs(groups) do
			for _, candidate in ipairs(group) do
				if candidate.id == lane.id then
					lane_path = "col-" .. group[1].id .. "." .. lane_key
					found = true
					break
				end
			end
			if found then
				break
			end
		end
	end
	local prefix = "main.root.content." .. lane_path
	if kind == "lane" then
		return prefix .. ".head.editor.lane-editor"
	end
	return prefix .. ".body.cards.editor.card-editor"
end

local FILTER_NODE_ID = "main.root.toolbar.filter-wrap.filter"

local function toolbar(state: State, day_ctx: DayContext): Node
	local open, done, overdue = counts(state.lanes, day_ctx)
	local display_path = clean_display_path(state.path)
	local title = mk_el("div", { key = "title", class = "fb-title" }, {
		mk_text({ mk_span(basename(display_path), "strong") }),
		mk_el("span", { key = "dir", class = "fb-path" }, {
			mk_text({ mk_span(dirname(display_path), "muted") }),
		}),
	})
	local count_spans: { Span } = {
		mk_span(tostring(open) .. " open · " .. tostring(done) .. " done", "muted"),
	}
	if overdue > 0 then
		count_spans[2] = mk_span(" · " .. tostring(overdue) .. " overdue", "error")
	end
	local count = mk_el("span", { key = "count", class = "fb-count" }, {
		mk_text(count_spans),
	})
	local filter = mk_el("div", { key = "filter-wrap", class = "fb-filter" }, {
		mk_node("input", {
			key = "filter",
			text = state.filter,
			cursor = state.filter_cursor,
			placeholder = "Filter",
			aria = "Filter cards",
			icon = "search",
			keys = { "/" },
			clear = true,
		}),
	})
	local hide = mk_button("", {
		key = "hide",
		icon = if state.hide_done then "eye-off" else "eye",
		on = state.hide_done,
		title = "Hide done cards  Shift+X",
		aria = if state.hide_done then "Show done cards" else "Hide done cards",
		actions = { click = "hide_done" },
	})
	local tabs = mk_node("tabs", {
		key = "view",
		variant = "segmented",
		active = state.view,
		items = {
			{ id = "board", label = "Board" },
			{ id = "list", label = "List" },
		},
	})
	local help_btn = mk_button("?", {
		key = "help",
		size = "sm",
		variant = "quiet",
		title = "Keyboard shortcuts (?)",
		aria = "Keyboard shortcuts",
		actions = { click = "show_shortcuts" },
	})
	local menu = mk_node("menu", {
		key = "board-menu",
		icon = "more",
		title = "Board menu",
		trigger = "quiet",
		align = "end",
		items = board_menu(state),
	})
	return mk_el("div", { key = "toolbar", class = "fb-toolbar" }, {
		title,
		mk_node("row", { key = "spacer", grow = 1 }),
		count,
		filter,
		hide,
		tabs,
		help_btn,
		menu,
	})
end

local function inspector_overlay(state: State, modal: InspectorModal, day_ctx: DayContext): Node?
	local lane_index, card_index, lane, card = find_card_by_id(state, modal.card_id)
	if not (lane_index and card_index and lane and card) then
		return nil
	end
	local meta = card.meta
	local children: { Node } = {
		mk_button("", {
			key = "close",
			icon = "x",
			size = "sm",
			variant = "quiet",
			title = "Close inspector",
			actions = { click = "close_inspector" },
		}),
	}

	local status_nodes: { Node } = {
		mk_button(if card.done then "Completed" else "Mark done", {
			key = "toggle-btn",
			icon = "check",
			size = "sm",
			variant = if card.done then "default" else "quiet",
			on = card.done,
			actions = { click = "toggle_inspected=" .. card.id },
		}),
		mk_badge(lane.title, if lane.done then "success" else "accent"),
	}
	if meta.due then
		local tone = due_tone_for(meta.due, card.done, day_ctx)
		status_nodes[#status_nodes + 1] = mk_badge(
			format_due_label_cached(meta, card.done, tone, day_ctx),
			tone or "muted",
			{ title = "Due " .. meta.due }
		)
	end
	children[#children + 1] = mk_node("row", { key = "status-row", gap = "sm", wrap = true }, status_nodes)

	if #meta.tags > 0 then
		local tag_nodes: { Node } = {}
		for i, tag in ipairs(meta.tags) do
			tag_nodes[#tag_nodes + 1] = mk_badge("#" .. tag, "muted", {
				key = "itag-" .. i,
				title = "Filter by #" .. tag,
				actions = { click = "filter_tag=" .. tag },
			})
		end
		children[#children + 1] = mk_node("row", { key = "tags-row", gap = "xs", wrap = true }, tag_nodes)
	end

	if #state.lanes > 1 then
		children[#children + 1] = ui.rule("")
		local move_buttons: { Node } = {}
		for idx, candidate in ipairs(state.lanes) do
			local current = idx == lane_index
			move_buttons[#move_buttons + 1] = mk_button(candidate.title, {
				key = "mv-" .. candidate.id,
				size = "sm",
				variant = if current then "default" else "quiet",
				on = current,
				disabled = current,
				actions = { click = "move_card:" .. card.id .. ":" .. candidate.id },
			})
		end
		children[#children + 1] = mk_el("div", { key = "move-section", class = "fb-insp-section" }, {
			mk_text({ mk_span("Move to lane", "muted") }),
			mk_node("row", { key = "move-row", gap = "xs", wrap = true }, move_buttons),
		})
	end

	children[#children + 1] = ui.rule("")
	local sub_head_spans: { Span } = { mk_span("Subtasks", "strong") }
	if meta.sub_total > 0 then
		table.insert(sub_head_spans, mk_span(" " .. tostring(meta.sub_done) .. "/" .. tostring(meta.sub_total), "muted"))
	end
	local sub_rows: { Node } = {
		mk_text(sub_head_spans),
	}
	if meta.sub_total > 0 then
		sub_rows[#sub_rows + 1] = ui.progress(meta.sub_done / meta.sub_total, {
			mk_span(tostring(meta.sub_done) .. " of " .. tostring(meta.sub_total) .. " done", "muted"),
		})
	end
	for i, sub in ipairs(meta.subtasks) do
		local sub_label = if sub.text ~= "" then sub.text else "(empty subtask)"
		sub_rows[#sub_rows + 1] = mk_el("div", {
			key = "sub-" .. i,
			class = "fb-insp-sub" .. (if sub.done then " fb-done" else ""),
		}, {
			mk_el("input", {
				key = "cb",
				type = "checkbox",
				name = "subtask:" .. card.id .. ":" .. sub.line_index,
				checked = sub.done,
				aria = (if sub.done then "Mark subtask incomplete: " else "Mark subtask complete: ") .. sub_label,
			}),
			mk_el("div", {
				key = "lbl",
				class = "fb-insp-sub-text",
			}, {
				mk_text(parse_inline_spans(sub_label)),
			}),
		})
	end
	sub_rows[#sub_rows + 1] = mk_el("div", { key = "subtask-add-row", class = "fb-sub-add-row" }, {
		mk_el("div", { key = "subtask-input-wrap", class = "fb-sub-add-input" }, {
			mk_node("input", {
				key = "subtask-input",
				text = modal.subtask_draft,
				cursor = modal.subtask_cursor,
				placeholder = "Add a subtask…",
				aria = "Add a subtask",
			}),
		}),
		mk_button("Add", {
			key = "subtask-add-btn",
			icon = "plus",
			size = "sm",
			variant = "quiet",
			disabled = trim(modal.subtask_draft) == "",
			actions = { click = "add_subtask" },
		}),
	})
	children[#children + 1] = mk_el("div", { key = "subtasks", class = "fb-insp-section" }, sub_rows)

	if meta.notes_md ~= "" then
		children[#children + 1] = ui.rule("")
		children[#children + 1] = mk_el("div", { key = "notes", class = "fb-insp-section" }, {
			mk_text({ mk_span("Notes", "strong") }),
			ui.md(meta.notes_md, { run = false }),
		})
	end

	children[#children + 1] = mk_node("row", { key = "foot", gap = "sm", justify = "end" }, {
		mk_button("Delete", {
			key = "del",
			icon = "trash",
			size = "sm",
			variant = "danger",
			actions = { click = "delete_card:" .. card.id },
		}),
		mk_button("Edit", {
			key = "edit",
			icon = "pencil",
			size = "sm",
			variant = "quiet",
			actions = { click = "edit_card:" .. card.id },
		}),
		mk_button("Send to Agent", {
			key = "agent",
			icon = "sparkle",
			size = "sm",
			variant = "primary",
			actions = { click = "send_to_agent=" .. card.id },
		}),
	})

	return mk_node("overlay", {
		key = "inspector",
		side = "right",
		size = "md",
		modal = false,
		icon = if card.done then "check" else "kanban",
		head = if meta.display ~= "" then meta.display else card.text,
		meta = lane.title,
		["end"] = "layer.inspector.close",
		foot = "layer.inspector.foot",
		actions = { outside = "close_inspector" },
	}, children)
end

local function diff_overlay(state: State): Node?
	if not state.conflict then
		return nil
	end
	local display_name = basename(clean_display_path(state.path))
	local local_text = serialize(state)
	local disk_text = state.conflict_disk_text or ""
	local patch = unified_diff(disk_text, local_text, display_name)
	return mk_node("overlay", {
		key = "diff-modal",
		anchor = "center",
		size = "lg",
		modal = true,
		icon = "warn",
		head = "Board changed on disk",
		meta = display_name,
		["end"] = "layer.diff-modal.close",
		foot = "layer.diff-modal.foot",
		actions = { outside = "close_modal" },
	}, {
		mk_button("", {
			key = "close",
			icon = "x",
			size = "sm",
			variant = "quiet",
			title = "Close diff",
			actions = { click = "close_modal" },
		}),
		ui.diff(patch, state.path),
		mk_node("row", { key = "foot", gap = "sm", justify = "end" }, {
			mk_button("Cancel", {
				key = "cancel",
				size = "sm",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close_modal" },
			}),
			mk_button("Reload from disk", {
				key = "reload",
				icon = "repeat",
				size = "sm",
				actions = { click = "refresh" },
			}),
			mk_button("Overwrite file on disk", {
				key = "overwrite",
				size = "sm",
				variant = "danger",
				actions = { click = "force_write" },
			}),
		}),
	})
end

local function confirm_delete_lane_overlay(state: State, lane_id: number): Node?
	local _, lane = find_lane_by_id(state, lane_id)
	if lane == nil then
		return nil
	end
	local count = #lane.cards
	local noun = if count == 1 then "card" else "cards"
	local prompt = "Delete '" .. lane.title .. "' and its " .. tostring(count) .. " " .. noun .. "?"
	return mk_node("overlay", {
		key = "confirm-delete-lane",
		anchor = "center",
		size = "sm",
		modal = true,
		icon = "trash",
		head = "Delete lane?",
		meta = lane.title,
		["end"] = "layer.confirm-delete-lane.close",
		foot = "layer.confirm-delete-lane.foot",
		actions = { outside = "close_modal" },
	}, {
		mk_button("", {
			key = "close",
			icon = "x",
			size = "sm",
			variant = "quiet",
			title = "Cancel",
			actions = { click = "close_modal" },
		}),
		mk_text({ mk_span(prompt) }),
		mk_text({ mk_span("You can undo this with " .. undo_hint() .. ".", "muted") }),
		mk_node("row", { key = "foot", gap = "sm", justify = "end" }, {
			mk_button("Cancel", {
				key = "cancel",
				size = "sm",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close_modal" },
			}),
			mk_button("Delete lane", {
				key = "confirm",
				icon = "trash",
				size = "sm",
				variant = "danger",
				actions = { click = "confirm_delete_lane:" .. lane.id },
			}),
		}),
	})
end

local function shortcuts_overlay(): Node
	local nav_items: { { Spans } } = {
		{ { mk_span("↑ ↓ ← →", "key") }, "Move card selection" },
		{ { mk_span("Esc", "key") }, "Close overlay, clear filter, or deselect" },
	}
	local card_items: { { Spans } } = {
		{ { mk_span("Space", "key") }, "Toggle card complete" },
		{ { mk_span("Enter", "key") }, "Edit selected card" },
		{ { mk_span("i", "key"), " / ", mk_span("Shift+Enter", "key") }, "Toggle card inspector" },
		{ { mk_span("o", "key") }, "New card below selection" },
		{ { mk_span("n", "key") }, "New card at bottom of lane" },
		{ { mk_span("[", "key"), " / ", mk_span("]", "key") }, "Reorder card up or down" },
		{ { mk_span("Shift+←", "key"), " / ", mk_span("Shift+→", "key") }, "Move card to adjacent lane" },
		{ { mk_span("Delete", "key") }, "Delete selected card" },
	}
	local view_items: { { Spans } } = {
		{ { mk_span("/", "key") }, "Focus filter (use #tag for exact tag match)" },
		{ { mk_span("v", "key") }, "Switch Board / List view" },
		{ { mk_span("Shift+X", "key") }, "Hide or show completed cards" },
		{ { mk_span("Cmd+Z", "key"), " / ", mk_span("Ctrl+Z", "key") }, "Undo board change" },
		{ { mk_span("Cmd+Shift+Z", "key"), " / ", mk_span("Ctrl+Y", "key") }, "Redo board change" },
		{ { mk_span("?", "key") }, "Show keyboard shortcuts" },
	}
	return mk_node("overlay", {
		key = "shortcuts-modal",
		anchor = "center",
		size = "md",
		modal = true,
		icon = "kanban",
		head = "Keyboard shortcuts",
		["end"] = "layer.shortcuts-modal.close",
		foot = "layer.shortcuts-modal.foot",
		actions = { outside = "close_modal" },
	}, {
		mk_button("", {
			key = "close",
			icon = "x",
			size = "sm",
			variant = "quiet",
			title = "Close shortcuts",
			actions = { click = "close_modal" },
		}),
		mk_el("div", { key = "group-nav", class = "fb-shortcuts-group" }, {
			mk_text({ mk_span("Navigation", "strong") }),
			ui.kv(nav_items),
		}),
		mk_el("div", { key = "group-cards", class = "fb-shortcuts-group" }, {
			mk_text({ mk_span("Cards", "strong") }),
			ui.kv(card_items),
		}),
		mk_el("div", { key = "group-view", class = "fb-shortcuts-group" }, {
			mk_text({ mk_span("View & history", "strong") }),
			ui.kv(view_items),
		}),
		mk_node("row", { key = "foot", gap = "sm", justify = "end" }, {
			mk_button("Close", {
				key = "done",
				size = "sm",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close_modal" },
			}),
		}),
	})
end

local function empty_starter_view(state: State): Node
	return mk_el("div", { key = "content", class = "fb-empty" }, {
		mk_el("div", { key = "card", class = "fb-empty-card" }, {
			mk_text({ mk_span("Empty board", "title") }),
			mk_text({
				mk_span(
					"No lanes found in " .. basename(clean_display_path(state.path)) .. ". Start with default lanes or add your own.",
					"muted"
				),
			}),
			mk_node("row", { key = "actions", gap = "sm" }, {
				mk_button("Create Todo / Doing / Done", {
					key = "starter",
					icon = "plus",
					variant = "primary",
					actions = { click = "init_starter" },
				}),
				mk_button("Add lane", {
					key = "add-lane",
					icon = "plus",
					variant = "quiet",
					actions = { click = "new_lane" },
				}),
			}),
		}),
	})
end

local function empty_filter_view(state: State): Node
	local query = trim(state.filter)
	local detail: string
	if query ~= "" and state.hide_done then
		detail = "No open cards match \"" .. query .. "\" while completed cards are hidden."
	elseif query ~= "" then
		detail = "No cards match \"" .. query .. "\"."
	else
		detail = "All cards on this board are completed and currently hidden."
	end
	local action_nodes: { Node } = {}
	if query ~= "" then
		action_nodes[#action_nodes + 1] = mk_button("Clear filter", {
			key = "clear-filter",
			icon = "x",
			variant = "primary",
			actions = { click = "clear" },
		})
	end
	if state.hide_done then
		action_nodes[#action_nodes + 1] = mk_button("Show done cards", {
			key = "show-done",
			icon = "eye",
			variant = if query == "" then "primary" else "quiet",
			actions = { click = "hide_done" },
		})
	end
	return mk_el("div", { key = "content", class = "fb-empty" }, {
		mk_el("div", { key = "card", class = "fb-empty-card" }, {
			mk_text({ mk_span("No matching cards", "title") }),
			mk_text({ mk_span(detail, "muted") }),
			mk_node("row", { key = "actions", gap = "sm" }, action_nodes),
		}),
	})
end

local function build_view(state: State, _cx: BlockCx): BlockView
	local day_ctx = get_day_context()
	local visible_by_lane, has_filter, total_cards, total_visible_cards = compute_visibility(state)
	local use_motion = (total_visible_cards <= MOTION_CARD_LIMIT)
		and (state.last_rendered_view == nil or state.last_rendered_view == state.view)
	local lsig_parts: { string } = {}
	for i, lane in ipairs(state.lanes) do
		lsig_parts[i] = tostring(lane.id) .. ":" .. lane.title .. ":" .. (if lane.done then "1" else "0")
	end
	local lanes_sig = table.concat(lsig_parts, "\n")

	local all_filtered_out = #state.lanes > 0
		and state.editing == nil
		and total_visible_cards == 0
		and (has_filter or (state.hide_done and total_cards > 0))

	local content: Node
	if #state.lanes == 0 and state.editing == nil then
		content = empty_starter_view(state)
	elseif all_filtered_out then
		content = empty_filter_view(state)
	elseif state.view == "board" then
		local packed, lane_index_by_id = packed_visible_columns(state, visible_by_lane, has_filter)
		local groups: { { key: string, lanes: { Node } } } = {}
		for _, group in ipairs(packed) do
			local key = "col-" .. group[1].id
			local lanes: { Node } = {}
			for _, lane in ipairs(group) do
				local idx = lane_index_by_id[lane.id]
				if idx then
					local node =
						lane_view(state, idx, lane, visible_by_lane[idx], has_filter, use_motion, lanes_sig, day_ctx)
					if node then
						lanes[#lanes + 1] = node
					end
				end
			end
			if #lanes > 0 then
				groups[#groups + 1] = { key = key, lanes = lanes }
			end
		end
		if #groups == 0 then
			groups[1] = { key = "col-empty", lanes = {} }
		end
		local last = groups[#groups]
		last.lanes[#last.lanes + 1] = mk_el("div", { key = "add-lane", class = "fb-add" }, {
			mk_button("Add lane", {
				key = "btn",
				icon = "plus",
				variant = "quiet",
				actions = { click = "new_lane" },
			}),
		})
		local columns: { Node } = {}
		for _, group in ipairs(groups) do
			columns[#columns + 1] = mk_el("div", { key = group.key, class = "fb-col" }, group.lanes)
		end
		local cols_props: { [string]: any } = {
			key = "content",
			class = "fb-cols",
		}
		if use_motion then
			cols_props.transition = "layout"
			cols_props.transitionMs = 180
		end
		content = mk_el("div", cols_props, columns)
	else
		local lanes: { Node } = {}
		for index, lane in ipairs(state.lanes) do
			local node =
				lane_view(state, index, lane, visible_by_lane[index], has_filter, use_motion, lanes_sig, day_ctx)
			if node then
				lanes[#lanes + 1] = node
			end
		end
		lanes[#lanes + 1] = mk_button("Add lane", {
			key = "add-lane",
			icon = "plus",
			variant = "quiet",
			actions = { click = "new_lane" },
		})
		local list_props: { [string]: any } = {
			key = "content",
			class = "fb-lanes fb-list",
		}
		if use_motion then
			list_props.transition = "layout"
			list_props.transitionMs = 180
		end
		content = mk_el("div", list_props, lanes)
	end

	local children: { Node } = { toolbar(state, day_ctx) }
	if state.conflict then
		children[#children + 1] = mk_el("div", { key = "conflict", class = "fb-banner fb-banner-warn" }, {
			mk_el("div", { key = "msg", class = "fb-banner-text" }, {
				mk_text({
					mk_span("Board changed on disk", "strong"),
					mk_span(" · " .. (state.error or "Reload from disk, inspect the diff, or overwrite."), "muted"),
				}),
			}),
			mk_node("row", { key = "actions", gap = "sm" }, {
				mk_button("Reload from disk", { key = "reload", icon = "repeat", size = "sm", actions = { click = "refresh" } }),
				mk_button("View diff", { key = "diff", icon = "warn", size = "sm", actions = { click = "show_diff" } }),
				mk_button("Overwrite", { key = "overwrite", size = "sm", variant = "danger", actions = { click = "force_write" } }),
			}),
		})
	elseif state.error then
		children[#children + 1] = mk_el("div", { key = "error", class = "fb-banner fb-banner-error" }, {
			mk_el("div", { key = "msg", class = "fb-banner-text" }, {
				mk_text({ mk_span(state.error, "error") }),
			}),
			mk_button("", {
				key = "dismiss",
				icon = "x",
				size = "sm",
				variant = "quiet",
				title = "Dismiss error",
				aria = "Dismiss error",
				actions = { click = "clear_error" },
			}),
		})
	end
	children[#children + 1] = content

	local overlay: Node? = nil
	local modal = state.modal
	if modal.kind == "diff" then
		overlay = diff_overlay(state)
	elseif modal.kind == "confirm_delete_lane" then
		overlay = confirm_delete_lane_overlay(state, modal.lane_id)
	elseif modal.kind == "shortcuts" then
		overlay = shortcuts_overlay()
	elseif modal.kind == "inspector" then
		overlay = inspector_overlay(state, modal, day_ctx)
	end
	state.last_rendered_view = state.view
	return {
		main = mk_col({ mk_el("div", { key = "root", class = "fb-root" }, children) }),
		layer = if overlay then mk_col({ overlay }) else nil,
	}
end

local function push_edit_snapshot(stack: { { text: string, cursor: number } }, text: string, cursor: number)
	local top = stack[#stack]
	if top and top.text == text then
		return
	end
	table.insert(stack, { text = text, cursor = cursor })
	if #stack > 40 then
		table.remove(stack, 1)
	end
end

local function edit_key(state: State, target: string, key: Key, cx: BlockCx): boolean
	if target == "editor" and state.editing == nil then
		state.focus = nil
		cx:frame({ { "focus", tern.json.null } })
		return true
	end
	if target == "subtask" and state.modal.kind ~= "inspector" then
		state.focus = nil
		cx:frame({ { "focus", tern.json.null } })
		return true
	end

	if key.name == "enter" then
		if target == "editor" then
			commit_editor(state, cx)
			cx:frame({ { "focus", tern.json.null } })
		elseif target == "subtask" then
			if not add_subtask_from_draft(state, cx) then
				state.focus = nil
				cx:frame({ { "focus", tern.json.null } })
			end
		else
			state.focus = nil
			cx:frame({ { "focus", tern.json.null } })
		end
		return true
	end

	if key.name == "escape" then
		if target == "editor" then
			cancel_editor(state, cx)
		else
			state.focus = nil
			cx:frame({ { "focus", tern.json.null } })
		end
		return true
	end

	if key.name == "tab" then
		if target == "editor" and state.editing then
			local editing = state.editing
			local lane_id = state.lanes[editing.lane] and state.lanes[editing.lane].id
			local card_idx = editing.card
			local kind = editing.kind
			commit_editor(state, cx)
			if kind == "card" and lane_id then
				local lane_idx, lane = find_lane_by_id(state, lane_id)
				if lane_idx and lane then
					local next_idx = if key.shift
						then (if card_idx then card_idx - 1 else #lane.cards)
						else (if card_idx then card_idx + 1 else nil)
					if next_idx and next_idx >= 1 and next_idx <= #lane.cards then
						start_card_edit(state, cx, lane_idx, next_idx, nil)
						return true
					end
				end
			end
		else
			state.focus = nil
		end
		cx:frame({ { "focus", tern.json.null } })
		return true
	end

	-- Let native `features = { "edit", "undo" }` own selections and modified shortcuts.
	if key.ctrl or key.meta or key.alt or (key.shift and not key.text) then
		return false
	end

	local text = ""
	local cursor = 0
	local stack: { { text: string, cursor: number } }? = nil
	local modal = state.modal
	if target == "filter" then
		text = state.filter
		cursor = state.filter_cursor
		stack = state.filter_undo
	elseif target == "subtask" and modal.kind == "inspector" then
		text = modal.subtask_draft
		cursor = modal.subtask_cursor
		stack = modal.subtask_undo
	elseif state.editing then
		text = state.editing.text
		cursor = state.editing.cursor
		stack = state.editing.undo_stack
	end

	if key.name == "backspace" then
		if stack then
			push_edit_snapshot(stack, text, cursor)
		end
		local previous = previous16(text, cursor)
		text = splice16(text, previous, cursor, "")
		cursor = previous
	elseif key.name == "delete" then
		if stack then
			push_edit_snapshot(stack, text, cursor)
		end
		local following = next16(text, cursor)
		text = splice16(text, cursor, following, "")
	elseif key.name == "left" then
		cursor = previous16(text, cursor)
	elseif key.name == "right" then
		cursor = next16(text, cursor)
	elseif key.name == "home" then
		cursor = 0
	elseif key.name == "end" then
		cursor = utf16_len(text)
	elseif key.text then
		if stack then
			push_edit_snapshot(stack, text, cursor)
		end
		local clean = (key.text:gsub("[\r\n]+", " "))
		text = splice16(text, cursor, cursor, clean)
		cursor += utf16_len(clean)
	else
		return false
	end

	if target == "filter" then
		state.filter = text
		state.filter_cursor = cursor
	elseif target == "subtask" and modal.kind == "inspector" then
		modal.subtask_draft = text
		modal.subtask_cursor = cursor
	elseif state.editing then
		state.editing.text = text
		state.editing.cursor = cursor
	end
	return true
end

type NavColumn = { { lane: number, card: number } }

local function visual_columns_for_nav(state: State): { NavColumn }
	local visible_by_lane, has_filter = compute_visibility(state)
	local cols: { NavColumn } = {}
	if state.view == "board" then
		local groups, lane_index_by_id = packed_visible_columns(state, visible_by_lane, has_filter)
		for _, group in ipairs(groups) do
			local col_cards: NavColumn = {}
			for _, lane in ipairs(group) do
				local lane_idx = lane_index_by_id[lane.id]
				if lane_idx and state.folded[tostring(lane.id)] ~= true then
					for _, card_idx in ipairs(visible_by_lane[lane_idx]) do
						col_cards[#col_cards + 1] = { lane = lane_idx, card = card_idx }
					end
				end
			end
			if #col_cards > 0 then
				cols[#cols + 1] = col_cards
			end
		end
	else
		for lane_idx, lane in ipairs(state.lanes) do
			local vis_cards = visible_by_lane[lane_idx]
			if lane_is_visible_with(state, lane_idx, has_filter, vis_cards) and state.folded[tostring(lane.id)] ~= true then
				local lane_cards: NavColumn = {}
				for _, card_idx in ipairs(vis_cards) do
					lane_cards[#lane_cards + 1] = { lane = lane_idx, card = card_idx }
				end
				if #lane_cards > 0 then
					cols[#cols + 1] = lane_cards
				end
			end
		end
	end
	return cols
end

local function move_selection(state: State, direction: string)
	local cols = visual_columns_for_nav(state)
	if #cols == 0 then
		state.selected = nil
		return
	end
	local selected = state.selected
	if selected == nil then
		state.selected = cols[1][1]
		return
	end

	local cur_col: number? = nil
	local cur_row: number? = nil
	for ci, col_cards in ipairs(cols) do
		for ri, pos in ipairs(col_cards) do
			if pos.lane == selected.lane and pos.card == selected.card then
				cur_col = ci
				cur_row = ri
				break
			end
		end
		if cur_col then
			break
		end
	end

	if cur_col == nil or cur_row == nil then
		state.selected = cols[1][1]
		return
	end

	if direction == "up" then
		if cur_row > 1 then
			state.selected = cols[cur_col][cur_row - 1]
		elseif state.view == "list" and cur_col > 1 then
			local prev_col = cols[cur_col - 1]
			state.selected = prev_col[#prev_col]
		end
	elseif direction == "down" then
		if cur_row < #cols[cur_col] then
			state.selected = cols[cur_col][cur_row + 1]
		elseif state.view == "list" and cur_col < #cols then
			state.selected = cols[cur_col + 1][1]
		end
	elseif direction == "left" then
		if cur_col > 1 then
			local target = cols[cur_col - 1]
			state.selected = target[math.min(cur_row, #target)]
		end
	elseif direction == "right" then
		if cur_col < #cols then
			local target = cols[cur_col + 1]
			state.selected = target[math.min(cur_row, #target)]
		end
	end
end

local function swap_lanes(state: State, left: number, right: number)
	state.lanes[left], state.lanes[right] = state.lanes[right], state.lanes[left]
	if state.selected then
		if state.selected.lane == left then
			state.selected.lane = right
		elseif state.selected.lane == right then
			state.selected.lane = left
		end
	end
	if state.editing then
		if state.editing.lane == left then
			state.editing.lane = right
		elseif state.editing.lane == right then
			state.editing.lane = left
		end
	end
end

local function visible_slot_to_lane_index(
	state: State,
	lane: Lane,
	src_idx: number,
	zero_based_visible_slot: number
): number
	local query = parse_filter(state.filter)
	local remaining_vis: { number } = {}
	for i, c in ipairs(lane.cards) do
		if i ~= src_idx and card_matches_query(state.hide_done, query, c) then
			local adjusted = if i > src_idx then i - 1 else i
			remaining_vis[#remaining_vis + 1] = adjusted
		end
	end
	if zero_based_visible_slot <= 0 then
		return remaining_vis[1] or 1
	end
	if zero_based_visible_slot >= #remaining_vis then
		local last_vis = remaining_vis[#remaining_vis]
		return if last_vis then last_vis + 1 else #lane.cards
	end
	return remaining_vis[zero_based_visible_slot + 1]
end

local function handle_reorder_card(state: State, ev: UiEvent, cx: BlockCx)
	local container_id = tostring(ev.id or "")
	local item_id = tostring(ev.item or "")
	local zero_based_visible_slot = tonumber(ev.value)
	local lane_id = tonumber(container_id:match("lane%-(%d+)"))
	local card_id = tonumber(item_id:match("card%-(%d+)$"))
	if not (lane_id and card_id and zero_based_visible_slot) then
		return
	end
	local lane_index, lane = find_lane_by_id(state, lane_id)
	if not (lane_index and lane) then
		return
	end
	local src_idx: number? = nil
	for i, c in ipairs(lane.cards) do
		if c.id == card_id then
			src_idx = i
			break
		end
	end
	if src_idx == nil then
		return
	end
	local insert_at = visible_slot_to_lane_index(state, lane, src_idx, zero_based_visible_slot)
	if insert_at == src_idx then
		return
	end
	remember(state)
	local moved = take_card(lane, src_idx)
	put_card(lane, insert_at, moved)
	state.selected = { lane = lane_index, card = insert_at }
	write_board(state, cx)
end

local function handle_drop_card(state: State, ev: UiEvent, cx: BlockCx)
	local target_node_id = tostring(ev.id or "")
	local item_id = tostring(ev.item or "")
	local position = tostring(ev.value or "after")
	local card_id = tonumber(item_id:match("card%-(%d+)$"))
	local target_lane_id = tonumber(target_node_id:match("lane%-(%d+)"))
	if not (card_id and target_lane_id) then
		return
	end
	local src_lane_idx, src_card_idx = find_card_by_id(state, card_id)
	local dst_lane_idx, dst_lane = find_lane_by_id(state, target_lane_id)
	if not (src_lane_idx and src_card_idx and dst_lane_idx and dst_lane) then
		return
	end
	local target_card_id = tonumber(target_node_id:match("card%-(%d+)$"))
	local insert_at = #dst_lane.cards + 1
	if target_card_id then
		for i, c in ipairs(dst_lane.cards) do
			if c.id == target_card_id then
				insert_at = if position == "before" then i else i + 1
				break
			end
		end
	elseif position == "before" then
		insert_at = 1
	end
	if src_lane_idx == dst_lane_idx then
		if src_card_idx < insert_at then
			insert_at -= 1
		end
	end
	move_card_to_lane(state, src_lane_idx, src_card_idx, dst_lane_idx, insert_at, cx)
end

local function reload_from_disk(state: State, cx: BlockCx?, preserve_ids: boolean, clear_history: boolean)
	local doc, text, err, missing = read_board(state.path)
	if doc then
		if missing then
			state.lanes = doc.lanes
			state.preamble = doc.preamble
			state.newline = doc.newline
			state.final_newline = doc.final_newline
			state.file_missing = true
			state.disk_text = nil
			state.disk_hash = nil
			state.clean_text = ""
			state.selected = nil
			close_modal(state, cx)
		else
			apply_doc(state, doc, text or "", preserve_ids)
		end
		if clear_history then
			state.undo, state.redo = {}, {}
			state.selected = nil
			state.editing, state.focus = nil, nil
			close_modal(state, cx)
		end
		clear_conflict(state, cx)
		state.error = nil
		publish_summary(state)
	else
		state.error = err
	end
end

local function handle_action(state: State, ev: UiEvent, cx: BlockCx)
	local act = tostring(ev.act or "")
	local value = ev.value
	local checked = ev.checked

	if act == "viewport" then
		local cols = tonumber(tostring(value))
		if cols and cols > 0 then
			state.cols = cols
		end
		return
	end
	if act == "reload_external" then
		if not state.conflict and state.editing == nil then
			reload_from_disk(state, cx, true, false)
			state.undo, state.redo = {}, {}
		end
		return
	end

	if act == "complete_card" then
		if state.editing then
			commit_editor(state, cx)
		end
		local cid = tonumber(tostring(value))
		if cid then
			local l, c, lane, card = find_card_by_id(state, cid)
			if l and c and lane and card then
				if card.done and lane.done then
					return
				end
				local label = if card.meta.display ~= "" then card.meta.display else card.text
				if toggle_card(state, l, c, true, cx) then
					cx:toast("success", "Completed", label)
				else
					cx:toast("error", "Flow Board", state.error or "Failed to save board")
				end
			end
		end
		return
	end

	if state.editing and act ~= "clear" and act ~= "close_diff" and act ~= "close_modal" and act ~= "clear_error" then
		commit_editor(state, cx)
	end

	if act == "reorder_card" then
		handle_reorder_card(state, ev, cx)
		return
	end
	if act == "drop_card" then
		handle_drop_card(state, ev, cx)
		return
	end
	if act == "init_starter" then
		remember(state)
		state.lanes = {
			{ id = new_lane_id(), slug = "todo", title = "Todo", done = false, cards = {}, gaps = { [0] = {} }, heading_raw = nil },
			{ id = new_lane_id(), slug = "doing", title = "Doing", done = false, cards = {}, gaps = { [0] = {} }, heading_raw = nil },
			{ id = new_lane_id(), slug = "done", title = "Done", done = true, cards = {}, gaps = { [0] = {} }, heading_raw = nil },
		}
		write_board(state, cx)
		return
	end
	if act == "hide_done" then
		state.hide_done = if checked ~= nil then checked else not state.hide_done
		return
	end
	if act == "switch_view" or act == "view_board" or act == "view_list" then
		if act == "view_board" then
			state.view = "board"
		elseif act == "view_list" then
			state.view = "list"
		else
			state.view = if state.view == "board" then "list" else "board"
		end
		return
	end
	if act == "undo" then
		undo(state, cx)
		return
	end
	if act == "redo" then
		redo(state, cx)
		return
	end
	if act == "new_lane" then
		insert_lane(state, cx, nil)
		return
	end
	if act == "refresh" then
		reload_from_disk(state, cx, true, true)
		return
	end
	if act == "clear_error" then
		state.error = nil
		return
	end
	if act == "show_diff" then
		if state.conflict then
			close_modal(state, cx)
			state.modal = { kind = "diff" }
		end
		return
	end
	if act == "show_shortcuts" then
		if state.modal.kind == "shortcuts" then
			close_modal(state, cx)
		else
			close_modal(state, cx)
			state.modal = { kind = "shortcuts" }
		end
		return
	end
	if act == "close_diff" or act == "close_modal" or act == "close_inspector" then
		close_modal(state, cx)
		return
	end
	if act == "add_subtask" then
		add_subtask_from_draft(state, cx)
		return
	end
	if act == "force_write" then
		write_board(state, cx, true)
		return
	end
	if act == "clear" then
		state.filter, state.filter_cursor = "", 0
		return
	end
	if act == "filter_tag" then
		local tag = tostring(value or "")
		if tag ~= "" then
			local needle = "#" .. tag
			if state.filter:lower() == needle:lower() then
				state.filter = ""
				state.filter_cursor = 0
			else
				state.filter = needle
				state.filter_cursor = utf16_len(needle)
			end
		end
		return
	end
	if act == "inspect_card" then
		local cid = tonumber(tostring(value))
		if cid then
			local l, c = find_card_by_id(state, cid)
			if l and c then
				open_inspector(state, cid)
				state.selected = { lane = l, card = c }
			end
		end
		return
	end
	if act == "toggle_inspected" then
		local cid = tonumber(tostring(value))
		if cid then
			local l, c, _, card = find_card_by_id(state, cid)
			if l and c and card then
				toggle_card(state, l, c, not card.done, cx)
			end
		end
		return
	end
	if act == "send_to_agent" then
		local cid = tonumber(tostring(value))
		if cid then
			send_card_to_agent(state, cx, cid)
		end
		return
	end
	if act == "open_markdown" then
		cx:open(state.path)
		return
	end
	if act == "reveal" then
		local dir = dirname(state.path)
		if dir ~= "" then
			cx:open(dir)
		end
		return
	end
	if act == "copy_path" then
		cx:copy(state.path)
		cx:toast("info", "Copied board path", clean_display_path(state.path))
		return
	end
	if act == "close" then
		state.stopped = true
		cx:exit(0)
		return
	end
	if act == "new_card_below" then
		local lane_index = if state.selected then state.selected.lane else 1
		local lane = state.lanes[lane_index]
		if lane == nil then
			return
		end
		local at = if state.selected then state.selected.card + 1 else #lane.cards + 1
		start_card_edit(state, cx, lane_index, nil, at)
		return
	end
	local lane_id_s = act:match("^fold:(%d+)$")
	if lane_id_s then
		local lane_id = tonumber(lane_id_s)
		if lane_id then
			local _, lane = find_lane_by_id(state, lane_id)
			if lane then
				state.folded[tostring(lane.id)] = if state.folded[tostring(lane.id)] == true then nil else true
			end
		end
		return
	end
	local card_id_s = act:match("^select:(%d+)$")
	if card_id_s then
		local card_id = tonumber(card_id_s)
		if card_id then
			local li, ci = find_card_by_id(state, card_id)
			if li and ci then
				state.selected = { lane = li, card = ci }
				if state.modal.kind == "inspector" then
					open_inspector(state, card_id)
				end
			end
		end
		return
	end
	lane_id_s = act:match("^new_card_top:(%d+)$")
	if lane_id_s then
		local lane_id = tonumber(lane_id_s)
		local li = if lane_id then find_lane_by_id(state, lane_id) else nil
		if li then
			start_card_edit(state, cx, li, nil, 1)
		end
		return
	end
	lane_id_s = act:match("^add_card:(%d+)$") or act:match("^lane_new_card:(%d+)$")
	if lane_id_s then
		local lane_id = tonumber(lane_id_s)
		local li = if lane_id then find_lane_by_id(state, lane_id) else nil
		if li then
			start_card_edit(state, cx, li, nil, nil)
		end
		return
	end
	card_id_s = act:match("^edit_card:(%d+)$")
	if card_id_s then
		local card_id = tonumber(card_id_s)
		if card_id then
			local li, ci = find_card_by_id(state, card_id)
			if li and ci then
				if state.modal.kind == "inspector" then
					close_modal(state, cx)
				end
				start_card_edit(state, cx, li, ci, nil)
			end
		end
		return
	end
	card_id_s = act:match("^new_card_after:(%d+)$")
	if card_id_s then
		local card_id = tonumber(card_id_s)
		if card_id then
			local li, ci = find_card_by_id(state, card_id)
			if li and ci then
				start_card_edit(state, cx, li, nil, ci + 1)
			end
		end
		return
	end
	local move_card_s, to_lane_s = act:match("^move_card:(%d+):(%d+)$")
	if move_card_s then
		local card_id = tonumber(move_card_s)
		local target_lane_id = tonumber(to_lane_s)
		if card_id and target_lane_id then
			local source_index, card_index = find_card_by_id(state, card_id)
			local target_index = find_lane_by_id(state, target_lane_id)
			if source_index and card_index and target_index and source_index ~= target_index then
				move_card_to_lane(state, source_index, card_index, target_index, nil, cx)
			end
		end
		return
	end
	card_id_s = act:match("^delete_card:(%d+)$")
	if card_id_s then
		local card_id = tonumber(card_id_s)
		if card_id then
			local li, ci = find_card_by_id(state, card_id)
			if li and ci then
				delete_card_at(state, li, ci, cx)
			end
		end
		return
	end
	lane_id_s = act:match("^rename_lane:(%d+)$")
	if lane_id_s then
		local lane_id = tonumber(lane_id_s)
		local li = if lane_id then find_lane_by_id(state, lane_id) else nil
		if li then
			start_lane_edit(state, cx, li, false, nil)
		end
		return
	end
	lane_id_s = act:match("^new_lane_after:(%d+)$")
	if lane_id_s then
		local lane_id = tonumber(lane_id_s)
		local li = if lane_id then find_lane_by_id(state, lane_id) else nil
		if li then
			insert_lane(state, cx, li)
		end
		return
	end
	lane_id_s = act:match("^move_lane_left:(%d+)$")
	if lane_id_s then
		local lane_id = tonumber(lane_id_s)
		local index = if lane_id then find_lane_by_id(state, lane_id) else nil
		if index and index > 1 then
			remember(state)
			swap_lanes(state, index, index - 1)
			write_board(state, cx)
		end
		return
	end
	lane_id_s = act:match("^move_lane_right:(%d+)$")
	if lane_id_s then
		local lane_id = tonumber(lane_id_s)
		local index = if lane_id then find_lane_by_id(state, lane_id) else nil
		if index and index < #state.lanes then
			remember(state)
			swap_lanes(state, index, index + 1)
			write_board(state, cx)
		end
		return
	end
	lane_id_s = act:match("^done_lane:(%d+)$")
	if lane_id_s then
		local lane_id = tonumber(lane_id_s)
		if lane_id then
			local _, lane = find_lane_by_id(state, lane_id)
			if lane and lane.title:lower() ~= "done" then
				remember(state)
				lane.done = if checked ~= nil then checked else not lane.done
				write_board(state, cx)
			end
		end
		return
	end
	lane_id_s = act:match("^delete_lane:(%d+)$")
	if lane_id_s then
		local lane_id = tonumber(lane_id_s)
		if lane_id then
			local _, lane = find_lane_by_id(state, lane_id)
			if lane then
				close_modal(state, cx)
				state.modal = { kind = "confirm_delete_lane", lane_id = lane_id }
			end
		end
		return
	end
	lane_id_s = act:match("^confirm_delete_lane:(%d+)$")
	if lane_id_s then
		local lane_id = tonumber(lane_id_s)
		if not lane_id then
			return
		end
		local index, lane = find_lane_by_id(state, lane_id)
		if lane and index then
			remember(state)
			local carried: { string } = {}
			for anchor = 0, #lane.cards do
				for _, line in ipairs(lane.gaps[anchor] or {}) do
					if trim(line) ~= DONE_MARKER then
						table.insert(carried, line)
					end
				end
			end
			if #carried > 0 then
				if index > 1 then
					local previous = state.lanes[index - 1]
					local anchor = #previous.cards
					local bucket = previous.gaps[anchor] or {}
					for _, line in ipairs(carried) do
						table.insert(bucket, line)
					end
					previous.gaps[anchor] = bucket
				else
					for _, line in ipairs(carried) do
						table.insert(state.preamble, line)
					end
				end
			end
			close_modal(state, cx)
			table.remove(state.lanes, index)
			if state.selected then
				if state.selected.lane == index then
					state.selected = nil
				elseif state.selected.lane > index then
					state.selected.lane -= 1
				end
			end
			if state.editing then
				if state.editing.lane == index then
					clear_editing(state, cx)
				elseif state.editing.lane > index then
					state.editing.lane -= 1
				end
			end
			write_board(state, cx)
			cx:toast("info", "Lane deleted", "Press " .. undo_hint() .. " to undo")
		else
			close_modal(state, cx)
		end
		return
	end
end

local function pane_running(pane: number): boolean
	for _, p in tern.pane.list() do
		if p.pane == pane then
			return true
		end
	end
	return false
end

local function start_sync_loop(state: State, cx: BlockCx)
	local pane = cx.pane
	local function tick()
		active_timers[pane] = nil
		if state.stopped or not pane_running(pane) then
			return
		end
		if not state.conflict and state.editing == nil and is_absolute_path(state.path) then
			if state.file_missing then
				if tern.fs.exists(state.path) then
					local ok, current = pcall(tern.fs.read, state.path, MAX_BOARD_BYTES)
					if ok and type(current) == "string" then
						if serialize(state) == "" then
							apply_doc(state, parse(current), current, true)
							state.undo, state.redo = {}, {}
							state.error = nil
							publish_summary(state)
							cx:render()
						else
							set_conflict(
								state,
								cx,
								current,
								"The file was created on disk. Reload from disk, inspect the diff, or overwrite."
							)
							cx:render()
						end
					end
				end
			else
				local ok, current = pcall(tern.fs.read, state.path, MAX_BOARD_BYTES)
				if ok and type(current) == "string" and current ~= state.disk_text then
					local hash = tern.sha256(current)
					if state.disk_hash ~= nil and hash ~= state.disk_hash then
						local local_text = serialize(state)
						if local_text == state.clean_text then
							apply_doc(state, parse(current), current, true)
							state.undo, state.redo = {}, {}
							state.error = nil
							publish_summary(state)
							cx:render()
						else
							set_conflict(
								state,
								cx,
								current,
								"The file changed on disk. Reload from disk, inspect the diff, or overwrite."
							)
							cx:render()
						end
					end
				end
			end
		end
		if not state.stopped and pane_running(pane) then
			active_timers[pane] = tern.timer(SYNC_INTERVAL_MS, tick)
		end
	end
	if active_timers[pane] then
		pcall(function()
			active_timers[pane]:cancel()
		end)
	end
	active_timers[pane] = tern.timer(SYNC_INTERVAL_MS, tick)
end

local function fallback_base_dir(cx: BlockCx): string?
	if cx.cwd and cx.cwd ~= "" then
		return cx.cwd
	end
	local home = tern.getenv("HOME") or tern.getenv("USERPROFILE")
	if home and home ~= "" then
		return home
	end
	local drive = tern.getenv("HOMEDRIVE")
	local homepath = tern.getenv("HOMEPATH")
	if drive and homepath and drive ~= "" and homepath ~= "" then
		return drive .. homepath
	end
	return nil
end

local function resolve_board_path(cx: BlockCx, raw: string?): (string, string?)
	local chosen = if raw and trim(raw) ~= "" then trim(raw) else "TODO.md"
	if chosen == "~" or chosen:sub(1, 2) == "~/" or chosen:sub(1, 2) == "~\\" then
		local home = tern.getenv("HOME") or tern.getenv("USERPROFILE")
		if home and home ~= "" then
			chosen = if chosen == "~" then join(home, "TODO.md") else join(home, chosen:sub(3))
		end
	end
	if is_absolute_path(chosen) then
		return chosen, nil
	end
	local base = fallback_base_dir(cx)
	if base and is_absolute_path(base) then
		return join(base, chosen), nil
	end
	return chosen, "Unable to resolve relative board path without a working directory or home folder."
end

local function matches_char(key: Key, ch: string): boolean
	return key.text == ch or (not key.shift and key.name == ch)
end

tern.block.define("board", {
	features = { "edit", "undo" },
	font = "sans",

	init = function(cx: BlockCx, args: { string }, saved: any): State
		local saved_path = if type(saved) == "table" and type(saved.path) == "string" then saved.path else nil
		local path, path_err = resolve_board_path(cx, args[1] or saved_path)
		local doc: Doc? = nil
		local text: string? = nil
		local err: string? = path_err
		local missing = false
		if path_err == nil then
			doc, text, err, missing = read_board(path)
		end
		if doc == nil then
			doc = { lanes = {}, preamble = {}, newline = "\n", final_newline = true }
		end
		local saved_view: "board" | "list" = "board"
		local saved_hide_done = false
		local saved_folded: { [string]: boolean } = {}
		if type(saved) == "table" then
			if saved.view == "list" or saved.view == "board" then
				saved_view = saved.view
			end
			if type(saved.hide_done) == "boolean" then
				saved_hide_done = saved.hide_done
			end
			if type(saved.folded) == "table" then
				for slug, flag in saved.folded do
					if type(slug) == "string" and flag == true then
						saved_folded[slug] = true
					end
				end
			end
		end
		local state: State = {
			pane = cx.pane,
			path = path,
			lanes = doc.lanes,
			preamble = doc.preamble,
			newline = doc.newline,
			final_newline = doc.final_newline,
			file_missing = missing,
			disk_text = text,
			disk_hash = if text then tern.sha256(text) else nil,
			conflict = false,
			conflict_disk_text = nil,
			cols = cx.cols,
			filter = "",
			filter_cursor = 0,
			filter_undo = {},
			hide_done = saved_hide_done,
			view = saved_view,
			last_rendered_view = nil,
			folded = saved_folded,
			editing = nil,
			focus = nil,
			selected = nil,
			modal = { kind = "none" },
			undo = {},
			redo = {},
			error = err,
			stopped = false,
			clean_text = "",
		}
		state.clean_text = serialize(state)
		publish_summary(state)
		start_sync_loop(state, cx)
		return state
	end,

	title = function(state: State): string?
		return basename(clean_display_path(state.path)) .. " · Flow Board"
	end,

	resize = function(state: State, cols: number, _rows: number, _cx: BlockCx)
		state.cols = cols
	end,

	view = function(state: State, cx: BlockCx): BlockView
		return build_view(state, cx)
	end,

	key = function(state: State, key: Key, cx: BlockCx): boolean?
		if state.focus == "filter" then
			return edit_key(state, "filter", key, cx)
		end
		if state.focus == "editor" then
			return edit_key(state, "editor", key, cx)
		end
		if state.focus == "subtask" then
			return edit_key(state, "subtask", key, cx)
		end
		if state.modal.kind == "diff" or state.modal.kind == "confirm_delete_lane" or state.modal.kind == "shortcuts" then
			if key.name == "escape" then
				close_modal(state, cx)
				return true
			end
			if state.modal.kind == "shortcuts" and not key.ctrl and not key.meta and not key.alt and (key.text == "?" or key.name == "?") then
				close_modal(state, cx)
				return true
			end
			return false
		end

		local no_mod = not key.ctrl and not key.meta and not key.alt
		local primary_mod = (key.ctrl or key.meta) and not key.alt
		if primary_mod and key.name == "z" then
			if key.shift then
				redo(state, cx)
			else
				undo(state, cx)
			end
			return true
		end
		if primary_mod and not key.shift and key.name == "y" then
			redo(state, cx)
			return true
		end
		if no_mod and key.shift and key.name == "x" then
			state.hide_done = not state.hide_done
			return true
		end
		if no_mod and matches_char(key, "/") then
			state.focus = "filter"
			cx:frame({ { "focus", FILTER_NODE_ID } })
			return true
		end
		if no_mod and matches_char(key, "v") then
			state.view = if state.view == "board" then "list" else "board"
			return true
		end
		if no_mod and (key.text == "?" or key.name == "?") then
			close_modal(state, cx)
			state.modal = { kind = "shortcuts" }
			return true
		end
		if no_mod and matches_char(key, "n") then
			local lane_index = if state.selected then state.selected.lane else 1
			local lane = state.lanes[lane_index]
			if lane == nil then
				return false
			end
			start_card_edit(state, cx, lane_index, nil, #lane.cards + 1)
			return true
		end
		if no_mod and matches_char(key, "o") then
			local lane_index = if state.selected then state.selected.lane else 1
			local lane = state.lanes[lane_index]
			if lane == nil then
				return false
			end
			local at = if state.selected then state.selected.card + 1 else #lane.cards + 1
			start_card_edit(state, cx, lane_index, nil, at)
			return true
		end
		if no_mod and (matches_char(key, "[") or matches_char(key, "]")) then
			local lane, card, card_index = selected_card(state)
			if lane and card and card_index and state.selected then
				local target_idx = if matches_char(key, "[") then card_index - 1 else card_index + 1
				if target_idx >= 1 and target_idx <= #lane.cards then
					move_card_to_lane(state, state.selected.lane, card_index, state.selected.lane, target_idx, cx)
					return true
				end
			end
			return false
		end
		if no_mod and key.shift and (key.name == "left" or key.name == "right") then
			local lane, card, card_index = selected_card(state)
			if lane and card and card_index and state.selected then
				local target_lane = if key.name == "left" then state.selected.lane - 1 else state.selected.lane + 1
				if target_lane >= 1 and target_lane <= #state.lanes then
					move_card_to_lane(state, state.selected.lane, card_index, target_lane, nil, cx)
					return true
				end
			end
			return false
		end
		if (no_mod and matches_char(key, "i")) or (no_mod and key.shift and key.name == "enter") then
			local _, card = selected_card(state)
			if card then
				if inspected_card_id(state) == card.id then
					close_modal(state, cx)
				else
					open_inspector(state, card.id)
				end
				return true
			end
			return false
		end
		if no_mod and not key.shift and key.name == "space" then
			local lane, card, card_index = selected_card(state)
			if lane and card and card_index and state.selected then
				toggle_card(state, state.selected.lane, card_index, not card.done, cx)
				return true
			end
		end
		if no_mod and not key.shift and key.name == "enter" then
			local lane, card, card_index = selected_card(state)
			if lane and card and card_index and state.selected then
				if state.modal.kind == "inspector" then
					close_modal(state, cx)
				end
				start_card_edit(state, cx, state.selected.lane, card_index, nil)
				return true
			end
		end
		if no_mod and not key.shift and (key.name == "up" or key.name == "down" or key.name == "left" or key.name == "right") then
			move_selection(state, key.name)
			if state.modal.kind == "inspector" then
				local _, card = selected_card(state)
				if card then
					open_inspector(state, card.id)
				end
			end
			return true
		end
		if no_mod and key.name == "escape" then
			if state.modal.kind ~= "none" then
				close_modal(state, cx)
				return true
			end
			if state.filter ~= "" then
				state.filter = ""
				state.filter_cursor = 0
				return true
			end
			if state.selected ~= nil then
				state.selected = nil
				return true
			end
			return false
		end
		if no_mod and key.name == "delete" then
			local lane, card, card_index = selected_card(state)
			if lane and card and card_index and state.selected then
				delete_card_at(state, state.selected.lane, card_index, cx)
				return true
			end
		end
		return false
	end,

	event = function(state: State, event: UiEvent, cx: BlockCx)
		if event.ev == "action" then
			local had_editor = state.focus == "editor"
			local act = tostring(event.act or "")
			if state.focus == "filter" and act ~= "clear" and act ~= "viewport" and act ~= "reload_external" then
				state.focus = nil
				cx:frame({ { "focus", tern.json.null } })
			end
			if state.focus == "subtask" and act ~= "add_subtask" and act ~= "viewport" and act ~= "reload_external" then
				state.focus = nil
				cx:frame({ { "focus", tern.json.null } })
			end
			handle_action(state, event, cx)
			if had_editor and state.focus ~= "editor" then
				cx:frame({ { "focus", tern.json.null } })
			end
			return
		end
		if event.ev == "change" then
			local name = tostring(event.name or "")
			local card_id = name:match("^toggle:(%d+)$")
			if card_id then
				if state.editing then
					commit_editor(state, cx)
				end
				local id = tonumber(card_id)
				if id then
					local l, c = find_card_by_id(state, id)
					if l and c then
						toggle_card(state, l, c, event.checked == true, cx)
					end
				end
				return
			end
			local sub_card, sub_line = name:match("^subtask:(%d+):(%d+)$")
			if sub_card and sub_line then
				if state.editing then
					commit_editor(state, cx)
				end
				local cid = tonumber(sub_card)
				local line_idx = tonumber(sub_line)
				if cid and line_idx then
					toggle_subtask(state, cid, line_idx, event.checked == true, cx)
				end
			end
			return
		end
		if event.ev == "select" then
			if event.item == "board" or event.item == "list" then
				if state.editing then
					commit_editor(state, cx)
					cx:frame({ { "focus", tern.json.null } })
				end
				state.view = event.item
			end
			return
		end
		if event.ev == "focus" then
			local id = tostring(event.id or "")
			if id:match("%.filter$") then
				if state.editing then
					commit_editor(state, cx)
				end
				state.focus = "filter"
			elseif id:match("%.card%-editor$") or id:match("%.lane%-editor$") then
				state.focus = "editor"
			elseif id:match("%.subtask%-input$") and state.modal.kind == "inspector" then
				if state.editing then
					commit_editor(state, cx)
				end
				state.focus = "subtask"
			else
				state.focus = nil
			end
			cx:frame({ { "focus", event.id or tern.json.null } })
			return
		end
		if event.ev == "edit" then
			local id = tostring(event.id or "")
			local is_filter = id:match("%.filter$") ~= nil
			local is_subtask = id:match("%.subtask%-input$") ~= nil
			local modal = state.modal
			local current = ""
			if is_filter then
				current = state.filter
			elseif is_subtask and modal.kind == "inspector" then
				current = modal.subtask_draft
			elseif state.editing then
				current = state.editing.text
			end
			local len = tonumber(event.len)
			if len ~= nil and len ~= utf16_len(current) then
				return
			end
			local from = tonumber(event.from) or 0
			local to = tonumber(event.to) or from
			local insert = (tostring(event.text or ""):gsub("[\r\n]+", " "))
			local cursor = tonumber(event.cursor) or from
			local changed = from ~= to or insert ~= ""
			if is_filter then
				if changed then
					push_edit_snapshot(state.filter_undo, state.filter, state.filter_cursor)
				end
				state.filter = splice16(state.filter, from, to, insert)
				state.filter_cursor = cursor
			elseif is_subtask and modal.kind == "inspector" then
				if changed then
					push_edit_snapshot(modal.subtask_undo, modal.subtask_draft, modal.subtask_cursor)
				end
				modal.subtask_draft = splice16(modal.subtask_draft, from, to, insert)
				modal.subtask_cursor = cursor
			elseif state.editing then
				if changed then
					push_edit_snapshot(state.editing.undo_stack, state.editing.text, state.editing.cursor)
				end
				state.editing.text = splice16(state.editing.text, from, to, insert)
				state.editing.cursor = cursor
			end
			return
		end
		if event.ev == "undo" then
			local id = tostring(event.id or "")
			if id:match("%.filter$") or state.focus == "filter" then
				local prev = table.remove(state.filter_undo)
				if prev then
					state.filter = prev.text
					state.filter_cursor = prev.cursor
				end
				return
			end
			if id:match("%.subtask%-input$") or state.focus == "subtask" then
				local modal = state.modal
				if modal.kind == "inspector" then
					local prev = table.remove(modal.subtask_undo)
					if prev then
						modal.subtask_draft = prev.text
						modal.subtask_cursor = prev.cursor
					end
				end
				return
			end
			if state.editing ~= nil then
				local prev = table.remove(state.editing.undo_stack)
				if prev then
					state.editing.text = prev.text
					state.editing.cursor = prev.cursor
				elseif state.editing.kind == "lane" and state.editing.new_lane then
					cancel_editor(state, cx)
				end
				return
			end
			undo(state, cx)
		end
	end,

	save = function(state: State)
		return {
			path = state.path,
			view = state.view,
			hide_done = state.hide_done,
			folded = state.folded,
		}
	end,

	unmount = function(state: State, _cx: BlockCx)
		state.stopped = true
		local handle = active_timers[state.pane]
		if handle then
			pcall(function()
				handle:cancel()
			end)
			active_timers[state.pane] = nil
		end
	end,
})
