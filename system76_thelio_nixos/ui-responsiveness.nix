# Thelio desktop UI responsiveness tuning (2026-12-25).
# Keeps GNOME Shell and interactive terminals responsive under heavy local
# builds without migrating datasets or caches.
{ pkgs, ... }:
let
  # Wrap ananicy-rules-cachyos to remove rules that harm a NixOS workstation /
  # build host or collide with our explicit extraRules (ananicy-cpp walks
  # /etc/ananicy.d in readdir order, so duplicate process names are
  # non-deterministic):
  # - ssh.rules: demotes sshd/sshd-session to BG_CPUIO (sched=idle, ioclass=idle)
  # - nix.rules: demotes nix-daemon/nix-store to BG_CPUIO (breaks nix-gc < nix-daemon)
  # - node.rules: demotes node (AI agent harnesses / MCP servers) to BG_CPUIO
  # - networkmanager.rules: demotes NetworkManager to BG_CPUIO
  # - dbus.rules: demotes dbus-broker to Service (nice=10, ionice=6)
  # - shell rules (bash/dash/zsh/fish/ksh/nu/tcsh): promote shells to Doc-View
  #   (NI=-4), which overrides systemd Nice=19 on shell-wrapped services like
  #   nix-gc.service and leaks NI=-4 into child build tools (beam.smp, antt, java)
  # - colliding lines for gnome-shell, Xwayland, ghostty owned by extraRules
  thelioAnanicyRules = pkgs.runCommand "ananicy-rules-cachyos-thelio" { preferLocalBuild = true; } ''
    mkdir -p "$out/etc/ananicy.d"
    cp -r ${pkgs.ananicy-rules-cachyos}/etc/ananicy.d/* "$out/etc/ananicy.d/"
    chmod -R u+w "$out/etc/ananicy.d"
    rm -f \
      "$out/etc/ananicy.d/00-default/Networking/ssh.rules" \
      "$out/etc/ananicy.d/00-default/Development & Programming/nix.rules" \
      "$out/etc/ananicy.d/00-default/Development & Programming/node.rules" \
      "$out/etc/ananicy.d/00-default/Services/networkmanager.rules" \
      "$out/etc/ananicy.d/00-default/Services/dbus.rules" \
      "$out/etc/ananicy.d/00-default/DEs-and-WMs/xwayland.rules" \
      "$out/etc/ananicy.d/00-default/Terminals & Shells/bash.rules" \
      "$out/etc/ananicy.d/00-default/Terminals & Shells/dash.rules" \
      "$out/etc/ananicy.d/00-default/Terminals & Shells/fish.rules" \
      "$out/etc/ananicy.d/00-default/Terminals & Shells/ksh.rules" \
      "$out/etc/ananicy.d/00-default/Terminals & Shells/nu.rules" \
      "$out/etc/ananicy.d/00-default/Terminals & Shells/tcsh.rules" \
      "$out/etc/ananicy.d/00-default/Terminals & Shells/zsh.rules"
    sed -i -E '/"name"[[:space:]]*:[[:space:]]*"gnome-shell"/d' \
      "$out/etc/ananicy.d/00-default/DEs-and-WMs/gdm.rules"
    sed -i -E '/"name"[[:space:]]*:[[:space:]]*"ghostty"/d' \
      "$out/etc/ananicy.d/00-default/Terminals & Shells/terminal.rules"
  '';
in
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
    rulesProvider = thelioAnanicyRules;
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

  # 6. Keep transparent huge page compaction off the synchronous fault path.
  # On fragmented free memory, madvise causes tens of thousands of synchronous
  # compact_stall/compact_fail events and elevates memory PSI even with >50 GiB
  # available; defer shifts compaction to kcompactd in the background while
  # leaving transparent_hugepage/enabled at the kernel default [madvise].
  systemd.tmpfiles.rules = [
    "w /sys/kernel/mm/transparent_hugepage/defrag - - - - defer"
  ];
}
