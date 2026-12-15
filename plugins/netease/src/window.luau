--!strict

local netease = require("./netease")

local KIND = "netease.player"
local VOLUME_STEP = 5
local CARLY_WAIT_MS = 35000
local PIP_SIZE: { number } = { 26, 13 }

local CONTROL_OPS: { [string]: string } = {
	play_pause = "play_pause",
	next = "next",
	previous = "prev",
	prev = "prev",
	mute = "mute",
	open_app = "open_app",
}

local function float_pane(cx: WindowCx, pane: number)
	local pref = netease.read_pip_pref()
	if pref.docked == true then
		return
	end
	local info = cx.session:pane(pane)
	if info and info.block == KIND and not info.floating then
		cx.layout:float(pane, nil, pref.corner or "br", { size = PIP_SIZE })
	end
end

tern.on("pane_created", function(event: PaneEvent, cx: WindowCx)
	float_pane(cx, event.pane)
end)

tern.on("float_moved", function(event: FloatMovedEvent, cx: WindowCx)
	local info = cx.session:pane(event.pane)
	if not info or info.block ~= KIND then
		return
	end
	local pref = netease.read_pip_pref()
	if event.docked ~= nil then
		pref.docked = true
	elseif event.corner ~= nil then
		pref.docked = false
		pref.corner = event.corner
	end
	netease.write_pip_pref(pref)
end)

local function switch_to_pane_tab(cx: WindowCx, pane: PaneInfo)
	local tab_id = pane.tab or cx.session:tab_of(pane.pane)
	if not tab_id then
		return
	end
	local focused = cx.session:focused()
	local focused_tab = if focused then cx.session:tab_of(focused) else nil
	if focused_tab == tab_id then
		return
	end
	local current_session = cx.sessions:current()
	for _, tab in cx.session:tabs() do
		if tab.id == tab_id then
			if tab.session ~= current_session.id then
				pcall(function()
					cx.sessions:switch(tab.session)
				end)
			end
			if tab.position >= 1 and tab.position <= 9 then
				pcall(function()
					cx:action("goto_tab:" .. tostring(tab.position))
				end)
			end
			return
		end
	end
end

local function open_player(cx: WindowCx)
	for _, pane in cx.session:panes() do
		if pane.block == KIND then
			if pane.parked then
				cx.layout:unpark(pane.pane, { focus = true })
				float_pane(cx, pane.pane)
			else
				switch_to_pane_tab(cx, pane)
			end
			cx.layout:focus(pane.pane)
			return
		end
	end

	-- Empty cwd prevents Tern from rendering a folder label in the PiP header.
	local target = cx.session:focused()
	local pane = if target
		then cx.layout:split(target, "right", { block = KIND, cwd = "" })
		else cx:new_block(KIND, nil, "beside")
	if pane == nil then
		cx:toast("error", "NetEase isn't loaded on this host", "Install the plugin where your panes run.")
		return
	end
	float_pane(cx, pane)
end

tern.command({
	id = "open",
	title = "NetEase: Open player",
	icon = "wave",
	group = "NetEase",
	run = open_player,
})

if tern.runtime.os == "ios" then
	return
end

local function run_helper_command(op: string, value: number?, cx: WindowCx?)
	netease.run_cmd(op, value, function(ok: boolean, err: string?, cb_cx: WindowCx?)
		if not ok and err and cb_cx then
			cb_cx:toast("error", "NetEase", err)
		end
	end, cx)
end

local function register_command(id: string, title: string, icon: string, run: (cx: WindowCx) -> ())
	tern.command({
		id = id,
		title = title,
		icon = icon,
		group = "NetEase",
		run = run,
	})
end

register_command("play-pause", "NetEase: Play/Pause", "play", function(cx: WindowCx)
	local snap = netease.read_snapshot()
	if snap and not snap.running then
		run_helper_command("open_app", nil, cx)
	else
		run_helper_command("play_pause", nil, cx)
	end
end)

register_command("next", "NetEase: Next track", "frame-next", function(cx: WindowCx)
	run_helper_command("next", nil, cx)
end)

register_command("previous", "NetEase: Previous track", "frame-prev", function(cx: WindowCx)
	run_helper_command("prev", nil, cx)
end)

register_command("mute", "NetEase: Mute/Unmute", "slash-circle", function(cx: WindowCx)
	run_helper_command("mute", nil, cx)
end)

register_command("volume-up", "NetEase: Volume up (+5%)", "plus", function(cx: WindowCx)
	run_helper_command("volume_step", VOLUME_STEP, cx)
end)

register_command("volume-down", "NetEase: Volume down (-5%)", "wave", function(cx: WindowCx)
	run_helper_command("volume_step", -VOLUME_STEP, cx)
end)

register_command("open-app", "NetEase: Open desktop app", "export", function(cx: WindowCx)
	run_helper_command("open_app", nil, cx)
end)

tern.chrome.status(function(_pane: StatusPaneInfo): { StatusSegment }?
	local snap = netease.read_snapshot()
	if not (snap and snap.running and snap.title ~= "") then
		return nil
	end
	local text = netease.cut(snap.title, 30)
	if snap.artist ~= "" then
		text ..= " · " .. netease.cut(snap.artist, 22)
	end
	return {
		{
			text = text,
			icon = if snap.playing then "play" else "pause",
			tone = if snap.playing then nil else "muted",
			command = "plugin.netease.open",
		},
	}
end)

-- Status segments are cached per focused pane; the host's snapshot changes behind
-- the window half's back, so poll it and drop the cache when it moves.
local status_stamp: number? = nil
local status_timer: TimerHandle? = nil

local function poll_status()
	local snap = netease.read_snapshot()
	local stamp = if snap then snap.updated_at else 0
	if stamp ~= status_stamp then
		status_stamp = stamp
		tern.chrome.refresh()
	end
	status_timer = tern.timer(2000, poll_status)
end

status_timer = tern.timer(2000, poll_status)

tern.on("unload", function()
	if status_timer then
		status_timer:cancel()
		status_timer = nil
	end
end)

tern.carly.context(function(_cx: WindowCx): string?
	local snap = netease.read_snapshot()
	if not (snap and snap.running and snap.title ~= "") then
		return nil
	end
	local track = netease.cut(snap.title, 120)
	if snap.artist ~= "" then
		track ..= " - " .. netease.cut(snap.artist, 80)
	end
	local details: { string } = { if snap.playing then "playing" else "paused" }
	if snap.muted == true then
		table.insert(details, "muted")
	elseif type(snap.volume) == "number" then
		table.insert(details, "vol " .. tostring(snap.volume) .. "%")
	end
	return "Now playing: " .. track .. " (" .. table.concat(details, ", ") .. ")"
end)

tern.carly.export("now_playing", {
	sig = "() -> {running: boolean, playing: boolean, title: string, artist: string, album: string?, duration: number?, song_id: number?, volume: number?, muted: boolean?}",
	doc = "Return the current NetEase Cloud Music playback state, track metadata, and volume.",
}, function(_cx: WindowCx, _call: ExportCall)
	local snap = netease.read_snapshot()
	if not snap then
		return {
			running = false,
			playing = false,
			title = "",
			artist = "",
		}
	end
	return {
		running = snap.running,
		playing = snap.playing,
		title = snap.title,
		artist = snap.artist,
		album = snap.album,
		duration = snap.duration,
		song_id = snap.song_id,
		volume = snap.volume,
		muted = snap.muted,
	}
end)

tern.carly.export("control", {
	sig = "(action: \"play_pause\" | \"next\" | \"previous\" | \"mute\" | \"open_app\") -> {ok: boolean, action: string, error: string?}",
	doc = "Control NetEase Cloud Music playback: play_pause, next, previous, mute, or open_app.",
}, function(action: any, _cx: WindowCx, call: ExportCall)
	if type(action) ~= "string" then
		call:fail("action must be a string (play_pause, next, previous, mute, or open_app)")
		return nil
	end
	local op = CONTROL_OPS[action]
	if not op then
		call:fail("Unknown action '" .. action .. "'. Expected play_pause, next, previous, mute, or open_app.")
		return nil
	end
	local done = false
	local sync_result: { ok: boolean, action: string, error: string? }? = nil
	netease.run_cmd(op, nil, function(ok: boolean, err: string?)
		local result = {
			ok = ok,
			action = action,
			error = err,
		}
		if not done then
			sync_result = result
			return
		end
		if call.cancelled then
			return
		end
		call:reply(result)
	end)
	done = true
	if sync_result ~= nil then
		return sync_result
	end
	return call:wait(CARLY_WAIT_MS)
end)

tern.carly.export("set_volume", {
	sig = "(percent: number) -> {ok: boolean, volume: number, error: string?}",
	doc = "Set the NetEase Cloud Music app mixer volume between 0 and 100.",
}, function(percent: any, _cx: WindowCx, call: ExportCall)
	if type(percent) ~= "number" or percent ~= percent or math.abs(percent) == math.huge then
		call:fail("percent must be a finite number between 0 and 100")
		return nil
	end
	local clamped = math.clamp(math.floor(percent + 0.5), 0, 100)
	local done = false
	local sync_result: { ok: boolean, volume: number, error: string? }? = nil
	netease.run_cmd("set_volume", clamped, function(ok: boolean, err: string?)
		local result = {
			ok = ok,
			volume = clamped,
			error = err,
		}
		if not done then
			sync_result = result
			return
		end
		if call.cancelled then
			return
		end
		call:reply(result)
	end)
	done = true
	if sync_result ~= nil then
		return sync_result
	end
	return call:wait(CARLY_WAIT_MS)
end)
