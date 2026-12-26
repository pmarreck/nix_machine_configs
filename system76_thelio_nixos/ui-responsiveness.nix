# Thelio desktop UI responsiveness tuning (2026-12-25).
# Keeps GNOME Shell and interactive terminals responsive under heavy local
# builds without migrating datasets or caches.
{ pkgs, ... }:
{
  # 1. Compressed in-RAM swap ahead of raw NVMe swap (/dev/nvme1n1p3, prio -2)
  # so burst paging stays in RAM instead of contending with nixpool NVMe I/O.
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 25;
    priority = 100;
  };

  # 3. Complete cgroup v2 ancestor protection chain for GNOME Shell & session.
  # Kernel cgroup v2 enforces memory.min / memory.low only up to the minimum of
  # all ancestors: user.slice -> user-1000.slice -> user@1000.service ->
  # session.slice -> org.gnome.Shell@user.service.
  systemd.slices.user.sliceConfig = {
    MemoryMin = "1G";
    MemoryLow = "2G";
  };

  systemd.slices."user-1000".sliceConfig = {
    MemoryMin = "1G";
    MemoryLow = "2G";
  };

  systemd.services."user@".serviceConfig = {
    MemoryMin = "1G";
    MemoryLow = "2G";
    # Allow user services (org.gnome.Shell@) to set Nice=-10 (20 - 30 = -10).
    LimitNICE = 30;
  };

  systemd.user.slices.session.sliceConfig = {
    MemoryMin = "1G";
    MemoryLow = "2G";
    CPUWeight = 1000;
    IOWeight = 1000;
  };

  # Drop-in on the org.gnome.Shell@.service template covers both GNOME 51's
  # org.gnome.Shell@user.service and org.gnome.Shell@wayland.service without
  # replacing upstream ExecStart or OOMScoreAdjust=-1000.
  systemd.user.services."org.gnome.Shell@" = {
    overrideStrategy = "asDropin";
    serviceConfig = {
      MemoryMin = "1G";
      MemoryLow = "2G";
      Nice = -10;
      CPUWeight = 1000;
      IOWeight = 1000;
    };
  };

  # 4. Deprioritize background user-space compilers/builds and prioritize the
  # compositor/terminals via ananicy-cpp without mutating systemd cgroups.
  services.ananicy = {
    enable = true;
    package = pkgs.ananicy-cpp;
    rulesProvider = pkgs.ananicy-rules-cachyos;
    settings = {
      # Keep systemd cgroups untouched so build-budget (agentbuilds.slice),
      # mechatron-prime-ci.slice, and session.slice limits stay intact.
      apply_cgroup = false;
      cgroup_load = false;
    };
    extraTypes = [
      {
        type = "thelio-compiler";
        nice = 15;
        ioclass = "best-effort";
        ionice = 6;
        sched = "batch";
      }
      {
        type = "thelio-interactive";
        nice = -10;
        ioclass = "best-effort";
        ionice = 0;
      }
    ];
    extraRules = [
      { name = "rattle"; type = "thelio-compiler"; }
      { name = "bazel"; type = "thelio-compiler"; }
      { name = "rustc"; type = "thelio-compiler"; }
      { name = "cargo"; type = "thelio-compiler"; }
      { name = "zig"; type = "thelio-compiler"; }
      { name = "lld"; type = "thelio-compiler"; }
      { name = "ld.lld"; type = "thelio-compiler"; }
      { name = "cc1"; type = "thelio-compiler"; }
      { name = "cc1plus"; type = "thelio-compiler"; }
      { name = "clang"; type = "thelio-compiler"; }
      { name = "nix"; type = "thelio-compiler"; }
      # Include 15-character Linux /proc/<pid>/comm names for NixOS wrapped binaries.
      { name = ".gnome-shell-wr"; type = "thelio-interactive"; }
      { name = "gnome-shell"; type = "thelio-interactive"; }
      { name = "Xwayland"; type = "thelio-interactive"; }
      { name = ".mutter-x11-fra"; type = "thelio-interactive"; }
      { name = "herdr-app"; type = "thelio-interactive"; }
      { name = "herdr-core"; type = "thelio-interactive"; }
      { name = ".ghostty-wrappe"; type = "thelio-interactive"; }
      { name = "ghostty"; type = "thelio-interactive"; }
    ];
  };
}
