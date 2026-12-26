# I/O scheduling for rotational media, plus one cosmetic audio fix.
#
# Added 2026-07-28 (Einstein) after an evening of UI stalls on the USB-docked
# 7200rpm WD101FZBX mirror (rpool). Fixed 2026-12-25 after Hulk discovered that
# NixOS's built-in zfs.nix appends a `zfs_member` rule at the bottom of
# 99-local.rules setting `ATTR{../queue/scheduler}="none"` on partitions
# (sdd2/3, sde2/3), silently reverting sdd and sde back to `none` + nr_requests=30.
#
# Installing a dedicated `99-zz-rotational-io.rules` file via services.udev.packages
# guarantees udev evaluates our BFQ + nr_requests=256 rules strictly AFTER
# 99-local.rules for both whole disks and partitions with rotational==1, while
# keeping NVMe / SSD ZFS devices (rotational==0) on `none`.
#
# Verify after activation:
#     lsblk -d -o NAME,ROTA,SCHED,RQ-SIZE /dev/sdd /dev/sde   # -> bfq, 256

{ pkgs, ... }:

let
  rotationalUdevRules = pkgs.writeTextDir "lib/udev/rules.d/99-zz-rotational-io.rules" ''
    # Ordered strictly after 99-local.rules (where NixOS zfs.nix sets
    # ATTR{../queue/scheduler}="none" on zfs_member partitions) so rotational
    # spinning disks stay on BFQ + nr_requests=256 while NVMe/SSD ZFS devices
    # (rotational==0) remain on "none".
    ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="1", ATTR{queue/scheduler}="bfq", ATTR{queue/nr_requests}="256"
    ACTION=="add|change", KERNEL=="sd[a-z]*[0-9]*", ATTR{../queue/rotational}=="1", ATTR{../queue/scheduler}="bfq", ATTR{../queue/nr_requests}="256"
  '';
in
{
  services.udev.packages = [
    (rotationalUdevRules.overrideAttrs (_: {
      name = "rotational-io-udev-rules";
    }))
  ];

  boot.kernelModules = [ "bfq" ];

  # ── Cosmetic: the Klipsch speakers ────────────────────────────────────────
  # They are R-15PM. The device's USB string descriptor is corrupt — byte 0xFF
  # ("ÿ") where the "5" belongs — so ALSA, PipeWire and the GNOME sound menu all
  # faithfully render "Klipsch R-1ÿPM". It is wrong at the source and cannot be
  # fixed there, but the presentation layer is ours.
  services.pipewire.wireplumber.extraConfig."51-klipsch-name" = {
    "monitor.alsa.rules" = [
      {
        matches = [ { "device.name" = "alsa_card.usb-Sonicstar_Klipsch_R-1__PM-01"; } ];
        actions.update-props = {
          "device.description" = "Klipsch R-15PM";
          "device.nick" = "Klipsch R-15PM";
        };
      }
      {
        matches = [ { "node.name" = "~alsa_output.usb-Sonicstar_Klipsch_R-1__PM-01.*"; } ];
        actions.update-props = {
          "device.description" = "Klipsch R-15PM";
          "device.nick" = "Klipsch R-15PM";
        };
      }
    ];
  };
}
