-- Pure: where a source path lives on the target. Paths under the source home move
-- under the target home; every other path keeps its place.

local M = {}

local function strip_trailing_slash(path)
	if #path > 1 then
		path = path:gsub("/+$", "")
	end
	return path
end

---@param path string        absolute path on the source
---@param source_home string
---@param target_home string
---@return string
function M.map_path_to_target(path, source_home, target_home)
	path = strip_trailing_slash(path)
	source_home = strip_trailing_slash(source_home)
	target_home = strip_trailing_slash(target_home)
	if path == source_home then
		return target_home
	end
	if path:sub(1, #source_home + 1) == source_home .. "/" then
		return target_home .. path:sub(#source_home + 1)
	end
	return path
end

---Joins a root and a git prefix ("" or "sub/dir/") into a directory path.
---@param root string
---@param prefix string?
---@return string
function M.join_prefix(root, prefix)
	prefix = (prefix or ""):gsub("/+$", "")
	if prefix == "" then
		return root
	end
	return strip_trailing_slash(root) .. "/" .. prefix
end

function M.destination(root, source_home, target_home, override, interactive)
	local mapped
	if root:sub(1, #source_home+1) == source_home .. "/" then
		mapped = M.map_path_to_target(root, source_home, target_home)
	end
	local choice = override or mapped
	if interactive and not override then
		local actions = { { id = "edit", title = "Choose another directory…" } }
		if mapped then table.insert(actions, 1, { id = "default", title = mapped }) end
		local selected = rex.ui.pick({title="Restore workspace to", items=actions})
		if not selected then error("Cancelled", 0) end
		if selected == "edit" then
			choice = rex.ui.input({title = "Destination directory", placeholder = mapped or "~/dev/project"})
		end
	end
	if not choice then error("Choose an explicit destination (root=/absolute/path)", 0) end
	choice = strip_trailing_slash(choice:gsub("^~/", function() return target_home .. "/" end))
	if choice == "/" or choice == target_home or choice:sub(1,1) ~= "/" or choice:find("%c")
		or choice:find("//") or (choice .. "/"):find("/%.%.?/") then
		error("Choose a safe absolute workspace directory", 0)
	end
	return choice
end

return M
