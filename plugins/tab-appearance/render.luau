--!strict
local Appearance = require("./appearance")
local Editor = require("./editor")
type Choice = Appearance.Choice
type Style = Appearance.Style

-- Only the native tab rows. Pane icons in the palette, parks and hover
-- tooltip also carry data-pane, but belong to those panes individually.
local rows = ":is(#sidebar .tn-vt .nav-row, #tabbar .tt)"
type Mounted = {style: Style, selector: string}
local mounted: {[number]: Mounted} = {}

local function url(item: Choice): string
	local data = assert(item.value)
	local encoded = if item.kind == "png" then "png;base64," .. data
		else "svg+xml;base64," .. tern.base64.encode(data)
	return 'url("data:image/' .. encoded .. '")'
end

local function iconRules(deck: string, item: Choice): string
	local content = if item.kind == "emoji" then 'content:"' .. assert(item.value) .. '";'
		else 'content:""; background:' .. url(item) .. ' center / contain no-repeat;'
	-- Float and Tiles normally show .fc instead of the stack. Render one
	-- replacement on their shared stack, regardless of which pane leads.
	return deck .. " { display:inline-block; }\n"
		.. deck .. " > .tn-dk-c, " .. deck .. " + .fc { display:none; }\n"
		.. deck .. "::before { position:absolute; inset:0; display:grid; place-items:center; "
		.. "font-size:15px; line-height:1; " .. content .. " }"
end

local function contrast(hex: string): boolean
	local function channel(at: number): number
		local c = assert(tonumber(hex:sub(at, at + 1), 16)) / 255
		return if c <= 0.04045 then c / 12.92 else ((c + 0.055) / 1.055) ^ 2.4
	end
	return 0.2126 * channel(2) + 0.7152 * channel(4) + 0.0722 * channel(6) > 0.18
end

-- Cache by immutable choice. An async result for an old image can never
-- change a replacement, including when a tab closes during measurement.
type Treatment = {darkText: boolean, shade: number}
local treatments: {[Choice]: Treatment} = setmetatable({}, {__mode = "k"}) :: any
local fallback = {darkText = false, shade = 54}

local function backgroundRules(row: string, item: Choice): string
	local kind = item.kind
	local photo = kind == "png" or kind == "svg"
	local base = assert(item.value)
	local treatment = treatments[item] or fallback
	local light = if photo then treatment.darkText else contrast(base)
	local ink = if light then "#10131b" else "#ffffff"
	local tint = if light then "rgba(0,0,0,.09)" else "rgba(255,255,255,.13)"
	local fill = base
	if photo then
		fill = url(item) .. " center / cover no-repeat #273044"
		if treatment.shade > 0 then
			local shade = string.format("rgba(0,0,0,%.2f)", treatment.shade / 100)
			fill = "linear-gradient(" .. shade .. "," .. shade .. ")," .. fill
		end
	elseif kind == "stripes" then
		fill = "repeating-linear-gradient(125deg,transparent 0 6px," .. tint .. " 6px 12px)," .. base
	elseif kind == "dots" then
		fill = "radial-gradient(circle," .. tint .. " 1px,transparent 1.5px) 0 0 / 8px 8px," .. base
	elseif kind == "grid" then
		local line = tint .. " 1px,transparent 1px) 0 0 / 10px 10px,"
		fill = "linear-gradient(90deg," .. line .. "linear-gradient(0deg," .. line .. base
	end
	return row .. " { background:" .. fill .. " !important; color:" .. ink .. " !important; }\n"
		.. row .. " :is(.vtx,.lbl,.tx,.nm,.meta,.mk,.hint,.tn-tx,.tn-num,.sub,.act,.tn-lim) { color:inherit; }\n"
		.. row .. ".on { box-shadow:inset 0 0 0 1.5px " .. ink .. "; }\n"
		.. row .. ":hover { filter:brightness(" .. (if light then "0.94" else "1.14") .. "); }"
end

local function paint()
	local rules = {}
	for _, entry in pairs(mounted) do
		local style, has = entry.style, entry.selector
		if style.icon then table.insert(rules, iconRules(rows .. " > .tn-dk" .. has, style.icon)) end
		if style.background then table.insert(rules, backgroundRules(rows .. has, style.background)) end
	end
	tern.css("appearance", table.concat(rules, "\n"))
end

local function measure(cx: WindowCx)
	if tern.runtime.os ~= "macos" then return end
	local images = {}
	for _, entry in pairs(mounted) do
		local bg = entry.style.background
		if bg and (bg.kind == "png" or bg.kind == "svg") and not treatments[bg] then
			treatments[bg] = fallback
			table.insert(images, bg)
		end
	end
	if #images == 0 then return end
	Editor.contrast(cx, images, function(results)
		for i, image in ipairs(images) do
			treatments[image] = results[i] or fallback
		end
		paint()
	end)
end

local function update(cx: WindowCx, styles: {[number]: Style})
	local groups: {[number]: {string}} = {}
	for _, pane in ipairs(cx.session:panes()) do
		local tab = pane.tab
		local style = if tab then styles[tab] else nil
		if tab and style and (style.icon or style.background) and not pane.floating then
			groups[tab] = groups[tab] or {}
			table.insert(groups[tab], string.format(".tn-dk-c[data-pane='%.0f']", pane.pane))
		end
	end
	-- A focus change often leaves the same panes in the same tabs. Compare
	-- immutable style references and selectors before building large data URLs.
	local current: {[number]: Mounted} = {}
	local dirty = false
	for id, cards in pairs(groups) do
		table.sort(cards)
		local selector = ":has(" .. table.concat(cards, ",") .. ")"
		local old = mounted[id]
		if not old or old.style ~= styles[id] or old.selector ~= selector then dirty = true end
		current[id] = {style = styles[id], selector = selector}
	end
	for id in pairs(mounted) do
		if not current[id] then dirty = true end
	end
	if not dirty then return end

	mounted = current
	paint()
	measure(cx)
end

return {update = update, active = function() return next(mounted) ~= nil end}
