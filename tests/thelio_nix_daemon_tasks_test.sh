#!/usr/bin/env bash

# Effective Thelio contract for nix-daemon's task ceiling. On a 128-CPU host
# with max-jobs=16 and cores=8, multi-threaded compiler invocations (such as
# Zig 0.16, where `zig build -j<N>` caps concurrent build steps without
# forwarding `-j` to child `zig` processes that each spawn ~127 threads) easily
# exceed an 8192-task cgroup cap and trigger kernel fork rejections. Keep a
# bounded fork-bomb ceiling sized above max-jobs * cores * 128 while preserving
# the CPU and memory caps that protect desktop interactivity.

set -u

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=/dev/null
source "$HOME/dotfiles/bin/src/capture.bash"

failures=0
total=0

pass() { total=$((total + 1)); printf 'ok - %s\n' "$1"; }
fail() { total=$((total + 1)); failures=$((failures + 1)); printf 'not ok - %s\n' "$1" >&2; }

out=""
err=""
rc=0
capture nix eval --json \
	"path:$ROOT_DIR#nixosConfigurations.thelio-nixos.config.systemd.services.nix-daemon.serviceConfig"

if [ "$rc" -eq 0 ]; then
	pass 'effective nix-daemon service configuration evaluates'
else
	fail "effective nix-daemon service configuration must evaluate (exit $rc)"
fi

tasks_max="$(jq -r '.TasksMax // ""' <<< "$out" 2>/dev/null)"
cpu_quota="$(jq -r '.CPUQuota // ""' <<< "$out" 2>/dev/null)"
memory_high="$(jq -r '.MemoryHigh // ""' <<< "$out" 2>/dev/null)"
memory_max="$(jq -r '.MemoryMax // ""' <<< "$out" 2>/dev/null)"
memory_swap_max="$(jq -r '.MemorySwapMax // ""' <<< "$out" 2>/dev/null)"
nice_val="$(jq -r '.Nice // ""' <<< "$out" 2>/dev/null)"

nix_out=""
nix_err=""
nix_rc=0
capture nix eval --json \
	"path:$ROOT_DIR#nixosConfigurations.thelio-nixos.config.nix.settings"
nix_out="$out"
nix_err="$err"
nix_rc="$rc"
: "$nix_err"

if [ "$nix_rc" -eq 0 ]; then
	pass 'effective nix.settings evaluates'
else
	fail "effective nix.settings must evaluate (exit $nix_rc)"
fi

max_jobs="$(jq -r '."max-jobs" // 0' <<< "$nix_out" 2>/dev/null)"
cores="$(jq -r '.cores // 0' <<< "$nix_out" 2>/dev/null)"
min_tasks=$(( max_jobs * cores * 128 * 2 ))

if [[ "$tasks_max" =~ ^[0-9]+$ ]] && [ "$tasks_max" -ge "$min_tasks" ] && [ "$tasks_max" -le 131072 ]; then
	pass "nix-daemon TasksMax ($tasks_max) gives >=2x headroom over ${max_jobs}x${cores}x128 while staying bounded"
else
	fail "nix-daemon TasksMax must be a bounded integer in [$min_tasks, 131072], got '$tasks_max'"
fi

if [ "$cpu_quota" = '8000%' ]; then
	pass 'nix-daemon CPUQuota stays at 8000% (80 of 128 logical CPUs)'
else
	fail "nix-daemon CPUQuota must remain 8000%, got '$cpu_quota'"
fi

if [ "$memory_high" = '48G' ]; then
	pass 'nix-daemon MemoryHigh stays at 48G'
else
	fail "nix-daemon MemoryHigh must remain 48G, got '$memory_high'"
fi

if [ "$memory_max" = '64G' ]; then
	pass 'nix-daemon MemoryMax stays at 64G'
else
	fail "nix-daemon MemoryMax must remain 64G, got '$memory_max'"
fi

if [ "$memory_swap_max" = '8G' ]; then
	pass 'nix-daemon MemorySwapMax stays at 8G'
else
	fail "nix-daemon MemorySwapMax must remain 8G, got '$memory_swap_max'"
fi

if [ "$nice_val" = '10' ]; then
	pass 'nix-daemon Nice stays at 10'
else
	fail "nix-daemon Nice must remain 10, got '$nice_val'"
fi

printf '%d/%d assertions passed\n' "$((total - failures))" "$total"
exit "$failures"
