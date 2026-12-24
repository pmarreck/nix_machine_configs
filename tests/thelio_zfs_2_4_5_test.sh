#!/usr/bin/env bash
# Verify Thelio pins OpenZFS 2.4.5 (userspace + kernel module) while keeping
# Linux kernel 6.18.66 unchanged.
set -u
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$HOME/dotfiles/bin/src/capture.bash"

failures=0
total=0
pass() { total=$((total + 1)); printf 'ok - %s\n' "$1"; }
fail() { total=$((total + 1)); failures=$((failures + 1)); printf 'not ok - %s\n' "$1" >&2; }

out=""; err=""; rc=0
capture nix eval --no-eval-cache --json \
	"path:$ROOT_DIR#nixosConfigurations.thelio-nixos" \
	--apply 'n: {
		boot_zfs = n.config.boot.zfs.package.version;
		pkgs_zfs = n.pkgs.zfs.version;
		pkgs_zfs_2_4 = n.pkgs.zfs_2_4.version;
		kmod_zfs = n.config.boot.kernelPackages.${n.config.boot.zfs.package.kernelModuleAttribute}.version;
		kmod_name = n.config.boot.kernelPackages.${n.config.boot.zfs.package.kernelModuleAttribute}.name;
		kernel = n.config.boot.kernelPackages.kernel.version;
		kmod_attr = n.config.boot.zfs.package.kernelModuleAttribute;
	}'
if [ "$rc" -eq 0 ]; then
	pass "thelio-nixos ZFS attributes evaluate"
else
	fail "thelio-nixos ZFS evaluation failed (rc=$rc err=$err)"
fi

if jq -e '.boot_zfs == "2.4.5"' <<<"$out" >/dev/null 2>&1; then
	pass "boot.zfs.package is 2.4.5"
else
	fail "expected boot.zfs.package 2.4.5 (got: $out)"
fi

if jq -e '.pkgs_zfs == "2.4.5" and .pkgs_zfs_2_4 == "2.4.5"' <<<"$out" >/dev/null 2>&1; then
	pass "pkgs.zfs and pkgs.zfs_2_4 are 2.4.5"
else
	fail "expected pkgs.zfs and pkgs.zfs_2_4 2.4.5 (got: $out)"
fi

if jq -e '.kmod_attr == "zfs_2_4" and .kmod_zfs == "2.4.5" and .kmod_name == "zfs-kernel-2.4.5-6.18.66"' <<<"$out" >/dev/null 2>&1; then
	pass "kernel module zfs_2_4 is 2.4.5 built for 6.18.66"
else
	fail "expected kernel module zfs_2_4 2.4.5 / zfs-kernel-2.4.5-6.18.66 (got: $out)"
fi

if jq -e '.kernel == "6.18.66"' <<<"$out" >/dev/null 2>&1; then
	pass "kernel remains pinned at 6.18.66"
else
	fail "expected kernel 6.18.66 (got: $out)"
fi

printf '%d/%d assertions passed\n' "$((total - failures))" "$total"
exit "$failures"
