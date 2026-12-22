#!/usr/bin/env bash
# nix-gc.service must run strictly lower priority than nix-daemon.service
# (Nice=10, CPUWeight=25, IOWeight=25) so long weekly GC runs cannot starve
# active builds or flake evaluations.
set -u
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$HOME/dotfiles/bin/src/capture.bash"
failures=0; total=0
pass() { total=$((total + 1)); printf 'ok - %s\n' "$1"; }
fail() { total=$((total + 1)); failures=$((failures + 1)); printf 'not ok - %s\n' "$1" >&2; }

out=""; err=""; rc=0
capture nix eval --json \
	"path:$ROOT_DIR#nixosConfigurations.thelio-nixos.config.systemd.services" \
	--apply 's: { gc = s."nix-gc".serviceConfig; daemon = s."nix-daemon".serviceConfig; }'
if [ "$rc" -eq 0 ]; then
	pass 'nix-gc and nix-daemon serviceConfig evaluate'
else
	fail "serviceConfig evaluation failed (exit $rc)"
fi

if jq -e '(.gc.Nice // 0) == 19 and (.gc.Nice // 0) > (.daemon.Nice // 0)' <<<"$out" >/dev/null 2>&1; then
	pass 'nix-gc runs at Nice=19 (strictly below nix-daemon)'
else
	fail "nix-gc Nice must be 19 and > nix-daemon Nice (got: $out)"
fi
if jq -e '(.gc.CPUWeight // 100) == 10 and (.gc.CPUWeight // 100) < (.daemon.CPUWeight // 100)' <<<"$out" >/dev/null 2>&1; then
	pass 'nix-gc CPUWeight=10 (strictly below nix-daemon)'
else
	fail "nix-gc CPUWeight must be 10 and < nix-daemon CPUWeight (got: $out)"
fi
if jq -e '(.gc.IOWeight // 100) == 10 and (.gc.IOWeight // 100) < (.daemon.IOWeight // 100)' <<<"$out" >/dev/null 2>&1; then
	pass 'nix-gc IOWeight=10 (strictly below nix-daemon)'
else
	fail "nix-gc IOWeight must be 10 and < nix-daemon IOWeight (got: $out)"
fi
if jq -e '.gc.IOSchedulingClass == "idle"' <<<"$out" >/dev/null 2>&1; then
	pass 'nix-gc uses IOSchedulingClass=idle'
else
	fail "nix-gc IOSchedulingClass must be idle (got: $out)"
fi

printf '%d/%d assertions passed\n' "$((total - failures))" "$total"
exit "$failures"
