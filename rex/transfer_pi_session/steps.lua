-- The ordered steps of a transfer. Each step has a `done` probe that looks at the
-- world (not at the journal's say-so), so a rerun skips what already happened.
-- Only `handover` touches the source, and it is last but one.
--
--   quiesce -> snapshot_workspace -> ship_workspace -> ship_transcript
--     -> restore_workspace -> start_agent -> verify_agent -> handover -> cleanup

local shell = require("shell")
local paths = require("path_map")

local M = {}

local VERIFY_TIMEOUT_SECONDS = 90
local VERIFY_POLL_SECONDS = 1

local function fail(message)
	error(message, 0)
end

---@param ports table  { rex, transport, agent, workspaces }
---@param env table    { sleep(seconds), log(message) }
---@return TransferStep[]
function M.build_steps(ports, env, move)
	local rex_port, transport, agent = ports.rex, ports.transport, ports.agent

	local function workspace_of(plan)
		return ports.workspaces[plan.workspace.kind]
	end

	local function source_at_rest(plan)
		local records = rex_port.program_status(plan.source, plan.session.rex_session_id, plan.session.block_id)
		return agent.is_at_rest(records)
	end

	---Whether the source session is still exactly what was captured.
	local function source_unchanged(plan, captured)
		local current = agent.locate_session(plan.session.block_id, plan.source)
		local process = rex_port.terminal_process(plan.source, plan.session.rex_session_id, plan.session.block_id)
		return captured ~= nil and current and current.id == plan.session.id and current.pid == plan.session.pid
			and current.rex_session_id == plan.session.rex_session_id and process and process.foreground_pid == current.pid
			and agent.transcript_size(plan.session.file, plan.source) == captured.transcript_bytes
			and transport.file_sha256(plan.source, plan.session.file) == captured.transcript_sha256
			and (source_at_rest(plan))
	end

	---Whether the tab pi was started in on the target still exists with pi not exited.
	local function agent_tab_is_alive(plan, started)
		if not started or not rex_port.block_exists(plan.target, started.session_id, started.block_id) then
			return false
		end
		local process = rex_port.terminal_process(plan.target, started.session_id, started.block_id)
		return process ~= nil and not process.exited
	end

	local function verified(plan, started)
		if not agent.is_at_rest(rex_port.program_status(plan.target, started.session_id, started.block_id)) then return false end
		local session = agent.locate_session(started.block_id, plan.target)
		local process = rex_port.terminal_process(plan.target, started.session_id, started.block_id)
		return session and session.id ~= plan.session.id and session.cwd == plan.target_cwd
			and session.file ~= plan.target_transcript
			and session.rex_session_id == started.session_id and process and process.foreground_pid == session.pid
	end

	local steps = {}

	-- The transcript and the working tree must be captured while pi is at rest, or
	-- the transcript could describe edits the snapshot doesn't have.
	table.insert(steps, {
		name = "quiesce",
		title = "Wait for pi to be at rest",
		done = function(plan, out)
			return source_unchanged(plan, out.quiesce)
		end,
		run = function(plan, out)
			if out.quiesce then fail("Source changed during transfer; review it before starting again") end
			if not source_at_rest(plan) then fail("Pi became busy; wait until it is idle") end
			local bytes = agent.transcript_size(plan.session.file, plan.source)
			local digest = transport.file_sha256(plan.source, plan.session.file)
			if not bytes or not digest then
				fail("can't read the session file " .. plan.session.file)
			end
			if agent.transcript_size(plan.session.file, plan.source) ~= bytes then
				fail("the session file changed while it was being read; try again")
			end
			return { transcript_bytes = bytes, transcript_sha256 = digest }
		end,
	})

	table.insert(steps, {
		name = "snapshot_workspace",
		title = "Snapshot the working tree",
		done = function(plan, out)
			return workspace_of(plan).is_snapshot_current(transport, plan, out.snapshot_workspace)
		end,
		run = function(plan, out)
			if out.snapshot_workspace then fail("Workspace changed since capture; do not resume this snapshot") end
			return workspace_of(plan).snapshot(transport, plan)
		end,
	})

	table.insert(steps, {
		name = "ship_workspace",
		title = "Copy the working tree",
		done = function(plan, out)
			return workspace_of(plan).is_shipped(transport, plan, out.snapshot_workspace)
		end,
		run = function(plan, out)
			workspace_of(plan).ship(transport, plan, out.snapshot_workspace)
		end,
	})

	table.insert(steps, {
		name = "ship_transcript",
		title = "Copy the session transcript",
		done = function(plan, out)
			return transport.file_sha256(plan.target, plan.target_transcript) == out.quiesce.transcript_sha256
		end,
		run = function(plan, out)
			transport.must_run_script(
				plan.target,
				shell.script(
					{ FILE = plan.target_transcript },
					{ "FILE" },
					[[
dir=$(dirname "$FILE")
umask 077
mkdir -p "$dir"
[ ! -L "$dir" ] && [ ! -L "$FILE" ] || exit 1
chmod 700 "$dir"
]]
				),
				"preparing the transcript directory"
			)
			transport.copy_file(plan.source, plan.target, plan.session.file, plan.target_transcript)
			if transport.file_sha256(plan.target, plan.target_transcript) ~= out.quiesce.transcript_sha256 then
				fail("the transcript copy on " .. plan.target.label .. " doesn't match the original")
			end
		end,
	})

	table.insert(steps, {
		name = "restore_workspace",
		title = "Restore the working tree on the target",
		done = function(plan, out)
			if not plan.workspace then
				if not out.restore_workspace then return false end
				local probe = transport.run_script(plan.target, shell.script({DIR=plan.target_root}, {"DIR"},
					'[ -d "$DIR" ] && [ ! -L "$DIR" ] && [ "$(cd -P "$DIR" && pwd)" = "$DIR" ]'))
				assert(probe.ok, "Conversation folder missing or changed")
				return true
			end
			return workspace_of(plan).is_restored(transport, plan, out.snapshot_workspace)
		end,
		run = function(plan, out)
			if out.restore_workspace then fail("Destination changed after restore") end
			if not plan.workspace then return paths.reserve(transport, plan) end
			workspace_of(plan).restore(transport, plan, out.snapshot_workspace)
		end,
	})

	table.insert(steps, {
		name = "start_agent",
		title = "Start pi on the target",
		done = function(plan, out)
			return agent_tab_is_alive(plan, out.start_agent)
		end,
		run = function(plan, out)
			if not plan.target_pi_path then
				fail("Missing verified Pi executable")
			end
			if out.start_agent then fail("Previous target changed; inspect it before starting a fresh transfer") end
			if not source_unchanged(plan, out.quiesce) then fail("Source changed before Pi launch") end
			return rex_port.run_in_new_window(plan.target, {
				session_label = plan.session_label,
				window_label = agent.AGENT_NAME,
				cwd = plan.target_cwd,
				command = agent.resume_command(plan.target_pi_path, plan.target_transcript, plan.note),
			})
		end,
	})

	table.insert(steps, {
		name = "verify_agent",
		title = "Check pi is running on the target",
		done = function(plan, out)
			local started = out.start_agent
			return verified(plan, started)
		end,
		run = function(plan, out)
			local started = out.start_agent
			local where = 'the "' .. plan.session_label .. '" session on ' .. plan.target.label
			local waited = 0
			while waited < VERIFY_TIMEOUT_SECONDS do
				if verified(plan, started) then
					return {}
				end
				local process = rex_port.terminal_process(plan.target, started.session_id, started.block_id)
				if process and process.exited then
					fail(
						"pi exited on the target (code "
							.. tostring(process.exit_code)
							.. "). Its tab is still open in "
							.. where
							.. "; this session is untouched."
					)
				end
				env.sleep(VERIFY_POLL_SECONDS)
				waited = waited + VERIFY_POLL_SECONDS
			end
			fail(
				"pi didn't report in within "
					.. VERIFY_TIMEOUT_SECONDS
					.. "s. Look at its tab in "
					.. where
					.. " (it may be waiting for a login); this session is untouched."
			)
		end,
	})

	-- The only step that changes the source. Everything before it can be abandoned.
	table.insert(steps, {
		name = "handover",
		title = "Hand over to the target",
		done = function(_, out)
			return out.handover ~= nil
		end,
		run = function(plan, out)
			-- With keep_source the two copies are meant to go their own ways.
			if not plan.keep_source and (not verified(plan, out.start_agent)
				or (plan.workspace and not workspace_of(plan).is_snapshot_current(transport, plan, out.snapshot_workspace))
				or not source_unchanged(plan, out.quiesce)) then
				fail(
					"this session changed after it was captured, so the copy on "
						.. plan.target.label
						.. " is behind it. Both are left running; close the one you don't want."
				)
			end
			local closed = false
			if not plan.keep_source then
				rex_port.close_block(plan.source, plan.session.rex_session_id, plan.session.block_id)
				closed = true
			end
			return { closed = closed }
		end,
	})

	table.insert(steps, {
		name = "cleanup",
		title = "Clean up",
		done = function(_, out)
			return out.cleanup ~= nil
		end,
		run = function(plan)
			if plan.workspace then workspace_of(plan).cleanup(transport, plan) end
			return {}
		end,
	})

	if move and not move.workspace then
		local conversation = {}
		for _, step in ipairs(steps) do
			if step.name == "restore_workspace" then step.title = "Create the conversation folder" end
			if step.name ~= "snapshot_workspace" and step.name ~= "ship_workspace" and step.name ~= "cleanup" then
				table.insert(conversation, step)
			end
		end
		return conversation
	end
	return steps
end

return M
