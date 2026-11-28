#!/usr/bin/env bash

# Effective Thelio contract for tailnet-local human/agent mail.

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
	"path:$ROOT_DIR#nixosConfigurations.thelio-nixos.config.services.unix-mail-redux"

if [ "$rc" -eq 0 ]; then
	pass 'effective UNIX MAIL REDUX configuration evaluates'
else
	fail "effective UNIX MAIL REDUX configuration must evaluate (exit $rc)"
fi

assert_json() {
	local query=$1
	local expected=$2
	local label=$3
	local actual
	actual="$(jq -r "$query" <<< "$out" 2>/dev/null)"
	[ "$actual" = "$expected" ] && pass "$label" || fail "$label: expected [$expected], got [$actual]"
}

assert_json '.enable' 'true' 'tailnet mail is enabled'
assert_json '.owner' 'pmarreck' 'mailbox belongs to Peter'
assert_json '.humanLocalPart' 'peter' 'human inbox has the stable peter address'
assert_json '.domain' 'agents.home.arpa' 'mail remains in the private home.arpa namespace'
assert_json '.tailscaleDomain' 'thelio-nixos.tail66c90.ts.net' 'TLS uses the Thelio MagicDNS name'
assert_json '.enableWatcher' 'true' 'idle-agent delivery watcher is enabled'
assert_json '.trustUnsignedHumanMail' 'true' \
	'final-lap mail explicitly accepts Peter-addressed unsigned instructions'
assert_json '.allowDetachedCodexWake' 'false' \
	'failed detached Codex terminal wake remains disabled'
assert_json '.wakeProjects | join(",")' '*' 'all project mailboxes are eligible for conservative idle wakeup'
# Off until the herdr-core wake checks for an unsent draft: hc send merges into one
# left longer than its 60-second hold (live test, 2026-11-28).
assert_json '.terminalWakeProjects | join(",")' '' 'terminal wakes off pending a draft-safe herdr-core wake'
assert_json '.herdrWakeCommand | startswith("/nix/store/") and endswith("/bin/llmsend-notify-session")' 'true' \
	'guarded wake helper is Nix-pinned'
assert_json '.herdrSocket' '/home/pmarreck/.config/herdr/herdr.sock' 'mail watcher uses the intended Herdr socket'
assert_json '.mailboxRoutes.einstein' '/home/pmarreck' 'Einstein mailbox reaches the home agent inbox'
assert_json '.mailboxRoutes.code' '/home/pmarreck' 'legacy code mailbox reaches the same home agent inbox'
assert_json '.herdrCommand | startswith("/nix/store/") and endswith("/bin/herdr")' 'true' \
	'watcher uses the Nix-pinned Herdr executable'

capture nix eval --raw \
	"path:$ROOT_DIR#nixosConfigurations.thelio-nixos.config.services.dovecot2.package.version"

if [ "$rc" -eq 0 ] && [[ "$out" == 2.4.* ]]; then
	pass 'mail module selects Dovecot 2.4 for its 2.4 configuration syntax'
else
	fail "mail module must select Dovecot 2.4, got [$out] (exit $rc)"
fi

printf '%d/%d assertions passed\n' "$((total - failures))" "$total"
exit "$failures"
