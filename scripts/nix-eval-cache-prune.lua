#!/usr/bin/env luajit
-- Size-capped LRU evictor for Nix's flake evaluation cache (~/.cache/nix/eval-cache-v6).
--
-- Evicts only when the cache exceeds --max-bytes/--max-mib OR --max-entries.
-- Never evicts based on age alone when total size and entry count are within budget.
-- Groups each <hex>.sqlite with its companion -wal/-shm/-journal files, ranks groups
-- by max(atime, mtime) across all members, and skips recently-touched or currently-open DBs.

local lfs = require("lfs")

local DEFAULT_MAX_MIB = 256
local DEFAULT_MAX_ENTRIES = 2000
local DEFAULT_MIN_IDLE_SEC = 600
local MIB = 1024 * 1024

local function usage()
	io.stdout:write([[
Usage: nix-eval-cache-prune [OPTIONS]

Size-capped LRU eviction for Nix flake eval-cache-v6 SQLite databases.

Options:
  --dir PATH          Cache directory (default: ${XDG_CACHE_HOME:-$HOME/.cache}/nix/eval-cache-v6)
  --max-mib N         Maximum total cache size in MiB (default: 256; 0 disables byte cap)
  --max-bytes N       Maximum total cache size in bytes (overrides --max-mib; 0 disables byte cap)
  --max-entries N     Maximum cache DB groups (default: 2000; 0 disables entry cap)
  --min-idle-sec N    Skip groups touched within N seconds (default: 600)
  --now EPOCH         Override current Unix timestamp (for deterministic tests)
  --proc-dir PATH     Override /proc directory for open-FD checks (default: /proc)
  --dry-run           Report planned evictions without deleting any files
  --json              Emit a single JSON summary object on stdout
  -h, --help          Show this help text
]])
end

local function die(msg)
	io.stderr:write("nix-eval-cache-prune: " .. tostring(msg) .. "\n")
	os.exit(1)
end

local function parse_nonneg_int(flag, val)
	if not val or not val:match("^%d+$") then
		die(flag .. " requires a non-negative integer, got: " .. tostring(val))
	end
	local n = tonumber(val)
	if not n or n < 0 or math.floor(n) ~= n then
		die(flag .. " requires a non-negative integer, got: " .. tostring(val))
	end
	return n
end

local function default_cache_dir()
	local xdg = os.getenv("XDG_CACHE_HOME")
	if xdg and xdg ~= "" then
		return xdg:gsub("/+$", "") .. "/nix/eval-cache-v6"
	end
	local home = os.getenv("HOME")
	if not home or home == "" then
		die("neither --dir, XDG_CACHE_HOME, nor HOME is set")
	end
	return home:gsub("/+$", "") .. "/nix/eval-cache-v6"
end

local function json_escape(s)
	return (tostring(s):gsub('[\\"%z\001-\031]', function(c)
		if c == "\\" then return "\\\\"
		elseif c == '"' then return '\\"'
		elseif c == "\n" then return "\\n"
		elseif c == "\r" then return "\\r"
		elseif c == "\t" then return "\\t"
		else return string.format("\\u%04x", string.byte(c))
		end
	end))
end

local function emit_result(res, as_json)
	if as_json then
		io.stdout:write(string.format(
			'{"dir":"%s","missing":%s,"dry_run":%s,"max_bytes":%.0f,"max_entries":%.0f,"min_idle_sec":%.0f,'
			.. '"before_bytes":%.0f,"before_groups":%.0f,"before_files":%.0f,'
			.. '"evicted_groups":%.0f,"evicted_files":%.0f,"evicted_bytes":%.0f,'
			.. '"skipped_open":%.0f,"skipped_recent":%.0f,"skipped_unsafe":%.0f,'
			.. '"ignored_entries":%.0f,"errors":%.0f,'
			.. '"after_bytes":%.0f,"after_groups":%.0f}\n',
			json_escape(res.dir),
			tostring(res.missing),
			tostring(res.dry_run),
			res.max_bytes,
			res.max_entries,
			res.min_idle_sec,
			res.before_bytes,
			res.before_groups,
			res.before_files,
			res.evicted_groups,
			res.evicted_files,
			res.evicted_bytes,
			res.skipped_open,
			res.skipped_recent,
			res.skipped_unsafe,
			res.ignored_entries,
			res.errors,
			res.after_bytes,
			res.after_groups
		))
	elseif res.missing then
		io.stdout:write(string.format("nix-eval-cache-prune: %s absent (nothing to prune)\n", res.dir))
	else
		local mode = res.dry_run and "dry-run" or "pruned"
		io.stdout:write(string.format(
			"nix-eval-cache-prune (%s): %s before=%d groups (%.1f MiB) evicted=%d groups / %d files (%.1f MiB) after=%d groups (%.1f MiB) skipped_open=%d skipped_recent=%d\n",
			mode,
			res.dir,
			res.before_groups,
			res.before_bytes / MIB,
			res.evicted_groups,
			res.evicted_files,
			res.evicted_bytes / MIB,
			res.after_groups,
			res.after_bytes / MIB,
			res.skipped_open,
			res.skipped_recent
		))
	end
end

local function parse_args(argv)
	local opts = {
		dir = nil,
		max_bytes = DEFAULT_MAX_MIB * MIB,
		max_bytes_set = false,
		max_entries = DEFAULT_MAX_ENTRIES,
		min_idle_sec = DEFAULT_MIN_IDLE_SEC,
		now = os.time(),
		proc_dir = "/proc",
		dry_run = false,
		json = false,
	}
	local i = 1
	while i <= #argv do
		local a = argv[i]
		if a == "-h" or a == "--help" then
			usage()
			os.exit(0)
		elseif a == "--dry-run" then
			opts.dry_run = true
		elseif a == "--json" then
			opts.json = true
		elseif a == "--dir" then
			i = i + 1
			if not argv[i] or argv[i] == "" then die("--dir requires a path") end
			opts.dir = argv[i]
		elseif a == "--proc-dir" then
			i = i + 1
			if not argv[i] or argv[i] == "" then die("--proc-dir requires a path") end
			opts.proc_dir = argv[i]
		elseif a == "--max-mib" then
			i = i + 1
			if not opts.max_bytes_set then
				opts.max_bytes = parse_nonneg_int("--max-mib", argv[i]) * MIB
			else
				parse_nonneg_int("--max-mib", argv[i])
			end
		elseif a == "--max-bytes" then
			i = i + 1
			opts.max_bytes = parse_nonneg_int("--max-bytes", argv[i])
			opts.max_bytes_set = true
		elseif a == "--max-entries" then
			i = i + 1
			opts.max_entries = parse_nonneg_int("--max-entries", argv[i])
		elseif a == "--min-idle-sec" then
			i = i + 1
			opts.min_idle_sec = parse_nonneg_int("--min-idle-sec", argv[i])
		elseif a == "--now" then
			i = i + 1
			opts.now = parse_nonneg_int("--now", argv[i])
		else
			die("unknown option: " .. tostring(a))
		end
		i = i + 1
	end
	if opts.max_bytes == 0 and opts.max_entries == 0 then
		die("at least one of --max-mib/--max-bytes or --max-entries must be > 0")
	end
	if not opts.dir then
		opts.dir = default_cache_dir()
	end
	if #opts.dir > 1 then
		opts.dir = opts.dir:gsub("/+$", "")
	end
	return opts
end

local function resolve_real_dir(path)
	local saved = lfs.currentdir()
	local ok, err = lfs.chdir(path)
	if not ok then
		die("cannot enter directory " .. path .. ": " .. tostring(err))
	end
	local real = lfs.currentdir()
	if saved then
		lfs.chdir(saved)
	end
	return real
end

local function is_over_budget(bytes, groups, max_bytes, max_entries)
	if max_bytes > 0 and bytes > max_bytes then
		return true
	end
	if max_entries > 0 and groups > max_entries then
		return true
	end
	return false
end

local function match_cache_name(name)
	local key, suffix = name:match("^([0-9a-fA-F]+)%.sqlite(%-wal)$")
	if key then return key, suffix end
	key, suffix = name:match("^([0-9a-fA-F]+)%.sqlite(%-shm)$")
	if key then return key, suffix end
	key, suffix = name:match("^([0-9a-fA-F]+)%.sqlite(%-journal)$")
	if key then return key, suffix end
	key = name:match("^([0-9a-fA-F]+)%.sqlite$")
	if key then return key, "" end
	return nil, nil
end

local function scan_open_keys(proc_dir, prefixes)
	local open_keys = {}
	local ok_proc, iter_proc, dir_obj = pcall(lfs.dir, proc_dir)
	if not ok_proc then
		return open_keys
	end
	for pid in iter_proc, dir_obj do
		if pid:match("^%d+$") then
			local fd_dir = proc_dir .. "/" .. pid .. "/fd"
			local ok_fd, iter_fd, fd_obj = pcall(lfs.dir, fd_dir)
			if ok_fd then
				for fd in iter_fd, fd_obj do
					if fd:match("^%d+$") then
						local target = lfs.symlinkattributes(fd_dir .. "/" .. fd, "target")
						if type(target) == "string" then
							target = target:gsub(" %(deleted%)$", "")
							for j = 1, #prefixes do
								local pfx = prefixes[j]
								if target:sub(1, #pfx) == pfx then
									local rest = target:sub(#pfx + 1)
									if not rest:find("/", 1, true) then
										local key = match_cache_name(rest)
										if key then
											open_keys[key] = true
										end
									end
									break
								end
							end
						end
					end
				end
			end
		end
	end
	return open_keys
end

local function main()
	local opts = parse_args(arg)
	local res = {
		dir = opts.dir,
		missing = false,
		dry_run = opts.dry_run,
		max_bytes = opts.max_bytes,
		max_entries = opts.max_entries,
		min_idle_sec = opts.min_idle_sec,
		before_bytes = 0,
		before_groups = 0,
		before_files = 0,
		evicted_groups = 0,
		evicted_files = 0,
		evicted_bytes = 0,
		skipped_open = 0,
		skipped_recent = 0,
		skipped_unsafe = 0,
		ignored_entries = 0,
		errors = 0,
		after_bytes = 0,
		after_groups = 0,
	}

	local dir_attr = lfs.symlinkattributes(opts.dir)
	if not dir_attr then
		res.missing = true
		emit_result(res, opts.json)
		return 0
	end
	if dir_attr.mode == "link" then
		die("refusing to prune symlink cache directory: " .. opts.dir)
	end
	if dir_attr.mode ~= "directory" then
		die("cache path is not a directory (" .. tostring(dir_attr.mode) .. "): " .. opts.dir)
	end

	local real_dir = resolve_real_dir(opts.dir)
	local groups_by_key = {}
	local group_list = {}

	for name in lfs.dir(opts.dir) do
		if name ~= "." and name ~= ".." then
			local key, suffix = match_cache_name(name)
			if not key then
				res.ignored_entries = res.ignored_entries + 1
			else
				local full = opts.dir .. "/" .. name
				local attr = lfs.symlinkattributes(full)
				if attr then
					local g = groups_by_key[key]
					if not g then
						g = {
							key = key,
							bytes = 0,
							lru_ts = 0,
							unsafe = false,
							files = {},
						}
						groups_by_key[key] = g
						group_list[#group_list + 1] = g
					end
					if attr.mode ~= "file" then
						g.unsafe = true
						res.ignored_entries = res.ignored_entries + 1
					else
						local sz = attr.size or 0
						local at = attr.access or 0
						local mt = attr.modification or 0
						local ts = at > mt and at or mt
						if ts > g.lru_ts then
							g.lru_ts = ts
						end
						g.bytes = g.bytes + sz
						g.files[#g.files + 1] = {
							name = name,
							suffix = suffix,
							path = full,
							size = sz,
						}
						res.before_bytes = res.before_bytes + sz
						res.before_files = res.before_files + 1
					end
				end
			end
		end
	end

	-- Only count groups that contain at least one regular cache file.
	local active_groups = {}
	for i = 1, #group_list do
		if #group_list[i].files > 0 then
			active_groups[#active_groups + 1] = group_list[i]
		end
	end

	res.before_groups = #active_groups
	local cur_bytes = res.before_bytes
	local cur_groups = res.before_groups

	if is_over_budget(cur_bytes, cur_groups, opts.max_bytes, opts.max_entries) then
		local prefixes = { real_dir .. "/" }
		if opts.dir ~= real_dir then
			prefixes[#prefixes + 1] = opts.dir .. "/"
		end
		local open_keys = scan_open_keys(opts.proc_dir, prefixes)

		table.sort(active_groups, function(a, b)
			if a.lru_ts ~= b.lru_ts then
				return a.lru_ts < b.lru_ts
			end
			return a.key < b.key
		end)

		local idle_cutoff = opts.now - opts.min_idle_sec

		for i = 1, #active_groups do
			if not is_over_budget(cur_bytes, cur_groups, opts.max_bytes, opts.max_entries) then
				break
			end
			local g = active_groups[i]
			if g.unsafe then
				res.skipped_unsafe = res.skipped_unsafe + 1
			elseif open_keys[g.key] then
				res.skipped_open = res.skipped_open + 1
			elseif opts.min_idle_sec > 0 and g.lru_ts > idle_cutoff then
				res.skipped_recent = res.skipped_recent + 1
			elseif opts.dry_run then
				cur_bytes = cur_bytes - g.bytes
				cur_groups = cur_groups - 1
				res.evicted_groups = res.evicted_groups + 1
				res.evicted_files = res.evicted_files + #g.files
				res.evicted_bytes = res.evicted_bytes + g.bytes
			else
				-- Re-verify every member before unlinking to narrow TOCTOU windows.
				local still_safe = true
				local became_recent = false
				for j = 1, #g.files do
					local a = lfs.symlinkattributes(g.files[j].path)
					if a then
						if a.mode ~= "file" then
							still_safe = false
							break
						end
						local ts = (a.access or 0) > (a.modification or 0) and (a.access or 0) or (a.modification or 0)
						if opts.min_idle_sec > 0 and ts > idle_cutoff then
							became_recent = true
							break
						end
					end
				end

				if not still_safe then
					res.skipped_unsafe = res.skipped_unsafe + 1
				elseif became_recent then
					res.skipped_recent = res.skipped_recent + 1
				else
					-- Unlink companions (-journal/-wal/-shm) before the main .sqlite file.
					table.sort(g.files, function(a, b)
						local ac = a.suffix ~= "" and 0 or 1
						local bc = b.suffix ~= "" and 0 or 1
						if ac ~= bc then return ac < bc end
						return a.name < b.name
					end)
					local all_removed = true
					for j = 1, #g.files do
						local f = g.files[j]
						local ok_rm, rm_err = os.remove(f.path)
						if ok_rm then
							cur_bytes = cur_bytes - f.size
							res.evicted_files = res.evicted_files + 1
							res.evicted_bytes = res.evicted_bytes + f.size
						elseif lfs.symlinkattributes(f.path) == nil then
							-- File vanished concurrently.
							cur_bytes = cur_bytes - f.size
						else
							all_removed = false
							res.errors = res.errors + 1
							io.stderr:write("nix-eval-cache-prune: failed to remove " .. f.path .. ": " .. tostring(rm_err) .. "\n")
						end
					end
					if all_removed then
						cur_groups = cur_groups - 1
						res.evicted_groups = res.evicted_groups + 1
					end
				end
			end
		end
	end

	res.after_bytes = cur_bytes
	res.after_groups = cur_groups
	emit_result(res, opts.json)
	return res.errors == 0 and 0 or 1
end

os.exit(main())
