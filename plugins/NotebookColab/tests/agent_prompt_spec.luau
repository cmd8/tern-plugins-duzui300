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
		"'/venv/bin/python' '/plugin/scripts/nb_agent.py' patch --notebook '/workspace/analysis.ipynb' --cell <id_or_idx> --old <old> --new <new>",
		"includes patch CLI command"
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
		"patch --notebook '/tmp/$(touch /tmp/pwn)/nb.ipynb' --cell '1' --old <old> --new <new>",
		"uses quoted 1-based numeric index for unsafe cell id in patch command"
	)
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

test("build_prompt: intent=custom prepends Task line with trimmed instruction", function()
	local doc = make_sample_doc()
	local prompt = AgentPrompt.build_prompt({
		notebook_path = "/workspace/analysis.ipynb",
		session = "gpu-t4",
		doc = doc,
		cell_id = "train-cell",
		intent = "custom",
		instruction = "  Switch optimizer to AdamW and log gradient norm.  ",
	})

	assert_eq(
		string.sub(prompt, 1, 56),
		"Task: Switch optimizer to AdamW and log gradient norm.\n\n",
		"starts with custom Task header"
	)
	assert_contains(prompt, "patch --notebook '/workspace/analysis.ipynb' --cell 'train-cell' --old <old> --new <new>", "includes patch command for cell")

	local blank_custom = AgentPrompt.build_prompt({
		notebook_path = "/workspace/analysis.ipynb",
		doc = doc,
		intent = "custom",
		instruction = "   ",
	})
	assert_not_contains(blank_custom, "Task:", "omits Task line when custom instruction is blank")
end)

test("build_prompt: intent=fix_error includes Task line and up to last 6 upstream executed code cells capped at 3000 chars", function()
	local raw_cells: { any } = {
		{ id = "md-0", cell_type = "markdown", metadata = {}, source = "# Setup" },
	}
	for i = 1, 8 do
		table.insert(raw_cells, {
			id = "up-" .. tostring(i),
			cell_type = "code",
			metadata = {},
			execution_count = i,
			source = string.format("var_%d = %d\n%s", i, i, string.rep("# pad\n", 120)),
			outputs = {},
		})
	end
	table.insert(raw_cells, {
		id = "unexecuted",
		cell_type = "code",
		metadata = {},
		execution_count = nil,
		source = "never_ran = True",
		outputs = {},
	})
	table.insert(raw_cells, {
		id = "boom-cell",
		cell_type = "code",
		metadata = {},
		execution_count = 9,
		source = "result = var_8 / 0",
		outputs = {
			{
				output_type = "error",
				ename = "ZeroDivisionError",
				evalue = "division by zero",
				traceback = { "ZeroDivisionError: division by zero" },
			},
		},
	})

	local doc = Notebook.decode({
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = raw_cells,
	}) :: Notebook.NotebookDoc

	local prompt = AgentPrompt.build_prompt({
		notebook_path = "/workspace/exp.ipynb",
		session = "gpu-1",
		doc = doc,
		cell_id = "boom-cell",
		intent = "fix_error",
	})

	assert_contains(
		prompt,
		"Task: Diagnose and fix the error in cell #11 (id=boom-cell), patch the cell, and re-run it on Colab to verify.",
		"starts with fix_error Task line"
	)
	assert_contains(prompt, "Upstream executed cells:", "includes upstream executed cells section")
	assert_not_contains(prompt, "id=up-1,", "drops executed cells older than last 6")
	assert_not_contains(prompt, "id=up-2,", "drops 2nd executed cell beyond last 6")
	assert_contains(prompt, "id=up-3,", "keeps 3rd executed cell (6th from target)")
	assert_contains(prompt, "id=up-8,", "keeps most recent executed cell before target")
	assert_not_contains(prompt, "never_ran = True", "skips unexecuted code cells")
	assert_not_contains(prompt, "# Setup", "skips markdown cells in upstream section")

	local up_start = string.find(prompt, "Upstream executed cells:\n", 1, true)
	local sel_start = string.find(prompt, "\n\nSelected cell (", 1, true)
	assert_true(up_start ~= nil and sel_start ~= nil, "has upstream section before selected cell")
	local up_body = string.sub(prompt, (up_start :: number) + #"Upstream executed cells:\n", (sel_start :: number) - 1)
	assert_true(#up_body <= 3060, "caps upstream executed cells body near 3000 chars")
end)

test("build_prompt: intent=analyze_output starts with analyze Task header", function()
	local doc = make_sample_doc()
	local prompt = AgentPrompt.build_prompt({
		notebook_path = "/workspace/analysis.ipynb",
		session = "gpu-t4",
		doc = doc,
		cell_id = "load-data",
		intent = "analyze_output",
	})

	assert_contains(
		prompt,
		"Task: Inspect the outputs and exported plots from cell #2 (id=load-data), interpret the experiment results, and suggest concrete next steps.",
		"includes analyze_output Task line"
	)
	assert_not_contains(prompt, "Upstream executed cells:", "analyze_output omits upstream section")
end)

test("reconcile_three_way: clean local pane adopts disk_doc and classifies added, edited, and ran cells", function()
	local base_doc = make_sample_doc()
	local local_doc = make_sample_doc()
	local disk_doc = make_sample_doc()
	disk_doc.cells[1].source = "# Updated Experiment\nNotes here"
	disk_doc.cells[2].execution_count = 7
	disk_doc.cells[2].outputs = {
		{ output_type = "stream", name = "stdout", text = "Loaded 250 rows\n" },
	}
	table.insert(disk_doc.cells, {
		id = "eval-cell",
		has_disk_id = true,
		cell_type = "code",
		source = "print('eval')",
		source_shape = "lines",
		metadata = {},
		execution_count = nil,
		outputs = {},
		raw = nil,
	})

	local res = AgentPrompt.reconcile_three_way(base_doc, local_doc, disk_doc, false, "train-cell", "train-cell")
	assert_eq(res.kind, "merged", "clean reload merges directly")
	assert_true(res.doc == disk_doc, "adopts disk_doc verbatim")
	assert_true(not res.local_still_dirty, "clean pane stays clean")
	assert_eq(#res.conflict_cell_ids, 0, "no conflicts")
	assert_eq(res.agent_changes["intro-md"], "edited", "classifies source change as edited")
	assert_eq(res.agent_changes["load-data"], "ran", "classifies execution_count/output change as ran")
	assert_eq(res.agent_changes["eval-cell"], "added", "classifies new cell as added")
	assert_true(res.agent_changes["train-cell"] == nil, "unchanged cell omitted")
	assert_eq(#res.changed_list, 3, "changed_list records all 3 agent changes")
	assert_eq(res.changed_list[1].id, "intro-md", "changed_list ordered by index")
	assert_eq(res.changed_list[3].index, 4, "added cell has index 4")
	assert_eq(res.selected_cell_id, "train-cell", "keeps selection")
	assert_true(res.keep_focus, "keeps focus on unchanged cell")
	assert_true(res.changed_editor_ids["intro-md"] == true, "marks edited cell editor stale")
	assert_true(res.changed_editor_ids["eval-cell"] == true, "marks added cell editor stale")
	assert_true(res.changed_editor_ids["load-data"] == nil, "ran-only cell editor stays warm")
end)

test("reconcile_three_way: dirty local pane without base_doc returns conflict", function()
	local local_doc = make_sample_doc()
	local disk_doc = make_sample_doc()
	disk_doc.cells[3].source = "loss = 1 / 2"

	local res = AgentPrompt.reconcile_three_way(nil, local_doc, disk_doc, true, "load-data", "load-data")
	assert_eq(res.kind, "conflict", "conflicts when base_doc is nil")
	assert_true(res.doc == nil, "does not overwrite doc on conflict")
	assert_true(res.local_still_dirty, "stays dirty on conflict")
	assert_eq(#res.conflict_cell_ids, 0, "empty conflict_cell_ids when base unknown")
	assert_eq(res.agent_changes["train-cell"], "edited", "still reports agent change vs local")
end)

test("reconcile_three_way: merges disjoint edits preserving exact local cell object and focus", function()
	local base_doc = make_sample_doc()
	local local_doc = make_sample_doc()
	local disk_doc = make_sample_doc()

	local_doc.cells[2].source = "import pandas as pd\ndf = pd.read_csv('local_unsaved.csv')"
	local local_edited_cell = local_doc.cells[2]

	disk_doc.cells[3].source = "loss = 1 / 2"
	disk_doc.cells[3].execution_count = 5
	table.insert(disk_doc.cells, {
		id = "agent-added",
		has_disk_id = true,
		cell_type = "code",
		source = "print(loss)",
		source_shape = "lines",
		metadata = {},
		execution_count = 6,
		outputs = { { output_type = "stream", name = "stdout", text = "0.5\n" } },
		raw = nil,
	})

	local res = AgentPrompt.reconcile_three_way(base_doc, local_doc, disk_doc, true, "load-data", "load-data")
	assert_eq(res.kind, "merged", "disjoint edits merge cleanly")
	assert_true(res.doc ~= nil, "returns merged doc")
	assert_true(res.local_still_dirty, "remains dirty because local edits are unsaved")
	assert_eq(#res.conflict_cell_ids, 0, "no conflicts")

	local merged = res.doc :: Notebook.NotebookDoc
	assert_eq(#merged.cells, 4, "includes agent-added cell")
	assert_true(merged.cells[2] == local_edited_cell, "preserves exact local cell object for locally dirty cell")
	assert_eq(merged.cells[3].source, "loss = 1 / 2", "lands agent edit")
	assert_eq(merged.cells[4].id, "agent-added", "lands agent addition")
	assert_eq(disk_doc.cells[2].source, "import pandas as pd\ndf = pd.read_csv('data.csv')", "does not mutate disk_doc")

	assert_eq(res.agent_changes["train-cell"], "edited", "reports agent edit")
	assert_eq(res.agent_changes["agent-added"], "added", "reports agent add")
	assert_true(res.agent_changes["load-data"] == nil, "does not attribute local edit to agent")
	assert_true(res.keep_focus, "keeps focus on locally dirty cell")
	assert_true(res.changed_editor_ids["load-data"] == nil, "does not recreate locally edited cell editor")
	assert_true(res.changed_editor_ids["train-cell"] == true, "refreshes agent-edited cell editor")
	assert_true(res.changed_editor_ids["agent-added"] == true, "marks agent-added cell editor")
end)

test("reconcile_three_way: detects same-cell edit conflict, edit-vs-run conflict, and edit-vs-delete conflict", function()
	local base_doc = make_sample_doc()

	local local_edit = make_sample_doc()
	local_edit.cells[2].source = "df = load_a()"
	local disk_edit = make_sample_doc()
	disk_edit.cells[2].source = "df = load_b()"
	local res_edit = AgentPrompt.reconcile_three_way(base_doc, local_edit, disk_edit, true, "load-data", "load-data")
	assert_eq(res_edit.kind, "conflict", "conflicts when both edit same cell")
	assert_eq(#res_edit.conflict_cell_ids, 1, "one conflicting cell")
	assert_eq(res_edit.conflict_cell_ids[1], "load-data", "names conflicting cell")

	local disk_ran = make_sample_doc()
	disk_ran.cells[2].execution_count = 9
	disk_ran.cells[2].outputs = { { output_type = "stream", name = "stdout", text = "new output\n" } }
	local res_run = AgentPrompt.reconcile_three_way(base_doc, local_edit, disk_ran, true, "load-data", "load-data")
	assert_eq(res_run.kind, "conflict", "conflicts when user edits cell that agent ran")
	assert_eq(res_run.conflict_cell_ids[1], "load-data", "names edit-vs-run conflict cell")

	local disk_del = make_sample_doc()
	table.remove(disk_del.cells, 2)
	local res_del = AgentPrompt.reconcile_three_way(base_doc, local_edit, disk_del, true, "load-data", "load-data")
	assert_eq(res_del.kind, "conflict", "conflicts when user edits cell that agent deleted")
	assert_eq(res_del.conflict_cell_ids[1], "load-data", "names edit-vs-delete conflict cell")
end)

test("reconcile_three_way: conflicts when both sides make structural edits and merges when only local changes structure", function()
	local base_doc = make_sample_doc()

	local local_add = make_sample_doc()
	table.insert(local_add.cells, 1, {
		id = "local-new",
		has_disk_id = true,
		cell_type = "markdown",
		source = "## Local Note",
		source_shape = "lines",
		metadata = {},
		execution_count = nil,
		outputs = {},
		raw = nil,
	})

	local disk_reorder = make_sample_doc()
	disk_reorder.cells[2], disk_reorder.cells[3] = disk_reorder.cells[3], disk_reorder.cells[2]
	local res_struct = AgentPrompt.reconcile_three_way(base_doc, local_add, disk_reorder, true, "local-new", "local-new")
	assert_eq(res_struct.kind, "conflict", "conflicts when both local and disk alter structure")

	local disk_in_place = make_sample_doc()
	disk_in_place.cells[3].source = "loss = 0.0"
	local res_local_struct = AgentPrompt.reconcile_three_way(base_doc, local_add, disk_in_place, true, "local-new", "local-new")
	assert_eq(res_local_struct.kind, "merged", "merges local add with in-place disk edit")
	local merged = res_local_struct.doc :: Notebook.NotebookDoc
	assert_eq(#merged.cells, 4, "preserves local added cell")
	assert_eq(merged.cells[1].id, "local-new", "local added cell stays at index 1")
	assert_eq(merged.cells[4].source, "loss = 0.0", "disk edit lands on cell 4")
	assert_eq(res_local_struct.changed_list[1].id, "train-cell", "changed_list tracks agent-edited cell")
	assert_eq(res_local_struct.changed_list[1].index, 4, "changed_list index reflects merged position")

	local local_del = make_sample_doc()
	table.remove(local_del.cells, 3)
	local res_del_vs_edit = AgentPrompt.reconcile_three_way(base_doc, local_del, disk_in_place, true, "load-data", nil)
	assert_eq(res_del_vs_edit.kind, "conflict", "conflicts when local deleted a cell edited on disk")
	assert_eq(res_del_vs_edit.conflict_cell_ids[1], "train-cell", "names locally deleted conflicting cell")
end)

test("reconcile_three_way: records disk cell deletion as deleted in changed_list and agent_changes", function()
	local base_doc = make_sample_doc()
	local local_doc = make_sample_doc()
	local_doc.cells[2].source = "df = pd.read_csv('local.csv')"

	local disk_doc = make_sample_doc()
	table.remove(disk_doc.cells, 3)

	local res = AgentPrompt.reconcile_three_way(base_doc, local_doc, disk_doc, true, "load-data", "load-data")
	assert_eq(res.kind, "merged", "disjoint local edit merges with disk deletion")
	assert_true(res.doc ~= nil and #(res.doc :: Notebook.NotebookDoc).cells == 2, "merged doc drops deleted cell")
	assert_eq(res.agent_changes["train-cell"], "deleted", "classifies disk removal as deleted")
	assert_eq(#res.changed_list, 1, "changed_list includes deleted cell")
	assert_eq(res.changed_list[1].id, "train-cell", "records deleted cell id")
	assert_eq(res.changed_list[1].index, 3, "records deleted cell original index")
	assert_eq(res.changed_list[1].kind, "deleted", "records deleted kind")

	local res_clean = AgentPrompt.reconcile_three_way(base_doc, make_sample_doc(), disk_doc, false, "train-cell", nil)
	assert_eq(res_clean.kind, "merged", "clean reload merges disk deletion")
	assert_eq(#res_clean.changed_list, 1, "clean reload records deletion in changed_list")
	assert_eq(res_clean.changed_list[1].kind, "deleted", "clean reload tags entry as deleted")
end)

test("build_prompt: falls back to 1-based index when cell id starts with dash", function()
	local doc = Notebook.decode({
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = {
			{ id = "c0", cell_type = "code", metadata = {}, execution_count = 1, source = "a = 0", outputs = {} },
			{ id = "-x", cell_type = "code", metadata = {}, execution_count = 2, source = "x = 1 / 0", outputs = {} },
		},
	}) :: Notebook.NotebookDoc

	local prompt = AgentPrompt.build_prompt({
		notebook_path = "/workspace/nb.ipynb",
		session = "s1",
		doc = doc,
		cell_id = "-x",
		python_bin = "/venv/bin/python",
		agent_script = "/plugin/scripts/nb_agent.py",
	})

	assert_not_contains(prompt, "--cell '-x'", "never emits leading-dash cell id as CLI flag")
	assert_contains(prompt, "patch --notebook '/workspace/nb.ipynb' --cell '2' --old <old> --new <new>", "patch uses 1-based index")
	assert_contains(prompt, "edit --notebook '/workspace/nb.ipynb' --cell '2' --source-file <file>", "edit uses 1-based index")
	assert_contains(prompt, "run --notebook '/workspace/nb.ipynb' --session 's1' --cell '2'", "run uses 1-based index")
end)

print(string.format("agent_prompt_spec: %d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
