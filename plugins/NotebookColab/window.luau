--!strict

local Ipc = require("./lib/ipc")
local ColabCli = require("./lib/colab_cli")
local CopilotLink = require("./lib/copilot_link")

local BLOCK_KIND = "notebook-colab.notebook"
local KV_DEFAULT_ACP_PRESET = "nb_default_acp_preset"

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
local pending_prompts_by_notebook: { [number]: { CopilotLink.QueuedPrompt } } = {}
local manually_disconnected: { [number]: boolean } = {}
local last_copilot_status_sig: { [number]: string } = {}

local flow_pick_session: (cx: WindowCx, pane: number?, current_session: string?) -> ()
local flow_create_session: (cx: WindowCx, pane: number?) -> ()
local flow_stop_session_confirm: (cx: WindowCx, pane: number?, session_name: string) -> ()
local flow_stop_session_choose: (cx: WindowCx, pane: number?, preloaded: { ColabCli.SessionRow }?) -> ()
local flow_pick_agent: (cx: WindowCx, pane: number?) -> ()

local function get_default_preset_id(): CopilotLink.CopilotPresetId
	local ok, val = pcall(function()
		if tern.kv ~= nil and type(tern.kv.get) == "function" then
			return tern.kv.get(KV_DEFAULT_ACP_PRESET)
		end
		return nil
	end)
	if ok and type(val) == "string" and val ~= "" then
		return CopilotLink.get_preset(val).id
	end
	return CopilotLink.DEFAULT_PRESET_ID
end

local function set_default_preset_id(preset_id: CopilotLink.CopilotPresetId)
	pcall(function()
		if tern.kv ~= nil and type(tern.kv.set) == "function" then
			tern.kv.set(KV_DEFAULT_ACP_PRESET, preset_id)
		end
	end)
end

local function list_candidate_agents(
	cx: WindowCx,
	preloaded_panes: { PaneInfo }?
): { CopilotLink.CandidateAgent }
	local out: { CopilotLink.CandidateAgent } = {}
	local agents_ok, agents = pcall(function()
		return cx.agents:list()
	end)
	if not agents_ok or type(agents) ~= "table" then
		return out
	end

	local pane_map: { [number]: any } = {}
	local panes_list: any = preloaded_panes
	if panes_list == nil then
		local panes_ok, fetched = pcall(function()
			return cx.session:panes()
		end)
		if panes_ok and type(fetched) == "table" then
			panes_list = fetched
		end
	end
	if type(panes_list) == "table" then
		for _, p in ipairs(panes_list :: { any }) do
			if type(p) == "table" and type(p.pane) == "number" then
				pane_map[p.pane] = p
			end
		end
	end

	for _, ag in ipairs(agents :: { any }) do
		if type(ag) == "table" and type(ag.pane) == "number" then
			local p_info = pane_map[ag.pane]
			local tab_id: number? = if p_info ~= nil and type(p_info.tab) == "number" then p_info.tab else nil
			if tab_id == nil then
				local tok, tval = pcall(function()
					return cx.session:tab_of(ag.pane)
				end)
				if tok and type(tval) == "number" then
					tab_id = tval
				end
			end
			local cwd: string? = if type(ag.cwd) == "string" and ag.cwd ~= ""
				then ag.cwd
				elseif p_info ~= nil and type(p_info.cwd) == "string" and p_info.cwd ~= "" then p_info.cwd
				else nil
			local title: string? = if p_info ~= nil and type(p_info.title) == "string" and p_info.title ~= ""
				then p_info.title
				elseif type(ag.title) == "string" and ag.title ~= "" then ag.title
				else nil
			local cmd: string? = if type(ag.command) == "string" and ag.command ~= "" then ag.command else nil
			local st: string = if type(ag.state) == "string" and ag.state ~= "" then ag.state else "idle"
			table.insert(out, {
				pane = ag.pane,
				tab = tab_id,
				cwd = cwd,
				command = cmd,
				title = title,
				state = st,
			})
		end
	end
	return out
end

local function get_notebook_pane_info(
	cx: WindowCx,
	nb_pane: number,
	preloaded_panes: { PaneInfo }?
): (number?, string?)
	local tab_id: number? = nil
	local cwd: string? = nil
	local panes_list: any = preloaded_panes
	if panes_list == nil then
		local panes_ok, fetched = pcall(function()
			return cx.session:panes()
		end)
		if panes_ok and type(fetched) == "table" then
			panes_list = fetched
		end
	end
	if type(panes_list) == "table" then
		for _, p in ipairs(panes_list :: { any }) do
			if type(p) == "table" and p.pane == nb_pane then
				if type(p.tab) == "number" then
					tab_id = p.tab
				end
				if type(p.cwd) == "string" and p.cwd ~= "" then
					cwd = p.cwd
				end
				break
			end
		end
	end
	if tab_id == nil then
		local tok, tval = pcall(function()
			return cx.session:tab_of(nb_pane)
		end)
		if tok and type(tval) == "number" then
			tab_id = tval
		end
	end
	return tab_id, cwd
end

local function get_queue_len(nb_pane: number): number
	local q = pending_prompts_by_notebook[nb_pane]
	return if q ~= nil then #q else 0
end

local function copilot_status_sig(status: CopilotLink.CopilotStatus): string
	return tostring(status.alive)
		.. "|"
		.. tostring(status.pane or "")
		.. "|"
		.. tostring(status.agent_name or "")
		.. "|"
		.. tostring(status.title or "")
		.. "|"
		.. tostring(status.state)
		.. "|"
		.. tostring(status.queued)
end

local function send_copilot_status(
	cx: WindowCx,
	nb_pane: number,
	status: CopilotLink.CopilotStatus,
	force_send: boolean?
)
	local sig = copilot_status_sig(status)
	if not force_send and last_copilot_status_sig[nb_pane] == sig then
		return
	end
	last_copilot_status_sig[nb_pane] = sig
	send_pane_ipc(cx, nb_pane, "copilot_status", status)
end

local function drop_notebook_queue(
	cx: WindowCx?,
	nb_pane: number,
	title: string,
	detail_prefix: string?
): number
	local queue = pending_prompts_by_notebook[nb_pane]
	if queue == nil then
		return 0
	end
	local dropped = CopilotLink.clear_queue(queue)
	pending_prompts_by_notebook[nb_pane] = nil
	if dropped > 0 and cx ~= nil then
		cx:toast(
			"warning",
			title,
			string.format(
				"%sDropped %d queued prompt%s.",
				detail_prefix or "",
				dropped,
				if dropped == 1 then "" else "s"
			)
		)
	end
	return dropped
end

local function sorted_bound_notebooks(agent_pane: number): { number }
	local list: { number } = {}
	for nb_pane, bound_agent in pairs(agent_pane_by_notebook) do
		if bound_agent == agent_pane then
			table.insert(list, nb_pane)
		end
	end
	table.sort(list)
	return list
end

local function push_copilot_status(
	cx: WindowCx,
	nb_pane: number,
	preloaded_cands: { CopilotLink.CandidateAgent }?,
	nb_tab: number?,
	nb_cwd: string?,
	force_send: boolean?
)
	local bound_before = agent_pane_by_notebook[nb_pane]
	if bound_before == nil and manually_disconnected[nb_pane] then
		send_copilot_status(cx, nb_pane, CopilotLink.build_status(nil, 0), force_send)
		return
	end

	local cands = preloaded_cands
	local resolved_tab = nb_tab
	local resolved_cwd = nb_cwd
	if cands == nil then
		local panes_ok, panes = pcall(function()
			return cx.session:panes()
		end)
		local pane_list: { PaneInfo }? = if panes_ok and type(panes) == "table" then (panes :: { PaneInfo }) else nil
		cands = list_candidate_agents(cx, pane_list)
		if resolved_tab == nil and resolved_cwd == nil then
			resolved_tab, resolved_cwd = get_notebook_pane_info(cx, nb_pane, pane_list)
		end
	elseif resolved_tab == nil and resolved_cwd == nil then
		resolved_tab, resolved_cwd = get_notebook_pane_info(cx, nb_pane, nil)
	end

	local matched, auto_bound = CopilotLink.resolve_target(
		bound_before,
		resolved_tab,
		resolved_cwd,
		cands :: { CopilotLink.CandidateAgent },
		nil
	)

	if auto_bound and matched ~= nil then
		if bound_before ~= nil and bound_before ~= matched.pane then
			drop_notebook_queue(cx, nb_pane, "Connected Agent exited", "Switched to another Agent. ")
		end
		agent_pane_by_notebook[nb_pane] = matched.pane
	elseif bound_before ~= nil and matched == nil then
		agent_pane_by_notebook[nb_pane] = nil
		drop_notebook_queue(cx, nb_pane, "Connected Agent exited")
	end

	local status = CopilotLink.build_status(matched, get_queue_len(nb_pane))
	send_copilot_status(cx, nb_pane, status, force_send)
end

local function sync_all_notebook_panes(cx: WindowCx)
	local panes_ok, panes = pcall(function()
		return cx.session:panes()
	end)
	if not panes_ok or type(panes) ~= "table" then
		return
	end
	local nb_panes: { any } = {}
	for _, p in ipairs(panes :: { any }) do
		if type(p) == "table" and p.kind == "plugin" and p.block == BLOCK_KIND and type(p.pane) == "number" then
			table.insert(nb_panes, p)
		end
	end
	if #nb_panes == 0 then
		return
	end
	local cands = list_candidate_agents(cx, panes :: { PaneInfo })
	for _, p in ipairs(nb_panes) do
		local nb_tab: number? = if type(p.tab) == "number" then p.tab else nil
		local nb_cwd: string? = if type(p.cwd) == "string" and p.cwd ~= "" then p.cwd else nil
		push_copilot_status(cx, p.pane, cands, nb_tab, nb_cwd, false)
	end
end

local function make_prompt_label(intent: string, cell_index: number?): string
	if intent == "fix_error" then
		return if cell_index ~= nil then ("Cell #" .. tostring(cell_index) .. " error") else "Error fix"
	elseif intent == "analyze_output" then
		return if cell_index ~= nil then ("Cell #" .. tostring(cell_index) .. " output") else "Output analysis"
	elseif intent == "custom" then
		return if cell_index ~= nil then ("Cell #" .. tostring(cell_index) .. " question") else "Question"
	end
	return if cell_index ~= nil then ("Cell #" .. tostring(cell_index)) else "Notebook summary"
end

local function flush_notebook_queue(
	cx: WindowCx,
	nb_pane: number,
	force_try: boolean?,
	preloaded_cands: { CopilotLink.CandidateAgent }?
): string?
	local bound_pane = agent_pane_by_notebook[nb_pane]
	local queue = pending_prompts_by_notebook[nb_pane]
	if bound_pane == nil or queue == nil or #queue == 0 then
		return nil
	end

	local cands = preloaded_cands or list_candidate_agents(cx, nil)
	local bound: CopilotLink.CandidateAgent? = nil
	for _, cand in ipairs(cands) do
		if cand.pane == bound_pane then
			bound = cand
			break
		end
	end

	if bound == nil or bound.state == "exited" then
		agent_pane_by_notebook[nb_pane] = nil
		drop_notebook_queue(cx, nb_pane, "Connected Agent closed")
		send_copilot_status(cx, nb_pane, CopilotLink.build_status(nil, 0), false)
		return "exited"
	end

	if force_try ~= true and (bound.state == "working" or bound.state == "waiting_input") then
		send_copilot_status(cx, nb_pane, CopilotLink.build_status(bound, #queue), false)
		return nil
	end

	local item = queue[1]
	local agent_name = CopilotLink.describe_agent(bound.command, bound.title)
	local ask_ok, ask_res = pcall(function()
		return cx.agents:try_ask(bound_pane, item.prompt)
	end)
	if ask_ok and type(ask_res) == "table" then
		if ask_res.status == "accepted" or ask_res.status == "queued" then
			CopilotLink.dequeue_prompt(queue)
			if #queue == 0 then
				pending_prompts_by_notebook[nb_pane] = nil
			end
			push_copilot_status(cx, nb_pane, nil)
			cx:toast("info", "Sent queued " .. item.label .. " to " .. agent_name)
			return ask_res.status
		elseif ask_res.status == "busy" then
			send_copilot_status(cx, nb_pane, CopilotLink.build_status(bound, #queue), false)
			return "busy"
		elseif ask_res.status == "exited" then
			agent_pane_by_notebook[nb_pane] = nil
			drop_notebook_queue(cx, nb_pane, agent_name .. " exited")
			send_copilot_status(cx, nb_pane, CopilotLink.build_status(nil, 0), false)
			return "exited"
		else
			CopilotLink.dequeue_prompt(queue)
			if #queue == 0 then
				pending_prompts_by_notebook[nb_pane] = nil
			end
			push_copilot_status(cx, nb_pane, nil)
			cx:toast("warning", "Could not deliver queued prompt", tostring(ask_res.status))
			return nil
		end
	else
		CopilotLink.dequeue_prompt(queue)
		if #queue == 0 then
			pending_prompts_by_notebook[nb_pane] = nil
		end
		push_copilot_status(cx, nb_pane, nil)
		cx:toast("warning", "Could not deliver queued prompt", tostring(ask_res))
		return nil
	end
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
	direct: boolean?,
	force_new: boolean?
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

					local cell_index: number? = if type(resp.cell_index) == "number" then resp.cell_index else nil
					local label = make_prompt_label(resolved_intent, cell_index)

					if force_new ~= true then
						local panes_ok, panes = pcall(function()
							return next_cx.session:panes()
						end)
						local pane_list: { PaneInfo }? = if panes_ok and type(panes) == "table"
							then (panes :: { PaneInfo })
							else nil
						local cands = list_candidate_agents(next_cx, pane_list)
						local nb_tab, nb_cwd = get_notebook_pane_info(next_cx, pane, pane_list)
						local target = CopilotLink.resolve_target(
							agent_pane_by_notebook[pane],
							nb_tab,
							nb_cwd,
							cands,
							explicit_command
						)
						if target ~= nil then
							manually_disconnected[pane] = nil
							agent_pane_by_notebook[pane] = target.pane
							local agent_name = CopilotLink.describe_agent(target.command, target.title)
							local ask_ok, ask_res = pcall(function()
								return next_cx.agents:try_ask(target.pane, resp.prompt)
							end)
							if ask_ok and type(ask_res) == "table" then
								if ask_res.status == "accepted" or ask_res.status == "queued" then
									push_copilot_status(next_cx, pane, nil)
									next_cx:toast("info", "Sent " .. label .. " to " .. agent_name)
									return
								elseif ask_res.status == "busy" then
									local queue = pending_prompts_by_notebook[pane]
									if queue == nil then
										queue = {}
										pending_prompts_by_notebook[pane] = queue
									end
									local enqueued = CopilotLink.enqueue_prompt(queue, resp.prompt, label)
									push_copilot_status(next_cx, pane, nil)
									if enqueued then
										next_cx:toast(
											"info",
											"Queued " .. label .. " for " .. agent_name,
											"Will send automatically when idle."
										)
									else
										next_cx:toast(
											"warning",
											"Copilot queue full (" .. tostring(CopilotLink.MAX_QUEUE_LEN) .. ")",
											"Wait for " .. agent_name .. " or clear queued prompts."
										)
									end
									return
								elseif ask_res.status == "exited" then
									agent_pane_by_notebook[pane] = nil
									drop_notebook_queue(next_cx, pane, agent_name .. " exited")
								else
									push_copilot_status(next_cx, pane, nil)
									next_cx:toast(
										"warning",
										"Could not send to " .. agent_name,
										"Unexpected status: " .. tostring(ask_res.status)
									)
									return
								end
							else
								push_copilot_status(next_cx, pane, nil)
								next_cx:toast(
									"warning",
									"Could not send to " .. agent_name,
									tostring(ask_res) .. ". Use Connect / Switch Agent or Open New ACP Split."
								)
								return
							end
						end
					end

					local cwd = if type(resp.cwd) == "string" and resp.cwd ~= "" then resp.cwd else "."
					local start_cmd = CopilotLink.resolve_start_command(get_default_preset_id(), explicit_command)
					pcall(function()
						next_cx.layout:focus(pane)
					end)
					local start_ok, new_pane_or_err = pcall(function()
						return next_cx.agents:start({
							prompt = resp.prompt,
							cwd = cwd,
							command = start_cmd,
							how = "split",
						})
					end)
					if start_ok and type(new_pane_or_err) == "number" then
						local new_pane = new_pane_or_err :: number
						manually_disconnected[pane] = nil
						agent_pane_by_notebook[pane] = new_pane
						drop_notebook_queue(next_cx, pane, "Switched to new Agent split")
						local fresh_cands = list_candidate_agents(next_cx, nil)
						local found_new: CopilotLink.CandidateAgent? = nil
						for _, cand in ipairs(fresh_cands) do
							if cand.pane == new_pane and cand.state ~= "exited" then
								found_new = cand
								break
							end
						end
						local agent_name = if found_new ~= nil
							then CopilotLink.describe_agent(found_new.command, found_new.title)
							else CopilotLink.describe_agent(start_cmd, nil)
						if found_new ~= nil then
							send_copilot_status(next_cx, pane, CopilotLink.build_status(found_new, 0), false)
						else
							send_copilot_status(next_cx, pane, {
								alive = true,
								pane = new_pane,
								agent_name = agent_name,
								title = nil,
								state = "working",
								queued = 0,
							}, false)
						end
						next_cx:toast("info", "Opened " .. agent_name .. " split")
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
		placeholder = if force_new == true
			then "Ask new ACP Agent (Enter to review/fix, Esc to cancel)…"
			else "Ask Agent (Enter to review/fix, Esc to cancel)…",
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

local function flow_pick_acp_preset(cx: WindowCx, pane: number?)
	local current_id = get_default_preset_id()
	local items: { PickItem } = {}
	for _, preset in ipairs(CopilotLink.PRESETS) do
		table.insert(items, {
			label = preset.label,
			detail = preset.detail,
			icon = "sparkle",
			current = preset.id == current_id,
			preset_id = preset.id,
		})
	end
	cx:pick({
		placeholder = "Default ACP Agent for new splits…",
		icon = "server",
		action = "select",
		items = items,
	}):next(function(choice, _err, next_cx)
		if choice == nil or next_cx == nil or type(choice.preset_id) ~= "string" then
			return
		end
		local preset = CopilotLink.get_preset(choice.preset_id)
		set_default_preset_id(preset.id)
		next_cx:toast("success", "Default Copilot agent: " .. preset.label)
		if pane ~= nil then
			push_copilot_status(next_cx, pane, nil)
		end
	end)
end

local function flow_focus_agent(cx: WindowCx, pane: number?)
	if pane == nil then
		cx:toast("warning", "Focus Agent", "Focus a Colab Notebook pane first.")
		return
	end
	local bound_pane = agent_pane_by_notebook[pane]
	if bound_pane == nil and manually_disconnected[pane] == true then
		flow_pick_agent(cx, pane)
		return
	end
	local panes_ok, panes = pcall(function()
		return cx.session:panes()
	end)
	local pane_list: { PaneInfo }? = if panes_ok and type(panes) == "table" then (panes :: { PaneInfo }) else nil
	local cands = list_candidate_agents(cx, pane_list)
	local nb_tab, nb_cwd = get_notebook_pane_info(cx, pane, pane_list)
	local target, auto_bound = CopilotLink.resolve_target(bound_pane, nb_tab, nb_cwd, cands, nil)
	if target == nil then
		flow_pick_agent(cx, pane)
		return
	end
	if auto_bound then
		manually_disconnected[pane] = nil
		agent_pane_by_notebook[pane] = target.pane
		push_copilot_status(cx, pane, cands, nb_tab, nb_cwd, false)
	end
	local ok, err = pcall(function()
		cx.layout:focus(target.pane)
	end)
	if not ok then
		cx:toast("warning", "Focus Agent", tostring(err))
	end
end

local function flow_interrupt_agent(cx: WindowCx, pane: number?)
	if pane == nil then
		return
	end
	local bound_pane = agent_pane_by_notebook[pane]
	if bound_pane == nil then
		cx:toast("info", "No connected Agent", "Connect an Agent pane first.")
		return
	end
	local ok, err = pcall(function()
		cx.agents:interrupt(bound_pane)
	end)
	if ok then
		cx:toast("info", "Interrupted Agent turn")
		push_copilot_status(cx, pane, nil)
	else
		cx:toast("warning", "Interrupt Agent", tostring(err))
	end
end

local function flow_clear_agent_queue(cx: WindowCx, pane: number?)
	if pane == nil then
		return
	end
	local queue = pending_prompts_by_notebook[pane]
	local cleared = if queue ~= nil then CopilotLink.clear_queue(queue) else 0
	pending_prompts_by_notebook[pane] = nil
	push_copilot_status(cx, pane, nil)
	if cleared > 0 then
		cx:toast("info", string.format("Cleared %d queued prompt%s", cleared, if cleared == 1 then "" else "s"))
	else
		cx:toast("info", "No queued prompts")
	end
end

flow_pick_agent = function(cx: WindowCx, pane: number?)
	if pane == nil then
		cx:toast("warning", "Connect Agent", "Focus a Colab Notebook pane first.")
		return
	end

	local panes_ok, panes = pcall(function()
		return cx.session:panes()
	end)
	local pane_list: { PaneInfo }? = if panes_ok and type(panes) == "table" then (panes :: { PaneInfo }) else nil
	local cands = list_candidate_agents(cx, pane_list)
	local nb_tab, nb_cwd = get_notebook_pane_info(cx, pane, pane_list)
	local bound_pane = agent_pane_by_notebook[pane]
	if bound_pane == nil and not manually_disconnected[pane] then
		local auto_target = CopilotLink.resolve_target(nil, nb_tab, nb_cwd, cands, nil)
		if auto_target ~= nil then
			bound_pane = auto_target.pane
			agent_pane_by_notebook[pane] = bound_pane
			push_copilot_status(cx, pane, cands, nb_tab, nb_cwd, false)
		end
	end

	local bound_agent: CopilotLink.CandidateAgent? = nil
	local same_tab_items: { PickItem } = {}
	local other_tab_items: { PickItem } = {}

	for _, ag in ipairs(cands) do
		if ag.state ~= "exited" then
			if bound_pane ~= nil and ag.pane == bound_pane then
				bound_agent = ag
			end
			local name = CopilotLink.describe_agent(ag.command, ag.title)
			local label = if ag.title ~= nil and ag.title ~= "" and ag.title ~= name
				then (name .. " · " .. ag.title)
				else name
			local state_label = if ag.state == "working"
				then "Working"
				elseif ag.state == "waiting_input" then "Waiting for input"
				else "Idle"
			local detail = if ag.cwd ~= nil and ag.cwd ~= ""
				then (state_label .. " · " .. ag.cwd)
				else state_label
			local is_same_tab = nb_tab ~= nil and ag.tab == nb_tab
			local item: PickItem = {
				label = label,
				detail = detail,
				group = if is_same_tab then "Agents in this tab" else "Other open agents",
				icon = "sparkle",
				current = bound_pane ~= nil and ag.pane == bound_pane,
				kind = "bind",
				agent_pane = ag.pane,
				agent_name = name,
			}
			if is_same_tab then
				table.insert(same_tab_items, item)
			else
				table.insert(other_tab_items, item)
			end
		end
	end

	if bound_pane ~= nil and bound_agent == nil then
		agent_pane_by_notebook[pane] = nil
		drop_notebook_queue(cx, pane, "Connected Agent closed")
		bound_pane = nil
	end

	local items: { PickItem } = {}
	for _, item in ipairs(same_tab_items) do
		table.insert(items, item)
	end
	for _, item in ipairs(other_tab_items) do
		table.insert(items, item)
	end

	if bound_agent ~= nil then
		local bound_name = CopilotLink.describe_agent(bound_agent.command, bound_agent.title)
		table.insert(items, {
			label = "Focus connected Agent",
			detail = "Jump to " .. bound_name,
			group = "Actions",
			icon = "eye",
			kind = "focus",
		})
		table.insert(items, {
			label = "Send notebook summary",
			detail = "Send notebook overview to " .. bound_name,
			group = "Actions",
			icon = "sparkle",
			kind = "send_summary",
		})
		if bound_agent.state == "working" or bound_agent.state == "waiting_input" then
			table.insert(items, {
				label = "Interrupt Agent turn",
				detail = "Stop " .. bound_name .. " current turn",
				group = "Actions",
				icon = "stop",
				kind = "interrupt",
			})
		end
		local queued_len = get_queue_len(pane)
		if queued_len > 0 then
			table.insert(items, {
				label = string.format("Clear queued prompts (%d)", queued_len),
				detail = "Discard pending prompts for " .. bound_name,
				group = "Actions",
				icon = "x",
				kind = "clear_queue",
			})
		end
		table.insert(items, {
			label = "Disconnect from this Agent",
			detail = "Unbind without closing the Agent pane",
			group = "Actions",
			icon = "x",
			kind = "disconnect",
		})
	end

	local preset = CopilotLink.get_preset(get_default_preset_id())
	table.insert(items, {
		label = "Open new ACP split…",
		detail = "Start " .. preset.label .. " in a split pane",
		group = "Actions",
		icon = "plus",
		kind = "new_split",
	})
	table.insert(items, {
		label = "Default ACP agent: " .. preset.label .. "…",
		detail = preset.detail,
		group = "Actions",
		icon = "server",
		kind = "pick_preset",
	})

	cx:pick({
		placeholder = if bound_agent ~= nil
			then "Switch or manage connected Agent…"
			else "Connect to an open Agent or start a new ACP split…",
		icon = "sparkle",
		action = "select",
		items = items,
	}):next(function(choice, _err, next_cx)
		if choice == nil or next_cx == nil then
			return
		end
		if choice.kind == "bind" and type(choice.agent_pane) == "number" then
			manually_disconnected[pane] = nil
			if agent_pane_by_notebook[pane] ~= choice.agent_pane then
				drop_notebook_queue(next_cx, pane, "Switched Agent")
			end
			agent_pane_by_notebook[pane] = choice.agent_pane
			push_copilot_status(next_cx, pane, nil)
			next_cx:toast("success", "Connected to " .. tostring(choice.agent_name or "Agent"))
		elseif choice.kind == "focus" then
			flow_focus_agent(next_cx, pane)
		elseif choice.kind == "send_summary" then
			flow_ask_agent(next_cx, pane, nil, nil, "general", true, false)
		elseif choice.kind == "interrupt" then
			flow_interrupt_agent(next_cx, pane)
		elseif choice.kind == "clear_queue" then
			flow_clear_agent_queue(next_cx, pane)
		elseif choice.kind == "disconnect" then
			manually_disconnected[pane] = true
			agent_pane_by_notebook[pane] = nil
			drop_notebook_queue(next_cx, pane, "Disconnected from Agent")
			send_copilot_status(next_cx, pane, CopilotLink.build_status(nil, 0), false)
			next_cx:toast("info", "Disconnected from Agent")
		elseif choice.kind == "new_split" then
			flow_ask_agent(next_cx, pane, nil, nil, "ask", false, true)
		elseif choice.kind == "pick_preset" then
			flow_pick_acp_preset(next_cx, pane)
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
		local new_split = parsed.params.new_split == "1" or parsed.params.new_split == "true"
		flow_ask_agent(cx, pane, cell, command, intent, direct, new_split)
		return { handled = true }
	elseif parsed.action == "pick_agent" then
		flow_pick_agent(cx, pane)
		return { handled = true }
	elseif parsed.action == "focus_agent" then
		flow_focus_agent(cx, pane)
		return { handled = true }
	elseif parsed.action == "interrupt_agent" then
		flow_interrupt_agent(cx, pane)
		return { handled = true }
	elseif parsed.action == "clear_agent_queue" then
		flow_clear_agent_queue(cx, pane)
		return { handled = true }
	elseif parsed.action == "pick_acp_preset" then
		flow_pick_acp_preset(cx, pane)
		return { handled = true }
	elseif parsed.action == "sync_copilot" then
		if pane ~= nil then
			push_copilot_status(cx, pane, nil, nil, nil, true)
		end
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
	pending_prompts_by_notebook[closed] = nil
	manually_disconnected[closed] = nil
	last_copilot_status_sig[closed] = nil
	local affected = sorted_bound_notebooks(closed)
	for _, nb_pane in ipairs(affected) do
		agent_pane_by_notebook[nb_pane] = nil
		drop_notebook_queue(cx, nb_pane, "Connected Agent closed")
		send_copilot_status(cx, nb_pane, CopilotLink.build_status(nil, 0), false)
	end
end)

local function sync_and_flush_agent_notebooks(cx: WindowCx, agent_pane: number, should_flush: boolean)
	local bound_notebooks = sorted_bound_notebooks(agent_pane)
	if #bound_notebooks == 0 then
		return
	end
	local panes_ok, panes = pcall(function()
		return cx.session:panes()
	end)
	local pane_list: { PaneInfo }? = if panes_ok and type(panes) == "table" then (panes :: { PaneInfo }) else nil
	local cands = list_candidate_agents(cx, pane_list)
	local dispatched = false
	local cands_stale = false
	for _, nb_pane in ipairs(bound_notebooks) do
		local nb_tab, nb_cwd = get_notebook_pane_info(cx, nb_pane, pane_list)
		if should_flush and not dispatched and get_queue_len(nb_pane) > 0 then
			local flush_status = flush_notebook_queue(cx, nb_pane, true, if cands_stale then nil else cands)
			if flush_status == "accepted" or flush_status == "queued" then
				dispatched = true
				cands_stale = true
			elseif flush_status == "busy" then
				dispatched = true
			elseif flush_status == "exited" then
				cands_stale = true
			end
		else
			push_copilot_status(cx, nb_pane, if cands_stale then nil else cands, nb_tab, nb_cwd, false)
		end
	end
end

tern.on("agent_state", function(ev: any, cx: WindowCx)
	if type(ev) ~= "table" or type(ev.pane) ~= "number" then
		return
	end
	sync_and_flush_agent_notebooks(cx, ev.pane, ev.new == "idle")
	if ev.old == nil then
		sync_all_notebook_panes(cx)
	end
end)

tern.on("agent_finished", function(ev: any, cx: WindowCx)
	if type(ev) ~= "table" or type(ev.pane) ~= "number" then
		return
	end
	sync_and_flush_agent_notebooks(cx, ev.pane, ev.result == "done" or ev.result == "failed")
end)

tern.on("window_start", function(_ev: any, cx: WindowCx)
	sync_all_notebook_panes(cx)
end)

tern.on("pane_created", function(_ev: any, cx: WindowCx)
	sync_all_notebook_panes(cx)
end)

tern.on("focus", function(_ev: any, cx: WindowCx)
	sync_all_notebook_panes(cx)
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
		flow_ask_agent(cx, cx.session:focused(), nil, nil, nil, false, false)
	end,
})

tern.command({
	id = "ask_cell",
	title = "Colab Notebook: Ask Agent (Selected Cell)",
	icon = "sparkle",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		flow_ask_agent(cx, cx.session:focused(), "__selected__", nil, nil, false, false)
	end,
})

tern.command({
	id = "send_summary",
	title = "Colab Notebook: Send Notebook Summary to Agent",
	icon = "sparkle",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		flow_ask_agent(cx, cx.session:focused(), nil, nil, "general", true, false)
	end,
})

tern.command({
	id = "pick_agent",
	title = "Colab Notebook: Connect / Switch Agent",
	icon = "sparkle",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		flow_pick_agent(cx, cx.session:focused())
	end,
})

tern.command({
	id = "focus_agent",
	title = "Colab Notebook: Focus Connected Agent",
	icon = "eye",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		flow_focus_agent(cx, cx.session:focused())
	end,
})

tern.command({
	id = "pick_acp_preset",
	title = "Colab Notebook: Default ACP Agent",
	icon = "server",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		flow_pick_acp_preset(cx, cx.session:focused())
	end,
})

tern.command({
	id = "new_agent_split",
	title = "Colab Notebook: Open New ACP Agent Split",
	icon = "plus",
	block = BLOCK_KIND,
	run = function(cx: WindowCx)
		flow_ask_agent(cx, cx.session:focused(), nil, nil, "ask", false, true)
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
