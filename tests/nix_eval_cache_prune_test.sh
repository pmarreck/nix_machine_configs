#!/usr/bin/env bash
# Deterministic red/green tests for size-capped LRU Nix eval-cache eviction.
# Covers:
#   1. Size-triggered (not pure staleness): very old files under budget are kept.
#   2. Byte-cap LRU eviction: oldest max(atime, mtime) groups (including -wal/-shm
#      companions) are evicted first; old-mtime / fresh-atime DBs are retained.
#   3. Entry-count cap eviction: small files exceeding --max-entries are pruned LRU.
#   4. Recent-idle guard (--min-idle-sec) protects recently-touched DBs.
#   5. Live open-FD guard (/proc/<pid>/fd) skips open DBs even when oldest.
#   6. Safety guards: refuses symlink target dir; preserves non-matching & symlink files.
#   7. Dry-run mutates zero files and reports accurate JSON totals.
#   8. Nix package builds and runs standalone, and thelio-nixos exposes the daily
#      user timer and low-priority hardened service.

set -u

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SCRIPT="$ROOT_DIR/scripts/nix-eval-cache-prune.lua"
source "$HOME/dotfiles/bin/src/capture.bash"

failures=0
total=0

pass() {
	total=$((total + 1))
	printf 'ok - %s\n' "$1"
}

fail() {
	total=$((total + 1))
	failures=$((failures + 1))
	printf 'not ok - %s\n' "$1" >&2
}

TMP_WORK="$(mktemp -d)"
holder_pid=""
cleanup() {
	if [ -n "$holder_pid" ] && kill -0 "$holder_pid" 2>/dev/null; then
		kill "$holder_pid" 2>/dev/null || true
		wait "$holder_pid" 2>/dev/null || true
	fi
	rm -rf -- "${TMP_WORK:?}"
}
trap cleanup EXIT

make_file() {
	local path="$1" bytes="$2" atime="$3" mtime="$4"
	dd if=/dev/zero of="$path" bs=1 count="$bytes" status=none
	touch -a -d "@$atime" "$path"
	touch -m -d "@$mtime" "$path"
}

NOW=1800000000
OLD_1=$((NOW - 86400 * 100))
OLD_2=$((NOW - 86400 * 60))
OLD_3=$((NOW - 86400 * 30))
MID_1=$((NOW - 86400 * 5))
RECENT=$((NOW - 120))

if [ -x "$SCRIPT" ]; then
	pass "nix-eval-cache-prune.lua exists and is executable"
else
	fail "nix-eval-cache-prune.lua missing or not executable: $SCRIPT"
fi

# --- Case 1: Under budget with very old files -> 0 evictions (size-triggered LRU, not staleness) ---
c1="$TMP_WORK/case1"
mkdir -p "$c1"
make_file "$c1/0001.sqlite" 1000 "$OLD_1" "$OLD_1"
make_file "$c1/0002.sqlite" 1000 "$OLD_2" "$OLD_2"

out=""; err=""; rc=0
capture luajit "$SCRIPT" --dir "$c1" --max-bytes 4096 --max-entries 10 --min-idle-sec 600 --now "$NOW" --json
if [ "$rc" -eq 0 ] && jq -e '.evicted_groups == 0 and .after_groups == 2 and .after_bytes == 2000' <<<"$out" >/dev/null 2>&1; then
	pass "under budget keeps very old cache files without evicting"
else
	fail "under-budget test failed (rc=$rc out=$out err=$err)"
fi
if [ -f "$c1/0001.sqlite" ] && [ -f "$c1/0002.sqlite" ]; then
	pass "under-budget files remain on disk"
else
	fail "under-budget unexpectedly removed files"
fi

# --- Case 2: Over byte cap -> evicts oldest max(atime, mtime) group + companions; keeps fresh-atime DB ---
c2="$TMP_WORK/case2"
mkdir -p "$c2"
# Group aaaa: oldest (100d old) with -wal and -shm companions (total 1500 bytes)
make_file "$c2/aaaa.sqlite" 1000 "$OLD_1" "$OLD_1"
make_file "$c2/aaaa.sqlite-wal" 300 "$OLD_1" "$OLD_1"
make_file "$c2/aaaa.sqlite-shm" 200 "$OLD_1" "$OLD_1"
# Group bbbb: old mtime (100d), FRESH atime (5d) -> must survive over cccc! (total 1000 bytes)
make_file "$c2/bbbb.sqlite" 1000 "$MID_1" "$OLD_1"
# Group cccc: 60d old both atime and mtime -> second oldest, evicted to fit 1500-byte cap (total 1000 bytes)
make_file "$c2/cccc.sqlite" 1000 "$OLD_2" "$OLD_2"
# Group dddd: 30d old (total 500 bytes)
make_file "$c2/dddd.sqlite" 500 "$OLD_3" "$OLD_3"
# Total = 4000 bytes across 4 groups. Cap = 1500 bytes -> evict aaaa (1500) + cccc (1000) -> 1500 remaining (bbbb + dddd).

# First verify --dry-run touches nothing
out=""; err=""; rc=0
capture luajit "$SCRIPT" --dir "$c2" --max-bytes 1500 --max-entries 100 --min-idle-sec 600 --now "$NOW" --dry-run --json
if [ "$rc" -eq 0 ] && jq -e '.dry_run == true and .before_bytes == 4000 and .before_groups == 4 and .evicted_groups == 2 and .evicted_files == 4 and .evicted_bytes == 2500 and .after_bytes == 1500 and .after_groups == 2' <<<"$out" >/dev/null 2>&1 \
	&& [ -f "$c2/aaaa.sqlite" ] && [ -f "$c2/aaaa.sqlite-wal" ] && [ -f "$c2/cccc.sqlite" ]; then
	pass "dry-run predicts exact LRU byte-cap eviction without modifying disk"
else
	fail "dry-run byte-cap test failed (rc=$rc out=$out err=$err)"
fi

# Now run real eviction
out=""; err=""; rc=0
capture luajit "$SCRIPT" --dir "$c2" --max-bytes 1500 --max-entries 100 --min-idle-sec 600 --now "$NOW" --json
if [ "$rc" -eq 0 ] && jq -e '.dry_run == false and .evicted_groups == 2 and .evicted_files == 4 and .evicted_bytes == 2500 and .after_bytes == 1500 and .after_groups == 2' <<<"$out" >/dev/null 2>&1; then
	pass "byte-cap eviction reports exact freed groups, files, and bytes"
else
	fail "real byte-cap eviction failed (rc=$rc out=$out err=$err)"
fi
if [ ! -e "$c2/aaaa.sqlite" ] && [ ! -e "$c2/aaaa.sqlite-wal" ] && [ ! -e "$c2/aaaa.sqlite-shm" ] && [ ! -e "$c2/cccc.sqlite" ] \
	&& [ -f "$c2/bbbb.sqlite" ] && [ -f "$c2/dddd.sqlite" ]; then
	pass "evicted oldest groups with companions while retaining fresh-atime old-mtime DB"
else
	fail "unexpected post-eviction files in $c2: $(ls -1 "$c2")"
fi

# --- Case 3: Over entry-count cap with small files ---
c3="$TMP_WORK/case3"
mkdir -p "$c3"
make_file "$c3/0001.sqlite" 100 "$OLD_1" "$OLD_1"
make_file "$c3/0002.sqlite" 100 "$OLD_2" "$OLD_2"
make_file "$c3/0003.sqlite" 100 "$OLD_3" "$OLD_3"
make_file "$c3/0004.sqlite" 100 "$MID_1" "$MID_1"

out=""; err=""; rc=0
capture luajit "$SCRIPT" --dir "$c3" --max-bytes 1048576 --max-entries 2 --min-idle-sec 600 --now "$NOW" --json
if [ "$rc" -eq 0 ] && jq -e '.evicted_groups == 2 and .after_groups == 2' <<<"$out" >/dev/null 2>&1 \
	&& [ ! -e "$c3/0001.sqlite" ] && [ ! -e "$c3/0002.sqlite" ] && [ -f "$c3/0003.sqlite" ] && [ -f "$c3/0004.sqlite" ]; then
	pass "entry-count cap evicts oldest groups down to --max-entries"
else
	fail "entry-count cap test failed (rc=$rc out=$out err=$err)"
fi

# --- Case 4: Recent-idle guard skips DBs touched within --min-idle-sec ---
c4="$TMP_WORK/case4"
mkdir -p "$c4"
make_file "$c4/1111.sqlite" 1000 "$RECENT" "$RECENT"
make_file "$c4/2222.sqlite" 1000 "$OLD_1" "$OLD_1"

out=""; err=""; rc=0
capture luajit "$SCRIPT" --dir "$c4" --max-bytes 500 --max-entries 1 --min-idle-sec 600 --now "$NOW" --json
if [ "$rc" -eq 0 ] && jq -e '.evicted_groups == 1 and .skipped_recent == 1 and .after_groups == 1' <<<"$out" >/dev/null 2>&1 \
	&& [ -f "$c4/1111.sqlite" ] && [ ! -e "$c4/2222.sqlite" ]; then
	pass "min-idle-sec protects recently touched DB even when over budget"
else
	fail "min-idle-sec test failed (rc=$rc out=$out err=$err)"
fi

# --- Case 5: Live open-FD guard skips open DB even when oldest ---
c5="$TMP_WORK/case5"
mkdir -p "$c5"
make_file "$c5/0001.sqlite" 1000 "$OLD_1" "$OLD_1"
make_file "$c5/0002.sqlite" 1000 "$OLD_2" "$OLD_2"
make_file "$c5/0003.sqlite" 1000 "$OLD_3" "$OLD_3"

mkfifo "$TMP_WORK/ready.fifo" "$TMP_WORK/release.fifo"
(
	exec 9< "$c5/0001.sqlite"
	printf 'ready\n' > "$TMP_WORK/ready.fifo"
	read -r _ < "$TMP_WORK/release.fifo"
) &
holder_pid=$!
read -r _ < "$TMP_WORK/ready.fifo"
# Re-stamp 0001.sqlite to be strictly oldest after opening
touch -a -d "@$OLD_1" "$c5/0001.sqlite"
touch -m -d "@$OLD_1" "$c5/0001.sqlite"

out=""; err=""; rc=0
capture luajit "$SCRIPT" --dir "$c5" --max-bytes 2000 --max-entries 2 --min-idle-sec 600 --now "$NOW" --json
printf 'done\n' > "$TMP_WORK/release.fifo"
wait "$holder_pid" || true
holder_pid=""

if [ "$rc" -eq 0 ] && jq -e '.evicted_groups == 1 and .skipped_open == 1 and .after_groups == 2' <<<"$out" >/dev/null 2>&1 \
	&& [ -f "$c5/0001.sqlite" ] && [ ! -e "$c5/0002.sqlite" ] && [ -f "$c5/0003.sqlite" ]; then
	pass "live /proc open-FD guard skips open oldest DB and evicts next oldest closed DB"
else
	fail "open-FD guard test failed (rc=$rc out=$out err=$err)"
fi

# --- Case 6: Symlink dir rejected; non-matching and symlink files preserved ---
c6="$TMP_WORK/case6"
c6_link="$TMP_WORK/case6_link"
mkdir -p "$c6"
ln -s "$c6" "$c6_link"
out=""; err=""; rc=0
capture luajit "$SCRIPT" --dir "$c6_link" --max-bytes 100 --max-entries 1 --now "$NOW"
if [ "$rc" -ne 0 ] && grep -qi 'symlink' <<<"$err"; then
	pass "refuses symlink cache directory"
else
	fail "symlink cache directory should have failed with symlink error (rc=$rc out=$out err=$err)"
fi

make_file "$c6/aaaa.sqlite" 1000 "$OLD_1" "$OLD_1"
make_file "$c6/bbbb.sqlite" 1000 "$OLD_2" "$OLD_2"
make_file "$c6/keep-me.txt" 1000 "$OLD_1" "$OLD_1"
make_file "$TMP_WORK/outside.sqlite" 1000 "$OLD_1" "$OLD_1"
ln -s "$TMP_WORK/outside.sqlite" "$c6/cccc.sqlite"

out=""; err=""; rc=0
capture luajit "$SCRIPT" --dir "$c6" --max-bytes 1000 --max-entries 1 --min-idle-sec 600 --now "$NOW" --json
if [ "$rc" -eq 0 ] && [ ! -e "$c6/aaaa.sqlite" ] && [ -f "$c6/bbbb.sqlite" ] \
	&& [ -f "$c6/keep-me.txt" ] && [ -L "$c6/cccc.sqlite" ] && [ -f "$TMP_WORK/outside.sqlite" ]; then
	pass "ignores non-matching files and symlink entries while evicting only regular sqlite caches"
else
	fail "safety preservation test failed (rc=$rc out=$out err=$err)"
fi

# --- Case 7: Missing directory is a clean no-op ---
out=""; err=""; rc=0
capture luajit "$SCRIPT" --dir "$TMP_WORK/does-not-exist" --max-bytes 1000 --max-entries 10 --json
if [ "$rc" -eq 0 ] && jq -e '.missing == true and .evicted_groups == 0' <<<"$out" >/dev/null 2>&1; then
	pass "missing cache directory exits 0 as clean no-op"
else
	fail "missing dir test failed (rc=$rc out=$out err=$err)"
fi

# --- Case 8: NixOS evaluation on thelio-nixos exposes daily user timer and low-priority service ---
out=""; err=""; rc=0
capture nix eval --json \
	"path:$ROOT_DIR#nixosConfigurations.thelio-nixos.config.systemd.user" \
	--apply 'u: {
		has_service = builtins.hasAttr "nix-eval-cache-prune" u.services;
		has_timer = builtins.hasAttr "nix-eval-cache-prune" u.timers;
		service = if builtins.hasAttr "nix-eval-cache-prune" u.services then {
			unitConfig = u.services."nix-eval-cache-prune".unitConfig;
			serviceConfig = u.services."nix-eval-cache-prune".serviceConfig;
		} else null;
		timer = if builtins.hasAttr "nix-eval-cache-prune" u.timers then {
			wantedBy = u.timers."nix-eval-cache-prune".wantedBy;
			timerConfig = u.timers."nix-eval-cache-prune".timerConfig;
		} else null;
	}'
if [ "$rc" -eq 0 ] && jq -e '
	.has_service == true
	and .has_timer == true
	and .service.serviceConfig.Type == "oneshot"
	and .service.serviceConfig.Nice == 19
	and .service.serviceConfig.IOSchedulingClass == "idle"
	and .service.serviceConfig.TimeoutStartSec == "60min"
	and .service.serviceConfig.NoNewPrivileges == true
	and .service.serviceConfig.PrivateTmp == true
	and (.service.serviceConfig.ExecStart | contains("--max-mib 256"))
	and (.service.serviceConfig.ExecStart | contains("--max-entries 2000"))
	and (.timer.wantedBy | index("timers.target") != null)
	and .timer.timerConfig.OnCalendar == "daily"
	and .timer.timerConfig.Persistent == true
' <<<"$out" >/dev/null 2>&1; then
	pass "thelio-nixos evaluates daily user timer and hardened low-priority nix-eval-cache-prune service"
else
	fail "thelio-nixos eval check failed (rc=$rc out=$out err=$err)"
fi

printf '%d/%d assertions passed\n' "$((total - failures))" "$total"
exit "$failures"
