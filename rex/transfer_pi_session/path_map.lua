-- Remote metadata may suggest a directory; it cannot select a hidden config
-- path, escape a chosen root, or silently redirect an approved destination.
local shell = require("shell")
local M = {}

local function valid(path)
	return type(path) == "string" and path:sub(1,1) == "/" and path ~= "/"
		and not path:find("%c") and not path:find("//") and not (path .. "/"):find("/%.%.?/")
end

function M.absolute(path, home)
	path = path:gsub("^~/", function() return home .. "/" end):gsub("/+$", "")
	assert(valid(path) and path ~= home, "Choose a project directory, not home or a filesystem root")
	return path
end

function M.project(transport, host, path)
	local value = M.absolute(path, host.home)
	local out = transport.must_run_script(host, shell.script({DIR=value}, {"DIR"}, [[
cd -P "$DIR"
[ "$PWD" != / ] && [ ! "$PWD" -ef "$HOME" ] || exit 1
pwd -P
]]), "checking project directory")
	return M.absolute(out:gsub("\n$", ""), host.home)
end

local function safe_component(name)
	local safe = name:gsub("[^%w._%-]", "-"):gsub("^[%.%-]+", ""):sub(1,80)
	return safe ~= "" and safe or "session"
end

function M.suggest(plan)
	local workspace = plan.workspace
	local home = plan.target.home
	local incoming = home .. "/Rex Imports/"
	if not workspace then return incoming .. safe_component(plan.session_label) end
	local root = M.absolute(workspace.root, plan.source.home)
	if root:sub(1,#plan.source.home+1) == plan.source.home .. "/" then
		local suffix = root:sub(#plan.source.home+1)
		if not suffix:find("/%.") then return home .. suffix end
	end
	return incoming .. safe_component(root:match("[^/]+$"))
end

function M.join_prefix(root, prefix)
	if not prefix or prefix == "" then return root end
	local path = root .. "/" .. prefix:gsub("/+$", "")
	assert(valid(path), "Invalid repository subdirectory")
	return path
end

-- Use one round trip even if there are many earlier imports. A dangling
-- symlink counts as taken. Recheck the approved path at publication time.
function M.available(transport, target, base, suffix)
	base = M.absolute(base, target.home)
	assert(not base:find("/%."), "Choose a visible destination outside configuration directories")
	local script = shell.script({BASE=base, SUFFIX=suffix or ""}, {"BASE", "SUFFIX"}, [[
p=${BASE%/*}
while [ -n "$p" ]; do
  [ ! -L "$p" ] && { [ ! -e "$p" ] || [ -d "$p" ]; } || exit 1
  p=${p%/*}
done
candidate=$BASE
n=1
while [ -e "$candidate" ] || [ -L "$candidate" ]; do
  if [ -z "$SUFFIX" ]; then candidate=$BASE-$((n+1))
  elif [ "$n" = 1 ]; then candidate=$BASE$SUFFIX
  else candidate=$BASE$SUFFIX-$n; fi
  n=$((n+1)); [ "$n" -lt 10000 ] || exit 1
done
printf '%s\n' "$candidate"
]])
	local found = transport.must_run_script(target, script, "checking destination"):gsub("\n$", "")
	local ending = found:sub(#base+1)
	local extra = suffix or ""
	assert(found:sub(1,#base) == base and (ending == "" or ending == extra or
		(ending:sub(1,#extra) == extra and ending:sub(#extra+1):match("^%-%d+$"))), "Unexpected destination")
	return M.absolute(found,target.home)
end

function M.reserve(transport, plan)
	local root = plan.target_root
	assert(M.available(transport, plan.target, root) == root, "Destination taken since preview; retry")
	transport.must_run_script(plan.target, shell.script({ROOT=root}, {"ROOT"}, [[
umask 077
mkdir -p "${ROOT%/*}"
mkdir "$ROOT"
]]), "creating conversation folder")
end

return M
