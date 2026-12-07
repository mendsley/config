-- :Rg {pattern}   ripgrep the current directory into the quickfix window.
-- The argument is the pattern (spaces included), smart-case regex.
-- Leading rg flags pass through: :Rg -tcpp foo, :Rg -t cpp -g '!test' foo
-- (use "--" before a pattern that starts with "-").
-- ":rg" expands to ":Rg" (user commands have to start with a capital).
local M = {}

-- flags that take a separate value when written as "-t cpp" / "--type cpp"
local value_flags = {
	["-t"] = true, ["--type"] = true,
	["-T"] = true, ["--type-not"] = true,
	["-g"] = true, ["--glob"] = true, ["--iglob"] = true,
	["--type-add"] = true,
	["-m"] = true, ["--max-count"] = true,
	["-d"] = true, ["--max-depth"] = true,
}

-- Split leading rg flags off the argument; the rest (spaces included) is the pattern.
local function parse(args)
	local flags = {}
	local rest = vim.trim(args)
	while rest:sub(1, 1) == "-" do
		local tok, after = rest:match("^(%S+)%s*(.*)$")
		if tok == "--" then
			rest = after
			break
		end
		flags[#flags + 1] = tok
		rest = after
		if value_flags[tok] then
			local val, after2 = rest:match("^(%S+)%s*(.*)$")
			if val then
				flags[#flags + 1] = val
				rest = after2
			end
		end
	end
	return flags, rest
end

local function search(args)
	if vim.fn.executable("rg") ~= 1 then
		return vim.notify("rg is not on PATH", vim.log.levels.ERROR)
	end
	local flags, pattern = parse(args)
	if pattern == "" then
		return vim.notify("Rg: missing pattern", vim.log.levels.ERROR)
	end
	local cwd = vim.fn.getcwd()
	local cmd = { "rg", "--vimgrep", "--smart-case" }
	vim.list_extend(cmd, flags)
	vim.list_extend(cmd, { "--", pattern, "." })

	vim.system(cmd, { cwd = cwd, text = true }, function(result)
		vim.schedule(function()
			if result.code > 1 then -- 0 = matches, 1 = none
				return vim.notify(vim.trim(result.stderr or "rg failed"), vim.log.levels.ERROR)
			end
			local lines = vim.split(result.stdout or "", "\r?\n", { trimempty = true })
			if #lines == 0 then
				return vim.notify("No matches for " .. pattern, vim.log.levels.WARN)
			end
			local items = {}
			for _, line in ipairs(lines) do
				-- .\path\file.cpp:12:5:text  (paths are relative to cwd)
				local file, lnum, col, text = line:match("^%.[\\/](.-):(%d+):(%d+):(.*)$")
				if file then
					items[#items + 1] = {
						filename = vim.fs.joinpath(cwd, file),
						lnum = tonumber(lnum),
						col = tonumber(col),
						text = text,
					}
				end
			end
			vim.fn.setqflist({}, " ", { title = "rg " .. pattern, items = items })

			require("qfjump").fresh(vim.fn.getqflist({ id = 0 }).id)
			local win = vim.api.nvim_get_current_win()
			vim.cmd("botright copen 12")
			if vim.api.nvim_win_is_valid(win) then
				vim.api.nvim_set_current_win(win)
			end
			vim.notify(#lines .. " match(es) for " .. pattern)
		end)
	end)
end

function M.setup()
	vim.api.nvim_create_user_command("Rg", function(opts)
		search(opts.args)
	end, { nargs = "+", desc = "ripgrep the current directory into quickfix" })

	vim.cmd([[cnoreabbrev <expr> rg (getcmdtype() == ':' && getcmdline() ==# 'rg') ? 'Rg' : 'rg']])
end

return M
