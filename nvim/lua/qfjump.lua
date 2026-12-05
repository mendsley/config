-- F8 / Shift-F8: step through the current quickfix list (build output, :Rg
-- matches, ...), wrapping around. If the list has errors only those are
-- visited, else only warnings, else every entry with a location.
local M = {}

local fresh_id = nil -- list that was just filled and has not been stepped through yet

-- Producers call this after creating a list so the first F8 lands on its
-- first entry instead of its second.
function M.fresh(id)
	fresh_id = id
end

function M.jump(direction)
	local list = vim.fn.getqflist({ id = 0, idx = 0, items = 1 })
	local items = list.items or {}
	local count = #items

	local function has(kind)
		for _, item in ipairs(items) do
			if item.valid == 1 and item.type:upper() == kind then
				return true
			end
		end
	end
	local want = has("E") and "E" or has("W") and "W" or nil

	local from = list.idx or 0
	if fresh_id and list.id == fresh_id then
		from = direction > 0 and 0 or count + 1
	end

	for step = 1, count do
		local i = ((from - 1 + direction * step) % count) + 1
		local item = items[i]
		if item.valid == 1 and (not want or item.type:upper() == want) then
			fresh_id = nil
			vim.cmd("cc " .. i)
			return
		end
	end
	vim.notify("Nothing to jump to in the quickfix list")
end

function M.setup()
	vim.keymap.set("n", "<F8>", function()
		M.jump(1)
	end, { desc = "Next quickfix entry" })
	vim.keymap.set("n", "<S-F8>", function()
		M.jump(-1)
	end, { desc = "Previous quickfix entry" })
end

return M
