# Two fixed CI lanes share one FIFO queue and per-repository leases.
{ lib, pkgs, ... }:
let
  runtime = import ../nix/packages.nix { inherit pkgs; };
  legacyTargets = import ./legacy-targets.nix;
  legacyTargetDirectory = "/etc/mechatron-prime/legacy-targets";
  badgeDirectory = "/var/lib/mechatron-prime-public/badges";
  legacyTargetSeedRules = lib.mapAttrsToList
    (repo: targets:
      let
        repoName = lib.last (lib.splitString "/" repo);
        seed = pkgs.writeText "mechatron-prime-${repoName}-legacy-targets"
          (lib.concatStringsSep "\n" targets + "\n");
      in
        "L+ ${legacyTargetDirectory}/${repoName}.targets - - - - ${seed}")
    legacyTargets;
  initialControl = pkgs.writeText "mechatron-prime-initial-control.json"
    ''{"state":"running","changed_at":"activation"}'';
  initialRuntimeApprovals = pkgs.writeText "mechatron-runtime-approvals.json"
    ''{"schema":"mechatron-runtime-approvals/v1","approvals":{}}'';
  initialCacheApprovals = pkgs.writeText "mechatron-cache-approvals.json"
    ''{"schema":"mechatron-cache-approvals/v1","approvals":[]}'';
  initialScheduling = pkgs.writeText "mechatron-scheduling.json"
    ''{"schema":"mechatron-scheduling/v1","expires_at":0,"projects":[]}'';
in
rec {
  environment.systemPackages = [ runtime.mechatronCi runtime.mechatronControl runtime.mechatronRuntime ];

  # Both client/evaluator lanes share the CI orchestration envelope.
  # Actual Nix builders retain the independently configured nix-daemon envelope.
  systemd.slices.mechatron-prime-ci = {
    description = "Shared CI orchestration budget";
    sliceConfig = {
      # On a 128-thread CI host, capping two concurrent lanes (Nix flake
      # evaluation, libgit2 tarball unpacking, and attic zstd compression) at
      # 800% starved orchestration; 6400% (64 threads, 32 per lane) removes
      # orchestration throttling while staying low-priority via CPUWeight=25
      # and Nice=10 and preventing a runaway eval loop from starving nix-daemon
      # or SSH.
      CPUQuota = "6400%";
      CPUWeight = 25;
      MemoryHigh = "12G";
      MemoryMax = "16G";
      MemorySwapMax = "1G";
      IOWeight = 25;
      # One locked nixpkgs unpack peaked at 1,055 tasks. Allow two concurrent
      # fetch/eval/compression lanes generous headroom while staying bounded.
      TasksMax = 8192;
    };
  };

  systemd.tmpfiles.rules = [
    "d /run/mechatron-prime-admission 0755 root root - -"
    "f /run/mechatron-prime-admission/admission.lock 0644 root root - -"
    "d /etc/mechatron-prime 0710 root mechatron-prime - -"
    "d ${legacyTargetDirectory} 0750 root mechatron-prime - -"
    "z /etc/nix/netrc 0640 root mechatron-prime - -"
    "d /var/lib/mechatron-prime 0750 mechatron-prime mechatron-prime - -"
    "d /var/lib/mechatron-prime/.cache 0750 mechatron-prime mechatron-prime - -"
    "d /var/lib/mechatron-prime/.config 0750 mechatron-prime mechatron-prime - -"
    "d /var/lib/mechatron-prime/.config/attic 0750 mechatron-prime mechatron-prime - -"
    "d /var/lib/mechatron-prime/batches 0750 mechatron-prime mechatron-prime - -"
    "d /var/lib/mechatron-prime/logs 0750 mechatron-prime mechatron-prime - -"
    "d /var/lib/mechatron-prime/queue 0750 mechatron-prime mechatron-prime - -"
    "d /var/lib/mechatron-prime/work 0750 mechatron-prime mechatron-prime - -"
    "d /var/lib/mechatron-prime/workers 0750 mechatron-prime mechatron-prime - -"
    "d /var/lib/mechatron-prime/workers/1 0750 mechatron-prime mechatron-prime - -"
    "d /var/lib/mechatron-prime/workers/2 0750 mechatron-prime mechatron-prime - -"
    "d /var/lib/mechatron-prime/leases 0750 mechatron-prime mechatron-prime - -"
    "f /var/lib/mechatron-prime/queue/builds.ndjson 0640 mechatron-prime mechatron-prime - -"
    "f /var/lib/mechatron-prime/results.ndjson 0640 mechatron-prime mechatron-prime - -"
    "f /var/lib/mechatron-prime/results.sqlite3 0640 mechatron-prime mechatron-prime - -"
    "f /var/lib/mechatron-prime/current.json 0640 mechatron-prime mechatron-prime - -"
    "f /var/lib/mechatron-prime/active-queue.ndjson 0640 mechatron-prime mechatron-prime - -"
    "C /var/lib/mechatron-prime/control.json 0640 root mechatron-prime - ${initialControl}"
    "z /var/lib/mechatron-prime/control.json 0640 root mechatron-prime - -"
    "C /etc/mechatron-prime/runtime-approvals.json 0640 root mechatron-prime - ${initialRuntimeApprovals}"
    "C /etc/mechatron-prime/cache-approvals.json 0640 root mechatron-prime - ${initialCacheApprovals}"
    "z /etc/mechatron-prime/cache-approvals.json 0640 root mechatron-prime - -"
    "C /etc/mechatron-prime/scheduling.json 0640 root mechatron-prime - ${initialScheduling}"
  ] ++ legacyTargetSeedRules;

  systemd.services.mechatron-prime-worker = {
    description = "Coordinate two Mechatron Prime CI workers";
    # Both the coordinator and its template lanes (mechatron-prime-worker@) are
    # Type=oneshot units that can run long CI builds. Skipping them on
    # switch-to-configuration prevents a NixOS switch from aborting active CI
    # jobs or blocking synchronously behind an in-flight oneshot build; the next
    # queue event or 15-second reconcile timer starts the updated binary.
    restartIfChanged = false;
    after = [ "network-online.target" "atticd.service" "nix-daemon.service" ];
    wants = [ "network-online.target" "atticd.service" ];
    # Some exact-commit flakes use Git-backed inputs during evaluation.  The
    # systemd unit gets a deliberately narrow PATH and cannot inherit Git from
    # an operator's interactive shell.
    path = [ pkgs.git ];
    # PathChanged is edge-triggered. This level check suppresses empty starts
    # from the reconciliation timer while preserving a durable queued-work
    # condition for normal path activation.
    # Every queue change and the 15-second reconcile timer start this short
    # oneshot. A rate limit here would also fail the path unit that watches the
    # queue, so bursts of pushes must never be counted against it.
    unitConfig.StartLimitIntervalSec = 0;
    unitConfig.ConditionFileNotEmpty = [
      "|/var/lib/mechatron-prime/queue/builds.ndjson"
      "|/var/lib/mechatron-prime/claim.json"
      "|/var/lib/mechatron-prime/workers/1/claim.json"
      "|/var/lib/mechatron-prime/workers/2/claim.json"
    ];

    environment = {
      HOME = "/var/lib/mechatron-prime";
      XDG_CACHE_HOME = "/var/lib/mechatron-prime/.cache";
      XDG_CONFIG_HOME = "/var/lib/mechatron-prime/.config";
      MECHATRON_STATE_DIR = "/var/lib/mechatron-prime";
      MECHATRON_GITHUB_OWNER = "pmarreck";
      MECHATRON_LEGACY_TARGETS_DIR = legacyTargetDirectory;
      MECHATRON_BADGE_DIR = badgeDirectory;
      MECHATRON_BUILD_TIMEOUT_SECONDS = "1800";
      MECHATRON_RUNTIME_APPROVALS_FILE = "/etc/mechatron-prime/runtime-approvals.json";
      # Large source archives (~60k files / 744 MB) take ~77 s unthrottled to
      # download, unpack, and hash into tarball-cache-v2; 300 s gives a ~4x
      # margin while still bounding genuinely hung GitHub fetches.
      MECHATRON_PREFETCH_TIMEOUT_SECONDS = "300";
      # Nix's fetcher cache under XDG_CACHE_HOME; the worker repacks it between
      # jobs. See docs/operations.md.
      MECHATRON_TARBALL_CACHE_DIR = "/var/lib/mechatron-prime/.cache/nix/tarball-cache-v2";
      # CI must remain independent of Garnix even while the global host
      # configuration still lists its soon-to-disappear substituter.
      MECHATRON_SUBSTITUTERS = "http://100.96.171.61:8080/fleet https://cache.nixos.org/";
      # Publish only reviewed exact revisions while native CPU baselines are
      # audited. The root-owned registry starts empty and survives activation.
      MECHATRON_CACHE_PUSH = "approved";
      MECHATRON_CACHE_APPROVALS_FILE = "/etc/mechatron-prime/cache-approvals.json";
    };

    serviceConfig = {
      Type = "oneshot";
      User = "mechatron-prime";
      Group = "mechatron-prime";
      Slice = "mechatron-prime-ci.slice";
      Nice = 10;
      # Only the actual build lanes receive the source-read credential.
      EnvironmentFile = [];
      WorkingDirectory = "/var/lib/mechatron-prime";
      ExecCondition = "${runtime.worker}/bin/mechatron-prime-worker --admission-open";
      ExecStartPre = "${runtime.worker}/bin/mechatron-prime-worker --recover-legacy-only";
      # The privileged command and its two unit names are immutable constants.
      ExecStart = "+${pkgs.systemd}/bin/systemctl --no-block start mechatron-prime-worker@1.service mechatron-prime-worker@2.service";
      TimeoutStartSec = "1m";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ReadOnlyPaths = [ "/etc/nix/netrc" legacyTargetDirectory ];
      ReadWritePaths = [ "/var/lib/mechatron-prime" badgeDirectory ];
    };
  };

  systemd.services."mechatron-prime-worker@" =
    systemd.services.mechatron-prime-worker // {
      description = "Mechatron Prime CI lane %i";
      unitConfig = {};
      environment = systemd.services.mechatron-prime-worker.environment // {
        MECHATRON_WORKER_ID = "%i";
      };
      serviceConfig = systemd.services.mechatron-prime-worker.serviceConfig // {
        ExecCondition = [];
        ExecStartPre = [];
        ExecStart = "${runtime.worker}/bin/mechatron-prime-worker";
        EnvironmentFile = "-/etc/mechatron-prime/github-read-token.env";
        # A drain can span many jobs; each attempt has its own bounded budget.
        TimeoutStartSec = "infinity";
        Restart = "on-failure";
        RestartSec = "2s";
      };
    };

  systemd.paths.mechatron-prime-worker = {
    description = "Trigger Mechatron Prime worker when the global queue changes";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "/var/lib/mechatron-prime/queue/builds.ndjson";
      Unit = "mechatron-prime-worker.service";
    };
  };

  # A path event that arrives while the oneshot worker is active is coalesced
  # by systemd. The worker drains follow-up batches itself, and this small
  # level-triggered reconciliation closes the final exit-window race without
  # launching an empty worker or relying on a manual `mechatron-ci resume`.
  systemd.timers.mechatron-prime-worker-reconcile = {
    description = "Reconcile Mechatron Prime queued work";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* *:*:0/15";
      AccuracySec = "1s";
      Persistent = true;
      Unit = "mechatron-prime-worker.service";
    };
  };
}
