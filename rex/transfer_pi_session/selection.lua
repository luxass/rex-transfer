local prompt = require("worker_prompt")
local M = {}

local function choose_host(here, source)
	local items = {}
	if source then table.insert(items, { id = "local", title = here.name .. " (this machine)" }) end
	for _, label in ipairs(rex.servers()) do
		if label ~= "local" then table.insert(items, { id = label, title = label }) end
	end
	if not source then table.insert(items, { id = "back", title = "Back to machines" }) end
	return prompt.pick({title = source and "Move from which machine?" or "Move to which machine?", items = items})
end

function M.choose(here, ports, resolve, initial)
	while true do
		local preset = initial or {}
		local label = preset.source or choose_host(here, true)
		initial = nil
		if not label then return end
		local ok, selection = pcall(function()
			local source = label == "local" and here or resolve(ports, label)
			print("Looking for Pi sessions on " .. source.name .. "…")
			local block = ports.rex.pick_source(source, ports.agent.candidates(source))
			if not block then return false end
			if block == "back" then return end
			local target = here
			if source.is_local then
				local dest = choose_host(here, false)
				if not dest then return false end
				if dest == "back" then return end
				target = resolve(ports, dest)
			end
			return { source = source, target = target, block_id = block }
		end)
		if not ok then
			if tostring(selection):find("No interactive terminal", 1, true) then error(selection, 0) end
			print("Cannot access selection: " .. tostring(selection))
		elseif selection ~= nil then
			return selection or nil
		end
	end
end

return M
