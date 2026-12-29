-- Shared source metadata. Never read a transcript to populate the picker.
local M = {}

-- Load only small records from this host's state directory. Discovery never reads transcripts.
function M.records(host, transport, block_id)
	local name = "*"
	if block_id then
		assert(block_id:match("^block:[%x%-]+$"), "invalid pane ID")
		name = block_id:sub(7)
	end
	local script = [=[
dir="${XDG_STATE_HOME:-$HOME/.local/state}/pi-rex/blocks"
for f in "$dir"/]=] .. name .. [=[.json; do
  [ -f "$f" ] && [ ! -L "$f" ] || continue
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
			and type(item.pid) == "number" and type(item.session_id) == "string"
			and (item.rex_session == nil or type(item.rex_session) == "string")
			and (block_id or type(item.session_file) == "string") then
			table.insert(records, item)
		end
	end
	return records
end

return M
