-- Rex port: every call this extension makes to a Rex server, local or remote.
-- Rex is in beta and its API moves; when a call breaks, the fix belongs here.
-- Checked against control API revision 19 (`rex api describe <method>`).

local M = {}

local TERMINAL = "com.superlogical.terminal"
local SHELL_FLAVOR = "com.superlogical.terminal.shell"

---`rex` for the local host, `rex.server(label)` for another.
local function server_of(host)
	if host.is_local then
		return rex
	end
	return rex.server(host.label)
end

local function must_call(host, method, args)
	local result, err = server_of(host).call(method, args or {})
	if result == nil then
		error(method .. " failed on " .. host.label .. ": " .. tostring(err), 0)
	end
	return result
end

-- Block methods, and calls that change a session, are refused (409 "stream is
-- not attached") until the connection has attached to the session, even one it
-- just created. Each connection attaches once per session.
local attached = {}

local function attach(host, session_id)
	local key = host.label .. " " .. session_id
	if attached[key] then
		return
	end
	must_call(host, "session.attach", { session_id = session_id })
	attached[key] = true
end

---Calls a terminal block method. Returns nil when the block can't be asked,
---such as after it closed.
local function terminal_call(host, method, session_id, block_id)
	if not pcall(attach, host, session_id) then
		return nil
	end
	return server_of(host).call(TERMINAL .. "." .. method, {
		session_id = session_id,
		block_id = block_id,
		args = {},
	})
end

---@param host TransferHost
---@return { rex_version: string, api_revision: integer }
function M.server_version(host)
	return must_call(host, "server.version")
end

---The host with this label from the local server's host list.
---@param label string
---@return { label: string, endpoints: string[] }?
function M.find_host(label)
	local result = must_call({ is_local = true, label = "local" }, "hosts.list")
	for _, host in ipairs(result.hosts or {}) do
		if host.label == label then
			return { label = host.label, endpoints = host.endpoints or {} }
		end
	end
	return nil
end

function M.session_label(session_id, source)
	local view = server_of(source).call("session.view", { session_id = session_id })
	return view and view.label
end

-- REX_SESSION is optional. session.list_blocks requires an attachment, but
-- target.resolve can look up pane owners before we know which sessions to attach.
function M.resolve_panes(host, candidates)
	local queries, missing = {}, {}
	for _, item in ipairs(candidates) do
		if not item.rex_session then
			table.insert(queries, item.rex_block)
			table.insert(missing, item)
		end
	end
	if #queries > 0 then
		local reply = must_call(host, "target.resolve", { kinds = { "block" }, queries = queries })
		for i, result in ipairs(reply.results) do
			local target = result.target
			if result.status == "resolved" and target and target.block_id == queries[i] then
				missing[i].rex_session = target.session_id
			end
		end
	end

	local labels = {}
	for _, session in ipairs(must_call(host, "session.list").sessions or {}) do
		labels[session.session_id] = session.label or session.session_id
	end
	return labels
end

function M.source_items(host, candidates)
	local sessions, items = M.resolve_panes(host, candidates), {}
	for _, record in ipairs(candidates) do
		local id = record.rex_session
		local label = sessions[id]
		if label then
			local proc = M.terminal_process(host, id, record.rex_block)
			if proc and proc.foreground_pid == record.pid and not proc.exited then
				local cwd = record.cwd
				if cwd == host.home or cwd:sub(1,#host.home+1) == host.home .. "/" then
					cwd = "~" .. cwd:sub(#host.home+1)
				end
				table.insert(items, {
					id = record.rex_block,
					title = label .. " · " .. cwd,
					subtitle = "Pi " .. record.session_id:sub(-8),
				})
			end
		end
	end
	table.sort(items, function(a,b) return a.title < b.title end)
	return items
end

function M.pick_source(host, candidates)
	local items = M.source_items(host, candidates)
	local prompt = require("worker_prompt")
	local title = "Pi sessions on " .. host.name
	if #items == 0 then title = "No saved live Pi sessions on " .. host.name end
	-- Rex limits a picker to 2,000 rows, including navigation.
	local first, size = 1, 1997
	while true do
		local page = {}
		for i=first, math.min(first+size-1, #items) do table.insert(page, items[i]) end
		if first+size <= #items then table.insert(page, {id="next", title="Next sessions"}) end
		if first > 1 then table.insert(page, {id="previous", title="Previous sessions"}) end
		table.insert(page, {id="back", title="Back to machines"})
		local choice = prompt.pick({title=title, placeholder="Filter by session or folder", items=page})
		if choice == "next" then first = first+size
		elseif choice == "previous" then first = first-size
		else return choice end
	end
end

---Program status records (OSC 7501) of a terminal block.
---@return table[]? records  nil when the block can't be asked
function M.program_status(host, session_id, block_id)
	local result = terminal_call(host, "program_status", session_id, block_id)
	return result and (result.records or {})
end

---What runs in a terminal block: its foreground process ID, and how its program
---exited once it has.
---@return { foreground_pid: integer?, exited: boolean, exit_code: integer? }?
function M.terminal_process(host, session_id, block_id)
	local result = terminal_call(host, "process", session_id, block_id)
	if not result then
		return nil
	end
	local last_exit = result.last_exit
	return {
		foreground_pid = result.foreground and result.foreground.pid,
		exited = last_exit ~= nil,
		exit_code = last_exit and (last_exit.exit_code or last_exit.code),
	}
end

---@return boolean
function M.block_exists(host, session_id, block_id)
	local result = server_of(host).call("session.list_blocks", { session_id = session_id })
	for _, block in ipairs((result and result.blocks) or {}) do
		if block.block_id == block_id then
			return true
		end
	end
	return false
end

---Runs a command in a new tab on a host: in the session with `session_label` when
---there is one, otherwise in a new session with that label. The tab stays open
---after the command exits, so a failure can be read.
---@param host TransferHost
---@param spec { session_label: string, window_label: string, cwd: string, command: string[] }
---@return { session_id: string, window_id: string, block_id: string }
function M.run_in_new_window(host, spec)
	local layout = {
		block = {
			flavor = SHELL_FLAVOR,
			options = {
				cwd = spec.cwd,
				command = spec.command,
				exit = { on_completion = false },
			},
		},
	}

	local sessions = must_call(host, "session.list").sessions or {}
	for _, session in ipairs(sessions) do
		if session.label == spec.session_label then
			attach(host, session.session_id)
			local window = must_call(host, "session.new_window", {
				session_id = session.session_id,
				focus = false,
				window_label = spec.window_label,
				layout = layout,
			})
			return {
				session_id = session.session_id,
				window_id = window.window_id,
				block_id = window.block_ids[1],
			}
		end
	end

	local created = must_call(host, "session.create", {
		label = spec.session_label,
		initial_windows = { { window_label = spec.window_label, layout = layout } },
	})
	local window = created.initial_windows[1]
	return {
		session_id = created.session_id,
		window_id = window.window_id,
		block_id = window.block_ids[1],
	}
end

---Closes a block on a host, ending its program.
function M.close_block(host, session_id, block_id)
	attach(host, session_id)
	local result, err = server_of(host).call("block.close", { session_id = session_id, block_id = block_id })
	if result == nil then
		error("can't close " .. block_id .. " on " .. host.label .. ": " .. tostring(err), 0)
	end
end

return M
