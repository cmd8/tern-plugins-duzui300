--!strict

export type CopilotPresetId =
	"claude_acp"
	| "codex_acp"
	| "agy_acp"
	| "copilot_acp"
	| "vibe_acp"
	| "tern_default"

export type CopilotPreset = {
	id: CopilotPresetId,
	label: string,
	short_label: string,
	detail: string,
	command: string?,
}

export type CopilotAgentState = "disconnected" | "idle" | "working" | "waiting_input"

export type CopilotStatus = {
	alive: boolean,
	pane: number?,
	agent_name: string?,
	title: string?,
	state: CopilotAgentState,
	queued: number,
}

export type CandidateAgent = {
	pane: number,
	tab: number?,
	cwd: string?,
	command: string?,
	title: string?,
	state: string,
}

export type QueuedPrompt = {
	prompt: string,
	label: string,
}

type ParsedCommand = {
	is_acp: boolean,
	agent_key: string?,
}

local CopilotLink = {}

CopilotLink.DEFAULT_PRESET_ID = "claude_acp" :: CopilotPresetId
CopilotLink.MAX_QUEUE_LEN = 8

local PRESETS: { CopilotPreset } = {
	{
		id = "claude_acp",
		label = "Claude Code (ACP)",
		short_label = "Claude ACP",
		detail = "tern acp claude",
		command = "tern acp claude",
	},
	{
		id = "codex_acp",
		label = "Codex (ACP)",
		short_label = "Codex ACP",
		detail = "tern acp codex",
		command = "tern acp codex",
	},
	{
		id = "agy_acp",
		label = "Antigravity (ACP)",
		short_label = "Agy ACP",
		detail = "tern acp agy",
		command = "tern acp agy",
	},
	{
		id = "copilot_acp",
		label = "GitHub Copilot (ACP)",
		short_label = "Copilot ACP",
		detail = "tern acp copilot",
		command = "tern acp copilot",
	},
	{
		id = "vibe_acp",
		label = "Mistral Vibe (ACP)",
		short_label = "Vibe ACP",
		detail = "tern acp vibe",
		command = "tern acp vibe",
	},
	{
		id = "tern_default",
		label = "Tern Default Agent",
		short_label = "Default",
		detail = "Uses Tern settings.agent_command",
		command = nil,
	},
}

CopilotLink.PRESETS = PRESETS

local PRESET_BY_ID: { [string]: CopilotPreset } = {}
for _, preset in ipairs(PRESETS) do
	PRESET_BY_ID[preset.id] = preset
end

local DEFAULT_PRESET: CopilotPreset = PRESET_BY_ID[CopilotLink.DEFAULT_PRESET_ID]

local ACP_LABELS: { [string]: string } = {
	claude = "Claude ACP",
	codex = "Codex ACP",
	agy = "Agy ACP",
	copilot = "Copilot ACP",
	vibe = "Vibe ACP",
}

local DIRECT_LABELS: { [string]: string } = {
	claude = "Claude",
	codex = "Codex",
	agy = "Agy",
	copilot = "Copilot",
	vibe = "Vibe",
	omp = "omp",
}

local TITLE_HINTS: { { key: string, pattern: string } } = {
	{ key = "claude", pattern = "%f[%w]claude%f[%W]" },
	{ key = "codex", pattern = "%f[%w]codex%f[%W]" },
	{ key = "agy", pattern = "%f[%w]agy%f[%W]" },
	{ key = "agy", pattern = "%f[%w]antigravity%f[%W]" },
	{ key = "copilot", pattern = "%f[%w]copilot%f[%W]" },
	{ key = "vibe", pattern = "%f[%w]vibe%f[%W]" },
	{ key = "omp", pattern = "%f[%w]omp%f[%W]" },
}

local function trim(s: string?): string
	if s == nil then
		return ""
	end
	return (string.gsub(s, "^%s*(.-)%s*$", "%1"))
end

local function tokenize_command(cmd: string?): { string }
	local s = trim(cmd)
	if s == "" then
		return {}
	end
	local tokens: { string } = {}
	local n = #s
	local i = 1
	while i <= n do
		while i <= n and string.match(string.sub(s, i, i), "%s") ~= nil do
			i += 1
		end
		if i > n then
			break
		end
		local parts: { string } = {}
		while i <= n do
			local ch = string.sub(s, i, i)
			if string.match(ch, "%s") ~= nil then
				break
			elseif ch == '"' or ch == "'" then
				local quote = ch
				i += 1
				local start_pos = i
				while i <= n and string.sub(s, i, i) ~= quote do
					i += 1
				end
				if i > start_pos then
					table.insert(parts, string.sub(s, start_pos, i - 1))
				end
				if i <= n and string.sub(s, i, i) == quote then
					i += 1
				end
			else
				local start_pos = i
				while i <= n do
					local c = string.sub(s, i, i)
					if string.match(c, "%s") ~= nil or c == '"' or c == "'" then
						break
					end
					i += 1
				end
				table.insert(parts, string.sub(s, start_pos, i - 1))
			end
		end
		local tok = table.concat(parts)
		if tok ~= "" then
			table.insert(tokens, tok)
		end
	end
	return tokens
end

local function executable_stem(token: string): string
	local normalized = string.gsub(token, "\\", "/")
	local base = string.match(normalized, "([^/]+)$") or normalized
	local lower = string.lower(base)
	lower = (string.gsub(lower, "%.exe$", ""))
	lower = (string.gsub(lower, "%.cmd$", ""))
	lower = (string.gsub(lower, "%.bat$", ""))
	lower = (string.gsub(lower, "%.com$", ""))
	return lower
end

local function parse_command(cmd: string?): ParsedCommand
	local tokens = tokenize_command(cmd)
	if #tokens == 0 then
		return { is_acp = false, agent_key = nil }
	end
	local first_stem = executable_stem(tokens[1])
	if first_stem == "tern" and #tokens >= 2 and string.lower(tokens[2]) == "acp" then
		local agent_key: string? = nil
		for idx = 3, #tokens do
			local tok = tokens[idx]
			if string.sub(tok, 1, 1) ~= "-" then
				local stem = executable_stem(tok)
				if stem ~= "" then
					agent_key = stem
				end
				break
			end
		end
		return { is_acp = true, agent_key = agent_key }
	end
	return {
		is_acp = false,
		agent_key = if first_stem ~= "" then first_stem else nil,
	}
end

local function capitalize_word(word: string): string
	if word == "" then
		return ""
	end
	return string.upper(string.sub(word, 1, 1)) .. string.sub(word, 2)
end

local function describe_from_title(title: string?): string
	local t = string.lower(trim(title))
	if t == "" then
		return "Agent"
	end
	local mentions_acp = string.find(t, "%f[%w]acp%f[%W]") ~= nil
	for _, hint in ipairs(TITLE_HINTS) do
		if string.find(t, hint.pattern) ~= nil then
			if mentions_acp then
				return ACP_LABELS[hint.key] or (capitalize_word(hint.key) .. " ACP")
			end
			return DIRECT_LABELS[hint.key] or capitalize_word(hint.key)
		end
	end
	if mentions_acp then
		return "ACP"
	end
	return "Agent"
end

function CopilotLink.get_preset(id: string?): CopilotPreset
	if id ~= nil and PRESET_BY_ID[id] ~= nil then
		return PRESET_BY_ID[id]
	end
	return DEFAULT_PRESET
end

function CopilotLink.resolve_start_command(preset_id: string?, explicit_command: string?): string?
	local explicit = trim(explicit_command)
	if explicit ~= "" then
		return explicit
	end
	return CopilotLink.get_preset(preset_id).command
end

function CopilotLink.normalize_path(p: string?): string
	local s = trim(p)
	if s == "" then
		return ""
	end
	s = (string.gsub(s, "\\", "/"))
	while #s > 1 and string.sub(s, -1) == "/" do
		s = string.sub(s, 1, -2)
	end
	local drive = string.match(s, "^([A-Za-z]):")
	if drive ~= nil then
		s = string.lower(drive) .. string.sub(s, 2)
	end
	return s
end

function CopilotLink.is_acp_command(cmd: string?): boolean
	return parse_command(cmd).is_acp
end

function CopilotLink.extract_agent_key(cmd: string?): string?
	return parse_command(cmd).agent_key
end

function CopilotLink.describe_agent(cmd: string?, title: string?): string
	local parsed = parse_command(cmd)
	if parsed.is_acp then
		if parsed.agent_key ~= nil then
			return ACP_LABELS[parsed.agent_key] or (capitalize_word(parsed.agent_key) .. " ACP")
		end
		return "ACP"
	end
	if parsed.agent_key ~= nil then
		return DIRECT_LABELS[parsed.agent_key] or parsed.agent_key
	end
	return describe_from_title(title)
end

function CopilotLink.matches_command(agent_cmd: string?, explicit_command: string?): boolean
	local explicit = trim(explicit_command)
	if explicit == "" then
		return true
	end
	local wanted = parse_command(explicit)
	local actual = parse_command(agent_cmd)
	if wanted.agent_key == nil then
		if wanted.is_acp then
			return actual.is_acp
		end
		return true
	end
	return actual.agent_key ~= nil and actual.agent_key == wanted.agent_key
end

function CopilotLink.resolve_target(
	bound_pane: number?,
	nb_tab: number?,
	nb_cwd: string?,
	candidates: { CandidateAgent },
	explicit_command: string?
): (CandidateAgent?, boolean)
	if bound_pane ~= nil then
		for _, cand in ipairs(candidates) do
			if
				cand.pane == bound_pane
				and cand.state ~= "exited"
				and CopilotLink.matches_command(cand.command, explicit_command)
			then
				return cand, false
			end
		end
	end

	if nb_tab == nil then
		return nil, false
	end

	local norm_nb_cwd = CopilotLink.normalize_path(nb_cwd)
	local best: CandidateAgent? = nil
	local best_score = -1

	for _, cand in ipairs(candidates) do
		if
			cand.state ~= "exited"
			and cand.tab == nb_tab
			and CopilotLink.matches_command(cand.command, explicit_command)
		then
			local score = 0
			if CopilotLink.is_acp_command(cand.command) then
				score += 4
			end
			if norm_nb_cwd ~= "" and CopilotLink.normalize_path(cand.cwd) == norm_nb_cwd then
				score += 2
			end
			if cand.state == "idle" then
				score += 1
			end
			if
				best == nil
				or score > best_score
				or (score == best_score and cand.pane < (best :: CandidateAgent).pane)
			then
				best = cand
				best_score = score
			end
		end
	end

	if best ~= nil then
		return best, true
	end
	return nil, false
end

function CopilotLink.build_status(bound_agent: CandidateAgent?, queued_count: number?): CopilotStatus
	local queued = if queued_count ~= nil and queued_count > 0 then math.floor(queued_count) else 0
	if bound_agent == nil or bound_agent.state == "exited" then
		return {
			alive = false,
			pane = nil,
			agent_name = nil,
			title = nil,
			state = "disconnected",
			queued = queued,
		}
	end
	local state: CopilotAgentState = "idle"
	if bound_agent.state == "working" then
		state = "working"
	elseif bound_agent.state == "waiting_input" then
		state = "waiting_input"
	end
	return {
		alive = true,
		pane = bound_agent.pane,
		agent_name = CopilotLink.describe_agent(bound_agent.command, bound_agent.title),
		title = bound_agent.title,
		state = state,
		queued = queued,
	}
end

function CopilotLink.enqueue_prompt(queue: { QueuedPrompt }, prompt: string, label: string?): (boolean, number)
	if trim(prompt) == "" then
		return false, #queue
	end
	if #queue >= CopilotLink.MAX_QUEUE_LEN then
		return false, #queue
	end
	local clean_label = trim(label)
	table.insert(queue, {
		prompt = prompt,
		label = if clean_label ~= "" then clean_label else "Prompt",
	})
	return true, #queue
end

function CopilotLink.dequeue_prompt(queue: { QueuedPrompt }): QueuedPrompt?
	if #queue == 0 then
		return nil
	end
	return table.remove(queue, 1)
end

function CopilotLink.clear_queue(queue: { QueuedPrompt }): number
	local count = #queue
	table.clear(queue)
	return count
end

return CopilotLink
