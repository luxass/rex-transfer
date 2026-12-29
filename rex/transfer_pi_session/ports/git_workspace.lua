-- Git never connects to the other host. The coordinator copies a private bundle.
local shell = require("shell")
local checkout = require("ports.git_checkout")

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
    -c core.untrackedCache=false -c core.splitIndex=false -c core.quotePath=true \
    -c submodule.recurse=false -c gc.auto=0 -c maintenance.auto=false "$@"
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
	local preview = plan.git_preview or {}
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
		APPROVED = preview.fingerprint,
		EXPECTED_INDEX = preview.index,
		EXPECTED_WORK = preview.work,
		LOCAL_EXTRAS = preview.untracked or "",
		FINAL = preview.final,
	}, {
		"SOURCE", "ROOT", "PREFIX", "BASE", "BRANCH", "REF", "COMMIT", "TREE", "BUNDLE",
		"APPROVED", "EXPECTED_INDEX", "EXPECTED_WORK", "FINAL", "LOCAL_EXTRAS",
	}, GIT .. body)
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

local SOURCE = [[
cd "$SOURCE"
top=$(git rev-parse --show-toplevel)
[ "$top" = "$SOURCE" ] || fail 'Source repository changed'
check_head
check_filters
]] .. checkout.idle

local PRIVATE_INDEX = [[
tmp=$(mktemp -d /tmp/pi-transfer-index.XXXXXXXXXX)
trap 'rm -f "$tmp/index" "$tmp/index.lock"; rmdir "$tmp"' EXIT
export GIT_INDEX_FILE="$tmp/index"
]]

-- Seed from the real index so staged new files are included even if now ignored.
local CAPTURE_TREE = [[
index=$(git rev-parse --git-path index)
export GIT_INDEX_FILE="$tmp/index"
cp "$index" "$GIT_INDEX_FILE"
git add -A -- >/dev/null
# This is a guardrail, not a secret scanner: history and transcripts still need review.
sensitive=$(git ls-files -- ':(glob)**/.ssh/**' ':(glob)**/.pi/agent/**' ':(glob)**/.env' ':(glob)**/id_ed25519' ':(glob)**/id_rsa')
[ -z "$sensitive" ] || fail 'Workspace includes credentials or Pi settings; review before transfer'
actual_tree=$(git write-tree)
unset GIT_INDEX_FILE
check_head
]]

local SOURCE_TREE = SOURCE .. [[
tmp=$(mktemp -d /tmp/pi-transfer-index.XXXXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
]] .. CAPTURE_TREE

local PREVIEW_SOURCE = SOURCE .. checkout.scratch .. CAPTURE_TREE

function M.is_snapshot_current(transport, plan, snapshot)
	if not snapshot then
		return false
	end
	transport.must_run_script(
		plan.source,
		script(plan, snapshot, PREVIEW_SOURCE .. [[
check_snapshot
[ "$actual_tree" = "$TREE" ] || fail 'Source files changed since the snapshot; review again'
]]),
		"verifying the source snapshot",
		{ timeout = 300 }
	)
	return true
end

local COMMIT_TREE = [[
commit=$(git -c user.name=pi-transfer -c user.email=pi-transfer@localhost \
  commit-tree "$actual_tree" -p "$BASE" -m "pi-transfer $REF ${tmp##*/}")
printf 'tree=%s\ncommit=%s\n' "$actual_tree" "$commit"
]]

local function snapshot_ids(out)
	local info = shell.parse_key_values(out)
	if not valid_oid(info.commit) or not valid_oid(info.tree) then
		error("Snapshot did not return valid Git object IDs", 0)
	end
	return { commit = info.commit, tree = info.tree }
end

function M.snapshot(transport, plan)
	local out = transport.must_run_script(
		plan.source,
		script(plan, nil, SOURCE_TREE .. COMMIT_TREE),
		"snapshotting the working tree",
		{ timeout = 300 }
	)
	local snapshot = snapshot_ids(out)
	if snapshot.tree ~= plan.git_preview.tree then
		error("Source files changed since preview; review again", 0)
	end
	return snapshot
end

-- The ref exists only while Git enumerates the bundle. Never replace or delete
-- a ref that belongs to another attempt, even if the transfer IDs collide.
local CREATE_BUNDLE = SOURCE .. [[
check_snapshot
git update-ref --no-deref "$REF" "$COMMIT" ''
trap 'git update-ref --no-deref -d "$REF" "$COMMIT"' EXIT
git bundle create -q "$BUNDLE" "$REF"
]]

local UNBUNDLE = [[
heads=$(git bundle list-heads "$BUNDLE")
[ "$heads" = "$COMMIT $REF" ] || fail 'Unexpected Git bundle refs'
git -c transfer.fsckObjects=true bundle unbundle "$BUNDLE" >/dev/null
check_snapshot
git fsck --strict --no-dangling "$COMMIT" >/dev/null
]]

local EMPTY_TARGET = [[
require_empty
identity=missing
if [ -d "$ROOT" ]; then identity=$(ls -di "$ROOT"); fi
fingerprint=$(printf '%s\n' "$ROOT" "$PREFIX" "$identity" "$BASE" "$BRANCH" | git hash-object --stdin)
]]

local IMPORT_BUNDLE = TARGET .. EMPTY_TARGET .. [[
[ "$APPROVED" = "$fingerprint" ] || fail 'Destination changed since preview; review again'
if [ "$identity" = missing ]; then
  mkdir -p "$(dirname "$ROOT")"
  mkdir "$ROOT"
fi
cd "$ROOT"
mkdir .git
case ${#BASE} in 40) format=sha1;; 64) format=sha256;; esac
git init -q --template= --object-format="$format" --initial-branch=pi-transfer-pending .
]] .. UNBUNDLE .. [[
printf '%s\n' "$COMMIT" >.git/pi-transfer-pending
]]

local function with_bundle(transport, host, use)
	local dir = shell.trim(
		transport.must_run_script(host, "umask 077; mktemp -d /tmp/pi-transfer.XXXXXXXXXX\n", "staging Git bundle")
	)
	if not dir:match("^/tmp/pi%-transfer%.%w%w%w%w%w%w%w%w%w%w$") then
		error("Invalid Git staging directory", 0)
	end
	local ok, result = pcall(use, dir .. "/snapshot.bundle")
	transport.must_run_script(host, shell.script({ DIR = dir }, { "DIR" }, [[
rm -f "$DIR/snapshot.bundle" "$DIR/snapshot.bundle.lock"
rmdir "$DIR"
]]), "removing the temporary Git bundle")
	if not ok then
		error(result, 0)
	end
	return result
end

local REUSE = TARGET .. checkout.open .. checkout.scratch
local COMPARE = checkout.inspect .. checkout.compare

-- The temporary bare repository owns the preview ref. Neither the source
-- nor the destination gets new objects, refs, index updates or worktree files.
local PREVIEW_BUNDLE = PREVIEW_SOURCE .. COMMIT_TREE .. [[
case ${#BASE} in 40) format=sha1;; 64) format=sha256;; esac
export GIT_DIR="$tmp/repo"
git init -q --bare --template= --object-format="$format"
git update-ref "$REF" "$commit" ''
git bundle create -q "$BUNDLE" "$REF"
]]

local function preview_script(transport, host, plan, snapshot, body, bundle)
	local diagnostic = [[
fail() { printf 'pi-preview: %s\n' "$1" >&2; exit 1; }
]]
	local result = transport.run_script(host, script(plan, snapshot, diagnostic .. body, bundle), { timeout = 900 })
	if not result.ok then
		-- Only relay our own diagnostics, never Git output or bundle contents.
		local reason = (result.stderr or ""):match("pi%-preview: ([^\r\n]+)")
		error({ reason = reason or "Cannot verify Git checkout safely" }, 0)
	end
	return result.stdout
end

local function prepare_preview(transport, plan)
	local target = preview_script(transport, plan.target, plan, nil, TARGET .. [[
if [ -e "$ROOT/.git" ]; then printf 'reuse=yes\n'; exit 0; fi
]] .. EMPTY_TARGET .. [[
printf 'fingerprint=%s\n' "$fingerprint"
]])
	local state = shell.parse_key_values(target)
	if state.reuse ~= "yes" then
		local out = preview_script(transport, plan.source, plan, nil, PREVIEW_SOURCE .. [[
printf 'tree=%s\n' "$actual_tree"
]])
		local tree = shell.parse_key_values(out).tree
		assert(valid_oid(tree) and valid_oid(state.fingerprint))
		return {
			lines = { "Restore Git checkout from bundle at " .. plan.target_root },
			action = "Move here",
			reuse = false,
			tree = tree,
			fingerprint = state.fingerprint,
		}
	end
	return with_bundle(transport, plan.source, function(from)
		local snapshot = snapshot_ids(preview_script(transport, plan.source, plan, nil, PREVIEW_BUNDLE, from))
		return with_bundle(transport, plan.target, function(to)
			transport.copy_file(plan.source, plan.target, from, to)
			local body = REUSE .. UNBUNDLE .. COMPARE .. checkout.describe
			local out = preview_script(transport, plan.target, plan, snapshot, body, to)
			local info = shell.parse_key_values(out)
			assert(info.action and valid_oid(info.fingerprint))
			assert(valid_oid(info.index) and valid_oid(info.work) and valid_oid(info.final))
			local lines, extras = {}, {}
			for line in out:gmatch("\nuntracked=([^\r\n]+)") do
				table.insert(extras, line)
			end
			for line in out:gmatch("line=([^\r\n]+)") do
				table.insert(lines, line)
			end
			return {
				lines = lines,
				action = info.action,
				reuse = true,
				tree = snapshot.tree,
				fingerprint = info.fingerprint,
				index = info.index,
				work = info.work,
				untracked = table.concat(extras, "\n"),
				final = info.final,
			}
		end)
	end)
end

function M.preview(transport, plan)
	if not plan.workspace.head then
		return nil, "Source repository has no commits yet"
	end
	local ok, result = pcall(prepare_preview, transport, plan)
	if not ok then
		return nil, type(result) == "table" and result.reason or "Cannot prepare Git preview safely"
	end
	return result
end

local function reuse_approved(plan, snapshot)
	local preview = plan.git_preview
	assert(preview, "Git transfer requires a reviewed destination")
	if not valid_oid(preview.fingerprint) or preview.tree ~= snapshot.tree then
		error("Git snapshot differs from preview; review again", 0)
	end
	return preview.reuse
end

function M.ship(transport, plan, snapshot)
	local import = IMPORT_BUNDLE
	if reuse_approved(plan, snapshot) then
		import = REUSE .. UNBUNDLE .. COMPARE .. checkout.revalidate .. UNBUNDLE
	end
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
				script(plan, snapshot, import, to),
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

local function probe_reuse(transport, plan, snapshot, body)
	local probe = script(plan, snapshot, REUSE .. "check_snapshot\n" .. body)
	local result = transport.run_script(plan.target, probe, { timeout = 300 })
	return result.ok
end

function M.is_shipped(transport, plan, snapshot)
	if reuse_approved(plan, snapshot) then
		return probe_reuse(transport, plan, snapshot, "")
	end
	return target_state(transport, plan, snapshot) ~= "empty"
end

function M.is_restored(transport, plan, snapshot)
	if reuse_approved(plan, snapshot) then
		return probe_reuse(transport, plan, snapshot, checkout.verify)
	end
	return target_state(transport, plan, snapshot) == "restored"
end

function M.restore(transport, plan, snapshot)
	M.is_snapshot_current(transport, plan, snapshot)
	if reuse_approved(plan, snapshot) then
		local restore = REUSE .. "check_snapshot\n" .. COMPARE .. checkout.revalidate .. checkout.apply .. checkout.verify
		transport.must_run_script(
			plan.target,
			script(plan, snapshot, restore),
			"reusing the Git checkout",
			{ timeout = 300 }
		)
		return
	end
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
