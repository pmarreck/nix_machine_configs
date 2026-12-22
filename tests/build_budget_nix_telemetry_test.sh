#!/usr/bin/env bash
set -u
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
failures=0
checks=0
assert() {
	checks=$((checks + 1))
	if ! "$@"; then
		printf 'not ok - %s\n' "$*" >&2
		failures=$((failures + 1))
	fi
}

fixture=$(mktemp -d) || exit 1
# shellcheck disable=SC2329 # invoked by trap and mocked hooks
cleanup() { rm-safe -r -- "$fixture" >/dev/null 2>&1 || true; }
trap cleanup EXIT

# 1. Deterministic LuaJIT unit tests for build-budget-nix-telemetry.lua
luajit - "$root/scripts/build-budget-nix-telemetry.lua" <<'LUA'
local mod_path = arg[1]
local T = dofile(mod_path)

local function eq(a, b, msg)
	if a ~= b then error(string.format("%s: expected %s, got %s", msg, tostring(b), tostring(a))) end
end

-- Wait text classification
eq(T.classify_wait_text("waiting for a free build user ID for '/nix/store/a.drv'"), "slot_user", "slot_user")
eq(T.classify_wait_text("waiting for a machine to build '/nix/store/a.drv'"), "slot_machine", "slot_machine")
eq(T.classify_wait_text("waiting for lock on '/nix/store/a'"), "shared_output_lock", "shared_output_lock")
eq(T.classify_wait_text("something else"), "unknown_wait", "unknown_wait")

-- Zero clients => status "none"
do
	local tr = T.new_tracker(100)
	local out = T.finalize(tr, 105)
	eq(out.nix_telemetry_status, "none", "zero connections => none")
	eq(out.nix_wait_user_sec, 0, "none wait_user")
	eq(out.nix_build_local_sec, 0, "none build_local")
end

-- Overlapping waits/builds across two connections counted once per category
do
	local tr = T.new_tracker(10)
	T.on_connect(tr, 10)
	T.on_connect(tr, 10)
	T.on_line(tr, 10, 1, '{"action":"start","id":1,"type":111,"text":"waiting for a free build user ID for \'/nix/store/a.drv\'"}')
	T.on_line(tr, 12, 2, '{"action":"start","id":1,"type":111,"text":"waiting for a free build user ID for \'/nix/store/b.drv\'"}')
	T.on_line(tr, 15, 1, '{"action":"stop","id":1}')
	T.on_line(tr, 18, 2, '{"action":"stop","id":1}')
	-- User wait union is [10, 18] = 8s (NOT 5+6=11s)
	T.on_line(tr, 20, 1, '{"action":"start","id":2,"type":111,"text":"waiting for a machine to build \'/nix/store/c.drv\'"}')
	T.on_line(tr, 23, 1, '{"action":"stop","id":2}')
	T.on_line(tr, 24, 1, '{"action":"start","id":3,"type":111,"text":"waiting for lock on \'/nix/store/d\'"}')
	T.on_line(tr, 26, 1, '{"action":"stop","id":3}')
	-- Local + remote builds
	T.on_line(tr, 30, 1, '{"action":"start","id":4,"type":105,"fields":["/nix/store/x.drv","",1,1],"text":"building x"}')
	T.on_line(tr, 34, 2, '{"action":"start","id":5,"type":105,"fields":["/nix/store/y.drv","ssh://mac",1,1],"text":"building y"}')
	T.on_line(tr, 37, 1, '{"action":"stop","id":4}')
	T.on_line(tr, 40, 2, '{"action":"stop","id":5}')
	local out = T.finalize(tr, 45)
	eq(out.nix_telemetry_status, "ok", "valid session => ok")
	eq(out.nix_wait_user_sec, 8, "user wait union")
	eq(out.nix_wait_machine_sec, 3, "machine wait")
	eq(out.nix_wait_lock_sec, 2, "lock wait")
	eq(out.nix_build_local_sec, 7, "local build")
	eq(out.nix_build_remote_sec, 6, "remote build")
end

-- Abrupt disconnect releases unstopped activities (cannot stick timer)
do
	local tr = T.new_tracker(0)
	T.on_connect(tr, 0)
	T.on_line(tr, 1, 1, '{"action":"start","id":9,"type":111,"text":"waiting for a free build user ID for \'/nix/store/z.drv\'"}')
	T.on_disconnect(tr, 4, 1)
	local out = T.finalize(tr, 100)
	eq(out.nix_telemetry_status, "ok", "clean disconnect => ok")
	eq(out.nix_wait_user_sec, 3, "wait stops at disconnect")
end

-- Malformed JSON line degrades status (fail closed)
do
	local tr = T.new_tracker(0)
	T.on_connect(tr, 0)
	T.on_line(tr, 1, 1, '{not-json')
	local out = T.finalize(tr, 2)
	eq(out.nix_telemetry_status, "degraded", "malformed json => degraded")
end
LUA
assert test "$?" -eq 0

# 2. Live Unix-socket daemon integration (concurrent clients + SIGTERM drain + degraded + none)
luajit - "$root/scripts/build-budget-nix-telemetry.lua" "$fixture" <<'LUA'
local ffi = require("ffi")
local script_path, fixture = arg[1], arg[2]
ffi.cdef[[
struct sockaddr_un { uint16_t sun_family; char sun_path[108]; };
int socket(int domain, int type, int protocol);
int connect(int sockfd, const void *addr, uint32_t addrlen);
ssize_t write(int fd, const void *buf, size_t count);
int close(int fd);
int usleep(uint32_t usec);
]]
local C = ffi.C
local function connect_unix(path)
	local fd = C.socket(1, 1, 0)
	assert(fd >= 0)
	local addr = ffi.new("struct sockaddr_un")
	addr.sun_family = 1
	ffi.copy(addr.sun_path, path, #path)
	assert(C.connect(fd, addr, 2 + #path + 1) == 0, "connect failed: " .. path)
	return fd
end
local function send_all(fd, s)
	assert(tonumber(C.write(fd, s, #s)) == #s)
end
local function wait_file(path)
	for _ = 1, 200 do
		local f = io.open(path, "rb")
		if f then f:close(); return true end
		C.usleep(10000)
	end
	error("timed out waiting for " .. path)
end

-- Case A: two concurrent clients + abrupt disconnect => ok with nonzero durations
do
	local sock = fixture .. "/live-ok.sock"
	local out = fixture .. "/live-ok.json"
	local ready = fixture .. "/live-ok.ready"
	local pid_file = fixture .. "/live-ok.pid"
	assert(os.execute(string.format("luajit %q --socket %q --out %q --ready-file %q </dev/null >/dev/null 2>&1 & echo $! > %q",
		script_path, sock, out, ready, pid_file)) == 0)
	wait_file(ready)
	local pf = assert(io.open(pid_file, "rb")); local pid = pf:read("*a"):match("%d+"); pf:close()
	local c1 = connect_unix(sock)
	local c2 = connect_unix(sock)
	send_all(c1, '{"action":"start","id":1,"type":111,"text":"waiting for a free build user ID for \'/nix/store/a.drv\'"}\n')
	send_all(c2, '{"action":"start","id":1,"type":105,"fields":["/nix/store/b.drv","",1,1],"text":"building b"}\n')
	C.usleep(60000)
	send_all(c1, '{"action":"stop","id":1}\n')
	send_all(c2, '{"action":"stop","id":1}\n')
	C.close(c1); C.close(c2)
	C.usleep(20000)
	assert(os.execute("kill -TERM " .. pid) == 0)
	wait_file(out)
	local f = assert(io.open(out, "rb")); local body = f:read("*a"); f:close()
	assert(body:find('"nix_telemetry_status":"ok"', 1, true), "expected ok: " .. body)
	local wu = tonumber(body:match('"nix_wait_user_sec":([0-9%.]+)'))
	local bl = tonumber(body:match('"nix_build_local_sec":([0-9%.]+)'))
	assert(wu and wu >= 0.03, "expected wait_user >= 0.03, got " .. tostring(wu))
	assert(bl and bl >= 0.03, "expected build_local >= 0.03, got " .. tostring(bl))
	-- Socket must be unlinked on clean shutdown
	local sf = io.open(sock, "rb")
	assert(sf == nil, "socket left behind")
end

-- Case B: malformed JSON => degraded
do
	local sock = fixture .. "/live-bad.sock"
	local out = fixture .. "/live-bad.json"
	local ready = fixture .. "/live-bad.ready"
	local pid_file = fixture .. "/live-bad.pid"
	assert(os.execute(string.format("luajit %q --socket %q --out %q --ready-file %q </dev/null >/dev/null 2>&1 & echo $! > %q",
		script_path, sock, out, ready, pid_file)) == 0)
	wait_file(ready)
	local pf = assert(io.open(pid_file, "rb")); local pid = pf:read("*a"):match("%d+"); pf:close()
	local c1 = connect_unix(sock)
	send_all(c1, 'corrupt-line-not-json\n')
	C.close(c1)
	C.usleep(20000)
	assert(os.execute("kill -TERM " .. pid) == 0)
	wait_file(out)
	local f = assert(io.open(out, "rb")); local body = f:read("*a"); f:close()
	assert(body:find('"nix_telemetry_status":"degraded"', 1, true), "expected degraded: " .. body)
end
LUA
assert test "$?" -eq 0

# 3. End-to-end build_budget_main integration (non-Nix, real Nix, degraded collector, preserved NIX_CONFIG)
# shellcheck disable=SC1091
source "$root/scripts/build-budget"
export MECHATRON_ADMISSION_DIR="$fixture/admission"
mkdir -p "$MECHATRON_ADMISSION_DIR" "$fixture/runtime" "$fixture/state" "$fixture/tmp"
: > "$MECHATRON_ADMISSION_DIR/admission.lock"
export XDG_RUNTIME_DIR="$fixture/runtime"
export XDG_STATE_HOME="$fixture/state"
export TMPDIR="$fixture/tmp"
# shellcheck disable=SC2329
build_budget_runtime_limit() { printf '1800\n'; }
# shellcheck disable=SC2329
build_budget_priority_names() { printf '[]\n'; }
# shellcheck disable=SC2329
build_budget_wait() { :; }
# shellcheck disable=SC2329
systemctl() {
	case "$*" in
		*'show agentbuilds.slice'*) printf '34359738368\n' ;;
		*is-active*) return 3 ;;
		*) printf 'success\n4096\n' ;;
	esac
}

# 3a. Non-Nix command preserves existing NIX_CONFIG + appends json-log-path, records status=none
# shellcheck disable=SC2329
systemd-run() {
	printf '%s' "${NIX_CONFIG-}" > "$fixture/seen-nix-config"
	printf '%s\0' "$@" > "$fixture/seen-args"
	return 0
}
NIX_CONFIG="max-jobs = 4" build_budget_main --project demo -- true 2>/dev/null
assert test "$?" -eq 0
seen_cfg=$(< "$fixture/seen-nix-config")
assert test "${seen_cfg#*max-jobs = 4}" != "$seen_cfg"
assert test "${seen_cfg#*json-log-path = }" != "$seen_cfg"
runs="$fixture/state/build-budget/runs.ndjson"
assert test "$(jq -r -s '.[0].nix_telemetry_status' "$runs")" = 'none'
assert test "$(jq -r -s '.[0].nix_wait_user_sec' "$runs")" = '0'
assert test "$(jq -r -s '.[0].nix_build_local_sec' "$runs")" = '0'

# 3b. Real Nix client connects to build-budget's private json-log-path socket => status=ok
# shellcheck disable=SC2329
systemd-run() {
	local i=1
	while [[ $i -le $# ]]; do
		if [[ "${!i}" == "--" ]]; then
			shift "$i"
			"$@"
			return $?
		fi
		i=$((i + 1))
	done
	return 99
}
build_budget_main --project demo -- nix eval --impure --expr '1 + 1' >/dev/null 2>&1
assert test "$?" -eq 0
assert test "$(jq -r -s '.[1].nix_telemetry_status' "$runs")" = 'ok'

# 3c. Degraded collector (missing script) never fails job and never points NIX_CONFIG at dead socket
# shellcheck disable=SC2329
systemd-run() {
	printf '%s' "${NIX_CONFIG-}" > "$fixture/degraded-nix-config"
	return 0
}
BUILD_BUDGET_NIX_TELEMETRY="$fixture/missing.lua" NIX_CONFIG="keep-outputs = true" \
	build_budget_main --project demo -- true 2>/dev/null
assert test "$?" -eq 0
assert test "$(< "$fixture/degraded-nix-config")" = 'keep-outputs = true'
assert test "$(jq -r -s '.[2].nix_telemetry_status' "$runs")" = 'degraded'
unset -f systemctl systemd-run

# 4. Read-only telemetry summary & review-reminder helper
summary_bin="$root/scripts/build-budget-telemetry-summary"
cat > "$fixture/sample-runs.ndjson" <<'EOF'
{"schema":"build-budget/v1","project":"validate","unit":"u0","datetime":"2026-12-20T10:00:00Z","exit_code":0,"result":"success","verdict":"passed","peak_bytes":100,"scratch":"/tmp/s0"}
{malformed-line
{"schema":"build-budget/v1","project":"validate","unit":"u1","datetime":"2026-12-21T00:00:00Z","exit_code":0,"result":"success","verdict":"passed","peak_bytes":100,"scratch":"/tmp/s1","nix_wait_user_sec":0,"nix_wait_machine_sec":0,"nix_wait_lock_sec":0,"nix_build_local_sec":12.5,"nix_build_remote_sec":0,"nix_telemetry_status":"ok"}
{"schema":"build-budget/v1","project":"validate","unit":"u2","datetime":"2026-12-22T00:00:00Z","exit_code":143,"result":"timeout","verdict":"runtime-limit","peak_bytes":100,"scratch":"/tmp/s2","nix_wait_user_sec":15.25,"nix_wait_machine_sec":0,"nix_wait_lock_sec":4.75,"nix_build_local_sec":120.0,"nix_build_remote_sec":0,"nix_telemetry_status":"ok"}
{"schema":"build-budget/v1","project":"other","unit":"u3","datetime":"2026-12-23T00:00:00Z","exit_code":0,"result":"success","verdict":"passed","peak_bytes":100,"scratch":"/tmp/s3","nix_wait_user_sec":0,"nix_wait_machine_sec":0,"nix_wait_lock_sec":0,"nix_build_local_sec":0,"nix_build_remote_sec":0,"nix_telemetry_status":"none"}
{"schema":"build-budget/v1","project":"validate","unit":"u4","datetime":"2026-12-24T00:00:00Z","exit_code":1,"result":"success","verdict":"failed","peak_bytes":100,"scratch":"/tmp/s4","nix_wait_user_sec":0,"nix_wait_machine_sec":2.5,"nix_wait_lock_sec":0,"nix_build_local_sec":5.0,"nix_build_remote_sec":3.0,"nix_telemetry_status":"degraded"}
EOF
before_hash=$(sha256sum "$fixture/sample-runs.ndjson")
# Before 7-day / 25-run threshold (2026-12-25T00:00:00Z => 4 days elapsed)
now_day4=$(date -u -d '2026-12-25T00:00:00Z' +%s)
json_day4=$(luajit "$summary_bin" --file "$fixture/sample-runs.ndjson" --min-runs 25 --min-days 7 --now-epoch "$now_day4" --json)
assert test "$?" -eq 0
assert test "$(jq -r '.telemetry_runs' <<< "$json_day4")" = '4'
assert test "$(jq -r '.pre_telemetry_runs' <<< "$json_day4")" = '1'
assert test "$(jq -r '.malformed_lines' <<< "$json_day4")" = '1'
assert test "$(jq -r '.status_counts.ok' <<< "$json_day4")" = '2'
assert test "$(jq -r '.status_counts.degraded' <<< "$json_day4")" = '1'
assert test "$(jq -r '.status_counts.none' <<< "$json_day4")" = '1'
assert test "$(jq -r '.runs_with_nonzero_wait.any' <<< "$json_day4")" = '2'
assert test "$(jq -r '.runs_with_nonzero_wait.user' <<< "$json_day4")" = '1'
assert test "$(jq -r '.runs_with_nonzero_wait.machine' <<< "$json_day4")" = '1'
assert test "$(jq -r '.runs_with_nonzero_wait.lock' <<< "$json_day4")" = '1'
assert test "$(jq -r '.runtime_limit_runs.total' <<< "$json_day4")" = '1'
assert test "$(jq -r '.runtime_limit_runs.with_nonzero_wait' <<< "$json_day4")" = '1'
assert test "$(jq -r '.wait_sec.total.max' <<< "$json_day4")" = '20'
assert test "$(jq -r '.wait_sec.user.max' <<< "$json_day4")" = '15.25'
assert test "$(jq -r '.review_trigger.review_due' <<< "$json_day4")" = 'false'

# At 7-day threshold (2026-12-28T00:00:00Z => 7.00 days elapsed) => review_due=true
now_day7=$(date -u -d '2026-12-28T00:00:00Z' +%s)
json_day7=$(luajit "$summary_bin" --file "$fixture/sample-runs.ndjson" --min-runs 25 --min-days 7 --now-epoch "$now_day7" --json)
assert test "$(jq -r '.review_trigger.days_reached' <<< "$json_day7")" = 'true'
assert test "$(jq -r '.review_trigger.review_due' <<< "$json_day7")" = 'true'

# At run-count threshold (--min-runs 4) => review_due=true even on day 4
json_runs=$(luajit "$summary_bin" --file "$fixture/sample-runs.ndjson" --min-runs 4 --min-days 7 --now-epoch "$now_day4" --json)
assert test "$(jq -r '.review_trigger.runs_reached' <<< "$json_runs")" = 'true'
assert test "$(jq -r '.review_trigger.review_due' <<< "$json_runs")" = 'true'

# Project filter isolates validate (3 telemetry runs)
json_proj=$(luajit "$summary_bin" --file "$fixture/sample-runs.ndjson" --project validate --now-epoch "$now_day4" --json)
assert test "$(jq -r '.telemetry_runs' <<< "$json_proj")" = '3'

# Human text output contains REVIEW DUE banner when due, and input file is untouched
text_day7=$(luajit "$summary_bin" --file "$fixture/sample-runs.ndjson" --min-runs 25 --min-days 7 --now-epoch "$now_day7")
assert test "${text_day7#*REVIEW DUE:}" != "$text_day7"
assert test "$(sha256sum "$fixture/sample-runs.ndjson")" = "$before_hash"

printf 'build-budget nix telemetry: %d checks, %d failure(s)\n' "$checks" "$failures"
exit "$failures"
