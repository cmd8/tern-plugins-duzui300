--!strict

local Ipc = require("./lib/ipc")
local ColabCli = require("./lib/colab_cli")

local BLOCK_KIND = "notebook-colab.notebook"

local CLAIMED_ORIGINS: { [string]: boolean } = {
	files = true,
	palette = true,
	link = true,
	system = true,
	drop = true,
}

local HARDWARE_PRESETS: { PickItem } = {
	{ label = "CPU (Standard)", detail = "Standard CPU runtime", icon = "cpu", gpu = nil, tpu = nil, high_mem = false },
	{ label = "T4 GPU", detail = "NVIDIA T4 GPU", icon = "cpu", gpu = "T4", tpu = nil, high_mem = false },
	{ label = "L4 GPU", detail = "NVIDIA L4 GPU", icon = "cpu", gpu = "L4", tpu = nil, high_mem = false },
	{ label = "A100 GPU", detail = "NVIDIA A100 GPU", icon = "cpu", gpu = "A100", tpu = nil, high_mem = false },
	{ label = "H100 GPU", detail = "NVIDIA H100 GPU", icon = "cpu", gpu = "H100", tpu = nil, high_mem = false },
	{ label = "v5e1 TPU", detail = "Google Cloud v5e1 TPU", icon = "cpu", gpu = nil, tpu = "v5e1", high_mem = false },
	{ label = "T4 High-RAM", detail = "NVIDIA T4 GPU with High-RAM", icon = "cpu", gpu = "T4", tpu = nil, high_mem = true },
}

local function send_pane_ipc(cx: WindowCx, pane: number?, action: string, payload: { [string]: any }?)
	if pane == nil then
		return
	end
	local ok, err = pcall(function()
		cx.session:event(pane, Ipc.make_event(action, payload, tern.json.encode))
	end)
	if not ok and tern.log and tern.log.warn then
		tern.log.warn(string.format("send_pane_ipc(%s) failed: %s", action, tostring(err)))
	end
end

local function filter_active_sessions(sessions: any): { ColabCli.SessionRow }
	local active: { ColabCli.SessionRow } = {}
	if type(sessions) ~= "table" then
		return active
	end
	for _, row in ipairs(sessions :: { any }) do
		if type(row) == "table" and type(row.name) == "string" and row.name ~= "" and row.orphaned ~= true then
			table.insert(active, row :: ColabCli.SessionRow)
		end
	end
	return active
end

local in_flight_ops: { [string]: boolean } = {}

local flow_pick_session: (cx: WindowCx, pane: number?, current_session: string?) -> ()
local flow_create_session: (cx: WindowCx, pane: number?) -> ()
local flow_stop_session_confirm: (cx: WindowCx, pane: number?, session_name: string) -> ()
local flow_stop_session_choose: (cx: WindowCx, pane: number?, preloaded: { ColabCli.SessionRow }?) -> ()

flow_stop_session_confirm = function(cx: WindowCx, pane: number?, session_name: string)
	local safe = ColabCli.sanitize_session_name(session_name)
	if safe == nil then
		cx:toast("warning", "Invalid session name", session_name)
		return
	end
	cx:pick({
		placeholder = "Confirm stopping Colab session '" .. safe .. "'",
		icon = "warn",
		action = "confirm",
		items = {
			{
				label = "Cancel",
				detail = "Keep '" .. safe .. "' running",
				icon = "x",
				confirm = false,
			},
			{
				label = "Stop session '" .. safe .. "' (terminates remote VM)",
				detail = "Stops billing and discards all kernel memory",
				icon = "stop",
				confirm = true,
			},
		},
	}):next(function(choice, _err, next_cx)
		if choice == nil or next_cx == nil or choice.confirm ~= true then
			return
		end
		local op_key = "stop:" .. safe
		if in_flight_ops[op_key] then
			next_cx:toast("info", "Already stopping Colab session…", safe)
			return
		end
		in_flight_ops[op_key] = true
		next_cx:toast("info", "Stopping Colab session…", safe)
		next_cx.hosts
			:send(nil, { op = "stop_session", name = safe }, { timeout_ms = 75000 })
			:next(function(resp, send_err, done_cx)
				in_flight_ops[op_key] = nil
				if done_cx == nil then
					return
				end
				if send_err ~= nil then
					done_cx:toast("error", "Could not stop session", tostring(send_err))
					return
				end
				if type(resp) == "table" and resp.ok == true then
					done_cx:toast("success", "Stopped Colab session", safe)
					send_pane_ipc(done_cx, pane, "session_stopped", { session = safe })
				else
					local detail = if type(resp) == "table" and type(resp.detail) == "string"
						then resp.detail
						else "Failed to stop session."
					done_cx:toast("error", "Stop session failed", detail)
				end
			end)
	end)
end

flow_stop_session_choose = function(cx: WindowCx, pane: number?, preloaded: { ColabCli.SessionRow }?)
	local function show_list(list_cx: WindowCx, rows: { ColabCli.SessionRow })
		if #rows == 0 then
			list_cx:toast("info", "No active Colab sessions", "Nothing to stop.")
			return
		end
		local items: { PickItem } = {}
		for _, row in ipairs(rows) do
			table.insert(items, {
				label = row.name,
				detail = string.format("%s · %s · %s", row.hardware, row.shape, row.variant),
				icon = "stop",
				session = row.name,
			})
		end
		list_cx:pick({
			placeholder = "Select a Colab session to stop…",
			icon = "stop",
			action = "next",
			items = items,
		}):next(function(picked, _err, next_cx)
			if picked == nil or next_cx == nil or type(picked.session) ~= "string" then
				return
			end
			flow_stop_session_confirm(next_cx, pane, picked.session)
		end)
	end

	if preloaded ~= nil then
		show_list(cx, preloaded)
		return
	end

	cx.hosts:send(nil, { op = "list_sessions" }, { timeout_ms = 30000 }):next(function(resp, err, next_cx)
		if next_cx == nil then
			return
		end
		if err ~= nil then
			next_cx:toast("error", "Colab sessions", tostring(err))
			return
		end
		if type(resp) ~= "table" or resp.ok ~= true then
			local detail = if type(resp) == "table" and type(resp.detail) == "string"
				then resp.detail
				else "Failed to query Colab sessions."
			next_cx:toast("warning", "Colab sessions", detail)
			return
		end
		show_list(next_cx, filter_active_sessions(resp.sessions))
	end)
end

flow_create_session = function(cx: WindowCx, pane: number?)
	cx:prompt({
		placeholder = "New Colab session name (e.g. ml-work)",
		icon = "server",
		action = "next",
	}):next(function(raw_name, _err, name_cx)
		if raw_name == nil or name_cx == nil then
			return
		end
		local safe = ColabCli.sanitize_session_name(raw_name)
		if safe == nil then
			name_cx:toast(
				"warning",
				"Invalid session name",
				"Start with a letter/digit and use only letters, digits, -, _, . (max 64 chars)."
			)
			return
		end
		name_cx:pick({
			placeholder = "Select hardware for '" .. safe .. "'",
			icon = "cpu",
			action = "create",
			items = HARDWARE_PRESETS,
		}):next(function(hw, _hw_err, hw_cx)
			if hw == nil or hw_cx == nil then
				return
			end
			local op_key = "create:" .. safe
			if in_flight_ops[op_key] then
				hw_cx:toast("info", "Already provisioning Colab session…", safe)
				return
			end
			in_flight_ops[op_key] = true
			hw_cx:toast("info", "Provisioning Colab session…", safe .. " (" .. hw.label .. ")")
			hw_cx.hosts
				:send(nil, {
					op = "create_session",
					name = safe,
					gpu = hw.gpu,
					tpu = hw.tpu,
					high_mem = hw.high_mem == true,
				}, { timeout_ms = 135000 })
				:next(function(resp, send_err, done_cx)
					in_flight_ops[op_key] = nil
					if done_cx == nil then
						return
					end
					if send_err ~= nil then
						done_cx:toast("error", "Could not create session", tostring(send_err))
						return
					end
					if type(resp) == "table" and resp.ok == true then
						done_cx:toast("success", "Colab session ready", safe)
						send_pane_ipc(done_cx, pane, "set_session", { session = safe })
					else
						local detail = if type(resp) == "table" and type(resp.detail) == "string"
							then resp.detail
							else "Failed to provision session."
						done_cx:toast("error", "Create session failed", detail)
					end
				end)
		end)
	end)
end

flow_pick_session = function(cx: WindowCx, pane: number?, current_session: string?)
	cx.hosts:send(nil, { op = "list_sessions" }, { timeout_ms = 30000 }):next(function(resp, err, next_cx)
		if next_cx == nil then
			return
		end
		if err ~= nil then
			next_cx:toast("error", "Colab sessions", tostring(err))
			return
		end

		local active: { ColabCli.SessionRow } = {}
		local problem_kind: string? = nil
		local detail: string? = nil
		if type(resp) == "table" then
			active = filter_active_sessions(resp.sessions)
			if type(resp.problem_kind) == "string" then
				problem_kind = resp.problem_kind
			end
			if type(resp.detail) == "string" then
				detail = resp.detail
			end
		end

		if problem_kind == "auth" then
			next_cx:toast(
				"warning",
				"Google Colab sign-in required",
				"Run 'colab usage' in a terminal to sign in, then refresh."
			)
		elseif problem_kind ~= nil and detail ~= nil then
			next_cx:toast("warning", "Colab sessions", detail)
		end

		local items: { PickItem } = {}
		for _, row in ipairs(active) do
			table.insert(items, {
				label = row.name,
				detail = string.format("%s · %s · %s", row.hardware, row.shape, row.variant),
				group = "Active Colab sessions",
				icon = "server",
				current = current_session ~= nil and row.name == current_session,
				kind = "session",
				session = row.name,
			})
		end

		if current_session ~= nil and current_session ~= "" then
			table.insert(items, {
				label = "Disconnect from '" .. current_session .. "'",
				detail = "Detach this notebook without stopping the remote VM",
				group = "Actions",
				icon = "slash",
				kind = "disconnect",
			})
		end

		table.insert(items, {
			label = "+ Create new Colab session...",
			detail = "Provision a new remote runtime (uses compute units)",
			group = "Actions",
			icon = "plus",
			kind = "create",
		})
		table.insert(items, {
			label = "Refresh sessions",
			detail = "Query google-colab-cli again",
			group = "Actions",
			icon = "repeat",
			kind = "refresh",
		})
		if #active > 0 then
			table.insert(items, {
				label = "Stop a session...",
				detail = "Terminate an active remote Colab VM",
				group = "Actions",
				icon = "stop",
				kind = "stop_menu",
			})
		end

		next_cx:pick({
			placeholder = if #active > 0
				then "Pick a Colab session…"
				else "No active Colab sessions — create one or refresh",
			icon = "server",
			action = "select",
			items = items,
		}):next(function(choice, _pick_err, pick_cx)
			if choice == nil or pick_cx == nil then
				return
			end
			if choice.kind == "session" and type(choice.session) == "string" then
				send_pane_ipc(pick_cx, pane, "set_session", { session = choice.session })
			elseif choice.kind == "disconnect" then
				send_pane_ipc(pick_cx, pane, "set_session", { session = nil })
			elseif choice.kind == "create" then
				flow_create_session(pick_cx, pane)
			elseif choice.kind == "refresh" then
				flow_pick_session(pick_cx, pane, current_session)
			elseif choice.kind == "stop_menu" then
				flow_stop_session_choose(pick_cx, pane, active)
			end
		end)
	end)
end

local function flow_confirm_interrupt_shared(cx: WindowCx, pane: number?, session_name: string)
	cx:pick({
		placeholder = "Interrupt shared kernel '" .. session_name .. "'?",
		icon = "warn",
		action = "confirm",
		items = {
			{
				label = "Cancel",
				detail = "Let the other notebook pane finish",
				icon = "x",
				confirm = false,
			},
			{
				label = "Interrupt shared kernel '" .. session_name .. "'",
				detail = "Sends KeyboardInterrupt to another notebook's running cell",
				icon = "stop",
				confirm = true,
			},
		},
	}):next(function(choice, _err, next_cx)
		if choice ~= nil and next_cx ~= nil and choice.confirm == true then
			send_pane_ipc(next_cx, pane, "interrupt", { force = true })
		end
	end)
end

tern.route.open(function(req: OpenRequest, _cx: WindowCx): RouteDecision?
	if not string.match(string.lower(req.path), "%.ipynb$") then
		return nil
	end
	if not CLAIMED_ORIGINS[req.origin] or req.how == "replace" then
		return nil
	end
	return { block = BLOCK_KIND, args = { req.path } }
end)

tern.route.link(function(link: LinkRequest, cx: WindowCx): RouteDecision?
	local parsed = Ipc.parse_link(link.url)
	if parsed == nil then
		return nil
	end
	local pane = tonumber(parsed.params.pane) or link.pane or cx.session:focused()

	if parsed.action == "pick_session" then
		local current = if parsed.params.current ~= nil and parsed.params.current ~= ""
			then parsed.params.current
			else nil
		flow_pick_session(cx, pane, current)
		return { handled = true }
	elseif parsed.action == "create_session" then
		flow_create_session(cx, pane)
		return { handled = true }
	elseif parsed.action == "stop_session" then
		local target = parsed.params.session
		if target ~= nil and target ~= "" then
			flow_stop_session_confirm(cx, pane, target)
		else
			flow_stop_session_choose(cx, pane, nil)
		end
		return { handled = true }
	elseif parsed.action == "confirm_interrupt_shared" then
		flow_confirm_interrupt_shared(cx, pane, parsed.params.session or "Colab")
		return { handled = true }
	end

	return { handled = true }
end)

tern.command({
	id = "run_all",
	title = "Colab Notebook: Run All Cells",
	icon = "fast-forward",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		send_pane_ipc(cx, cx.session:focused(), "run_all")
	end,
})

tern.command({
	id = "pick_session",
	title = "Colab Notebook: Pick Colab Session",
	icon = "server",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		flow_pick_session(cx, cx.session:focused(), nil)
	end,
})

tern.command({
	id = "create_session",
	title = "Colab Notebook: New Colab Session",
	icon = "plus",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		flow_create_session(cx, cx.session:focused())
	end,
})

tern.command({
	id = "restart_kernel",
	title = "Colab Notebook: Restart Kernel",
	icon = "repeat",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		send_pane_ipc(cx, cx.session:focused(), "restart_kernel")
	end,
})

tern.command({
	id = "interrupt_kernel",
	title = "Colab Notebook: Interrupt Kernel",
	icon = "stop",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		send_pane_ipc(cx, cx.session:focused(), "interrupt", { force = false })
	end,
})

tern.command({
	id = "stop_session",
	title = "Colab Notebook: Stop Colab Session",
	icon = "stop",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		flow_stop_session_choose(cx, cx.session:focused(), nil)
	end,
})

tern.command({
	id = "save",
	title = "Colab Notebook: Save Notebook",
	icon = "save",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		send_pane_ipc(cx, cx.session:focused(), "save")
	end,
})

tern.command({
	id = "retry_bridge",
	title = "Colab Notebook: Retry Streaming Bridge",
	icon = "repeat",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		send_pane_ipc(cx, cx.session:focused(), "retry_bridge")
	end,
})
