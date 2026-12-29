local path_map = require("path_map")
local prompt = require("worker_prompt")
local shell = require("shell")
local M = {}

local FOREGROUND_CHECK_ATTEMPTS = 6
local FOREGROUND_CHECK_INTERVAL_SECONDS = 0.5

local function fail(message)
	error(message, 0)
end

---The pane's foreground process must be the pi that wrote the sidecar. Otherwise
---the sidecar is stale (pi was killed) or pi is running something in the foreground.
local function check_sidecar_is_live(ports, env, source, session)
	local foreground_pid
	for _ = 1, FOREGROUND_CHECK_ATTEMPTS do
		local process = ports.rex.terminal_process(source, session.rex_session_id, session.block_id)
		foreground_pid = process and process.foreground_pid
		if foreground_pid == session.pid and not process.exited then
			return
		end
		-- The command that asked for the transfer may still be exiting.
		env.sleep(FOREGROUND_CHECK_INTERVAL_SECONDS)
	end
	fail(
		"pi (pid "
			.. tostring(session.pid)
			.. ") is not the foreground program in this pane (foreground pid "
			.. tostring(foreground_pid)
			.. "). The sidecar is stale, or pi is running a command."
	)
end

function M.resolve_remote(ports, label)
	if label == "local" then fail("choose a remote SSH host") end
	local host = ports.rex.find_host(label)
	if not host then
		fail('no Rex host labeled "' .. label .. '"; see `rex hosts`')
	end
	local ssh
	for _, endpoint in ipairs(host.endpoints) do
		ssh = ports.transport.parse_ssh_endpoint(endpoint)
		if ssh then
			break
		end
	end
	if not ssh then
		fail('host "' .. label .. '" has no ssh:// endpoint; files can only be copied over ssh')
	end

	local target = { label = label, is_local = false, ssh = ssh, home = "", name = label }
	-- Both ways in must work: Rex (to start pi there) and ssh (to copy to it).
	ports.rex.server_version(target)
	local out = ports.transport.must_run_script(
		target,
		shell.script({}, {}, [[
echo "home=$HOME"
echo "platform=$(uname -s)"
echo "name=$(hostname -s 2>/dev/null || hostname)"
]]),
		"connecting over ssh",
		{ timeout = 30 }
	)
	local info = shell.parse_key_values(out)
	if not info.home or info.home:sub(1,1) ~= "/" or info.home:find("%c") or info.home:find("/%.%./") then
		fail("couldn't read the home directory on " .. label)
	end
	target.home = info.home
	target.platform = info.platform
	target.name = (info.name and info.name ~= "" and not info.name:find("%c")) and info.name or label
	assert(target.platform and not target.platform:find("%c"), "Cannot identify platform on " .. label)
	return target
end


local function choose_workspace(ports, source, cwd, override)
	local git = ports.workspaces.git
	local function inspect(path)
		local workspace = git.inspect_source(ports.transport, source, path)
		if workspace then
			workspace.root = path_map.project(ports.transport, source, workspace.root)
		end
		return workspace
	end
	if cwd ~= source.home then
		local workspace = inspect(path_map.project(ports.transport, source, cwd))
		if workspace then return workspace end
	end
	local choice = override or prompt.input({
		title = "Project on " .. source.name,
		placeholder = "~/dev/project or Enter for conversation only",
		confirm = "Continue",
	}, true)
	if not choice then rex.stop(0) end
	if choice == "" then return nil end
	local path = path_map.project(ports.transport, source, choice)
	return inspect(path) or ports.workspaces.plain.inspect_source(ports.transport, source, path)
end

local function check_pi(ports, source, target, session)
	local header, err = ports.agent.read_session_header(session.file, source)
	if not header then fail(err) end
	assert(header.id == session.id, "Pi session changed; pick it again")
	assert((header.version or 0) <= ports.agent.SUPPORTED_SESSION_VERSION, "Unsupported Pi session version")
	local records = ports.rex.program_status(source, session.rex_session_id, session.block_id)
	local idle, state = ports.agent.is_at_rest(records)
	if not idle then
		local reason = state == "working" and "Pi is still working" or "Pi is busy or unavailable (" .. tostring(state) .. ")"
		fail(reason .. " on " .. source.name .. ". Wait for Pi to finish, then try again.")
	end
	local from = ports.agent.probe_pi_installation(ports.transport, source)
	local to = ports.agent.probe_pi_installation(ports.transport, target)
	assert(from and to, "Pi must be installed on both hosts")
	assert(ports.agent.compare_versions(to.version, from.version) >= 0,
		"Destination Pi " .. to.version .. " is older than source " .. from.version)
	return to.path
end

function M.build_plan(ports, env, input)
	local source, target = input.source, input.target
	assert(source.is_local ~= target.is_local, "Exactly one host must be local")
	local session, err = ports.agent.locate_session(input.block_id, source)
	if not session then fail(err) end
	check_sidecar_is_live(ports, env, source, session)
	local pi_path = check_pi(ports, source, target, session)
	local label = ports.rex.session_label(session.rex_session_id, source) or "Pi"
	local id = env.timestamp_id()
	return {
		transfer_id = id, created_at = env.now(), source = source, target = target,
		session = session, session_label = label:gsub("%c", " "),
		workspace = choose_workspace(ports, source, session.cwd),
		target_transcript = target.home .. "/.local/state/pi-transfer/transcripts/" .. id .. ".jsonl",
		target_pi_path = pi_path, ref = "refs/pi-transfer/" .. id, keep_source = false,
	}
end

local function note(plan)
	local scope = plan.workspace and ("Project " .. plan.workspace.root .. " is now " .. plan.target_root .. ".")
		or "Conversation only. No project files moved."
	return table.concat({
		"Moved from " .. plan.source.name .. " (" .. plan.source.platform .. ") to " ..
			plan.target.name .. " (" .. plan.target.platform .. ").",
		"Pi started in " .. plan.session.cwd .. ". Now in " .. plan.target_cwd .. ".",
		scope, "Earlier tool results describe the source. No processes moved. Verify local state before continuing.",
	}, " ")
end

-- Editing the path invalidates the whole destination preview, including any
-- branch decision. Keep source selection fixed until the operator cancels.
function M.destination(ports, plan, edited)
	local workspace, target = plan.workspace, plan.target
	local root = edited and path_map.absolute(edited, target.home) or path_map.suggest(plan)
	local alternate = path_map.available(ports.transport, target, root, workspace and "-import" or "")
	plan.git_preview, plan.notice, plan.warnings = nil, nil, nil
	plan.target_root = root
	if workspace and workspace.kind == "git" then
		local preview, reason = ports.workspaces.git.preview(ports.transport, plan)
		if not preview and alternate ~= root then
			plan.notice = root .. ": " .. tostring(reason)
			plan.target_root = alternate
			preview, reason = ports.workspaces.git.preview(ports.transport, plan)
		end
		if not preview then fail(reason) end
		plan.git_preview = preview
	else
		plan.target_root = alternate
		if workspace then
			local problems = ports.workspaces.plain.check_target(ports.transport, plan)
			if #problems > 0 then fail(table.concat(problems, "; ")) end
		end
	end
	plan.target_cwd = path_map.join_prefix(plan.target_root, workspace and workspace.prefix)
	plan.note = note(plan)
end

function M.describe_plan(plan)
	local ws = plan.workspace
	local lines = {
		plan.session_label .. " · " .. plan.source.name .. " → " .. plan.target.name,
		ws and ("Conversation + " .. ws.kind .. ": " .. ws.root) or "Conversation only · no project files",
		"Open in " .. plan.target_cwd,
	}
	if plan.notice then table.insert(lines, "Alternate folder: " .. plan.notice) end
	if ws and ws.branch then table.insert(lines, "Source branch: " .. ws.branch) end
	for _, warning in ipairs(plan.warnings or {}) do table.insert(lines, warning) end
	for _, line in ipairs(plan.git_preview and plan.git_preview.lines or {}) do table.insert(lines, line) end
	table.insert(lines, plan.keep_source and "Keep original pane open" or "Close original pane only after verifying the fork")
	return lines
end

function M.confirm(ports, plan, resume)
	if not resume then M.destination(ports, plan) end
	while true do
		local lines = M.describe_plan(plan)
		for _, line in ipairs(lines) do print(line:gsub("%c", " ") .. "") end
		local items = {{id="cancel", title="Cancel", subtitle=lines[2]}}
		if plan.notice then
			table.insert(items, {id="details", title="Why use another folder?", subtitle=plan.notice})
		end
		if not plan.notice and plan.git_preview and plan.git_preview.reuse then
			table.insert(items, {id="details", title="Review Git changes", subtitle=plan.git_preview.lines[1]})
		end
		if not resume then
			table.insert(items, {id="project", title="Change source project", subtitle=plan.workspace and plan.workspace.root or "Conversation only"})
			table.insert(items, {id="edit", title="Edit destination folder", subtitle=plan.target_root})
			table.insert(items, {id="keep", title=plan.keep_source and "Close source after verification" or "Keep source open"})
		end
		local action = plan.git_preview and plan.git_preview.action or "Move"
		table.insert(items, {id="move", title=resume and "Resume verified plan" or action, subtitle=plan.target_cwd})
		local answer = prompt.pick({title=lines[1], placeholder="Review the transfer before moving", items=items})
		if answer == "move" then return true end
		if answer == "details" then
			local details = {{id="back", title="Back to preview"}}
			for i, line in ipairs(lines) do
				table.insert(details, {id="line-" .. i, title=line})
			end
			if not prompt.pick({title="Transfer details", items=details}) then return false end
		elseif answer == "keep" then
			plan.keep_source = not plan.keep_source
		elseif answer == "project" then
			local path = prompt.input({title="Project on " .. plan.source.name,
				placeholder="~/dev/project or Enter for conversation only", confirm="Preview project"}, true)
			if path then
				-- The selected project may differ from the checkout where Pi started.
				plan.workspace = choose_workspace(ports, plan.source, plan.source.home, path)
				M.destination(ports, plan)
			end
		elseif answer == "edit" then
			local edited = prompt.input({title="Destination on " .. plan.target.name, value=plan.target_root, confirm="Preview destination"})
			if edited then
				local candidate = {}
				for key, value in pairs(plan) do candidate[key] = value end
				local ok, problem = pcall(M.destination, ports, candidate, edited)
				if ok then
					for _, key in ipairs({"target_root","target_cwd","git_preview","warnings","notice","note"}) do
						plan[key] = candidate[key]
					end
				else
					print("Cannot use that destination: " .. tostring(problem):gsub("%c", " "))
				end
			end
		else
			return false
		end
	end
end

return M
