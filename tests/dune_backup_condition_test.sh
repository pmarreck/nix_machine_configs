#!/usr/bin/env bash
set -u

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$HOME/dotfiles/bin/src/capture.bash"
out="" err="" rc=0
failures=0
check() {
	local label="$1"
	shift
	if "$@" >/dev/null; then printf 'ok - %s\n' "$label"; else printf 'not ok - %s\n' "$label"; failures=$((failures + 1)); fi
}

capture nix eval --json "path:$root#nixosConfigurations.thelio-nixos.config" --apply 'c: let s = c.systemd.user.services; in {
  world = {
    Type = s.dune-world.serviceConfig.Type or null;
    RemainAfterExit = s.dune-world.serviceConfig.RemainAfterExit or false;
  };
  heal = {
    ExecCondition = s.dune-world-heal.serviceConfig.ExecCondition or null;
  };
  backup = {
    Type = s.dune-backup.serviceConfig.Type or null;
    ExecCondition = s.dune-backup.serviceConfig.ExecCondition or null;
    ExecStart = s.dune-backup.serviceConfig.ExecStart or null;
    ExecStartPost = s.dune-backup.serviceConfig.ExecStartPost or null;
    NoNewPrivileges = s.dune-backup.serviceConfig.NoNewPrivileges or false;
    RestrictNamespaces = s.dune-backup.serviceConfig.RestrictNamespaces or false;
  };
  verify = {
    Type = s.dune-backup-verify.serviceConfig.Type or null;
    ExecCondition = s.dune-backup-verify.serviceConfig.ExecCondition or null;
    ExecStart = s.dune-backup-verify.serviceConfig.ExecStart or null;
    NoNewPrivileges = s.dune-backup-verify.serviceConfig.NoNewPrivileges or false;
    RestrictNamespaces = s.dune-backup-verify.serviceConfig.RestrictNamespaces or false;
  };
  update = {
    ExecCondition = s.dune-update-check.serviceConfig.ExecCondition or null;
  };
}'
if [ "$rc" -ne 0 ]; then printf 'not ok - effective Dune unit configuration evaluates\n%s\n' "$err" >&2; exit 1; fi
config="$out"

check 'dune-world stays active after start so live-world failures still run backups' \
	jq -e '.world.Type == "oneshot" and .world.RemainAfterExit == true' <<< "$config"
check 'dune-backup checks dune-world.service active via ExecCondition matching heal' \
	jq -e '(.backup.ExecCondition | type == "string") and (.backup.ExecCondition == .heal.ExecCondition) and (.backup.ExecCondition | endswith("/bin/systemctl --user is-active --quiet dune-world.service"))' <<< "$config"
check 'dune-backup-verify checks dune-world.service active via ExecCondition matching heal' \
	jq -e '(.verify.ExecCondition | type == "string") and (.verify.ExecCondition == .heal.ExecCondition) and (.verify.ExecCondition | endswith("/bin/systemctl --user is-active --quiet dune-world.service"))' <<< "$config"
check 'dune-update-check stays unconditioned so update and token notices run while world is stopped' \
	jq -e '.update.ExecCondition == null' <<< "$config"
check 'dune-backup preserves backup create, prune, and sandbox hardening' \
	jq -e '.backup.Type == "oneshot" and (.backup.ExecStart | endswith(" backup create --label scheduled")) and (.backup.ExecStartPost | endswith(" backup prune")) and .backup.NoNewPrivileges == true and .backup.RestrictNamespaces == true' <<< "$config"
check 'dune-backup-verify preserves verify latest and sandbox hardening' \
	jq -e '.verify.Type == "oneshot" and (.verify.ExecStart | endswith(" backup verify latest")) and .verify.NoNewPrivileges == true and .verify.RestrictNamespaces == true' <<< "$config"

exit "$failures"
