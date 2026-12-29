-- Native preparation runs without a pane. Open the floating layer only for
-- a confirmed transfer or a client without native UI.
local WORKER_SCRIPT = os.getenv("HOME") .. "/.config/rex/transfer_pi_session/run.lua"
local SHELL_FLAVOR = "com.superlogical.terminal.shell"
-- x, y, width, height as fractions of the window.
local WORKER_PANE_BOUNDS = { 0.15, 0.2, 0.7, 0.6 }

-- sh: runs the worker; a failure stays on screen until Enter, a success for a moment.
local WORKER_WRAPPER = [[
saved=$(stty -g 2>/dev/null)
if [ -n "$saved" ] && stty -icanon -isig -echo min 1 time 0; then
  trap 'stty "$saved"' EXIT
  export REX_TRANSFER_KEYS=1
fi
"$@"
code=$?
if [ -n "$saved" ]; then stty "$saved"; fi
if [ "$code" -ne 0 ]; then
  printf '\nPress Enter to close. '
  read -r _
else
  sleep 3
fi
]]

-- Actions run in the server's environment, which may not have rex on PATH.
local function rex_cli_path()
	local bin_dir = os.getenv("REX_BIN_DIR")
	if bin_dir and bin_dir ~= "" then
		return bin_dir .. "/rex"
	end
	-- The macOS app's configuration process does not inherit the login
	-- shell's PATH or the REX_BIN_DIR exported into terminal panes.
	local bundled = os.getenv("HOME") .. "/Library/Application Support/com.superlogical.rex/"
		.. "RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
	local exists = rex.exec({"/bin/test", "-x", bundled})
	if exists and exists.ok then return bundled end
	return "rex"
end

local function fail(message)
	error("transfer pi session: " .. message, 0)
end

-- Scripts cannot show UI directly. rex.invoke routes one question back
-- through this action so SSH discovery and Git checks stay outside its timeout.
local function open_worker(ctx, options)
	local command = {"sh", "-c", WORKER_WRAPPER, "transfer-pi-session", rex_cli_path(),
		"--timeout", "6m", "do", WORKER_SCRIPT}
	if options then
		table.insert(command, "--args")
		table.insert(command, rex.json.encode(options))
	end
	local layer, err = rex.session.new_layer({
		window_id = ctx.window_id,
		bounds = WORKER_PANE_BOUNDS,
		focus = true,
		layout = rex.layout.block({flavor=SHELL_FLAVOR, options={command=command}}),
	})
	if not layer then fail("Cannot open transfer pane: " .. tostring(err)) end
	return {opened=true}
end

local function ask(request)
	local answer, reason, detail
	if request.kind == "pick" then
		answer, reason, detail = rex.ui.pick(request.spec)
	elseif request.kind == "input" then
		answer, reason, detail = rex.ui.input(request.spec)
	else
		fail("Unknown worker prompt")
	end
	return {answer=answer, reason=reason, detail=detail}
end

rex.action({
	name = "transfer_pi_session",
	title = "Transfer Pi Session…",
	description = "Pick a source machine, then a saved Pi conversation",
	category = "Agents",
	args = {prompt="object?"},
	run = function(ctx, args)
		if args and args.prompt then
			-- Rex revision 41 reports a CLI script invocation as "api".
			if (ctx.origin ~= "script" and ctx.origin ~= "api") or (ctx.server and ctx.server ~= "") or not ctx.block_id then
				fail("A transfer prompt requires a local worker pane")
			end
			if args.prompt.kind == "execute" then
				return open_worker(ctx, {approved=args.prompt.id})
			end
			if args.prompt.kind == "fallback" then
				return open_worker(ctx, {source=args.prompt.source})
			end
			return ask(args.prompt)
		end
		-- new_layer follows ctx.server. Never start the transfer worker or
		-- disclose the local host selection inside a remote window.
		if (ctx.server and ctx.server ~= "") or not ctx.session_id then
			fail("Open the palette in a local Rex window, then choose the source machine")
		end
		local machines = {{id="local", title="This machine"}}
		for _, label in ipairs(rex.servers()) do
			if label ~= "local" then table.insert(machines, {id=label, title=label}) end
		end
		local source, reason = rex.ui.pick({title="Move from which machine?", placeholder="Filter machines", items=machines})
		if not source and reason ~= "unsupported" and reason ~= "no_client" then return end
		if not source then return open_worker(ctx) end
		local cli = rex_cli_path()
		local command = {cli, "--timeout", "6m", "do", "--session", ctx.session_id}
		if ctx.block_id then
			table.insert(command, "--block")
			table.insert(command, ctx.block_id)
		end
		table.insert(command, WORKER_SCRIPT)
		table.insert(command, "--args")
		table.insert(command, rex.json.encode({source=source}))
		local process, err = rex.exec.start(command, {
			detach=true, stdout=false, stderr=false,
			env={REX_TRANSFER_NATIVE="1", REX_TRANSFER_KEYS=false, REX_BIN_DIR=cli:match("^(.+)/rex$")},
		})
		if not process then fail("Cannot start the picker: " .. tostring(err)) end
	end,
})
