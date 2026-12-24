--!strict

local serde = require("@lune/serde")
local process = require("@lune/process")

local Executor = require("../lib/executor")
local Notebook = require("../lib/notebook")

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

type FakeTimer = {
	id: number,
	due: number,
	fn: () -> (),
	cancelled: boolean,
}

type FakeChild = {
	pid: number,
	argv: { string },
	env: { [string]: string }?,
	writes: { string },
	stdin_closed: boolean,
	killed: boolean,
	kill_signal: string?,
	fail_write: boolean,
	stdout_cb: ((string) -> ())?,
	stderr_cb: ((string) -> ())?,
	exit_cb: (({ status: number?, stderr: string? }) -> ())?,
	write: (self: FakeChild, data: string) -> (),
	close_stdin: (self: FakeChild) -> (),
	kill: (self: FakeChild, signal: ("terminate" | "interrupt" | "kill")?) -> (),
	emit_stdout: (self: FakeChild, line: string) -> (),
	emit_json: (self: FakeChild, obj: any) -> (),
	emit_exit: (self: FakeChild, status: number, stderr: string?) -> (),
}

type FakeRunCall = {
	argv: { string },
	opts: { [string]: any },
	cb: (res: any) -> (),
}

local function make_harness()
	local now_ms = 1000
	local timer_seq = 0
	local timers: { FakeTimer } = {}
	local children: { FakeChild } = {}
	local runs: { FakeRunCall } = {}
	local files: { [string]: string } = {}
	local removed_paths: { string } = {}
	local harness: { [string]: any } = {}

	local function make_child(argv: { string }, opts: { [string]: any }): FakeChild
		local child: FakeChild = {
			pid = 1000 + #children + 1,
			argv = argv,
			env = opts.env,
			writes = {},
			stdin_closed = false,
			killed = false,
			kill_signal = nil,
			fail_write = false,
			stdout_cb = opts.stdout,
			stderr_cb = opts.stderr,
			exit_cb = opts.exit,
			write = function(self: FakeChild, data: string)
				if self.fail_write or self.stdin_closed or self.killed then
					error("write on closed child")
				end
				table.insert(self.writes, data)
			end,
			close_stdin = function(self: FakeChild)
				self.stdin_closed = true
			end,
			kill = function(self: FakeChild, signal: ("terminate" | "interrupt" | "kill")?)
				self.killed = true
				self.kill_signal = signal or "terminate"
			end,
			emit_stdout = function(self: FakeChild, line: string)
				if self.stdout_cb then
					self.stdout_cb(line)
				end
			end,
			emit_json = function(self: FakeChild, obj: any)
				if self.stdout_cb then
					self.stdout_cb(serde.encode("json", obj))
				end
			end,
			emit_exit = function(self: FakeChild, status: number, stderr: string?)
				if self.exit_cb then
					self.exit_cb({ status = status, stderr = stderr or "" })
				end
			end,
		}
		table.insert(children, child)
		if harness.on_spawn then
			harness.on_spawn(child)
		end
		return child
	end

	local rt: Executor.Runtime = {
		spawn = function(argv, opts)
			return make_child(argv, opts) :: any
		end,
		run = function(argv, opts, cb)
			table.insert(runs, { argv = argv, opts = opts, cb = cb })
		end,
		fs = {
			read = function(path: string): string
				local v = files[path]
				if v == nil then
					error("ENOENT: " .. path)
				end
				return v
			end,
			write = function(path: string, text: string)
				files[path] = text
			end,
			mkdir = function(_path: string) end,
			exists = function(path: string): boolean
				return files[path] ~= nil
			end,
			remove = function(path: string)
				table.insert(removed_paths, path)
				files[path] = nil
			end,
		},
		json = {
			encode = function(value: any, pretty: boolean?): string
				return serde.encode("json", value, pretty == true)
			end,
			decode = function(text: string): any
				return serde.decode("json", text)
			end,
			array = function(t: { any }?): any
				return t or {}
			end,
			null = nil,
		},
		timer = function(ms: number, fn: () -> ()): Executor.TimerHandle
			timer_seq += 1
			local rec: FakeTimer = {
				id = timer_seq,
				due = now_ms + math.max(0, ms),
				fn = fn,
				cancelled = false,
			}
			table.insert(timers, rec)
			return {
				cancel = function(_self)
					rec.cancelled = true
				end,
			}
		end,
		now = function(): number
			return now_ms
		end,
		log_warn = function() end,
	}

	local function advance(ms: number)
		now_ms += ms
		while true do
			local next_idx: number? = nil
			local next_due = math.huge
			for i, t in ipairs(timers) do
				if not t.cancelled and t.due <= now_ms and t.due < next_due then
					next_due = t.due
					next_idx = i
				end
			end
			if next_idx == nil then
				break
			end
			local t = table.remove(timers, next_idx) :: FakeTimer
			if not t.cancelled then
				t.fn()
			end
		end
	end

	harness.exec = Executor.new(rt)
	harness.children = children
	harness.runs = runs
	harness.files = files
	harness.removed_paths = removed_paths
	harness.timers = timers
	harness.advance = advance
	harness.decode_write = function(raw: string): { [string]: any }
		return serde.decode("json", (string.gsub(raw, "%s+$", "")))
	end
	return harness :: {
		exec: Executor.ExecutorInstance,
		children: { FakeChild },
		runs: { FakeRunCall },
		files: { [string]: string },
		removed_paths: { string },
		timers: { FakeTimer },
		on_spawn: ((FakeChild) -> ())?,
		advance: (ms: number) -> (),
		decode_write: (raw: string) -> { [string]: any },
	}
end

test("bridge handshake, streaming outputs, clear_output(wait), update_display, non-JSON resilience, and job_done", function()
	local h = make_harness()
	local events: { Executor.ExecEvent } = {}
	local sub = h.exec:attach(1, "gpu-main", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/data",
		on_event = function(ev)
			table.insert(events, ev)
		end,
	})

	assert_eq(#h.children, 1, "spawned one bridge child")
	local child = h.children[1]
	assert_eq(child.argv[1], "/venv/python", "python binary")
	assert_eq(child.argv[2], "-u", "unbuffered flag")
	assert_eq(child.argv[3], "/plugin/scripts/colab_bridge.py", "bridge script")
	assert_eq(child.argv[4], "--session", "session flag")
	assert_eq(child.argv[5], "gpu-main", "session name")
	assert_eq((child.env :: any).PYTHONUTF8, "1", "utf8 env passed")

	local snap0 = h.exec:snapshot(sub)
	assert_true(snap0 ~= nil and snap0.state == "connecting", "initial connecting state")

	local job_id = h.exec:submit_run(sub, { cell_id = "c1", code = "print('hi')" })
	assert_eq(#child.writes, 0, "does not write execute before ready")

	child:emit_stdout("not json stray banner line")
	child:emit_json({
		ev = "ready",
		protocol = 1,
		session = "gpu-main",
		accelerator = "T4",
		variant = "GPU",
		machine_shape = "STANDARD",
	})

	local snap1 = h.exec:snapshot(sub)
	assert_true(snap1 ~= nil and snap1.state == "busy", "dequeues queued job on ready")
	assert_eq((snap1 :: any).hardware, "T4", "hardware captured from ready")
	assert_eq(#child.writes, 1, "execute written to stdin")
	local sent = h.decode_write(child.writes[1])
	assert_eq(sent.op, "execute", "op execute")
	assert_eq(sent.job_id, job_id, "job_id matches")
	assert_eq(sent.code, "print('hi')", "code matches")

	child:emit_json({
		ev = "output",
		job_id = job_id,
		output = { output_type = "stream", name = "stdout", text = "step 1\n" },
	})
	child:emit_json({ ev = "clear_output", job_id = job_id, wait = true })
	child:emit_json({
		ev = "output",
		job_id = job_id,
		output = {
			output_type = "display_data",
			data = { ["text/plain"] = "bar 50%" },
			transient = { display_id = "disp-1" },
		},
	})
	child:emit_json({
		ev = "update_display",
		job_id = job_id,
		data = { ["text/plain"] = "bar 100%" },
		transient = { display_id = "disp-1" },
	})
	child:emit_json({
		ev = "job_done",
		job_id = job_id,
		status = "ok",
		execution_count = 7,
		error = nil,
	})

	local doc = Notebook.new_empty()
	local c1 = doc.cells[1]
	c1.id = "c1"
	local pending_clear = false
	local saw_done = false
	for _, ev in ipairs(events) do
		if ev.ev == "clear_output" then
			assert_eq(ev.wait, true, "clear_output wait propagated")
			pending_clear = true
		elseif ev.ev == "output" then
			Notebook.append_output(doc, ev.cell_id, ev.output, pending_clear)
			pending_clear = false
		elseif ev.ev == "update_display" then
			assert_eq(ev.display_id, "disp-1", "display_id extracted from transient")
			Notebook.update_display(doc, ev.cell_id, ev.display_id, ev.data, ev.metadata)
		elseif ev.ev == "job_done" then
			saw_done = true
			assert_eq(ev.status, "ok", "job_done status")
			assert_eq(ev.execution_count, 7, "execution_count")
		end
	end
	assert_true(saw_done, "received job_done")
	assert_eq(#c1.outputs, 1, "clear_output(wait) cleared prior stream before display_data")
	assert_eq((c1.outputs[1].data :: any)["text/plain"], "bar 100%", "update_display updated display_data in place")
end)

test("multi-pane ref-counting shares one bridge and FIFO queue, isolates outputs, guards interrupt, shuts down cleanly", function()
	local h = make_harness()
	local ev1: { Executor.ExecEvent } = {}
	local ev2: { Executor.ExecEvent } = {}

	local sub1 = h.exec:attach(10, "shared-s", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/data",
		on_event = function(ev)
			table.insert(ev1, ev)
		end,
	})
	local sub2 = h.exec:attach(20, "shared-s", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/data",
		on_event = function(ev)
			table.insert(ev2, ev)
		end,
	})

	assert_eq(#h.children, 1, "only one bridge process for two panes on same session")
	local child = h.children[1]
	child:emit_json({ ev = "ready", protocol = 1, session = "shared-s", accelerator = "L4" })

	local snap = h.exec:snapshot(sub1)
	assert_eq((snap :: any).peers, 2, "two attached peers")

	local j1 = h.exec:submit_run(sub1, { cell_id = "p1-c1", code = "a = 1" })
	local j2 = h.exec:submit_run(sub2, { cell_id = "p2-c1", code = "b = 2" })
	local j3 = h.exec:submit_run(sub2, { cell_id = "p2-c2", code = "c = 3" })
	assert_eq(#child.writes, 1, "only first job sent while busy (FIFO)")

	h.exec:interrupt(sub2, false)
	assert_eq(#child.writes, 1, "non-owner interrupt blocked without force")
	local last_ev2 = ev2[#ev2]
	assert_eq(last_ev2.ev, "op_done", "op_done returned to non-owner")
	assert_eq(last_ev2.ok, false, "non-owner interrupt refused")
	assert_eq(last_ev2.code, "other_pane_busy", "other_pane_busy code")

	h.exec:interrupt(sub2, true)
	assert_eq(#child.writes, 2, "forced interrupt sent to bridge")
	assert_eq(h.decode_write(child.writes[2]).op, "interrupt", "interrupt op sent")

	assert_true(h.exec:cancel_cell(sub2, "p2-c2"), "cancel queued cell returns true")

	child:emit_json({
		ev = "output",
		job_id = j1,
		output = { output_type = "stream", name = "stdout", text = "pane1-only" },
	})
	local p1_outputs = 0
	local p2_outputs = 0
	for _, ev in ipairs(ev1) do
		if ev.ev == "output" then
			p1_outputs += 1
		end
	end
	for _, ev in ipairs(ev2) do
		if ev.ev == "output" then
			p2_outputs += 1
		end
	end
	assert_eq(p1_outputs, 1, "pane 1 received its output")
	assert_eq(p2_outputs, 0, "pane 2 did not receive pane 1 output")

	child:emit_json({ ev = "job_done", job_id = j1, status = "ok", execution_count = 1 })
	assert_eq(#child.writes, 3, "second queued job automatically dequeued")
	assert_eq(h.decode_write(child.writes[3]).job_id, j2, "j2 dequeued after j1")

	child:emit_json({ ev = "job_done", job_id = j2, status = "ok", execution_count = 2 })
	assert_eq(#child.writes, 3, "canceled j3 never executed")
	assert_true(j3 ~= j2, "distinct job ids")

	h.exec:detach(sub1)
	assert_eq(child.stdin_closed, false, "bridge stays alive while peer 2 attached")
	assert_eq((h.exec:snapshot(sub2) :: any).peers, 1, "peer count decremented to 1")

	h.exec:detach(sub2)
	assert_eq(child.stdin_closed, true, "stdin closed when last peer detaches")
	assert_eq(h.decode_write(child.writes[#child.writes]).op, "shutdown", "shutdown sent on last detach")
	assert_eq(child.killed, false, "not killed before grace timer")
	h.advance(500)
	assert_eq(child.killed, true, "killed after 500ms shutdown grace timer")
end)

test("exit code 2 degrades to cli_fallback and executes via colab exec with temp cleanup and error-on-exit-0 detection", function()
	local h = make_harness()
	local events: { Executor.ExecEvent } = {}
	local sub = h.exec:attach(5, "fb-sess", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function(ev)
			table.insert(events, ev)
		end,
	})

	local child = h.children[1]
	child:emit_exit(2, "ImportError: colab_cli changed")

	local snap = h.exec:snapshot(sub)
	assert_eq((snap :: any).mode, "cli_fallback", "degraded to cli_fallback on exit 2")
	assert_eq((snap :: any).state, "idle", "ready in cli_fallback")
	local saw_mode = false
	for _, ev in ipairs(events) do
		if ev.ev == "mode_changed" and ev.mode == "cli_fallback" then
			saw_mode = true
		end
	end
	assert_true(saw_mode, "emitted mode_changed event")

	h.exec:interrupt(sub)
	local last = events[#events]
	assert_eq(last.ev, "op_done", "interrupt in fallback emits op_done")
	assert_eq(last.ok, false, "interrupt in fallback is ok=false")

	local job_id = h.exec:submit_run(sub, { cell_id = "c-err", code = "1/0" })
	assert_eq(#h.runs, 1, "invoked colab exec via run")
	local call = h.runs[1]
	assert_eq(call.argv[1], "/bin/colab", "colab bin")
	assert_eq(call.argv[2], "exec", "exec subcommand")
	assert_eq(call.argv[4], "fb-sess", "session name")
	local input_path = call.argv[6]
	assert_true(h.files[input_path] ~= nil, "staged input notebook written")
	local output_path = string.gsub(input_path, "%.ipynb$", "_output.ipynb")

	h.files[output_path] = serde.encode("json", {
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = {
			{
				cell_type = "code",
				source = "1/0",
				metadata = {},
				outputs = {
					{
						output_type = "error",
						ename = "ZeroDivisionError",
						evalue = "division by zero",
						traceback = { "ZeroDivisionError: division by zero" },
					},
				},
			},
		},
	})

	call.cb({ status = 0, stdout = "", stderr = "" })

	assert_true(h.files[input_path] == nil, "staged input file removed")
	assert_true(h.files[output_path] == nil, "output notebook file removed")

	local saw_err_out = false
	local saw_err_done = false
	for _, ev in ipairs(events) do
		if ev.ev == "output" and ev.job_id == job_id and ev.output.output_type == "error" then
			saw_err_out = true
		elseif ev.ev == "job_done" and ev.job_id == job_id then
			saw_err_done = true
			assert_eq(ev.status, "error", "exit 0 with error output marks job_done as error")
			assert_eq(ev.error, "ZeroDivisionError: division by zero", "error summary propagated")
		end
	end
	assert_true(saw_err_out, "emitted normalized error output")
	assert_true(saw_err_done, "emitted error job_done")

	h.exec:restart(sub)
	assert_eq(#h.runs, 2, "restart invoked colab restart-kernel")
	assert_eq(h.runs[2].argv[2], "restart-kernel", "restart-kernel subcommand")
	h.runs[2].cb({ status = 0, stdout = "Restarted", stderr = "" })
	assert_eq(events[#events - 1].ev, "op_done", "restart op_done emitted")
	assert_eq(events[#events - 1].ok, true, "restart succeeded")
end)

test("handshake timeout degrades to cli_fallback and runs queued job", function()
	local h = make_harness()
	local events: { Executor.ExecEvent } = {}
	local sub = h.exec:attach(7, "slow-sess", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		handshake_ms = 8000,
		on_event = function(ev)
			table.insert(events, ev)
		end,
	})

	h.exec:submit_run(sub, { cell_id = "c1", code = "print(1)" })
	assert_eq(#h.runs, 0, "waits for handshake before fallback")
	h.advance(8000)

	assert_eq(h.children[1].killed, true, "timed-out bridge killed")
	assert_eq((h.exec:snapshot(sub) :: any).mode, "cli_fallback", "switched to cli_fallback")
	assert_eq(#h.runs, 1, "queued job immediately executed via cli_fallback")
end)

test("two unexpected crashes within 30s degrade to cli_fallback", function()
	local h = make_harness()
	local sub = h.exec:attach(8, "flaky-sess", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function() end,
	})

	assert_eq(#h.children, 1, "initial bridge")
	h.children[1]:emit_exit(1, "boom 1")
	assert_eq(#h.children, 2, "respawned after first crash")
	assert_eq((h.exec:snapshot(sub) :: any).mode, "bridge", "still in bridge mode after 1st crash")

	h.advance(5000)
	h.children[2]:emit_exit(1, "boom 2")
	assert_eq((h.exec:snapshot(sub) :: any).mode, "cli_fallback", "degraded to cli_fallback on 2nd crash within 30s")
end)

test("exit codes 3 (missing session) and 4 (auth failed) move to error without fallback", function()
	local h3 = make_harness()
	local ev3: { Executor.ExecEvent } = {}
	local sub3 = h3.exec:attach(1, "gone", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function(ev)
			table.insert(ev3, ev)
		end,
	})
	h3.children[1]:emit_exit(3, "not found")
	local snap3 = h3.exec:snapshot(sub3)
	assert_eq((snap3 :: any).state, "error", "exit 3 moves to error state")
	assert_eq((snap3 :: any).mode, "bridge", "exit 3 does not silently fall back")
	local saw_missing = false
	for _, ev in ipairs(ev3) do
		if ev.ev == "error" and ev.code == "session_missing" then
			saw_missing = true
		end
	end
	assert_true(saw_missing, "emitted session_missing error")

	local h4 = make_harness()
	local ev4: { Executor.ExecEvent } = {}
	local sub4 = h4.exec:attach(2, "unauth", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function(ev)
			table.insert(ev4, ev)
		end,
	})
	h4.children[1]:emit_exit(4, "401 unauthorized")
	local snap4 = h4.exec:snapshot(sub4)
	assert_eq((snap4 :: any).state, "error", "exit 4 moves to error state")
	assert_eq((snap4 :: any).mode, "bridge", "exit 4 does not silently fall back")
	local saw_auth = false
	for _, ev in ipairs(ev4) do
		if ev.ev == "error" and ev.code == "auth_failed" then
			saw_auth = true
		end
	end
	assert_true(saw_auth, "emitted auth_failed error")
end)

test("cli_fallback reads output notebook even when process exits non-zero and shutdown_all kills children", function()
	local h = make_harness()
	local events: { Executor.ExecEvent } = {}
	local sub = h.exec:attach(11, "nz-sess", {
		colab_bin = "/bin/colab",
		python_bin = nil,
		bridge_script = nil,
		data_dir = "/tmp/nbdata",
		on_event = function(ev)
			table.insert(events, ev)
		end,
	})

	assert_eq((h.exec:snapshot(sub) :: any).mode, "cli_fallback", "starts in cli_fallback when python_bin absent")
	local job_id = h.exec:submit_run(sub, { cell_id = "c-nz", code = "print('before fail')" })
	local call = h.runs[1]
	local input_path = call.argv[6]
	local output_path = string.gsub(input_path, "%.ipynb$", "_output.ipynb")

	h.files[output_path] = serde.encode("json", {
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = {
			{
				cell_type = "code",
				source = "print('before fail')",
				metadata = {},
				outputs = {
					{ output_type = "stream", name = "stdout", text = "before fail\n" },
				},
			},
		},
	})

	call.cb({ status = 1, stdout = "", stderr = "Connection reset by peer" })

	assert_true(h.files[input_path] == nil, "input temp removed on non-zero exit")
	assert_true(h.files[output_path] == nil, "output temp removed on non-zero exit")
	local saw_stream = false
	local saw_err_done = false
	for _, ev in ipairs(events) do
		if ev.ev == "output" and ev.job_id == job_id and ev.output.text == "before fail\n" then
			saw_stream = true
		elseif ev.ev == "job_done" and ev.job_id == job_id and ev.status == "error" then
			saw_err_done = true
		end
	end
	assert_true(saw_stream, "read output notebook even when status ~= 0")
	assert_true(saw_err_done, "reported error status when process failed")

	local h2 = make_harness()
	h2.exec:attach(12, "live-sess", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function() end,
	})
	h2.exec:shutdown_all()
	assert_eq(h2.children[1].killed, true, "shutdown_all kills active bridge child")
end)

test("retry_bridge during active bridge job fails in-flight job and drains queued jobs on new bridge", function()
	local h = make_harness()
	local events: { Executor.ExecEvent } = {}
	local sub = h.exec:attach(1, "s1", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function(ev)
			table.insert(events, ev)
		end,
	})
	h.children[1]:emit_json({ ev = "ready", protocol = 1, session = "s1", accelerator = "NONE" })
	local j1 = h.exec:submit_run(sub, { cell_id = "c1", code = "1+1" })
	local j2 = h.exec:submit_run(sub, { cell_id = "c2", code = "2+2" })

	h.exec:retry_bridge(sub)
	h.children[2]:emit_json({ ev = "ready", protocol = 1, session = "s1", accelerator = "NONE" })

	local snap = h.exec:snapshot(sub)
	assert_eq((snap :: any).state, "busy", "new bridge busy with queued job")
	assert_eq((snap :: any).active_job_id, j2, "j2 dispatched on bridge 2")
	assert_eq((snap :: any).queue_len, 0, "queue drained")
	assert_eq(#h.children[2].writes, 1, "bridge 2 received execute for j2")

	local j1_done, j2_started = false, false
	for _, ev in ipairs(events) do
		if ev.ev == "job_done" and ev.job_id == j1 and ev.status == "error" then
			j1_done = true
		elseif ev.ev == "job_started" and ev.job_id == j2 then
			j2_started = true
		end
	end
	assert_true(j1_done, "j1 failed with job_done error")
	assert_true(j2_started, "j2 started on bridge 2")
end)

test("retry_bridge during active cli_fallback invalidates stale cli callback and clears fallback_reason", function()
	local h = make_harness()
	local events: { Executor.ExecEvent } = {}
	local sub = h.exec:attach(1, "s1", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function(ev)
			table.insert(events, ev)
		end,
	})
	h.children[1]:emit_exit(2, "incompatible")
	h.exec:submit_run(sub, { cell_id = "c1", code = "1+1", timeout_sec = 45 })
	assert_eq(#h.runs, 1, "one cli_fallback run started")
	assert_eq(h.runs[1].opts.timeout_ms, 45000, "timeout_sec forwarded as timeout_ms")

	h.exec:retry_bridge(sub)
	local snap_mid = h.exec:snapshot(sub)
	assert_eq((snap_mid :: any).mode, "bridge", "switched back to bridge")
	assert_eq((snap_mid :: any).state, "connecting", "connecting new bridge")
	assert_eq((snap_mid :: any).active_job_id, nil, "active job cleared on retry")
	assert_eq((snap_mid :: any).fallback_reason, nil, "fallback_reason cleared in bridge mode")

	h.children[2]:emit_json({ ev = "ready", protocol = 1, session = "s1", accelerator = "NONE" })
	h.runs[1].cb({ ok = false, status = 1, stderr = "401 Unauthorized", stdout = "" })

	local snap_after = h.exec:snapshot(sub)
	assert_eq((snap_after :: any).mode, "bridge", "stale cli callback did not change mode")
	assert_eq((snap_after :: any).state, "idle", "stale cli callback did not clobber idle state")
end)

test("cli_fallback removes stale output notebook before running colab exec", function()
	local h = make_harness()
	h.files["/tmp/nbdata/run/1-1_output.ipynb"] = serde.encode("json", {
		nbformat = 4,
		nbformat_minor = 5,
		metadata = {},
		cells = {
			{
				id = "cell-1",
				cell_type = "code",
				source = "old",
				metadata = {},
				execution_count = 1,
				outputs = {
					{ output_type = "error", ename = "StaleErr", evalue = "stale", traceback = {} },
				},
			},
		},
	})
	local events: { Executor.ExecEvent } = {}
	local sub = h.exec:attach(1, "s1", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function(ev)
			table.insert(events, ev)
		end,
	})
	h.children[1]:emit_exit(2, "incompatible")
	h.exec:submit_run(sub, { cell_id = "c1", code = "print('new')" })
	assert_eq(h.files["/tmp/nbdata/run/1-1_output.ipynb"], nil, "stale output deleted before exec")

	h.runs[1].cb({ ok = false, status = 1, stderr = "401 Unauthorized", stdout = "" })
	local snap = h.exec:snapshot(sub)
	assert_eq((snap :: any).state, "error", "auth failure transitions to error")
	local saw_auth = false
	for _, ev in ipairs(events) do
		if ev.ev == "error" and ev.code == "auth_failed" then
			saw_auth = true
		end
	end
	assert_true(saw_auth, "emitted auth_failed error instead of reading stale output")
end)

test("cli_fallback coalesces duplicate restart calls and holds exec until restart completes", function()
	local h = make_harness()
	local events: { Executor.ExecEvent } = {}
	local sub = h.exec:attach(1, "s1", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function(ev)
			table.insert(events, ev)
		end,
	})
	h.children[1]:emit_exit(2, "incompatible")

	h.exec:restart(sub)
	h.exec:restart(sub)
	h.exec:submit_run(sub, { cell_id = "c1", code = "x = 1" })

	assert_eq(#h.runs, 1, "only one restart-kernel spawned")
	assert_eq(h.runs[1].argv[2], "restart-kernel", "first run is restart-kernel")
	assert_eq((h.exec:snapshot(sub) :: any).state, "restarting", "state stays restarting")

	h.runs[1].cb({ ok = true, status = 0, stdout = "", stderr = "" })
	assert_eq(#h.runs, 2, "queued exec starts after restart finishes")
	assert_eq(h.runs[2].argv[2], "exec", "second run is colab exec")
	assert_eq((h.exec:snapshot(sub) :: any).state, "busy", "state is busy for exec")
end)

test("degrade_to_fallback fails pending bridge ops with op_done", function()
	local h = make_harness()
	local events: { Executor.ExecEvent } = {}
	local sub = h.exec:attach(1, "s1", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function(ev)
			table.insert(events, ev)
		end,
	})
	h.children[1]:emit_json({ ev = "ready", protocol = 1, session = "s1", accelerator = "NONE" })
	h.exec:interrupt(sub, false)
	h.children[1].fail_write = true
	h.exec:submit_run(sub, { cell_id = "c1", code = "1" })

	local saw_op_done = false
	for _, ev in ipairs(events) do
		if ev.ev == "op_done" and ev.op == "interrupt" and ev.ok == false then
			saw_op_done = true
		end
	end
	assert_eq((h.exec:snapshot(sub) :: any).mode, "cli_fallback", "degraded to cli_fallback")
	assert_true(saw_op_done, "pending interrupt op received op_done failure")
end)

test("synchronous exit inside spawn does not overwrite restarted bridge child", function()
	local h = make_harness()
	local fired = false
	h.on_spawn = function(child)
		if not fired then
			fired = true
			child:emit_exit(1, "early crash")
		end
	end
	local sub = h.exec:attach(1, "s1", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function() end,
	})

	assert_eq(#h.children, 2, "respawned live bridge child")
	assert_eq(#h.timers, 1, "only live bridge armed handshake timer")
	h.children[2]:emit_json({ ev = "ready", protocol = 1, session = "s1", accelerator = "NONE" })
	assert_eq((h.exec:snapshot(sub) :: any).state, "idle", "live bridge reached idle state")
end)

test("recoverable error detail does not overwrite exit 3 or exit 4 fatal detail", function()
	local h = make_harness()
	local events: { Executor.ExecEvent } = {}
	h.exec:attach(1, "s1", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function(ev)
			table.insert(events, ev)
		end,
	})
	h.children[1]:emit_json({ ev = "ready", protocol = 1, session = "s1", accelerator = "NONE" })
	h.children[1]:emit_json({ ev = "error", code = "bad_request", detail = "Invalid JSON: foo", recoverable = true })
	h.children[1]:emit_exit(3, "")

	local last_err: Executor.ExecEvent? = nil
	for _, ev in ipairs(events) do
		if ev.ev == "error" then
			last_err = ev
		end
	end
	assert_true(last_err ~= nil, "emitted session_missing error")
	assert_eq((last_err :: any).code, "session_missing", "session_missing code")
	assert_true(
		string.find((last_err :: any).detail, "s1", 1, true) ~= nil,
		"exit 3 uses session_missing message instead of stale recoverable detail"
	)
end)

test("fatal error event stops bridge immediately, aborts queue, and ignores trailing idle status", function()
	local h = make_harness()
	local events: { Executor.ExecEvent } = {}
	local sub = h.exec:attach(1, "s1", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function(ev)
			table.insert(events, ev)
		end,
	})
	h.children[1]:emit_json({ ev = "ready", protocol = 1, session = "s1", accelerator = "NONE" })
	local j1 = h.exec:submit_run(sub, { cell_id = "c1", code = "1" })
	local j2 = h.exec:submit_run(sub, { cell_id = "c2", code = "2" })

	h.children[1]:emit_json({ ev = "error", code = "auth_failed", detail = "401 Unauthorized", recoverable = false })
	h.children[1]:emit_json({ ev = "job_done", job_id = j1, status = "error", execution_count = nil, error = "late" })
	h.children[1]:emit_json({ ev = "status", state = "idle" })

	local snap = h.exec:snapshot(sub)
	assert_eq((snap :: any).state, "error", "state remains error despite trailing status:idle")
	assert_eq(h.children[1].killed, true, "bridge child killed")
	assert_eq(h.children[1].stdin_closed, true, "bridge stdin closed")
	assert_eq((snap :: any).active_job_id, nil, "j2 never dispatched")
	assert_eq(#h.children[1].writes, 1, "no second execute written")

	local saw_j1, saw_j2 = false, false
	for _, ev in ipairs(events) do
		if ev.ev == "job_done" and ev.job_id == j1 then
			saw_j1 = true
		elseif ev.ev == "job_done" and ev.job_id == j2 then
			saw_j2 = true
		end
	end
	assert_true(saw_j1 and saw_j2, "both active and queued jobs completed with job_done")
end)

test("bridge restart keeps restarting state across duplicate restarts and in-flight job idle events", function()
	local h = make_harness()
	local sub = h.exec:attach(1, "s1", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function() end,
	})
	h.children[1]:emit_json({ ev = "ready", protocol = 1, session = "s1", accelerator = "NONE" })
	local j1 = h.exec:submit_run(sub, { cell_id = "c1", code = "1+1" })
	h.exec:restart(sub)
	h.exec:restart(sub)

	local req1 = h.decode_write(h.children[1].writes[2]).req_id
	local req2 = h.decode_write(h.children[1].writes[3]).req_id

	h.children[1]:emit_json({ ev = "job_done", job_id = j1, status = "ok", execution_count = 1 })
	h.children[1]:emit_json({ ev = "status", state = "idle" })
	assert_eq((h.exec:snapshot(sub) :: any).state, "restarting", "stays restarting after job_done and status:idle")

	h.children[1]:emit_json({ ev = "op_done", req_id = req1, ok = true })
	assert_eq((h.exec:snapshot(sub) :: any).state, "restarting", "stays restarting while req2 is still pending")

	h.children[1]:emit_json({ ev = "op_done", req_id = req2, ok = true })
	assert_eq((h.exec:snapshot(sub) :: any).state, "idle", "returns to idle after final restart op_done")
end)

test("interrupt proceeds when owning pane detached and detach_session broadcasts peers=0", function()
	local h = make_harness()
	local ev1: { Executor.ExecEvent } = {}
	local ev2: { Executor.ExecEvent } = {}
	local sub1 = h.exec:attach(1, "s1", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function(ev)
			table.insert(ev1, ev)
		end,
	})
	local sub2 = h.exec:attach(2, "s1", {
		colab_bin = "/bin/colab",
		python_bin = "/venv/python",
		bridge_script = "/plugin/scripts/colab_bridge.py",
		data_dir = "/tmp/nbdata",
		on_event = function(ev)
			table.insert(ev2, ev)
		end,
	})
	h.children[1]:emit_json({ ev = "ready", protocol = 1, session = "s1", accelerator = "NONE" })
	h.exec:submit_run(sub1, { cell_id = "c1", code = "sleep(10)" })
	h.exec:detach(sub1)

	h.exec:interrupt(sub2, false)
	assert_eq(#h.children[1].writes, 2, "interrupt sent when owning pane already detached")
	for _, ev in ipairs(ev2) do
		assert_true(ev.code ~= "other_pane_busy", "must not report other_pane_busy after owner detached")
	end

	h.exec:detach_session("s1")
	local last_status: Executor.ExecEvent? = nil
	for _, ev in ipairs(ev2) do
		if ev.ev == "status" then
			last_status = ev
		end
	end
	assert_true(last_status ~= nil, "received status on detach_session")
	assert_eq((last_status :: any).peers, 0, "detach_session broadcasts peers=0")
	assert_eq(sub2.active, false, "subscription deactivated")
end)

print(string.format("executor_spec: %d passed, %d failed", passed, failed))
if failed > 0 then
	process.exit(1)
end
