-- Plain directories have no ignore rules. Only expose a filtered, private copy
-- to rsync, and publish the verified receiving directory with one rename.
local shell = require("shell")

local M = { KIND = "plain" }

function M.inspect_source(_, _, cwd)
	return { kind = M.KIND, root = cwd, prefix = "" }
end

-- Use the same traversal for preview, capture and verification. Python's isolated
-- mode keeps workspace modules and user startup hooks out of the worker.
local workspace_script = [=[
command -v rsync >/dev/null || { echo 'rsync is required' >&2; exit 1; }
command -v python3 >/dev/null || { echo 'python3 is required for plain transfers' >&2; exit 1; }
umask 077
exec python3 -IS - "$ACTION" "$ROOT" "$HOME_DIR" "$STAGE" "$IDENTITY" "$DIGEST" <<'PY'
import hashlib, os, shutil, stat, sys, tempfile
from contextlib import nullcontext
from pathlib import Path

action, path, home, stage_name, identity, digest = sys.argv[1:]
root = Path(path)
excluded = set('''
.git .hg .svn .pi .agents .claude .vscode .idea .direnv .envrc
node_modules vendor .venv venv __pycache__ .cache .tox .pnpm-store
.ssh .gnupg .aws .azure .kube .docker .config .local .npmrc .pypirc
.netrc .git-credentials .password-store .secrets .secret secrets secret credentials
.bash_history .zsh_history .authinfo .yarnrc.yml .terraform .vault-token
authorized_keys known_hosts
'''.split())

def unsafe(name):
    name = name.casefold()
    return (name in excluded or name.startswith(('.env', '.secret', 'credentials.', 'secrets.', 'secret.',
                                                'id_ed25519', 'id_rsa', 'id_ecdsa', 'id_dsa', '.rex-plain-'))
            or name.endswith(('.env', '.pem', '.key', '.p12', '.pfx', '.jks', '.kdbx', '.secret', '.tfstate')))

def require(condition, message):
    if not condition:
        sys.exit(message)

def file_id(directory):
    info = directory.lstat()
    require(stat.S_ISDIR(info.st_mode), 'Expected a real directory, not a file or symlink')
    return f'{info.st_dev}:{info.st_ino}'

def manifest(directory, output=None, source=False):
    remaining = 1024 ** 3
    entries = 0
    result = hashlib.sha256()

    # Anchor every lookup to the open parent, even if a directory is swapped
    # for a symlink between enumeration and capture.
    def visit(parent, name, prefix):
        require(len(prefix.parts) <= 128, 'Plain workspace is nested too deeply')
        fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
        try:
            scan(fd, prefix)
        finally:
            os.close(fd)

    def scan(fd, prefix):
        nonlocal entries, remaining
        children = []
        with os.scandir(fd) as listing:
            for entry in listing:
                entries += 1
                require(entries <= 50000, 'Plain workspace exceeds 50000 entries')
                if unsafe(entry.name):
                    require(source, 'Unexpected excluded entry in receiving directory')
                    continue
                children.append(entry.name)
        for name in sorted(children):
            info = os.stat(name, dir_fd=fd, follow_symlinks=False)
            relative = prefix / name
            result.update(os.fsencode(relative) + b'\0')
            if stat.S_ISDIR(info.st_mode):
                result.update(b'd')
                if output:
                    (output / relative).mkdir()
                visit(fd, name, relative)
                continue
            require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1,
                    'Refusing symlinks, hard links and special files in plain workspace')
            remaining -= info.st_size
            require(remaining >= 0, 'Plain workspace exceeds 1 GiB')
            result.update(b'f' + info.st_size.to_bytes(8, 'big'))
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
            with os.fdopen(os.open(name, flags, dir_fd=fd), 'rb') as src:
                require(os.path.samestat(info, os.fstat(src.fileno())), 'Workspace file changed')
                with (open(output / relative, 'xb') if output else nullcontext()) as dest:
                    left = info.st_size
                    while left:
                        chunk = src.read(min(left, 1024 ** 2))
                        require(chunk, 'Workspace file shrank during capture')
                        result.update(chunk)
                        if dest:
                            dest.write(chunk)
                        left -= len(chunk)
                    require(not src.read(1), 'Workspace file grew during capture')

    visit(None, directory, Path())
    return result.hexdigest()

require(root.is_absolute() and root.name and '..' not in root.parts, 'Unsafe workspace path')
require(root not in (Path(home), Path('/tmp').resolve()) and not any(unsafe(part) for part in root.parts),
        'Refusing sensitive workspace path')
for parent in reversed(list(root.parents)):
    require(not parent.is_symlink(), 'Refusing symlink in workspace path')

if action in ('inspect', 'capture'):
    file_id(root)
    if action == 'inspect':
        print(manifest(root, source=True))
    else:
        copy = Path(tempfile.mkdtemp(prefix='rex-plain-', dir='/tmp'))
        try:
            require(manifest(root, copy, source=True) == digest, 'Source changed since snapshot')
            print(copy, file_id(copy))
        except BaseException:
            shutil.rmtree(copy)
            raise
elif action == 'discard':
    copy = Path(stage_name)
    require(copy.parent == Path('/tmp') and copy.name.startswith('rex-plain-')
            and file_id(copy) == identity, 'Cannot verify private source copy')
    shutil.rmtree(copy)
else:
    try:
        current = file_id(root)
    except FileNotFoundError:
        current = None
    if action == 'verify' and current == identity:
        require(manifest(root) == digest, 'Transferred workspace has changed')
        print('published')
        sys.exit(0)
    if current is not None:
        with os.scandir(root) as listing:
            require(next(listing, None) is None, 'Target directory is not empty')
    if action == 'reserve':
        root.parent.mkdir(parents=True, exist_ok=True)
        stage = Path(tempfile.mkdtemp(prefix='.rex-plain-', dir=root.parent))
        print(stage.name, file_id(stage))
    elif action != 'preview':
        stage = root.parent / stage_name
        require(stage.parent == root.parent and stage.name.startswith('.rex-plain-')
                and file_id(stage) == identity, 'Cannot verify private receiving directory')
        if action == 'verify':
            # A retry may have a partial copy, but never follow links in it.
            manifest(stage)
        elif action == 'publish':
            require(manifest(stage) == digest, 'Received workspace does not match snapshot')
            stage.chmod(0o700)
            # POSIX rename cannot replace a nonempty directory, even after a race.
            stage.rename(root)
PY
]=]

local function endpoints(plan)
	if type(plan.source.is_local) ~= "boolean" or type(plan.target.is_local) ~= "boolean"
		or plan.source.is_local == plan.target.is_local
	then
		error("plain transfer requires exactly one local host", 0)
	end
	local coordinator = plan.source.is_local and plan.source or plan.target
	local remote = plan.source.is_local and plan.target or plan.source
	local ssh = remote.ssh
	if not ssh or type(ssh.dest) ~= "string" or not ssh.dest:match("^[%w_][%w_.@%-]*$")
		or (ssh.port and (type(ssh.port) ~= "number" or ssh.port % 1 ~= 0 or ssh.port < 1 or ssh.port > 65535))
	then
		error("invalid SSH endpoint for plain transfer", 0)
	end
	return coordinator, remote
end

local function inspect(transport, plan, action, snapshot)
	endpoints(plan)
	local source = action == "inspect" or action == "capture" or action == "discard"
	local host = source and plan.source or plan.target
	local root = source and plan.workspace.root or plan.target_root
	if root:find("%c") then
		error("invalid control character in plain workspace path", 0)
	end
	snapshot = snapshot or {}
	local script = shell.script({
		ACTION = action,
		ROOT = root,
		HOME_DIR = host.home,
		STAGE = snapshot.stage,
		IDENTITY = snapshot.identity,
		DIGEST = snapshot.digest,
	}, { "ACTION", "ROOT", "HOME_DIR", "STAGE", "IDENTITY", "DIGEST" }, workspace_script)
	return shell.trim(transport.must_run_script(host, script, action .. " plain workspace", { timeout = 300 }))
end

function M.check_target(transport, plan)
	for _, action in ipairs({ "inspect", "preview" }) do
		local ok, problem = pcall(inspect, transport, plan, action)
		if not ok then
			return { tostring(problem) }
		end
	end
	plan.warnings = plan.warnings or {}
	table.insert(plan.warnings, "Plain copy skips known credentials, .pi, dependency trees and caches. Review other files for secrets.")
	return {}
end

function M.snapshot(transport, plan)
	local digest = inspect(transport, plan, "inspect")
	local reservation = inspect(transport, plan, "reserve")
	local stage, identity = reservation:match("^(%.rex%-plain%-[%w_%-]+) (%d+:%d+)$")
	if not stage or #digest ~= 64 or not digest:match("^%x+$") then
		error("invalid plain workspace snapshot", 0)
	end
	return { kind = M.KIND, stage = stage, identity = identity, digest = digest }
end

function M.is_snapshot_current(transport, plan, snapshot)
	return snapshot ~= nil and snapshot.identity ~= nil and snapshot.digest == inspect(transport, plan, "inspect")
end

function M.is_shipped(transport, plan, snapshot)
	return inspect(transport, plan, "verify", snapshot) == "published"
end

local function rsync(transport, plan, source, target)
	local coordinator, remote = endpoints(plan)
	local push = plan.source.is_local
	local path = (push and target or source) .. "/"
	local remote_shell, address = transport.rsync_destination(remote, path)
	-- Protocol 29 openrsync has no --protect-args. Quote once for the SSH
	-- shell, and disable automatic re-escaping on newer GNU rsync clients.
	if path:find("[^%w_./%-]") and address:sub(-#path) == path then
		address = address:sub(1, -#path - 1) .. shell.quote(path)
	end
	local script = shell.script({
		RSH = remote_shell,
		SRC = push and source .. "/" or address,
		DST = push and address or target .. "/",
	}, { "RSH", "SRC", "DST" }, [[
umask 077
export RSYNC_OLD_ARGS=1
exec rsync -rI --timeout=120 -e "$RSH" -- "$SRC" "$DST"
]])
	transport.must_run_script(coordinator, script, "copying plain workspace", { timeout = 900 })
end

function M.ship(transport, plan, snapshot)
	if M.is_shipped(transport, plan, snapshot) then
		return
	end
	local copy = inspect(transport, plan, "capture", snapshot)
	local source, identity = copy:match("^(/tmp/rex%-plain%-[%w_%-]+) (%d+:%d+)$")
	if not source then
		error("invalid private workspace path", 0)
	end
	local parent = plan.target_root:gsub("/+$", ""):match("^(.*/)")
	local ok, err = pcall(rsync, transport, plan, source, parent .. snapshot.stage)
	inspect(transport, plan, "discard", { stage = source, identity = identity })
	if not ok then
		error(err, 0)
	end
	inspect(transport, plan, "publish", snapshot)
end

M.is_restored = M.is_shipped

function M.restore()
	error("plain workspace is not verified on the target", 0)
end

function M.cleanup() end

return M
