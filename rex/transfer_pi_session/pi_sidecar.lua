-- The sidecar file the pi extension (pi/index.ts)
-- writes for each Rex pane running pi: which session is in the pane.
-- A leaf module with no requires, so both the config action
-- (require "transfer_pi_session.pi_sidecar") and the `rex do` worker
-- (require "pi_sidecar") can load it. Keep PI_SIDECAR_DIR in sync with the extension.

local M = {}

local function state_home()
	local xdg = os.getenv("XDG_STATE_HOME")
	if xdg and xdg ~= "" then
		return xdg
	end
	return os.getenv("HOME") .. "/.local/state"
end

M.PI_SIDECAR_DIR = state_home() .. "/pi-rex/blocks"

---@param block_id string  "block:<uuid>"
---@return string
function M.sidecar_path(block_id)
	return M.PI_SIDECAR_DIR .. "/" .. block_id:gsub("^block:", "") .. ".json"
end

---@param block_id string
---@return table? sidecar  { agent, session_id, session_file, cwd, pid, rex_block, rex_session }
---@return string? err
function M.read_sidecar(block_id)
	if not block_id:match("^block:[%x%-]+$") then return nil, "invalid pane ID" end
	local path = M.sidecar_path(block_id)
	local file = io.open(path, "r")
	if not file then
		return nil, "no pi sidecar at " .. path
	end
	local text = file:read(16385) or ""
	file:close()
	local data, err = rex.json.decode(text)
	if #text > 16384 or type(data) ~= "table" or data.rex_block ~= block_id or data.agent ~= "pi" then
		return nil, "unreadable pi sidecar " .. path .. ": " .. tostring(err)
	end
	return data
end

-- Load only small records from this host's state directory. Discovery never reads transcripts.
function M.remote_records(host, transport, block_id)
	local name = "*"
	if block_id then
		assert(block_id:match("^block:[%x%-]+$"), "invalid pane ID")
		name = block_id:sub(7)
	end
	local script = [=[
dir="${XDG_STATE_HOME:-$HOME/.local/state}/pi-rex/blocks"
n=0
for f in "$dir"/]=] .. name .. [=[.json; do
  [ -f "$f" ] && [ ! -L "$f" ] || continue
  n=$((n+1)); [ "$n" -le 128 ] || break
  [ "$(wc -c < "$f")" -le 16384 ] || continue
  head -c 16384 "$f" | tr -d '\n'
  printf '\n'
done
]=]
	local records = {}
	local output = transport.must_run_script(host, script, "reading Pi sidecars", {timeout=12})
	for line in output:gmatch("[^\n]+") do
		local ok, item = pcall(rex.json.decode, line)
		if ok and type(item) == "table" and item.agent == "pi"
			and type(item.rex_block) == "string" and item.rex_block:match("^block:[%x%-]+$")
			and (not block_id or item.rex_block == block_id)
			and type(item.cwd) == "string" and not item.cwd:find("%c")
			and type(item.pid) == "number"
			and (block_id or type(item.session_file) == "string") then
			table.insert(records, item)
		end
	end
	return records
end

return M
