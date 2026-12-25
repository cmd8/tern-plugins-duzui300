--!strict
-- The picker, Carly and saved records share a format. Omitted fields are
-- unchanged. Only an explicit default removes a field.
export type Choice = { kind: string, value: string? }
export type Style = { icon: Choice?, background: Choice? }

local function choice(field: string, item: any): Choice?
	assert(type(item) == "table", "Expected an appearance choice for " .. field)
	local kind, value = item.kind, item.value
	if kind == "default" then return nil end
	assert(type(value) == "string" and #value > 0, "Missing value for " .. field)
	if kind == "png" then
		local bytes = tern.base64.decode(value)
		assert(#bytes <= 512 * 1024 and bytes:sub(1, 8) == "\137PNG\r\n\26\n"
			and bytes:sub(13, 16) == "IHDR" and bytes:sub(-8, -5) == "IEND",
			"Expected a base64 PNG up to 512 KiB decoded")
		value = tern.base64.encode(bytes)
	elseif kind == "svg" then
		assert(#value <= 128 * 1024, "SVG exceeds 128 KiB")
		value = value:gsub("^%s*<%?xml.-%?>", "")
		assert(value:match("^%s*<svg[%s>]") and value:match("</svg>%s*$"), "Expected complete SVG markup")
	elseif field == "icon" and kind == "emoji" then
		assert(#value <= 64 and utf8.len(value) and value:match("^[^%z\1-\127]+$"), "Expected an emoji")
	elseif field == "background" and (kind == "color" or kind == "stripes" or kind == "dots" or kind == "grid") then
		assert(value:match("^#%x%x%x%x%x%x$"), "Use a six-digit #RRGGBB color")
		value = value:upper()
	else
		error("Unsupported " .. field .. " kind")
	end
	return {kind = kind, value = value}
end

local function merge(current: Style, patch: any): Style
	assert(type(patch) == "table" and next(patch) ~= nil, "Expected icon or background")
	local result: Style = {icon = current.icon, background = current.background}
	for field, item in pairs(patch) do
		if field == "icon" then
			result.icon = choice("icon", item)
		elseif field == "background" then
			result.background = choice("background", item)
		else
			error("Unknown appearance field " .. tostring(field))
		end
	end
	return result
end

return {merge = merge}
