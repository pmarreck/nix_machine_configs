#!/usr/bin/env bash

# Retired legacy Herdr TUI user-service contract. The legacy `herdr server`
# unit and its OOM override must be absent while user linger and the herdr-core
# login-shell startup remain intact.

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
	"path:$ROOT_DIR#nixosConfigurations.thelio-nixos.config" \
	--apply 'c: { hasHerdr = c.systemd.user.services ? herdr; linger = c.users.users.pmarreck.linger; }'

if [ "$rc" -eq 0 ]; then
	pass 'effective Thelio Herdr retirement config evaluates'
else
	fail "effective Thelio Herdr retirement config must evaluate (exit $rc)"
fi

if jq -e '.hasHerdr == false' <<<"$out" >/dev/null 2>&1; then
	pass 'retired legacy systemd.user.services.herdr is absent'
else
	fail "retired systemd.user.services.herdr must be absent (got: $out)"
fi

if jq -e '.linger == true' <<<"$out" >/dev/null 2>&1; then
	pass 'user manager linger remains enabled for pmarreck'
else
	fail "users.users.pmarreck.linger must remain true (got: $out)"
fi

printf '%d/%d assertions passed\n' "$((total - failures))" "$total"
exit "$failures"
