-- From the repository root: rex do rex/transfer_pi_session/tests/git.lua
local tests = assert(package.path:match("([^;]*/tests)/%?%.lua"))
package.path = tests .. "/../?.lua;" .. package.path

local git = require("ports.git_workspace")
local shell = require("shell")
local quote = shell.quote

-- Only the transport is local. Run the port's scripts unchanged, with a different
-- starting directory for each endpoint and no inherited repository selection.
local transport = {}
function transport.run_script(host, script, opts)
	local setup = [[
set -eu
unset CDPATH GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
export GIT_ALLOW_PROTOCOL='' GIT_TERMINAL_PROMPT=0
]]
	if host then
		setup = setup .. "cd " .. quote(host.home) .. "\n"
	end
	return assert(rex.exec({ "/bin/sh", "-s" }, { stdin = setup .. script, timeout = (opts and opts.timeout) or 120 }))
end

function transport.must_run_script(host, script, what, opts)
	local result = transport.run_script(host, script, opts)
	assert(result.ok, (what or "fixture") .. ": " .. result.stderr .. result.stdout)
	return result.stdout
end

local run = transport.must_run_script
function transport.copy_file(source, target, from, to)
	assert(source.is_local ~= target.is_local and from ~= to)
	run(source, "cp " .. quote(from) .. " " .. quote(to), "copy bundle")
end

local root = shell.trim(run(nil, 'cd "$(mktemp -d /tmp/rex-git.XXXXXXXXXX)" && pwd -P'))
assert(root:match("^/[%w/]*tmp/rex%-git%.%w+$"), root)
local fixtures = { home = root }
local cases = {}

local function check(name, fn)
	table.insert(cases, { name = name, run = fn })
end

-- Each template contains just its own ancestry. In particular, a behind
-- checkout cannot find the incoming commit until the port transfers objects.
local function seed()
	run(fixtures, [[
git init -q -b main base
cd base
git remote add origin "$PWD/../origin.git"
commit() {
  git add -A
  oid=$(git commit-tree "$(git write-tree)" "$@")
  git update-ref HEAD "$oid"
}
mkdir src
printf 'first\nsecond\n' > src/app
printf 'original\n' > notes
printf 'cache/\n' > .gitignore
commit -m base
base=$(git rev-parse HEAD)
cd ..
cp -R base incoming
cp -R base local
cd incoming
printf 'unpublished\n' > feature
commit -m feature -p "$base"
cd ../local
printf 'destination\n' > notes
commit -m destination -p "$base"
]])
end

local function repo(host, script)
	return run(host, "cd project\n" .. script)
end

local function pair(source_tree, target_tree, pull)
	local dir = shell.trim(run(fixtures, 'mktemp -d "$PWD/case.XXXXXXXXXX"'))
	local source = { label = "source", home = dir .. "/source", is_local = not pull }
	local target = { label = "target", home = dir .. "/target", is_local = not source.is_local }
	local function prepare(host, tree)
		run(fixtures, "mkdir " .. quote(host.home))
		if tree then
			run(fixtures, "cp -R " .. quote(tree) .. " " .. quote(host.home .. "/project"))
		end
	end
	prepare(source, source_tree)
	prepare(target, target_tree)
	local id = assert(dir:match("%.(%w+)$"))
	return {
		source = source,
		target = target,
		target_root = target.home .. "/project",
		target_cwd = target.home .. "/project/src",
		transfer_id = id,
		ref = "refs/pi-transfer/" .. id,
	}
end

local function state(host)
	return run(host, [[
if [ ! -e project ]; then echo missing; exit; fi
cd project
git symbolic-ref HEAD
git show-ref
git status --porcelain --ignored
git diff --cached --binary
git diff --binary
]])
end

local function preview(plan, blocker)
	plan.workspace = assert(git.inspect_source(transport, plan.source, plan.source.home .. "/project/src"))
	assert(plan.workspace.prefix == "src/")
	local before = state(plan.target)
	local result, reason = git.preview(transport, plan)
	assert(state(plan.target) == before, "preview changed the destination")
	if blocker then
		assert(result == nil and type(reason) == "string" and reason ~= "", "expected refusal: " .. blocker)
		assert(reason:lower():find(blocker, 1, true), reason)
		return
	end
	assert(result, reason)
	assert(result.reuse == (before ~= "missing\n"), "wrong reuse decision")
	assert(type(result.action) == "string" and result.action ~= "" and #result.lines > 0)
	plan.git_preview = result
	return result.action .. "\n" .. table.concat(result.lines, "\n")
end

local function move(plan)
	local before = state(plan.source)
	local snapshot = git.snapshot(transport, plan)
	assert(git.is_snapshot_current(transport, plan, snapshot))
	git.ship(transport, plan, snapshot)
	assert(git.is_shipped(transport, plan, snapshot))
	git.restore(transport, plan, snapshot)
	assert(git.is_restored(transport, plan, snapshot))
	assert(git.is_shipped(transport, plan, snapshot), "retry would ship again")
	git.cleanup(transport, plan)
	assert(state(plan.source) == before, "source changed")
	return snapshot
end

check("pull into missing checkout with unpublished history and nested edits", function()
	local plan = pair("incoming", nil, true)
	repo(plan.source, "echo edited > src/app; echo draft > draft; mkdir cache; echo ignored > cache/file")
	preview(plan)
	local snapshot = move(plan)
	assert(repo(plan.target, "git rev-parse HEAD") == plan.workspace.head .. "\n")
	repo(plan.target, [[
test "$(git branch --show-current)" = main
test "$(cat feature)" = unpublished
test "$(cat src/app)" = edited
test "$(cat draft)" = draft
test ! -e cache/file
]])
	repo(plan.source, "echo changed > src/app")
	local ok, current = pcall(git.is_snapshot_current, transport, plan, snapshot)
	assert(not ok or not current, "accepted changed source")
	repo(plan.target, "echo changed > draft")
	local verified, restored = pcall(git.is_restored, transport, plan, snapshot)
	assert(not verified or not restored, "accepted changed destination")
end)

check("reuse clean checkout at the same commit", function()
	local plan = pair("base", "base")
	repo(plan.source, "echo edited > src/app")
	preview(plan)
	move(plan)
	repo(plan.target, 'test "$(cat src/app)" = edited')
end)

check("fast-forward preserves unrelated staged, unstaged and untracked work", function()
	local plan = pair("incoming", "base")
	repo(plan.source, "echo edited > src/app")
	repo(plan.target, "echo staged > notes; git add notes; echo unstaged > notes; echo keep > PLAN.md")
	local text = preview(plan)
	assert(text:lower():find("fast%-forward") and text:find("feature") and text:find("PLAN.md", 1, true), text)
	move(plan)
	assert(repo(plan.target, "git rev-parse HEAD") == plan.workspace.head .. "\n")
	repo(plan.target, [[
test "$(git show :notes)" = staged
test "$(cat notes)" = unstaged
test "$(cat PLAN.md)" = keep
test "$(cat feature)" = unpublished
test "$(cat src/app)" = edited
]])
end)

check("ahead keeps local commits", function()
	local plan = pair("base", "local")
	local head = repo(plan.target, "git rev-parse HEAD")
	repo(plan.source, "echo edited > src/app")
	preview(plan)
	move(plan)
	assert(repo(plan.target, "git rev-parse HEAD") == head, "rewound local branch")
	repo(plan.target, 'test "$(cat notes)" = destination; test "$(cat src/app)" = edited')
end)

for _, create in ipairs({ false, true }) do
	check(create and "create missing branch" or "switch and compare against intended branch", function()
		local plan = pair("incoming", "local")
		repo(plan.target, "git branch -m other")
		if not create then
			repo(plan.target, "git branch main HEAD^")
		end
		local text = preview(plan)
		assert(text:find("other") and text:find("main"), text)
		move(plan)
		assert(repo(plan.target, "git rev-parse HEAD") == plan.workspace.head .. "\n")
		repo(plan.target, 'test "$(git branch --show-current)" = main; test "$(git show other:notes)" = destination')
	end)
end

local function blocked(name, source, target, edit_source, edit_target, reason)
	check(name, function()
		local plan = pair(source, target)
		repo(plan.source, edit_source)
		repo(plan.target, edit_target)
		preview(plan, reason)
	end)
end

blocked("diverged", "incoming", "local", "", "", "merge")
blocked("ahead overlap", "base", "local", "echo incoming > notes", "", "notes")
blocked("different lines", "base", "base", "printf 'new\\nsecond\\n' > src/app", "printf 'first\\nnew\\n' > src/app", "src/app")
blocked("staged rename", "base", "base", "echo edit > notes", "git mv notes renamed", "notes")
blocked("fast-forward vs untracked", "incoming", "base", "", "echo local > feature", "feature")
blocked("file vs directory", "base", "base", "echo file > path", "mkdir path; echo local > path/file", "path")
blocked("ignored collision", "base", "base", "echo edit > scratch", "echo scratch >> .git/info/exclude; echo keep > scratch", "scratch")
blocked("dirty switch", "base", "base", "", "git switch -qc other; echo keep > PLAN.md", "")
blocked("branch in use", "base", "base", "", "git switch -qc other; git worktree add -q ../linked main", "")
blocked("active merge", "base", "base", "", "git rev-parse HEAD > .git/MERGE_HEAD", "")
blocked("unrelated history", "base", "base", "", [[
git remote remove origin
git update-ref HEAD "$(git commit-tree "$(git write-tree)" -m unrelated)"
]], "")

for _, existing in ipairs({ false, true }) do
	check(existing and "changed checkout after preview" or "destination taken after preview", function()
		local plan = pair("base", existing and "base" or nil)
		repo(plan.source, "echo incoming > src/app")
		preview(plan)
		local snapshot = git.snapshot(transport, plan)
		run(plan.target, "mkdir -p project/src; echo keep > project/src/app")
		local ok = pcall(function()
			git.ship(transport, plan, snapshot)
			git.restore(transport, plan, snapshot)
		end)
		assert(not ok, "accepted stale preview")
		repo(plan.target, 'test "$(cat src/app)" = keep')
	end)
end

local failures = {}
local ready, err = pcall(seed)
if ready then
	for _, case in ipairs(cases) do
		local ok, message = pcall(case.run)
		if not ok then
			table.insert(failures, case.name .. ": " .. tostring(message))
		end
	end
end
run(nil, "rm -rf " .. quote(root), "remove Git fixtures")
assert(ready, err)
for _, message in ipairs(failures) do
	print("FAIL " .. message)
end
print((#cases - #failures) .. " Git checks passed, " .. #failures .. " failed")
if #failures > 0 then
	rex.stop(1)
end
