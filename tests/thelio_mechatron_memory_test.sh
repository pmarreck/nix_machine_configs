#!/usr/bin/env bash

# Effective Thelio contract for the Mechatron CI orchestration slice. Nix flake
# evaluation, libgit2 tarball unpacking, and attic compression run in
# mechatron-prime-ci.slice across two concurrent lanes even though builders run
# under nix-daemon; keep a single high-headroom slice budget without a stale
# per-unit 200% override on the coordinator service.

set -u

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$HOME/dotfiles/bin/src/capture.bash"

failures=0
total=0

pass() { total=$((total + 1)); printf 'ok - %s\n' "$1"; }
fail() { total=$((total + 1)); failures=$((failures + 1)); printf 'not ok - %s\n' "$1" >&2; }

out=""
err=""
rc=0
capture nix eval --json \
	"path:$ROOT_DIR#nixosConfigurations.thelio-nixos.config.systemd" \
	--apply 's: {
		slice = s.slices."mechatron-prime-ci".sliceConfig or {};
		worker = s.services."mechatron-prime-worker".serviceConfig or {};
	}'

if [ "$rc" -eq 0 ]; then
	pass 'effective Mechatron CI slice and worker service configuration evaluate'
else
	fail "effective Mechatron CI configuration must evaluate (exit $rc)"
fi

cpu_quota="$(jq -r '.slice.CPUQuota // ""' <<< "$out" 2>/dev/null)"
memory_high="$(jq -r '.slice.MemoryHigh // ""' <<< "$out" 2>/dev/null)"
memory_max="$(jq -r '.slice.MemoryMax // ""' <<< "$out" 2>/dev/null)"
memory_swap_max="$(jq -r '.slice.MemorySwapMax // ""' <<< "$out" 2>/dev/null)"
tasks_max="$(jq -r '.slice.TasksMax // ""' <<< "$out" 2>/dev/null)"
worker_cpu_quota="$(jq -r '.worker.CPUQuota // ""' <<< "$out" 2>/dev/null)"

[ "$cpu_quota" = '6400%' ] \
	&& pass 'Mechatron CI slice grants 6400% CPU (64 threads across two orchestration lanes)' \
	|| fail "Mechatron CI slice CPUQuota must be 6400%, got '$cpu_quota'"

[ "$memory_high" = '12G' ] \
	&& pass 'Mechatron CI slice gets a 12 GiB unthrottled working set' \
	|| fail "Mechatron CI slice MemoryHigh must be 12G, got '$memory_high'"

[ "$memory_max" = '16G' ] \
	&& pass 'Mechatron CI slice has a bounded 16 GiB hard ceiling' \
	|| fail "Mechatron CI slice MemoryMax must be 16G, got '$memory_max'"

[ "$memory_swap_max" = '1G' ] \
	&& pass 'Mechatron CI slice cannot silently churn unlimited swap' \
	|| fail "Mechatron CI slice MemorySwapMax must be 1G, got '$memory_swap_max'"

[ "$tasks_max" = '8192' ] \
	&& pass 'Mechatron CI slice grants 8192 tasks across two concurrent fetch/eval lanes' \
	|| fail "Mechatron CI slice TasksMax must be 8192, got '$tasks_max'"

[ -z "$worker_cpu_quota" ] \
	&& pass 'mechatron-prime-worker coordinator carries no stale per-unit CPUQuota override' \
	|| fail "mechatron-prime-worker coordinator must not override CPUQuota, got '$worker_cpu_quota'"

printf '%d/%d assertions passed\n' "$((total - failures))" "$total"
exit "$failures"
