#!/usr/bin/env bash

# The shared agent hooks (dotfiles install-agent-hooks) register shellcheck-gate
# on every host, and the gate fails open when shellcheck is not on PATH. Every
# NixOS host must therefore install ShellCheck system-wide.

set -u

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

failures=0
total=0

pass() { total=$((total + 1)); printf 'ok - %s\n' "$1"; }
fail() { total=$((total + 1)); failures=$((failures + 1)); printf 'not ok - %s\n' "$1" >&2; }

for host in thelio-nixos framework-nixos tiki-wsl-nixos; do
	packages="$({
		nix eval --json "$ROOT_DIR#nixosConfigurations.$host.config.environment.systemPackages" \
			--apply 'builtins.map (package: package.pname or package.name or "")' 2>/dev/null
	})"
	eval_status=$?
	if [ "$eval_status" -eq 0 ] && jq -e 'map(ascii_downcase) | index("shellcheck") != null' <<<"$packages" >/dev/null; then
		pass "$host installs ShellCheck for shellcheck-gate"
	else
		fail "$host must install ShellCheck for shellcheck-gate"
	fi
done

printf '%d/%d assertions passed\n' "$((total - failures))" "$total"
exit "$failures"
