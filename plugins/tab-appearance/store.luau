--!strict
local Appearance = require("./appearance")
type Style = Appearance.Style

-- Tern persists the window's tab IDs. They are opaque and only meaningful
-- within that window. Never match a replacement tab by name or position.
local function key(cx: WindowCx, tab: number): string
	return "v1/" .. cx:window_key() .. "/" .. string.format("%.0f", tab)
end

local function read(cx: WindowCx, tab: number): Style
	local saved = tern.kv.get(key(cx, tab))
	if saved == nil then return {} end
	return Appearance.merge({}, saved)
end

local function write(cx: WindowCx, tab: number, patch: any): Style
	assert(cx.session:layout(tab), "The selected tab has closed")
	local style = Appearance.merge(read(cx, tab), patch)
	-- Keep both fields and the actual image bytes in one atomic kv.json write.
	-- There is no dependency on an imported file or an online source after save.
	tern.kv.set(key(cx, tab), if style.icon or style.background then style else nil)
	return style
end

local function remove(cx: WindowCx, tab: number)
	local k = key(cx, tab)
	if tern.kv.get(k) ~= nil then tern.kv.set(k, nil) end
end

return {read = read, write = write, remove = remove}
