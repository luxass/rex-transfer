-- Exercise the real worker, but keep sessions, journals and transcripts in the run's private roots.
local here = assert(package.path:match("([^;]*/tests)/%?%.lua"))
package.path = here .. "/../?.lua;" .. package.path
local args = rex.args
local base, remote = args.base, args.remote
assert(base:match("/rex%-trial%-%x+$") and remote:match("/rex%-trial%-%x+$"))
local planner = require("plan")
local rex_port = require("ports.rex_port")
local transport = require("ports.ssh_transport")
local agent = require("ports.pi_agent")
local ports = {rex=rex_port, transport=transport}
if args.plain then
	local away = planner.resolve_remote(ports, args.host)
	local local_host = {is_local=true, label="local",home=os.getenv("HOME")}
	local workspace = require("ports.plain_workspace")
	local source = args.pull and away or local_host
	local target = args.pull and local_host or away
	local plan = {
		source=source, target=target, transfer_id="trial",
		workspace=workspace.inspect_source(transport,source,args.pull and remote .. "/plain" or base .. "/plain"),
		target_root=args.pull and base .. "/returned" or remote .. "/plain",
	}
	local problems = workspace.check_target(transport,plan)
	assert(#problems==0,table.concat(problems,"; "))
	local snapshot = workspace.snapshot(transport,plan)
	workspace.ship(transport,plan,snapshot)
	assert(workspace.is_restored(transport,plan,snapshot))
	print("Verified plain tree " .. snapshot.digest)
	return
end
require("journal").JOURNAL_DIR = base .. "/journal"
if args.discovery then
	local away = planner.resolve_remote(ports, args.host)
	local candidates = agent.candidates(away)
	local matches = {}
	for _, item in ipairs(candidates) do
		if item.rex_block == args.block_id then table.insert(matches,item) end
	end
	assert(#matches==1, "expected exactly one matching sidecar")
	rex.ui.pick = function(spec)
		assert(#spec.items==2 and spec.items[2].id=="back")
		return spec.items[1].id
	end
	assert(rex_port.pick_source(away, matches)==args.block_id)
	print("Verified remote picker candidate")
	return
end
local target = args.pull and base or remote
local allowed = args.root or target .. "/app"
assert(allowed:sub(1,#target+1)==target .. "/" and not allowed:find("%.%."))
local build = planner.build_plan
planner.build_plan = function(...)
	local plan = build(...)
	plan.target_transcript = target .. "/copies/" .. plan.transfer_id .. ".jsonl"
	plan.session_label = args.label
	return plan
end
local prompt = require("worker_prompt")
local toggle = args.keep_source
prompt.input = function(_, optional)
	assert(optional and (args.conversation or args.project))
	return args.project or ""
end
prompt.pick = function(spec)
	local id
	if spec.title:match("^Move from") then id = args.pull and args.host or "local"
	elseif spec.title:match("^Pi sessions") then id = args.block_id
	elseif spec.title:match("^Move to") then id = args.host
	elseif spec.title:match("^Unfinished transfer") then id = "resume"
	elseif args.cancel then id = "cancel"
	elseif toggle then id, toggle = "keep", false
	else id = "move" end
	for _, item in ipairs(spec.items) do
		if item.id == id then return id end
	end
	error("Expected picker item missing: " .. id .. " (" .. spec.title .. ")")
end
local suggest = require("path_map")
suggest.suggest = function(plan)
	assert(plan.target.home == target:match("(.+)/[^/]+$"))
	return allowed
end
local confirm = planner.confirm
planner.confirm = function(ports, plan, retry)
	if retry then
		toggle = false
	end
	local approved = confirm(ports, plan, retry)
	assert(plan.target_root:sub(1,#target+1) == target .. "/")
	assert(plan.session.block_id == args.block_id and plan.session_label == args.label)
	return approved
end
local resume = agent.resume_command
agent.resume_command = function(...)
	local command = resume(...)
	for _, flag in ipairs({"--no-extensions", "-e", target .. "/index.ts", "--session-dir", target .. "/sessions", "--no-tools", "--no-context-files", "--no-mcp", "--offline"}) do
		table.insert(command,flag)
	end
	return command
end
if args.interrupt then
	local ship = require("ports.git_workspace")
	ship.ship = function() error("intentional stop after snapshot",0) end
end
rex.args = {}
require("run")
