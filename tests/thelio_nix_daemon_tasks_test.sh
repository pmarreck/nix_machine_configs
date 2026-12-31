#!/usr/bin/env bash

# Effective Thelio CI-host contract for nix-daemon's CPU, memory, parallelism,
# and task ceiling. On a 128-thread host with max-jobs=16 and cores=16, keep a
# bounded fork-bomb ceiling sized above max-jobs * cores * 128 * 2 while
# giving CI 120/128 threads and 80G/96G RAM with Nice=10 interactive preemption.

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

if [ "$max_jobs" = '16' ] && [ "$cores" = '16' ]; then
	pass 'nix.settings uses max-jobs=16 and cores=16 (preserves 16-slot batch concurrency with 2x per-job threads)'
else
	fail "nix.settings must use max-jobs=16 and cores=16, got max-jobs='$max_jobs' cores='$cores'"
fi

if [[ "$tasks_max" =~ ^[0-9]+$ ]] && [ "$tasks_max" -ge "$min_tasks" ] && [ "$tasks_max" -le 131072 ]; then
	pass "nix-daemon TasksMax ($tasks_max) gives >=2x headroom over ${max_jobs}x${cores}x128 while staying bounded"
else
	fail "nix-daemon TasksMax must be a bounded integer in [$min_tasks, 131072], got '$tasks_max'"
fi

if [ "$cpu_quota" = '12000%' ]; then
	pass 'nix-daemon CPUQuota is 12000% (120 of 128 logical CPUs)'
else
	fail "nix-daemon CPUQuota must be 12000%, got '$cpu_quota'"
fi

if [ "$memory_high" = '80G' ]; then
	pass 'nix-daemon MemoryHigh is 80G'
else
	fail "nix-daemon MemoryHigh must be 80G, got '$memory_high'"
fi

if [ "$memory_max" = '96G' ]; then
	pass 'nix-daemon MemoryMax is 96G'
else
	fail "nix-daemon MemoryMax must be 96G, got '$memory_max'"
fi

if [ "$memory_swap_max" = '16G' ]; then
	pass 'nix-daemon MemorySwapMax is 16G'
else
	fail "nix-daemon MemorySwapMax must be 16G, got '$memory_swap_max'"
fi

if [ "$nice_val" = '10' ]; then
	pass 'nix-daemon Nice stays at 10'
else
	fail "nix-daemon Nice must remain 10, got '$nice_val'"
fi

printf '%d/%d assertions passed\n' "$((total - failures))" "$total"
exit "$failures"
