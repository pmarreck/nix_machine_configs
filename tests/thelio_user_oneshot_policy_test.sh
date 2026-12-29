#!/usr/bin/env bash
# Verify Thelio's long-running Type=oneshot user maintenance units
# (fleet-status and fsearch-update) cannot stall nixos-rebuild switch or
# starve interactive rpool HDD I/O, and that fsearch-update.timer stays
# disabled pending exclusion-list review.

set -u

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
FLAKE_REF="${THELIO_FLAKE_REF:-path:$ROOT_DIR}"
failures=0
total=0

pass() { total=$((total + 1)); printf 'ok - %s\n' "$1"; }
fail() { total=$((total + 1)); failures=$((failures + 1)); printf 'not ok - %s\n' "$1" >&2; }

out="$(nix eval --no-eval-cache --json "$FLAKE_REF#nixosConfigurations.thelio-nixos.config" --apply '
	c: {
		fleet = {
			restartIfChanged = c.systemd.user.services.fleet-status.restartIfChanged or null;
			stopIfChanged = c.systemd.user.services.fleet-status.stopIfChanged or null;
			nice = c.systemd.user.services.fleet-status.serviceConfig.Nice or null;
			ioClass = c.systemd.user.services.fleet-status.serviceConfig.IOSchedulingClass or null;
			ioWeight = c.systemd.user.services.fleet-status.serviceConfig.IOWeight or null;
		};
		fsearch = {
			restartIfChanged = c.systemd.user.services.fsearch-update.restartIfChanged or null;
			stopIfChanged = c.systemd.user.services.fsearch-update.stopIfChanged or null;
			nice = c.systemd.user.services.fsearch-update.serviceConfig.Nice or null;
			ioClass = c.systemd.user.services.fsearch-update.serviceConfig.IOSchedulingClass or null;
			ioWeight = c.systemd.user.services.fsearch-update.serviceConfig.IOWeight or null;
			timerWantedBy = c.systemd.user.timers.fsearch-update.wantedBy or [];
		};
	}
' 2>&1)"
rc=$?

if [ "$rc" -eq 0 ]; then
	pass "thelio-nixos user oneshot policy evaluates"
else
	fail "thelio-nixos evaluation failed (rc=$rc): $out"
fi

if jq -e '.fleet.restartIfChanged == false and .fleet.stopIfChanged == false and .fleet.ioClass == "idle" and .fleet.ioWeight == 10' <<<"$out" >/dev/null 2>&1; then
	pass "fleet-status.service opts out of switch restarts and runs at idle I/O priority"
else
	fail "fleet-status.service policy mismatch: $(jq -c .fleet <<<"$out" 2>/dev/null)"
fi

if jq -e '.fsearch.restartIfChanged == false and .fsearch.stopIfChanged == false and .fsearch.nice == 19 and .fsearch.ioClass == "idle" and .fsearch.ioWeight == 10' <<<"$out" >/dev/null 2>&1; then
	pass "fsearch-update.service opts out of switch restarts and runs at Nice=19 idle I/O"
else
	fail "fsearch-update.service policy mismatch: $(jq -c .fsearch <<<"$out" 2>/dev/null)"
fi

if jq -e '(.fsearch.timerWantedBy | length) == 0' <<<"$out" >/dev/null 2>&1; then
	pass "fsearch-update.timer stays disabled (wantedBy=[]) pending exclusion review"
else
	fail "fsearch-update.timer must stay disabled: $(jq -c .fsearch.timerWantedBy <<<"$out" 2>/dev/null)"
fi

printf '%d/%d assertions passed\n' "$((total - failures))" "$total"
exit "$failures"
