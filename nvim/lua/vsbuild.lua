-- Visual Studio style builds: MSBuild output streamed into the quickfix list.
--
--   <C-F7>    compile the current file
--   <C-b>     build the project that owns the current file
--   <C-S-b>   build the solution
--   <F8> / <S-F8> step through the errors (see qfjump.lua)
--
--   :Solution [path]                 show / pin the solution to build
--   :BuildConfig [config [platform]] pick the solution's active configuration
--                                    (no arguments: choose from a list)
--   :CompileCommands                 regenerate clangd's compile database
--   :BuildCancel                     kill the running build
--
-- The active configuration is remembered per solution and drives everything:
-- the builds, the include lookup of gotoinclude.lua, and clangd, which is fed
-- a compile_commands.json generated from the projects (kept outside the source
-- tree, see M.compile_db_dir) and refreshed when the configuration or the
-- project files change.
local M = {}

local uv = vim.uv or vim.loop

local state_file = vim.fs.joinpath(vim.fn.stdpath("state"), "vsbuild.json")
-- persisted:
--   config/platform  preference for solutions without a choice of their own
--   configs          lowercase sln path -> { config, platform }
--   choices          which .sln was picked in directories with several
--   db               lowercase sln path -> { sig, dir } of its compile database
local state = { config = "Debug", platform = "x64", configs = {}, choices = {}, db = {} }

local override = nil -- solution pinned with :Solution <path> (this session)
local last_solution = nil -- used when the current buffer is not a file
local job = nil -- running build
local cancelled = false
local qf = { id = nil }
local msbuild_exe = nil
local sln_cache = {} -- sln path -> { stamp, projects }
local proj_cache = {} -- vcxproj path -> { stamp, files }
local eval_cache = {} -- vcxproj path -> MSBuild's evaluation of it
local eval_pending = {} -- evaluation key -> callbacks waiting on it
local db_generating = {} -- sln path -> true while its compile database is being written
local db_checked = {} -- sln path -> true once checked for staleness this session
local last_include_dirs = nil -- for headers that belong to no project
local owner_cache = {} -- source directory -> solution that owns its files

local function notify(msg, level)
	vim.notify(msg, level or vim.log.levels.INFO, { title = "Build" })
end

local function read_file(path)
	local f = io.open(path, "rb")
	if not f then
		return nil
	end
	local text = f:read("*a")
	f:close()
	return text
end

local function load_state()
	local ok, saved = pcall(vim.json.decode, read_file(state_file) or "")
	if ok and type(saved) == "table" then
		state = vim.tbl_extend("force", state, saved)
	end
end

local function save_state()
	local f = io.open(state_file, "w")
	if f then
		f:write(vim.json.encode(state))
		f:close()
	end
end

local function is_abs(path)
	return path:match("^%a:[\\/]") ~= nil or path:match("^[\\/]") ~= nil
end

local function stamp(path)
	local st = uv.fs_stat(path)
	return st and (st.mtime.sec .. ":" .. st.mtime.nsec .. ":" .. st.size)
end

---------------------------------------------------------------------------
-- Finding the solution
---------------------------------------------------------------------------

local function is_solution(name)
	return name:lower():match("%.slnx?$") ~= nil
end

-- Solutions in `dir` and in its immediate subdirectories. The latter covers
-- generated solutions that live beside the sources (premake's VS2022/, build/).
local function solutions_near(dir)
	local found = {}
	for name, kind in vim.fs.dir(dir) do
		if kind == "file" and is_solution(name) then
			found[#found + 1] = vim.fs.joinpath(dir, name)
		elseif kind == "directory" and name:sub(1, 1) ~= "." then
			local sub = vim.fs.joinpath(dir, name)
			for child, child_kind in vim.fs.dir(sub) do
				if child_kind == "file" and is_solution(child) then
					found[#found + 1] = vim.fs.joinpath(sub, child)
				end
			end
		end
	end
	return found
end

local function current_file()
	local name = vim.api.nvim_buf_get_name(0)
	if name ~= "" and vim.bo.buftype == "" then
		return vim.fs.normalize(name)
	end
end

local solution_projects, project_files -- defined below

local function owns(sln, file)
	local key = file:lower()
	for _, proj in ipairs(solution_projects(sln)) do
		if project_files(proj)[key] then
			return true
		end
	end
	return false
end

-- Resolution order:
--   1. the :Solution pin
--   2. walking up from the current file to the repository root, the first
--      solution (in that directory or one level below it) with a project
--      that lists the file
--   3. the solution used last (file not in any project, or not in a file)
--   4. the nearest solution found on that walk
-- opts.on_none: called instead of reporting an error when there is no solution
-- opts.no_prompt: give up silently rather than ask which of several to use
local function with_solution(callback, opts)
	opts = opts or {}
	local on_none = opts.on_none
	local function done(sln)
		last_solution = vim.fs.normalize(sln)
		callback(last_solution)
	end

	if override then
		return done(override)
	end

	local file = current_file()
	if not file and last_solution then
		return done(last_solution)
	end

	local start = file and vim.fs.dirname(file) or vim.fs.normalize(vim.fn.getcwd())
	local cached = owner_cache[start]
	if cached and uv.fs_stat(cached) then
		return done(cached)
	end

	local owners, nearest, found_dir
	local dir = start
	while dir do
		local slns = solutions_near(dir)
		if #slns > 0 then
			if not nearest then
				nearest, found_dir = slns, dir
			end
			local mine = file and vim.tbl_filter(function(sln)
				return owns(sln, file)
			end, slns) or {}
			if #mine > 0 then
				owners, found_dir = mine, dir
				break
			end
		end
		local parent = vim.fs.dirname(dir)
		if uv.fs_stat(vim.fs.joinpath(dir, ".git")) or not parent or parent == dir then
			break
		end
		dir = parent
	end

	local slns = owners or (last_solution and { last_solution }) or nearest
	if not slns then
		if on_none then
			return on_none()
		end
		return notify("No .sln found for " .. start .. " (use :Solution <path>)", vim.log.levels.ERROR)
	end

	local function chosen(sln)
		if owners then
			owner_cache[start] = sln
		end
		done(sln)
	end

	if #slns == 1 then
		return chosen(slns[1])
	end
	local key = found_dir:lower()
	local saved = state.choices[key]
	if saved and uv.fs_stat(saved) then
		return chosen(saved)
	end
	if opts.no_prompt then
		return
	end
	vim.ui.select(slns, {
		prompt = "Solution to build:",
		format_item = function(path)
			return vim.fs.relpath(found_dir, path) or path
		end,
	}, function(choice)
		if choice then
			state.choices[key] = choice
			save_state()
			chosen(choice)
		end
	end)
end

---------------------------------------------------------------------------
-- Mapping a source file to its project
---------------------------------------------------------------------------

function solution_projects(sln)
	local s = stamp(sln)
	local cached = sln_cache[sln]
	if cached and cached.stamp == s then
		return cached.projects
	end

	local text = read_file(sln) or ""
	local dir = vim.fs.dirname(sln)
	local projects = {}
	local function add(rel)
		if rel:lower():match("%.vcxproj$") then
			projects[#projects + 1] = vim.fs.normalize(is_abs(rel) and rel or vim.fs.joinpath(dir, rel))
		end
	end
	for rel in text:gmatch('Project%("{[^}]*}"%)%s*=%s*"[^"]*",%s*"([^"]*)"') do -- .sln
		add(rel)
	end
	for rel in text:gmatch('<Project%s[^>]-Path="([^"]*)"') do -- .slnx
		add(rel)
	end

	-- "Debug|Win32 = Debug|Win32" lines (.sln only)
	local configs = {}
	local section = text:match("GlobalSection%(SolutionConfigurationPlatforms%)[^\n]*\n(.-)EndGlobalSection") or ""
	for config, platform in section:gmatch("%s*([^|\r\n]+)|([^=\r\n]-)%s*=") do
		configs[#configs + 1] = { config = config, platform = platform }
	end

	sln_cache[sln] = { stamp = s, projects = projects, configs = configs }
	return projects
end

local function solution_configs(sln)
	solution_projects(sln)
	return sln_cache[sln].configs
end

-- The active configuration of `sln`: the one chosen for it with :BuildConfig,
-- else the global preference. If the solution does not have that pair, the
-- same configuration on a platform it does have, else its first.
local function effective_config(sln)
	local want = state.configs[sln:lower()] or state
	local configs = solution_configs(sln)
	local same_config
	for _, c in ipairs(configs) do
		if c.config:lower() == want.config:lower() then
			if c.platform:lower() == want.platform:lower() then
				return c.config, c.platform
			end
			same_config = same_config or c
		end
	end
	local pick = same_config or configs[1]
	if pick then
		return pick.config, pick.platform
	end
	return want.config, want.platform
end

-- normalized lowercase path -> { include = <item spec as MSBuild sees it>, compile = bool }
function project_files(proj)
	local s = stamp(proj)
	local cached = proj_cache[proj]
	if cached and cached.stamp == s then
		return cached.files
	end

	local dir = vim.fs.dirname(proj)
	local native_dir = dir:gsub("/", "\\") .. "\\"
	local files = {}
	for kind, include in (read_file(proj) or ""):gmatch('<(Cl%a+)%s+Include="([^"]+)"') do
		local spec = include
			:gsub("%$%(MSBuildThisFileDirectory%)", function()
				return native_dir
			end)
			:gsub("%$%(ProjectDir%)", function()
				return native_dir
			end)
		if not spec:find("[%$%*]") then
			local path = is_abs(spec) and spec or vim.fs.joinpath(dir, spec)
			files[vim.fs.normalize(path):lower()] = { include = spec, compile = kind == "ClCompile" }
		end
	end

	proj_cache[proj] = { stamp = s, files = files }
	return files
end

local function project_for(sln, file)
	local key = file:lower()
	for _, proj in ipairs(solution_projects(sln)) do
		local hit = project_files(proj)[key]
		if hit then
			return proj, hit
		end
	end

	-- not listed explicitly (wildcards, generated projects): nearest .vcxproj
	local found = vim.fs.find(function(name)
		return name:lower():match("%.vcxproj$") ~= nil
	end, { path = vim.fs.dirname(file), upward = true, type = "file" })
	if found[1] then
		local proj = vim.fs.normalize(found[1])
		local rel = vim.fs.relpath(vim.fs.dirname(proj), file) or file
		local ext = file:lower():match("%.(%w+)$") or ""
		return proj,
			{
				include = (rel:gsub("/", "\\")),
				compile = vim.tbl_contains({ "c", "cc", "cpp", "cxx", "ixx", "cppm" }, ext),
			}
	end
end

---------------------------------------------------------------------------
-- Running MSBuild
---------------------------------------------------------------------------

local function find_msbuild()
	if vim.g.vsbuild_msbuild then
		return vim.g.vsbuild_msbuild
	end
	if msbuild_exe then
		return msbuild_exe
	end

	local vswhere = (vim.env["ProgramFiles(x86)"] or "C:\\Program Files (x86)")
		.. "\\Microsoft Visual Studio\\Installer\\vswhere.exe"
	if uv.fs_stat(vswhere) then
		for _, prerelease in ipairs({ false, true }) do
			local cmd = { vswhere, "-latest", "-products", "*", "-requires", "Microsoft.Component.MSBuild" }
			if prerelease then
				cmd[#cmd + 1] = "-prerelease"
			end
			vim.list_extend(cmd, { "-find", "MSBuild\\**\\Bin\\MSBuild.exe" })
			local ok, result = pcall(function()
				return vim.system(cmd, { text = true }):wait()
			end)
			local first = ok and vim.trim(vim.split(result.stdout or "", "\n")[1] or "") or ""
			if first ~= "" then
				msbuild_exe = first
				return msbuild_exe
			end
		end
	end

	if vim.fn.executable("msbuild") == 1 then
		msbuild_exe = "msbuild"
	end
	return msbuild_exe
end

-- Turn one line of MSBuild output into a quickfix item.
local function parse_line(line)
	local text = line:gsub("^%s*%d+>", "") -- "  3>" node prefix under -m
	local proj
	text = text:gsub("%s*%[([^%[%]]+proj)%]%s*$", function(path) -- trailing " [x.vcxproj]"
		proj = path
		return ""
	end)

	local function severity(kind)
		kind = kind:lower()
		return kind:find("error") and "E"
			or kind:find("warning") and "W"
			or (kind:find("note") or kind:find("message")) and "I"
			or nil
	end

	-- file(line[,col]): error C2065: message
	local file, lnum, col, kind, msg = text:match("^%s*(.-)%((%d+),?(%d*)[%d,]*%)%s*:%s+(.-)%s*:%s*(.*)$")
	if file and kind:match("^[%a ]+%w*$") and severity(kind) then
		if not is_abs(file) and proj then
			file = vim.fs.joinpath(vim.fs.dirname(proj), file)
		end
		return {
			filename = vim.fs.normalize(file),
			lnum = tonumber(lnum),
			col = tonumber(col) or 0,
			type = severity(kind),
			text = kind .. ": " .. msg,
			valid = 1,
		}
	end

	-- foo.obj : error LNK2019: message   /   LINK : fatal error LNK1104: message
	file, kind = text:match("^%s*(.-)%s*:%s+(.-)%s*:")
	if file and kind:match("^[%a ]+%u+%d+$") and severity(kind) and severity(kind) ~= "I" then
		return { text = vim.trim(text), type = severity(kind), valid = 1 }
	end

	return { text = line }
end

local function append(lines, counts)
	if #lines == 0 or not qf.id then
		return
	end
	local items = {}
	for _, line in ipairs(lines) do
		local item = parse_line(line)
		if counts and item.type and counts[item.type] then
			counts[item.type] = counts[item.type] + 1
		end
		items[#items + 1] = item
	end
	vim.fn.setqflist({}, "a", { id = qf.id, items = items })

	-- keep the output scrolled to the bottom unless the user is in it
	local info = vim.fn.getqflist({ id = qf.id, winid = 0, size = 0 })
	if info.winid and info.winid ~= 0 and info.winid ~= vim.api.nvim_get_current_win() then
		pcall(vim.api.nvim_win_set_cursor, info.winid, { info.size, 0 })
	end
end

local function run(title, cwd, args)
	if job then
		return notify("A build is already running (:BuildCancel to stop it)", vim.log.levels.WARN)
	end
	local exe = find_msbuild()
	if not exe then
		return notify("MSBuild.exe not found (set vim.g.vsbuild_msbuild)", vim.log.levels.ERROR)
	end

	vim.cmd("silent! wall")

	local cmd = { exe, "-nologo", "-v:m", "-nr:false" }
	vim.list_extend(cmd, args)

	vim.fn.setqflist({}, " ", { title = title, items = { { text = table.concat(cmd, " ") } } })
	qf.id = vim.fn.getqflist({ id = 0 }).id
	require("qfjump").fresh(qf.id)
	local win = vim.api.nvim_get_current_win()
	vim.cmd("botright copen 12")
	if vim.api.nvim_win_is_valid(win) then
		vim.api.nvim_set_current_win(win)
	end

	local counts = { E = 0, W = 0 }
	local started = uv.hrtime()
	cancelled = false

	local function reader()
		local pending = ""
		return function(_, data)
			if not data then
				if pending ~= "" then
					local rest = pending
					pending = ""
					vim.schedule(function()
						append({ rest }, counts)
					end)
				end
				return
			end
			local lines = {}
			pending = (pending .. data):gsub("([^\n]*)\n", function(line)
				lines[#lines + 1] = (line:gsub("\r$", ""))
				return ""
			end)
			vim.schedule(function()
				append(lines, counts)
			end)
		end
	end

	local ok, handle = pcall(vim.system, cmd, { cwd = cwd, stdout = reader(), stderr = reader() }, function(result)
		vim.schedule(function()
			job = nil
			local seconds = (uv.hrtime() - started) / 1e9
			local failed = result.code ~= 0
			local verdict = cancelled and "cancelled" or failed and "FAILED" or "succeeded"
			local summary = string.format(
				"%s %s: %d error(s), %d warning(s) in %.1fs",
				title,
				verdict,
				counts.E,
				counts.W,
				seconds
			)
			append({ "========== " .. summary .. " ==========" })
			notify(
				summary,
				(failed and not cancelled) and vim.log.levels.ERROR
					or (counts.W > 0 or cancelled) and vim.log.levels.WARN
					or vim.log.levels.INFO
			)
		end)
	end)
	if not ok then
		return notify("Failed to start MSBuild: " .. tostring(handle), vim.log.levels.ERROR)
	end
	job = handle
end

local function common_props(sln, for_project)
	-- solutions call 32-bit "x86", C++ projects call it "Win32"
	local config, platform = effective_config(sln)
	if for_project and platform:lower() == "x86" then
		platform = "Win32"
	end
	local props = { "-p:Configuration=" .. config, "-p:Platform=" .. platform }
	if for_project then
		-- what Visual Studio would define when building inside the solution
		local dir = vim.fs.dirname(sln):gsub("/", "\\") .. "\\"
		vim.list_extend(props, {
			"-p:SolutionDir=" .. dir,
			"-p:SolutionPath=" .. (sln:gsub("/", "\\")),
			"-p:SolutionName=" .. vim.fn.fnamemodify(sln, ":t:r"),
			"-p:SolutionFileName=" .. vim.fs.basename(sln),
			"-p:SolutionExt=." .. vim.fn.fnamemodify(sln, ":e"),
		})
	end
	return props
end

local function label(sln)
	local config, platform = effective_config(sln)
	return " [" .. config .. "|" .. platform .. "]"
end

function M.build_solution()
	with_solution(function(sln)
		M.sync_compile_db(sln)
		local args = { sln, "-m" }
		vim.list_extend(args, common_props(sln, false))
		run("Build " .. vim.fs.basename(sln) .. label(sln), vim.fs.dirname(sln), args)
	end)
end

local function with_project(callback)
	local file = current_file()
	if not file then
		return notify("Current buffer is not a file", vim.log.levels.WARN)
	end
	with_solution(function(sln)
		local proj, hit = project_for(sln, file)
		if not proj then
			return notify(
				vim.fs.basename(file) .. " is not in any project of " .. vim.fs.basename(sln),
				vim.log.levels.ERROR
			)
		end
		M.sync_compile_db(sln)
		callback(sln, proj, hit, file)
	end)
end

function M.build_project()
	with_project(function(sln, proj)
		local args = { proj, "-m" }
		vim.list_extend(args, common_props(sln, true))
		run("Build " .. vim.fs.basename(proj) .. label(sln), vim.fs.dirname(proj), args)
	end)
end

function M.compile_file()
	with_project(function(sln, proj, hit, file)
		if not hit.compile then
			return notify(vim.fs.basename(file) .. " is not a compiled source file", vim.log.levels.WARN)
		end
		local args = { proj, "-t:ClCompile", "-p:SelectedFiles=" .. hit.include }
		vim.list_extend(args, common_props(sln, true))
		run("Compile " .. vim.fs.basename(file) .. label(sln), vim.fs.dirname(proj), args)
	end)
end

---------------------------------------------------------------------------
-- Project evaluation: what the compiler is really given
---------------------------------------------------------------------------

local function split_dirs(base, list, into)
	for dir in (type(list) == "string" and list or ""):gmatch("[^;]+") do
		dir = vim.trim(dir)
		if dir ~= "" then
			into[#into + 1] = vim.fs.normalize(is_abs(dir) and dir or vim.fs.joinpath(base, dir))
		end
	end
	return into
end

-- Has MSBuild evaluate `proj` (no build) in the solution's active
-- configuration, so property sheets and macros are resolved for real. Calls
-- back with { items = <ClCompile items with metadata>, system = <toolset and
-- SDK include directories> } or nil. Cached until the project file or the
-- configuration changes.
local function evaluate(sln, proj, callback)
	local exe = find_msbuild()
	if not exe then
		return callback(nil)
	end
	local config, platform = effective_config(sln)
	local key = table.concat({ proj, stamp(proj) or "", config, platform }, "|")
	local cached = eval_cache[proj]
	if cached and cached.key == key then
		return callback(cached)
	end
	if eval_pending[key] then
		table.insert(eval_pending[key], callback)
		return
	end
	eval_pending[key] = { callback }

	local cmd = { exe, proj, "-nologo", "-getProperty:IncludePath", "-getItem:ClCompile" }
	vim.list_extend(cmd, common_props(sln, true))
	vim.system(cmd, { cwd = vim.fs.dirname(proj), text = true }, function(result)
		vim.schedule(function()
			local waiting = eval_pending[key]
			eval_pending[key] = nil
			local entry
			local ok, data = pcall(vim.json.decode, result.stdout or "", { luanil = { object = true, array = true } })
			if result.code == 0 and ok and type(data) == "table" then
				entry = {
					key = key,
					proj = proj,
					items = (data.Items or {}).ClCompile or {},
					system = split_dirs(vim.fs.dirname(proj), (data.Properties or {}).IncludePath, {}),
				}
				eval_cache[proj] = entry
			end
			for _, waiter in ipairs(waiting) do
				waiter(entry)
			end
		end)
	end)
end

-- Calls back with the include search path the compiler would use for `file`:
-- its project's AdditionalIncludeDirectories followed by the toolset / SDK
-- directories, or nil when there is no solution. (Used by gotoinclude.lua.)
function M.include_dirs(file, callback)
	with_solution(function(sln)
		local proj = project_for(sln, file)
		if not proj then
			return callback(last_include_dirs)
		end
		evaluate(sln, proj, function(entry)
			if not entry then
				notify("Could not evaluate " .. vim.fs.basename(proj), vim.log.levels.WARN)
				return callback(last_include_dirs)
			end
			local item = entry.items[1] -- headers: assume the first source's settings
			local key = file:lower()
			for _, candidate in ipairs(entry.items) do
				if candidate.FullPath and vim.fs.normalize(candidate.FullPath):lower() == key then
					item = candidate
					break
				end
			end
			local dirs = split_dirs(vim.fs.dirname(proj), item and item.AdditionalIncludeDirectories, {})
			last_include_dirs = vim.list_extend(dirs, entry.system)
			callback(last_include_dirs)
		end)
	end, {
		on_none = function()
			callback(nil)
		end,
	})
end

---------------------------------------------------------------------------
-- clangd compile database
---------------------------------------------------------------------------

local function db_dir(sln)
	return vim.fs.joinpath(vim.fn.stdpath("cache"), "vsbuild", vim.fn.sha256(sln:lower()):sub(1, 16))
end

local function db_file(dir)
	return vim.fs.joinpath(dir, "compile_commands.json")
end

-- Changes whenever the database would: configuration, solution, any project.
local function db_signature(sln)
	local config, platform = effective_config(sln)
	local parts = { config, platform, stamp(sln) or "" }
	for _, proj in ipairs(solution_projects(sln)) do
		parts[#parts + 1] = stamp(proj) or ""
	end
	return vim.fn.sha256(table.concat(parts, "|"))
end

local targets = { win32 = "i686", x86 = "i686", x64 = "x86_64", arm64 = "aarch64", arm64ec = "arm64ec" }
local runtimes = {
	MultiThreaded = "/MT",
	MultiThreadedDebug = "/MTd",
	MultiThreadedDLL = "/MD",
	MultiThreadedDebugDLL = "/MDd",
}
local exceptions = { Sync = "/EHsc", Async = "/EHa", SyncCThrow = "/EHs" }
local standards = {
	stdcpp14 = "/std:c++14",
	stdcpp17 = "/std:c++17",
	stdcpp20 = "/std:c++20",
	stdcpp23 = "/std:c++latest",
	stdcpplatest = "/std:c++latest",
	stdc11 = "/std:c11",
	stdc17 = "/std:c17",
}

-- One ClCompile item as a clang-cl command line (cl.exe syntax, which is what
-- clangd expects for MSVC code). Only what affects parsing is carried over.
local function compile_arguments(item, entry, platform, proj_dir)
	local args = { "clang-cl", "--target=" .. (targets[platform:lower()] or "x86_64") .. "-pc-windows-msvc" }
	local function add(flag)
		args[#args + 1] = flag
	end
	local function each(list, fn)
		for value in (type(list) == "string" and list or ""):gmatch("[^;]+") do
			value = vim.trim(value)
			if value ~= "" then
				fn(value)
			end
		end
	end

	for _, dir in ipairs(split_dirs(proj_dir, item.AdditionalIncludeDirectories, {})) do
		add("/I" .. dir)
	end
	for _, dir in ipairs(entry.system) do
		add("/imsvc")
		add(dir)
	end
	each(item.PreprocessorDefinitions, function(define)
		add("/D" .. define)
	end)
	each(item.UndefinePreprocessorDefinitions, function(define)
		add("/U" .. define)
	end)
	each(item.ForcedIncludeFiles, function(file)
		add("/FI" .. file)
	end)

	local as_c = item.CompileAs == "CompileAsC"
		or (item.CompileAs ~= "CompileAsCpp" and (item.FullPath or ""):lower():match("%.c$") ~= nil)
	if item.CompileAs == "CompileAsC" then
		add("/TC")
	elseif item.CompileAs == "CompileAsCpp" then
		add("/TP")
	end
	local standard = standards[as_c and item.LanguageStandard_C or item.LanguageStandard]
	if standard then
		add(standard)
	end

	if runtimes[item.RuntimeLibrary] then
		add(runtimes[item.RuntimeLibrary])
	end
	if exceptions[item.ExceptionHandling] then
		add(exceptions[item.ExceptionHandling])
	end
	if item.RuntimeTypeInfo == "false" then
		add("/GR-")
	end
	if item.TreatWChar_tAsBuiltInType == "false" then
		add("/Zc:wchar_t-")
	end
	if item.ForceConformanceInForLoopScope == "false" then
		add("/Zc:forScope-")
	end
	if item.ConformanceMode == "true" then
		add("/permissive-")
	end
	local pack = (item.StructMemberAlignment or ""):match("^(%d+)Bytes?$")
	if pack then
		add("/Zp" .. pack)
	end
	for option in (type(item.AdditionalOptions) == "string" and item.AdditionalOptions or ""):gmatch("%S+") do
		add(option)
	end

	add(vim.fs.normalize(item.FullPath))
	return args
end

-- clangd reads the database once at startup, so restart it afterwards.
local function restart_clangd()
	local clients = vim.lsp.get_clients({ name = "clangd" })
	if #clients == 0 then
		return
	end
	local buffers = {}
	for _, client in ipairs(clients) do
		for buf in pairs(client.attached_buffers) do
			buffers[buf] = true
		end
		-- polite shutdown: a forced stop only kills mason's clangd.cmd wrapper,
		-- not clangd itself, and reports the server as crashed
		client:stop()
	end

	-- once the old servers are gone, replay FileType so vim.lsp.enable() starts
	-- a new one for each buffer they were attached to
	local tries = 0
	local function reattach()
		tries = tries + 1
		local alive = false
		for _, client in ipairs(clients) do
			if vim.lsp.get_client_by_id(client.id) and not client:is_stopped() then
				alive = true
			end
		end
		if alive and tries < 100 then
			return vim.defer_fn(reattach, 100)
		end
		for buf in pairs(buffers) do
			if vim.api.nvim_buf_is_loaded(buf) then
				local opts = { group = "nvim.lsp.enable", buffer = buf, modeline = false }
				if not pcall(vim.api.nvim_exec_autocmds, "FileType", opts) then
					opts.group = nil
					pcall(vim.api.nvim_exec_autocmds, "FileType", opts)
				end
			end
		end
	end
	vim.defer_fn(reattach, 100)
end

local function generate_db(sln)
	if db_generating[sln] then
		return
	end
	local projects = solution_projects(sln)
	if #projects == 0 or not find_msbuild() then
		return
	end
	db_generating[sln] = true

	local config, platform = effective_config(sln)
	local signature = db_signature(sln)
	local started = uv.hrtime()
	local entries, failed, next_index, active, finished = {}, 0, 1, 0, false
	notify(("clangd: reading %d projects of %s [%s|%s]..."):format(#projects, vim.fs.basename(sln), config, platform))

	local function finish()
		finished = true
		db_generating[sln] = nil
		local dir = db_dir(sln)
		vim.fn.mkdir(dir, "p")
		local f = io.open(db_file(dir) .. ".tmp", "w")
		if not f then
			return notify("Cannot write " .. db_file(dir), vim.log.levels.ERROR)
		end
		f:write(vim.json.encode(entries))
		f:close()
		uv.fs_rename(db_file(dir) .. ".tmp", db_file(dir))

		state.db[sln:lower()] = { sig = signature, dir = dir }
		save_state()
		notify(
			("clangd: %d files from %d projects [%s|%s] in %.1fs%s"):format(
				#entries,
				#projects - failed,
				config,
				platform,
				(uv.hrtime() - started) / 1e9,
				failed > 0 and (" (%d projects could not be evaluated)"):format(failed) or ""
			),
			failed > 0 and vim.log.levels.WARN or vim.log.levels.INFO
		)
		restart_clangd()
	end

	local function pump()
		while not finished and active < 6 and next_index <= #projects do
			local proj = projects[next_index]
			next_index = next_index + 1
			active = active + 1
			evaluate(sln, proj, function(entry)
				active = active - 1
				if entry then
					local proj_dir = vim.fs.dirname(proj)
					for _, item in ipairs(entry.items) do
						if item.FullPath and item.ExcludedFromBuild ~= "true" then
							entries[#entries + 1] = {
								directory = proj_dir,
								file = vim.fs.normalize(item.FullPath),
								arguments = compile_arguments(item, entry, platform, proj_dir),
							}
						end
					end
				else
					failed = failed + 1
				end
				if finished then
					return
				elseif next_index > #projects and active == 0 then
					finish()
				else
					pump()
				end
			end)
		end
	end
	pump()
end

-- Regenerate the solution's compile database if it is missing or out of date
-- (always, with `force`).
function M.sync_compile_db(sln, force)
	db_checked[sln] = true
	local record = state.db[sln:lower()]
	if
		not force
		and type(record) == "table"
		and record.sig == db_signature(sln)
		and uv.fs_stat(db_file(record.dir))
	then
		return
	end
	generate_db(sln)
end

-- For clangd's `compilationDatabasePath`: the directory holding the generated
-- database of a solution under `root`, unless the tree has its own.
function M.compile_db_dir(root)
	if not root then
		return nil
	end
	root = vim.fs.normalize(root)
	for _, own in ipairs({ "compile_commands.json", "build/compile_commands.json" }) do
		if uv.fs_stat(vim.fs.joinpath(root, own)) then
			return nil
		end
	end
	local prefix = root:lower():gsub("/$", "") .. "/"
	local found
	for sln, record in pairs(state.db) do
		if type(record) == "table" and vim.startswith(sln, prefix) and uv.fs_stat(db_file(record.dir)) then
			if last_solution and last_solution:lower() == sln then
				return record.dir
			end
			found = found or record.dir
		end
	end
	return found
end

---------------------------------------------------------------------------
-- :BuildConfig
---------------------------------------------------------------------------

local function set_config(sln, config, platform)
	state.configs[sln:lower()] = { config = config, platform = platform }
	save_state()
	notify(vim.fs.basename(sln) .. " is now " .. config .. "|" .. platform)
	M.sync_compile_db(sln)
end

local function build_config_command(opts)
	with_solution(function(sln)
		local configs = solution_configs(sln)
		local current_config, current_platform = effective_config(sln)

		if #opts.fargs == 0 then
			if #configs == 0 then
				return notify(vim.fs.basename(sln) .. " is " .. current_config .. "|" .. current_platform)
			end
			vim.ui.select(configs, {
				prompt = ("Configuration for %s (now %s|%s):"):format(
					vim.fs.basename(sln),
					current_config,
					current_platform
				),
				format_item = function(c)
					return c.config .. "|" .. c.platform
				end,
			}, function(choice)
				if choice then
					set_config(sln, choice.config, choice.platform)
				end
			end)
			return
		end

		-- "Release", "Release x64" or "Release|x64"
		local config, platform = opts.fargs[1], opts.fargs[2]
		if config:find("|", 1, true) then
			config, platform = config:match("^(.-)|(.*)$")
		end
		if #configs == 0 then -- .slnx: nothing to validate against
			return set_config(sln, config, platform or current_platform)
		end
		local same_config
		for _, c in ipairs(configs) do
			if c.config:lower() == config:lower() then
				if c.platform:lower() == (platform or current_platform):lower() then
					return set_config(sln, c.config, c.platform)
				end
				same_config = same_config or c
			end
		end
		if same_config and not platform then
			return set_config(sln, same_config.config, same_config.platform)
		end
		local names = vim.tbl_map(function(c)
			return c.config .. "|" .. c.platform
		end, configs)
		notify(
			("%s has no %s|%s. Available: %s"):format(
				vim.fs.basename(sln),
				config,
				platform or current_platform,
				table.concat(names, ", ")
			),
			vim.log.levels.ERROR
		)
	end)
end

local function complete_build_config(arg_lead)
	local sln = override or last_solution
	local names = {}
	for _, c in ipairs(sln and solution_configs(sln) or {}) do
		local name = c.config .. "|" .. c.platform
		if vim.startswith(name:lower(), arg_lead:lower()) then
			names[#names + 1] = name
		end
	end
	return names
end

function M.cancel()
	if not job then
		return notify("No build is running")
	end
	cancelled = true
	-- /T: MSBuild's cl.exe / link.exe children have to go too
	vim.system({ "taskkill", "/T", "/F", "/PID", tostring(job.pid) })
end

---------------------------------------------------------------------------
-- Setup
---------------------------------------------------------------------------

function M.setup()
	load_state()

	local map = vim.keymap.set
	map({ "n", "i" }, "<C-F7>", M.compile_file, { desc = "Compile current file" })
	map({ "n", "i" }, "<C-b>", M.build_project, { desc = "Build current project" })
	map({ "n", "i" }, "<C-S-b>", M.build_solution, { desc = "Build solution" })

	vim.api.nvim_create_user_command("Solution", function(opts)
		if opts.args ~= "" then
			local path = vim.fs.normalize(vim.fn.fnamemodify(opts.args, ":p"))
			if not uv.fs_stat(path) then
				return notify("No such file: " .. path, vim.log.levels.ERROR)
			end
			override = path
		end
		with_solution(function(sln)
			notify("Solution: " .. sln .. label(sln) .. (override and " (pinned)" or " (auto-detected)"))
		end)
	end, { nargs = "?", complete = "file", desc = "Show or pin the solution to build" })

	vim.api.nvim_create_user_command("BuildConfig", build_config_command, {
		nargs = "*",
		complete = complete_build_config,
		desc = "Show or set the solution's configuration and platform",
	})

	vim.api.nvim_create_user_command("CompileCommands", function()
		with_solution(function(sln)
			M.sync_compile_db(sln, true)
		end)
	end, { desc = "Regenerate clangd's compile database from the solution" })

	-- first C/C++ file of a solution each session: make sure clangd's compile
	-- database matches the solution's current configuration and projects
	vim.api.nvim_create_autocmd("FileType", {
		pattern = { "c", "cpp" },
		callback = function(args)
			vim.schedule(function()
				if not vim.api.nvim_buf_is_valid(args.buf) or vim.api.nvim_get_current_buf() ~= args.buf then
					return
				end
				if not current_file() then
					return
				end
				with_solution(function(sln)
					if not db_checked[sln] then
						M.sync_compile_db(sln)
					end
				end, { no_prompt = true, on_none = function() end })
			end)
		end,
	})

	vim.api.nvim_create_user_command("BuildCancel", M.cancel, { desc = "Cancel the running build" })
end

M._parse_line = parse_line -- for testing
M._with_solution = with_solution
M._project_for = project_for

return M
