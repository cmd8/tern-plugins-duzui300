--!strict

local netease = require("./netease")
local ui = tern.ui

type PlayerState = netease.PlayerState
type Snapshot = netease.Snapshot

type MetaEntry = {
	album: string?,
	duration: number?,
	art_url: string?,
	song_id: number?,
	search_state: "loading" | "ok" | "failed" | "empty",
	search_at: number,
	detail_state: "none" | "loading" | "ok" | "failed",
	detail_at: number,
	art_state: "none" | "loading" | "ok" | "failed",
	art_at: number,
	touched: number,
}

type LyricLine = {
	text: string,
	trans: string?,
}

type LyricEntry = {
	state: "loading" | "ok" | "empty" | "failed",
	lines: { LyricLine },
	err: string?,
	at: number,
	touched: number,
}

type Block = {
	context: BlockCx,
	cols: number,
	rows: number,
	blob_hash: string?,
	blob: string?,
	lyrics_open: boolean,
}

type PendingAck = {
	pane: number?,
	on_done: ((ok: boolean, err: string?) -> ())?,
}

local VOLUME_STEP = 5
local OPTIMISTIC_MS = 2500
local FLASH_MS = 3000
local META_TTL_S = 6 * 3600
local RETRY_COOLDOWN_S = 20
local META_CACHE_MAX = 64
local LYRIC_CACHE_MAX = 32
local PEAK_HISTORY_MAX = 48
local STDERR_BUFFER_MAX = 8
local CHROME_PEAK_THROTTLE_MS = 500
local HTTP_HEADERS = {
	["User-Agent"] = "Mozilla/5.0",
	["Referer"] = "https://music.163.com/",
}

local blocks: { [number]: Block } = {}
local current_state: PlayerState? = nil
local helper_problem: string? = nil
local helper_child: Child? = nil
local helper_starting = false
local unloading = false
local restart_attempts = 0
local restart_timer: TimerHandle? = nil
local flash_timer: TimerHandle? = nil
local optimistic_timer: TimerHandle? = nil
local meta_retry_timer: TimerHandle? = nil

local art: { key: string?, hash: string?, bytes: string?, mime: string? } = {}
local meta_cache: { [string]: MetaEntry } = {}
local lyric_cache: { [number]: LyricEntry } = {}
local lru_tick = 0

local optimistic: { [string]: { value: any, expires: number } } = {}
local flash: { text: string, expires: number }? = nil
local pending_acks: { [string]: PendingAck } = {}
local cmd_seq = 0

local peak_history: { number } = {}
local last_snapshot_sig = ""
local last_ui_sig = ""
local last_chrome_refresh_ms = -10000

local function next_lru(): number
	lru_tick += 1
	return lru_tick
end

local function trim(text: string): string
	return string.match(text, "^%s*(.-)%s*$") or ""
end

local function enc(text: string): string
	return (string.gsub(text, "[^%w%-%._~]", function(ch: string): string
		return string.format("%%%02X", string.byte(ch))
	end))
end

local CJK_PUNCT = {
	"（", "）", "【", "】", "「", "」", "『", "』", "《", "》",
	"、", "，", "。", "：", "；", "！", "？", "·", "—", "～",
	"　", "‘", "’", "“", "”",
}

local function norm(text: string): string
	local s = string.lower(text)
	for _, mark in CJK_PUNCT do
		s = string.gsub(s, mark, "")
	end
	s = string.gsub(s, "[%s%p]", "")
	return s
end

local function split_artists(text: string): { string }
	local out: { string } = {}
	local normalized = string.gsub(text, "、", "/")
	normalized = string.gsub(normalized, "[&,;]", "/")
	for part in string.gmatch(normalized, "[^/]+") do
		local token = norm(part)
		if token ~= "" then
			table.insert(out, token)
		end
	end
	return out
end

local function detect_image_mime(bytes: string): string?
	if #bytes < 12 then
		return nil
	end
	if string.sub(bytes, 1, 2) == "\xFF\xD8" then
		return "image/jpeg"
	end
	if string.sub(bytes, 1, 8) == "\x89PNG\r\n\x1A\n" then
		return "image/png"
	end
	if string.sub(bytes, 1, 4) == "RIFF" and string.sub(bytes, 9, 12) == "WEBP" then
		return "image/webp"
	end
	return nil
end

local function with(node: Node, props: { [string]: any }): Node
	local merged: { [string]: any } = node.p or {}
	for name, prop in props do
		merged[name] = prop
	end
	node.p = merged
	return node
end

local function prune_dead_blocks()
	local live: { [number]: boolean } = {}
	for _, pane in tern.pane.list() do
		live[pane.pane] = true
	end
	for pane in blocks do
		if not live[pane] then
			blocks[pane] = nil
		end
	end
end

local function render_all()
	prune_dead_blocks()
	for _, block in blocks do
		block.context:render()
	end
end

local function opt_value(field: string, actual: any): any
	local pending = optimistic[field]
	if pending == nil then
		return actual
	end
	if tern.now() > pending.expires or pending.value == actual then
		optimistic[field] = nil
		return actual
	end
	return pending.value
end

local function effective_playing(): boolean
	local actual = if current_state then current_state.playing else false
	return opt_value("playing", actual) == true
end

local function effective_volume(): number?
	local actual = if current_state then current_state.volume else nil
	return opt_value("volume", actual)
end

local function effective_muted(): boolean?
	local actual = if current_state then current_state.muted else nil
	return opt_value("muted", actual)
end

local function set_optimistic(field: string, expected: any, duration_ms: number?)
	local ttl = duration_ms or OPTIMISTIC_MS
	optimistic[field] = { value = expected, expires = tern.now() + ttl }
	if optimistic_timer then
		optimistic_timer:cancel()
	end
	optimistic_timer = tern.timer(ttl + 50, function()
		optimistic_timer = nil
		local now = tern.now()
		local expired_any = false
		for k, entry in optimistic do
			if now >= entry.expires then
				optimistic[k] = nil
				expired_any = true
			end
		end
		if expired_any then
			render_all()
			tern.chrome.refresh()
		end
	end)
end

local function set_flash(text: string)
	flash = { text = text, expires = tern.now() + FLASH_MS }
	if flash_timer then
		flash_timer:cancel()
	end
	flash_timer = tern.timer(FLASH_MS + 50, function()
		flash_timer = nil
		if flash and tern.now() >= flash.expires then
			flash = nil
			render_all()
		end
	end)
end

local function evict_meta_lru()
	local count = 0
	for _ in meta_cache do
		count += 1
	end
	while count > META_CACHE_MAX do
		local oldest_key: string? = nil
		local oldest_tick = math.huge
		for k, entry in meta_cache do
			if entry.touched < oldest_tick then
				oldest_tick = entry.touched
				oldest_key = k
			end
		end
		if oldest_key then
			meta_cache[oldest_key] = nil
			count -= 1
		else
			break
		end
	end
end

local function evict_lyric_lru()
	local count = 0
	for _ in lyric_cache do
		count += 1
	end
	while count > LYRIC_CACHE_MAX do
		local oldest_id: number? = nil
		local oldest_tick = math.huge
		for id, entry in lyric_cache do
			if entry.touched < oldest_tick then
				oldest_tick = entry.touched
				oldest_id = id
			end
		end
		if oldest_id then
			lyric_cache[oldest_id] = nil
			count -= 1
		else
			break
		end
	end
end

local function save_meta_kv()
	local serialized: { [string]: any } = {}
	local keys: { { key: string, touched: number } } = {}
	for k, entry in meta_cache do
		if entry.search_state == "ok" and entry.song_id then
			table.insert(keys, { key = k, touched = entry.touched })
		end
	end
	table.sort(keys, function(a, b)
		return a.touched > b.touched
	end)
	local limit = math.min(#keys, META_CACHE_MAX)
	for i = 1, limit do
		local k = keys[i].key
		local entry = meta_cache[k]
		serialized[k] = {
			song_id = entry.song_id,
			album = entry.album,
			duration = entry.duration,
			art_url = entry.art_url,
			at = entry.search_at,
		}
	end
	pcall(tern.kv.set, netease.KV_META_CACHE, serialized)
end

local function load_meta_kv()
	local ok, raw = pcall(tern.kv.get, netease.KV_META_CACHE)
	if not ok or type(raw) ~= "table" then
		return
	end
	local now = os.time()
	for track, item in raw do
		if type(track) == "string" and type(item) == "table" and type(item.song_id) == "number" then
			local at = if type(item.at) == "number" then item.at else now
			if now - at <= META_TTL_S then
				meta_cache[track] = {
					song_id = item.song_id,
					album = if type(item.album) == "string" then item.album else nil,
					duration = if type(item.duration) == "number" then item.duration else nil,
					art_url = if type(item.art_url) == "string" then item.art_url else nil,
					search_state = "ok",
					search_at = at,
					detail_state = if type(item.art_url) == "string" and item.art_url ~= "" then "ok" else "none",
					detail_at = at,
					art_state = "none",
					art_at = 0,
					touched = next_lru(),
				}
			end
		end
	end
	evict_meta_lru()
end

local function meta_for_track(track: string): MetaEntry?
	if track == "" then
		return nil
	end
	local entry = meta_cache[track]
	if not entry then
		return nil
	end
	if entry.search_state ~= "loading" and os.time() - entry.search_at > META_TTL_S then
		meta_cache[track] = nil
		return nil
	end
	entry.touched = next_lru()
	return entry
end

local function share_art()
	if not art.bytes or not art.hash then
		return
	end
	prune_dead_blocks()
	for _, block in blocks do
		if block.blob_hash ~= art.hash then
			block.blob = block.context:blob(art.bytes :: string, art.mime or "image/jpeg")
			block.blob_hash = art.hash
		end
	end
end

local function publish_snapshot()
	local s = current_state
	local entry = if s then meta_for_track(s.track) else nil
	local running = if s then s.running else false
	local playing = if running then effective_playing() else false
	local title = if s then s.title else ""
	local artist = if s then s.artist else ""
	local vol = effective_volume()
	local muted = effective_muted()
	local album = if entry then entry.album else nil
	local duration = if entry then entry.duration else nil
	local song_id = if entry then entry.song_id else nil

	local sig = table.concat({
		tostring(running),
		tostring(playing),
		title,
		artist,
		tostring(vol),
		tostring(muted),
		tostring(album or ""),
		tostring(duration or ""),
		tostring(song_id or ""),
	}, "|")
	if sig == last_snapshot_sig then
		return
	end
	last_snapshot_sig = sig

	local snap: Snapshot = {
		running = running,
		playing = playing,
		title = title,
		artist = artist,
		album = album,
		duration = duration,
		song_id = song_id,
		volume = vol,
		muted = muted,
		updated_at = os.time(),
	}
	netease.write_snapshot(snap)
end

local function parse_lrc(raw: string): { { ms: number, text: string } }
	local timed: { { ms: number, text: string } } = {}
	local order = 0
	for raw_line in string.gmatch(raw, "[^\r\n]+") do
		local stamps: { number } = {}
		local rest = raw_line
		while true do
			local mins, secs, frac, tail = string.match(rest, "^%[(%d+):(%d+)%.?(%d*)%](.*)$")
			if not mins then
				break
			end
			local m = tonumber(mins) or 0
			local s = tonumber(secs) or 0
			local f = 0
			if frac and frac ~= "" then
				if #frac == 1 then
					f = (tonumber(frac) or 0) * 100
				elseif #frac == 2 then
					f = (tonumber(frac) or 0) * 10
				else
					f = tonumber(string.sub(frac, 1, 3)) or 0
				end
			end
			table.insert(stamps, m * 60000 + s * 1000 + f)
			rest = tail
		end
		local text = trim(rest)
		if #stamps > 0 and text ~= "" then
			for _, ms in stamps do
				order += 1
				table.insert(timed, { ms = ms * 1000 + (order % 1000), text = text })
			end
		end
	end
	table.sort(timed, function(a, b)
		return a.ms < b.ms
	end)
	local out: { { ms: number, text: string } } = {}
	for _, row in timed do
		table.insert(out, { ms = row.ms // 1000, text = row.text })
	end
	return out
end

local function merge_lyrics(main_raw: string?, trans_raw: string?): { LyricLine }
	if not main_raw or trim(main_raw) == "" then
		return {}
	end
	local main_lines = parse_lrc(main_raw)
	if #main_lines == 0 then
		local plain: { LyricLine } = {}
		for line in string.gmatch(main_raw, "[^\r\n]+") do
			local cleaned = trim(string.gsub(line, "^%[[^%]]*%]", ""))
			if cleaned ~= "" then
				table.insert(plain, { text = cleaned })
			end
		end
		return plain
	end

	local trans_by_ms: { [number]: string } = {}
	if trans_raw and trim(trans_raw) ~= "" then
		for _, row in parse_lrc(trans_raw) do
			trans_by_ms[row.ms] = row.text
		end
	end

	local out: { LyricLine } = {}
	for _, row in main_lines do
		local trans = trans_by_ms[row.ms]
		if trans == row.text then
			trans = nil
		end
		table.insert(out, { text = row.text, trans = trans })
	end
	return out
end

local function ensure_lyrics(song_id: number, force: boolean?)
	local existing = lyric_cache[song_id]
	local now = os.time()
	if existing and not force then
		existing.touched = next_lru()
		if existing.state == "loading" or existing.state == "ok" or existing.state == "empty" then
			return
		end
		if existing.state == "failed" and now - existing.at < RETRY_COOLDOWN_S then
			return
		end
	end

	lyric_cache[song_id] = {
		state = "loading",
		lines = {},
		err = nil,
		at = now,
		touched = next_lru(),
	}
	evict_lyric_lru()
	render_all()

	tern.fetch(
		"https://music.163.com/api/song/lyric?id=" .. tostring(math.floor(song_id)) .. "&lv=1&tv=-1",
		{ headers = HTTP_HEADERS, timeout_ms = 12000 },
		function(res: FetchResult, _)
			if res.error or res.status ~= 200 or res.body == "" then
				lyric_cache[song_id] = {
					state = "failed",
					lines = {},
					err = res.error or ("HTTP " .. tostring(res.status)),
					at = os.time(),
					touched = next_lru(),
				}
				render_all()
				return
			end
			local ok, body = pcall(tern.json.decode, res.body)
			if not ok or type(body) ~= "table" then
				lyric_cache[song_id] = {
					state = "failed",
					lines = {},
					err = "Invalid lyrics response",
					at = os.time(),
					touched = next_lru(),
				}
				render_all()
				return
			end
			local lrc_text = if type(body.lrc) == "table" and type(body.lrc.lyric) == "string" then body.lrc.lyric else nil
			local trans_text = if type(body.tlyric) == "table" and type(body.tlyric.lyric) == "string" then body.tlyric.lyric else nil
			local lines = merge_lyrics(lrc_text, trans_text)
			lyric_cache[song_id] = {
				state = if #lines > 0 then "ok" else "empty",
				lines = lines,
				err = nil,
				at = os.time(),
				touched = next_lru(),
			}
			evict_lyric_lru()
			render_all()
		end
	)
end

local ensure_meta: (player: PlayerState) -> ()

local function schedule_meta_retry()
	if meta_retry_timer or unloading then
		return
	end
	meta_retry_timer = tern.timer((RETRY_COOLDOWN_S + 1) * 1000, function()
		meta_retry_timer = nil
		if current_state and current_state.running and current_state.track ~= "" then
			ensure_meta(current_state)
		end
	end)
end

local function fetch_cover(track: string, entry: MetaEntry)
	local url = entry.art_url
	if not url or url == "" then
		return
	end
	local now = os.time()
	if entry.art_state == "loading" then
		return
	end
	if entry.art_state == "ok" and art.key == track and art.bytes then
		share_art()
		return
	end
	if entry.art_state == "failed" and now - entry.art_at < RETRY_COOLDOWN_S then
		return
	end

	entry.art_state = "loading"
	entry.art_at = now
	tern.fetch(url .. "?param=512y512", { headers = HTTP_HEADERS, timeout_ms = 20000 }, function(image: FetchResult, _)
		local current = meta_cache[track]
		if not current then
			return
		end
		local mime = if not image.error and image.status == 200 then detect_image_mime(image.body) else nil
		if not mime then
			current.art_state = "failed"
			current.art_at = os.time()
			schedule_meta_retry()
			return
		end
		current.art_state = "ok"
		current.art_at = os.time()
		if current_state == nil or current_state.track ~= track then
			return
		end
		local hash = string.sub(tern.sha256(image.body), 1, 16)
		art = { key = track, hash = hash, bytes = image.body, mime = mime }
		share_art()
		render_all()
	end)
end

local function fetch_detail(track: string, entry: MetaEntry)
	local song_id = entry.song_id
	if type(song_id) ~= "number" then
		return
	end
	local now = os.time()
	if entry.detail_state == "loading" or entry.detail_state == "ok" then
		return
	end
	if entry.detail_state == "failed" and now - entry.detail_at < RETRY_COOLDOWN_S then
		return
	end

	entry.detail_state = "loading"
	entry.detail_at = now
	tern.fetch(
		"https://music.163.com/api/v3/song/detail?c=" .. enc('[{"id":' .. tostring(math.floor(song_id)) .. "}]"),
		{ headers = HTTP_HEADERS, timeout_ms = 15000 },
		function(detail: FetchResult, _)
			local current = meta_cache[track]
			if not current then
				return
			end
			if detail.error or detail.status ~= 200 or detail.body == "" then
				current.detail_state = "failed"
				current.detail_at = os.time()
				schedule_meta_retry()
				return
			end
			local ok, body = pcall(tern.json.decode, detail.body)
			local song = if ok and type(body) == "table" and type(body.songs) == "table" then body.songs[1] else nil
			if type(song) ~= "table" then
				current.detail_state = "failed"
				current.detail_at = os.time()
				schedule_meta_retry()
				return
			end
			local album = song.al
			if type(album) == "table" then
				if type(album.name) == "string" and album.name ~= "" then
					current.album = album.name
				end
				if type(album.picUrl) == "string" and album.picUrl ~= "" then
					current.art_url = album.picUrl
				end
			end
			if type(song.dt) == "number" then
				current.duration = song.dt
			end
			current.detail_state = "ok"
			current.detail_at = os.time()
			current.touched = next_lru()
			save_meta_kv()
			publish_snapshot()
			tern.chrome.refresh()
			render_all()
			if current_state and current_state.track == track then
				fetch_cover(track, current)
			end
		end
	)
end

local function score_candidate(song: { [string]: any }, wanted_title: string, wanted_artists: { string }, wanted_artist_joined: string): number
	local score = 0
	local cand_title = norm(if type(song.name) == "string" then song.name else "")
	if cand_title ~= "" and wanted_title ~= "" then
		if cand_title == wanted_title then
			score += 100
		elseif string.find(cand_title, wanted_title, 1, true) then
			score += 40
		elseif string.find(wanted_title, cand_title, 1, true) then
			score += 30
		end
	end

	local cand_artists: { string } = {}
	local raw_artists = song.artists or song.ar
	if type(raw_artists) == "table" then
		for _, a in raw_artists do
			if type(a) == "table" and type(a.name) == "string" then
				local token = norm(a.name)
				if token ~= "" then
					table.insert(cand_artists, token)
				end
			end
		end
	end

	if #wanted_artists > 0 and #cand_artists > 0 then
		local cand_joined = table.concat(cand_artists, "")
		if cand_joined == wanted_artist_joined then
			score += 80
		elseif string.find(cand_joined, wanted_artist_joined, 1, true) or string.find(wanted_artist_joined, cand_joined, 1, true) then
			score += 20
		end
		for _, want in wanted_artists do
			for _, have in cand_artists do
				if want == have then
					score += 30
					break
				end
			end
		end
	end

	return score
end

local function make_meta_entry(state: "loading" | "failed" | "empty", at: number): MetaEntry
	return {
		search_state = state,
		search_at = at,
		detail_state = "none",
		detail_at = 0,
		art_state = "none",
		art_at = 0,
		touched = next_lru(),
	}
end

ensure_meta = function(player: PlayerState)
	local track = player.track
	if track == "" then
		return
	end
	local now = os.time()
	local entry = meta_for_track(track)
	if entry then
		if entry.search_state == "ok" then
			if entry.detail_state ~= "ok" then
				fetch_detail(track, entry)
			else
				fetch_cover(track, entry)
			end
			return
		end
		if entry.search_state == "loading" or entry.search_state == "empty" then
			return
		end
		if entry.search_state == "failed" and now - entry.search_at < RETRY_COOLDOWN_S then
			return
		end
	end

	meta_cache[track] = make_meta_entry("loading", now)
	evict_meta_lru()

	local query = player.title
	if player.artist ~= "" then
		query ..= " " .. player.artist
	end
	tern.fetch(
		"https://music.163.com/api/search/get?type=1&limit=8&s=" .. enc(query),
		{ headers = HTTP_HEADERS, timeout_ms = 15000 },
		function(response: FetchResult, _)
			if response.error or response.status ~= 200 or response.body == "" then
				meta_cache[track] = make_meta_entry("failed", os.time())
				schedule_meta_retry()
				render_all()
				return
			end
			local ok, data = pcall(tern.json.decode, response.body)
			if not ok or type(data) ~= "table" then
				meta_cache[track] = make_meta_entry("failed", os.time())
				schedule_meta_retry()
				render_all()
				return
			end
			local songs = if type(data.result) == "table" then data.result.songs else nil
			if type(songs) ~= "table" or #songs == 0 then
				meta_cache[track] = make_meta_entry("empty", os.time())
				render_all()
				return
			end

			local wanted_title = norm(player.title)
			local wanted_artists = split_artists(player.artist)
			local wanted_artist_joined = table.concat(wanted_artists, "")
			local picked = songs[1]
			local best_score = -1
			for _, song in songs do
				if type(song) == "table" then
					local s = score_candidate(song, wanted_title, wanted_artists, wanted_artist_joined)
					if s > best_score then
						best_score = s
						picked = song
					end
				end
			end

			local album_name = if type(picked.album) == "table" and type(picked.album.name) == "string" then picked.album.name else nil
			local duration = if type(picked.duration) == "number" then picked.duration else nil
			local song_id = if type(picked.id) == "number" then picked.id else nil
			local resolved: MetaEntry = {
				album = album_name,
				duration = duration,
				song_id = song_id,
				art_url = nil,
				search_state = if song_id then "ok" else "empty",
				search_at = os.time(),
				detail_state = "none",
				detail_at = 0,
				art_state = "none",
				art_at = 0,
				touched = next_lru(),
			}
			meta_cache[track] = resolved
			evict_meta_lru()
			save_meta_kv()
			publish_snapshot()
			tern.chrome.refresh()
			render_all()

			if song_id then
				fetch_detail(track, resolved)
				for _, block in blocks do
					if block.lyrics_open and current_state and current_state.track == track then
						ensure_lyrics(song_id, false)
						break
					end
				end
			end
		end
	)
end

local function send_cmd(op: string, value: number?, pane: number?, on_done: ((ok: boolean, err: string?) -> ())?)
	local child = helper_child
	if child then
		cmd_seq += 1
		local id = "c" .. tostring(cmd_seq)
		pending_acks[id] = { pane = pane, on_done = on_done }
		local payload: { [string]: any } = { id = id, op = op }
		if value ~= nil then
			payload.value = value
		end
		local ok, write_err = pcall(function()
			child:write(tern.json.encode(payload) .. "\n")
		end)
		if ok then
			return
		end
		pending_acks[id] = nil
		tern.log.warn("netease helper stdin write failed:", write_err)
	end

	netease.run_cmd(op, value, function(ok: boolean, err: string?)
		if not ok and err and pane then
			local block = blocks[pane]
			if block then
				block.context:toast("error", "NetEase", err)
			end
		end
		if on_done then
			on_done(ok, err)
		end
	end)
end

local function handle_ack(msg: { [string]: any })
	local id = if type(msg.id) == "string" then msg.id else ""
	local pending = pending_acks[id]
	pending_acks[id] = nil
	local ok = msg.ok == true
	local err = if type(msg.error) == "string" and msg.error ~= "" then msg.error else nil
	if not ok and err then
		optimistic = {}
		if pending and pending.pane then
			local block = blocks[pending.pane]
			if block then
				block.context:toast("error", "NetEase", err)
			end
		end
		render_all()
		tern.chrome.refresh()
	end
	if pending and pending.on_done then
		pending.on_done(ok, err)
	end
end

local function record_peak(running: boolean, playing: boolean, peak: number)
	local sample = if running and playing then math.clamp(peak, 0, 1) else 0
	if #peak_history > 0 and sample == 0 and peak_history[#peak_history] == 0 and not playing then
		return
	end
	table.insert(peak_history, sample)
	while #peak_history > PEAK_HISTORY_MAX do
		table.remove(peak_history, 1)
	end
end

local function handle_state(msg: { [string]: any })
	restart_attempts = 0
	helper_problem = nil

	local prev_track = if current_state then current_state.track else ""
	local running = msg.running == true
	local playing = msg.playing == true
	local title = if type(msg.title) == "string" then msg.title else ""
	local artist = if type(msg.artist) == "string" then msg.artist else ""
	local volume = if type(msg.volume) == "number" then msg.volume else nil
	local muted = if type(msg.muted) == "boolean" then msg.muted else nil
	local peak = if type(msg.peak) == "number" then msg.peak else 0
	local prob = if type(msg.problem) == "string" and msg.problem ~= "" then msg.problem else nil
	local track = netease.track_key(title, artist)

	local next_state: PlayerState = {
		running = running,
		playing = playing,
		title = title,
		artist = artist,
		track = track,
		volume = volume,
		muted = muted,
		peak = peak,
		problem = prob,
	}
	current_state = next_state

	if track ~= prev_track then
		optimistic.playing = nil
		if art.key ~= track then
			art = {}
		end
		if track ~= "" then
			ensure_meta(next_state)
			local entry = meta_for_track(track)
			if entry and entry.song_id then
				for _, block in blocks do
					if block.lyrics_open then
						ensure_lyrics(entry.song_id, false)
						break
					end
				end
			end
		end
	elseif track ~= "" then
		share_art()
		if meta_for_track(track) == nil then
			ensure_meta(next_state)
		end
	end

	record_peak(running, playing, peak)
	publish_snapshot()

	local ui_sig = table.concat({
		tostring(running),
		tostring(playing),
		title,
		artist,
		tostring(volume),
		tostring(muted),
		tostring(prob or ""),
	}, "|")

	local ui_changed = ui_sig ~= last_ui_sig
	if ui_changed then
		last_ui_sig = ui_sig
		render_all()
		last_chrome_refresh_ms = tern.now()
		tern.chrome.refresh()
	else
		local now_ms = tern.now()
		if playing and now_ms - last_chrome_refresh_ms >= CHROME_PEAK_THROTTLE_MS then
			last_chrome_refresh_ms = now_ms
			tern.chrome.refresh()
		end
	end
end

local function fail_pending_acks(err: string, notify_panes: boolean)
	local inflight = pending_acks
	pending_acks = {}
	optimistic = {}
	if optimistic_timer then
		optimistic_timer:cancel()
		optimistic_timer = nil
	end
	for _, pending in inflight do
		if notify_panes and pending.pane then
			local block = blocks[pending.pane]
			if block then
				block.context:toast("error", "NetEase", err)
			end
		end
		if pending.on_done then
			pending.on_done(false, err)
		end
	end
end

local start_helper: () -> ()

local function schedule_restart()
	if unloading or tern.runtime.os ~= "windows" or restart_timer then
		return
	end
	restart_attempts += 1
	local delay_ms = math.min(30000, 1000 * (2 ^ math.min(restart_attempts - 1, 5)))
	restart_timer = tern.timer(delay_ms, function()
		restart_timer = nil
		start_helper()
	end)
end

start_helper = function()
	if unloading or helper_starting or helper_child ~= nil then
		return
	end
	if tern.runtime.os ~= "windows" then
		helper_problem = "NetEase Cloud Music control is only available on Windows."
		render_all()
		tern.chrome.refresh()
		return
	end

	helper_starting = true
	netease.ensure_binary(function(exe: string?, build_err: string?)
		helper_starting = false
		if unloading then
			return
		end
		if not exe then
			helper_problem = build_err or "Could not build NetEase helper."
			render_all()
			tern.chrome.refresh()
			schedule_restart()
			return
		end

		local stderr_lines: { string } = {}
		local child_ref: Child? = nil
		local ok, spawned = pcall(function()
			return tern.process.spawn({ exe, "--stdio" }, {
				split = "lines",
				stdout = function(line: string)
					if line == "" then
						return
					end
					local dec_ok, msg = pcall(tern.json.decode, line)
					if not dec_ok or type(msg) ~= "table" then
						return
					end
					if msg.type == "state" then
						handle_state(msg)
					elseif msg.type == "ack" then
						handle_ack(msg)
					end
				end,
				stderr = function(line: string)
					local cleaned = trim(line)
					if cleaned ~= "" then
						tern.log.warn("netease helper stderr:", cleaned)
						table.insert(stderr_lines, cleaned)
						if #stderr_lines > STDERR_BUFFER_MAX then
							table.remove(stderr_lines, 1)
						end
					end
				end,
				exit = function(res: SpawnExit)
					if child_ref ~= nil and helper_child == child_ref then
						helper_child = nil
					end
					if unloading then
						fail_pending_acks("NetEase helper stopped.", false)
						return
					end
					local detail = table.concat(stderr_lines, "\n")
					local err = "The NetEase helper stopped (exit " .. tostring(res.status) .. ")."
						.. (if detail ~= "" then "\n" .. detail else "")
					helper_problem = err
					fail_pending_acks(err, true)
					render_all()
					tern.chrome.refresh()
					schedule_restart()
				end,
			})
		end)

		if ok and spawned then
			child_ref = spawned
			helper_child = spawned
			helper_problem = nil
		else
			helper_problem = "Could not start the NetEase helper: " .. tostring(spawned)
			render_all()
			tern.chrome.refresh()
			schedule_restart()
		end
	end)
end

local function retry_helper(pane: number?)
	helper_problem = nil
	restart_attempts = 0
	if restart_timer then
		restart_timer:cancel()
		restart_timer = nil
	end
	if helper_child then
		send_cmd("ping", nil, pane)
	else
		start_helper()
	end
end

tern.on("unload", function()
	unloading = true
	if restart_timer then
		restart_timer:cancel()
		restart_timer = nil
	end
	if flash_timer then
		flash_timer:cancel()
		flash_timer = nil
	end
	if optimistic_timer then
		optimistic_timer:cancel()
		optimistic_timer = nil
	end
	if meta_retry_timer then
		meta_retry_timer:cancel()
		meta_retry_timer = nil
	end
	local child = helper_child
	helper_child = nil
	if child then
		pcall(function()
			child:close_stdin()
		end)
		pcall(function()
			child:kill()
		end)
	end
end)

tern.on("process_exit", function(ev: ProcessExitEvent)
	tern.log.debug("netease prior child exited:", ev.pid, ev.status)
	if helper_child and helper_child.pid == ev.pid then
		helper_child = nil
		if unloading then
			fail_pending_acks("NetEase helper stopped.", false)
			return
		end
		local err = "The NetEase helper stopped (exit " .. tostring(ev.status) .. ")."
		helper_problem = err
		fail_pending_acks(err, true)
		render_all()
		tern.chrome.refresh()
		schedule_restart()
	end
end)

local function render_widget(): WidgetView?
	if tern.runtime.os ~= "windows" then
		return nil
	end
	if helper_problem then
		return {
			text = "NetEase · Offline",
			icon = "warn",
			tone = "error",
			command = "plugin.netease.open",
			value = 0,
			card = {
				{
					id = "status",
					label = "Helper",
					text = netease.cut(helper_problem, 180),
					tone = "error",
					actions = {
						{ id = "retry", label = "Retry" },
					},
				},
			},
		}
	end
	local s = current_state
	if not s or not s.running or s.title == "" then
		return {
			text = "NetEase",
			icon = "wave",
			tone = "muted",
			command = "plugin.netease.open",
			value = 0,
			series = if #peak_history > 0 then peak_history else nil,
			card = {
				{
					id = "status",
					label = "Status",
					text = if s and s.running then "Nothing playing" else "Not running",
					tone = "muted",
					actions = {
						{ id = "open_app", label = "Open" },
					},
				},
			},
		}
	end

	local playing = effective_playing()
	local vol = effective_volume()
	local muted = effective_muted() == true
	local entry = meta_for_track(s.track)

	local text = netease.cut(s.title, 26)
	if s.artist ~= "" then
		text ..= " · " .. netease.cut(s.artist, 18)
	end

	local card: { WidgetCardRow } = {
		{
			id = "track",
			label = "Track",
			text = netease.cut(s.title, 180),
			href = if entry and entry.song_id
				then "https://music.163.com/#/song?id=" .. tostring(math.floor(entry.song_id))
				else nil,
			tone = if playing then "accent" else nil,
		},
		{
			id = "artist",
			label = "Artist",
			text = if s.artist ~= "" then netease.cut(s.artist, 180) else "Unknown",
		},
	}

	if entry and entry.album and entry.album ~= "" then
		local album_text = entry.album
		if entry.duration then
			album_text ..= " · " .. netease.clock(entry.duration)
		end
		table.insert(card, {
			id = "album",
			label = "Album",
			text = netease.cut(album_text, 180),
			tone = "muted",
		})
	end

	table.insert(card, {
		id = "transport",
		label = "Playback",
		text = if playing then "Playing" else "Paused",
		tone = if playing then "accent" else "muted",
		actions = {
			{ id = "prev", label = "Prev" },
			{ id = "play_pause", label = if playing then "Pause" else "Play" },
			{ id = "next", label = "Next" },
		},
	})

	local vol_label = if vol == nil then "No audio yet" elseif muted then "Muted" else tostring(vol) .. "%"
	table.insert(card, {
		id = "volume",
		label = "Volume",
		text = vol_label,
		tone = if muted or vol == nil then "muted" else nil,
		actions = {
			{ id = "vol_down", label = "Vol -" },
			{ id = "mute", label = if muted then "Unmute" else "Mute" },
			{ id = "vol_up", label = "Vol +" },
		},
	})

	table.insert(card, {
		id = "app",
		label = "App",
		text = "NetEase Cloud Music",
		tone = "muted",
		actions = {
			{ id = "open_app", label = "Open" },
		},
	})

	return {
		text = text,
		icon = if playing then "play" else "pause",
		tone = if playing then "accent" else "muted",
		command = "plugin.netease.open",
		value = if muted or vol == nil then 0 else vol / 100,
		series = if #peak_history > 0 then peak_history else nil,
		card = card,
	}
end

tern.chrome.widget("now-playing", {
	name = "NetEase Now Playing",
	description = "Current track, volume, audio activity, and quick controls for NetEase Cloud Music",
	icon = "wave",
	styles = { "text", "bar", "ring", "graph" },
	render = render_widget,
})

local function report_widget_err(ok: boolean, err: string?)
	if not ok and err then
		tern.log.warn("netease widget action failed:", err)
		set_flash(err)
		render_all()
		tern.chrome.refresh()
	end
end

tern.on("widget_action", function(ev: WidgetActionEvent, _cx: EffectCx): boolean?
	if ev.widget ~= "now-playing" then
		return nil
	end
	if ev.act == "retry" then
		retry_helper(nil)
	elseif ev.act == "prev" then
		set_optimistic("playing", true, 1500)
		send_cmd("prev", nil, nil, report_widget_err)
	elseif ev.act == "play_pause" then
		if current_state and current_state.running then
			set_optimistic("playing", not effective_playing())
			send_cmd("play_pause", nil, nil, report_widget_err)
		else
			send_cmd("open_app", nil, nil, report_widget_err)
		end
	elseif ev.act == "next" then
		set_optimistic("playing", true, 1500)
		send_cmd("next", nil, nil, report_widget_err)
	elseif ev.act == "mute" then
		local cur_muted = effective_muted()
		if cur_muted ~= nil then
			set_optimistic("muted", not cur_muted)
		end
		send_cmd("mute", nil, nil, report_widget_err)
	elseif ev.act == "vol_down" then
		local cur_vol = effective_volume()
		if cur_vol ~= nil then
			set_optimistic("volume", math.max(0, cur_vol - VOLUME_STEP))
		end
		send_cmd("volume_step", -VOLUME_STEP, nil, report_widget_err)
	elseif ev.act == "vol_up" then
		local cur_vol = effective_volume()
		if cur_vol ~= nil then
			set_optimistic("volume", math.min(100, cur_vol + VOLUME_STEP))
			if effective_muted() then
				set_optimistic("muted", false)
			end
		end
		send_cmd("volume_step", VOLUME_STEP, nil, report_widget_err)
	elseif ev.act == "open_app" then
		send_cmd("open_app", nil, nil, report_widget_err)
	else
		return nil
	end
	publish_snapshot()
	tern.chrome.refresh()
	render_all()
	return true
end)

local function no_volume_reason(player: PlayerState?): string
	if player and player.running then
		return "NetEase's volume shows once it plays"
	end
	return "NetEase Cloud Music isn't running"
end

local function toggle_play(block: Block)
	local player = current_state
	if not (player and player.running) then
		send_cmd("open_app", nil, block.context.pane)
		return
	end
	set_optimistic("playing", not effective_playing())
	send_cmd("play_pause", nil, block.context.pane)
	publish_snapshot()
	tern.chrome.refresh()
end

local function skip_track(block: Block, dir: "next" | "prev")
	local player = current_state
	if not (player and player.running and player.title ~= "") then
		return
	end
	set_flash(if dir == "next" then "Next track…" else "Previous track…")
	set_optimistic("playing", true, 1500)
	send_cmd(dir, nil, block.context.pane)
	publish_snapshot()
	tern.chrome.refresh()
end

local function set_volume(block: Block, level: number)
	local player = current_state
	if not (player and player.volume ~= nil) then
		set_flash(no_volume_reason(player))
		return
	end
	local clamped = math.clamp(math.floor(level + 0.5), 0, 100)
	if clamped > 0 and effective_muted() then
		set_optimistic("muted", false)
	end
	set_optimistic("volume", clamped)
	send_cmd("set_volume", clamped, block.context.pane)
	publish_snapshot()
	tern.chrome.refresh()
end

local function toggle_mute(block: Block)
	local player = current_state
	if not (player and player.muted ~= nil) then
		set_flash(no_volume_reason(player))
		return
	end
	local next_muted = not (effective_muted() == true)
	set_optimistic("muted", next_muted)
	send_cmd("mute", if next_muted then 1 else 0, block.context.pane)
	publish_snapshot()
	tern.chrome.refresh()
end

local function toggle_lyrics(block: Block)
	block.lyrics_open = not block.lyrics_open
	if block.lyrics_open and current_state and current_state.track ~= "" then
		local entry = meta_for_track(current_state.track)
		if entry and entry.song_id then
			ensure_lyrics(entry.song_id, false)
		end
	end
end

local function message_card(head: string, body: string, buttons: { Node }, tone: string?): Node
	local children: { Node } = { ui.md(body) }
	if #buttons > 0 then
		table.insert(children, with(ui.row(buttons), { key = "buttons", gap = "sm" }))
	end
	return ui.card({ ui.span(head, "strong") }, children, { key = "message", tone = tone })
end

local function hints_bar(player: PlayerState?, has_problem: boolean): Node?
	local items: { { string } } = {}
	if not has_problem and player and player.running and player.title ~= "" then
		items = {
			{ "space", "play" },
			{ "n p", "track" },
			{ "+ -", "volume" },
			{ "m", "mute" },
			{ "l", "lyrics" },
			{ "o", "open" },
		}
	else
		if has_problem then
			table.insert(items, { "r", "retry" })
		end
		if tern.runtime.os == "windows" then
			table.insert(items, { "o", "open NetEase" })
		end
	end
	if #items == 0 then
		return nil
	end

	local spans: { Span } = {}
	for index, item in items do
		if index > 1 then
			table.insert(spans, ui.span("  ", "dim"))
		end
		table.insert(spans, ui.span(item[1], "key"))
		table.insert(spans, ui.span(" " .. item[2], "dim"))
	end
	return with(ui.text(spans), { key = "hints", role = "netease-player__hints" })
end

local function dock_region(player: PlayerState?, has_problem: boolean): Node?
	local lines: { Node } = {}
	if flash then
		table.insert(lines, with(ui.text({ ui.span(flash.text, "muted") }), { key = "status" }))
	end
	local hint = hints_bar(player, has_problem)
	if hint then
		table.insert(lines, hint)
	end
	if #lines == 0 then
		return nil
	end
	return with(ui.col(lines), { role = "netease-player__dock" })
end

local function cover_node(block: Block, player: PlayerState, key: string, role: string, clickable: boolean): Node
	local has_art = block.blob ~= nil and art.key == player.track and block.blob_hash == art.hash
	if has_art then
		local props: { [string]: any } = {
			key = key,
			role = role,
			title = if clickable then player.title .. " — Open NetEase Cloud Music" else nil,
			motionKey = if clickable then "art" else nil,
		}
		if clickable then
			props.role = role .. " netease-u-interactive"
			props.actions = { click = "launch" }
		end
		return with(ui.node("image", { blob = block.blob, alt = player.title }), props)
	end
	local empty_props: { [string]: any } = {
		key = key,
		role = role .. " netease-player__cover--empty",
		title = if clickable then "Open NetEase Cloud Music" else nil,
		motionKey = if clickable then "art" else nil,
	}
	if clickable then
		empty_props.role ..= " netease-u-interactive"
		empty_props.actions = { click = "launch" }
	end
	return with(ui.node("icon", { name = "wave" }), empty_props)
end

local function controls_row(player: PlayerState): Node
	local playing = effective_playing()
	local can_transport = player.running and player.title ~= ""

	return with(ui.row({
		ui.button("", {
			key = "prev",
			icon = "frame-prev",
			variant = "quiet",
			disabled = not can_transport,
			title = "Previous track (p)",
			role = "netease-player__button netease-u-interactive",
			actions = { click = "prev" },
		}),
		ui.button("", {
			key = "play",
			icon = if playing then "pause" else "play",
			variant = "primary",
			disabled = not can_transport,
			title = if playing then "Pause (space)" else "Play (space)",
			role = "netease-player__button netease-player__button--play netease-u-interactive",
			actions = { click = "play-pause" },
		}),
		ui.button("", {
			key = "next",
			icon = "frame-next",
			variant = "quiet",
			disabled = not can_transport,
			title = "Next track (n)",
			role = "netease-player__button netease-u-interactive",
			actions = { click = "next" },
		}),
	}), { key = "controls", motionKey = "controls", role = "netease-player__controls" })
end

local function now_playing_view(block: Block, player: PlayerState, context: BlockCx): Node
	local narrow = context.cols < 56
	local entry = meta_for_track(player.track)
	local facts: { string } = {}
	if entry and entry.album and entry.album ~= "" then
		table.insert(facts, entry.album)
	end
	if entry and entry.duration then
		table.insert(facts, netease.clock(entry.duration))
	end
	local album_line = table.concat(facts, " · ")

	local meta_kids: { Node } = {
		with(ui.text({ ui.span(player.title, "strong") }), {
			key = "title",
			title = player.title,
			role = "netease-player__title",
		}),
	}
	if player.artist ~= "" then
		table.insert(meta_kids, with(ui.text(player.artist), {
			key = "artist",
			title = player.artist,
			role = "netease-player__artist",
		}))
	end
	if album_line ~= "" then
		table.insert(meta_kids, with(ui.text({ ui.span(album_line, "muted") }), {
			key = "album",
			title = album_line,
			role = "netease-player__album",
		}))
	end

	local cover = cover_node(block, player, "netease.art", "netease-player__cover netease-player__art", true)
	local meta_col = with(ui.col(meta_kids), { key = "meta", motionKey = "meta", role = "netease-player__meta" })
	local hero = with(if narrow then ui.col({ cover, meta_col }) else ui.row({ cover, meta_col }), {
		key = "hero",
		transition = "layout",
		role = if narrow then "netease-player__hero netease-player__hero--narrow" else "netease-player__hero",
	})

	local level = effective_volume()
	local muted = effective_muted() == true
	local can_volume = level ~= nil
	local volume_kids: { Node } = {
		ui.button("", {
			key = "mute",
			icon = if muted then "slash-circle" else "wave",
			variant = "quiet",
			size = "sm",
			on = muted,
			disabled = if not can_volume then no_volume_reason(player) else false,
			title = if muted then "Unmute (m)" else "Mute (m)",
			role = "netease-player__mute netease-u-interactive",
			actions = { click = "mute" },
		}),
	}
	if level ~= nil then
		table.insert(volume_kids, ui.node("slider", {
			key = "level",
			value = if muted then 0 else level,
			min = 0,
			max = 100,
			step = 1,
			unit = "%",
			aria = "NetEase volume",
			role = "netease-player__slider netease-u-interactive",
		}))
	else
		table.insert(volume_kids, with(ui.text({ ui.span(no_volume_reason(player), "dim") }), {
			key = "pct",
			role = "netease-player__volume-note",
		}))
	end

	local has_song_id = entry ~= nil and entry.song_id ~= nil
	local lyrics_disabled: string | boolean = false
	if not has_song_id then
		if entry and entry.search_state == "empty" then
			lyrics_disabled = "No track match found"
		elseif entry and entry.search_state == "failed" then
			lyrics_disabled = "Track match failed"
		else
			lyrics_disabled = "Waiting for track match"
		end
	end
	local actions_row = with(ui.row({
		ui.button("Lyrics", {
			key = "lyrics",
			icon = "list",
			variant = "quiet",
			size = "sm",
			on = block.lyrics_open,
			keys = { "l" },
			disabled = lyrics_disabled,
			title = "Toggle lyrics drawer",
			role = "netease-player__action netease-u-interactive",
			actions = { click = "lyrics" },
		}),
		ui.button("Open NetEase", {
			key = "open_app",
			icon = "export",
			variant = "quiet",
			size = "sm",
			keys = { "o" },
			title = "Bring NetEase Cloud Music to front",
			role = "netease-player__action netease-u-interactive",
			actions = { click = "launch" },
		}),
	}), { key = "actions", motionKey = "actions", role = "netease-player__actions" })

	local pip_mute = ui.button("", {
		key = "pip-mute",
		icon = if muted then "slash-circle" else "wave",
		variant = "quiet",
		on = muted,
		disabled = if not can_volume then no_volume_reason(player) else false,
		title = if muted then "Unmute (m)" else "Mute (m)",
		role = "netease-player__button netease-player__pip-mute netease-u-interactive",
		actions = { click = "mute" },
	})

	return with(ui.col({
		cover_node(block, player, "netease.backdrop", "netease-player__cover netease-player__backdrop", false),
		with(ui.col({ ui.text(" ") }), { key = "scrim", role = "netease-player__scrim" }),
		with(ui.col({
			pip_mute,
			hero,
			controls_row(player),
			with(ui.row(volume_kids), { key = "volume", motionKey = "volume", role = "netease-player__volume" }),
			actions_row,
		}), { key = "body", transition = "layout", role = "netease-player__body" }),
	}), { key = "player", transition = "layout", role = "netease-player" })
end

local function lyrics_layer(block: Block, player: PlayerState?, context: BlockCx): Node?
	if helper_problem or not block.lyrics_open or not player or not player.running or player.title == "" then
		return nil
	end
	local entry = meta_for_track(player.track)
	local song_id = if entry then entry.song_id else nil

	local children: { Node } = {
		ui.button("", {
			key = "close",
			icon = "x",
			size = "sm",
			variant = "quiet",
			title = "Close lyrics (esc)",
			actions = { click = "close-lyrics" },
		}),
	}

	if not song_id then
		if entry and entry.search_state == "empty" then
			table.insert(children, ui.text({ ui.span("No lyrics found for this track.", "muted") }))
		elseif entry and entry.search_state == "failed" then
			table.insert(children, ui.text({ ui.span("Could not match this track.", "muted") }))
			table.insert(children, ui.button("Retry", {
				key = "retry-lyrics",
				icon = "repeat",
				size = "sm",
				actions = { click = "retry-lyrics" },
			}))
		else
			table.insert(children, ui.node("spinner", { key = "matching", style = "dots", label = "Matching track…" }))
		end
	else
		local lyr = lyric_cache[song_id]
		if not lyr or lyr.state == "loading" then
			table.insert(children, ui.node("spinner", { key = "loading", style = "dots", label = "Loading lyrics…" }))
		elseif lyr.state == "failed" then
			table.insert(children, ui.text({ ui.span("Could not load lyrics: " .. (lyr.err or "network error"), "muted") }))
			table.insert(children, ui.button("Retry", {
				key = "retry-lyrics",
				icon = "repeat",
				size = "sm",
				actions = { click = "retry-lyrics" },
			}))
		elseif lyr.state == "empty" or #lyr.lines == 0 then
			table.insert(children, ui.text({ ui.span("No lyrics available for this track.", "muted") }))
		else
			local line_nodes: { Node } = {}
			for i, line in lyr.lines do
				table.insert(line_nodes, with(ui.text(line.text), {
					key = "l" .. tostring(i),
					role = "netease-lyrics__line",
				}))
				if line.trans and line.trans ~= "" then
					table.insert(line_nodes, with(ui.text({ ui.span(line.trans, "muted") }), {
						key = "t" .. tostring(i),
						role = "netease-lyrics__trans",
					}))
				end
			end
			table.insert(children, with(ui.lines(line_nodes), { key = "lines", role = "netease-lyrics__lines" }))
		end

		local url = "https://music.163.com/#/song?id=" .. tostring(math.floor(song_id))
		table.insert(children, with(ui.row({
			ui.text({ ui.link("Open on NetEase Music", url, "accent") }),
		}), { key = "foot", justify = "between", align = "center" }))
	end

	return ui.col({
		ui.node("overlay", {
			key = "lyrics",
			side = "right",
			size = if context.cols < 72 then 0.85 else "sm",
			icon = "list",
			head = netease.cut(player.title, 36),
			meta = if player.artist ~= "" then netease.cut(player.artist, 28) else nil,
			["end"] = "layer.lyrics.close",
			foot = if song_id then "layer.lyrics.foot" else nil,
			actions = { outside = "close-lyrics" },
			role = "netease-player__lyrics",
		}, children),
	})
end

local function render_view(block: Block, context: BlockCx): BlockView
	local player = current_state
	local main: Node
	local has_problem = helper_problem ~= nil or (player ~= nil and player.problem ~= nil)

	if tern.runtime.os ~= "windows" then
		main = message_card(
			"NetEase is Windows-only",
			"This plugin controls `cloudmusic.exe` through Windows global hotkeys and the Windows audio mixer.",
			{},
			"info"
		)
	elseif helper_problem then
		main = message_card("NetEase helper unavailable", helper_problem, {
			ui.button("Retry", { key = "retry", icon = "repeat", variant = "primary", keys = { "r" }, actions = { click = "retry" } }),
		}, "error")
	elseif player == nil then
		main = with(ui.node("spinner", { key = "connecting", style = "dots", label = "Connecting to NetEase Cloud Music…" }), {
			key = "message",
		})
	elseif player.problem then
		main = message_card("Can't reach NetEase", player.problem, {
			ui.button("Retry", { key = "retry", icon = "repeat", variant = "primary", keys = { "r" }, actions = { click = "retry" } }),
		}, "warning")
	elseif not player.running then
		main = message_card(
			"NetEase Cloud Music isn't running",
			"Start the app on this machine and it shows up here automatically.",
			{
				ui.button("Open NetEase", { key = "open", icon = "export", variant = "primary", keys = { "o" }, actions = { click = "launch" } }),
			},
			nil
		)
	elseif player.title == "" then
		main = message_card(
			"Nothing playing",
			"Pick a song in NetEase Cloud Music to start playback.",
			{
				ui.button("Open NetEase", { key = "open", icon = "export", variant = "primary", keys = { "o" }, actions = { click = "launch" } }),
			},
			nil
		)
	else
		main = now_playing_view(block, player, context)
	end

	return {
		main = with(ui.col({ main }), { role = "netease-player__main" }),
		dock = dock_region(player, has_problem),
		layer = lyrics_layer(block, player, context),
	}
end

local function handle_action(block: Block, name: string)
	if name == "play-pause" then
		toggle_play(block)
	elseif name == "next" then
		skip_track(block, "next")
	elseif name == "prev" then
		skip_track(block, "prev")
	elseif name == "mute" then
		toggle_mute(block)
	elseif name == "launch" then
		send_cmd("open_app", nil, block.context.pane)
	elseif name == "lyrics" then
		toggle_lyrics(block)
	elseif name == "close-lyrics" then
		block.lyrics_open = false
	elseif name == "retry-lyrics" then
		if current_state and current_state.track ~= "" then
			local entry = meta_for_track(current_state.track)
			if entry and entry.song_id then
				ensure_lyrics(entry.song_id, true)
			else
				meta_cache[current_state.track] = nil
				ensure_meta(current_state)
				render_all()
			end
		end
	elseif name == "retry" then
		retry_helper(block.context.pane)
	end
end

tern.block.define("player", {
	font = "sans",

	init = function(context: BlockCx, _args: { string }, saved: any): Block
		local lyrics_open = type(saved) == "table" and saved.lyrics_open == true
		local block: Block = {
			context = context,
			cols = context.cols,
			rows = context.rows,
			blob_hash = nil,
			blob = nil,
			lyrics_open = lyrics_open,
		}
		blocks[context.pane] = block
		if art.bytes and art.hash then
			block.blob = context:blob(art.bytes, art.mime or "image/jpeg")
			block.blob_hash = art.hash
		end
		if lyrics_open and current_state and current_state.track ~= "" then
			local entry = meta_for_track(current_state.track)
			if entry and entry.song_id then
				ensure_lyrics(entry.song_id, false)
			end
		end
		if not helper_child and not helper_starting and tern.runtime.os == "windows" then
			start_helper()
		end
		return block
	end,

	title = function(_block: Block): string?
		local player = current_state
		if not helper_problem and player and player.running and player.title ~= "" then
			local symbol = if effective_playing() then "▶ " else "⏸ "
			if player.artist ~= "" then
				return symbol .. netease.cut(player.artist, 30) .. " - " .. netease.cut(player.title, 40)
			end
			return symbol .. netease.cut(player.title, 40)
		end
		return "NetEase"
	end,

	view = function(block: Block, context: BlockCx): BlockView
		return render_view(block, context)
	end,

	resize = function(block: Block, cols: number, rows: number, _context: BlockCx)
		block.cols = cols
		block.rows = rows
	end,

	save = function(block: Block): any
		return { lyrics_open = block.lyrics_open }
	end,

	key = function(block: Block, key: Key, _context: BlockCx): boolean?
		if key.ctrl or key.alt or key.meta then
			return false
		end
		local pressed = key.text or key.name
		if key.name == "escape" and block.lyrics_open then
			block.lyrics_open = false
			return true
		end
		if key.name == "space" or pressed == "k" then
			handle_action(block, "play-pause")
		elseif pressed == "n" or pressed == "." then
			handle_action(block, "next")
		elseif pressed == "p" or pressed == "," then
			handle_action(block, "prev")
		elseif pressed == "+" or pressed == "=" or key.name == "up" then
			local cur = effective_volume()
			set_volume(block, (cur or 0) + VOLUME_STEP)
		elseif pressed == "-" or pressed == "_" or key.name == "down" then
			local cur = effective_volume()
			set_volume(block, (cur or 0) - VOLUME_STEP)
		elseif pressed == "m" then
			handle_action(block, "mute")
		elseif pressed == "l" then
			handle_action(block, "lyrics")
		elseif pressed == "o" then
			handle_action(block, "launch")
		elseif pressed == "r" then
			handle_action(block, "retry")
		else
			return false
		end
		return true
	end,

	event = function(block: Block, ui_event: UiEvent, _context: BlockCx)
		if ui_event.ev == "action" and type(ui_event.act) == "string" then
			handle_action(block, ui_event.act)
		elseif ui_event.ev == "change" and type(ui_event.value) == "number" then
			set_volume(block, ui_event.value)
		end
	end,

	unmount = function(block: Block, _context: BlockCx)
		local pane = block.context.pane
		if blocks[pane] == block then
			blocks[pane] = nil
		end
	end,
})

load_meta_kv()
start_helper()
