# Ephemeral overlay: upgrade OpenZFS 2.4.4 -> 2.4.5 (userspace + kernel module)
# on the pinned nixpkgs without bumping the kernel (6.18.66) or unrelated inputs.
# Fixes OpenZFS #19185 (spurious EINVAL / err=22 data errors during reads).
#
# Self-expiring: once nixpkgs ships zfs_2_4 >= 2.4.5, this overlay becomes a
# no-op and prints an evaluation warning to remove it from nixpkgs.overlays.
final: prev:
let
  targetVersion = "2.4.5";
  alreadyAtTarget = prev.lib.versionAtLeast prev.zfs_2_4.version targetVersion;

  mkZfs245 =
    callPkg: extraArgs:
    let
      genericZfs = final.path + "/pkgs/os-specific/linux/zfs/generic.nix";
    in
    (callPkg genericZfs extraArgs) {
      kernelModuleAttribute = "zfs_2_4";
      kernelMinSupportedMajorMinor = "4.18";
      kernelMaxSupportedMajorMinor = "7.3";
      version = targetVersion;
      extraPatches = [ ];
      tests = {
        inherit (final.nixosTests.zfs) series_2_4;
      }
      // final.lib.optionalAttrs final.stdenv.hostPlatform.isx86_64 {
        inherit (final.nixosTests.zfs) installer;
      };
      maintainers = with final.lib.maintainers; [
        adamcstephens
        amarshall
      ];
      hash = "sha256-rKMz08ypffHFvbgcCWW8SYW+xotu65tZ6g1fai4XFu0=";
    };
in
{
  zfs_2_4 =
    if alreadyAtTarget then
      prev.lib.warn
        "zfs-2.4.5-overlay: upstream zfs_2_4 is already ${prev.zfs_2_4.version} (>= ${targetVersion}); remove zfs-2.4.5-overlay.nix from nixpkgs.overlays."
        prev.zfs_2_4
    else
      mkZfs245 final.callPackage { configFile = "user"; };

  zfs = final.zfs_2_4;

  kernelPackagesExtensions = (prev.kernelPackagesExtensions or [ ]) ++ [
    (kfinal: kprev: {
      zfs_2_4 =
        if alreadyAtTarget then
          kprev.zfs_2_4
        else
          mkZfs245 kfinal.callPackage {
            configFile = "kernel";
            pkgs = final;
            kernel = kprev.kernel;
          };
    })
  ];
}
