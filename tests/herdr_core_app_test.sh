#!/usr/bin/env bash

# Contract for herdr-core and the Herdr desktop app on the desktop hosts: pinned release
# packages, telemetry off, and a boot-time start of herdr-core from a login shell.

set -u

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CORE="$ROOT_DIR/packages/herdr-core.nix"
APP="$ROOT_DIR/packages/herdr-app.nix"
MODULE="$ROOT_DIR/herdr-core-app.nix"

failures=0
total=0

pass() { total=$((total + 1)); printf 'ok - %s\n' "$1"; }
fail() { total=$((total + 1)); failures=$((failures + 1)); printf 'not ok - %s\n' "$1" >&2; }

if [ -f "$CORE" ] && [ -f "$APP" ] &&
	rg -Fq 'releases.herdr.dev/core/${finalAttrs.version}/herdr-core-linux-x86_64.tar.gz' "$CORE" &&
	rg -Fq 'sha256-MFTsOZLOgMVxXXIcqp3O+mBWch0V3BE/R1CvznY7pd8=' "$CORE" &&
	rg -Fq 'releases.herdr.dev/app/${finalAttrs.version}/herdr-app-linux-x86_64.tar.gz' "$APP" &&
	rg -Fq 'sha256-ihHt153UCzSfcobPUZELYuIRNtr48DAFqf0sTcWDD4M=' "$APP" &&
	! rg -q 'install\.sh' "$CORE" "$APP"; then
	pass 'packages pin the herdr-core and Herdr app release assets without their installers'
else
	fail 'packages must pin the herdr-core and Herdr app release assets and hashes, not run install.sh'
fi

if [ -f "$APP" ] && rg -Fq -- '--set HERDR_TELEMETRY 0' "$APP" && rg -Fq -- '--set DO_NOT_TRACK 1' "$APP"; then
	pass 'the Herdr app launcher turns usage telemetry off'
else
	fail 'the Herdr app launcher must set HERDR_TELEMETRY=0 and DO_NOT_TRACK=1'
fi

versions="$(nix eval --json "$ROOT_DIR#packages.x86_64-linux" --apply 'p: [ p.herdr-core.version p.herdr-app.version ]' 2>/dev/null)"
if [ "$versions" = '["0.1.22","0.1.18"]' ]; then
	pass 'flake exposes herdr-core 0.1.22 and herdr-app 0.1.18'
else
	fail "flake must expose herdr-core 0.1.22 and herdr-app 0.1.18 (got: ${versions:-nothing})"
fi

checks="$(nix eval --json "$ROOT_DIR#checks.x86_64-linux" --apply 'c: [ (c ? herdr-core) (c ? herdr-app) ]' 2>/dev/null)"
if [ "$checks" = '[true,true]' ]; then
	pass 'flake checks smoke-test both herdr packages'
else
	fail 'flake must define checks.x86_64-linux.herdr-core and herdr-app'
fi

# Each desktop host installs both and starts herdr-core from a login shell after boot.
service_expr='c: let s = c.systemd.user.services.herdr-core; in {
	type = s.serviceConfig.Type;
	remain = s.serviceConfig.RemainAfterExit;
	exec = s.serviceConfig.ExecStart;
	wanted = s.wantedBy;
	linger = c.users.users.pmarreck.linger;
	pkgs = map (p: p.pname or "") c.users.users.pmarreck.packages;
}'
for host in thelio-nixos framework-nixos; do
	got="$(nix eval --json "$ROOT_DIR#nixosConfigurations.$host.config" --apply "$service_expr" 2>/dev/null)"
	if [ -n "$got" ] &&
		[ "$(jq -r .type <<<"$got")" = oneshot ] && [ "$(jq -r .remain <<<"$got")" = true ] &&
		jq -e '.exec | test("bash -lc .*hc server start")' <<<"$got" >/dev/null &&
		jq -e '.wanted | index("default.target")' <<<"$got" >/dev/null &&
		[ "$(jq -r .linger <<<"$got")" = true ] &&
		jq -e '.pkgs | index("herdr-core") and index("herdr-app")' <<<"$got" >/dev/null; then
		pass "$host installs herdr-core and the app and starts the core from a login shell"
	else
		fail "$host must install herdr-core and herdr-app and start the core with a oneshot login-shell 'hc server start' (got: ${got:-evaluation failed})"
	fi
done

# Thelio's mail watcher finds and wakes herdr-core agents: it names hc, and its pinned
# llmsend wake helper carries the herdr-core backend.
mail="$(nix eval --json "$ROOT_DIR#nixosConfigurations.thelio-nixos.config.systemd.services.unix-mail-redux-watch.environment" \
	--apply 'e: { hc = e.POST_HC; wake = e.POST_HERDR_WAKE; }' 2>/dev/null)"
mail_hc="$(jq -r '.hc // empty' <<<"$mail" 2>/dev/null)"
mail_wake="$(jq -r '.wake // empty' <<<"$mail" 2>/dev/null)"
if [[ $mail_hc == /nix/store/*-herdr-core-0.1.22/bin/hc ]] &&
	nix build --no-link "$ROOT_DIR#nixosConfigurations.thelio-nixos.config.systemd.units.\"unix-mail-redux-watch.service\".unit" >/dev/null 2>&1 &&
	rg -q 'exec "\$BASH" "\$script_dir/hc-notify"' "$mail_wake" &&
	mail_scripts="$(sed -n 's/^export LLMSEND_SCRIPT_DIR=//p' "$mail_wake")" &&
	[ -f "$mail_scripts/hc-notify" ] && [ -f "$mail_scripts/hc_composer.lua" ] &&
	rg -q 'hc_composer_cli.lua' "$mail_scripts/hc-notify" &&
	rg -qF "'Auto mode: edits & safe commands auto-approved (shift+tab to cycle)'" "$mail_scripts/hc_composer.lua" &&
	rg -qF 'done) guard=() ;;' "$mail_scripts/hc-notify"; then
	# hc send alone merges into a draft left over 60 s; the helper must check the composer,
	# and know Antigravity's empty-composer placeholder or every wake to Antigravity defers;
	# it must wake a "done" agent (turn finished, unobserved) or most wakes defer.
	pass 'thelio mail watcher names herdr-core hc; its wake helper checks for a draft (Antigravity too) and wakes done agents'
else
	fail "thelio mail watcher must set POST_HC to herdr-core's hc and pin an llmsend wake helper with hc-notify (got: ${mail:-evaluation failed})"
fi

rules="$(nix eval --json "$ROOT_DIR#nixosConfigurations.thelio-nixos.config.systemd.user.tmpfiles.users.pmarreck.rules" 2>/dev/null)"
# The linked file's contents, read at evaluation time (it is a small text file).
cfg_text="$(nix eval --raw "$ROOT_DIR#nixosConfigurations.thelio-nixos.config.systemd.user.tmpfiles.users.pmarreck.rules" \
	--apply 'r: let rule = builtins.head (builtins.filter (x: builtins.match "L\\+ %h/.config/herdr-core/config.toml .*" x != null) r);
		    prefix = "L+ %h/.config/herdr-core/config.toml - - - - ";
		# substring keeps the string context that pure evaluation needs to read a store path.
		in builtins.readFile (builtins.substring (builtins.stringLength prefix) 4096 rule)' 2>/dev/null)"
if rg -q '^notes = false$' <<<"$cfg_text" && rg -q '^draft_wait = 600$' <<<"$cfg_text"; then
	pass 'herdr-core config turns its own notes off and holds sends 10 minutes for a draft'
else
	fail "thelio must link ~/.config/herdr-core/config.toml with notes = false and draft_wait = 600 (got: ${rules:-evaluation failed})"
fi

if [ -f "$MODULE" ] && ! rg -q 'herdr-core serve' "$MODULE"; then
	pass 'the module leaves the server lifecycle to herdr-core (no second server unit)'
else
	fail 'the module must not run its own herdr-core server next to the one herdr-core manages'
fi

printf '%s/%s assertions passed\n' "$((total - failures))" "$total"
exit "$failures"
