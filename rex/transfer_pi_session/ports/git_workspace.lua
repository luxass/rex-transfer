-- Git never connects to the other host. The coordinator copies a private bundle;
-- only a new repository created for this snapshot may be resumed.
local shell = require("shell")

local M = { KIND = "git" }

local GIT = [[
umask 077
unset CDPATH GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
export GIT_TERMINAL_PROMPT=0 GIT_ALLOW_PROTOCOL='' GIT_NO_LAZY_FETCH=1 \
  GIT_NO_REPLACE_OBJECTS=1 GIT_OPTIONAL_LOCKS=0 LC_ALL=C
fail() { printf '%s\n' "$1" >&2; exit 1; }
git() {
  command git -c core.hooksPath=/dev/null -c core.fsmonitor=false \
    -c core.untrackedCache=false -c submodule.recurse=false -c gc.auto=0 "$@"
}
# Attributes can select external programs even for add and checkout-index.
check_filters() {
  if git config --get-regexp '^filter\..*\.(clean|smudge|process)$' >/dev/null; then
    fail 'External Git filters are configured; refusing to run them during transfer'
  else
    [ "$?" = 1 ] || fail 'Cannot verify Git filters'
  fi
}
current_branch() {
  if ref=$(git symbolic-ref -q HEAD); then
    case "$ref" in refs/heads/*) printf '%s' "${ref#refs/heads/}";; *) exit 1;; esac
  else
    [ "$?" = 1 ] || exit 1
  fi
}
check_head() {
  actual=$(git rev-parse --verify HEAD)
  branch=$(current_branch)
  [ "$actual" = "$BASE" ] && [ "$branch" = "$BRANCH" ] || fail 'Git HEAD or branch changed; choose a fresh destination'
}
check_snapshot() {
  parents=$(git rev-list --parents -1 "$COMMIT")
  tree=$(git rev-parse --verify "$COMMIT^{tree}")
  [ "$parents" = "$COMMIT $BASE" ] && [ "$tree" = "$TREE" ] || fail 'Snapshot history or tree mismatch'
}
]]

function M.inspect_source(transport, source, cwd)
	local out = transport.must_run_script(
		source,
		shell.script({ CWD = cwd }, { "CWD" }, GIT .. [[
cd "$CWD"
if ! root=$(git rev-parse --show-toplevel 2>/dev/null); then
  dir=$(pwd -P)
  while [ "$dir" != / ]; do
    [ ! -e "$dir/.git" ] && [ ! -L "$dir/.git" ] || fail 'Cannot inspect the Git repository'
    dir=$(dirname "$dir")
  done
  exit 0
fi
check_filters
prefix=$(git rev-parse --show-prefix)
branch=$(current_branch)
head=$(git rev-parse -q --verify HEAD || true)
printf 'root=%s\nprefix=%s\nhead=%s\nbranch=%s\n' "$root" "$prefix" "$head" "$branch"
]]),
		"inspecting the repository"
	)
	local info = shell.parse_key_values(out)
	if not info.root then
		return nil
	end
	return {
		kind = M.KIND,
		root = info.root,
		prefix = info.prefix or "",
		head = info.head ~= "" and info.head or nil,
		branch = info.branch ~= "" and info.branch or nil,
	}
end

local function valid_oid(value)
	return type(value) == "string" and (#value == 40 or #value == 64) and value:match("^[0-9a-f]+$") ~= nil
end

local function script(plan, snapshot, body, bundle)
	local ws = plan.workspace
	if plan.source.is_local == plan.target.is_local then
		error("Git transfer requires one local host and one SSH host", 0)
	end
	if not valid_oid(ws.head) or (snapshot and (not valid_oid(snapshot.commit) or not valid_oid(snapshot.tree))) then
		error("Invalid Git snapshot in transfer plan", 0)
	end
	if not plan.transfer_id:match("^[%w_-]+$") or plan.ref ~= "refs/pi-transfer/" .. plan.transfer_id then
		error("Invalid Git transfer ref", 0)
	end
	return shell.script({
		SOURCE = ws.root,
		ROOT = plan.target_root,
		PREFIX = ws.prefix,
		BASE = ws.head,
		BRANCH = ws.branch,
		REF = plan.ref,
		COMMIT = snapshot and snapshot.commit,
		TREE = snapshot and snapshot.tree,
		BUNDLE = bundle,
	}, { "SOURCE", "ROOT", "PREFIX", "BASE", "BRANCH", "REF", "COMMIT", "TREE", "BUNDLE" }, GIT .. body)
end

local TARGET = [[
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ATTR_NOSYSTEM=1
command git --version >/dev/null
case "$ROOT" in /*) ;; *) fail 'Expected an absolute target path';; esac
case "$ROOT/" in *//*|*/../*|*/./*) fail 'Unsafe target path';; esac
case "/$PREFIX/" in */../*|*/./*) fail 'Unsafe working directory prefix';; esac
dir="$ROOT"
while [ "$dir" != / ]; do
  [ ! -L "$dir" ] || fail 'Target path contains a symbolic link'
  if [ -e "$dir" ]; then
    [ -d "$dir" ] && [ -x "$dir" ] || fail 'Target path is not a directory'
    if [ "$dir" != "$ROOT" ]; then
      [ ! -e "$dir/.git" ] && [ ! -L "$dir/.git" ] || fail 'Target is inside another repository'
    fi
  fi
  dir=$(dirname "$dir")
done
require_empty() {
  if [ -d "$ROOT" ]; then
    entries=$(ls -Aq "$ROOT")
    [ -z "$entries" ] || fail 'Target is occupied; choose a new empty directory'
  fi
}
]]

function M.check_target(transport, plan)
	if not plan.workspace.head then
		return { "the repository at " .. plan.workspace.root .. " has no commits yet" }
	end
	local result = transport.run_script(plan.target, script(plan, nil, TARGET .. "require_empty"))
	if not result.ok then
		local reason = result.timed_out and "Git preflight timed out" or shell.trim(result.stderr)
		return { plan.target.label .. ":" .. plan.target_root .. ": " .. reason }
	end
	return {}
end

local SOURCE = [[
cd "$SOURCE"
top=$(git rev-parse --show-toplevel)
[ "$top" = "$SOURCE" ] || fail 'Source repository changed'
check_head
check_filters
]]

local PRIVATE_INDEX = [[
tmp=$(mktemp -d /tmp/pi-transfer-index.XXXXXXXXXX)
trap 'rm -f "$tmp/index" "$tmp/index.lock"; rmdir "$tmp"' EXIT
export GIT_INDEX_FILE="$tmp/index"
]]

-- Seed from the real index so staged new files are included even if now ignored.
local SOURCE_TREE = SOURCE .. [[
index=$(git rev-parse --git-path index)
]] .. PRIVATE_INDEX .. [[
cp "$index" "$GIT_INDEX_FILE"
git add -A -- >/dev/null
# This is a guardrail, not a secret scanner: history and transcripts still need review.
sensitive=$(git ls-files -- ':(glob)**/.ssh/**' ':(glob)**/.pi/agent/**' ':(glob)**/.env' ':(glob)**/id_ed25519' ':(glob)**/id_rsa')
[ -z "$sensitive" ] || fail 'Workspace includes credentials or Pi settings; review before transfer'
actual_tree=$(git write-tree)
unset GIT_INDEX_FILE
check_head
]]

function M.is_snapshot_current(transport, plan, snapshot)
	if not snapshot then
		return false
	end
	transport.must_run_script(
		plan.source,
		script(plan, snapshot, SOURCE_TREE .. [[
check_snapshot
[ "$actual_tree" = "$TREE" ] || fail 'Source files changed since the snapshot; retry with fresh=true'
]]),
		"verifying the source snapshot",
		{ timeout = 300 }
	)
	return true
end

function M.snapshot(transport, plan)
	local out = transport.must_run_script(
		plan.source,
		script(plan, nil, SOURCE_TREE .. [[
commit=$(git -c user.name=pi-transfer -c user.email=pi-transfer@localhost \
  commit-tree "$actual_tree" -p "$BASE" -m "pi-transfer $REF ${tmp##*/}")
printf 'tree=%s\ncommit=%s\n' "$actual_tree" "$commit"
]]),
		"snapshotting the working tree",
		{ timeout = 300 }
	)
	local info = shell.parse_key_values(out)
	if not valid_oid(info.commit) or not valid_oid(info.tree) then
		error("Snapshot did not return valid Git object IDs", 0)
	end
	return { commit = info.commit, tree = info.tree }
end

-- The ref exists only while Git enumerates the bundle. Never replace or delete
-- a ref that belongs to another attempt, even if the transfer IDs collide.
local CREATE_BUNDLE = SOURCE .. [[
check_snapshot
git update-ref --no-deref "$REF" "$COMMIT" ''
trap 'git update-ref --no-deref -d "$REF" "$COMMIT"' EXIT
git bundle create -q "$BUNDLE" "$REF"
]]

local IMPORT_BUNDLE = TARGET .. [[
require_empty
mkdir -p "$ROOT"
cd "$ROOT"
mkdir .git
case ${#BASE} in 40) format=sha1;; 64) format=sha256;; esac
git init -q --template= --object-format="$format" --initial-branch=pi-transfer-pending .
heads=$(git bundle list-heads "$BUNDLE")
[ "$heads" = "$COMMIT $REF" ] || fail 'Unexpected Git bundle refs'
git -c transfer.fsckObjects=true bundle unbundle "$BUNDLE" >/dev/null
check_snapshot
git fsck --strict --no-dangling "$COMMIT" >/dev/null
printf '%s\n' "$COMMIT" >.git/pi-transfer-pending
]]

local function with_bundle(transport, host, use)
	local dir = shell.trim(
		transport.must_run_script(host, "umask 077; mktemp -d /tmp/pi-transfer.XXXXXXXXXX\n", "staging Git bundle")
	)
	if not dir:match("^/tmp/pi%-transfer%.%w%w%w%w%w%w%w%w%w%w$") then
		error("Invalid Git staging directory", 0)
	end
	local ok, err = pcall(use, dir .. "/snapshot.bundle")
	transport.must_run_script(host, shell.script({ DIR = dir }, { "DIR" }, [[
rm -f "$DIR/snapshot.bundle" "$DIR/snapshot.bundle.lock"
rmdir "$DIR"
]]), "removing the temporary Git bundle")
	if not ok then
		error(err, 0)
	end
end

function M.ship(transport, plan, snapshot)
	with_bundle(transport, plan.source, function(from)
		transport.must_run_script(
			plan.source,
			script(plan, snapshot, CREATE_BUNDLE, from),
			"creating the snapshot bundle",
			{ timeout = 900 }
		)
		with_bundle(transport, plan.target, function(to)
			transport.copy_file(plan.source, plan.target, from, to)
			transport.must_run_script(
				plan.target,
				script(plan, snapshot, IMPORT_BUNDLE, to),
				"importing the snapshot bundle",
				{ timeout = 900 }
			)
		end)
	end)
end

local OPEN_TARGET = [[
cd "$ROOT"
[ -d .git ] && [ ! -L .git ] && [ ! -e .git/commondir ] && [ ! -e .git/worktrees ] || \
  fail 'Expected a standalone Git checkout'
export GIT_DIR="$ROOT/.git" GIT_WORK_TREE="$ROOT"
check_filters
check_snapshot
]]

local CHECK_PENDING = [[
[ -f .git/pi-transfer-pending ] && [ ! -L .git/pi-transfer-pending ] || fail 'Missing Git transfer marker'
marker=$(cat .git/pi-transfer-pending)
entries=$(ls -Aq)
refs=$(git for-each-ref --format='%(refname)')
branch=$(current_branch)
[ "$marker" = "$COMMIT" ] && [ "$entries" = .git ] && [ -z "$refs" ] && \
  [ "$branch" = pi-transfer-pending ] && [ ! -e .git/index ] && [ ! -L .git/index ] || \
  fail 'Target changed before restore; choose a new empty directory'
]]

-- Rebuild from the snapshot, not the destination index or its stat cache. Include
-- ignored files here: nothing extra should have appeared in this new checkout.
local CHECK_RESTORED = [[
check_head
git diff-index --cached --quiet "$BASE" -- || fail 'Destination staging changed'
]] .. PRIVATE_INDEX .. [[
git read-tree "$TREE"
git add -f -A -- >/dev/null
actual_tree=$(git write-tree)
[ "$actual_tree" = "$TREE" ] || fail 'Destination files differ from the snapshot'
if [ -n "$PREFIX" ]; then
  cwd=$(cd "$ROOT/$PREFIX" && pwd -P)
  [ "$cwd" = "$ROOT/${PREFIX%/}" ] || fail 'Missing or unsafe destination working directory'
fi
]]

local PROBE_TARGET = TARGET .. [[
if [ ! -e "$ROOT/.git" ]; then
  require_empty
  printf 'empty\n'
  exit 0
fi
]] .. OPEN_TARGET .. [[
if [ -e .git/pi-transfer-pending ]; then
]] .. CHECK_PENDING .. [[
  printf 'pending\n'
  exit 0
fi
]] .. CHECK_RESTORED .. [[
printf 'restored\n'
]]

local function target_state(transport, plan, snapshot)
	local out = transport.must_run_script(
		plan.target,
		script(plan, snapshot, PROBE_TARGET),
		"verifying the destination snapshot",
		{ timeout = 300 }
	)
	local state = shell.trim(out)
	if state ~= "empty" and state ~= "pending" and state ~= "restored" then
		error("Unknown Git destination state", 0)
	end
	return state
end

function M.is_shipped(transport, plan, snapshot)
	return target_state(transport, plan, snapshot) ~= "empty"
end

function M.is_restored(transport, plan, snapshot)
	return target_state(transport, plan, snapshot) == "restored"
end

function M.restore(transport, plan, snapshot)
	transport.must_run_script(
		plan.target,
		script(plan, snapshot, TARGET .. OPEN_TARGET .. CHECK_PENDING .. [[
# Populate only missing files. HEAD and the real index never point at the snapshot.
git read-tree "$BASE"
(
]] .. PRIVATE_INDEX .. [[
  git read-tree "$TREE"
  git checkout-index --all
)
if [ -n "$BRANCH" ]; then
  git check-ref-format "refs/heads/$BRANCH"
  git update-ref "refs/heads/$BRANCH" "$BASE" ''
  git symbolic-ref HEAD "refs/heads/$BRANCH"
else
  git update-ref --no-deref HEAD "$BASE" ''
fi
]] .. CHECK_RESTORED .. "rm .git/pi-transfer-pending\n"),
		"restoring the working tree",
		{ timeout = 300 }
	)
end

-- Bundle files and the source ref are scoped to ship, including on failure.
-- Unbundling creates objects only, never a destination transfer ref.
function M.cleanup() end

return M
