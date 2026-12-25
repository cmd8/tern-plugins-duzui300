--!strict
local Store = require("./store")
local Render = require("./render")
local Editor = require("./editor")
local Appearance = require("./appearance")
type Style = Appearance.Style

-- The view cache is disposable. On each VM start, rebuild it from kv for
-- every attached tab. An empty style means the tab has already been checked.
local styles: {[number]: Style} = {}
local pending: {[number]: string} = {}
local serial = 0
local checking = false

-- Tern can move a pane between existing tabs without changing focus or
-- sending any events. Check membership only while custom rows are mounted.
local function render(cx: WindowCx)
	Render.update(cx, styles)
	if checking or not Render.active() then return end
	checking = true
	tern.timer(1500, function(current)
		checking = false
		if current and Render.active() then render(current) end
	end)
end

local function sync(cx: WindowCx)
	local attached: {[number]: Style} = {}
	for _, tab in ipairs(cx.session:tabs()) do
		if styles[tab.id] then
			attached[tab.id] = styles[tab.id]
		else
			local ok, style = pcall(Store.read, cx, tab.id)
			if ok then
				attached[tab.id] = style
			else
				cx:toast("error", "Couldn’t restore tab appearance", tostring(style))
			end
		end
	end
	styles = attached
	render(cx)
end

-- Only synchronous palette actions resolve the currently focused pane.
local function focusedTab(cx: WindowCx): number
	local pane = cx.session:focused()
	local tab = pane and cx.session:tab_of(pane)
	assert(tab, "Choose an open tab")
	return tab
end

local function prepare(cx: WindowCx, tab: number)
	assert(cx.session:layout(tab), "The requested tab is no longer open. Stop this edit.")
	local style = Store.read(cx, tab)
	serial += 1
	local target = string.format("%.0f-%d-%s", tab, serial, tostring(tern.now()))
	pending[tab] = target
	return tab, target, style
end

local function apply(cx: WindowCx, target: string, patch: any): number
	for tab, key in pairs(pending) do
		if key == target and cx.session:layout(tab) then
			styles[tab] = Store.write(cx, tab, patch)
			pending[tab] = nil
			render(cx)
			return tab
		end
	end
	error("Missing or stale target. Reopen the editor or use p = await(api.prepare_tab(tabId)) then await(api.style_tab(p.target, changes)).")
end

if tern.carly and tern.carly.export then
	require("./carly")(prepare, apply)
end

tern.command({
	id = "edit",
	title = "Tab appearance: edit",
	description = "Change or reset the current tab’s icon and background",
	available = function(cx)
		return tern.runtime.os == "macos" and cx.session:focused() ~= nil and not Editor.busy()
	end,
	run = function(cx)
		local ok, err = pcall(function()
			local tab, target, style = prepare(cx, focusedTab(cx))
			local name = "Current tab"
			for _, info in ipairs(cx.session:tabs()) do
				if info.id == tab then name = info.name or info.program or name end
			end
			Editor.open(cx, {name = name, icon = style.icon, background = style.background},
				function(window, patch)
					if patch then apply(window, target, patch)
					elseif pending[tab] == target then pending[tab] = nil end
				end)
		end)
		if not ok then cx:toast("error", "Couldn’t open tab appearance", tostring(err)) end
	end,
})

tern.command({
	id = "reset",
	title = "Tab appearance: reset",
	description = "Restore the current tab’s default icon and background",
	available = function(cx)
		return cx.session:focused() ~= nil and not Editor.busy()
	end,
	run = function(cx)
		local ok, err = pcall(function()
			local _, target = prepare(cx, focusedTab(cx))
			apply(cx, target, {icon = {kind = "default"}, background = {kind = "default"}})
		end)
		if not ok then cx:toast("error", "Couldn’t reset tab appearance", tostring(err)) end
	end,
})

tern.on("window_start", sync)
-- window_start only fires once in the window, even across plugin reloads.
tern.timer(0, function(cx) if cx then sync(cx) end end)
local function changed(_: any, cx: WindowCx) sync(cx) end
tern.on("focus", changed)
tern.on("pane_created", changed)
tern.on("pane_closed", changed)
tern.on("tab_created", changed)
tern.on("float_moved", changed)
tern.on("session_ended", changed)
tern.on("tab_closed", function(ev, cx)
	pending[ev.tab] = nil
	styles[ev.tab] = nil
	local ok, err = pcall(Store.remove, cx, ev.tab)
	if not ok then cx:toast("error", "Couldn’t clear saved tab appearance", tostring(err)) end
	sync(cx)
end)
