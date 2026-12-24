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
local in_flight_ask: { [number]: boolean } = {}
local agent_pane_by_notebook: { [number]: number } = {}

local flow_pick_session: (cx: WindowCx, pane: number?, current_session: string?) -> ()
local flow_create_session: (cx: WindowCx, pane: number?) -> ()
local flow_stop_session_confirm: (cx: WindowCx, pane: number?, session_name: string) -> ()
local flow_stop_session_choose: (cx: WindowCx, pane: number?, preloaded: { ColabCli.SessionRow }?) -> ()

local function command_basename(cmd: string): string
	local trimmed = string.match(cmd, "^%s*(.-)%s*$") or ""
	trimmed = string.gsub(trimmed, '^"(.-)"$', "%1")
	trimmed = string.gsub(trimmed, "^'(.-)'$", "%1")
	local base = string.match(trimmed, "([^/\\]+)$") or trimmed
	local lower = string.lower(base)
	lower = string.gsub(lower, "%.exe$", "")
	lower = string.gsub(lower, "%.cmd$", "")
	lower = string.gsub(lower, "%.bat$", "")
	return lower
end

local function command_matches_agent(agent_cmd: string?, explicit_command: string?): boolean
	if explicit_command == nil or explicit_command == "" then
		return true
	end
	if type(agent_cmd) ~= "string" or agent_cmd == "" then
		return false
	end
	local actual_base = command_basename(agent_cmd)
	local expected_base = command_basename(explicit_command)
	return actual_base ~= "" and actual_base == expected_base
end

local function pane_exists(cx: WindowCx, pane_id: number): boolean
	local ok, panes = pcall(function()
		return cx.session:panes()
	end)
	if not ok or type(panes) ~= "table" then
		return false
	end
	for _, p in ipairs(panes) do
		if type(p) == "table" and p.pane == pane_id then
			return true
		end
	end
	return false
end

local function flow_ask_agent(
	cx: WindowCx,
	pane: number?,
	cell_id: string?,
	explicit_command: string?,
	intent: string?,
	direct: boolean?
)
	if pane == nil then
		cx:toast("warning", "Ask Agent", "Focus a Colab Notebook pane first.")
		return
	end
	if in_flight_ask[pane] then
		return
	end

	local function dispatch(run_cx: WindowCx, resolved_intent: string, instruction: string?)
		if in_flight_ask[pane] then
			return
		end
		in_flight_ask[pane] = true
		local send_ok, send_err = pcall(function()
			run_cx.hosts
				:send(nil, {
					op = "prepare_agent_context",
					pane = pane,
					cell_id = cell_id,
					intent = resolved_intent,
					instruction = instruction,
				}, { timeout_ms = 15000 })
				:next(function(resp, err, next_cx)
					local still_in_flight = in_flight_ask[pane] == true
					in_flight_ask[pane] = nil
					if not still_in_flight or next_cx == nil or not pane_exists(next_cx, pane) then
						return
					end
					if err ~= nil then
						next_cx:toast("error", "Ask Agent", tostring(err))
						return
					end
					if type(resp) ~= "table" or resp.ok ~= true or type(resp.prompt) ~= "string" then
						local detail = if type(resp) == "table" and type(resp.detail) == "string"
							then resp.detail
							else "Could not prepare notebook context."
						next_cx:toast("warning", "Ask Agent", detail)
						return
					end

					local existing_pane = agent_pane_by_notebook[pane]
					if existing_pane ~= nil then
						local list_ok, agents = pcall(function()
							return next_cx.agents:list()
						end)
						local matched: AgentBlock? = nil
						if list_ok and type(agents) == "table" then
							for _, ag in ipairs(agents) do
								if ag.pane == existing_pane and ag.state ~= "exited" then
									matched = ag
									break
								end
							end
						end
						if matched == nil then
							agent_pane_by_notebook[pane] = nil
							send_pane_ipc(next_cx, pane, "copilot_status", { alive = false })
						elseif command_matches_agent(matched.command, explicit_command) then
							local ask_ok, ask_res = pcall(function()
								return next_cx.agents:try_ask(existing_pane, resp.prompt)
							end)
							if ask_ok and type(ask_res) == "table" then
								if ask_res.status == "accepted" or ask_res.status == "queued" then
									send_pane_ipc(next_cx, pane, "copilot_status", { alive = true })
									next_cx:toast("info", "Sent notebook context to Agent")
									return
								elseif ask_res.status == "busy" then
									send_pane_ipc(next_cx, pane, "copilot_status", { alive = true })
									next_cx:toast(
										"warning",
										"Agent pane is busy",
										"Wait for the current turn to finish before sending another prompt."
									)
									return
								end
							end
							agent_pane_by_notebook[pane] = nil
							send_pane_ipc(next_cx, pane, "copilot_status", { alive = false })
						end
					end

					local cwd = if type(resp.cwd) == "string" and resp.cwd ~= "" then resp.cwd else "."
					local start_ok, new_pane_or_err = pcall(function()
						return next_cx.agents:start({
							prompt = resp.prompt,
							cwd = cwd,
							command = explicit_command,
							how = "split",
						})
					end)
					if start_ok and type(new_pane_or_err) == "number" then
						agent_pane_by_notebook[pane] = new_pane_or_err
						send_pane_ipc(next_cx, pane, "copilot_status", { alive = true })
						next_cx:toast("info", "Opened Agent pane")
					else
						next_cx:toast("warning", "Could not start Agent pane", tostring(new_pane_or_err))
					end
				end)
		end)
		if not send_ok then
			in_flight_ask[pane] = nil
			run_cx:toast("error", "Ask Agent", tostring(send_err))
		end
	end

	if direct == true then
		local resolved = if intent ~= nil and intent ~= "" then intent else "general"
		dispatch(cx, resolved, nil)
		return
	end

	cx:prompt({
		placeholder = "Ask Agent (Enter to review/fix, Esc to cancel)…",
		icon = "sparkle",
		action = "send",
	}):next(function(raw, _err, prompt_cx)
		if raw == nil or prompt_cx == nil then
			return
		end
		local trimmed = string.match(raw, "^%s*(.-)%s*$") or ""
		if trimmed ~= "" then
			dispatch(prompt_cx, "custom", trimmed)
		else
			dispatch(prompt_cx, "general", nil)
		end
	end)
end

local function flow_copy_mcp_command(cx: WindowCx)
	cx.hosts:send(nil, { op = "get_mcp_command" }, { timeout_ms = 15000 }):next(function(resp, err, next_cx)
		if next_cx == nil then
			return
		end
		if err ~= nil then
			next_cx:toast("error", "MCP config", tostring(err))
			return
		end
		if type(resp) ~= "table" or resp.ok ~= true or type(resp.command) ~= "string" then
			next_cx:toast("warning", "MCP config", "Could not build Claude Code MCP command.")
			return
		end
		next_cx:copy(resp.command)
		next_cx:toast("success", "Copied Claude Code MCP command", resp.command)
	end)
end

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
	elseif parsed.action == "ask_agent" then
		local cell = if parsed.params.cell ~= nil and parsed.params.cell ~= ""
			then parsed.params.cell
			else nil
		local command = if parsed.params.command ~= nil and parsed.params.command ~= ""
			then parsed.params.command
			else nil
		local intent = if parsed.params.intent ~= nil and parsed.params.intent ~= ""
			then parsed.params.intent
			else nil
		local direct = parsed.params.direct == "1" or parsed.params.direct == "true"
		flow_ask_agent(cx, pane, cell, command, intent, direct)
		return { handled = true }
	elseif parsed.action == "copy_mcp_config" then
		flow_copy_mcp_command(cx)
		return { handled = true }
	end

	return { handled = true }
end)

tern.on("pane_closed", function(ev: PaneLifecycleEvent, cx: WindowCx)
	local closed = ev.pane
	in_flight_ask[closed] = nil
	agent_pane_by_notebook[closed] = nil
	for nb_pane, agent_pane in pairs(agent_pane_by_notebook) do
		if agent_pane == closed then
			agent_pane_by_notebook[nb_pane] = nil
			send_pane_ipc(cx, nb_pane, "copilot_status", { alive = false })
		end
	end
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
	id = "run_above",
	title = "Colab Notebook: Run Above Selected Cell",
	icon = "arrow-up",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		send_pane_ipc(cx, cx.session:focused(), "run_above")
	end,
})

tern.command({
	id = "run_below",
	title = "Colab Notebook: Run Below Selected Cell",
	icon = "arrow-down",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		send_pane_ipc(cx, cx.session:focused(), "run_below")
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

tern.command({
	id = "ask_agent",
	title = "Colab Notebook: Ask Agent (Notebook)",
	icon = "sparkle",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		flow_ask_agent(cx, cx.session:focused(), nil, nil, nil, false)
	end,
})

tern.command({
	id = "ask_cell",
	title = "Colab Notebook: Ask Agent (Selected Cell)",
	icon = "sparkle",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		flow_ask_agent(cx, cx.session:focused(), "__selected__", nil, nil, false)
	end,
})

tern.command({
	id = "ask_claude",
	title = "Colab Notebook: Ask Claude Code (Split)",
	icon = "sparkle",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		flow_ask_agent(cx, cx.session:focused(), nil, "claude", nil, false)
	end,
})

tern.command({
	id = "reload_disk",
	title = "Colab Notebook: Reload from Disk",
	icon = "repeat",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		send_pane_ipc(cx, cx.session:focused(), "reload_disk")
	end,
})

tern.command({
	id = "copy_mcp_config",
	title = "Colab Notebook: Copy Claude Code MCP Command",
	icon = "copy",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		flow_copy_mcp_command(cx)
	end,
})
