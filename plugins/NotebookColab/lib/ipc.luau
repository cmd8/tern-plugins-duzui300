--!strict

export type ParsedLink = {
	action: string,
	params: { [string]: string },
}

export type IpcEvent = {
	ev: "action",
	id: string,
	act: string,
	value: string?,
}

local Ipc = {}

Ipc.SCHEME = "tern-notebook-colab"
Ipc.NODE_ID = "__nb_ipc__"
local PREFIX = Ipc.SCHEME .. "://"

function Ipc.url_encode(s: string): string
	local encoded = string.gsub(s, "([^%w%-_%.~])", function(ch: string): string
		return string.format("%%%02X", string.byte(ch))
	end)
	return encoded
end

function Ipc.url_decode(s: string): string
	local with_spaces = string.gsub(s, "+", " ")
	local decoded = string.gsub(with_spaces, "%%(%x%x)", function(hex: string): string
		local code = tonumber(hex, 16)
		if code ~= nil then
			return string.char(code)
		end
		return "%" .. hex
	end)
	return decoded
end

function Ipc.encode_link(action: string, params: { [string]: string? }?): string
	local base = PREFIX .. Ipc.url_encode(action)
	if params == nil then
		return base
	end
	local keys: { string } = {}
	for k, v in pairs(params) do
		if v ~= nil then
			table.insert(keys, k)
		end
	end
	if #keys == 0 then
		return base
	end
	table.sort(keys)
	local parts: { string } = {}
	for i, k in ipairs(keys) do
		local v = params[k] :: string
		parts[i] = Ipc.url_encode(k) .. "=" .. Ipc.url_encode(v)
	end
	return base .. "?" .. table.concat(parts, "&")
end

function Ipc.parse_link(url: string): ParsedLink?
	if string.sub(url, 1, #PREFIX) ~= PREFIX then
		return nil
	end
	local rest = string.sub(url, #PREFIX + 1)
	local hash_pos = string.find(rest, "#", 1, true)
	if hash_pos ~= nil then
		rest = string.sub(rest, 1, hash_pos - 1)
	end
	local qpos = string.find(rest, "?", 1, true)
	local action_raw: string
	local query: string?
	if qpos ~= nil then
		action_raw = string.sub(rest, 1, qpos - 1)
		query = string.sub(rest, qpos + 1)
	else
		action_raw = rest
		query = nil
	end
	action_raw = string.gsub(action_raw, "/+$", "")
	if action_raw == "" then
		return nil
	end
	local action = string.gsub(Ipc.url_decode(action_raw), "/+$", "")
	if action == "" then
		return nil
	end
	local params: { [string]: string } = {}
	if query ~= nil and query ~= "" then
		for pair in string.gmatch(query, "[^&]+") do
			local k, v = string.match(pair, "^([^=]+)=(.*)$")
			if k ~= nil and v ~= nil then
				params[Ipc.url_decode(k)] = Ipc.url_decode(v)
			else
				params[Ipc.url_decode(pair)] = ""
			end
		end
	end
	return {
		action = action,
		params = params,
	}
end

function Ipc.make_event(action: string, payload: { [string]: any }?, encode_fn: ((any) -> string)?): IpcEvent
	local encoded: string? = nil
	if payload ~= nil and encode_fn ~= nil then
		encoded = encode_fn(payload)
	end
	return {
		ev = "action",
		id = Ipc.NODE_ID,
		act = action,
		value = encoded,
	}
end

function Ipc.is_ipc_event(ev: any): boolean
	if type(ev) ~= "table" then
		return false
	end
	local t = ev :: { [any]: any }
	return t.ev == "action" and t.id == Ipc.NODE_ID and type(t.act) == "string" and t.act ~= ""
end

function Ipc.parse_event(ev: any, decode_fn: ((string) -> any)?): (string?, { [string]: any }?)
	if not Ipc.is_ipc_event(ev) then
		return nil, nil
	end
	local t = ev :: { [any]: any }
	local payload: { [string]: any } = {}
	if type(t.value) == "table" then
		payload = t.value :: { [string]: any }
	elseif type(t.value) == "string" and t.value ~= "" and decode_fn ~= nil then
		local ok, decoded = pcall(decode_fn, t.value)
		if ok and type(decoded) == "table" then
			payload = decoded :: { [string]: any }
		end
	end
	return t.act :: string, payload
end

return Ipc
