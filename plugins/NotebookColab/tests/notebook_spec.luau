--!strict

local serde = require("@lune/serde")

local Notebook = require("../lib/notebook")
local TextEdit = require("../lib/textedit")
local ColabCli = require("../lib/colab_cli")
local Ipc = require("../lib/ipc")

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

local ARRAY_MT = { __is_json_array = true }
local NULL_SENTINEL = newproxy(false)

local function is_tagged_array(v: any): boolean
	return type(v) == "table" and getmetatable(v) == ARRAY_MT
end

local codec: Notebook.JsonCodec = {
	array = function(t: { any }?): any
		local copy: { any } = {}
		if t ~= nil then
			for i = 1, #t do
				copy[i] = t[i]
			end
		end
		return setmetatable(copy, ARRAY_MT)
	end,
	null = NULL_SENTINEL,
	is_null = function(v: any): boolean
		return v == NULL_SENTINEL
	end,
}

test("notebook: new_empty creates valid nbformat 4.5 doc and encodes tagged arrays and null", function()
	local doc = Notebook.new_empty(codec)
	assert_eq(doc.nbformat, 4, "nbformat")
	assert_eq(doc.nbformat_minor, 5, "nbformat_minor")
	assert_eq(#doc.cells, 1, "one starter cell")
	assert_eq(doc.cells[1].id, "cell-1", "starter cell id")
	assert_eq(doc.cells[1].cell_type, "code", "starter cell type")
	assert_eq(doc.next_exec_count, 1, "initial next_exec_count")

	local enc = Notebook.encode(doc, codec)
	assert_true(is_tagged_array(enc.cells), "cells wrapped with codec.array")
	assert_true(is_tagged_array(enc.cells[1].outputs), "empty outputs wrapped with codec.array")
	assert_true(is_tagged_array(enc.cells[1].source), "empty lines source wrapped with codec.array")
	assert_eq(#enc.cells[1].source, 0, "empty lines source has length 0")
	assert_eq(enc.cells[1].execution_count, NULL_SENTINEL, "nil execution_count encodes as codec.null")
	assert_eq(enc.cells[1].id, "cell-1", "disk id written for new 4.5 cell")
end)

test("notebook: decode rejects invalid inputs", function()
	local d1, e1 = Notebook.decode(nil, codec)
	assert_true(d1 == nil and e1 ~= nil, "rejects nil")
	local d2, e2 = Notebook.decode("not a table", codec)
	assert_true(d2 == nil and e2 ~= nil, "rejects string")
	local d3, e3 = Notebook.decode({ nbformat = 4 }, codec)
	assert_true(d3 == nil and e3 ~= nil, "rejects missing cells")
end)

test("notebook: decode and encode round-trip preserves unknown keys, source shapes, disk ids, and outputs", function()
	local raw_nb = {
		nbformat = 4,
		nbformat_minor = 4,
		metadata = {
			kernelspec = { name = "python3", display_name = "Python 3" },
			colab = { provenance = { "a", "b" } },
		},
		custom_top_level = { flag = true, version = 7 },
		cells = {
			{
				cell_type = "code",
				metadata = { collapsed = false },
				source = { "x = 1\n", "print(x)" },
				execution_count = 3,
				custom_cell_key = "keep-code",
				outputs = {
					{
						output_type = "stream",
						name = "stdout",
						text = { "1\n", "done\n" },
						extra_out = "keep-stream",
					},
					{
						output_type = "display_data",
						data = {
							["text/plain"] = { "line1\n", "line2" },
							["image/png"] = "iVBORw0KGgo=",
							["application/json"] = { k = "v" },
						},
						metadata = { ["image/png"] = { width = 100 } },
						transient = { display_id = "disp-42", extra = 1 },
					},
					{
						output_type = "execute_result",
						execution_count = 3,
						data = { ["text/plain"] = "42" },
						metadata = {},
					},
					{
						output_type = "error",
						ename = "ValueError",
						evalue = "bad input",
						traceback = { "line 1", "ValueError: bad input" },
					},
				},
			},
			{
				id = "md-disk-1",
				cell_type = "markdown",
				metadata = {},
				source = "# Title\nBody",
				attachments = { ["pic.png"] = { ["image/png"] = "AAAA" } },
			},
			{
				cell_type = "code",
				metadata = {},
				source = "y = 2\n",
				execution_count = NULL_SENTINEL,
				outputs = {},
			},
		},
	}

	local doc, err = Notebook.decode(raw_nb, codec)
	assert_eq(err, nil, "decode succeeds")
	assert_true(doc ~= nil, "doc present")
	local d = doc :: Notebook.NotebookDoc

	assert_eq(d.nbformat, 4, "nbformat")
	assert_eq(d.nbformat_minor, 4, "nbformat_minor")
	assert_eq(d.next_exec_count, 4, "next_exec_count is max + 1")
	assert_eq(#d.cells, 3, "three cells decoded")

	assert_eq(d.cells[1].id, "cell-1", "deterministic generated id for missing disk id")
	assert_eq(d.cells[1].has_disk_id, false, "tracks missing disk id")
	assert_eq(d.cells[1].source, "x = 1\nprint(x)", "line array joined into source")
	assert_eq(d.cells[1].source_shape, "lines", "remembers lines shape")
	assert_eq(d.cells[1].outputs[1].text, "1\ndone\n", "stream array joined")
	assert_eq(d.cells[1].outputs[2].data and d.cells[1].outputs[2].data["text/plain"], "line1\nline2", "mime array joined")
	assert_eq(d.cells[1].outputs[2].display_id, "disp-42", "transient display_id captured")
	assert_eq(d.cells[1].outputs[2].data and d.cells[1].outputs[2].data["application/json"].k, "v", "json mime preserved")

	assert_eq(d.cells[2].id, "md-disk-1", "disk id kept")
	assert_eq(d.cells[2].has_disk_id, true, "tracks disk id")
	assert_eq(d.cells[2].source, "# Title\nBody", "string source kept")
	assert_eq(d.cells[2].source_shape, "string", "remembers string shape")

	assert_eq(d.cells[3].execution_count, nil, "null execution_count normalized to nil")

	local enc = Notebook.encode(d, codec)
	assert_eq(enc.custom_top_level.version, 7, "unknown top-level key preserved")
	assert_true(is_tagged_array(enc.cells), "cells is tagged array")
	assert_eq(enc.cells[1].id, nil, "cell without disk id does not invent disk id")
	assert_eq(enc.cells[1].custom_cell_key, "keep-code", "unknown cell key preserved")
	assert_true(is_tagged_array(enc.cells[1].source), "lines source encoded as array")
	assert_eq(#enc.cells[1].source, 2, "two source lines")
	assert_eq(enc.cells[1].source[1], "x = 1\n", "first line keeps newline")
	assert_eq(enc.cells[1].source[2], "print(x)", "second line without trailing newline")
	assert_eq(enc.cells[1].outputs[1].extra_out, "keep-stream", "unknown output key preserved")
	assert_eq(enc.cells[1].outputs[2].transient.display_id, "disp-42", "transient display_id encoded")
	assert_eq(enc.cells[1].outputs[2].transient.extra, 1, "transient extra field preserved")
	assert_true(is_tagged_array(enc.cells[1].outputs[4].traceback), "traceback wrapped with codec.array")

	assert_eq(enc.cells[2].id, "md-disk-1", "disk id preserved on encode")
	assert_eq(enc.cells[2].source, "# Title\nBody", "string source stays string")
	assert_eq(enc.cells[2].attachments["pic.png"]["image/png"], "AAAA", "markdown attachments preserved")
	assert_eq(enc.cells[2].outputs, nil, "markdown cell has no outputs key")

	assert_eq(enc.cells[3].execution_count, NULL_SENTINEL, "code cell nil execution_count encodes as null")
	assert_true(is_tagged_array(enc.cells[3].outputs), "empty outputs wrapped with codec.array")
end)

test("notebook: trailing newline in lines source round-trips without stray empty element", function()
	local raw_nb = {
		cells = {
			{
				cell_type = "code",
				source = { "a = 1\n", "b = 2\n" },
				metadata = {},
				outputs = {},
			},
		},
	}
	local doc = Notebook.decode(raw_nb, codec) :: Notebook.NotebookDoc
	assert_eq(doc.nbformat, 4, "default nbformat 4")
	assert_eq(doc.nbformat_minor, 5, "default nbformat_minor 5")
	assert_eq(doc.cells[1].source, "a = 1\nb = 2\n", "decoded source")

	local enc = Notebook.encode(doc, codec)
	assert_true(is_tagged_array(enc.cells[1].source), "source array")
	assert_eq(#enc.cells[1].source, 2, "no trailing empty string")
	assert_eq(enc.cells[1].source[1], "a = 1\n", "line 1")
	assert_eq(enc.cells[1].source[2], "b = 2\n", "line 2")
end)

test("notebook: encode does not mutate doc when caller mutates encoded table", function()
	local doc = Notebook.new_empty(codec)
	doc.metadata.title = "original"
	local enc = Notebook.encode(doc, codec)
	enc.metadata.title = "mutated"
	assert_eq(doc.metadata.title, "original", "doc metadata unaffected")
end)

test("notebook: encode_single_cell and extract_single_cell_outputs handle fallback execution", function()
	local single = Notebook.encode_single_cell("print('hi')", codec)
	assert_eq(single.nbformat, 4, "single nbformat")
	assert_true(is_tagged_array(single.cells), "single cells array")
	assert_eq(single.cells[1].source, "print('hi')", "single source")
	assert_eq(single.cells[1].execution_count, NULL_SENTINEL, "single execution_count null")
	assert_true(is_tagged_array(single.cells[1].outputs), "single outputs array")

	local out_nb = {
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = {
			{
				cell_type = "code",
				source = "print('hi')",
				metadata = {},
				outputs = {
					{ output_type = "stream", name = "stdout", text = { "hi\n" } },
					{ output_type = "error", ename = "ZeroDivisionError", evalue = "division by zero", traceback = { "tb" } },
				},
			},
		},
	}
	local outputs, err = Notebook.extract_single_cell_outputs(out_nb, codec)
	assert_eq(err, nil, "extract succeeds")
	assert_true(outputs ~= nil and #outputs == 2, "two outputs extracted")
	local outs = outputs :: { Notebook.OutputItem }
	assert_eq(outs[1].text, "hi\n", "stream normalized")
	local has_err, summary = Notebook.has_error_output(outs)
	assert_eq(has_err, true, "error detected")
	assert_eq(summary, "ZeroDivisionError: division by zero", "error summary")

	local no_err, no_summary = Notebook.has_error_output({ outs[1] })
	assert_eq(no_err, false, "no error")
	assert_eq(no_summary, nil, "nil summary")
end)

test("notebook: stream coalescing, pending_clear, update_display, and cell lifecycle ops", function()
	local doc = Notebook.new_empty(codec)
	local c1 = doc.cells[1].id

	assert_eq(Notebook.set_cell_source(doc, c1, "for i in range(3): print(i)"), true, "set_cell_source")
	assert_eq(Notebook.append_output(doc, c1, { output_type = "stream", name = "stdout", text = "0\n" }, false), true, "stdout 1")
	assert_eq(Notebook.append_output(doc, c1, { output_type = "stream", name = "stdout", text = "1\n" }, false), true, "stdout 2 coalesced")
	assert_eq(#doc.cells[1].outputs, 1, "consecutive stdout coalesced")
	assert_eq(doc.cells[1].outputs[1].text, "0\n1\n", "coalesced stdout text")

	assert_eq(Notebook.append_output(doc, c1, { output_type = "stream", name = "stderr", text = "warn\n" }, false), true, "stderr separate")
	assert_eq(#doc.cells[1].outputs, 2, "stderr does not coalesce into stdout")
	assert_eq(Notebook.append_output(doc, c1, { output_type = "stream", name = "stderr", text = "warn2\n" }, false), true, "stderr coalesced")
	assert_eq(#doc.cells[1].outputs, 2, "consecutive stderr coalesced")
	assert_eq(doc.cells[1].outputs[2].text, "warn\nwarn2\n", "stderr combined")

	assert_eq(
		Notebook.append_output(
			doc,
			c1,
			{ output_type = "display_data", data = { ["text/plain"] = "step 1" }, display_id = "prog-1" },
			true
		),
		true,
		"pending_clear clears prior outputs before appending"
	)
	assert_eq(#doc.cells[1].outputs, 1, "old outputs cleared by pending_clear")
	assert_eq(doc.cells[1].outputs[1].output_type, "display_data", "new display output appended")

	local updated = Notebook.update_display(doc, c1, "prog-1", { ["text/plain"] = { "step ", "2" } }, { width = 50 })
	assert_eq(updated, true, "update_display matches display_id")
	assert_eq(doc.cells[1].outputs[1].data and doc.cells[1].outputs[1].data["text/plain"], "step 2", "display data updated")
	assert_eq(doc.cells[1].outputs[1].metadata and doc.cells[1].outputs[1].metadata.width, 50, "display metadata updated")
	assert_eq(Notebook.update_display(doc, c1, "missing", { ["text/plain"] = "x" }), false, "missing display_id returns false")

	assert_eq(Notebook.append_output(doc, c1, { output_type = "execute_result", data = { ["text/plain"] = "99" } }, false), true, "execute_result added")
	local count1 = Notebook.finish_cell_run(doc, c1)
	assert_eq(count1, 1, "first run assigned count 1")
	assert_eq(doc.cells[1].execution_count, 1, "cell execution_count set")
	assert_eq(doc.cells[1].outputs[2].execution_count, 1, "execute_result execution_count backfilled")
	assert_eq(doc.next_exec_count, 2, "next_exec_count incremented")

	assert_eq(Notebook.prepare_cell_run(doc, c1), true, "prepare_cell_run")
	assert_eq(#doc.cells[1].outputs, 0, "outputs cleared on prepare")
	assert_eq(doc.cells[1].execution_count, nil, "execution_count cleared on prepare")

	local count5 = Notebook.finish_cell_run(doc, c1, 5)
	assert_eq(count5, 5, "explicit exec_count honored")
	assert_eq(doc.next_exec_count, 6, "next_exec_count advances past explicit count")
	assert_eq(Notebook.clear_outputs(doc, c1), true, "clear_outputs")
end)

test("notebook: insert, delete, restore, move, set_cell_type, and code_cell_ids", function()
	local doc = Notebook.new_empty(codec)
	local c1 = doc.cells[1]
	local c2 = Notebook.insert_cell(doc, c1.id, "markdown", false)
	local c0 = Notebook.insert_cell(doc, c1.id, "code", true)
	assert_eq(#doc.cells, 3, "three cells")
	assert_eq(doc.cells[1].id, c0.id, "inserted before c1")
	assert_eq(doc.cells[2].id, c1.id, "c1 in middle")
	assert_eq(doc.cells[3].id, c2.id, "c2 after c1")

	local code_ids = Notebook.code_cell_ids(doc)
	assert_eq(#code_ids, 2, "two code cells")
	assert_eq(code_ids[1], c0.id, "first code id")
	assert_eq(code_ids[2], c1.id, "second code id")

	assert_eq(Notebook.move_cell(doc, c0.id, -1), false, "cannot move past top")
	assert_eq(Notebook.move_cell(doc, c2.id, 1), false, "cannot move past bottom")
	assert_eq(Notebook.move_cell(doc, c2.id, -2), true, "move c2 to top")
	assert_eq(doc.cells[1].id, c2.id, "c2 now first")

	Notebook.append_output(doc, c1.id, { output_type = "stream", name = "stdout", text = "hi" }, false)
	Notebook.finish_cell_run(doc, c1.id)
	assert_eq(Notebook.set_cell_type(doc, c1.id, "markdown"), true, "convert code to markdown")
	assert_eq(#c1.outputs, 0, "converting away from code clears outputs")
	assert_eq(c1.execution_count, nil, "converting away from code clears execution_count")
	assert_eq(Notebook.set_cell_type(doc, c1.id, "markdown"), false, "no-op type change returns false")

	local removed, idx = Notebook.delete_cell(doc, c1.id)
	assert_true(removed ~= nil and idx == 3, "deleted c1 at index 3")
	assert_eq(#doc.cells, 2, "two cells remaining")
	Notebook.restore_cell(doc, removed :: Notebook.Cell, idx :: number)
	assert_eq(#doc.cells, 3, "restored to three cells")
	assert_eq(doc.cells[3].id, c1.id, "restored at original index")
end)

test("textedit: utf16_len and utf16_to_byte handle ASCII, CJK, and emoji surrogate pairs", function()
	local s = "a中🚀é"
	assert_eq(TextEdit.utf16_len(""), 0, "empty")
	assert_eq(TextEdit.utf16_len("hello"), 5, "ascii")
	assert_eq(TextEdit.utf16_len("中文"), 2, "3-byte UTF-8 CJK = 1 unit each")
	assert_eq(TextEdit.utf16_len("🚀"), 2, "4-byte UTF-8 emoji = 2 UTF-16 units")
	assert_eq(TextEdit.utf16_len(s), 5, "mixed length: 1 + 1 + 2 + 1")

	assert_eq(TextEdit.utf16_to_byte(s, 0), 1, "offset 0 -> byte 1")
	assert_eq(TextEdit.utf16_to_byte(s, 1), 2, "offset 1 -> start of 中")
	assert_eq(TextEdit.utf16_to_byte(s, 2), 5, "offset 2 -> start of 🚀")
	assert_eq(TextEdit.utf16_to_byte(s, 3), 5, "offset 3 mid-surrogate clamps to start of 🚀")
	assert_eq(TextEdit.utf16_to_byte(s, 4), 9, "offset 4 -> start of é")
	assert_eq(TextEdit.utf16_to_byte(s, 5), 11, "offset 5 -> end + 1")
	assert_eq(TextEdit.utf16_to_byte(s, 99), 11, "out of bounds clamps to len + 1")
	assert_eq(TextEdit.utf16_to_byte(s, -5), 1, "negative clamps to 1")
end)

test("textedit: splice16 inserts, replaces, and deletes across Chinese and emoji safely", function()
	local s1, c1 = TextEdit.splice16("打印🚀完成", 2, 4, "🎉!")
	assert_eq(s1, "打印🎉!完成", "replace emoji with emoji+ascii")
	assert_eq(c1, 5, "cursor after inserted 2+1 UTF-16 units")

	local s2, c2 = TextEdit.splice16(s1, 0, 2, "print(")
	assert_eq(s2, "print(🎉!完成", "replace CJK prefix")
	assert_eq(c2, 6, "cursor after ascii prefix")

	local s3, c3 = TextEdit.splice16(s2, 6, 9, "")
	assert_eq(s3, "print(完成", "delete emoji+ascii")
	assert_eq(c3, 6, "cursor stays at deletion point")
end)

test("textedit: apply_edit rejects stale len and manages bounded undo/redo stack", function()
	local ed = TextEdit.new_editor(0)
	local src = "a中🚀"

	local stale_ok, stale_src = TextEdit.apply_edit(src, ed, {
		from = 0,
		to = 0,
		text = "x",
		len = 999,
	}, 100)
	assert_eq(stale_ok, false, "stale edit rejected")
	assert_eq(stale_src, src, "source unchanged on stale edit")
	assert_eq(#ed.undo, 0, "undo stack untouched on stale edit")

	local ok1, src1 = TextEdit.apply_edit(src, ed, {
		from = 4,
		to = 4,
		text = "!",
		len = TextEdit.utf16_len(src),
	}, 200)
	assert_eq(ok1, true, "valid edit applied")
	assert_eq(src1, "a中🚀!", "text updated")
	assert_eq(ed.cursor, 5, "cursor advanced")
	assert_eq(ed.last_edit_at, 200, "timestamp recorded")

	local ok2, src2 = TextEdit.apply_edit(src1, ed, {
		from = 1,
		to = 2,
		text = "文",
		len = TextEdit.utf16_len(src1),
	}, 300)
	assert_eq(ok2, true, "second edit applied")
	assert_eq(src2, "a文🚀!", "replaced CJK char")

	local u1, us1 = TextEdit.undo(src2, ed)
	assert_eq(u1, true, "first undo")
	assert_eq(us1, "a中🚀!", "reverted second edit")
	assert_eq(ed.cursor, 5, "cursor restored")

	local u2, us2 = TextEdit.undo(us1, ed)
	assert_eq(u2, true, "second undo")
	assert_eq(us2, "a中🚀", "reverted first edit")
	assert_eq(ed.cursor, 0, "initial cursor restored")

	local u3, us3 = TextEdit.undo(us2, ed)
	assert_eq(u3, false, "undo on empty stack returns false")
	assert_eq(us3, "a中🚀", "unchanged")

	local r1, rs1 = TextEdit.redo(us2, ed)
	assert_eq(r1, true, "redo restores first edit")
	assert_eq(rs1, "a中🚀!", "redo text")

	local ok3, _ = TextEdit.apply_edit(rs1, ed, {
		from = 0,
		to = 0,
		text = ">",
		len = TextEdit.utf16_len(rs1),
	})
	assert_eq(ok3, true, "new edit after undo")
	assert_eq(#ed.redo, 0, "new edit clears redo stack")

	local bounded = TextEdit.new_editor(0)
	local s = ""
	for i = 1, 215 do
		local ok, nxt = TextEdit.apply_edit(s, bounded, {
			from = #s,
			to = #s,
			text = "a",
			len = #s,
		})
		assert_eq(ok, true, "edit " .. tostring(i))
		s = nxt
	end
	assert_eq(#bounded.undo, TextEdit.MAX_UNDO, "undo stack capped at 200")
end)

local UPDATE_BANNER = table.concat({
	"",
	"[colab] A new version of Colab CLI is available: 0.9.0 (current: 0.8.0)",
	"[colab] You can run 'colab update --install' to upgrade in place.",
	"[colab] Run 'uv tool upgrade google-colab-cli' to update.",
	'[colab] To silence this check, set "enable_update_check": false in ~/.config/colab-cli/settings.json',
	"",
}, "\n")

test("colab_cli: utf8_env, session validation, paths, and run paths", function()
	local env = ColabCli.utf8_env()
	assert_eq(env.PYTHONUTF8, "1", "PYTHONUTF8")
	assert_eq(env.PYTHONIOENCODING, "utf-8", "PYTHONIOENCODING")
	assert_eq(env.PYTHONUNBUFFERED, "1", "PYTHONUNBUFFERED")
	assert_eq(env.NO_COLOR, "1", "NO_COLOR")
	assert_eq(env.CLICOLOR, "0", "CLICOLOR")

	assert_eq(ColabCli.is_valid_session_name("train-t4_01.run"), true, "valid session name")
	assert_eq(ColabCli.is_valid_session_name("a"), true, "single char")
	assert_eq(ColabCli.is_valid_session_name(string.rep("a", 64)), true, "max length 64")
	assert_eq(ColabCli.is_valid_session_name(string.rep("a", 65)), false, "rejects > 64")
	assert_eq(ColabCli.is_valid_session_name("-leading-dash"), false, "rejects leading dash")
	assert_eq(ColabCli.is_valid_session_name(".hidden"), false, "rejects leading dot")
	assert_eq(ColabCli.is_valid_session_name("bad;rm"), false, "rejects shell metachar")
	assert_eq(ColabCli.is_valid_session_name("has space"), false, "rejects space")
	assert_eq(ColabCli.is_valid_session_name(""), false, "rejects empty")
	assert_eq(ColabCli.is_valid_session_name(nil), false, "rejects nil")
	assert_eq(ColabCli.sanitize_session_name("  gpu-1  "), "gpu-1", "trims valid name")
	assert_eq(ColabCli.sanitize_session_name("  -bad  "), nil, "rejects invalid after trim")

	assert_eq(ColabCli.is_absolute_path("/usr/bin/colab"), true, "posix abs")
	assert_eq(ColabCli.is_absolute_path("C:\\Users\\demo\\colab.exe"), true, "win backslash abs")
	assert_eq(ColabCli.is_absolute_path("D:/tools/colab.exe"), true, "win slash abs")
	assert_eq(ColabCli.is_absolute_path("colab.exe"), false, "bare relative")

	assert_eq(ColabCli.join_path("/tmp/data/", "/run"), "/tmp/data/run", "posix join")
	assert_eq(ColabCli.join_path("C:\\data\\", "run"), "C:\\data\\run", "win backslash join")
	assert_eq(ColabCli.dirname("C:\\Users\\demo\\nb.ipynb"), "C:\\Users\\demo", "win dirname")
	assert_eq(ColabCli.dirname("/a/b/c.ipynb"), "/a/b", "posix dirname")
	assert_eq(ColabCli.dirname("nb.ipynb"), ".", "relative dirname")
	assert_eq(ColabCli.basename("C:\\Users\\demo\\nb.ipynb"), "nb.ipynb", "win basename")
	assert_eq(ColabCli.basename("/a/b/c.ipynb"), "c.ipynb", "posix basename")

	local rp = ColabCli.make_run_paths("C:\\plugin\\data", "pane/1:abc", 7)
	assert_eq(rp.dir, "C:\\plugin\\data\\run", "run dir")
	assert_eq(rp.input, "C:\\plugin\\data\\run\\pane_1_abc-7.ipynb", "run input")
	assert_eq(rp.output, "C:\\plugin\\data\\run\\pane_1_abc-7_output.ipynb", "run output")
end)

test("colab_cli: candidate_bins and candidate_pythons order overrides and platform paths", function()
	local win_bins = ColabCli.candidate_bins(function(k: string): string?
		if k == "TERN_COLAB_BIN" then
			return "D:\\custom\\colab.exe"
		elseif k == "USERPROFILE" then
			return "C:\\Users\\demo"
		end
		return nil
	end, "windows")
	assert_eq(win_bins[1], "D:\\custom\\colab.exe", "env override first")
	assert_eq(win_bins[2], "C:\\Users\\demo/.local/bin/colab.exe", "userprofile exe second")

	local posix_bins = ColabCli.candidate_bins(function(k: string): string?
		if k == "HOME" then
			return "/home/demo"
		end
		return nil
	end, "linux")
	assert_eq(posix_bins[1], "/home/demo/.local/bin/colab", "home local bin first")

	local win_py = ColabCli.candidate_pythons(function(k: string): string?
		if k == "TERN_COLAB_PYTHON" then
			return "D:\\py\\python.exe"
		elseif k == "APPDATA" then
			return "C:\\Users\\demo\\AppData\\Roaming"
		elseif k == "LOCALAPPDATA" then
			return "C:\\Users\\demo\\AppData\\Local"
		end
		return nil
	end, "windows", "C:\\Users\\demo\\.local\\bin\\colab.exe")
	assert_eq(win_py[1], "D:\\py\\python.exe", "python override first")
	assert_eq(win_py[2], "C:\\Users\\demo\\AppData\\Roaming/uv/tools/google-colab-cli/Scripts/python.exe", "appdata uv venv")
	assert_eq(win_py[3], "C:\\Users\\demo\\AppData\\Local/uv/tools/google-colab-cli/Scripts/python.exe", "localappdata uv venv")
	assert_eq(win_py[4], "C:\\Users\\demo\\.local\\bin/python.exe", "sibling python")

	local posix_py = ColabCli.candidate_pythons(function(k: string): string?
		if k == "HOME" then
			return "/home/demo"
		end
		return nil
	end, "darwin", "/home/demo/.local/bin/colab")
	assert_eq(posix_py[1], "/home/demo/.local/share/uv/tools/google-colab-cli/bin/python", "posix uv python")
end)

test("colab_cli: parse_sessions, parse_usage, and update banner stripping", function()
	local sess_stdout = UPDATE_BANNER .. table.concat({
		"[train-t4] m-s-abc123 | Hardware: T4 | Shape: HIGHMEM | Variant: GPU | Status: IDLE",
		"[?] m-s-xyz999 | Hardware: A100 | Shape: STANDARD | Variant: GPU",
		"[tpu-1] ep-9 | Hardware: v5e1 | Shape: Standard | Variant: TPU | Status: BUSY (run.py)",
	}, "\r\n")
	local rows = ColabCli.parse_sessions(sess_stdout)
	assert_eq(#rows, 3, "three sessions parsed")
	assert_eq(rows[1].name, "train-t4", "row 1 name")
	assert_eq(rows[1].endpoint, "m-s-abc123", "row 1 endpoint")
	assert_eq(rows[1].hardware, "T4", "row 1 hardware")
	assert_eq(rows[1].shape, "HIGHMEM", "row 1 shape")
	assert_eq(rows[1].variant, "GPU", "row 1 variant excludes status")
	assert_eq(rows[1].status, "IDLE", "row 1 status")
	assert_eq(rows[1].orphaned, false, "row 1 not orphaned")

	assert_eq(rows[2].name, "?", "row 2 orphan marker")
	assert_eq(rows[2].orphaned, true, "row 2 orphaned")
	assert_eq(rows[2].status, nil, "row 2 no status")

	assert_eq(rows[3].variant, "TPU", "row 3 variant")
	assert_eq(rows[3].status, "BUSY (run.py)", "row 3 busy status")

	local usage_stdout = UPDATE_BANNER .. "Current balance: 85.20 compute units\nUsage rate: 1.96/hr\nActive assignments: 1\n"
	local usage = ColabCli.parse_usage(usage_stdout)
	assert_true(usage ~= nil, "usage parsed")
	if usage ~= nil then
		assert_eq(usage.balance, "85.20", "balance")
		assert_eq(usage.rate, "1.96/hr", "rate")
		assert_eq(usage.assignments, "1", "assignments")
	end
	assert_eq(ColabCli.parse_usage("nothing useful"), nil, "unrecognized usage yields nil")
end)

test("colab_cli: classify_error prioritizes timeout and network before auth and detects no_session", function()
	local tk, td = ColabCli.classify_error(-1, "", "", true)
	assert_eq(tk, "timeout", "timed_out returns timeout")
	assert_true(string.find(td, "timed out", 1, true) ~= nil, "timeout detail")

	local ssl_tb = table.concat({
		"┌───────────────────── Traceback (most recent call last) ──────────────────────┐",
		"│ C:\\Users\\u\\.venv\\Lib\\site-packages\\google\\oauth2\\credentials.py:401          │",
		"└──────────────────────────────────────────────────────────────────────────────┘",
		"SSLError: [SSL: UNEXPECTED_EOF_WHILE_READING] EOF occurred in violation of ",
		"protocol (_ssl.c:1032)",
	}, "\n")
	local nk, nd = ColabCli.classify_error(1, ssl_tb, "")
	assert_eq(nk, "network", "SSL error referencing oauth path classifies as network")
	assert_eq(nd, "SSLError: [SSL: UNEXPECTED_EOF_WHILE_READING] EOF occurred in violation of protocol (_ssl.c:1032)", "rich traceback unwrapped")

	local ak, ad = ColabCli.classify_error(1, UPDATE_BANNER .. "Error: Unauthenticated request (401)\n", "")
	assert_eq(ak, "auth", "401 classifies as auth")
	assert_eq(ad, "Error: Unauthenticated request (401)", "banner stripped from auth detail")

	local sk, _ = ColabCli.classify_error(1, "Error: Session not found: missing-box", "")
	assert_eq(sk, "no_session", "missing session classifies as no_session")

	local ck, cd = ColabCli.classify_error(2, UPDATE_BANNER, "")
	assert_eq(ck, "cli_error", "fallback kind is cli_error")
	assert_eq(cd, "colab exited with status 2", "fallback detail uses exit status")
end)

test("colab_cli: diagnose_empty_sessions catches silent 0.8.0 auth failure", function()
	local kind, detail = ColabCli.diagnose_empty_sessions(
		{ ok = true, status = 0, stdout = "", stderr = "" },
		{ ok = false, status = 1, stdout = "", stderr = UPDATE_BANNER .. "Error: OAuth credentials expired" }
	)
	assert_eq(kind, "auth", "silent auth failure detected")
	assert_eq(detail, "Error: OAuth credentials expired", "clean detail from usage")

	local ok_kind, ok_detail = ColabCli.diagnose_empty_sessions(
		{ ok = true, status = 0, stdout = "No active sessions.\n", stderr = "" },
		{ ok = true, status = 0, stdout = "Current balance: 50.0\n", stderr = "" }
	)
	assert_eq(ok_kind, nil, "truly empty sessions with valid usage returns nil")
	assert_eq(ok_detail, nil, "no detail when healthy")

	local non_empty_kind, _ = ColabCli.diagnose_empty_sessions(
		{ ok = true, status = 0, stdout = "[box] m-s-1 | Hardware: T4 | Shape: STANDARD | Variant: GPU\n", stderr = "" },
		{ ok = false, status = 1, stdout = "", stderr = "network error" }
	)
	assert_eq(non_empty_kind, nil, "non-empty sessions are not masked by usage failure")
end)

test("colab_cli: argv builders produce safe arrays and reject invalid sessions", function()
	local exec_args, exec_err = ColabCli.build_exec_args("/bin/colab", "ml-box", "/tmp/a.ipynb")
	assert_eq(exec_err, nil, "exec valid")
	assert_true(exec_args ~= nil, "exec args returned")
	if exec_args ~= nil then
		assert_eq(table.concat(exec_args, "|"), "/bin/colab|exec|-s|ml-box|-f|/tmp/a.ipynb|--timeout|0", "exec argv")
	end
	local bad_exec, bad_err = ColabCli.build_exec_args("/bin/colab", "bad;name", "/tmp/a.ipynb")
	assert_eq(bad_exec, nil, "exec rejects bad session")
	assert_true(bad_err ~= nil, "exec error message")

	assert_eq(table.concat(ColabCli.build_sessions_args("colab"), "|"), "colab|sessions", "sessions argv")
	assert_eq(table.concat(ColabCli.build_usage_args("colab"), "|"), "colab|usage", "usage argv")

	local new_gpu, _ = ColabCli.build_new_args("colab", "gpu-run", { gpu = "A100", high_mem = true })
	assert_true(new_gpu ~= nil, "new gpu args")
	if new_gpu ~= nil then
		assert_eq(table.concat(new_gpu, "|"), "colab|new|-s|gpu-run|--gpu|A100|--high-mem", "new gpu argv")
	end

	local new_tpu, _ = ColabCli.build_new_args("colab", "tpu-run", { tpu = "v5e1" })
	assert_true(new_tpu ~= nil, "new tpu args")
	if new_tpu ~= nil then
		assert_eq(table.concat(new_tpu, "|"), "colab|new|-s|tpu-run|--tpu|v5e1", "new tpu argv")
	end

	local stop_args, _ = ColabCli.build_stop_args("colab", "gpu-run")
	assert_true(stop_args ~= nil, "stop args")
	if stop_args ~= nil then
		assert_eq(table.concat(stop_args, "|"), "colab|stop|-s|gpu-run", "stop argv")
	end

	local restart_args, _ = ColabCli.build_restart_args("colab", "gpu-run")
	assert_true(restart_args ~= nil, "restart args")
	if restart_args ~= nil then
		assert_eq(table.concat(restart_args, "|"), "colab|restart-kernel|-s|gpu-run", "restart argv")
	end
	assert_eq(ColabCli.build_restart_args("colab", "../bad"), nil, "restart rejects traversal")
end)

test("ipc: encode_link and parse_link round-trip strictly under tern-notebook-colab scheme", function()
	assert_eq(Ipc.SCHEME, "tern-notebook-colab", "scheme constant")

	local url = Ipc.encode_link("pick_session", {
		pane = "pane 1&2",
		current = "train+t4=ok",
		omitted = nil,
	})
	assert_eq(
		url,
		"tern-notebook-colab://pick_session?current=train%2Bt4%3Dok&pane=pane%201%262",
		"deterministic sorted URL-encoded link"
	)

	local parsed = Ipc.parse_link(url)
	assert_true(parsed ~= nil, "parsed valid link")
	if parsed ~= nil then
		assert_eq(parsed.action, "pick_session", "action decoded")
		assert_eq(parsed.params.pane, "pane 1&2", "pane decoded")
		assert_eq(parsed.params.current, "train+t4=ok", "current decoded")
	end

	local bare = Ipc.parse_link(Ipc.encode_link("refresh"))
	assert_true(bare ~= nil and bare.action == "refresh", "link without query params")

	assert_eq(Ipc.parse_link("https://example.com/pick_session"), nil, "rejects https scheme")
	assert_eq(Ipc.parse_link("tern-notebook-colab://"), nil, "rejects empty action")
	assert_eq(Ipc.parse_link("tern-notebook-colab://?a=1"), nil, "rejects missing action before query")
end)

test("ipc: make_event, is_ipc_event, and parse_event use action wire format and ignore UI actions", function()
	local function encode_json(v: any): string
		return serde.encode("json", v)
	end
	local function decode_json(s: string): any
		return serde.decode("json", s)
	end

	assert_eq(Ipc.NODE_ID, "__nb_ipc__", "ipc node id")

	local ev = Ipc.make_event("set_session", { session = "train-t4", force = true }, encode_json)
	assert_eq(ev.ev, "action", "ev discriminator")
	assert_eq(ev.id, "__nb_ipc__", "ipc node id")
	assert_eq(ev.act, "set_session", "action name")
	assert_eq(type(ev.value), "string", "encoded json value")
	assert_eq(Ipc.is_ipc_event(ev), true, "valid ipc event")

	local act, payload = Ipc.parse_event(ev, decode_json)
	assert_eq(act, "set_session", "parsed action")
	assert_true(payload ~= nil, "parsed payload present")
	if payload ~= nil then
		assert_eq(payload.session, "train-t4", "round-trip session")
		assert_eq(payload.force, true, "round-trip boolean")
	end

	local bare_ev = Ipc.make_event("run_all", nil, encode_json)
	assert_eq(bare_ev.value, nil, "nil payload omits value")
	local bare_act, bare_payload = Ipc.parse_event(bare_ev, decode_json)
	assert_eq(bare_act, "run_all", "bare action parsed")
	assert_true(bare_payload ~= nil and next(bare_payload) == nil, "bare payload defaults to empty table")

	local table_act, table_payload = Ipc.parse_event({
		ev = "action",
		id = "__nb_ipc__",
		act = "set_session",
		value = { session = "direct-box" },
	}, decode_json)
	assert_eq(table_act, "set_session", "table value action")
	assert_true(table_payload ~= nil and table_payload.session == "direct-box", "table value preserved")

	local bad_json_act, bad_json_payload = Ipc.parse_event({
		ev = "action",
		id = "__nb_ipc__",
		act = "interrupt",
		value = "{not valid json",
	}, decode_json)
	assert_eq(bad_json_act, "interrupt", "malformed json still returns action")
	assert_true(bad_json_payload ~= nil and next(bad_json_payload) == nil, "malformed json falls back to empty table")

	local ui_btn = { ev = "action", id = "dock.run_all", act = "run_all" }
	assert_eq(Ipc.is_ipc_event(ui_btn), false, "rejects UI button action")
	local ui_act, ui_payload = Ipc.parse_event(ui_btn, decode_json)
	assert_eq(ui_act, nil, "parse_event ignores UI button action")
	assert_eq(ui_payload, nil, "parse_event returns nil payload for UI button action")

	local cell_btn = { ev = "action", id = "cell.run.1", act = "run_cell", value = "cell-1" }
	assert_eq(Ipc.is_ipc_event(cell_btn), false, "rejects cell UI action")
	assert_eq(Ipc.parse_event(cell_btn, decode_json), nil, "parse_event ignores cell UI action")

	assert_eq(Ipc.is_ipc_event({ ev = "ipc", action = "set_session", payload = {} }), false, "rejects legacy ipc ev")
	assert_eq(Ipc.is_ipc_event({ ev = "click", id = "__nb_ipc__", act = "run_all" }), false, "rejects non-action ev")
	assert_eq(Ipc.is_ipc_event({ ev = "action", id = "__nb_ipc__", act = "" }), false, "rejects empty act")
	assert_eq(Ipc.is_ipc_event(nil), false, "rejects nil")
end)

test("notebook: decode avoids generated id collisions and update_display works notebook-wide", function()
	local raw_nb = {
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = {
			{ id = "cell-1", cell_type = "code", metadata = {}, source = "a = 1", outputs = {} },
			{ cell_type = "code", metadata = {}, source = "b = 2", outputs = {} },
		},
	}
	local doc = Notebook.decode(raw_nb, codec) :: Notebook.NotebookDoc
	assert_eq(doc.cells[1].id, "cell-1", "existing disk id kept")
	assert_eq(doc.cells[2].id, "cell-2", "generated id avoids cell-1 collision")

	Notebook.append_output(
		doc,
		"cell-2",
		{ output_type = "display_data", data = { ["text/plain"] = "v1" }, display_id = "shared-1" },
		false
	)
	local bad_append = Notebook.append_output(doc, "cell-2", ({ output_type = "" } :: any), true)
	assert_eq(bad_append, false, "invalid output rejected")
	assert_eq(#doc.cells[2].outputs, 1, "invalid output with pending_clear preserves existing outputs")

	assert_eq(Notebook.update_display(doc, nil, "shared-1", { ["text/plain"] = "v2" }), true, "notebook-wide update_display")
	assert_eq(doc.cells[2].outputs[1].data and doc.cells[2].outputs[1].data["text/plain"], "v2", "updated data via nil cell_id")
end)

test("notebook: clone_value preserves array-tagged empty nested arrays across decode and encode", function()
	local raw_nb = {
		nbformat = 4,
		nbformat_minor = 5,
		metadata = { empty_list = codec.array({}), empty_map = {} },
		cells = {
			{
				id = "c1",
				cell_type = "code",
				metadata = {
					tags = codec.array({}),
					nested = { items = codec.array({}), config = {} },
				},
				source = "x = 1",
				outputs = {},
			},
		},
	}
	local doc, err = Notebook.decode(raw_nb, codec)
	assert_eq(err, nil, "decode succeeds")
	local d = doc :: Notebook.NotebookDoc
	assert_true(is_tagged_array(d.cells[1].metadata.tags), "decoded empty tags stays array-tagged")
	assert_true(not is_tagged_array(d.cells[1].metadata.nested.config), "decoded empty object stays untagged")

	local enc = Notebook.encode(d, codec)
	assert_true(is_tagged_array(enc.metadata.empty_list), "encoded top-level empty list stays array-tagged")
	assert_true(not is_tagged_array(enc.metadata.empty_map), "encoded top-level empty map stays untagged")
	assert_true(is_tagged_array(enc.cells[1].metadata.tags), "encoded cell.metadata.tags stays array-tagged")
	assert_eq(#enc.cells[1].metadata.tags, 0, "encoded cell.metadata.tags remains empty")
	assert_true(is_tagged_array(enc.cells[1].metadata.nested.items), "encoded nested empty array stays array-tagged")
	assert_true(not is_tagged_array(enc.cells[1].metadata.nested.config), "encoded nested empty object stays untagged")
end)

test("notebook: duplicate disk cell IDs are deduplicated for independent find_cell and delete_cell", function()
	local raw_nb = {
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = {
			{ id = "dup-1", cell_type = "code", metadata = {}, source = "first", outputs = {} },
			{ id = "dup-1", cell_type = "code", metadata = {}, source = "second", outputs = {} },
			{ id = "cell-1", cell_type = "code", metadata = {}, source = "third", outputs = {} },
		},
	}
	local doc, err = Notebook.decode(raw_nb, codec)
	assert_eq(err, nil, "decode succeeds")
	local d = doc :: Notebook.NotebookDoc
	assert_eq(#d.cells, 3, "three cells decoded")

	local id1 = d.cells[1].id
	local id2 = d.cells[2].id
	local id3 = d.cells[3].id
	assert_eq(id1, "dup-1", "first occurrence keeps disk id")
	assert_eq(id3, "cell-1", "existing cell-1 disk id kept")
	assert_true(id2 ~= id1 and id2 ~= id3, "duplicate receives unique non-colliding id")

	local found1 = Notebook.find_cell(d, id1)
	local found2 = Notebook.find_cell(d, id2)
	assert_true(found1 ~= nil and found1.source == "first", "find_cell targets first cell")
	assert_true(found2 ~= nil and found2.source == "second", "find_cell targets deduplicated second cell")

	local removed, removed_idx = Notebook.delete_cell(d, id2)
	assert_true(removed ~= nil and removed.source == "second" and removed_idx == 2, "delete_cell removes only second cell")
	assert_eq(#d.cells, 2, "two cells remain")
	local still_first = Notebook.find_cell(d, id1)
	assert_true(still_first ~= nil and still_first.source == "first", "first cell remains intact")
	assert_eq(Notebook.find_cell(d, id2), nil, "deleted deduplicated cell is gone")
end)

test("notebook: decode rejects non-array object for cells", function()
	local d_obj, e_obj = Notebook.decode({ nbformat = 4, cells = { foo = 1 } }, codec)
	assert_true(d_obj == nil and e_obj ~= nil, "rejects map object for cells")

	local d_mixed, e_mixed = Notebook.decode({
		nbformat = 4,
		cells = { [1] = { cell_type = "code", source = "a = 1", outputs = {} }, foo = 1 },
	}, codec)
	assert_true(d_mixed == nil and e_mixed ~= nil, "rejects mixed array/map table for cells")

	local d_empty, e_empty = Notebook.decode({ nbformat = 4, cells = {} }, codec)
	assert_true(d_empty ~= nil and e_empty == nil, "accepts empty cells table")
end)

test("notebook: append_output forwards codec for table-based json.null sentinels", function()
	local TABLE_NULL: any = { __is_null = true }
	local table_codec: Notebook.JsonCodec = {
		array = codec.array,
		null = TABLE_NULL,
		is_null = function(v: any): boolean
			return v == TABLE_NULL
		end,
	}

	local doc = Notebook.new_empty(table_codec)
	local cid = doc.cells[1].id

	assert_eq(Notebook.append_output(doc, cid, TABLE_NULL, false, table_codec), false, "rejects table null output item")
	assert_eq(#doc.cells[1].outputs, 0, "no output appended for table null")

	local ok_disp = Notebook.append_output(doc, cid, {
		output_type = "display_data",
		data = { ["text/plain"] = { "hello", TABLE_NULL } },
		metadata = TABLE_NULL,
		transient = TABLE_NULL,
	} :: any, false, table_codec)
	assert_eq(ok_disp, true, "display_data with table null fields accepted")
	local disp = doc.cells[1].outputs[1]
	assert_true(disp.metadata ~= nil and next(disp.metadata) == nil, "table null metadata normalized to empty table")
	assert_eq(disp.transient, nil, "table null transient normalized to nil")

	local ok_err = Notebook.append_output(doc, cid, {
		output_type = "error",
		ename = "RuntimeError",
		evalue = "boom",
		traceback = { "line1", TABLE_NULL, "line2" },
	} :: any, false, table_codec)
	assert_eq(ok_err, true, "error output with table null traceback entry accepted")
	local err_out = doc.cells[1].outputs[2]
	assert_true(err_out.traceback ~= nil and #err_out.traceback == 2, "table null skipped in traceback")
	assert_eq(err_out.traceback and err_out.traceback[1], "line1", "traceback line 1")
	assert_eq(err_out.traceback and err_out.traceback[2], "line2", "traceback line 2")

	local ok_stream = Notebook.append_output(doc, cid, {
		output_type = "stream",
		name = "stdout",
		text = { "hi", TABLE_NULL, "!" },
	} :: any, false, table_codec)
	assert_eq(ok_stream, true, "stream with table null chunk accepted")
	assert_eq(doc.cells[1].outputs[3].text, "hi!", "table null chunk normalized to empty string")
end)

test("notebook: stream output preserves text_shape across round-trip", function()
	local raw_nb = {
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = {
			{
				id = "c1",
				cell_type = "code",
				metadata = {},
				source = "print('a')",
				outputs = {
					{ output_type = "stream", name = "stdout", text = { "line1\n", "line2\n" } },
					{ output_type = "stream", name = "stderr", text = "err1\nerr2\n" },
				},
			},
		},
	}
	local doc, err = Notebook.decode(raw_nb, codec)
	assert_eq(err, nil, "decode succeeds")
	local d = doc :: Notebook.NotebookDoc
	assert_eq(d.cells[1].outputs[1].text_shape, "lines", "array stream decoded with lines shape")
	assert_eq(d.cells[1].outputs[2].text_shape, "string", "string stream decoded with string shape")

	local enc = Notebook.encode(d, codec)
	local enc_stdout = enc.cells[1].outputs[1]
	local enc_stderr = enc.cells[1].outputs[2]
	assert_true(is_tagged_array(enc_stdout.text), "lines stream encodes as tagged array")
	assert_eq(#enc_stdout.text, 2, "two lines preserved")
	assert_eq(enc_stdout.text[1], "line1\n", "line 1 preserved")
	assert_eq(enc_stdout.text[2], "line2\n", "line 2 preserved")
	assert_eq(enc_stdout.text_shape, nil, "text_shape not leaked to disk json")
	assert_eq(type(enc_stderr.text), "string", "string stream encodes as string")
	assert_eq(enc_stderr.text, "err1\nerr2\n", "string stream text preserved")
	assert_eq(enc_stderr.text_shape, nil, "text_shape not leaked on string stream")
end)

test("colab_cli: build_new_args validates gpu and tpu accelerator values", function()
	local invalid_values = { "--evil", "T4;rm", "", "-T4", ".dot", "bad space", string.rep("A", 33) }
	for _, bad in ipairs(invalid_values) do
		local ga, ge = ColabCli.build_new_args("colab", "box", { gpu = bad })
		assert_eq(ga, nil, "rejects invalid gpu: " .. bad)
		assert_true(ge ~= nil, "returns error for invalid gpu: " .. bad)

		local ta, te = ColabCli.build_new_args("colab", "box", { tpu = bad })
		assert_eq(ta, nil, "rejects invalid tpu: " .. bad)
		assert_true(te ~= nil, "returns error for invalid tpu: " .. bad)
	end

	local valid_gpu, gpu_err = ColabCli.build_new_args("colab", "box", { gpu = "T4" })
	assert_eq(gpu_err, nil, "accepts T4 gpu")
	assert_true(valid_gpu ~= nil and table.concat(valid_gpu, "|") == "colab|new|-s|box|--gpu|T4", "T4 argv")

	local valid_tpu, tpu_err = ColabCli.build_new_args("colab", "box", { tpu = "v5e1" })
	assert_eq(tpu_err, nil, "accepts v5e1 tpu")
	assert_true(valid_tpu ~= nil and table.concat(valid_tpu, "|") == "colab|new|-s|box|--tpu|v5e1", "v5e1 argv")
end)

test("ipc: parse_link strips fragment and trailing slashes and rejects empty action", function()
	local with_frag = Ipc.parse_link("tern-notebook-colab://pick_session/#section")
	assert_true(with_frag ~= nil, "parses action with trailing slash and fragment")
	if with_frag ~= nil then
		assert_eq(with_frag.action, "pick_session", "stripped trailing slash and fragment")
	end

	local with_query_frag = Ipc.parse_link("tern-notebook-colab://pick_session///?pane=p1&mode=fast#frag")
	assert_true(with_query_frag ~= nil, "parses action with slashes, query, and fragment")
	if with_query_frag ~= nil then
		assert_eq(with_query_frag.action, "pick_session", "stripped multiple trailing slashes")
		assert_eq(with_query_frag.params.pane, "p1", "kept pane param")
		assert_eq(with_query_frag.params.mode, "fast", "stripped fragment from last param value")
	end

	local bare_frag = Ipc.parse_link("tern-notebook-colab://refresh#top")
	assert_true(bare_frag ~= nil and bare_frag.action == "refresh", "stripped fragment from bare action")

	assert_eq(Ipc.parse_link("tern-notebook-colab:///"), nil, "rejects slash-only action")
	assert_eq(Ipc.parse_link("tern-notebook-colab://#frag"), nil, "rejects fragment-only action")
	assert_eq(Ipc.parse_link("tern-notebook-colab:///?a=1#frag"), nil, "rejects slash-only action with query")
	assert_eq(Ipc.parse_link("tern-notebook-colab://%2F"), nil, "rejects encoded slash-only action")
end)

test("notebook: clone_doc handles protected-metatable arrays across decode, clone, mutate, and encode", function()
	local PROTECTED_MT = { __metatable = true }
	local PROTECTED_NULL = newproxy(false)
	local protected_codec: Notebook.JsonCodec = {
		array = function(t: { any }?): any
			local copy: { any } = {}
			if t ~= nil then
				for i = 1, #t do
					copy[i] = t[i]
				end
			end
			return setmetatable(copy, PROTECTED_MT)
		end,
		null = PROTECTED_NULL,
		is_null = function(v: any): boolean
			return v == PROTECTED_NULL
		end,
	}

	local sample_empty = protected_codec.array({})
	assert_eq(getmetatable(sample_empty), true, "protected array reports boolean metatable")

	local raw_nb = {
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {
			empty_arr = protected_codec.array({}),
			empty_obj = {},
			nullable = PROTECTED_NULL,
			nested = { items = protected_codec.array({ "a", PROTECTED_NULL, "b" }) },
		},
		extra_root = {
			flags = protected_codec.array({}),
			scores = protected_codec.array({ 1, 2 }),
			missing = PROTECTED_NULL,
		},
		cells = protected_codec.array({
			{
				id = "c-code",
				cell_type = "code",
				source = protected_codec.array({ "x = 1\n", "x" }),
				execution_count = 2,
				metadata = {
					tags = protected_codec.array({}),
					labels = protected_codec.array({ "train", "gpu" }),
					config = {},
					sentinel = PROTECTED_NULL,
				},
				custom_cell = {
					history = protected_codec.array({}),
					note = "orig",
				},
				outputs = protected_codec.array({
					{
						output_type = "stream",
						name = "stdout",
						text = protected_codec.array({ "hello\n" }),
						extra_stream = protected_codec.array({ "s1" }),
					},
					{
						output_type = "display_data",
						data = {
							["text/plain"] = "widget",
							["application/json"] = {
								empty = protected_codec.array({}),
								values = protected_codec.array({ 10, PROTECTED_NULL }),
							},
						},
						metadata = {
							hints = protected_codec.array({}),
							width = 320,
						},
						transient = {
							display_id = "disp-1",
							extra_list = protected_codec.array({ "t1" }),
						},
						extra_disp = { k = "v" },
					},
					{
						output_type = "execute_result",
						execution_count = 2,
						data = { ["text/plain"] = "1" },
						metadata = {},
					},
					{
						output_type = "error",
						ename = "ValueError",
						evalue = "bad",
						traceback = protected_codec.array({ "tb1", "tb2" }),
						extra_err = protected_codec.array({}),
					},
				}),
			},
		}),
	}

	local doc, err = Notebook.decode(raw_nb, protected_codec)
	assert_eq(err, nil, "decode with protected codec succeeds")
	assert_true(doc ~= nil, "decoded doc present")
	local orig = doc :: Notebook.NotebookDoc

	local cloned = Notebook.clone_doc(orig, protected_codec)
	assert_eq(cloned.nbformat, orig.nbformat, "cloned nbformat")
	assert_eq(cloned.nbformat_minor, orig.nbformat_minor, "cloned nbformat_minor")
	assert_eq(cloned.next_exec_count, orig.next_exec_count, "cloned next_exec_count")
	assert_eq(cloned.next_cell_seq, orig.next_cell_seq, "cloned next_cell_seq")
	assert_eq(#cloned.cells, 1, "cloned cell count")
	assert_eq(getmetatable(cloned.metadata.empty_arr), true, "cloned root empty array stays tagged")
	assert_eq(getmetatable(cloned.metadata.empty_obj), nil, "cloned root empty object stays untagged")
	assert_eq(cloned.metadata.nullable, PROTECTED_NULL, "cloned root null preserved")
	assert_eq(getmetatable(cloned.cells[1].metadata.tags), true, "cloned cell tags empty array stays tagged")
	assert_eq(getmetatable(cloned.cells[1].metadata.config), nil, "cloned cell empty object stays untagged")
	assert_eq(cloned.cells[1].metadata.sentinel, PROTECTED_NULL, "cloned cell null preserved")
	assert_eq(cloned.cells[1].outputs[1].text_shape, "lines", "cloned stream text_shape preserved")
	assert_eq(cloned.cells[1].outputs[2].display_id, "disp-1", "cloned display_id preserved")
	assert_eq(cloned.cells[1].outputs[3].execution_count, 2, "cloned execute_result execution_count preserved")
	assert_eq(cloned.cells[1].outputs[4].ename, "ValueError", "cloned error ename preserved")
	assert_eq(cloned.cells[1].outputs[4].evalue, "bad", "cloned error evalue preserved")

	cloned.metadata.nested.items[1] = "mutated"
	cloned.metadata.empty_arr[1] = "added"
	if cloned.raw ~= nil then
		cloned.raw.extra_root.scores[1] = 999
		cloned.raw.extra_root.flags[1] = "flagged"
	end
	cloned.cells[1].metadata.tags[1] = "mutated-tag"
	cloned.cells[1].metadata.labels[1] = "mutated-label"
	if cloned.cells[1].raw ~= nil then
		cloned.cells[1].raw.custom_cell.note = "changed"
		cloned.cells[1].raw.custom_cell.history[1] = "h1"
	end
	if cloned.cells[1].outputs[2].data ~= nil then
		cloned.cells[1].outputs[2].data["application/json"].values[1] = 777
		cloned.cells[1].outputs[2].data["application/json"].empty[1] = "x"
	end
	if cloned.cells[1].outputs[2].metadata ~= nil then
		cloned.cells[1].outputs[2].metadata.width = 999
	end
	if cloned.cells[1].outputs[2].transient ~= nil then
		cloned.cells[1].outputs[2].transient.extra_list[1] = "changed"
	end
	if cloned.cells[1].outputs[2].raw ~= nil then
		cloned.cells[1].outputs[2].raw.extra_disp.k = "mutated"
	end
	if cloned.cells[1].outputs[4].traceback ~= nil then
		cloned.cells[1].outputs[4].traceback[1] = "mutated-tb"
	end

	assert_eq(orig.metadata.nested.items[1], "a", "orig metadata nested array unaffected")
	assert_eq(#orig.metadata.empty_arr, 0, "orig metadata empty array unaffected")
	assert_eq(orig.raw and orig.raw.extra_root.scores[1], 1, "orig doc.raw array unaffected")
	assert_eq(orig.raw and #orig.raw.extra_root.flags, 0, "orig doc.raw empty array unaffected")
	assert_eq(#orig.cells[1].metadata.tags, 0, "orig cell.metadata.tags unaffected")
	assert_eq(orig.cells[1].metadata.labels[1], "train", "orig cell.metadata.labels unaffected")
	assert_eq(orig.cells[1].raw and orig.cells[1].raw.custom_cell.note, "orig", "orig cell.raw unaffected")
	assert_eq(orig.cells[1].raw and #orig.cells[1].raw.custom_cell.history, 0, "orig cell.raw empty array unaffected")
	assert_eq(
		orig.cells[1].outputs[2].data and orig.cells[1].outputs[2].data["application/json"].values[1],
		10,
		"orig output data nested array unaffected"
	)
	assert_eq(
		orig.cells[1].outputs[2].data and #orig.cells[1].outputs[2].data["application/json"].empty,
		0,
		"orig output data empty array unaffected"
	)
	assert_eq(orig.cells[1].outputs[2].metadata and orig.cells[1].outputs[2].metadata.width, 320, "orig output metadata unaffected")
	assert_eq(
		orig.cells[1].outputs[2].transient and orig.cells[1].outputs[2].transient.extra_list[1],
		"t1",
		"orig output transient unaffected"
	)
	assert_eq(orig.cells[1].outputs[2].raw and orig.cells[1].outputs[2].raw.extra_disp.k, "v", "orig output raw unaffected")
	assert_eq(orig.cells[1].outputs[4].traceback and orig.cells[1].outputs[4].traceback[1], "tb1", "orig traceback unaffected")

	local enc = Notebook.encode(orig, protected_codec)
	assert_eq(getmetatable(enc.cells), true, "encoded cells protected array")
	assert_eq(getmetatable(enc.cells[1].metadata.tags), true, "encoded cell tags protected empty array")
	assert_eq(#enc.cells[1].metadata.tags, 0, "encoded cell tags stays empty")
	assert_eq(getmetatable(enc.cells[1].outputs[4].traceback), true, "encoded traceback protected array")
	assert_eq(enc.cells[1].outputs[4].traceback[1], "tb1", "encoded traceback intact")

	local cloned_no_codec = Notebook.clone_doc(orig, nil)
	cloned_no_codec.cells[1].metadata.tags[1] = "no-codec-tag"
	assert_eq(#orig.cells[1].metadata.tags, 0, "clone_doc without codec still isolates nested tables")
end)

print(string.format("notebook_spec: %d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
