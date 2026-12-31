#!/usr/bin/env bash
# Red/green verification of the six Thelio UI responsiveness fixes:
#   1. zramSwap (zstd, 25% RAM, priority 100 > NVMe swap -2)
#   2. rotational-io.nix BFQ + nr_requests=256 udev rule ordered strictly AFTER
#      NixOS's 99-local.rules zfs_member scheduler="none" override (for rotational=1 only)
#   3. Complete cgroup v2 ancestor memory & priority protection:
#      user.slice -> user-1000.slice -> user@.service (with LimitNICE=30) ->
#      session.slice -> org.gnome.Shell@.service drop-in
#   4. services.ananicy (ananicy-cpp + ananicy-rules-cachyos, apply_cgroup=false,
#      custom compiler-throttle & interactive-compositor rules)
#   5. Bounded byte dirty writeback sysctls (64 MiB background / 256 MiB max)
#      with legacy percentage ratio keys cleared.
#   6. Transparent huge page defrag set to "defer" across reboots on Thelio only
#      (leaving transparent_hugepage/enabled untouched at kernel default madvise).

set -u

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$HOME/dotfiles/bin/src/capture.bash"

failures=0
total=0

pass() { total=$((total + 1)); printf 'ok - %s\n' "$1"; }
fail() { total=$((total + 1)); failures=$((failures + 1)); printf 'not ok - %s\n' "$1" >&2; }

out=""; err=""; rc=0
capture nix eval --no-eval-cache --json \
	"path:$ROOT_DIR#nixosConfigurations.thelio-nixos.config" \
	--apply 'c: {
		zram = {
			enable = c.zramSwap.enable;
			algorithm = c.zramSwap.algorithm;
			memoryPercent = c.zramSwap.memoryPercent;
			priority = c.zramSwap.priority;
		};
		udev_extra = c.services.udev.extraRules;
		udev_pkg_names = map (p: p.name or "") c.services.udev.packages;
		kernel_modules = c.boot.kernelModules;
		slices = {
			user = c.systemd.slices.user.sliceConfig or {};
			user1000 = c.systemd.slices."user-1000".sliceConfig or {};
		};
		user_at = c.systemd.services."user@".serviceConfig or {};
		user_session = c.systemd.user.slices.session.sliceConfig or {};
		gnome_shell = {
			strategy = c.systemd.user.services."org.gnome.Shell@".overrideStrategy or "";
			serviceConfig = c.systemd.user.services."org.gnome.Shell@".serviceConfig or {};
		};
		ananicy = {
			enable = c.services.ananicy.enable;
			pkg_name = if c.services.ananicy.enable then (c.services.ananicy.package.pname or c.services.ananicy.package.name or "") else "";
			rules_provider = if c.services.ananicy.enable then (c.services.ananicy.rulesProvider.pname or c.services.ananicy.rulesProvider.name or "") else "";
			ananicy_etc = if c.services.ananicy.enable then c.environment.etc."ananicy.d".source.outPath else "";
			settings = c.services.ananicy.settings;
			extraRules = c.services.ananicy.extraRules;
			extraTypes = c.services.ananicy.extraTypes;
		};
		sysctl = {
			dirty_ratio = c.boot.kernel.sysctl."vm.dirty_ratio" or null;
			dirty_background_ratio = c.boot.kernel.sysctl."vm.dirty_background_ratio" or null;
			dirty_bytes = c.boot.kernel.sysctl."vm.dirty_bytes" or null;
			dirty_background_bytes = c.boot.kernel.sysctl."vm.dirty_background_bytes" or null;
		};
		tmpfiles_rules = c.systemd.tmpfiles.rules;
		kernel_params = c.boot.kernelParams;
	}'
if [ "$rc" -eq 0 ]; then
	pass "thelio-nixos UI responsiveness config evaluates"
else
	fail "thelio-nixos evaluation failed (rc=$rc err=$err)"
fi

# 1. zramSwap
if jq -e '.zram.enable == true and .zram.algorithm == "zstd" and .zram.memoryPercent == 25 and .zram.priority == 100' <<<"$out" >/dev/null 2>&1; then
	pass "zramSwap enabled with zstd, memoryPercent=25, priority=100"
else
	fail "zramSwap mismatch (got: $(jq -c .zram <<<"$out" 2>/dev/null))"
fi

# 2. BFQ udev rule ordering after 99-local.rules zfs_member override
if jq -e '(.udev_pkg_names | any(contains("rotational-io-udev-rules"))) and (.kernel_modules | index("bfq") != null)' <<<"$out" >/dev/null 2>&1; then
	pass "rotational-io installs dedicated late udev rules package and loads bfq module"
else
	fail "rotational-io late udev rules package missing (got: $(jq -c '{udev_pkg_names, kernel_modules}' <<<"$out" 2>/dev/null))"
fi
if jq -e '(.udev_extra | contains("ATTR{queue/scheduler}=\"bfq\"")) | not' <<<"$out" >/dev/null 2>&1; then
	pass "stale early extraRules BFQ line removed from 99-local.rules"
else
	fail "stale early extraRules BFQ line still present in 99-local.rules"
fi

# 3. Complete cgroup v2 ancestor protection chain
if jq -e '
	.slices.user.MemoryMin == "1G" and .slices.user.MemoryLow == "2G"
	and .slices.user1000.MemoryMin == "1G" and .slices.user1000.MemoryLow == "2G"
	and .user_at.MemoryMin == "1G" and .user_at.MemoryLow == "2G"
	and .user_at.LimitNICE == 30
	and .user_session.MemoryMin == "1G" and .user_session.MemoryLow == "2G"
	and .user_session.CPUWeight == 1000 and .user_session.IOWeight == 1000
	and .gnome_shell.strategy == "asDropin"
	and .gnome_shell.serviceConfig.MemoryMin == "1G"
	and .gnome_shell.serviceConfig.MemoryLow == "2G"
	and .gnome_shell.serviceConfig.Nice == -10
	and .gnome_shell.serviceConfig.CPUWeight == 1000
	and .gnome_shell.serviceConfig.IOWeight == 1000
' <<<"$out" >/dev/null 2>&1; then
	pass "full cgroup v2 ancestor chain protects session.slice and org.gnome.Shell@.service"
else
	fail "cgroup v2 protection mismatch (got: $(jq -c '{slices, user_at, user_session, gnome_shell}' <<<"$out" 2>/dev/null))"
fi

# 4. services.ananicy with ananicy-cpp, filtered cachyos rules, apply_cgroup=false, custom rules
if jq -e '
	.ananicy.enable == true
	and .ananicy.pkg_name == "ananicy-cpp"
	and (.ananicy.rules_provider | contains("ananicy-rules-cachyos"))
	and .ananicy.settings.apply_cgroup == false
	and .ananicy.settings.cgroup_load == false
	and ([.ananicy.extraRules[].name] | (
		index("rattle") != null
		and index("bazel") != null
		and index("rustc") != null
		and index("cargo") != null
		and index("zig") != null
		and index("lld") != null
		and index("cc1") != null
		and index("clang") != null
		and index("nix") != null
		and index(".gnome-shell-wr") != null
		and index("gnome-shell") != null
		and index("Xwayland") != null
		and index("herdr-app") != null
		and index(".ghostty-wrappe") != null
		and index("ghostty") != null
	))
' <<<"$out" >/dev/null 2>&1; then
	pass "ananicy-cpp enabled with cachyos rules, cgroup mutation disabled, and custom compiler/compositor rules"
else
	fail "ananicy config mismatch (got: $(jq -c .ananicy <<<"$out" 2>/dev/null))"
fi

# 4b. Filtered ananicy ruleset must not demote host-critical daemons or shadow extraRules
eval_out="$out"
capture nix build --no-eval-cache --no-link --print-out-paths \
	"path:$ROOT_DIR#nixosConfigurations.thelio-nixos.config.environment.etc.\"ananicy.d\".source"
ananicy_dir="${out%%$'\n'*}"
out="$eval_out"
if [ "$rc" -eq 0 ] && [ -d "$ananicy_dir" ]; then
	bad_daemons="$(rg -n '"name"[[:space:]]*:[[:space:]]*"(sshd|sshd-session|nix-daemon|nix-store|node|NetworkManager|dbus-broker)"' "$ananicy_dir" || true)"
	if [ -z "$bad_daemons" ]; then
		pass "ananicy ruleset does not demote sshd, nix-daemon, node, NetworkManager, or dbus-broker"
	else
		fail "ananicy ruleset still demotes host-critical daemons: $bad_daemons"
	fi

	dup_rules="$(rg -n '"name"[[:space:]]*:[[:space:]]*"(gnome-shell|Xwayland|ghostty|nix|rattle|bazel|rustc|cargo|zig|lld|ld\.lld|cc1|cc1plus|clang|\.gnome-shell-wr|\.mutter-x11-fra|herdr-app|herdr-core|\.ghostty-wrappe)"' "$ananicy_dir/00-default" || true)"
	if [ -z "$dup_rules" ]; then
		pass "ananicy 00-default has zero duplicate rules shadowing our custom extraRules"
	else
		fail "ananicy 00-default shadows custom extraRules: $dup_rules"
	fi

	shell_rules="$(rg -n '"name"[[:space:]]*:[[:space:]]*"(bash|dash|zsh|fish|ksh|nu|tcsh)"' "$ananicy_dir" || true)"
	if [ -z "$shell_rules" ]; then
		pass "ananicy ruleset does not promote shells (which leaks NI=-4 into nix-gc and child builds)"
	else
		fail "ananicy ruleset promotes shells to negative nice: $shell_rules"
	fi
else
	fail "could not build environment.etc.ananicy.d.source (rc=$rc err=$err)"
fi

# 5. Byte dirty writeback caps replace ratio keys
if jq -e '
	.sysctl.dirty_background_bytes == 67108864
	and .sysctl.dirty_bytes == 268435456
	and (.sysctl.dirty_ratio == null or .sysctl.dirty_ratio == 0)
	and (.sysctl.dirty_background_ratio == null or .sysctl.dirty_background_ratio == 0)
' <<<"$out" >/dev/null 2>&1; then
	pass "dirty writeback uses bounded byte caps (64 MiB / 256 MiB) with ratio keys cleared"
else
	fail "dirty writeback sysctls mismatch (got: $(jq -c .sysctl <<<"$out" 2>/dev/null))"
fi

# 6. Transparent huge page defrag=defer persisted on Thelio only (enabled left at default madvise)
if jq -e '(.tmpfiles_rules | index("w /sys/kernel/mm/transparent_hugepage/defrag - - - - defer") != null)' <<<"$out" >/dev/null 2>&1; then
	pass "thelio-nixos persists transparent_hugepage/defrag=defer via systemd.tmpfiles.rules"
else
	fail "thelio-nixos missing transparent_hugepage/defrag=defer tmpfiles rule"
fi
if jq -e '([.kernel_params[] | select(startswith("transparent_hugepage="))] | length) == 0' <<<"$out" >/dev/null 2>&1; then
	pass "thelio-nixos leaves transparent_hugepage/enabled at kernel default (no boot param override)"
else
	fail "thelio-nixos unexpectedly overrides transparent_hugepage= kernel param"
fi

fw_out=""; fw_err=""; fw_rc=0
eval_out="$out"
capture nix eval --no-eval-cache --json \
	"path:$ROOT_DIR#nixosConfigurations.framework-nixos.config.systemd.tmpfiles.rules"
fw_out="$out"; fw_err="$err"; fw_rc="$rc"; out="$eval_out"
if [ "$fw_rc" -eq 0 ] && jq -e '([.[] | select(contains("transparent_hugepage/defrag"))] | length) == 0' <<<"$fw_out" >/dev/null 2>&1; then
	pass "framework-nixos does not receive Thelio's transparent_hugepage/defrag tmpfiles rule"
else
	fail "framework-nixos THP defrag isolation check failed (rc=$fw_rc err=$fw_err)"
fi

printf '%d/%d assertions passed\n' "$((total - failures))" "$total"
exit "$failures"
