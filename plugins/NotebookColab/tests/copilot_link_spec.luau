--!strict

local CopilotLink = require("../lib/copilot_link")

local passed = 0
local failed = 0

local function assert_eq<T>(actual: T, expected: T, msg: string)
	if actual ~= expected then
		error(string.format("%s: expected %q, got %q", msg, tostring(expected), tostring(actual)), 2)
	end
end

local function assert_true(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local function test(name: string, fn: () -> ())
	local ok, err = (pcall :: any)(fn)
	if ok then
		passed += 1
	else
		failed += 1
		print(string.format("FAIL [%s]: %s", name, tostring(err)))
	end
end

test("copilot_link: preset registry, lookup fallback, and start command resolution", function()
	assert_eq(CopilotLink.DEFAULT_PRESET_ID, "claude_acp", "default preset id")
	assert_eq(CopilotLink.MAX_QUEUE_LEN, 8, "max queue length")
	assert_eq(#CopilotLink.PRESETS, 6, "six presets registered")

	local expected_order = {
		{ id = "claude_acp", command = "tern acp claude" },
		{ id = "codex_acp", command = "tern acp codex" },
		{ id = "agy_acp", command = "tern acp agy" },
		{ id = "copilot_acp", command = "tern acp copilot" },
		{ id = "vibe_acp", command = "tern acp vibe" },
		{ id = "tern_default", command = nil },
	}
	for i, exp in ipairs(expected_order) do
		local preset = CopilotLink.PRESETS[i]
		assert_eq(preset.id, exp.id, "preset order id " .. tostring(i))
		assert_eq(preset.command, exp.command, "preset command " .. exp.id)
		assert_true(preset.label ~= "" and preset.short_label ~= "" and preset.detail ~= "", "preset labels populated")
	end

	assert_eq(CopilotLink.get_preset(nil).id, "claude_acp", "nil falls back to claude_acp")
	assert_eq(CopilotLink.get_preset("unknown_agent").id, "claude_acp", "unknown falls back to claude_acp")
	assert_eq(CopilotLink.get_preset("agy_acp").command, "tern acp agy", "known preset lookup")
	assert_eq(CopilotLink.get_preset("tern_default").command, nil, "tern_default command is nil")

	assert_eq(CopilotLink.resolve_start_command(nil, nil), "tern acp claude", "nil preset and explicit resolves default")
	assert_eq(CopilotLink.resolve_start_command("codex_acp", nil), "tern acp codex", "preset command resolved")
	assert_eq(CopilotLink.resolve_start_command("tern_default", nil), nil, "tern_default resolves nil")
	assert_eq(
		CopilotLink.resolve_start_command("tern_default", "  tern acp agy  "),
		"tern acp agy",
		"explicit non-empty command wins"
	)
	assert_eq(
		CopilotLink.resolve_start_command("vibe_acp", "   "),
		"tern acp vibe",
		"whitespace explicit command falls back to preset"
	)
end)

test("copilot_link: normalize_path handles Windows drives, slashes, trailing separators, and POSIX", function()
	assert_eq(CopilotLink.normalize_path(nil), "", "nil normalizes to empty")
	assert_eq(CopilotLink.normalize_path("   "), "", "blank normalizes to empty")
	assert_eq(CopilotLink.normalize_path("D:\\repo\\proj\\"), "d:/repo/proj", "windows slashes and drive lowercased")
	assert_eq(CopilotLink.normalize_path("d:/repo/proj///"), "d:/repo/proj", "multiple trailing slashes stripped")
	assert_eq(CopilotLink.normalize_path("/Users/Dev/Project/"), "/Users/Dev/Project", "posix case preserved")
	assert_eq(CopilotLink.normalize_path("/"), "/", "posix root preserved")
end)

test("copilot_link: ACP detection, agent key extraction, labels, and command matching", function()
	assert_eq(CopilotLink.is_acp_command("tern acp claude"), true, "plain tern acp")
	assert_eq(CopilotLink.is_acp_command("tern acp claude --resume 6600abcd"), true, "tern acp with flags")
	assert_eq(CopilotLink.is_acp_command("TERN.EXE ACP CODEX"), true, "case-insensitive tern.exe acp")
	assert_eq(
		CopilotLink.is_acp_command('"C:\\Program Files\\Tern\\tern.exe" acp claude --resume abc'),
		true,
		"quoted Windows path to tern.exe"
	)
	assert_eq(CopilotLink.is_acp_command("'/usr/local/bin/tern' acp agy"), true, "single-quoted posix path")
	assert_eq(CopilotLink.is_acp_command("/usr/bin/tern acp copilot"), true, "unquoted posix path")
	assert_eq(CopilotLink.is_acp_command("tern acp"), true, "bare tern acp")
	assert_eq(CopilotLink.is_acp_command("claude --resume 6600"), false, "direct claude is not acp")
	assert_eq(CopilotLink.is_acp_command("omp --approval-mode=yolo"), false, "omp is not acp")
	assert_eq(CopilotLink.is_acp_command(nil), false, "nil is not acp")

	assert_eq(CopilotLink.extract_agent_key("tern acp claude --resume 6600"), "claude", "acp claude key")
	assert_eq(CopilotLink.extract_agent_key("tern acp agy"), "agy", "acp agy key")
	assert_eq(
		CopilotLink.extract_agent_key('"C:\\Program Files\\Tern\\tern.exe" acp codex --model o3'),
		"codex",
		"quoted windows acp codex key"
	)
	assert_eq(CopilotLink.extract_agent_key("tern acp"), nil, "bare tern acp has nil key")
	assert_eq(CopilotLink.extract_agent_key("claude --resume 123"), "claude", "direct claude key")
	assert_eq(CopilotLink.extract_agent_key("omp --approval-mode=yolo"), "omp", "omp key")
	assert_eq(CopilotLink.extract_agent_key(nil), nil, "nil key")
	assert_eq(CopilotLink.extract_agent_key("   "), nil, "blank key")

	assert_eq(CopilotLink.describe_agent("tern acp claude --resume 6600", nil), "Claude ACP", "describe claude acp")
	assert_eq(CopilotLink.describe_agent("tern acp codex", nil), "Codex ACP", "describe codex acp")
	assert_eq(CopilotLink.describe_agent("tern acp agy", nil), "Agy ACP", "describe agy acp")
	assert_eq(CopilotLink.describe_agent("tern acp copilot", nil), "Copilot ACP", "describe copilot acp")
	assert_eq(CopilotLink.describe_agent("tern acp vibe", nil), "Vibe ACP", "describe vibe acp")
	assert_eq(CopilotLink.describe_agent("tern acp", nil), "ACP", "describe bare acp")
	assert_eq(CopilotLink.describe_agent("omp --approval-mode=yolo", nil), "omp", "describe omp")
	assert_eq(CopilotLink.describe_agent("claude --resume 6600", nil), "Claude", "describe direct claude")
	assert_eq(CopilotLink.describe_agent("codex", nil), "Codex", "describe direct codex")
	assert_eq(CopilotLink.describe_agent(nil, nil), "Agent", "describe unknown")
	assert_eq(CopilotLink.describe_agent(nil, "Claude ACP"), "Claude ACP", "describe from title hint")
	assert_eq(CopilotLink.describe_agent(nil, "company workspace"), "Agent", "substring omp in company ignored")

	assert_eq(CopilotLink.matches_command("tern acp claude --resume 6600", nil), true, "nil explicit matches any")
	assert_eq(CopilotLink.matches_command("tern acp claude --resume 6600", ""), true, "empty explicit matches any")
	assert_eq(
		CopilotLink.matches_command("tern acp claude --resume 6600", "claude"),
		true,
		"claude matches tern acp claude --resume"
	)
	assert_eq(
		CopilotLink.matches_command("tern acp claude --resume 6600", "tern acp claude"),
		true,
		"tern acp claude matches resumed claude acp"
	)
	assert_eq(
		CopilotLink.matches_command('"C:\\Program Files\\Tern\\tern.exe" acp claude --resume 1', "claude"),
		true,
		"quoted windows acp claude matches claude"
	)
	assert_eq(
		CopilotLink.matches_command("omp --approval-mode=yolo", "omp"),
		true,
		"omp matches omp"
	)
	assert_eq(
		CopilotLink.matches_command("omp --approval-mode=yolo", "claude"),
		false,
		"omp does not match claude"
	)
	assert_eq(
		CopilotLink.matches_command("tern acp codex", "tern acp claude"),
		false,
		"codex does not match claude"
	)
	assert_eq(CopilotLink.matches_command(nil, "claude"), false, "nil agent cmd does not match explicit claude")
end)

test("copilot_link: resolve_target prefers live bound pane and falls back to best same-tab candidate", function()
	local candidates: { CopilotLink.CandidateAgent } = {
		{ pane = 10, tab = 1, cwd = "D:\\work\\nb", command = "tern acp claude", state = "idle" },
		{ pane = 11, tab = 1, cwd = "D:\\work\\nb", command = "omp --approval-mode=yolo", state = "working" },
		{ pane = 20, tab = 2, cwd = "D:\\work\\nb", command = "tern acp claude", state = "idle" },
	}

	local bound_hit, auto1 = CopilotLink.resolve_target(11, 1, "d:/work/nb", candidates, nil)
	assert_true(bound_hit ~= nil, "bound pane found")
	if bound_hit ~= nil then
		assert_eq(bound_hit.pane, 11, "live bound pane wins over other same-tab ACP panes")
	end
	assert_eq(auto1, false, "bound pane is not auto_bound")

	local exited_candidates: { CopilotLink.CandidateAgent } = {
		{ pane = 11, tab = 1, cwd = "D:\\work\\nb", command = "omp", state = "exited" },
		{ pane = 12, tab = 1, cwd = "D:\\work\\nb", command = "omp", state = "idle" },
		{ pane = 15, tab = 1, cwd = "D:\\other", command = "tern acp claude", state = "working" },
	}
	local fallback_hit, auto2 = CopilotLink.resolve_target(11, 1, "d:/work/nb", exited_candidates, nil)
	assert_true(fallback_hit ~= nil, "exited bound pane falls back to live same-tab agent")
	if fallback_hit ~= nil then
		assert_eq(fallback_hit.pane, 15, "same-tab ACP (+4) beats non-ACP with matching cwd and idle (+3)")
	end
	assert_eq(auto2, true, "fallback marks auto_bound true")
end)

test("copilot_link: resolve_target scores cwd normalization, idle state, tie-break, tab isolation, and explicit command", function()
	local same_tab: { CopilotLink.CandidateAgent } = {
		{ pane = 30, tab = 3, cwd = "D:\\other", command = "tern acp claude", state = "idle" },
		{ pane = 25, tab = 3, cwd = "D:\\Repo\\Proj\\", command = "tern acp claude", state = "working" },
		{ pane = 28, tab = 3, cwd = "d:/Repo/Proj", command = "tern acp codex", state = "idle" },
		{ pane = 22, tab = 3, cwd = "d:/Repo/Proj/", command = "tern acp agy", state = "idle" },
	}

	local best, auto_bound = CopilotLink.resolve_target(nil, 3, "D:\\Repo\\Proj", same_tab, nil)
	assert_true(best ~= nil, "same-tab candidate matched")
	if best ~= nil then
		assert_eq(best.pane, 22, "ACP + normalized cwd + idle tie breaks to lowest pane id")
	end
	assert_eq(auto_bound, true, "same-tab discovery sets auto_bound")

	local explicit_hit, explicit_auto = CopilotLink.resolve_target(22, 3, "D:\\Repo\\Proj", same_tab, "claude")
	assert_true(explicit_hit ~= nil, "explicit command selects matching candidate")
	if explicit_hit ~= nil then
		assert_eq(explicit_hit.pane, 25, "non-matching bound pane skipped; claude with matching cwd (+6) beats idle other cwd (+5)")
	end
	assert_eq(explicit_auto, true, "switched from non-matching bound pane marks auto_bound")

	local missing_cmd, missing_auto = CopilotLink.resolve_target(22, 3, "D:\\Repo\\Proj", same_tab, "vibe")
	assert_eq(missing_cmd, nil, "no candidate matching explicit command returns nil")
	assert_eq(missing_auto, false, "nil target has auto_bound false")

	local other_tab_only: { CopilotLink.CandidateAgent } = {
		{ pane = 40, tab = 9, cwd = "d:/Repo/Proj", command = "tern acp claude", state = "idle" },
	}
	local cross_tab, cross_auto = CopilotLink.resolve_target(nil, 3, "d:/Repo/Proj", other_tab_only, nil)
	assert_eq(cross_tab, nil, "never auto-attaches to agent in a different tab")
	assert_eq(cross_auto, false, "cross-tab miss has auto_bound false")

	local nil_tab_miss, nil_tab_auto = CopilotLink.resolve_target(nil, nil, "d:/Repo/Proj", same_tab, nil)
	assert_eq(nil_tab_miss, nil, "nil nb_tab with no bound pane returns nil")
	assert_eq(nil_tab_auto, false, "nil nb_tab returns auto_bound false")
end)

test("copilot_link: build_status maps disconnected, exited, idle, working, waiting_input, and queue counts", function()
	local s_nil = CopilotLink.build_status(nil, nil)
	assert_eq(s_nil.alive, false, "nil agent not alive")
	assert_eq(s_nil.pane, nil, "nil pane")
	assert_eq(s_nil.agent_name, nil, "nil agent_name")
	assert_eq(s_nil.title, nil, "nil title")
	assert_eq(s_nil.state, "disconnected", "nil state is disconnected")
	assert_eq(s_nil.queued, 0, "nil queued defaults to 0")

	local s_exited = CopilotLink.build_status(
		{ pane = 7, tab = 1, command = "tern acp claude", title = "Claude", state = "exited" },
		-3
	)
	assert_eq(s_exited.alive, false, "exited agent not alive")
	assert_eq(s_exited.state, "disconnected", "exited maps to disconnected")
	assert_eq(s_exited.queued, 0, "negative queued clamps to 0")

	local s_idle = CopilotLink.build_status(
		{ pane = 8, tab = 1, command = "tern acp claude --resume 1", title = "Session 1", state = "idle" },
		0
	)
	assert_eq(s_idle.alive, true, "idle agent alive")
	assert_eq(s_idle.pane, 8, "idle pane")
	assert_eq(s_idle.agent_name, "Claude ACP", "idle agent_name")
	assert_eq(s_idle.title, "Session 1", "idle title")
	assert_eq(s_idle.state, "idle", "idle state")
	assert_eq(s_idle.queued, 0, "idle queued")

	local s_working = CopilotLink.build_status(
		{ pane = 9, tab = 1, command = "tern acp codex", title = "Codex", state = "working" },
		3
	)
	assert_eq(s_working.alive, true, "working agent alive")
	assert_eq(s_working.agent_name, "Codex ACP", "working agent_name")
	assert_eq(s_working.state, "working", "working state")
	assert_eq(s_working.queued, 3, "working queued count")

	local s_wait = CopilotLink.build_status(
		{ pane = 10, tab = 1, command = "omp --approval-mode=yolo", title = "omp", state = "waiting_input" },
		1
	)
	assert_eq(s_wait.alive, true, "waiting_input agent alive")
	assert_eq(s_wait.agent_name, "omp", "waiting_input agent_name")
	assert_eq(s_wait.state, "waiting_input", "waiting_input state")
	assert_eq(s_wait.queued, 1, "waiting_input queued")
end)

test("copilot_link: prompt queue enforces FIFO, blank rejection, MAX_QUEUE_LEN cap, and clear", function()
	local q: { CopilotLink.QueuedPrompt } = {}

	local ok_blank, len_blank = CopilotLink.enqueue_prompt(q, "   \n\t  ", "Empty")
	assert_eq(ok_blank, false, "blank prompt rejected")
	assert_eq(len_blank, 0, "queue stays empty on blank prompt")
	assert_eq(CopilotLink.dequeue_prompt(q), nil, "dequeue on empty queue returns nil")

	for i = 1, CopilotLink.MAX_QUEUE_LEN do
		local ok, len = CopilotLink.enqueue_prompt(q, "prompt-" .. tostring(i), if i == 1 then "  Cell #1  " else nil)
		assert_eq(ok, true, "enqueue within cap " .. tostring(i))
		assert_eq(len, i, "length after enqueue " .. tostring(i))
	end

	local ok_over, len_over = CopilotLink.enqueue_prompt(q, "overflow", "Overflow")
	assert_eq(ok_over, false, "enqueue beyond MAX_QUEUE_LEN rejected")
	assert_eq(len_over, CopilotLink.MAX_QUEUE_LEN, "queue stays capped at MAX_QUEUE_LEN")

	local first = CopilotLink.dequeue_prompt(q)
	assert_true(first ~= nil, "first item dequeued")
	if first ~= nil then
		assert_eq(first.prompt, "prompt-1", "FIFO first prompt")
		assert_eq(first.label, "Cell #1", "label trimmed")
	end

	local second = CopilotLink.dequeue_prompt(q)
	assert_true(second ~= nil, "second item dequeued")
	if second ~= nil then
		assert_eq(second.prompt, "prompt-2", "FIFO second prompt")
		assert_eq(second.label, "Prompt", "nil label defaults to Prompt")
	end

	assert_eq(#q, CopilotLink.MAX_QUEUE_LEN - 2, "remaining queue size after two pops")
	local cleared = CopilotLink.clear_queue(q)
	assert_eq(cleared, CopilotLink.MAX_QUEUE_LEN - 2, "clear_queue returns cleared count")
	assert_eq(#q, 0, "queue empty after clear")
	assert_eq(CopilotLink.clear_queue(q), 0, "clearing empty queue returns 0")
end)

print(string.format("copilot_link_spec: %d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
