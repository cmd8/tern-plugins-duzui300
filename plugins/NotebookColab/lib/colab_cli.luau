--!strict

export type SessionRow = {
	name: string,
	endpoint: string,
	hardware: string,
	shape: string,
	variant: string,
	status: string?,
	orphaned: boolean,
}

export type UsageInfo = {
	balance: string,
	rate: string,
	assignments: string,
}

export type NewSessionOpts = {
	gpu: string?,
	tpu: string?,
	high_mem: boolean?,
}

export type RunPaths = {
	dir: string,
	input: string,
	output: string,
}

export type ProcResult = {
	ok: boolean?,
	status: number?,
	stdout: string?,
	stderr: string?,
	timed_out: boolean?,
}

local ColabCli = {}

local BOX_PREFIXES = { "┌", "│", "└", "─", "╭", "╰", "├", "┤", "┬", "┴", "┼" }

local NETWORK_PATTERNS = {
	"unexpected_eof_while_reading",
	"sslerror",
	"ssleoferror",
	"proxyerror",
	"connectionerror",
	"readtimeout",
	"connection reset",
	"max retries exceeded",
	"eof occurred in violation of",
}

local NO_SESSION_PATTERNS = {
	"no active session",
	"session not found",
	"no session named",
	"no sessions found",
	"does not exist",
	"not found in sessions",
}

local AUTH_PATTERNS = {
	"oauth",
	"credentials",
	"login",
	"401",
	"unauthenticated",
	"not authenticated",
	"token expired",
}

local function trim(s: string): string
	local trimmed = string.gsub(s, "^%s+", "")
	trimmed = string.gsub(trimmed, "%s+$", "")
	return trimmed
end

local function matches_any(lower: string, patterns: { string }): boolean
	for _, pat in ipairs(patterns) do
		if string.find(lower, pat, 1, true) ~= nil then
			return true
		end
	end
	return false
end

local function is_box_border_line(trimmed: string): boolean
	if trimmed == "" then
		return false
	end
	for _, p in ipairs(BOX_PREFIXES) do
		if string.sub(trimmed, 1, #p) == p then
			return true
		end
	end
	if string.sub(trimmed, 1, 3) == "+--" then
		return true
	end
	if string.sub(trimmed, 1, 1) == "|" then
		return true
	end
	if string.match(trimmed, "^%-%-%-+") ~= nil then
		return true
	end
	return false
end

local function last_sep_index(path: string): number?
	local last: number? = nil
	for i = #path, 1, -1 do
		local b = string.byte(path, i)
		if b == 47 or b == 92 then
			last = i
			break
		end
	end
	return last
end

local function strip_trailing_seps(path: string): string
	local s = path
	while #s > 1 do
		local b = string.byte(s, #s)
		if b ~= 47 and b ~= 92 then
			break
		end
		if #s == 3 and string.match(s, "^%a:[/\\]$") ~= nil then
			break
		end
		s = string.sub(s, 1, #s - 1)
	end
	return s
end

function ColabCli.utf8_env(): { [string]: string }
	return {
		PYTHONUTF8 = "1",
		PYTHONIOENCODING = "utf-8",
		PYTHONUNBUFFERED = "1",
		NO_COLOR = "1",
		CLICOLOR = "0",
	}
end

function ColabCli.is_valid_session_name(name: string?): boolean
	if type(name) ~= "string" then
		return false
	end
	local n = #name
	if n == 0 or n > 64 then
		return false
	end
	return string.match(name, "^[A-Za-z0-9][A-Za-z0-9_%.%-]*$") ~= nil
end

function ColabCli.sanitize_session_name(raw: string?): string?
	if raw == nil then
		return nil
	end
	local s = trim(raw)
	if not ColabCli.is_valid_session_name(s) then
		return nil
	end
	return s
end

function ColabCli.is_absolute_path(path: string): boolean
	return string.sub(path, 1, 1) == "/"
		or string.match(path, "^%a:[/\\]") ~= nil
		or string.sub(path, 1, 2) == "\\\\"
end

function ColabCli.join_path(a: string, b: string): string
	if a == "" then
		return b
	end
	if b == "" then
		return a
	end
	local sep = if string.find(a, "\\", 1, true) ~= nil and string.find(a, "/", 1, true) == nil then "\\" else "/"
	local left = strip_trailing_seps(a)
	local right = string.gsub(b, "^[/\\]+", "")
	if left == "/" or string.match(left, "^%a:[/\\]$") ~= nil then
		return left .. right
	end
	return left .. sep .. right
end

function ColabCli.dirname(path: string): string
	if path == "" then
		return "."
	end
	local clean = strip_trailing_seps(path)
	if clean == "/" or string.match(clean, "^%a:[/\\]$") ~= nil then
		return clean
	end
	local idx = last_sep_index(clean)
	if idx == nil then
		return "."
	end
	if idx == 1 then
		return string.sub(clean, 1, 1)
	end
	local parent = string.sub(clean, 1, idx - 1)
	if string.match(parent, "^%a:$") ~= nil then
		return parent .. string.sub(clean, idx, idx)
	end
	return parent
end

function ColabCli.basename(path: string): string
	if path == "" then
		return ""
	end
	local clean = strip_trailing_seps(path)
	if clean == "/" or string.match(clean, "^%a:[/\\]$") ~= nil then
		return clean
	end
	local idx = last_sep_index(clean)
	if idx == nil then
		return clean
	end
	return string.sub(clean, idx + 1)
end

function ColabCli.candidate_bins(getenv: (string) -> string?, os_name: string?): { string }
	local out: { string } = {}
	local seen: { [string]: boolean } = {}
	local function add(path: string?)
		if path ~= nil and path ~= "" and not seen[path] then
			seen[path] = true
			table.insert(out, path)
		end
	end

	local is_windows = os_name == "windows"
	add(getenv("TERN_COLAB_BIN"))

	local userprofile = getenv("USERPROFILE")
	if (is_windows or os_name == nil) and userprofile ~= nil and userprofile ~= "" then
		add(userprofile .. "/.local/bin/colab.exe")
		add(userprofile .. "/.local/bin/colab")
	end

	local home = getenv("HOME")
	if home ~= nil and home ~= "" then
		add(home .. "/.local/bin/colab")
		add(home .. "/.cargo/bin/colab")
	end

	if not is_windows then
		add("/opt/homebrew/bin/colab")
		add("/usr/local/bin/colab")
		add("/usr/bin/colab")
	end

	if is_windows then
		add("colab.exe")
	end
	add("colab")
	return out
end

function ColabCli.candidate_pythons(
	getenv: (string) -> string?,
	os_name: string?,
	resolved_bin: string?
): { string }
	local out: { string } = {}
	local seen: { [string]: boolean } = {}
	local function add(path: string?)
		if path ~= nil and path ~= "" and not seen[path] then
			seen[path] = true
			table.insert(out, path)
		end
	end

	local is_windows = os_name == "windows"
	add(getenv("TERN_COLAB_PYTHON"))

	if is_windows or os_name == nil then
		local appdata = getenv("APPDATA")
		if appdata ~= nil and appdata ~= "" then
			add(appdata .. "/uv/tools/google-colab-cli/Scripts/python.exe")
		end
		local localappdata = getenv("LOCALAPPDATA")
		if localappdata ~= nil and localappdata ~= "" then
			add(localappdata .. "/uv/tools/google-colab-cli/Scripts/python.exe")
		end
	end

	if not is_windows then
		local home = getenv("HOME")
		if home ~= nil and home ~= "" then
			add(home .. "/.local/share/uv/tools/google-colab-cli/bin/python")
			add(home .. "/.local/pipx/venvs/google-colab-cli/bin/python")
		end
	end

	if resolved_bin ~= nil and ColabCli.is_absolute_path(resolved_bin) then
		local dir = ColabCli.dirname(resolved_bin)
		if dir ~= "" and dir ~= "." then
			if is_windows then
				add(dir .. "/python.exe")
				add(dir .. "/python")
			else
				add(dir .. "/python3")
				add(dir .. "/python")
			end
		end
	end

	if is_windows then
		add("python.exe")
		add("python")
		add("python3")
	else
		add("python3")
		add("python")
	end
	return out
end

function ColabCli.make_run_paths(data_dir: string, pane_id: string, seq: number): RunPaths
	local safe_pane = string.gsub(pane_id, "[^A-Za-z0-9_%-]", "_")
	if safe_pane == "" then
		safe_pane = "pane"
	end
	local dir = ColabCli.join_path(data_dir, "run")
	local stem = safe_pane .. "-" .. tostring(seq)
	return {
		dir = dir,
		input = ColabCli.join_path(dir, stem .. ".ipynb"),
		output = ColabCli.join_path(dir, stem .. "_output.ipynb"),
	}
end

local function is_banner_continuation(trimmed: string): boolean
	return string.find(trimmed, "colab update --install", 1, true) ~= nil
		or (string.find(trimmed, "Run '", 1, true) ~= nil and string.find(trimmed, "to update", 1, true) ~= nil)
		or string.find(trimmed, '"enable_update_check": false', 1, true) ~= nil
		or string.find(trimmed, "^%[colab%] You can run ") ~= nil
		or string.find(trimmed, "^%[colab%] To silence this check") ~= nil
end

function ColabCli.strip_update_banner(s: string): string
	if string.find(s, "[colab] A new version of Colab CLI is available", 1, true) == nil then
		return s
	end
	local kept: { string } = {}
	local in_banner = false
	local start = 1
	local len = #s
	while start <= len + 1 do
		local nl = string.find(s, "\n", start, true)
		local line: string
		if nl then
			line = string.sub(s, start, nl - 1)
			start = nl + 1
		else
			if start > len then
				break
			end
			line = string.sub(s, start)
			start = len + 1
		end
		local raw_line = string.gsub(line, "\r$", "")
		local trimmed = trim(raw_line)
		if string.find(trimmed, "^%[colab%] A new version of Colab CLI is available") then
			in_banner = true
		elseif in_banner then
			if trimmed == "" then
				in_banner = false
			elseif not is_banner_continuation(trimmed) then
				in_banner = false
				table.insert(kept, raw_line)
			end
		else
			table.insert(kept, raw_line)
		end
	end
	return table.concat(kept, "\n")
end

function ColabCli.extract_error_detail(s: string): string
	local clean = ColabCli.strip_update_banner(s)
	local first_non_border = ""
	local has_traceback = false
	local exc_block: { string } = {}
	local last_exc_block: { string } = {}
	local block_open = false
	local saw_box_after_tb = false

	local start = 1
	local len = #clean
	while start <= len + 1 do
		local nl = string.find(clean, "\n", start, true)
		local line: string
		if nl then
			line = string.sub(clean, start, nl - 1)
			start = nl + 1
		else
			if start > len then
				break
			end
			line = string.sub(clean, start)
			start = len + 1
		end
		local raw_line = string.gsub(line, "\r$", "")
		local trimmed = trim(raw_line)
		local is_border = is_box_border_line(trimmed)

		if first_non_border == "" and trimmed ~= "" and not is_border then
			first_non_border = trimmed
		end

		if string.find(trimmed, "Traceback (most recent call last)", 1, true) ~= nil then
			has_traceback = true
			saw_box_after_tb = is_border
			exc_block = {}
			last_exc_block = {}
			block_open = false
		elseif is_border then
			if #exc_block > 0 then
				last_exc_block = exc_block
				exc_block = {}
			end
			if has_traceback then
				saw_box_after_tb = true
			end
			block_open = false
		elseif has_traceback then
			if trimmed == "" then
				if #exc_block > 0 then
					last_exc_block = exc_block
					exc_block = {}
				end
				block_open = false
			elseif
				string.find(trimmed, "^During handling of the above exception")
				or string.find(trimmed, "^The above exception was the direct cause")
			then
				if #exc_block > 0 then
					last_exc_block = exc_block
					exc_block = {}
				end
				block_open = false
			elseif saw_box_after_tb then
				if block_open or #last_exc_block == 0 then
					table.insert(exc_block, trimmed)
					block_open = true
				end
			else
				if string.match(raw_line, "^%S") ~= nil then
					table.insert(exc_block, trimmed)
					block_open = true
				elseif block_open then
					last_exc_block = exc_block
					exc_block = {}
					block_open = false
				end
			end
		end
	end

	if has_traceback then
		local chosen = if #exc_block > 0 then exc_block else last_exc_block
		if #chosen > 0 then
			return table.concat(chosen, " ")
		end
	end
	return first_non_border
end

function ColabCli.parse_sessions(stdout: string): { SessionRow }
	local clean = ColabCli.strip_update_banner(stdout)
	local list: { SessionRow } = {}
	for line in string.gmatch(clean, "[^\r\n]+") do
		local name, endpoint, hw, shape, variant_rest = string.match(
			line,
			"^%[([^%]]+)%]%s+([^%s|]+)%s*|%s*Hardware:%s*([^|]+)%s*|%s*Shape:%s*([^|]+)%s*|%s*Variant:%s*(.+)$"
		)
		if name and endpoint and hw and shape and variant_rest then
			local clean_name = trim(name)
			local clean_endpoint = trim(endpoint)
			local variant_part, status_part = string.match(variant_rest, "^([^|]+)%s*|%s*Status:%s*(.+)$")
			local variant = trim(variant_part or variant_rest)
			local status: string? = if status_part ~= nil then trim(status_part) else nil
			table.insert(list, {
				name = clean_name,
				endpoint = clean_endpoint,
				hardware = trim(hw),
				shape = trim(shape),
				variant = variant,
				status = status,
				orphaned = clean_name == "?",
			})
		end
	end
	return list
end

function ColabCli.parse_usage(stdout: string): UsageInfo?
	local clean = ColabCli.strip_update_banner(stdout)
	local balance = string.match(clean, "Current balance:%s*([%d%.]+)")
	local rate = string.match(clean, "Usage rate:%s*([%d%.]+/hr)")
	local assignments = string.match(clean, "Active assignments:%s*(%d+)")
	if not balance and not rate and not assignments then
		return nil
	end
	return {
		balance = balance or "?",
		rate = rate or "?/hr",
		assignments = assignments or "?",
	}
end

function ColabCli.classify_error(
	status: number,
	stderr: string,
	stdout: string,
	timed_out: boolean?
): (string, string)
	if timed_out == true then
		return "timeout", "Command timed out waiting for Google Colab"
	end
	local clean_err = ColabCli.strip_update_banner(stderr)
	local clean_out = ColabCli.strip_update_banner(stdout)
	local err_has_content = trim(clean_err) ~= ""
	local primary = if err_has_content then clean_err else clean_out
	local secondary = if err_has_content then clean_out else clean_err
	local detail = ColabCli.extract_error_detail(primary)
	if detail == "" then
		detail = ColabCli.extract_error_detail(secondary)
	end
	if detail == "" then
		detail = "colab exited with status " .. tostring(status)
	end

	-- Check network before auth so SSL/proxy tracebacks referencing oauth modules aren't misclassified.
	local detail_lower = string.lower(detail)
	if matches_any(detail_lower, NETWORK_PATTERNS) then
		return "network", detail
	end
	if matches_any(detail_lower, NO_SESSION_PATTERNS) then
		return "no_session", detail
	end
	if matches_any(detail_lower, AUTH_PATTERNS) then
		return "auth", detail
	end

	local combined = clean_err .. "\n" .. clean_out
	local combined_lower = string.lower(combined)
	local has_tb = string.find(combined_lower, "traceback (most recent call last)", 1, true) ~= nil
	if not has_tb then
		if matches_any(combined_lower, NETWORK_PATTERNS) then
			return "network", detail
		end
		if matches_any(combined_lower, NO_SESSION_PATTERNS) then
			return "no_session", detail
		end
		if matches_any(combined_lower, AUTH_PATTERNS) then
			return "auth", detail
		end
	end
	return "cli_error", detail
end

local function is_proc_failure(res: ProcResult): boolean
	if res.timed_out == true then
		return true
	end
	if res.ok == false then
		return true
	end
	if res.status ~= nil and res.status ~= 0 then
		return true
	end
	return false
end

function ColabCli.diagnose_empty_sessions(sess_res: ProcResult, usage_res: ProcResult?): (string?, string?)
	if is_proc_failure(sess_res) then
		return ColabCli.classify_error(
			sess_res.status or 1,
			sess_res.stderr or "",
			sess_res.stdout or "",
			sess_res.timed_out
		)
	end
	local parsed = ColabCli.parse_sessions(sess_res.stdout or "")
	if #parsed > 0 then
		return nil, nil
	end
	-- google-colab-cli 0.8.0 exits 0 with empty stdout when auth fails and sessions.json is empty.
	if usage_res ~= nil and is_proc_failure(usage_res) then
		return ColabCli.classify_error(
			usage_res.status or 1,
			usage_res.stderr or "",
			usage_res.stdout or "",
			usage_res.timed_out
		)
	end
	return nil, nil
end

function ColabCli.build_exec_args(bin: string, session: string, input_path: string): ({ string }?, string?)
	if bin == "" then
		return nil, "missing colab binary"
	end
	local safe = ColabCli.sanitize_session_name(session)
	if safe == nil then
		return nil, "invalid session name"
	end
	if input_path == "" then
		return nil, "missing input notebook path"
	end
	return { bin, "exec", "-s", safe, "-f", input_path, "--timeout", "0" }, nil
end

function ColabCli.build_sessions_args(bin: string): { string }
	return { bin, "sessions" }
end

function ColabCli.build_usage_args(bin: string): { string }
	return { bin, "usage" }
end

local function is_valid_accelerator(val: any): boolean
	if type(val) ~= "string" then
		return false
	end
	local n = #val
	if n == 0 or n > 32 then
		return false
	end
	return string.match(val, "^[A-Za-z0-9][A-Za-z0-9_%.%-]*$") ~= nil
end

function ColabCli.build_new_args(bin: string, session: string, opts: NewSessionOpts?): ({ string }?, string?)
	if bin == "" then
		return nil, "missing colab binary"
	end
	local safe = ColabCli.sanitize_session_name(session)
	if safe == nil then
		return nil, "invalid session name"
	end
	local args: { string } = { bin, "new", "-s", safe }
	if opts ~= nil then
		if opts.gpu ~= nil and not is_valid_accelerator(opts.gpu) then
			return nil, "Invalid GPU/TPU value"
		end
		if opts.tpu ~= nil and not is_valid_accelerator(opts.tpu) then
			return nil, "Invalid GPU/TPU value"
		end
		if opts.gpu ~= nil then
			table.insert(args, "--gpu")
			table.insert(args, opts.gpu)
		elseif opts.tpu ~= nil then
			table.insert(args, "--tpu")
			table.insert(args, opts.tpu)
		end
		if opts.high_mem then
			table.insert(args, "--high-mem")
		end
	end
	return args, nil
end

function ColabCli.build_stop_args(bin: string, session: string): ({ string }?, string?)
	if bin == "" then
		return nil, "missing colab binary"
	end
	local safe = ColabCli.sanitize_session_name(session)
	if safe == nil then
		return nil, "invalid session name"
	end
	return { bin, "stop", "-s", safe }, nil
end

function ColabCli.build_restart_args(bin: string, session: string): ({ string }?, string?)
	if bin == "" then
		return nil, "missing colab binary"
	end
	local safe = ColabCli.sanitize_session_name(session)
	if safe == nil then
		return nil, "invalid session name"
	end
	return { bin, "restart-kernel", "-s", safe }, nil
end

return ColabCli
