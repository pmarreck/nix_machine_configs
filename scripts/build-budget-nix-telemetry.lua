#!/usr/bin/env luajit
-- Observe-only Nix json-log-path Unix-socket telemetry collector for build-budget.
-- Dual-mode:
--   1. Library (`require` / `--lib` not needed): exposes deterministic accounting
--      functions driven by an injected monotonic clock for unit tests.
--   2. Daemon (`luajit build-budget-nix-telemetry.lua --socket S --out O [--ready-file R]`):
--      listens on private 0600 AF_UNIX SOCK_STREAM socket S, tracks concurrent Nix
--      clients via poll(2) + signalfd(2), and atomically writes a JSON summary to O
--      on SIGTERM/SIGINT. Never alters job exit status or runtime limits.

local ffi = require("ffi")
local bit = require("bit")

ffi.cdef[[
typedef int32_t pid_t;
typedef uint32_t mode_t;
typedef uint32_t socklen_t;
typedef long time_t;
typedef uint64_t nfds_t;

struct timespec {
	time_t tv_sec;
	long tv_nsec;
};

struct sockaddr_un {
	uint16_t sun_family;
	char sun_path[108];
};

struct pollfd {
	int fd;
	short events;
	short revents;
};

typedef struct {
	uint64_t val[16];
} sigset_t;

struct signalfd_siginfo {
	uint32_t ssi_signo;
	int32_t  ssi_errno;
	int32_t  ssi_code;
	uint32_t ssi_pid;
	uint32_t ssi_uid;
	int32_t  ssi_fd;
	uint32_t ssi_tid;
	uint32_t ssi_band;
	uint32_t ssi_overrun;
	uint32_t ssi_trapno;
	int32_t  ssi_status;
	int32_t  ssi_int;
	uint64_t ssi_ptr;
	uint64_t ssi_utime;
	uint64_t ssi_stime;
	uint64_t ssi_addr;
	uint16_t ssi_addr_lsb;
	uint16_t __pad2;
	int32_t  ssi_syscall;
	uint64_t ssi_call_addr;
	uint32_t ssi_arch;
	uint8_t  __pad[28];
};

int clock_gettime(int clk_id, struct timespec *tp);
int socket(int domain, int type, int protocol);
int bind(int sockfd, const void *addr, socklen_t addrlen);
int listen(int sockfd, int backlog);
int accept4(int sockfd, void *addr, socklen_t *addrlen, int flags);
int poll(struct pollfd *fds, nfds_t nfds, int timeout);
ssize_t read(int fd, void *buf, size_t count);
int close(int fd);
int unlink(const char *pathname);
int chmod(const char *pathname, mode_t mode);
mode_t umask(mode_t mask);
int sigprocmask(int how, const sigset_t *set, sigset_t *oldset);
int signalfd(int fd, const sigset_t *mask, int flags);
]]

local C = ffi.C

local AF_UNIX = 1
local SOCK_STREAM = 1
local SOCK_NONBLOCK = 0x800
local SOCK_CLOEXEC = 0x80000
local CLOCK_MONOTONIC = 1
local POLLIN = 0x0001
local POLLERR = 0x0008
local POLLHUP = 0x0010
local SIG_BLOCK = 0
local SIGINT = 2
local SIGTERM = 15
local SFD_NONBLOCK = 0x800
local SFD_CLOEXEC = 0x80000
local EAGAIN = 11
local EINTR = 4

local ACT_BUILD = 105
local ACT_BUILD_WAITING = 111
local MAX_CLIENTS = 256
local MAX_LINE_BYTES = 1048576

local M = {}

function M.now_monotonic()
	local ts = ffi.new("struct timespec")
	if C.clock_gettime(CLOCK_MONOTONIC, ts) ~= 0 then
		return nil
	end
	return tonumber(ts.tv_sec) + tonumber(ts.tv_nsec) * 1e-9
end

-- Classify Nix 2.35.6 actBuildWaiting text (derivation-building-goal.cc):
--   line 1009: "waiting for a free build user ID for '...'"
--   line 548:  "waiting for a machine to build '...'"
--   line 474:  "waiting for lock on '...'"
function M.classify_wait_text(text)
	if type(text) ~= "string" then return "unknown_wait" end
	if text:find("^waiting for a free build user ID for ") then
		return "slot_user"
	elseif text:find("^waiting for a machine to build ") then
		return "slot_machine"
	elseif text:find("^waiting for lock on ") then
		return "shared_output_lock"
	end
	return "unknown_wait"
end

local function scan_json_string(s, pos)
	if s:sub(pos, pos) ~= '"' then return nil, pos end
	local out = {}
	local i = pos + 1
	local n = #s
	while i <= n do
		local c = s:sub(i, i)
		if c == '"' then
			return table.concat(out), i + 1
		elseif c == '\\' then
			local nxt = s:sub(i + 1, i + 1)
			if nxt == '"' or nxt == '\\' or nxt == '/' then
				out[#out + 1] = nxt; i = i + 2
			elseif nxt == 'n' then out[#out + 1] = '\n'; i = i + 2
			elseif nxt == 'r' then out[#out + 1] = '\r'; i = i + 2
			elseif nxt == 't' then out[#out + 1] = '\t'; i = i + 2
			elseif nxt == 'b' then out[#out + 1] = '\b'; i = i + 2
			elseif nxt == 'f' then out[#out + 1] = '\f'; i = i + 2
			elseif nxt == 'u' and i + 5 <= n then
				local hex = s:sub(i + 2, i + 5)
				if not hex:match("^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$") then
					return nil, i
				end
				if hex:lower() == "001b" then out[#out + 1] = "\27" else out[#out + 1] = "?" end
				i = i + 6
			else
				return nil, i
			end
		else
			out[#out + 1] = c
			i = i + 1
		end
	end
	return nil, i
end

local function extract_json_string_field(s, key)
	local pat = '"' .. key .. '"%s*:%s*'
	local _, e = s:find(pat)
	if not e then return nil end
	local val = scan_json_string(s, e + 1)
	return val
end

-- Strict parser for Nix json-log-path objects (no external JSON library required).
function M.parse_nix_json_line(line)
	if type(line) ~= "string" then return nil, "not_string" end
	local trimmed = line:match("^%s*(.-)%s*$")
	if trimmed == "" or trimmed:sub(1, 1) ~= "{" or trimmed:sub(-1) ~= "}" then
		return nil, "malformed_json"
	end
	local action = extract_json_string_field(trimmed, "action")
	if not action then return nil, "missing_action" end
	local id_str = trimmed:match('"id"%s*:%s*(%d+)')
	local type_str = trimmed:match('"type"%s*:%s*(%d+)')
	local text = extract_json_string_field(trimmed, "text") or ""
	local machine = nil
	local _, fe = trimmed:find('"fields"%s*:%s*%[')
	if fe then
		local i = fe + 1
		local vals = {}
		while i <= #trimmed do
			local c = trimmed:sub(i, i)
			if c == ']' then break
			elseif c == '"' then
				local v, nxt = scan_json_string(trimmed, i)
				if not v then return nil, "malformed_fields" end
				vals[#vals + 1] = v
				i = nxt
			elseif c:match('[%s,]') then
				i = i + 1
			elseif c:match('[%-%d]') then
				local _, ne = trimmed:find('^%-?%d+%.?%d*', i)
				i = (ne or i) + 1
			else
				break
			end
		end
		if #vals >= 2 then machine = vals[2] end
	end
	return {
		action = action,
		id = id_str and tonumber(id_str) or nil,
		type = type_str and tonumber(type_str) or nil,
		text = text,
		machine = machine,
	}
end

function M.new_tracker(now_sec)
	return {
		last_sec = now_sec or 0,
		activities = {},
		active_wait_user = 0,
		active_wait_machine = 0,
		active_wait_lock = 0,
		active_build_local = 0,
		active_build_remote = 0,
		wait_user_sec = 0,
		wait_machine_sec = 0,
		wait_lock_sec = 0,
		build_local_sec = 0,
		build_remote_sec = 0,
		connections = 0,
		events = 0,
		faults = 0,
	}
end

local function adjust(t, kind, delta)
	if kind == "slot_user" then t.active_wait_user = t.active_wait_user + delta
	elseif kind == "slot_machine" then t.active_wait_machine = t.active_wait_machine + delta
	elseif kind == "shared_output_lock" then t.active_wait_lock = t.active_wait_lock + delta
	elseif kind == "build_local" then t.active_build_local = t.active_build_local + delta
	elseif kind == "build_remote" then t.active_build_remote = t.active_build_remote + delta
	end
end

function M.advance(t, now_sec)
	if now_sec == nil or now_sec < t.last_sec then
		t.faults = t.faults + 1
		return
	end
	local dt = now_sec - t.last_sec
	if dt > 0 then
		if t.active_wait_user > 0 then t.wait_user_sec = t.wait_user_sec + dt end
		if t.active_wait_machine > 0 then t.wait_machine_sec = t.wait_machine_sec + dt end
		if t.active_wait_lock > 0 then t.wait_lock_sec = t.wait_lock_sec + dt end
		if t.active_build_local > 0 then t.build_local_sec = t.build_local_sec + dt end
		if t.active_build_remote > 0 then t.build_remote_sec = t.build_remote_sec + dt end
	end
	t.last_sec = now_sec
end

function M.on_connect(t, now_sec)
	M.advance(t, now_sec)
	t.connections = t.connections + 1
end

function M.on_fault(t, now_sec)
	M.advance(t, now_sec)
	t.faults = t.faults + 1
end

function M.on_line(t, now_sec, conn_id, line)
	M.advance(t, now_sec)
	local ev, err = M.parse_nix_json_line(line)
	if not ev then
		t.faults = t.faults + 1
		return nil, err
	end
	t.events = t.events + 1
	if ev.action == "start" and ev.id ~= nil then
		local key = tostring(conn_id) .. ":" .. tostring(ev.id)
		local kind = nil
		if ev.type == ACT_BUILD then
			kind = (ev.machine and ev.machine ~= "") and "build_remote" or "build_local"
		elseif ev.type == ACT_BUILD_WAITING then
			kind = M.classify_wait_text(ev.text)
		end
		if kind and kind ~= "unknown_wait" and not t.activities[key] then
			t.activities[key] = kind
			adjust(t, kind, 1)
		end
	elseif ev.action == "stop" and ev.id ~= nil then
		local key = tostring(conn_id) .. ":" .. tostring(ev.id)
		local kind = t.activities[key]
		if kind then
			t.activities[key] = nil
			adjust(t, kind, -1)
		end
	end
	return ev
end

-- Release any unstopped activities from a disconnected client so a crashed
-- Nix process can never leave a wait or build counter stuck open.
function M.on_disconnect(t, now_sec, conn_id)
	M.advance(t, now_sec)
	local prefix = tostring(conn_id) .. ":"
	for key, kind in pairs(t.activities) do
		if key:sub(1, #prefix) == prefix then
			t.activities[key] = nil
			adjust(t, kind, -1)
		end
	end
end

local function round3(x)
	return math.floor(x * 1000 + 0.5) / 1000
end

function M.finalize(t, now_sec)
	M.advance(t, now_sec)
	local status = "none"
	if t.faults > 0 then
		status = "degraded"
	elseif t.connections > 0 or t.events > 0 then
		status = "ok"
	end
	return {
		nix_wait_user_sec = round3(t.wait_user_sec),
		nix_wait_machine_sec = round3(t.wait_machine_sec),
		nix_wait_lock_sec = round3(t.wait_lock_sec),
		nix_build_local_sec = round3(t.build_local_sec),
		nix_build_remote_sec = round3(t.build_remote_sec),
		nix_telemetry_status = status,
	}
end

local function fmt_num(x)
	local s = string.format("%.3f", x or 0):gsub("0+$", ""):gsub("%.$", "")
	if s == "" or s == "-0" then return "0" end
	return s
end

function M.format_json(summary)
	return string.format(
		'{"nix_wait_user_sec":%s,"nix_wait_machine_sec":%s,"nix_wait_lock_sec":%s,"nix_build_local_sec":%s,"nix_build_remote_sec":%s,"nix_telemetry_status":"%s"}\n',
		fmt_num(summary.nix_wait_user_sec),
		fmt_num(summary.nix_wait_machine_sec),
		fmt_num(summary.nix_wait_lock_sec),
		fmt_num(summary.nix_build_local_sec),
		fmt_num(summary.nix_build_remote_sec),
		summary.nix_telemetry_status
	)
end

local function write_atomic(path, content)
	local tmp = path .. ".tmp"
	local f = io.open(tmp, "wb")
	if not f then return false end
	local ok = f:write(content)
	local closed = f:close()
	if not ok or not closed then
		C.unlink(tmp)
		return false
	end
	local renamed = os.rename(tmp, path)
	if not renamed then
		C.unlink(tmp)
		return false
	end
	return true
end

local function setup_signalfd()
	local mask = ffi.new("sigset_t")
	mask.val[0] = bit.bor(bit.lshift(1ULL, SIGINT - 1), bit.lshift(1ULL, SIGTERM - 1))
	if C.sigprocmask(SIG_BLOCK, mask, nil) ~= 0 then return -1 end
	return C.signalfd(-1, mask, bit.bor(SFD_NONBLOCK, SFD_CLOEXEC))
end

local function create_unix_listener(sock_path)
	if #sock_path >= 108 then return -1, "socket_path_too_long" end
	C.unlink(sock_path)
	local fd = C.socket(AF_UNIX, bit.bor(SOCK_STREAM, SOCK_NONBLOCK, SOCK_CLOEXEC), 0)
	if fd < 0 then return -1, "socket_failed" end
	local addr = ffi.new("struct sockaddr_un")
	addr.sun_family = AF_UNIX
	ffi.copy(addr.sun_path, sock_path, #sock_path)
	local old_mask = C.umask(0x3f) -- 0077
	local rc = C.bind(fd, addr, 2 + #sock_path + 1)
	C.umask(old_mask)
	if rc ~= 0 then
		C.close(fd)
		return -1, "bind_failed"
	end
	C.chmod(sock_path, 0x180) -- 0600
	if C.listen(fd, 64) ~= 0 then
		C.close(fd)
		C.unlink(sock_path)
		return -1, "listen_failed"
	end
	return fd, nil
end

local function run_daemon(sock_path, out_path, ready_file)
	-- Never retain inherited lock/pipe descriptors (e.g., build-budget slot_fd
	-- or caller capture pipes) in the background collector.
	for fd = 3, 255 do C.close(fd) end
	local sig_fd = setup_signalfd()
	if sig_fd < 0 then os.exit(2) end
	local listen_fd = create_unix_listener(sock_path)
	if listen_fd < 0 then
		C.close(sig_fd)
		os.exit(2)
	end
	if ready_file and ready_file ~= "" then
		if not write_atomic(ready_file, "ready\n") then
			C.close(listen_fd)
			C.close(sig_fd)
			C.unlink(sock_path)
			os.exit(2)
		end
	end

	local start_sec = M.now_monotonic() or 0
	local tracker = M.new_tracker(start_sec)
	local clients = {} -- array of { fd, id, buf }
	local next_conn_id = 1
	local read_buf = ffi.new("uint8_t[8192]")
	local sig_buf = ffi.new("struct signalfd_siginfo")
	local stopping = false

	local function accept_pending()
		while true do
			local cfd = C.accept4(listen_fd, nil, nil, bit.bor(SOCK_NONBLOCK, SOCK_CLOEXEC))
			if cfd < 0 then
				local err = ffi.errno()
				if err == EAGAIN or err == EINTR then break end
				M.on_fault(tracker, M.now_monotonic() or tracker.last_sec)
				break
			end
			if #clients >= MAX_CLIENTS then
				M.on_fault(tracker, M.now_monotonic() or tracker.last_sec)
				C.close(cfd)
			else
				local cid = next_conn_id
				next_conn_id = next_conn_id + 1
				M.on_connect(tracker, M.now_monotonic() or tracker.last_sec)
				clients[#clients + 1] = { fd = cfd, id = cid, buf = "" }
			end
		end
	end

	local function drain_client(client)
		local closed = false
		while true do
			local n = tonumber(C.read(client.fd, read_buf, 8192))
			if n > 0 then
				local chunk = ffi.string(read_buf, n)
				client.buf = client.buf .. chunk
				if #client.buf > MAX_LINE_BYTES then
					M.on_fault(tracker, M.now_monotonic() or tracker.last_sec)
					client.buf = ""
					closed = true
					break
				end
				while true do
					local nl = client.buf:find("\n", 1, true)
					if not nl then break end
					local line = client.buf:sub(1, nl - 1)
					client.buf = client.buf:sub(nl + 1)
					if line:match("%S") then
						M.on_line(tracker, M.now_monotonic() or tracker.last_sec, client.id, line)
					end
				end
			elseif n == 0 then
				if client.buf:match("%S") then
					M.on_line(tracker, M.now_monotonic() or tracker.last_sec, client.id, client.buf)
					client.buf = ""
				end
				closed = true
				break
			else
				local err = ffi.errno()
				if err == EAGAIN or err == EINTR then break end
				M.on_fault(tracker, M.now_monotonic() or tracker.last_sec)
				closed = true
				break
			end
		end
		return closed
	end

	while not stopping do
		local nfds = 2 + #clients
		local pfds = ffi.new("struct pollfd[?]", nfds)
		pfds[0].fd = sig_fd; pfds[0].events = POLLIN; pfds[0].revents = 0
		pfds[1].fd = listen_fd; pfds[1].events = POLLIN; pfds[1].revents = 0
		for i = 1, #clients do
			pfds[1 + i].fd = clients[i].fd
			pfds[1 + i].events = POLLIN
			pfds[1 + i].revents = 0
		end
		local ready = C.poll(pfds, nfds, 250)
		if ready < 0 then
			local err = ffi.errno()
			if err ~= EINTR then
				M.on_fault(tracker, M.now_monotonic() or tracker.last_sec)
				break
			end
		elseif ready > 0 then
			if bit.band(pfds[1].revents, POLLIN) ~= 0 then
				accept_pending()
			end
			local i = 1
			while i <= #clients do
				local rev = (i + 1 < nfds) and pfds[1 + i].revents or 0
				if bit.band(rev, bit.bor(POLLIN, POLLHUP, POLLERR)) ~= 0 then
					if drain_client(clients[i]) then
						M.on_disconnect(tracker, M.now_monotonic() or tracker.last_sec, clients[i].id)
						C.close(clients[i].fd)
						table.remove(clients, i)
					else
						i = i + 1
					end
				else
					i = i + 1
				end
			end
			if bit.band(pfds[0].revents, POLLIN) ~= 0 then
				C.read(sig_fd, sig_buf, ffi.sizeof(sig_buf))
				stopping = true
			end
		end
	end

	-- Final non-blocking drain pass before finalizing.
	accept_pending()
	for i = 1, #clients do
		drain_client(clients[i])
		M.on_disconnect(tracker, M.now_monotonic() or tracker.last_sec, clients[i].id)
		C.close(clients[i].fd)
	end
	C.close(listen_fd)
	C.close(sig_fd)
	C.unlink(sock_path)

	local summary = M.finalize(tracker, M.now_monotonic() or tracker.last_sec)
	if not write_atomic(out_path, M.format_json(summary)) then
		os.exit(1)
	end
	os.exit(0)
end

-- Execute daemon mode only when invoked directly as a script (not via require).
local is_main = (type(arg) == "table" and arg[0] ~= nil and debug.getinfo(3, "S") == nil)
if is_main then
	local sock_path, out_path, ready_file = nil, nil, nil
	local i = 1
	while i <= #arg do
		if arg[i] == "--socket" and arg[i + 1] then
			sock_path = arg[i + 1]; i = i + 2
		elseif arg[i] == "--out" and arg[i + 1] then
			out_path = arg[i + 1]; i = i + 2
		elseif arg[i] == "--ready-file" and arg[i + 1] then
			ready_file = arg[i + 1]; i = i + 2
		else
			io.stderr:write("Usage: build-budget-nix-telemetry.lua --socket PATH --out PATH [--ready-file PATH]\n")
			os.exit(2)
		end
	end
	if not sock_path or not out_path then
		io.stderr:write("Usage: build-budget-nix-telemetry.lua --socket PATH --out PATH [--ready-file PATH]\n")
		os.exit(2)
	end
	run_daemon(sock_path, out_path, ready_file)
end

return M
