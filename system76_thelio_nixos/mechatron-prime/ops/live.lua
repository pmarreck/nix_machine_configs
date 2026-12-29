local cjson = require("cjson.safe")
local health = require("ops.health")
local probes = require("ops.probes")

local M = {}

local service_specs = {
	{scope = "system", unit = "NetworkManager.service", id = "network-manager", label = "NetworkManager", expected = "active", severity = "critical", detail = "wired and wireless network orchestration"},
	{scope = "system", unit = "tailscaled.service", id = "tailscale", label = "Tailscale", expected = "active", severity = "critical", detail = "tailnet connectivity"},
	{scope = "system", unit = "atticd.service", id = "attic", label = "Attic cache", expected = "active", severity = "warning", detail = "tailnet-local binary cache"},
	{scope = "system", unit = "ollama.service", id = "ollama", label = "Ollama", expected = "active", severity = "warning", detail = "local embedding service", model_inventory = true, run_state = true, actions = {
		{label = "Stop", path = "/ops/actions/ollama/stop", danger = true},
		{label = "Start", path = "/ops/actions/ollama/start"},
	}},
	{scope = "system", unit = "mechatron-prime-webhook.service", id = "mechatron-webhook", label = "Mechatron webhook", expected = "active", severity = "critical", detail = "accepting signed GitHub pushes", actions = {
		{label = "Start", path = "/ops/actions/mechatron-webhook/start"},
		{label = "Stop", path = "/ops/actions/mechatron-webhook/stop", danger = true},
		{label = "Restart", path = "/ops/actions/mechatron-webhook/restart"},
	}},
	{scope = "system", unit = "mechatron-prime-badges.service", id = "mechatron-badges", label = "Mechatron badges", expected = "active", severity = "warning", detail = "read-only Shields status documents"},
	{scope = "system", unit = "mechatron-prime-provision.service", id = "mechatron-provision", label = "Mechatron webhook provisioner", expected = "active", severity = "warning", detail = "sudo-free owner-repository onboarding through a local socket", provisioning = true},
	{scope = "system", unit = "mechatron-prime-worker.path", id = "mechatron-worker-path", label = "Mechatron queue watcher", expected = "active", severity = "critical", detail = "starts the sequential worker when work arrives"},
	{scope = "user", unit = "pipewire.service", id = "pipewire", label = "PipeWire", expected = "active", severity = "critical", detail = "audio graph"},
	{scope = "user", unit = "wireplumber.service", id = "wireplumber", label = "WirePlumber", expected = "active", severity = "critical", detail = "audio session policy"},
	{scope = "user", unit = "pipewire-pulse.service", id = "pipewire-pulse", label = "PipeWire PulseAudio", expected = "active", severity = "critical", detail = "desktop audio compatibility endpoint"},
	{scope = "user", unit = "rescuetime.service", id = "rescuetime", label = "RescueTime", expected = "active", severity = "warning", health = false, detail = "optional time tracker; billing issue unresolved"},
	{scope = "user", unit = "herdr.service", id = "herdr", label = "Herdr", expected = "active", health = false, detail = "Peter-owned persistent terminal workspace server over a local Unix socket; remote clients attach through SSH", actions = {
		{label = "Start", path = "/ops/actions/herdr/start"},
		{label = "Stop", path = "/ops/actions/herdr/stop", danger = true},
		{label = "Restart", path = "/ops/actions/herdr/restart", danger = true},
	}},
	{probe = "codex_remote_control", id = "codex-remote-control", label = "Codex remote-control", expected = "active", health = false, detail = "experimental remote app-server daemon", actions = {
		{label = "Check status", path = "/ops/actions/codex-remote-control/status"},
		{label = "Start", path = "/ops/actions/codex-remote-control/start"},
		{label = "Stop", path = "/ops/actions/codex-remote-control/stop", danger = true},
		{label = "Restart", path = "/ops/actions/codex-remote-control/restart", danger = true},
		{label = "Pair", path = "/ops/actions/codex-remote-control/pair"},
	}},
}

local function trim(text)
	return (text or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function format_gib(kib)
	return string.format("%.0f GiB", kib / 1024 / 1024)
end

local function format_disks(disks)
	local parts = {}
	for _, disk in ipairs(disks) do parts[#parts + 1] = disk.mount .. " " .. disk.used_percent .. "%" end
	return table.concat(parts, " · ")
end

local function format_pools(pools, root_properties, scans)
	local lines = {}
	for _, pool in ipairs(pools) do
		lines[#lines + 1] = string.format("%-8s %-8s capacity %s · free %s · fragmentation %s", pool.name, pool.health, pool.capacity, pool.free, pool.fragmentation)
		local properties = root_properties[pool.name]
		if properties then
			lines[#lines + 1] = string.format("  compression %s · compressratio %s", properties.compression, properties.compressratio)
		end
		local scan = scans[pool.name]
		if scan then
			if scan.kind == "resilver" then
				lines[#lines + 1] = "  Last resilver: " .. scan.result .. (scan.completed_at and " · completed " .. scan.completed_at or "")
			elseif scan.kind == "resilvering" then
				lines[#lines + 1] = "  Resilver in progress: " .. scan.result
			else
				lines[#lines + 1] = "  Last resilver: not reported · latest scan: " .. scan.result .. (scan.completed_at and " · completed " .. scan.completed_at or "")
			end
		end
	end
	return table.concat(lines, "\n")
end

local function queued_jobs(queue_text)
	local jobs = {}
	for line in (queue_text or ""):gmatch("[^\r\n]+") do
		local record = cjson.decode(line)
		-- The worker will turn malformed records into terminal failures.  This
		-- projection deliberately exposes only ownable repo/SHA pairs, never a
		-- raw webhook record or its delivery identifier.
		if record and type(record.repo) == "string" and type(record.sha) == "string"
			and record.repo:match("^pmarreck/[A-Za-z0-9._%-]+$")
			and #record.sha == 40 and record.sha:match("^[0-9A-Fa-f]+$") then
			jobs[#jobs + 1] = {
				repository = record.repo,
				commit_sha = record.sha,
				queued_at = type(record.ts) == "string" and record.ts or "",
			}
		end
	end
	return jobs
end

--- Return the small, sanitized CI state shared by the operations page and
--- agent-facing JSON endpoints.  Claimed work is kept separately from the
--- physical waiting queue so an active worker never looks falsely idle.
function M.collect_mechatron(source, include_recent)
	local queue_text = source.read("/var/lib/mechatron-prime/queue/builds.ndjson") or ""
	local control_text = source.read("/var/lib/mechatron-prime/control.json")
	local control = control_text and cjson.decode(control_text) or nil
	local drain = {state = "open"}
	if source.admission_drain_status then
		local ok, observed = pcall(source.admission_drain_status)
		if ok and type(observed) == "table"
			and ({open=true, draining=true, expired=true, invalid=true, unknown=true})[observed.state] then
			drain = observed
		else
			drain = {state = "unknown"}
		end
	end
	local admission = {state = "running", changed_at = ""}
	if control and (control.state == "running" or control.state == "halted") then
		admission = {state = control.state, changed_at = control.changed_at or ""}
	elseif control_text then
		admission = {state = "unknown", changed_at = ""}
	end
	local worker_state = source.service("system", "mechatron-prime-worker.service")
	-- A running Type=oneshot unit reports `activating` until its process exits,
	-- so it never reaches `active` at all. Rather than enumerate the states
	-- that mean "running", suppress only the two that positively assert nothing
	-- is: a killed worker never runs its exit trap, so current.json can outlive
	-- the build it describes, and that is the sole reason for this gate.
	--
	-- Everything else, including `unknown`, must leave the record visible.
	-- system.service returns `unknown` when `systemctl is-active` yields no
	-- output inside its five-second budget, which is likeliest precisely when a
	-- heavy build has loaded the machine. Treating a slow probe as proof of
	-- idleness erased the very build it was asked about.
	local currents, workers, claimed_parts = {}, {}, {}
	for _, id in ipairs({"legacy", "1", "2"}) do
		local suffix = id == "legacy" and "" or "-" .. id
		local state = id == "legacy" and worker_state or source.service("system", "mechatron-prime-worker@" .. id .. ".service")
		local stopped = state == "inactive" or state == "failed"
		local decoded = not stopped and cjson.decode(source.read("/var/lib/mechatron-prime/current" .. suffix .. ".json") or "")
		local current = nil
		if decoded and (decoded.state == "building" or decoded.state == "preparing") then
			decoded.worker_id = id
			current = decoded
			currents[#currents + 1] = current
			worker_state = state
		end
		workers[#workers + 1] = {id = id, state = state, current = current}
		if not stopped then claimed_parts[#claimed_parts + 1] = source.read("/var/lib/mechatron-prime/active-queue" .. suffix .. ".ndjson") or "" end
	end
	local claimed_text = table.concat(claimed_parts, "\n")
	local claimed_depth = probes.count_ndjson(claimed_text)
	local waiting_depth = probes.count_ndjson(queue_text)
	-- A nil from the probe means the ledger could not be read. That is reported
	-- as unavailable rather than folded into an empty list, which would read as
	-- "this host has never built anything".
	local recent, recent_available = {}, true
	if include_recent and source.recent_ci_runs then
		local rows = source.recent_ci_runs()
		if rows then recent = rows else recent_available = false end
	end

	return {
		admission = admission,
		drain = drain,
		worker_state = worker_state,
		current = currents[1],
		currents = currents,
		workers = workers,
		claimed = queued_jobs(claimed_text),
		waiting = queued_jobs(queue_text),
		claimed_depth = claimed_depth,
		waiting_depth = waiting_depth,
		queue_depth = claimed_depth + waiting_depth,
		recent = recent,
		recent_available = recent_available,
	}
end

--- Assemble one immutable UI model from injected host adapters; parsing and
--- classification stay deterministic while I/O remains replaceable in tests.
function M.collect(source)
	local services = {}
	local health_services = {}
	for _, spec in ipairs(service_specs) do
		-- A unit the console can stop must be read through its load state, so a
		-- stop the operator chose never reports as a fault. Everything else
		-- stays on the cheaper is-active probe.
		local state, state_label, deliberate
		if spec.run_state then
			local run = source.unit(spec.scope, spec.unit)
			local classified = probes.classify_unit(run.load_state, run.active_state)
			state, state_label, deliberate = classified.state, classified.label, classified.healthy
		else
			state = spec.probe and source[spec.probe]() or source.service(spec.scope, spec.unit)
		end
		local service = {id = spec.id, label = spec.label, state = state, state_label = state_label, detail = spec.detail, actions = spec.actions}
		if spec.provisioning then
			local status = cjson.decode(source.read("/run/mechatron-prime-provision/status.json") or "")
			local last = type(status) == "table" and status.last
			if type(last) == "table" and type(last.repository) == "string" and type(last.result) == "string" then
				service.detail = spec.detail .. " · Last: " .. last.repository .. " · " .. last.result .. " · " .. tostring(last.finished_at or last.started_at or "unknown")
			else
				service.detail = spec.detail .. " · No request recorded since service start"
			end
		end
		if spec.model_inventory then
			local models = probes.parse_ollama_models(source.run("ollama_tags") or "")
			local loaded_models = probes.parse_ollama_loaded_models(source.run("ollama_ps") or "")
			service.models = models or {}
			service.model_inventory_available = models ~= nil
			service.loaded_models = loaded_models or {}
			service.loaded_models_available = loaded_models ~= nil
			local inventory_detail = models and #models .. " installed models" or "model inventory unavailable"
			local residency_detail = loaded_models and #loaded_models .. " loaded" or "loaded state unavailable"
			service.detail = spec.detail .. " · " .. inventory_detail .. " · " .. residency_detail
		end
		services[#services + 1] = service
		if spec.health ~= false then
			-- For a stoppable unit the health question is whether the state was
			-- CHOSEN, not whether it is running; only a genuine fault alarms.
			local health_state, expected = state, spec.expected
			if spec.run_state then
				health_state, expected = deliberate and "ok" or state, "ok"
			end
			health_services[#health_services + 1] = {id = spec.id, label = spec.label, state = health_state, expected = expected, severity = spec.severity}
		end
	end

	local clocksound = source.timer("clocksound.timer")
	local credential = source.private_source_credential()
	services[#services + 1] = {
		id = "mechatron-source-credential",
		label = "CI private-source credential configuration",
		state = credential.state,
		state_label = credential.state == "present" and "configured (metadata)" or credential.state,
		detail = "Metadata-only check for a nonempty regular credential file; does not verify token validity, permissions or GitHub authentication.",
	}
	health_services[#health_services + 1] = {
		id = "mechatron-source-credential",
		label = "CI private-source credential configuration",
		state = credential.state, expected = "present", severity = "warning",
	}
	clocksound.schedule = "07:00–23:00 plus midnight"
	clocksound.source = "/etc/nixos/system76_thelio_nixos/configuration.nix:385"
	clocksound.chime = probes.classify_chime(clocksound.load_state, clocksound.active_state)
	-- This check asks whether the chime is in a state somebody CHOSE, not
	-- whether it is currently chiming. A deliberate mute must never raise an
	-- alarm; a timer that failed on its own still must.
	health_services[#health_services + 1] = {id = "clocksound-timer", label = "Grandfather clock timer", state = clocksound.chime.healthy and "ok" or clocksound.chime.state, expected = "ok", severity = "warning"}

	local fsearch = source.timer("fsearch-update.timer")
	fsearch.schedule = "03:30 daily"
	fsearch.unit = probes.classify_unit(fsearch.load_state, fsearch.active_state)
	-- Deliberate mask or disable is an operator choice, not a host fault; a
	-- loaded timer that failed on its own still raises a warning.
	health_services[#health_services + 1] = {id = "fsearch-timer", label = "FSearch database timer", state = fsearch.unit.healthy and "ok" or fsearch.unit.state, expected = "ok", severity = "warning"}

	local memory = probes.parse_meminfo(assert(source.read("/proc/meminfo"), "cannot read meminfo"))
	local disks = probes.parse_df(source.run("df") or "")
	local cpu = {used_percent = probes.normalized_load_percent(source.read("/proc/loadavg") or "", source.cpu_count())}
	local zpool_summary = source.run("zpool_summary") or "ZFS status unavailable"
	local zpool_status = source.run("zpool_status") or ""
	local zfs_state = probes.classify_zfs(zpool_summary, zpool_status)
	local pools = probes.parse_zpool_list(source.run("zpool_list") or "")
	local root_properties = probes.parse_zfs_root_properties(source.run("zfs_datasets") or "")
	local scans = probes.parse_zpool_scan_records(zpool_status)
	local recent_errors = probes.parse_journal_errors(source.run("journal_errors"), 20)

	local mechatron = M.collect_mechatron(source, true)

	local health_result = health.evaluate({
		services = health_services,
		memory = memory,
		disks = disks,
		cpu = cpu,
		zfs = {state = zfs_state, detail = trim(zpool_summary)},
		journal = {recent_errors = recent_errors},
	})

	local steam_shader_output = trim(source.run("steam_shader"))
	return {
		generated_at = source.now(),
		health = health_result,
		services = services,
		mechatron = mechatron,
		clocksound = clocksound,
		fsearch = fsearch,
		os = {
			nixos_version = trim(source.run("nixos_version")),
			uptime = probes.format_uptime(source.read("/proc/uptime") or ""),
			memory = memory.available_percent .. "% available",
			memory_detail = format_gib(memory.available_kib) .. " available / " .. format_gib(memory.total_kib),
			disks = format_disks(disks),
		},
		zfs = {
			status = zfs_state,
			detail = trim(zpool_summary),
			pools = format_pools(pools, root_properties, scans),
		},
		resources = {
			hogs = source.run("hogs") or "hogs probe unavailable",
			network_hogs = source.run("network_hogs") or "network-hogs probe unavailable",
			steam_shader = steam_shader_output == "" and "idle" or "active",
		},
		recent_errors = recent_errors,
	}
end

return M
