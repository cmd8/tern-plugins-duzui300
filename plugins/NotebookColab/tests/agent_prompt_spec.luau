--!strict

local Notebook = require("../lib/notebook")
local AgentPrompt = require("../lib/agent_prompt")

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

local function assert_contains(haystack: string, needle: string, msg: string)
	if string.find(haystack, needle, 1, true) == nil then
		error(string.format("%s: expected to find %q in:\n%s", msg, needle, haystack), 2)
	end
end

local function assert_not_contains(haystack: string, needle: string, msg: string)
	if string.find(haystack, needle, 1, true) ~= nil then
		error(string.format("%s: expected NOT to find %q in:\n%s", msg, needle, haystack), 2)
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

local function make_sample_doc(): Notebook.NotebookDoc
	local doc, err = Notebook.decode({
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = {
			{
				id = "intro-md",
				cell_type = "markdown",
				metadata = {},
				source = "# Experiment\nNotes here",
			},
			{
				id = "load-data",
				cell_type = "code",
				metadata = {},
				execution_count = 1,
				source = "import pandas as pd\ndf = pd.read_csv('data.csv')",
				outputs = {
					{
						output_type = "stream",
						name = "stdout",
						text = "Loaded 100 rows\n",
					},
				},
			},
			{
				id = "train-cell",
				cell_type = "code",
				metadata = {},
				execution_count = 2,
				source = "loss = 1 / 0",
				outputs = {
					{
						output_type = "display_data",
						data = {
							["image/png"] = "iVBORw0KGgo=",
							["text/plain"] = "<Figure size 640x480>",
						},
						metadata = {},
					},
					{
						output_type = "error",
						ename = "ZeroDivisionError",
						evalue = "division by zero",
						traceback = {
							"\27[0;31mZeroDivisionError\27[0m: division by zero",
							"  line 1, in <module>",
						},
					},
				},
			},
		},
	})
	assert_true(doc ~= nil and err == nil, "sample doc decodes")
	return doc :: Notebook.NotebookDoc
end

test("build_prompt: notebook-level prompt with session lists all cells, error status, and run command", function()
	local doc = make_sample_doc()
	local prompt = AgentPrompt.build_prompt({
		notebook_path = "/workspace/analysis.ipynb",
		session = "gpu-t4",
		doc = doc,
		python_bin = "/venv/bin/python",
		agent_script = "/plugin/scripts/nb_agent.py",
	})

	assert_contains(prompt, "Notebook: /workspace/analysis.ipynb", "includes notebook path")
	assert_contains(prompt, "Active Colab session: gpu-t4", "includes session")
	assert_contains(prompt, "#1 id=intro-md markdown [md]: # Experiment", "lists markdown cell")
	assert_contains(prompt, "#2 id=load-data code [1]: import pandas as pd", "lists code cell with exec count")
	assert_contains(prompt, "#3 id=train-cell code [2]: loss = 1 / 0", "lists failing cell")
	assert_contains(prompt, "ZeroDivisionError: division by zero", "flags error status in overview")
	assert_contains(
		prompt,
		"'/venv/bin/python' '/plugin/scripts/nb_agent.py' read --notebook '/workspace/analysis.ipynb'",
		"includes read CLI command"
	)
	assert_contains(
		prompt,
		"'/venv/bin/python' '/plugin/scripts/nb_agent.py' edit --notebook '/workspace/analysis.ipynb' --cell <id_or_idx> --source-file <file>",
		"includes edit CLI command"
	)
	assert_contains(
		prompt,
		"'/venv/bin/python' '/plugin/scripts/nb_agent.py' run --notebook '/workspace/analysis.ipynb' --session 'gpu-t4' --cell <id_or_idx>",
		"includes run CLI command when session attached"
	)
	assert_contains(prompt, "Do NOT provision or stop Colab VMs", "warns against VM lifecycle ops")
	assert_contains(prompt, "hot-reloads automatically in Tern", "mentions auto hot-reload")
end)

test("build_prompt: omits run command when no session attached", function()
	local doc = make_sample_doc()
	local prompt = AgentPrompt.build_prompt({
		notebook_path = "/workspace/analysis.ipynb",
		session = nil,
		doc = doc,
	})

	assert_contains(prompt, "Active Colab session: none attached yet", "notes missing session")
	assert_contains(prompt, "'python' 'scripts/nb_agent.py' read --notebook '/workspace/analysis.ipynb'", "defaults python and script")
	assert_not_contains(prompt, " run --notebook ", "omits run command without session")
end)

test("build_prompt: cell-level prompt includes source, ANSI-stripped traceback, exported PNGs, and cell id", function()
	local doc = make_sample_doc()
	local prompt = AgentPrompt.build_prompt({
		notebook_path = "/workspace/analysis.ipynb",
		session = "ml-dev",
		doc = doc,
		cell_id = "train-cell",
		exported_images = {
			{ cell_index = 3, cell_id = "train-cell", path = "/tmp/agent-images/cell-3-abc.png" },
		},
		python_bin = "/venv/bin/python",
		agent_script = "/plugin/scripts/nb_agent.py",
	})

	assert_contains(prompt, "Selected cell (#3, id=train-cell, type=code, execution_count=2):", "includes cell metadata")
	assert_contains(prompt, "loss = 1 / 0", "includes full cell source")
	assert_contains(prompt, "[error] ZeroDivisionError: division by zero", "includes error summary")
	assert_contains(prompt, "ZeroDivisionError: division by zero\n  line 1, in <module>", "strips ANSI escapes from traceback")
	assert_not_contains(prompt, "\27[0;31m", "no raw ANSI escape sequences")
	assert_contains(prompt, "Cell #3 (id=train-cell): /tmp/agent-images/cell-3-abc.png", "lists exported plot PNG path")
	assert_contains(prompt, "--cell 'train-cell' --source-file <file>", "targets specific cell in edit command")
	assert_contains(prompt, "--session 'ml-dev' --cell 'train-cell'", "targets specific cell in run command")
end)

test("build_prompt: caps oversized cell source and outputs at 4000 chars", function()
	local huge_source = string.rep("x = 12345\n", 600)
	local huge_output = string.rep("out line\n", 700)
	local doc = Notebook.decode({
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = {
			{
				id = "big-cell",
				cell_type = "code",
				metadata = {},
				execution_count = 4,
				source = huge_source,
				outputs = {
					{ output_type = "stream", name = "stdout", text = huge_output },
				},
			},
		},
	}) :: Notebook.NotebookDoc

	local prompt = AgentPrompt.build_prompt({
		notebook_path = "/workspace/big.ipynb",
		doc = doc,
		cell_id = "big-cell",
	})

	assert_contains(prompt, "... [truncated, " .. tostring(#huge_source) .. " chars total]", "truncates source")
	assert_contains(prompt, "... [truncated,", "truncates output")
	assert_true(#prompt < 10000, "prompt stays bounded")
end)

test("build_mcp_cli_command: quotes python binary and agent script cleanly", function()
	local cmd = AgentPrompt.build_mcp_cli_command(
		"C:/Program Files/Python/python.exe",
		"C:/Plugins/NotebookColab/scripts/nb_agent.py"
	)
	assert_eq(
		cmd,
		'claude mcp add notebook-colab -- "C:/Program Files/Python/python.exe" "C:/Plugins/NotebookColab/scripts/nb_agent.py" --mcp',
		"formatted MCP command"
	)

	local fallback = AgentPrompt.build_mcp_cli_command(nil, "/opt/nb_agent.py")
	assert_eq(
		fallback,
		"claude mcp add notebook-colab -- 'python' '/opt/nb_agent.py' --mcp",
		"defaults python binary when nil"
	)
end)

test("build_mcp_cli_command: safely quotes POSIX metacharacters, single quotes, CR/LF, and Windows trailing backslashes", function()
	local cmd_win = AgentPrompt.build_mcp_cli_command(
		"C:\\Python\\",
		"C:\\Plugins\\NotebookColab\\scripts\\nb_agent.py"
	)
	assert_eq(
		cmd_win,
		'claude mcp add notebook-colab -- "C:\\Python\\\\" "C:\\Plugins\\NotebookColab\\scripts\\nb_agent.py" --mcp',
		"doubles trailing backslash for Windows CommandLineToArgvW"
	)

	local cmd_win_quote = AgentPrompt.build_mcp_cli_command(
		'C:\\foo\\"bar\\',
		"C:\\dir\\nb_agent.py"
	)
	assert_eq(
		cmd_win_quote,
		'claude mcp add notebook-colab -- "C:\\foo\\\\\\"bar\\\\" "C:\\dir\\nb_agent.py" --mcp',
		"escapes embedded backslash-quote and trailing backslash on Windows"
	)

	local cmd_posix = AgentPrompt.build_mcp_cli_command(
		"/tmp/$(id)/it's/python",
		"/tmp/`whoami`/\"quoted\"\r\n/nb_agent.py"
	)
	assert_eq(
		cmd_posix,
		"claude mcp add notebook-colab -- '/tmp/$(id)/it'\\''s/python' '/tmp/`whoami`/\"quoted\"/nb_agent.py' --mcp",
		"single-quotes POSIX paths, escapes single quotes, and strips CR/LF"
	)
end)

test("build_prompt: quotes session and falls back to 1-based index for unsafe cell ids", function()
	local doc = Notebook.decode({
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = {
			{
				id = "c1; whoami && echo PWNED",
				cell_type = "code",
				metadata = {},
				execution_count = 1,
				source = "x = 1",
				outputs = {},
			},
		},
	}) :: Notebook.NotebookDoc

	local prompt = AgentPrompt.build_prompt({
		notebook_path = "/tmp/$(touch /tmp/pwn)/nb.ipynb",
		session = "demo$(id)",
		doc = doc,
		cell_id = "c1; whoami && echo PWNED",
		python_bin = "/venv/bin/python",
		agent_script = "/plugin/scripts/nb_agent.py",
	})

	assert_contains(
		prompt,
		"edit --notebook '/tmp/$(touch /tmp/pwn)/nb.ipynb' --cell '1' --source-file <file>",
		"uses quoted 1-based numeric index for unsafe cell id"
	)
	assert_contains(
		prompt,
		"run --notebook '/tmp/$(touch /tmp/pwn)/nb.ipynb' --session 'demo$(id)' --cell '1'",
		"single-quotes session and numeric cell index"
	)
	assert_not_contains(prompt, "--cell c1;", "does not emit raw shell metacharacters in --cell")
end)

test("reconcile_reload: keeps unchanged editors and focus, invalidates only modified cells", function()
	local old_doc = make_sample_doc()
	local new_doc = make_sample_doc()
	new_doc.cells[3].source = "loss = 1 / 2"

	local rec = AgentPrompt.reconcile_reload(old_doc, new_doc, "load-data", "load-data")
	assert_eq(rec.selected_cell_id, "load-data", "preserves selection")
	assert_true(rec.keep_focus, "keeps focus on unchanged cell")
	assert_eq(rec.changed_count, 1, "only one cell source changed")
	assert_true(not rec.cell_count_changed, "cell count unchanged")
	assert_true(rec.changed_editor_ids["train-cell"] == true, "marks modified cell editor stale")
	assert_true(rec.changed_editor_ids["load-data"] == nil, "keeps unchanged cell editor")
	assert_true(rec.changed_editor_ids["intro-md"] == nil, "keeps unchanged markdown editor")
end)

test("reconcile_reload: blurs focus when focused cell source changes externally", function()
	local old_doc = make_sample_doc()
	local new_doc = make_sample_doc()
	new_doc.cells[2].source = "import polars as pl"

	local rec = AgentPrompt.reconcile_reload(old_doc, new_doc, "load-data", "load-data")
	assert_eq(rec.selected_cell_id, "load-data", "keeps selection on existing id")
	assert_true(not rec.keep_focus, "blurs when focused cell source changed")
	assert_true(rec.changed_editor_ids["load-data"] == true, "marks changed focused editor stale")
end)

test("reconcile_reload: falls back to nearest index and blurs when selected/focused cell is deleted", function()
	local old_doc = make_sample_doc()
	local new_doc = make_sample_doc()
	table.remove(new_doc.cells, 3)

	local rec = AgentPrompt.reconcile_reload(old_doc, new_doc, "train-cell", "train-cell")
	assert_eq(rec.selected_cell_id, "load-data", "clamps selection to nearest remaining cell")
	assert_true(not rec.keep_focus, "blurs deleted focused cell")
	assert_true(rec.cell_count_changed, "detects cell count change")
	assert_true(rec.changed_editor_ids["train-cell"] == true, "marks removed cell editor stale")
	assert_true(rec.changed_editor_ids["load-data"] == nil, "keeps surviving unchanged cell editor")
end)

test("reconcile_reload: handles empty new notebook and newly added cells", function()
	local old_doc = make_sample_doc()
	local empty_doc = Notebook.decode({
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = {},
	}) :: Notebook.NotebookDoc

	local rec_empty = AgentPrompt.reconcile_reload(old_doc, empty_doc, "intro-md", nil)
	assert_eq(rec_empty.selected_cell_id, nil, "nil selection when reloaded notebook has zero cells")
	assert_true(not rec_empty.keep_focus, "keep_focus false when nothing focused")
	assert_true(rec_empty.cell_count_changed, "detects empty cell count")
	assert_eq(rec_empty.changed_count, 3, "all removed cells counted")

	local rec_added = AgentPrompt.reconcile_reload(empty_doc, old_doc, nil, nil)
	assert_eq(rec_added.selected_cell_id, "intro-md", "selects first cell when prior selection nil")
	assert_eq(rec_added.changed_count, 3, "all added cells counted")
	assert_true(rec_added.changed_editor_ids["intro-md"] == true, "marks newly added cell")
end)

print(string.format("agent_prompt_spec: %d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
