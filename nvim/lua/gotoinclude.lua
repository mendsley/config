-- <C-S-g>: open the #include on the cursor line (or the file name under the
-- cursor). Searched in order: the current file's directory, the include
-- directories of the Visual Studio project that owns the file (Windows, when
-- a solution is found - see vsbuild.include_dirs), the working directory, and
-- finally 'path'.
local M = {}

local uv = vim.uv or vim.loop

local function target_under_cursor()
	local line = vim.api.nvim_get_current_line()
	local name = line:match('^%s*#%s*%a+%s*"([^"]+)"') or line:match("^%s*#%s*%a+%s*<([^>]+)>")
	if not name then
		name = vim.fn.expand("<cfile>")
	end
	return name ~= "" and name or nil
end

local function is_file(path)
	local st = uv.fs_stat(path)
	return st ~= nil and st.type == "file"
end

local function open(name, dirs)
	if name:match("^%a:[\\/]") or name:match("^[\\/]") then
		dirs = { "" }
	end
	for _, dir in ipairs(dirs) do
		local path = dir == "" and name or vim.fs.joinpath(dir, name)
		if is_file(path) then
			vim.cmd.edit(vim.fn.fnameescape(vim.fs.normalize(path)))
			return
		end
	end
	local found = vim.fn.findfile(name)
	if found ~= "" then
		vim.cmd.edit(vim.fn.fnameescape(found))
		return
	end
	vim.notify(("Cannot find %s (searched %d directories)"):format(name, #dirs), vim.log.levels.WARN)
end

function M.open()
	local name = target_under_cursor()
	if not name then
		return vim.notify("No file name under the cursor", vim.log.levels.WARN)
	end

	local dirs = {}
	local file = vim.api.nvim_buf_get_name(0)
	local is_real = file ~= "" and vim.bo.buftype == ""
	if is_real then
		dirs[#dirs + 1] = vim.fs.dirname(vim.fs.normalize(file))
	end

	local function finish(project_dirs)
		vim.list_extend(dirs, project_dirs or {})
		dirs[#dirs + 1] = vim.fn.getcwd()
		open(name, dirs)
	end

	if is_real and vim.fn.has("win32") == 1 then
		require("vsbuild").include_dirs(vim.fs.normalize(file), finish)
	else
		finish()
	end
end

function M.setup()
	vim.keymap.set({ "n", "i" }, "<C-S-g>", M.open, { desc = "Open include file under cursor" })
end

return M
