-- The palette can preselect a pane. Recheck its identity in the worker.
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

local native = os.getenv("REX_TRANSFER_NATIVE") == "1"
local function main()
	for key, value in pairs(rex.args) do
		assert((key == "source" or key == "approved") and type(value) == "string", "Invalid transfer argument")
	end
	-- A CLI script can run locally while rex.call targets another server (-S).
	-- Never mix local filesystem access with another server's pane identities.
	local bin = os.getenv("REX_BIN_DIR")
	local info = rex.exec({bin and (bin .. "/rex") or "rex", "whoami", "--json"}, {timeout=5})
	local identity = info and info.ok and rex.json.decode(info.stdout)
	assert(identity and identity.instance_id and identity.instance_id == rex.call("server.status").instance_id,
		"Start the transfer on the Rex host running this worker")
	local here = {label="local", name=env.hostname, home=env.home, platform=env.platform, is_local=true}
	local journal_store = journal_module.new(journal_module.real_fs(), rex.json, env.now)
	local selection, journal
	if rex.args.approved then
		assert(not native and not rex.args.source and rex.args.approved:match("^%d+T%d+Z%-%x+$"), "Invalid plan ID")
		journal = assert(journal_store.load(rex.args.approved), "Missing transfer plan")
		assert((journal.status == "running" or journal.status == "failed") and journal.plan.transfer_id == rex.args.approved, "Transfer is no longer active")
		local plan = journal.plan
		selection = {
			source=plan.source.is_local and here or plan_module.resolve_remote(ports, plan.source.label),
			target=plan.target.is_local and here or plan_module.resolve_remote(ports, plan.target.label),
			block_id=plan.session.block_id,
		}
	else
		selection = require("selection").choose(here, ports, plan_module.resolve_remote, rex.args)
	end
	if not selection then return end
	local source, target, block_id = selection.source, selection.target, selection.block_id
	assert(source.is_local ~= target.is_local, "Exactly one host must be local")
	local session, locate_err = ports.agent.locate_session(block_id, source)
	if not session then error(locate_err, 0) end
	journal = journal or journal_store.find_resumable(session.id, block_id, target.label, source.label)
	if journal then
		local plan = journal.plan
		assert(session.id == plan.session.id and session.pid == plan.session.pid, "Selected Pi session changed")
		assert(plan.source.is_local == source.is_local and plan.target.is_local == target.is_local,
			"Cannot resume on a different pair of machines")
		for _, host in ipairs({source, target}) do
			local previous = host == source and plan.source or plan.target
			assert(previous.home == host.home and previous.name == host.name and
				(host.is_local or (previous.ssh.dest == host.ssh.dest and previous.ssh.port == host.ssh.port)),
				"Endpoint changed since preview")
		end
		if journal.steps.start_agent and not journal.outputs.start_agent then
			error("Previous launch outcome unknown. Inspect the destination before starting again.", 0)
		end
		if not rex.args.approved and not journal.steps.start_agent then
			local decision = require("worker_prompt").pick({
				title="Unfinished transfer · " .. plan.session_label,
				items={
					{id="resume", title="Review previous move", subtitle=plan.target_root},
					{id="discard", title="Forget this plan and stop", subtitle="Leaves both checkouts unchanged. Start again from the palette."},
					{id="cancel", title="Cancel"},
				},
			})
			if decision == "discard" then
				journal_store.set_status(journal, "abandoned")
				return
			end
			if decision ~= "resume" then return end
			print("Resuming transfer " .. plan.transfer_id)
		end
		if not rex.args.approved and not plan_module.confirm(ports, plan, true) then return end
	else
		local plan = plan_module.build_plan(ports, env, selection)
		if not plan_module.confirm(ports, plan) then return end
		journal = journal_store.create(plan)
	end

	if native then
		local opened, message = rex.invoke("transfer_pi_session", {prompt={kind="execute", id=journal.plan.transfer_id}})
		assert(opened, message)
		return
	end
	local ok, failed_step = runner.run_steps(
		steps_module.build_steps(ports, env, journal.plan),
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
	print("Transferred to " .. plan.target.name .. ":" .. plan.target_cwd)
	local handover = journal.outputs.handover or {}
	print('Open the "' .. plan.session_label .. '" session on ' .. plan.target.name .. " to continue.")
	if not handover.closed then
		print("The source pane was left open.")
	end
end

if native then
	local ok, message = pcall(main)
	if not ok then
		local reason = tostring(message):gsub("^.-%.lua:%d+: ", ""):gsub("%c", " ")
		rex.invoke("transfer_pi_session", {prompt={kind="pick", spec={
			title=reason:sub(1,160),
			items={{id="close", title="Close", subtitle=reason:sub(161,460)}},
		}}})
	end
else
	main()
end
