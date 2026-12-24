--!strict

local Notebook = require("./notebook")
local ColabCli = require("./colab_cli")

export type KernelState = "disconnected" | "connecting" | "idle" | "busy" | "restarting" | "error"
export type ExecMode = "bridge" | "cli_fallback"

export type TimerHandle = {
	cancel: (self: TimerHandle) -> (),
}

export type ChildHandle = {
	pid: number?,
	write: (self: ChildHandle, data: string) -> (),
	close_stdin: (self: ChildHandle) -> (),
	kill: (self: ChildHandle, signal: ("terminate" | "interrupt" | "kill")?) -> (),
}

export type Runtime = {
	spawn: (argv: { string }, opts: { [string]: any }) -> ChildHandle,
	run: (argv: { string }, opts: { [string]: any }, cb: (res: ColabCli.ProcResult) -> ()) -> (),
	fs: {
		read: (path: string) -> string,
		write: (path: string, text: string) -> (),
		mkdir: (path: string) -> (),
		exists: (path: string) -> boolean,
		remove: (path: string) -> (),
	},
	json: {
		encode: (value: any, pretty: boolean?) -> string,
		decode: (text: string) -> any,
		array: (t: { any }?) -> any,
		null: any,
		is_null: ((v: any) -> boolean)?,
	},
	timer: (ms: number, fn: () -> ()) -> TimerHandle,
	now: () -> number,
	log_warn: ((...any) -> ())?,
}

export type ExecEvent = {
	ev: string,
	session: string,
	[string]: any,
}

export type AttachOpts = {
	colab_bin: string?,
	python_bin: string?,
	bridge_script: string?,
	data_dir: string,
	on_event: (ev: ExecEvent) -> (),
	handshake_ms: number?,
	shutdown_kill_ms: number?,
	crash_window_ms: number?,
}

export type RunRequest = {
	cell_id: string,
	code: string,
	timeout_sec: number?,
}

export type Snapshot = {
	session: string,
	state: KernelState,
	mode: ExecMode,
	peers: number,
	queue_len: number,
	active_pane: number?,
	active_cell_id: string?,
	active_job_id: string?,
	hardware: string?,
	variant: string?,
	machine_shape: string?,
	detail: string?,
	fallback_reason: string?,
}

export type Subscription = {
	id: number,
	pane: number,
	session: string,
	active: boolean,
}

type SubscriberRec = {
	sub: Subscription,
	on_event: (ev: ExecEvent) -> (),
}

type Job = {
	job_id: string,
	cell_id: string,
	code: string,
	timeout_sec: number?,
	owner_pane: number,
	owner_sub_id: number,
}

type PendingOp = {
	op: string,
	req_id: string,
	owner_sub_id: number?,
}

type SessionHandle = {
	session: string,
	colab_bin: string?,
	python_bin: string?,
	bridge_script: string?,
	data_dir: string,
	handshake_ms: number,
	shutdown_kill_ms: number,
	crash_window_ms: number,
	state: KernelState,
	mode: ExecMode,
	epoch: number,
	ready: boolean,
	shutting_down: boolean,
	child: ChildHandle?,
	handshake_timer: TimerHandle?,
	kill_timer: TimerHandle?,
	subscribers: { [number]: SubscriberRec },
	subscriber_order: { number },
	queue: { Job },
	active_job: Job?,
	pending_ops: { [string]: PendingOp },
	cli_restarting: boolean,
	deferred_restart_subs: { number },
	crash_times: { number },
	hardware: string?,
	variant: string?,
	machine_shape: string?,
	detail: string?,
	fatal_code: string?,
	fatal_detail: string?,
	fallback_reason: string?,
}

type Config = {
	colab_bin: string?,
	python_bin: string?,
	bridge_script: string?,
}

local DEFAULT_HANDSHAKE_MS = 20000
local DEFAULT_SHUTDOWN_KILL_MS = 500
local DEFAULT_CRASH_WINDOW_MS = 30000

local Executor = {}
Executor.__index = Executor

export type ExecutorInstance = typeof(setmetatable(
	{} :: {
		_rt: Runtime,
		_codec: Notebook.JsonCodec,
		_sessions: { [string]: SessionHandle },
		_sub_seq: number,
		_job_seq: number,
		_req_seq: number,
		_run_seq: number,
		_config: Config,
	},
	Executor
))

local function default_runtime(): Runtime
	local g = tern :: any
	return {
		spawn = function(argv, opts)
			return g.process.spawn(argv, opts)
		end,
		run = function(argv, opts, cb)
			g.process.run(argv, opts, cb)
		end,
		fs = g.fs,
		json = {
			encode = g.json.encode,
			decode = g.json.decode,
			array = function(t: { any }?): any
				return g.json.array(t or {})
			end,
			null = g.json.null,
			is_null = function(v: any): boolean
				return v == g.json.null
			end,
		},
		timer = function(ms, fn)
			return g.timer(ms, fn)
		end,
		now = function()
			return g.now()
		end,
		log_warn = function(...: any)
			if g.log and g.log.warn then
				g.log.warn(...)
			end
		end,
	}
end

local function cancel_timer(t: TimerHandle?)
	if t ~= nil then
		pcall(function()
			t:cancel()
		end)
	end
end

local function subscriber_count(h: SessionHandle): number
	return #h.subscriber_order
end

local function emit_to_sub(h: SessionHandle, sub_id: number?, ev: ExecEvent)
	if sub_id == nil then
		return
	end
	local rec = h.subscribers[sub_id]
	if rec ~= nil and rec.sub.active then
		rec.on_event(ev)
	end
end

local function broadcast(h: SessionHandle, ev: ExecEvent)
	local ids: { number } = {}
	for i = 1, #h.subscriber_order do
		ids[i] = h.subscriber_order[i]
	end
	for _, sub_id in ipairs(ids) do
		local rec = h.subscribers[sub_id]
		if rec ~= nil and rec.sub.active then
			rec.on_event(ev)
		end
	end
end

local function make_snapshot(h: SessionHandle): Snapshot
	return {
		session = h.session,
		state = h.state,
		mode = h.mode,
		peers = subscriber_count(h),
		queue_len = #h.queue,
		active_pane = if h.active_job ~= nil then h.active_job.owner_pane else nil,
		active_cell_id = if h.active_job ~= nil then h.active_job.cell_id else nil,
		active_job_id = if h.active_job ~= nil then h.active_job.job_id else nil,
		hardware = h.hardware,
		variant = h.variant,
		machine_shape = h.machine_shape,
		detail = h.detail,
		fallback_reason = if h.mode == "bridge" then nil else h.fallback_reason,
	}
end

local function broadcast_status(h: SessionHandle)
	local snap = make_snapshot(h)
	broadcast(h, {
		ev = "status",
		session = snap.session,
		state = snap.state,
		mode = snap.mode,
		peers = snap.peers,
		queue_len = snap.queue_len,
		active_pane = snap.active_pane,
		active_cell_id = snap.active_cell_id,
		active_job_id = snap.active_job_id,
		hardware = snap.hardware,
		variant = snap.variant,
		machine_shape = snap.machine_shape,
		detail = snap.detail,
		fallback_reason = snap.fallback_reason,
	})
end

local function stop_child(self: ExecutorInstance, h: SessionHandle, send_shutdown: boolean)
	h.epoch += 1
	cancel_timer(h.handshake_timer)
	h.handshake_timer = nil
	cancel_timer(h.kill_timer)
	h.kill_timer = nil

	local child = h.child
	if child == nil then
		return
	end
	h.child = nil
	h.ready = false

	if send_shutdown then
		pcall(function()
			child:write(self._rt.json.encode({ op = "shutdown" }) .. "\n")
		end)
		pcall(function()
			child:close_stdin()
		end)
		local kill_ms = h.shutdown_kill_ms
		local kill_timer: TimerHandle? = nil
		kill_timer = self._rt.timer(kill_ms, function()
			if h.kill_timer == kill_timer then
				h.kill_timer = nil
			end
			pcall(function()
				child:kill("terminate")
			end)
		end)
		h.kill_timer = kill_timer
	else
		pcall(function()
			child:close_stdin()
		end)
		pcall(function()
			child:kill("terminate")
		end)
	end
end

local function fail_pending_ops(h: SessionHandle, reason: string)
	local pending = h.pending_ops
	h.pending_ops = {}
	for _, entry in pairs(pending) do
		emit_to_sub(h, entry.owner_sub_id, {
			ev = "op_done",
			session = h.session,
			op = entry.op,
			req_id = entry.req_id,
			ok = false,
			detail = reason,
		})
	end
end

local function has_pending_bridge_restart(h: SessionHandle): boolean
	for _, entry in pairs(h.pending_ops) do
		if entry.op == "restart" then
			return true
		end
	end
	return false
end

local function enqueue_deferred_restart_sub(h: SessionHandle, sub_id: number?)
	if sub_id == nil then
		return
	end
	for _, existing in ipairs(h.deferred_restart_subs) do
		if existing == sub_id then
			return
		end
	end
	table.insert(h.deferred_restart_subs, sub_id)
end

local function remove_deferred_restart_sub(h: SessionHandle, sub_id: number)
	for i = #h.deferred_restart_subs, 1, -1 do
		if h.deferred_restart_subs[i] == sub_id then
			table.remove(h.deferred_restart_subs, i)
		end
	end
end

local function emit_deferred_restarts(h: SessionHandle, ok: boolean, detail: string?)
	local subs = h.deferred_restart_subs
	h.deferred_restart_subs = {}
	for _, sub_id in ipairs(subs) do
		emit_to_sub(h, sub_id, {
			ev = "op_done",
			session = h.session,
			op = "restart",
			ok = ok,
			detail = detail,
		})
	end
end

local function fail_active_job(h: SessionHandle, reason: string)
	local active = h.active_job
	if active == nil then
		return
	end
	h.active_job = nil
	emit_to_sub(h, active.owner_sub_id, {
		ev = "job_done",
		session = h.session,
		job_id = active.job_id,
		cell_id = active.cell_id,
		status = "error",
		execution_count = nil,
		error = reason,
	})
end

local function abort_queued_jobs(h: SessionHandle, reason: string, only_pane: number?, only_cell_id: string?): number
	local kept: { Job } = {}
	local aborted: { Job } = {}
	for _, job in ipairs(h.queue) do
		local pane_match = only_pane == nil or job.owner_pane == only_pane
		local cell_match = only_cell_id == nil or job.cell_id == only_cell_id
		if pane_match and cell_match then
			table.insert(aborted, job)
		else
			table.insert(kept, job)
		end
	end
	h.queue = kept
	for _, job in ipairs(aborted) do
		emit_to_sub(h, job.owner_sub_id, {
			ev = "job_done",
			session = h.session,
			job_id = job.job_id,
			cell_id = job.cell_id,
			status = "aborted",
			execution_count = nil,
			error = reason,
		})
	end
	return #aborted
end

local pump: (self: ExecutorInstance, h: SessionHandle) -> ()
local start_bridge: (self: ExecutorInstance, h: SessionHandle) -> ()

local function degrade_to_fallback(self: ExecutorInstance, h: SessionHandle, reason: string)
	stop_child(self, h, false)
	fail_pending_ops(h, reason)
	local changed = h.mode ~= "cli_fallback" or h.fallback_reason ~= reason
	h.mode = "cli_fallback"
	h.fallback_reason = reason
	h.detail = reason
	if h.active_job == nil and not h.cli_restarting then
		h.state = "idle"
	end
	if changed then
		broadcast(h, {
			ev = "mode_changed",
			session = h.session,
			mode = "cli_fallback",
			reason = reason,
		})
	end
	broadcast_status(h)
	pump(self, h)
end

local function run_cli_restart(self: ExecutorInstance, h: SessionHandle)
	if h.cli_restarting then
		return
	end
	local colab_bin = h.colab_bin or self._config.colab_bin
	if colab_bin == nil or colab_bin == "" then
		emit_deferred_restarts(h, false, "colab CLI binary not found.")
		return
	end
	local argv, err = ColabCli.build_restart_args(colab_bin, h.session)
	if argv == nil then
		emit_deferred_restarts(h, false, err or "Failed to build restart command.")
		return
	end

	h.cli_restarting = true
	h.state = "restarting"
	h.detail = nil
	broadcast_status(h)

	local my_epoch = h.epoch
	local ok_run, run_err = pcall(function()
		self._rt.run(argv, { stdin = "", env = ColabCli.utf8_env() }, function(res)
			if h.shutting_down or h.epoch ~= my_epoch then
				return
			end
			h.cli_restarting = false
			local failed = res.timed_out == true or res.ok == false or (res.status ~= nil and res.status ~= 0)
			if failed then
				local kind, detail = ColabCli.classify_error(
					res.status or 1,
					res.stderr or "",
					res.stdout or "",
					res.timed_out
				)
				if kind == "auth" or kind == "no_session" then
					local code = if kind == "auth" then "auth_failed" else "session_missing"
					h.epoch += 1
					h.state = "error"
					h.detail = detail
					h.fatal_code = code
					h.fatal_detail = detail
					abort_queued_jobs(h, detail)
					broadcast(h, {
						ev = "error",
						session = h.session,
						code = code,
						detail = detail,
						recoverable = false,
					})
				else
					h.state = "idle"
					h.detail = detail
				end
				emit_deferred_restarts(h, false, detail)
			else
				h.state = "idle"
				h.detail = nil
				emit_deferred_restarts(h, true, nil)
			end
			broadcast_status(h)
			pump(self, h)
		end)
	end)

	if not ok_run then
		if h.epoch == my_epoch then
			h.cli_restarting = false
			h.state = "idle"
			emit_deferred_restarts(h, false, tostring(run_err))
			broadcast_status(h)
			pump(self, h)
		end
	end
end

local function run_cli_job(self: ExecutorInstance, h: SessionHandle, job: Job)
	local colab_bin = h.colab_bin or self._config.colab_bin
	if colab_bin == nil or colab_bin == "" then
		h.active_job = nil
		h.state = "error"
		h.detail = "colab CLI binary not found."
		emit_to_sub(h, job.owner_sub_id, {
			ev = "job_done",
			session = h.session,
			job_id = job.job_id,
			cell_id = job.cell_id,
			status = "error",
			execution_count = nil,
			error = h.detail,
		})
		broadcast_status(h)
		return
	end

	self._run_seq += 1
	local paths = ColabCli.make_run_paths(h.data_dir, tostring(job.owner_pane), self._run_seq)
	local argv, arg_err = ColabCli.build_exec_args(colab_bin, h.session, paths.input)
	if argv == nil then
		h.active_job = nil
		h.state = "idle"
		emit_to_sub(h, job.owner_sub_id, {
			ev = "job_done",
			session = h.session,
			job_id = job.job_id,
			cell_id = job.cell_id,
			status = "error",
			execution_count = nil,
			error = arg_err or "Invalid colab exec arguments.",
		})
		broadcast_status(h)
		pump(self, h)
		return
	end

	pcall(self._rt.fs.mkdir, paths.dir)
	pcall(self._rt.fs.remove, paths.output)
	local payload = self._rt.json.encode(Notebook.encode_single_cell(job.code, self._codec))
	local write_ok, write_err = pcall(self._rt.fs.write, paths.input, payload)
	if not write_ok then
		h.active_job = nil
		h.state = "idle"
		emit_to_sub(h, job.owner_sub_id, {
			ev = "job_done",
			session = h.session,
			job_id = job.job_id,
			cell_id = job.cell_id,
			status = "error",
			execution_count = nil,
			error = "Failed to stage cell notebook: " .. tostring(write_err),
		})
		broadcast_status(h)
		pump(self, h)
		return
	end

	h.state = "busy"
	emit_to_sub(h, job.owner_sub_id, {
		ev = "job_started",
		session = h.session,
		job_id = job.job_id,
		cell_id = job.cell_id,
	})
	broadcast_status(h)

	local my_epoch = h.epoch
	local run_opts: { [string]: any } = { stdin = "", env = ColabCli.utf8_env() }
	if job.timeout_sec ~= nil and job.timeout_sec > 0 then
		run_opts.timeout_ms = math.floor(job.timeout_sec * 1000)
	end

	local run_ok, run_err = pcall(function()
		self._rt.run(argv, run_opts, function(res)
			local output_raw: string? = nil
			if not h.shutting_down and h.epoch == my_epoch and self._rt.fs.exists(paths.output) then
				local read_ok, content = pcall(self._rt.fs.read, paths.output)
				if read_ok and type(content) == "string" then
					output_raw = content
				end
			end
			pcall(self._rt.fs.remove, paths.input)
			pcall(self._rt.fs.remove, paths.output)

			if h.shutting_down or h.epoch ~= my_epoch then
				return
			end

			h.active_job = nil

			local parsed_outputs: { Notebook.OutputItem }? = nil
			if output_raw ~= nil then
				local dec_ok, decoded = pcall(self._rt.json.decode, output_raw)
				if dec_ok then
					local outputs = Notebook.extract_single_cell_outputs(decoded, self._codec)
					parsed_outputs = outputs
				end
			end

			local proc_failed = res.timed_out == true or res.ok == false or (res.status ~= nil and res.status ~= 0)

			if parsed_outputs ~= nil then
				for _, out in ipairs(parsed_outputs) do
					emit_to_sub(h, job.owner_sub_id, {
						ev = "output",
						session = h.session,
						job_id = job.job_id,
						cell_id = job.cell_id,
						output = out,
					})
				end
				local has_err, err_summary = Notebook.has_error_output(parsed_outputs)
				if has_err then
					h.state = "idle"
					emit_to_sub(h, job.owner_sub_id, {
						ev = "job_done",
						session = h.session,
						job_id = job.job_id,
						cell_id = job.cell_id,
						status = "error",
						execution_count = nil,
						error = err_summary,
					})
				elseif proc_failed then
					local kind, detail = ColabCli.classify_error(
						res.status or 1,
						res.stderr or "",
						res.stdout or "",
						res.timed_out
					)
					if kind == "auth" or kind == "no_session" then
						local code = if kind == "auth" then "auth_failed" else "session_missing"
						h.epoch += 1
						h.state = "error"
						h.detail = detail
						h.fatal_code = code
						h.fatal_detail = detail
						abort_queued_jobs(h, detail)
						emit_deferred_restarts(h, false, detail)
						broadcast(h, {
							ev = "error",
							session = h.session,
							code = code,
							detail = detail,
							recoverable = false,
						})
					else
						h.state = "idle"
					end
					emit_to_sub(h, job.owner_sub_id, {
						ev = "job_done",
						session = h.session,
						job_id = job.job_id,
						cell_id = job.cell_id,
						status = "error",
						execution_count = nil,
						error = detail,
					})
				else
					h.state = "idle"
					emit_to_sub(h, job.owner_sub_id, {
						ev = "job_done",
						session = h.session,
						job_id = job.job_id,
						cell_id = job.cell_id,
						status = "ok",
						execution_count = nil,
						error = nil,
					})
				end
			else
				local kind, detail = ColabCli.classify_error(
					res.status or 1,
					res.stderr or "",
					res.stdout or "",
					res.timed_out
				)
				if kind == "auth" or kind == "no_session" then
					local code = if kind == "auth" then "auth_failed" else "session_missing"
					h.epoch += 1
					h.state = "error"
					h.detail = detail
					h.fatal_code = code
					h.fatal_detail = detail
					abort_queued_jobs(h, detail)
					emit_deferred_restarts(h, false, detail)
					broadcast(h, {
						ev = "error",
						session = h.session,
						code = code,
						detail = detail,
						recoverable = false,
					})
				else
					h.state = "idle"
					h.detail = detail
				end
				emit_to_sub(h, job.owner_sub_id, {
					ev = "job_done",
					session = h.session,
					job_id = job.job_id,
					cell_id = job.cell_id,
					status = "error",
					execution_count = nil,
					error = detail,
				})
			end

			broadcast_status(h)
			if #h.deferred_restart_subs > 0 and h.state ~= "error" then
				run_cli_restart(self, h)
				return
			end
			pump(self, h)
		end)
	end)

	if not run_ok then
		pcall(self._rt.fs.remove, paths.input)
		pcall(self._rt.fs.remove, paths.output)
		if h.epoch == my_epoch then
			h.active_job = nil
			h.state = "idle"
			emit_to_sub(h, job.owner_sub_id, {
				ev = "job_done",
				session = h.session,
				job_id = job.job_id,
				cell_id = job.cell_id,
				status = "error",
				execution_count = nil,
				error = tostring(run_err),
			})
			broadcast_status(h)
			if #h.deferred_restart_subs > 0 then
				run_cli_restart(self, h)
				return
			end
			pump(self, h)
		end
	end
end

local function handle_bridge_message(self: ExecutorInstance, h: SessionHandle, msg: { [string]: any })
	local ev = msg.ev
	if type(ev) ~= "string" then
		return
	end

	if ev == "ready" then
		cancel_timer(h.handshake_timer)
		h.handshake_timer = nil
		h.ready = true
		h.state = "idle"
		h.detail = nil
		if type(msg.accelerator) == "string" and msg.accelerator ~= "" and msg.accelerator ~= "NONE" then
			h.hardware = msg.accelerator
		else
			h.hardware = "CPU"
		end
		if type(msg.variant) == "string" and msg.variant ~= "" then
			h.variant = msg.variant
		end
		if type(msg.machine_shape) == "string" and msg.machine_shape ~= "" then
			h.machine_shape = msg.machine_shape
		end
		broadcast_status(h)
		pump(self, h)
		return
	end

	if ev == "status" then
		local st = msg.state
		if st == "idle" or st == "busy" or st == "restarting" or st == "connecting" or st == "error" then
			if st == "idle" and has_pending_bridge_restart(h) then
				return
			end
			if h.state == "error" and st ~= "error" then
				return
			end
			h.state = st
			broadcast_status(h)
		end
		return
	end

	if ev == "output" then
		local active = h.active_job
		if active ~= nil and msg.job_id == active.job_id then
			local norm = Notebook.normalize_output(msg.output, self._codec)
			if norm ~= nil then
				emit_to_sub(h, active.owner_sub_id, {
					ev = "output",
					session = h.session,
					job_id = active.job_id,
					cell_id = active.cell_id,
					output = norm,
				})
			end
		end
		return
	end

	if ev == "clear_output" then
		local active = h.active_job
		if active ~= nil and msg.job_id == active.job_id then
			emit_to_sub(h, active.owner_sub_id, {
				ev = "clear_output",
				session = h.session,
				job_id = active.job_id,
				cell_id = active.cell_id,
				wait = msg.wait == true,
			})
		end
		return
	end

	if ev == "update_display" then
		local active = h.active_job
		if active ~= nil and msg.job_id == active.job_id then
			local display_id: string? = nil
			if type(msg.display_id) == "string" and msg.display_id ~= "" then
				display_id = msg.display_id
			elseif type(msg.transient) == "table" and type(msg.transient.display_id) == "string" then
				display_id = msg.transient.display_id
			end
			if display_id ~= nil and display_id ~= "" and type(msg.data) == "table" then
				emit_to_sub(h, active.owner_sub_id, {
					ev = "update_display",
					session = h.session,
					job_id = active.job_id,
					cell_id = active.cell_id,
					display_id = display_id,
					data = msg.data,
					metadata = if type(msg.metadata) == "table" then msg.metadata else nil,
				})
			end
		end
		return
	end

	if ev == "job_done" then
		local active = h.active_job
		if active ~= nil and msg.job_id == active.job_id then
			h.active_job = nil
			local status_str: "ok" | "error" | "aborted" = "ok"
			if msg.status == "error" or msg.status == "aborted" then
				status_str = msg.status
			end
			local exec_count = if type(msg.execution_count) == "number" then msg.execution_count else nil
			local err_str = if type(msg.error) == "string" and msg.error ~= "" then msg.error else nil
			emit_to_sub(h, active.owner_sub_id, {
				ev = "job_done",
				session = h.session,
				job_id = active.job_id,
				cell_id = active.cell_id,
				status = status_str,
				execution_count = exec_count,
				error = err_str,
			})
			if has_pending_bridge_restart(h) then
				h.state = "restarting"
			elseif h.state == "busy" then
				h.state = "idle"
			end
			broadcast_status(h)
			pump(self, h)
		end
		return
	end

	if ev == "op_done" then
		local req_id = if type(msg.req_id) == "string" then msg.req_id else nil
		local pending = if req_id ~= nil then h.pending_ops[req_id] else nil
		if req_id ~= nil then
			h.pending_ops[req_id] = nil
		end
		if pending ~= nil then
			if pending.op == "restart" and h.state == "restarting" and not has_pending_bridge_restart(h) then
				h.state = if h.active_job ~= nil then "busy" else "idle"
				broadcast_status(h)
			end
			emit_to_sub(h, pending.owner_sub_id, {
				ev = "op_done",
				session = h.session,
				op = pending.op,
				req_id = req_id,
				ok = msg.ok == true,
				detail = if type(msg.detail) == "string" then msg.detail else nil,
			})
			pump(self, h)
		end
		return
	end

	if ev == "error" then
		local code = if type(msg.code) == "string" then msg.code else "bridge_error"
		local detail = if type(msg.detail) == "string" then msg.detail else "Bridge error."
		local recoverable = msg.recoverable == true
		h.detail = detail
		if not recoverable then
			h.fatal_code = code
			h.fatal_detail = detail
			stop_child(self, h, false)
			h.state = "error"
			fail_active_job(h, detail)
			abort_queued_jobs(h, detail)
			fail_pending_ops(h, detail)
			emit_deferred_restarts(h, false, detail)
			broadcast(h, {
				ev = "error",
				session = h.session,
				code = code,
				detail = detail,
				recoverable = false,
			})
			broadcast_status(h)
			return
		end
		broadcast(h, {
			ev = "error",
			session = h.session,
			code = code,
			detail = detail,
			recoverable = recoverable,
		})
		broadcast_status(h)
	end
end

start_bridge = function(self: ExecutorInstance, h: SessionHandle)
	local python_bin = h.python_bin or self._config.python_bin
	local bridge_script = h.bridge_script or self._config.bridge_script

	if python_bin == nil or python_bin == "" or bridge_script == nil or bridge_script == "" then
		degrade_to_fallback(self, h, "Streaming Python bridge not configured; using CLI fallback.")
		return
	end

	stop_child(self, h, false)
	local my_epoch = h.epoch
	h.mode = "bridge"
	h.ready = false
	h.state = "connecting"
	h.detail = nil
	h.fatal_code = nil
	h.fatal_detail = nil
	h.fallback_reason = nil
	broadcast_status(h)

	local argv = { python_bin, "-u", bridge_script, "--session", h.session }

	local ok_spawn, child_or_err = pcall(function()
		return self._rt.spawn(argv, {
			split = "lines",
			env = ColabCli.utf8_env(),
			stdout = function(line: string)
				if h.shutting_down or h.epoch ~= my_epoch then
					return
				end
				if line == "" then
					return
				end
				local dec_ok, decoded = pcall(self._rt.json.decode, line)
				if not dec_ok or type(decoded) ~= "table" then
					if self._rt.log_warn ~= nil then
						self._rt.log_warn("colab_bridge non-JSON stdout", line)
					end
					return
				end
				handle_bridge_message(self, h, decoded :: { [string]: any })
			end,
			stderr = function(line: string)
				if self._rt.log_warn ~= nil and line ~= "" then
					self._rt.log_warn("colab_bridge stderr", line)
				end
			end,
			exit = function(res: { status: number?, stderr: string? })
				if h.epoch ~= my_epoch then
					return
				end
				h.epoch += 1
				cancel_timer(h.handshake_timer)
				h.handshake_timer = nil
				cancel_timer(h.kill_timer)
				h.kill_timer = nil
				h.child = nil
				h.ready = false

				if h.shutting_down then
					return
				end

				local status = res.status or -1
				fail_active_job(h, "Bridge process exited (status " .. tostring(status) .. ").")
				fail_pending_ops(h, "Bridge process exited (status " .. tostring(status) .. ").")

				if status == 2 then
					degrade_to_fallback(
						self,
						h,
						"google-colab-cli bridge import incompatible; switched to CLI fallback."
					)
					return
				end

				if status == 3 then
					local detail = if h.fatal_code == "session_missing" and h.fatal_detail ~= nil
						then h.fatal_detail
						else ("Session '" .. h.session .. "' was not found on Colab.")
					h.state = "error"
					h.detail = detail
					abort_queued_jobs(h, detail)
					broadcast(h, {
						ev = "error",
						session = h.session,
						code = "session_missing",
						detail = detail,
						recoverable = false,
					})
					broadcast_status(h)
					return
				end

				if status == 4 then
					local detail = if h.fatal_code == "auth_failed" and h.fatal_detail ~= nil
						then h.fatal_detail
						else "Colab authentication failed. Run 'colab usage' in a terminal to sign in."
					h.state = "error"
					h.detail = detail
					abort_queued_jobs(h, detail)
					broadcast(h, {
						ev = "error",
						session = h.session,
						code = "auth_failed",
						detail = detail,
						recoverable = false,
					})
					broadcast_status(h)
					return
				end

				local now = self._rt.now()
				local recent: { number } = {}
				for _, ts in ipairs(h.crash_times) do
					if now - ts <= h.crash_window_ms then
						table.insert(recent, ts)
					end
				end
				table.insert(recent, now)
				h.crash_times = recent

				if #recent >= 2 then
					degrade_to_fallback(
						self,
						h,
						"Streaming bridge exited repeatedly; switched to CLI fallback."
					)
					return
				end

				if subscriber_count(h) > 0 then
					start_bridge(self, h)
				end
			end,
		})
	end)

	if not ok_spawn then
		if h.epoch == my_epoch then
			degrade_to_fallback(
				self,
				h,
				"Failed to start Python bridge (" .. tostring(child_or_err) .. "); switched to CLI fallback."
			)
		end
		return
	end

	if h.epoch ~= my_epoch or h.shutting_down then
		return
	end

	h.child = child_or_err :: ChildHandle

	local hs_timer: TimerHandle? = nil
	hs_timer = self._rt.timer(h.handshake_ms, function()
		if h.epoch ~= my_epoch or h.handshake_timer ~= hs_timer or h.ready or h.shutting_down then
			return
		end
		h.handshake_timer = nil
		degrade_to_fallback(
			self,
			h,
			"Streaming bridge handshake timed out; switched to CLI fallback."
		)
	end)
	h.handshake_timer = hs_timer
end

pump = function(self: ExecutorInstance, h: SessionHandle)
	if h.shutting_down or h.active_job ~= nil or #h.queue == 0 then
		return
	end
	if h.state == "error" or h.state == "restarting" then
		return
	end

	if h.mode == "bridge" then
		if h.child == nil then
			start_bridge(self, h)
			return
		end
		if not h.ready then
			return
		end
		local job = table.remove(h.queue, 1) :: Job
		h.active_job = job
		h.state = "busy"
		local cmd: { [string]: any } = {
			op = "execute",
			job_id = job.job_id,
			code = job.code,
		}
		if job.timeout_sec ~= nil then
			cmd.timeout_sec = job.timeout_sec
		end
		local write_ok, write_err = pcall(function()
			(h.child :: ChildHandle):write(self._rt.json.encode(cmd) .. "\n")
		end)
		if not write_ok then
			h.active_job = nil
			table.insert(h.queue, 1, job)
			degrade_to_fallback(
				self,
				h,
				"Bridge stdin write failed (" .. tostring(write_err) .. "); switched to CLI fallback."
			)
			return
		end
		emit_to_sub(h, job.owner_sub_id, {
			ev = "job_started",
			session = h.session,
			job_id = job.job_id,
			cell_id = job.cell_id,
		})
		broadcast_status(h)
		return
	end

	local job = table.remove(h.queue, 1) :: Job
	h.active_job = job
	run_cli_job(self, h, job)
end

function Executor.new(runtime: Runtime?): ExecutorInstance
	local rt = runtime or default_runtime()
	local codec: Notebook.JsonCodec = {
		array = rt.json.array,
		null = rt.json.null,
		is_null = rt.json.is_null,
	}
	return setmetatable({
		_rt = rt,
		_codec = codec,
		_sessions = {},
		_sub_seq = 0,
		_job_seq = 0,
		_req_seq = 0,
		_run_seq = 0,
		_config = {},
	}, Executor)
end

function Executor.update_config(self: ExecutorInstance, cfg: Config)
	if cfg.colab_bin ~= nil and cfg.colab_bin ~= "" then
		self._config.colab_bin = cfg.colab_bin
	end
	if cfg.python_bin ~= nil and cfg.python_bin ~= "" then
		self._config.python_bin = cfg.python_bin
	end
	if cfg.bridge_script ~= nil and cfg.bridge_script ~= "" then
		self._config.bridge_script = cfg.bridge_script
	end
	for _, h in pairs(self._sessions) do
		if h.colab_bin == nil and self._config.colab_bin ~= nil then
			h.colab_bin = self._config.colab_bin
		end
		if h.python_bin == nil and self._config.python_bin ~= nil then
			h.python_bin = self._config.python_bin
		end
		if h.bridge_script == nil and self._config.bridge_script ~= nil then
			h.bridge_script = self._config.bridge_script
		end
	end
end

function Executor.attach(self: ExecutorInstance, pane: number, session: string, opts: AttachOpts): Subscription
	local h = self._sessions[session]
	local is_new = h == nil

	if h == nil then
		h = {
			session = session,
			colab_bin = opts.colab_bin or self._config.colab_bin,
			python_bin = opts.python_bin or self._config.python_bin,
			bridge_script = opts.bridge_script or self._config.bridge_script,
			data_dir = opts.data_dir,
			handshake_ms = opts.handshake_ms or DEFAULT_HANDSHAKE_MS,
			shutdown_kill_ms = opts.shutdown_kill_ms or DEFAULT_SHUTDOWN_KILL_MS,
			crash_window_ms = opts.crash_window_ms or DEFAULT_CRASH_WINDOW_MS,
			state = "disconnected",
			mode = "bridge",
			epoch = 0,
			ready = false,
			shutting_down = false,
			child = nil,
			handshake_timer = nil,
			kill_timer = nil,
			subscribers = {},
			subscriber_order = {},
			queue = {},
			active_job = nil,
			pending_ops = {},
			cli_restarting = false,
			deferred_restart_subs = {},
			crash_times = {},
			hardware = nil,
			variant = nil,
			machine_shape = nil,
			detail = nil,
			fatal_code = nil,
			fatal_detail = nil,
			fallback_reason = nil,
		}
		self._sessions[session] = h
	else
		if opts.colab_bin ~= nil and opts.colab_bin ~= "" then
			h.colab_bin = opts.colab_bin
		end
		if opts.python_bin ~= nil and opts.python_bin ~= "" then
			h.python_bin = opts.python_bin
		end
		if opts.bridge_script ~= nil and opts.bridge_script ~= "" then
			h.bridge_script = opts.bridge_script
		end
	end

	local handle = h :: SessionHandle
	self._sub_seq += 1
	local sub: Subscription = {
		id = self._sub_seq,
		pane = pane,
		session = session,
		active = true,
	}
	handle.subscribers[sub.id] = {
		sub = sub,
		on_event = opts.on_event,
	}
	table.insert(handle.subscriber_order, sub.id)

	if is_new then
		start_bridge(self, handle)
	else
		broadcast_status(handle)
	end

	return sub
end

function Executor.detach(self: ExecutorInstance, sub: Subscription?)
	if sub == nil or not sub.active then
		return
	end
	sub.active = false

	local h = self._sessions[sub.session]
	if h == nil then
		return
	end

	h.subscribers[sub.id] = nil
	for i, id in ipairs(h.subscriber_order) do
		if id == sub.id then
			table.remove(h.subscriber_order, i)
			break
		end
	end
	remove_deferred_restart_sub(h, sub.id)

	local kept: { Job } = {}
	for _, job in ipairs(h.queue) do
		if job.owner_sub_id ~= sub.id then
			table.insert(kept, job)
		end
	end
	h.queue = kept

	if subscriber_count(h) == 0 then
		h.shutting_down = true
		self._sessions[sub.session] = nil
		stop_child(self, h, true)
		return
	end

	broadcast_status(h)
end

function Executor.submit_run(self: ExecutorInstance, sub: Subscription, req: RunRequest): string
	local h = self._sessions[sub.session]
	if h == nil or not sub.active then
		error("Cannot submit run on inactive session subscription")
	end

	self._job_seq += 1
	local job_id = "job-" .. tostring(self._job_seq)
	local job: Job = {
		job_id = job_id,
		cell_id = req.cell_id,
		code = req.code,
		timeout_sec = req.timeout_sec,
		owner_pane = sub.pane,
		owner_sub_id = sub.id,
	}
	table.insert(h.queue, job)
	broadcast_status(h)
	pump(self, h)
	return job_id
end

function Executor.cancel_cell(self: ExecutorInstance, sub: Subscription, cell_id: string): boolean
	local h = self._sessions[sub.session]
	if h == nil or not sub.active then
		return false
	end
	local removed = abort_queued_jobs(h, "Canceled", sub.pane, cell_id)
	if removed > 0 then
		broadcast_status(h)
		return true
	end
	return false
end

function Executor.interrupt(self: ExecutorInstance, sub: Subscription, force: boolean?)
	local h = self._sessions[sub.session]
	if h == nil or not sub.active then
		return
	end

	if h.mode == "cli_fallback" then
		emit_to_sub(h, sub.id, {
			ev = "op_done",
			session = h.session,
			op = "interrupt",
			ok = false,
			detail = "Interrupt requires streaming bridge; restart kernel to abort.",
		})
		return
	end

	if h.active_job ~= nil and force ~= true then
		local owner_alive = h.active_job.owner_sub_id ~= nil
			and h.subscribers[h.active_job.owner_sub_id] ~= nil
		if owner_alive and h.active_job.owner_pane ~= sub.pane then
			emit_to_sub(h, sub.id, {
				ev = "op_done",
				session = h.session,
				op = "interrupt",
				ok = false,
				code = "other_pane_busy",
				detail = "Another notebook pane is currently executing on this session.",
			})
			return
		end
	end

	if h.child == nil or not h.ready then
		emit_to_sub(h, sub.id, {
			ev = "op_done",
			session = h.session,
			op = "interrupt",
			ok = false,
			detail = "Streaming bridge is not connected.",
		})
		return
	end

	self._req_seq += 1
	local req_id = "req-" .. tostring(self._req_seq)
	h.pending_ops[req_id] = {
		op = "interrupt",
		req_id = req_id,
		owner_sub_id = sub.id,
	}
	local write_ok, write_err = pcall(function()
		(h.child :: ChildHandle):write(self._rt.json.encode({ op = "interrupt", req_id = req_id }) .. "\n")
	end)
	if not write_ok then
		h.pending_ops[req_id] = nil
		emit_to_sub(h, sub.id, {
			ev = "op_done",
			session = h.session,
			op = "interrupt",
			req_id = req_id,
			ok = false,
			detail = tostring(write_err),
		})
	end
end

function Executor.restart(self: ExecutorInstance, sub: Subscription)
	local h = self._sessions[sub.session]
	if h == nil or not sub.active then
		return
	end

	abort_queued_jobs(h, "Kernel restarting")

	if h.mode == "cli_fallback" then
		enqueue_deferred_restart_sub(h, sub.id)
		if h.active_job ~= nil or h.cli_restarting or h.state == "restarting" then
			return
		end
		run_cli_restart(self, h)
		return
	end

	if h.child == nil or not h.ready then
		start_bridge(self, h)
		emit_to_sub(h, sub.id, {
			ev = "op_done",
			session = h.session,
			op = "restart",
			ok = true,
			detail = "Reconnecting streaming bridge.",
		})
		return
	end

	self._req_seq += 1
	local req_id = "req-" .. tostring(self._req_seq)
	h.pending_ops[req_id] = {
		op = "restart",
		req_id = req_id,
		owner_sub_id = sub.id,
	}
	h.state = "restarting"
	broadcast_status(h)
	local write_ok, write_err = pcall(function()
		(h.child :: ChildHandle):write(self._rt.json.encode({ op = "restart", req_id = req_id }) .. "\n")
	end)
	if not write_ok then
		h.pending_ops[req_id] = nil
		if not has_pending_bridge_restart(h) then
			h.state = if h.active_job ~= nil then "busy" else "idle"
		end
		broadcast_status(h)
		emit_to_sub(h, sub.id, {
			ev = "op_done",
			session = h.session,
			op = "restart",
			req_id = req_id,
			ok = false,
			detail = tostring(write_err),
		})
	end
end

function Executor.retry_bridge(self: ExecutorInstance, sub: Subscription)
	local h = self._sessions[sub.session]
	if h == nil or not sub.active then
		return
	end
	local was_mode = h.mode
	stop_child(self, h, false)
	fail_active_job(h, "Retrying streaming bridge...")
	fail_pending_ops(h, "Retrying streaming bridge...")
	emit_deferred_restarts(h, false, "Retrying streaming bridge...")
	h.cli_restarting = false
	h.crash_times = {}
	h.fallback_reason = nil
	h.detail = nil
	h.fatal_code = nil
	h.fatal_detail = nil
	h.mode = "bridge"
	if was_mode ~= "bridge" then
		broadcast(h, {
			ev = "mode_changed",
			session = h.session,
			mode = "bridge",
			reason = nil,
		})
	end
	start_bridge(self, h)
end

function Executor.snapshot(self: ExecutorInstance, sub: Subscription?): Snapshot?
	if sub == nil then
		return nil
	end
	local h = self._sessions[sub.session]
	if h == nil then
		return nil
	end
	return make_snapshot(h)
end

function Executor.detach_session(self: ExecutorInstance, session: string)
	local h = self._sessions[session]
	if h == nil then
		return
	end
	h.shutting_down = true
	self._sessions[session] = nil
	abort_queued_jobs(h, "Session stopped")
	fail_active_job(h, "Session stopped")
	fail_pending_ops(h, "Session stopped")
	emit_deferred_restarts(h, false, "Session stopped")
	h.cli_restarting = false
	stop_child(self, h, true)
	h.state = "disconnected"
	h.detail = "Session stopped"
	local old_subs = h.subscribers
	local old_order = h.subscriber_order
	h.subscribers = {}
	h.subscriber_order = {}
	local snap = make_snapshot(h)
	for _, sub_id in ipairs(old_order) do
		local rec = old_subs[sub_id]
		if rec ~= nil and rec.sub.active then
			rec.on_event({
				ev = "status",
				session = snap.session,
				state = snap.state,
				mode = snap.mode,
				peers = 0,
				queue_len = snap.queue_len,
				active_pane = snap.active_pane,
				active_cell_id = snap.active_cell_id,
				active_job_id = snap.active_job_id,
				hardware = snap.hardware,
				variant = snap.variant,
				machine_shape = snap.machine_shape,
				detail = snap.detail,
				fallback_reason = snap.fallback_reason,
			})
			rec.sub.active = false
		end
	end
end

function Executor.shutdown_all(self: ExecutorInstance)
	local handles: { SessionHandle } = {}
	for _, h in pairs(self._sessions) do
		table.insert(handles, h)
	end
	self._sessions = {}
	for _, h in ipairs(handles) do
		h.shutting_down = true
		stop_child(self, h, false)
		for _, rec in pairs(h.subscribers) do
			rec.sub.active = false
		end
		h.subscribers = {}
		h.subscriber_order = {}
	end
end

return Executor
