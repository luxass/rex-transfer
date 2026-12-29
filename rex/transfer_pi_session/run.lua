-- The transfer worker, a `rex do` script. The transfer_pi_session action starts
-- it in a floating pane; it can also be run by hand from any Rex terminal on the
-- initiating machine:
--
--   rex do ~/.config/rex/transfer_pi_session/run.lua block_id=<pi pane> host=<label>
--
--   dry_run=true      print the plan and stop
--   keep_source=true  leave the source pane open
--   fresh=true        start over instead of resuming an unfinished transfer
--
-- Running it again after a failure resumes: finished steps are skipped.
-- `rex do` resolves require() beside this script, hence the undotted names.

local journal_module = require("journal")
local plan_module = require("plan")
local runner = require("runner")
local steps_module = require("steps")

local ports = {
	rex = require("ports.rex_port"),
	transport = require("ports.ssh_transport"),
	agent = require("ports.pi_agent"),
	workspaces = {
		git = require("ports.git_workspace"),
		plain = require("ports.plain_workspace"),
	},
}

local function local_hostname()
	local result = rex.exec({ "hostname", "-s" })
	local name = result and result.ok and result.stdout:gsub("%s+", "") or ""
	return name ~= "" and name or "this machine"
end

local env = {
	home = os.getenv("HOME"),
	hostname = local_hostname(),
	platform = rex.exec({"uname", "-s"}).stdout:gsub("%s+", ""),
	timestamp_id = function()
		return os.date("!%Y%m%dT%H%M%SZ") .. "-" .. rex.exec({"sh","-c","od -An -N8 -tx1 /dev/urandom"}).stdout:gsub("%s+", "")
	end,
	now = function()
		return os.date("!%Y-%m-%dT%H:%M:%SZ")
	end,
	sleep = rex.sleep,
	log = function(message)
		print("  " .. message)
	end,
}

local function stop_with_error(message)
	print("Error: " .. message)
	rex.stop(1)
end

local function main()
	local args = rex.args
	local pull = args.pull == true
	local remote = plan_module.resolve_remote(ports, assert(args.host, "host is required"))
	local source = pull and remote or { is_local = true, label = "local", home = env.home }
	local target_label = pull and "local" or remote.label
	local block_id = args.block_id
	if pull and not block_id then
		block_id = ports.rex.pick_source(remote, ports.agent.candidates(remote))
		if not block_id then return end
	end
	if type(block_id) ~= "string" or type(target_label) ~= "string" then
		stop_with_error("usage: rex do run.lua block_id=<pi pane> host=<rex host label>")
	end

	local session, locate_err = ports.agent.locate_session(block_id, source)
	if not session then
		stop_with_error(locate_err)
	end

	local journal_store = journal_module.new(journal_module.real_fs(), rex.json, env.now)
	local journal = not args.fresh and journal_store.find_resumable(session.id, block_id, target_label, source.label) or nil

	if journal then
		local saved = pull and journal.plan.source or journal.plan.target
		if saved.home ~= remote.home or saved.ssh.dest ~= remote.ssh.dest or saved.ssh.port ~= remote.ssh.port then
			stop_with_error("SSH endpoint changed; review and use fresh=true")
		end
		print("Resuming transfer " .. journal.plan.transfer_id .. " (fresh=true starts over)")
	else
		local planned, plan = pcall(plan_module.build_plan, ports, env, {
			block_id = block_id,
			session_id = session.rex_session_id or rex.session_id,
			remote = remote,
			pull = pull,
			root = args.root,
			interactive = not args.dry_run and not args.confirm,
			target_label = target_label,
			keep_source = args.keep_source == true,
		})
		if not planned then
			stop_with_error(tostring(plan))
		end
		journal = { plan = plan }
	end
	local preview = journal.plan
	for _, line in ipairs(plan_module.describe_plan(preview)) do print(line) end
	print("Includes the transcript and untracked files. Review sensitive data and destination permissions.")
	if args.dry_run then return end
	if args.confirm ~= true then
		local choice = rex.ui.pick({
			title = "Transfer conversation and workspace?",
			items = {
				{ id = "cancel", title = "Cancel" },
				{ id = "yes", title = preview.source.label .. " → " .. preview.target.label,
				  subtitle = preview.target_root },
			},
		})
		if choice ~= "yes" then return end
	end
	if not journal.outputs then
		journal = journal_store.create(preview)
	elseif journal.steps.start_agent and not journal.outputs.start_agent then
		stop_with_error("Previous launch outcome unknown. Inspect the destination before retrying with fresh=true.")
	end
	print("")

	local ok, failed_step = runner.run_steps(
		steps_module.build_steps(ports, env),
		journal,
		journal_store,
		function(event, step, message)
			if event == "start" then
				print("- " .. step.title)
			elseif event == "skip" then
				print("- " .. step.title .. " (already done)")
			elseif event == "fail" then
				print("")
				print("Failed at " .. step.name .. ": " .. tostring(message))
			end
		end
	)

	local plan = journal.plan
	if not ok then
		print("Run the transfer again to resume from " .. tostring(failed_step) .. ".")
		print("Journal: " .. journal_module.JOURNAL_DIR .. "/" .. plan.transfer_id .. ".json")
		rex.stop(1)
	end

	print("")
	print("Transferred to " .. plan.target.label .. ":" .. plan.target_cwd)
	local handover = journal.outputs.handover or {}
	if not handover.shown then
		print('Open the "' .. plan.session_label .. '" session on ' .. plan.target.label .. " to continue.")
	end
	if not handover.closed then
		print("The source pane was left open.")
	end
end

main()
