--!strict
local Appearance = require("./appearance")
local Editor = require("./editor")
type Prepare = (WindowCx, number) -> (number, string, Appearance.Style)
type Apply = (WindowCx, string, any) -> number

-- Only plugin help and an explicit preparation call carry art direction.
local selection = [[For "this tab", copy the (active) tab ID from the original request's Window outline. Keep that ID through retries and previews. Never retarget to live focus. If ambiguous, ask.]]
local review = [[After applying, inspect both crops of each image with prepare_tab(p.tab) and see. Move subjects clear of text and controls. Fix faint or clipped art. File types alone cannot verify the design.]]
local usage = [[Use the plugin directly without delegating to other panes. cx.session:tabs() lists tabs across sessions. Each session's tabs field is a count. For inspect, omit from or start at 1. Quote SVG with [=[...]=]. Use string.format for variables. Pass the numeric ID to prepare_tab and the latest p.target to style_tab once.
local api = plugins["tab-appearance"]
local p = await(api.prepare_tab(tabId))
await(api.style_tab(p.target, changes))]]
local art = [[Honor the brief. Edit only requested fields. Match the existing icon or background in subject and style.
Make themes recognizable without text. Try scenes, objects or patterns like a scarfed snowman, alpine village or knit tiles. Vary subjects, composition and technique across tabs. Avoid recoloring one gradient template unless requested.
Start near 9:1. Place the main background subject on the right, ~72% from the left, centered vertically. Keep the left and center quiet for titles and the far right clear for controls. Check ~9:1 and ~15:1 center-crops. Aim for 3:1 icon contrast and 4.5:1 text contrast.
Use a bold icon silhouette. For existing icons look online first. Keep the original mark and resolution or viewBox.
]]
local guidance = selection .. "\n" .. art .. review .. "\n" .. usage

local function image(item: Appearance.Choice?): boolean
	return item ~= nil and (item.kind == "svg" or item.kind == "png")
end

local function summary(item: Appearance.Choice?): string
	if not item then return "default" end
	if image(item) then return item.kind end
	return item.kind .. " " .. assert(item.value)
end

-- see() accepts local raster files. Keep only short-lived samples, never
-- screenshots of the user's window, filenames, or actual tab titles.
local previews: {[string]: boolean} = {}
local function discard(path: string)
	if previews[path] then
		previews[path] = nil
		pcall(tern.fs.remove, path)
	end
end
tern.on("unload", function()
	for path in pairs(previews) do discard(path) end
end)

return function(prepare: Prepare, apply: Apply)
	tern.carly.export("prepare_tab", {
		sig = "(tabId: number) -> {tab: number, target: string, icon: string, background: string, preview: string?, guidance: string}",
		doc = selection .. [[ Before designing, return p.guidance once per batch in a separate call. Inspect saved art with see(p.preview). ]] .. art,
	}, function(id: number?, cx: WindowCx, call: ExportCall)
		assert(type(id) == "number" and id % 1 == 0, "prepare_tab requires a numeric tab ID. " .. selection)
		local tab, target, style = prepare(cx, id)
		local result = {
			tab = tab, target = target, guidance = guidance, preview = nil :: string?,
			icon = summary(style.icon), background = summary(style.background),
		}
		if tern.runtime.os ~= "macos" or not (image(style.icon) or image(style.background)) then return result end
		local path = tern.plugin.data .. "/sample-" .. tern.sha256(cx:window_key() .. "/" .. target) .. ".png"
		local ok = pcall(Editor.preview, cx, {name = "Tab title", icon = style.icon, background = style.background}, function(png: string?)
			if call.cancelled then return end
			if png and png:sub(1, 8) == "\137PNG\r\n\26\n" and pcall(tern.fs.write, path, png) then
				previews[path] = true
				tern.timer(120000, function() discard(path) end)
				result.preview = path
				result.guidance = "If not shown yet, call see(p.preview) before designing. Unset fields are illustrative. " .. guidance
			end
			call:reply(result)
		end)
		if not ok then return result end
		return call:wait(40000)
	end)
	tern.carly.export("style_tab", {
		sig = "(target: string, changes: {icon?: {kind, value?}, background?: {kind, value?}}) -> number",
		doc = usage .. "\n" .. [[Set either field or both. Use "svg" (raw, 128 KiB), "png" (base64, 512 KiB decoded), or "default" to reset. Icons also take "emoji". Backgrounds take "color", "dots", "grid", "stripes" with #RRGGBB. Example changes = {icon={kind="svg",value=iconSvg},background={kind="svg",value=sceneSvg}}. ]] .. review,
	}, function(target: string, changes: any, cx: WindowCx, _call: ExportCall)
		return apply(cx, target, changes)
	end)
end
