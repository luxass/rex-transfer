local M = {}

local function ask(kind, spec)
	if os.getenv("REX_TRANSFER_NATIVE") ~= "1" then return rex.ui[kind](spec) end
	local result, err = rex.invoke("transfer_pi_session", {prompt={kind=kind, spec=spec}})
	if not result then error("Rex prompt failed: " .. tostring(err), 0) end
	if result.reason == "cancelled" or result.reason == "timeout" then rex.stop(0) end
	if result.reason == "no_client" or result.reason == "unsupported" then
		local opened, message = rex.invoke("transfer_pi_session", {prompt={kind="fallback", source=rex.args.source}})
		assert(opened, message)
		rex.stop(0)
	end
	if result.reason == "busy" then error("Rex is showing another prompt. Close it and retry.", 0) end
	if result.reason == "failed" then error(result.detail or "Rex prompt failed", 0) end
	return result.answer, result.reason
end

local function display(value)
	return (tostring(value):gsub("%c", " "))
end

local function read_line(prompt)
	io.write(prompt)
	io.flush()
	if os.getenv("REX_TRANSFER_KEYS") ~= "1" then
		local line = io.read("*l")
		if not line or line:find("[%z\003\004\027]") then rex.stop(0) end
		return line
	end

	-- The floating layer has no line editor. Treat cancellation as a key,
	-- never as part of a path or a request to submit the current text.
	local line = ""
	while true do
		local key = io.read(1)
		if not key or key == "\003" or key == "\004" or key == "\027" then
			print("  Cancelled")
			rex.stop(0)
		elseif key == "\n" or key == "\r" then
			print("")
			return line
		elseif key == "\127" or key == "\b" or key == "\021" then
			local old = line
			line = key == "\021" and "" or line:gsub("[^\128-\191][\128-\191]*$", "")
			if old ~= line then
				local _, count = old:sub(#line+1):gsub("[^\128-\191]", "")
				io.write(string.rep("\b \b", count))
			end
		elseif not key:find("%c") then
			line = line .. key
			io.write(key)
		end
		io.flush()
	end
end

function M.pick(spec)
	local value, err = ask("pick", spec)
	if err ~= "unsupported" then
		if err and err ~= "cancelled" then error(tostring(err), 0) end
		return value
	end
	print("\n" .. display(spec.title))
	for i, item in ipairs(spec.items) do
		print(("  %d. %s"):format(i, display(item.title)))
		if item.subtitle then print("     " .. display(item.subtitle)) end
	end
	while true do
		local line = read_line("Choose a number or q to cancel: ")
		if line == "q" or line == "" then return nil end
		local item = spec.items[tonumber(line)]
		if item then return item.id end
	end
end

function M.input(spec, optional)
	local value, err = ask("input", spec)
	if err == "unsupported" then
		value = read_line(spec.title .. (optional and " (Enter: conversation only · Esc: cancel): " or " (absolute or ~/ path, blank to cancel): "))
		if value == "q" then return nil end
	elseif err and err ~= "cancelled" then
		error(tostring(err), 0)
	end
	if not value or (not optional and value == "") then return nil end
	return value
end

return M
