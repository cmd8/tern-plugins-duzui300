--!strict
local active = false
type Complete = (WindowCx?, string?, string?) -> ()

-- One native executable serves the interactive panel and the offscreen
-- renderer. Preview calls never activate the app or block opening the panel.
local function invoke(cx: WindowCx, request: any, mode: string?, done: Complete)
	local hash = tern.sha256(tern.fs.read("native/Editor.swift") .. tern.fs.read("native/main.swift"))
	local binary = tern.plugin.data .. "/editor-" .. hash
	local input = tern.json.encode(request)
	local function run(window: WindowCx, args: {string}, stdin: string?, timeout: number?, success: (WindowCx, string) -> ())
		local ok, err = pcall(function()
			tern.process.run(args, {stdin = stdin, timeout_ms = timeout}, function(result, current)
				if not current or result.status ~= 0 then
					done(current, nil, result.stderr:sub(1, 260))
					return
				end
				success(current, result.stdout)
			end)
		end)
		if not ok then done(window, nil, tostring(err)) end
	end
	local function launch(window: WindowCx)
		local args = if mode then {binary, mode} else {binary}
		run(window, args, input, if mode then 5000 else nil, function(current, output)
			done(current, output, nil)
		end)
	end
	if tern.fs.exists(binary) then
		launch(cx)
	else
		if not mode then cx:toast("info", "Preparing the tab editor…", "The first build needs Apple’s command line tools.") end
		run(cx, {"/usr/bin/swiftc", "native/Editor.swift", "native/main.swift", "-o", binary}, nil, 30000, launch)
	end
end

local function open(cx: WindowCx, request: any, finish: (WindowCx, any) -> ())
	assert(not active, "The editor is already open")
	active = true
	local ok, err = pcall(invoke, cx, request, nil, function(current: WindowCx?, answer: string?, reason: string?)
		active = false
		if not current then return end
		if not answer then
			current:toast("error", "Tab appearance editor failed", reason or "")
			return
		end
		local success, why = pcall(function()
			finish(current, if answer == "" then nil else tern.json.decode(answer))
		end)
		if not success then current:toast("error", "Couldn’t edit tab appearance", tostring(why)) end
	end)
	if not ok then
		active = false
		error(tostring(err))
	end
end

local function preview(cx: WindowCx, request: any, finish: (string?) -> ())
	invoke(cx, request, "--preview", function(_, png) finish(png) end)
end

local function contrast(cx: WindowCx, images: {any}, finish: (any) -> ())
	invoke(cx, images, "--contrast", function(_, output)
		if output then finish(tern.json.decode(output)) end
	end)
end

return {open = open, preview = preview, contrast = contrast, busy = function() return active end}
